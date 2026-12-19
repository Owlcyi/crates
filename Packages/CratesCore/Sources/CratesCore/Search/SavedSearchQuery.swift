import Foundation
import GRDB

/// A saved search's criteria as stored in `collections.query` (kind `smart`): versioned JSON that
/// names tags and folders by identity, not by id alone (ARCHITECTURE.md, S7 notes).
///
/// - A tag is its id plus its `created_at`, with its name as it was. The id must still exist with
///   that `created_at`; a different name alone is a rename and still the same tag. Anything else
///   (gone, or the id now belongs to another tag) makes the tag missing.
/// - A folder is its root (id, `added_at`, volume UUID and path on the volume, all of which must
///   match), a path in it, and up to 16 anchor files that were in it when the search was saved
///   (`LocationState`). Files keep their ids when they are moved or renamed (S2), so anchors show
///   where a renamed folder went.
/// - Date presets are stored as presets, so they stay relative; custom ranges stay as they were.
///
/// Resolving never widens a search: whatever is missing makes it match less (`LibrarySearch`
/// rules). Only an explicit repair, saved, changes what is stored.
public struct SavedSearchQuery: Codable, Hashable, Sendable {
    /// The JSON format's version. A newer one than this build reads makes the search unreadable
    /// (it matches nothing) rather than half understood.
    public static let currentVersion = 1

    public var version = SavedSearchQuery.currentVersion
    public var description: String?
    public var tagMatch: LibrarySearch.TagMatch = .all
    public var includedTags: [TagReference] = []
    public var excludedTags: [TagReference] = []
    /// `FileKind` raw values, sorted.
    public var kinds: [String] = []
    public var location: LocationReference?
    public var date: DateReference?

    public init() {}

    public struct TagReference: Codable, Hashable, Sendable {
        public var id: Int64
        /// `tags.created_at`, in milliseconds.
        public var created: Int64
        /// The name when the search was saved, shown when the tag is missing.
        public var name: String

        public init(id: Int64, created: Int64, name: String) {
            self.id = id
            self.created = created
            self.name = name
        }
    }

    public struct RootReference: Codable, Hashable, Sendable {
        public var id: Int64
        /// `roots.added_at`, in milliseconds.
        public var added: Int64
        public var volume: String
        /// The root's path on its volume (`roots.rel_path`).
        public var path: String
        /// Its display name then, shown when it is missing.
        public var name: String
    }

    public struct Anchor: Codable, Hashable, Sendable {
        public var file: Int64
        /// The file's path inside the saved folder.
        public var path: String
    }

    public struct LocationReference: Codable, Hashable, Sendable {
        public var root: RootReference
        /// "" for the whole root.
        public var path: String
        public var anchors: [Anchor] = []

        /// The folder's last path component (or the root's name), for messages.
        public var displayName: String {
            path.isEmpty ? root.name : (path.split(separator: "/").last.map(String.init) ?? path)
        }
    }

    /// Where a saved folder is now.
    public enum LocationState: Hashable, Sendable {
        /// At least one anchor is still in it (or it is a whole root, or had no files): as saved.
        case found(FolderLocation)
        /// Every anchor still in the library is now in this other folder, laid out as before: the
        /// folder was most likely renamed or moved. "Update Location" uses it.
        case moved(from: FolderLocation, to: FolderLocation)
        /// None of the anchors is in it, but other files are: another folder now has its name.
        case replaced(FolderLocation)
        /// Nothing is in it any more.
        case notFound(FolderLocation)
        /// Its root was removed from the library (or the id now names another folder).
        case rootMissing
    }

    public struct DateReference: Codable, Hashable, Sendable {
        public var field: LibrarySearch.DateField
        public var preset: LibrarySearch.DatePreset?
        /// Milliseconds, for a custom range.
        public var start: Int64?
        public var end: Int64?
    }

    /// Anchors kept per folder.
    public static let anchorLimit = 16

    // MARK: - JSON

    public enum DecodingProblem: Error, Hashable, Sendable {
        /// Made by a newer version of Crates.
        case newerVersion(Int)
        case unreadable
    }

    public static func decode(_ json: String?) -> Result<SavedSearchQuery, DecodingProblem> {
        guard let json, let data = json.data(using: .utf8) else { return .success(SavedSearchQuery()) }
        struct Versioned: Decodable { var version: Int? }
        guard let versioned = try? JSONDecoder().decode(Versioned.self, from: data) else { return .failure(.unreadable) }
        if let version = versioned.version, version > currentVersion { return .failure(.newerVersion(version)) }
        guard let query = try? JSONDecoder().decode(SavedSearchQuery.self, from: data) else { return .failure(.unreadable) }
        return .success(query)
    }

    public func encoded() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: (try? encoder.encode(self)) ?? Data("{}".utf8), as: UTF8.self)
    }
}

// MARK: - Codable for the search's own enums

extension LibrarySearch.TagMatch: Codable {}
extension LibrarySearch.DateField: Codable {}

// MARK: - Resolving and capturing

/// A saved search read against the library now: the search to run (with what's missing in
/// `missing`, so it matches nothing where it must) and the names its tags have now.
public struct ResolvedSavedSearch: Hashable, Sendable {
    public var search: LibrarySearch
    public var description: String?
    /// Set when the stored criteria can't be read at all; the search then matches nothing.
    public var problem: SavedSearchQuery.DecodingProblem?
}

extension SavedSearchQuery {
    /// Reads the stored criteria against the library as it is now.
    static func resolve(_ json: String?, _ db: Database) throws -> ResolvedSavedSearch {
        switch decode(json) {
        case .failure(let problem):
            // Unreadable: match nothing, through a missing folder that can only be replaced.
            var search = LibrarySearch()
            search.strictTags = true
            let none = LocationReference(root: RootReference(id: 0, added: 0, volume: "", path: "", name: ""), path: "")
            search.missing.location = LibrarySearch.UnresolvedLocation(reference: none, state: .rootMissing)
            return ResolvedSavedSearch(search: search, description: nil, problem: problem)
        case .success(let query):
            return ResolvedSavedSearch(search: try query.search(db), description: query.description, problem: nil)
        }
    }

    /// The search these criteria describe in the library now.
    func search(_ db: Database) throws -> LibrarySearch {
        var search = LibrarySearch(tagMatch: tagMatch)
        search.strictTags = true
        let live = try Self.liveTags(includedTags + excludedTags, db)
        for reference in includedTags {
            if live.contains(reference.id) { search.includedTags.append(reference.id) } else { search.missing.includedTags.append(reference) }
        }
        for reference in excludedTags {
            if live.contains(reference.id) { search.excludedTags.append(reference.id) } else { search.missing.excludedTags.append(reference) }
        }
        search.kinds = Set(kinds.compactMap(FileKind.init(rawValue:)))
        if let location {
            switch try location.state(db) {
            case .found(let folder): search.location = folder
            case let state: search.missing.location = LibrarySearch.UnresolvedLocation(reference: location, state: state)
            }
        }
        if let date {
            if let preset = date.preset {
                search.dateRange = LibrarySearch.DateRange(field: date.field, preset: preset)
            } else {
                search.dateRange = LibrarySearch.DateRange(field: date.field, start: date.start.map(Date.init(unixMilliseconds:)),
                                                           end: date.end.map(Date.init(unixMilliseconds:)))
            }
        }
        return search
    }

    /// The ids among `references` that still name the same tag (same id and `created_at`).
    static func liveTags(_ references: [TagReference], _ db: Database) throws -> Set<Int64> {
        guard !references.isEmpty else { return [] }
        let rows = try Row.fetchAll(db, sql: "SELECT id, created_at FROM tags WHERE id IN (SELECT value FROM json_each(?))",
                                    arguments: [ResultQueryCompiler.jsonArray(references.map(\.id))])
        let created = Dictionary(rows.map { ($0["id"] as Int64, $0["created_at"] as Int64) }, uniquingKeysWith: { a, _ in a })
        return Set(references.filter { created[$0.id] == $0.created }.map(\.id))
    }

    /// Captures a search as criteria to store. Live tags are named by their rows now; what the
    /// search carries as missing is stored again unchanged; a tag id that no longer exists and
    /// isn't known from `previous` is kept as a reference that can never match (so saving never
    /// widens). A live folder gets fresh anchors.
    static func capture(_ search: LibrarySearch, description: String?, previous: SavedSearchQuery?,
                        _ db: Database) throws -> SavedSearchQuery {
        var query = SavedSearchQuery()
        query.description = description.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        query.tagMatch = search.tagMatch
        let known = Dictionary(((previous?.includedTags ?? []) + (previous?.excludedTags ?? [])).map { ($0.id, $0) },
                               uniquingKeysWith: { a, _ in a })
        let ids = ResultQueryCompiler.unique(search.includedTags + search.excludedTags)
        var rows: [Int64: TagReference] = [:]
        if !ids.isEmpty {
            for row in try Row.fetchAll(db, sql: "SELECT id, created_at, name FROM tags WHERE id IN (SELECT value FROM json_each(?))",
                                        arguments: [ResultQueryCompiler.jsonArray(ids)]) {
                rows[row["id"]] = TagReference(id: row["id"], created: row["created_at"], name: row["name"])
            }
        }
        func reference(_ id: Int64) -> TagReference {
            rows[id] ?? known[id] ?? TagReference(id: id, created: -1, name: String(localized: "Deleted Tag"))
        }
        query.includedTags = ResultQueryCompiler.unique(search.includedTags).map(reference) + search.missing.includedTags
        query.excludedTags = ResultQueryCompiler.unique(search.excludedTags).map(reference) + search.missing.excludedTags
        query.kinds = search.kinds.map(\.rawValue).sorted()
        if let folder = search.location {
            query.location = try LocationReference.capture(folder, db)
        } else if let unresolved = search.missing.location {
            query.location = unresolved.reference
        }
        if let range = search.dateRange, !range.isOpen {
            query.date = DateReference(field: range.field, preset: range.preset,
                                       start: range.preset == nil ? range.start?.unixMilliseconds : nil,
                                       end: range.preset == nil ? range.end?.unixMilliseconds : nil)
        }
        return query
    }
}

extension SavedSearchQuery.LocationReference {
    /// A folder as it is now: its root's identity and up to 16 anchor files in it.
    static func capture(_ folder: FolderLocation, _ db: Database) throws -> SavedSearchQuery.LocationReference {
        guard let root = try Row.fetchOne(db, sql: """
            SELECT r.id, r.added_at, r.rel_path, COALESCE(r.display_name, r.rel_path) AS name, v.uuid
            FROM roots r JOIN volumes v ON v.id = r.volume_id WHERE r.id = ?
            """, arguments: [folder.rootID]) else { throw CratesError.invalidInput("That folder is no longer in the library") }
        var reference = SavedSearchQuery.LocationReference(
            root: SavedSearchQuery.RootReference(id: root["id"], added: root["added_at"], volume: root["uuid"],
                                                 path: root["rel_path"], name: root["name"]),
            path: folder.path)
        if !folder.isRoot {
            let prefix = folder.path + "/"
            reference.anchors = try Row.fetchAll(db, sql: """
                SELECT id, rel_path FROM files
                WHERE root_id = ? AND rel_path >= ? AND rel_path < ? AND status NOT IN ('missing', 'ignored')
                ORDER BY id LIMIT ?
                """, arguments: [folder.rootID, prefix, folder.path + "0", SavedSearchQuery.anchorLimit]).map { row in
                let path: String = row["rel_path"]
                return SavedSearchQuery.Anchor(file: row["id"], path: String(path.utf8.dropFirst(prefix.utf8.count))!)
            }
        }
        return reference
    }

    /// Where the folder is now (`SavedSearchQuery.LocationState`).
    func state(_ db: Database) throws -> SavedSearchQuery.LocationState {
        let row = try Row.fetchOne(db, sql: """
            SELECT r.added_at, r.rel_path, v.uuid FROM roots r JOIN volumes v ON v.id = r.volume_id WHERE r.id = ?
            """, arguments: [root.id])
        guard let row, row["added_at"] as Int64 == root.added, row["uuid"] as String == root.volume,
              (row["rel_path"] as String).utf8.elementsEqual(root.path.utf8) else { return .rootMissing }
        let folder = FolderLocation(rootID: root.id, path: path)
        guard !folder.isRoot, !anchors.isEmpty else { return .found(folder) }

        let prefix = path + "/"
        // The `+` keeps SQLite on the primary key (16 probes): left to itself it scans the whole
        // root through `(root_id, rel_path)` (8 ms at 250 000 files).
        let anchorRows = try Row.fetchAll(db, sql: """
            SELECT id, rel_path FROM files
            WHERE id IN (SELECT value FROM json_each(?)) AND +root_id = ? AND +status NOT IN ('missing', 'ignored')
            """, arguments: [ResultQueryCompiler.jsonArray(anchors.map(\.file)), root.id])
        let current = Dictionary(anchorRows.map { ($0["id"] as Int64, $0["rel_path"] as String) }, uniquingKeysWith: { a, _ in a })
        if current.values.contains(where: { $0.utf8.starts(with: prefix.utf8) }) { return .found(folder) }

        // Moved: each anchor still in the root sits at the same path inside one other folder.
        var destinations = Set<String>()
        for anchor in anchors {
            guard let now = current[anchor.file] else { continue }
            let suffix = "/" + anchor.path
            guard now.utf8.count > suffix.utf8.count, now.utf8.reversed().starts(with: suffix.utf8.reversed()) else {
                destinations.insert("\u{0}")  // somewhere else: not one moved folder
                continue
            }
            destinations.insert(String(now.utf8.dropLast(suffix.utf8.count))!)
        }
        if destinations.count == 1, let destination = destinations.first, destination != "\u{0}",
           !destination.utf8.elementsEqual(path.utf8) {
            return .moved(from: folder, to: FolderLocation(rootID: root.id, path: destination))
        }

        let others = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM (SELECT 1 FROM files WHERE root_id = ? AND rel_path >= ? AND rel_path < ?
                                  AND status NOT IN ('missing', 'ignored') LIMIT 1)
            """, arguments: [root.id, prefix, path + "0"]) ?? 0
        return others > 0 ? .replaced(folder) : .notFound(folder)
    }
}
