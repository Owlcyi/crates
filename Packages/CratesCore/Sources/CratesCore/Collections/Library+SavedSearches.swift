import Foundation
import GRDB

/// Saved searches (kind `smart`): criteria stored as `SavedSearchQuery` JSON, read back against the
/// library as it is now. Naming, ordering, deleting and Undo are those of collections
/// (`Library+Collections`); a saved search never has files of its own.
extension Library {
    /// A saved search read against the library now, with its stored sort.
    public func savedSearch(_ id: Int64) async throws -> (collection: LibraryCollection, resolved: ResolvedSavedSearch) {
        try await database.read { db in
            let collection = try Self.requireCollection(id, db)
            guard collection.kind == .savedSearch else { throw CollectionError.wrongKind(id) }
            return (collection, try SavedSearchQuery.resolve(collection.query, db))
        }
    }

    /// Every saved search read against the library now: for the sidebar's warnings.
    public func resolvedSavedSearches() async throws -> [Int64: ResolvedSavedSearch] {
        try await database.read { db in
            var result: [Int64: ResolvedSavedSearch] = [:]
            for collection in try Self.loadCollections(db) where collection.kind == .savedSearch {
                result[collection.id] = try SavedSearchQuery.resolve(collection.query, db)
            }
            return result
        }
    }

    /// Saves a search under a new name, at the end of the Saved Searches section.
    public func createSavedSearch(named name: String, search: LibrarySearch, description: String? = nil,
                                  sort: ResultSort? = nil) async throws -> CollectionChange {
        let name = try Self.normalizedCollectionName(name)
        let sortJSON = try Self.sortJSON(sort)
        return try await database.write { db in
            let query = try SavedSearchQuery.capture(search, description: description, previous: nil, db)
            try Self.coverReferencedIDs(db)
            return try Self.insertCollection(name: name, kind: .savedSearch, files: [], query: query.encoded(),
                                             sortJSON: sortJSON, db)
        }
    }

    /// Replaces a saved search's criteria, description and sort (Save).
    public func updateSavedSearch(_ id: Int64, search: LibrarySearch, description: String?,
                                  sort: ResultSort?) async throws -> CollectionChange {
        let sortJSON = try Self.sortJSON(sort)
        return try await collectionChange(scope: .init(collections: [id])) { db in
            let collection = try Self.requireCollection(id, db)
            guard collection.kind == .savedSearch else { throw CollectionError.wrongKind(id) }
            let previous = try? SavedSearchQuery.decode(collection.query).get()
            let query = try SavedSearchQuery.capture(search, description: description, previous: previous, db)
            try Self.coverReferencedIDs(db)
            try db.execute(sql: "UPDATE collections SET query = ?, sort = ? WHERE id = ?",
                           arguments: [query.encoded(), sortJSON, id])
            return 0
        }
    }

    /// A copy of a saved search, criteria exactly as stored, under a new name.
    public func duplicateSavedSearch(_ id: Int64, named name: String) async throws -> CollectionChange {
        let name = try Self.normalizedCollectionName(name)
        return try await database.write { db in
            let collection = try Self.requireCollection(id, db)
            guard collection.kind == .savedSearch else { throw CollectionError.wrongKind(id) }
            let sortJSON = try Self.sortJSON(collection.sort)
            return try Self.insertCollection(name: name, kind: .savedSearch, files: [], query: collection.query,
                                             sortJSON: sortJSON, db)
        }
    }

    /// A name for a copy that no saved search has yet: "Name copy", "Name copy 2", …
    public func copyName(for id: Int64) async throws -> String {
        try await database.read { db in
            let collection = try Self.requireCollection(id, db)
            let taken = Set(try String.fetchAll(db, sql: "SELECT name FROM collections WHERE kind = ?",
                                                arguments: [collection.kind.rawValue]).map(TagName.key))
            let base = String(localized: "\(collection.name) copy")
            if !taken.contains(TagName.key(base)) { return base }
            var number = 2
            while taken.contains(TagName.key("\(base) \(number)")) { number += 1 }
            return "\(base) \(number)"
        }
    }

    /// Saved searches keep tag and root ids: the marks must cover every id in use from now on, so
    /// none of them is given out again (`IDHighWater`), even in libraries where they never started.
    static func coverReferencedIDs(_ db: Database) throws {
        try IDHighWater.cover(.tags, db)
        try IDHighWater.cover(.roots, db)
    }

    private static func sortJSON(_ sort: ResultSort?) throws -> String? {
        try sort.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
    }
}

extension LibrarySearch {
    /// Drops the tags that are missing (the "Remove Missing Tags" action): an explicit change that
    /// may widen the search, so only the person does it.
    public mutating func removeMissingTags() {
        missing.includedTags = []
        missing.excludedTags = []
    }

    /// Points the search at a folder again, replacing a missing one (Update Location, Use This
    /// Folder, Choose Folder…). Saved only when the person saves.
    public mutating func setLocation(_ folder: FolderLocation?) {
        location = folder
        missing.location = nil
    }
}
