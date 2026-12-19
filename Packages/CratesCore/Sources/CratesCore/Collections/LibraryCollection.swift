import Foundation
import GRDB

/// A row of `collections` that Crates shows: a manual collection (files chosen by the user) or a
/// saved search (stored criteria). Two products sharing one v2 table (ARCHITECTURE.md, S7 notes):
/// `kind` tells them apart, and every operation checks it. Rows of other kinds (`folder`) are not
/// shown and never changed; nested rows (written by other tools) are shown flat.
public struct LibraryCollection: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        /// A manual collection: `collection_items` holds its files.
        case collection = "manual"
        /// A saved search: `query` holds its criteria (S7.3).
        case savedSearch = "smart"
    }

    public let id: Int64
    public var name: String
    public var kind: Kind
    /// Order in its sidebar section (ascending; rows without one come last, by id).
    public var position: Double?
    /// The order its results were saved with (saved searches), if any.
    public var sort: ResultSort?
    /// A saved search's criteria, as stored (JSON); nil for collections.
    public var query: String?

    public init(id: Int64, name: String, kind: Kind, position: Double? = nil, sort: ResultSort? = nil, query: String? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.position = position
        self.sort = sort
        self.query = query
    }

    static let columns = "id, name, parent_id, kind, query, sort, icon, color, position"

    init?(row: Row) {
        guard let kind = Kind(rawValue: row["kind"]) else { return nil }
        let sort: String? = row["sort"]
        self.init(id: row["id"], name: row["name"], kind: kind, position: row["position"],
                  sort: sort.flatMap { try? JSONDecoder().decode(ResultSort.self, from: Data($0.utf8)) },
                  query: row["query"])
    }
}

/// Why a collection change was refused. Nothing was written.
public enum CollectionError: Error, Equatable, Sendable {
    case notFound(Int64)
    case invalidName(TagName.Problem)
    /// Another collection of the same kind already has this name (ignoring case and width).
    case duplicateName(name: String, existing: Int64, kind: LibraryCollection.Kind)
    /// The change applies to one kind only (files are added to collections, not to saved searches).
    case wrongKind(Int64)
}

extension CollectionError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound:
            String(localized: "The collection no longer exists.")
        case .invalidName(let problem):
            switch problem {
            case .empty: String(localized: "A name can’t be empty.")
            case .tooLong(let length):
                String(localized: "A name can have at most \(TagName.maximumLength) characters; this one has \(length).")
            case .invalidCharacter(let code):
                String(localized: "A name can’t contain invisible or control characters (\(code)).")
            }
        case .duplicateName(let name, _, let kind):
            kind == .collection
                ? String(localized: "There is already a collection named “\(name)”.")
                : String(localized: "There is already a saved search named “\(name)”.")
        case .wrongKind:
            String(localized: "Files can only be added to a collection, not to a saved search.")
        }
    }
}

/// The result of a collection change: exact states to return to for Undo and for Redo.
public struct CollectionChange: Sendable {
    public let undo: CollectionRestorePoint
    public let redo: CollectionRestorePoint
    /// The collection created or acted on.
    public let collectionID: Int64?
    /// Memberships added or removed (0 for changes that don't touch files).
    public let changedFiles: Int

    /// Whether some collection's files may differ afterwards (its results and counts reload).
    public var affectsFiles: Bool { !undo.itemCollections.isEmpty }
}

/// The exact rows of one part of the collection tables, captured inside a write transaction:
/// some collections' rows, and the memberships of some collections (of all their files, or of
/// some files). Restoring puts those rows back as they were (same ids, names, positions and
/// file order) and touches nothing else. It never moves an id high-water mark (`IDHighWater`).
public struct CollectionRestorePoint: Sendable {
    struct Item: Sendable, Hashable { let collection: Int64; let file: Int64; let position: Double? }

    var collectionIDs: [Int64] = []
    /// Rows of the collections in `collectionIDs` that existed; the others did not.
    var rows: [[DatabaseValue]] = []
    var itemCollections: [Int64] = []
    /// nil: every file.
    var itemFiles: [Int64]?
    var items: [Item] = []

    struct Scope {
        var collections: [Int64] = []
        var itemCollections: [Int64] = []
        var itemFiles: [Int64]?
    }

    /// The collections whose rows or files the point covers.
    public var touchedCollections: Set<Int64> { Set(collectionIDs).union(itemCollections) }

    static func capture(_ scope: Scope, in db: Database) throws -> CollectionRestorePoint {
        var point = CollectionRestorePoint()
        point.collectionIDs = scope.collections
        point.itemCollections = scope.itemCollections
        point.itemFiles = scope.itemFiles
        if !scope.collections.isEmpty {
            point.rows = try Row.fetchAll(db, sql: """
                SELECT \(LibraryCollection.columns) FROM collections WHERE id IN (SELECT value FROM json_each(?)) ORDER BY id
                """, arguments: [json(scope.collections)]).map { row in row.databaseValues.map { $0 } }
        }
        if !scope.itemCollections.isEmpty {
            let rows: [Row]
            if let files = scope.itemFiles {
                rows = try Row.fetchAll(db, sql: """
                    SELECT collection_id, file_id, position FROM collection_items
                    WHERE collection_id IN (SELECT value FROM json_each(?)) AND file_id IN (SELECT value FROM json_each(?))
                    """, arguments: [json(scope.itemCollections), json(files)])
            } else {
                rows = try Row.fetchAll(db, sql: """
                    SELECT collection_id, file_id, position FROM collection_items WHERE collection_id IN (SELECT value FROM json_each(?))
                    """, arguments: [json(scope.itemCollections)])
            }
            point.items = rows.map { Item(collection: $0["collection_id"], file: $0["file_id"], position: $0["position"]) }
        }
        return point
    }

    /// Replaces the scope's current rows with the captured ones. Memberships of files removed from
    /// the library since are skipped.
    func restore(in db: Database) throws {
        try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
        let existing = Set(rows.compactMap { $0.first.flatMap { Int64.fromDatabaseValue($0) } })
        let absent = collectionIDs.filter { !existing.contains($0) }
        if !absent.isEmpty {
            try db.execute(sql: "DELETE FROM collections WHERE id IN (SELECT value FROM json_each(?))", arguments: [Self.json(absent)])
        }
        // An upsert: INSERT OR REPLACE would delete the row first, and the cascade its memberships.
        let upsert = try db.makeStatement(sql: """
            INSERT INTO collections (\(LibraryCollection.columns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET name = excluded.name, parent_id = excluded.parent_id, kind = excluded.kind,
                query = excluded.query, sort = excluded.sort, icon = excluded.icon, color = excluded.color,
                position = excluded.position
            """)
        for row in rows { try upsert.execute(arguments: StatementArguments(row)) }
        if !itemCollections.isEmpty {
            let collections = Self.json(itemCollections)
            if let files = itemFiles {
                try db.execute(sql: """
                    DELETE FROM collection_items
                    WHERE collection_id IN (SELECT value FROM json_each(?)) AND file_id IN (SELECT value FROM json_each(?))
                    """, arguments: [collections, Self.json(files)])
            } else {
                try db.execute(sql: "DELETE FROM collection_items WHERE collection_id IN (SELECT value FROM json_each(?))",
                               arguments: [collections])
            }
            let insert = try db.makeStatement(sql: """
                INSERT OR IGNORE INTO collection_items (collection_id, file_id, position)
                SELECT ?1, ?2, ?3 WHERE EXISTS (SELECT 1 FROM files WHERE id = ?2)
                    AND EXISTS (SELECT 1 FROM collections WHERE id = ?1)
                """)
            for item in items { try insert.execute(arguments: [item.collection, item.file, item.position]) }
        }
    }

    static func json(_ ids: some Sequence<Int64>) -> String {
        "[" + ids.map(String.init).joined(separator: ",") + "]"
    }
}
