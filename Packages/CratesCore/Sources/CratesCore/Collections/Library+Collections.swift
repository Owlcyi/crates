import Foundation
import GRDB

/// Collections and saved searches: the single write path for `collections` and `collection_items`
/// (ARCHITECTURE.md, S7 notes). As with tags, each change is one write transaction that checks its
/// rules before writing anything and returns exact Undo and Redo states (`CollectionChange`); a
/// refused change throws a `CollectionError` and writes nothing.
///
/// Names follow the tag naming rules (`TagName`: normalised, unique ignoring case and width)
/// within each kind: a collection and a saved search may share a name.
extension Library {
    // MARK: - Reading

    /// Every collection and saved search, in sidebar order within each kind.
    public func collections() async throws -> [LibraryCollection] {
        try await database.read(Self.loadCollections)
    }

    static func loadCollections(_ db: Database) throws -> [LibraryCollection] {
        try Row.fetchAll(db, sql: """
            SELECT \(LibraryCollection.columns) FROM collections WHERE kind IN ('manual', 'smart')
            ORDER BY position IS NULL, position, id
            """).compactMap(LibraryCollection.init(row:))
    }

    /// For each collection with files, how many indexed files it holds (ignored files aren't counted).
    ///
    /// Memberships are counted on their own (one pass over the primary key); joining each to its
    /// file to leave out ignored ones took 470 ms at 890 000 memberships. Ignored files, usually
    /// none, are then subtracted by probing each collection's key for them.
    public func collectionFileCounts() async throws -> [Int64: Int] {
        try await database.read { db in
            var counts: [Int64: Int] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT collection_id AS id, COUNT(*) AS n FROM collection_items GROUP BY collection_id") {
                counts[row["id"]] = row["n"]
            }
            let ignored = try Row.fetchAll(db, sql: """
                SELECT collection_id AS id, COUNT(*) AS n FROM collection_items
                WHERE collection_id IN (SELECT id FROM collections)
                  AND file_id IN (SELECT id FROM files WHERE status = 'ignored')
                GROUP BY collection_id
                """)
            for row in ignored {
                let id: Int64 = row["id"]
                let remaining = (counts[id] ?? 0) - (row["n"] as Int)
                counts[id] = remaining > 0 ? remaining : nil
            }
            return counts
        }
    }

    /// For each collection holding some of these files, how many of them it holds: the inspector's
    /// Collections row. Each collection's primary key is probed for the files, so this stays fast
    /// without an index on `file_id` (which the v2 schema doesn't have): 0.5 ms at 905 000
    /// memberships, where a join over the memberships took 16 ms.
    public func collectionCounts(forFiles ids: [Int64]) async throws -> [Int64: Int] {
        guard !ids.isEmpty else { return [:] }
        return try await database.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT collection_id AS id, COUNT(*) AS n FROM collection_items
                WHERE collection_id IN (SELECT id FROM collections WHERE kind = 'manual')
                  AND file_id IN (SELECT value FROM json_each(?))
                GROUP BY collection_id
                """, arguments: [CollectionRestorePoint.json(ids)])
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["id"], $0["n"]) })
        }
    }

    // MARK: - Collections and saved searches

    /// Creates a collection (with `files`, in that order) or a saved search (with `query` and `sort`)
    /// at the end of its sidebar section.
    public func createCollection(named name: String, kind: LibraryCollection.Kind = .collection, files: [Int64] = [],
                                 query: String? = nil, sort: ResultSort? = nil) async throws -> CollectionChange {
        let name = try Self.normalizedCollectionName(name)
        let sortJSON = try sort.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        return try await database.write { db in
            try Self.insertCollection(name: name, kind: kind, files: files, query: query, sortJSON: sortJSON, db)
        }
    }

    /// Inserts a collection or saved search inside a write transaction (name normalised already).
    static func insertCollection(name: String, kind: LibraryCollection.Kind, files: [Int64], query: String?,
                                 sortJSON: String?, _ db: Database) throws -> CollectionChange {
        do {
            try Self.checkCollectionName(name, kind: kind, for: nil, db)
            let id = try IDHighWater.next(.collections, db)
            let scope = CollectionRestorePoint.Scope(collections: [id], itemCollections: kind == .collection ? [id] : [])
            let before = try CollectionRestorePoint.capture(scope, in: db)
            let last = try Double.fetchOne(db, sql: "SELECT MAX(position) FROM collections WHERE kind = ?", arguments: [kind.rawValue]) ?? 0
            try db.execute(sql: """
                INSERT INTO collections (id, name, kind, query, sort, position) VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [id, name, kind.rawValue, kind == .savedSearch ? query : nil, sortJSON, last.rounded(.down) + 1])
            var added = 0
            if kind == .collection, !files.isEmpty { added = try Self.insertItems(files, into: id, db) }
            let after = try CollectionRestorePoint.capture(scope, in: db)
            return CollectionChange(undo: before, redo: after, collectionID: id, changedFiles: added)
        }
    }

    public func renameCollection(_ id: Int64, to name: String) async throws -> CollectionChange {
        let name = try Self.normalizedCollectionName(name)
        return try await collectionChange(scope: .init(collections: [id])) { db in
            let collection = try Self.requireCollection(id, db)
            try Self.checkCollectionName(name, kind: collection.kind, for: id, db)
            try db.execute(sql: "UPDATE collections SET name = ? WHERE id = ?", arguments: [name, id])
            return 0
        }
    }

    /// Deletes a collection (its memberships go with it; the files are untouched) or a saved search.
    public func deleteCollection(_ id: Int64) async throws -> CollectionChange {
        try await collectionChange(scope: .init(collections: [id], itemCollections: [id])) { db in
            try Self.requireCollection(id, db)
            let files = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM collection_items WHERE collection_id = ?", arguments: [id]) ?? 0
            try db.execute(sql: "DELETE FROM collections WHERE id = ?", arguments: [id])
            return files
        }
    }

    /// Moves a collection to `index` among those of its kind (clamped), renumbering their positions.
    public func moveCollection(_ id: Int64, to index: Int) async throws -> CollectionChange {
        try await collectionChange(scope: { db in
            let collection = try Self.requireCollection(id, db)
            let ids = try Self.loadCollections(db).filter { $0.kind == collection.kind }.map(\.id)
            return .init(collections: ids)
        }) { db in
            let collection = try Self.requireCollection(id, db)
            var order = try Self.loadCollections(db).filter { $0.kind == collection.kind }.map(\.id)
            order.removeAll { $0 == id }
            order.insert(id, at: min(max(index, 0), order.count))
            let update = try db.makeStatement(sql: "UPDATE collections SET position = ? WHERE id = ? AND position IS NOT ?")
            for (position, sibling) in order.enumerated() {
                try update.execute(arguments: [Double(position + 1), sibling, Double(position + 1)])
            }
            return 0
        }
    }

    // MARK: - Files in collections

    /// Adds files to a collection after its last file, in the order given. Files already in it keep
    /// their place; ids of files no longer in the library are skipped. Returns how many were added.
    public func addFiles(_ fileIDs: [Int64], to id: Int64) async throws -> CollectionChange {
        let files = Self.uniqueInOrder(fileIDs)
        return try await collectionChange(scope: .init(itemCollections: [id], itemFiles: files.sorted())) { db in
            let collection = try Self.requireCollection(id, db)
            guard collection.kind == .collection else { throw CollectionError.wrongKind(id) }
            return try Self.insertItems(files, into: id, db)
        }
    }

    /// Removes files from a collection (the files themselves are untouched). Returns how many left it.
    public func removeFiles(_ fileIDs: [Int64], from id: Int64) async throws -> CollectionChange {
        let files = Array(Set(fileIDs)).sorted()
        return try await collectionChange(scope: .init(itemCollections: [id], itemFiles: files)) { db in
            let collection = try Self.requireCollection(id, db)
            guard collection.kind == .collection else { throw CollectionError.wrongKind(id) }
            try db.execute(sql: """
                DELETE FROM collection_items WHERE collection_id = ? AND file_id IN (SELECT value FROM json_each(?))
                """, arguments: [id, CollectionRestorePoint.json(files)])
            return db.changesCount
        }
    }

    // MARK: - Undo

    /// Puts back a state captured by a change (its `undo` or `redo`), in one transaction.
    public func restore(_ point: CollectionRestorePoint) async throws {
        try await database.write { db in try point.restore(in: db) }
    }

    // MARK: - Implementation

    func collectionChange(scope: CollectionRestorePoint.Scope,
                                  _ body: @escaping @Sendable (Database) throws -> Int) async throws -> CollectionChange {
        try await collectionChange(scope: { _ in scope }, body)
    }

    /// Runs a change in one write transaction: captures its scope, makes the change, captures the
    /// scope again. `body` returns the number of memberships changed.
    func collectionChange(scope: @escaping @Sendable (Database) throws -> CollectionRestorePoint.Scope,
                                  _ body: @escaping @Sendable (Database) throws -> Int) async throws -> CollectionChange {
        try await database.write { db in
            let scope = try scope(db)
            let before = try CollectionRestorePoint.capture(scope, in: db)
            let changed = try body(db)
            let after = try CollectionRestorePoint.capture(scope, in: db)
            return CollectionChange(undo: before, redo: after, collectionID: scope.collections.first ?? scope.itemCollections.first,
                                    changedFiles: changed)
        }
    }

    /// Inserts memberships after the collection's last one, in the given order, skipping files
    /// already in it and ids not in the library. Returns how many were added.
    private static func insertItems(_ files: [Int64], into id: Int64, _ db: Database) throws -> Int {
        let last = try Double.fetchOne(db, sql: "SELECT MAX(position) FROM collection_items WHERE collection_id = ?", arguments: [id]) ?? 0
        try db.execute(sql: """
            INSERT OR IGNORE INTO collection_items (collection_id, file_id, position)
            SELECT ?, j.value, ? + j.key + 1 FROM json_each(?) AS j
            WHERE j.value IN (SELECT id FROM files)
            """, arguments: [id, last.rounded(.down), CollectionRestorePoint.json(files)])
        return db.changesCount
    }

    static func uniqueInOrder(_ ids: [Int64]) -> [Int64] {
        var seen = Set<Int64>()
        return ids.filter { seen.insert($0).inserted }
    }

    static func normalizedCollectionName(_ raw: String) throws -> String {
        do { return try TagName.normalize(raw) } catch { throw CollectionError.invalidName(error) }
    }

    @discardableResult
    static func requireCollection(_ id: Int64, _ db: Database) throws -> LibraryCollection {
        guard let row = try Row.fetchOne(db, sql: "SELECT \(LibraryCollection.columns) FROM collections WHERE id = ?", arguments: [id]),
              let collection = LibraryCollection(row: row) else { throw CollectionError.notFound(id) }
        return collection
    }

    /// Refuses a name another collection of the same kind already has (ignoring case and width).
    static func checkCollectionName(_ name: String, kind: LibraryCollection.Kind, for id: Int64?, _ db: Database) throws {
        let key = TagName.key(name)
        let rows = try Row.fetchAll(db, sql: "SELECT id, name FROM collections WHERE kind = ?", arguments: [kind.rawValue])
        for row in rows {
            let other: Int64 = row["id"]
            let otherName: String = row["name"]
            if other != id, TagName.key(otherName) == key {
                throw CollectionError.duplicateName(name: otherName, existing: other, kind: kind)
            }
        }
    }
}
