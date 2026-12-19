import Foundation
import GRDB

/// An open library: its database, its folders and its indexer.
///
/// Obtained from `LibraryRegistry.openLibrary(id:)`. Opening only reads: the database is backed up,
/// opened for writing and recorded as opened at the first change (see `DeferredWriteDatabase`). The
/// connections close when the last reference to the library goes away.
public final class Library: Sendable {
    public let summary: LibrarySummary
    public let indexer: LibraryIndexer
    let database: DeferredWriteDatabase

    init(summary: LibrarySummary, database: DeferredWriteDatabase) {
        self.summary = summary
        self.database = database
        indexer = LibraryIndexer(database: database)
    }

    /// A library on a database already open for writing (tools and tests).
    convenience init(summary: LibrarySummary, database: DatabasePool) {
        self.init(summary: summary, database: DeferredWriteDatabase(writable: database))
    }

    /// The library's folders, by name.
    public func roots() async throws -> [LibraryRoot] {
        try await database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT r.id, r.display_name, r.rel_path, r.status, r.last_scanned_at,
                       v.last_mount_path, v.label, v.is_removable,
                       (SELECT COUNT(*) FROM files f WHERE f.root_id = r.id AND f.status <> 'ignored') AS file_count
                FROM roots r LEFT JOIN volumes v ON v.id = r.volume_id
                ORDER BY r.display_name COLLATE NOCASE
                """).map(LibraryRoot.init(row:))
        }
    }

    /// Adds a folder. Refused when it isn't a folder, is already in the library, or contains or is
    /// contained in one of the library's folders on the same volume (a file must belong to one root).
    /// Nothing is indexed until the folder is scanned.
    public func addRoot(at url: URL) async throws -> LibraryRoot {
        let path = try VolumeLocator.canonicalPath(of: url)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else {
            throw CratesError.invalidInput("\(path) is not a folder")
        }
        let (volume, relativePath) = try VolumeLocator.split(path)
        let bookmark = try? VolumeLocator.makeBookmark(for: path)
        let name = relativePath.isEmpty ? volume.label : (path as NSString).lastPathComponent

        let id = try await database.write { db -> Int64 in
            let now = Date.now.unixMilliseconds
            try db.execute(sql: """
                INSERT INTO volumes (uuid, label, last_mount_path, is_removable, last_seen_at) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(uuid) DO UPDATE SET label = excluded.label,
                    last_mount_path = excluded.last_mount_path, last_seen_at = excluded.last_seen_at
                """, arguments: [volume.uuid, volume.label, volume.mountPath, volume.isRemovable, now])
            let volumeID = try Int64.fetchOne(db, sql: "SELECT id FROM volumes WHERE uuid = ?", arguments: [volume.uuid])!
            let siblings = try String.fetchAll(db, sql: "SELECT rel_path FROM roots WHERE volume_id = ?", arguments: [volumeID])
            if let other = siblings.first(where: { Self.overlaps($0, relativePath) }) {
                throw CratesError.invalidInput(other == relativePath
                    ? "\(path) is already in this library"
                    : "\(path) overlaps a folder already in this library")
            }
            // An explicit id from the high-water mark: never one a removed folder had.
            let id = try IDHighWater.next(.roots, db)
            try db.execute(sql: """
                INSERT INTO roots (id, volume_id, rel_path, display_name, bookmark, status, added_at)
                VALUES (?, ?, ?, ?, ?, 'online', ?)
                """, arguments: [id, volumeID, relativePath, name, bookmark, now])
            return id
        }
        return try await roots().first { $0.id == id }!
    }

    public func statistics() async throws -> LibraryStatistics {
        try await database.read { db in
            let totals = try Row.fetchOne(db, sql: """
                SELECT COUNT(*) AS total, COALESCE(SUM(status IN ('missing', 'offline')), 0) AS unavailable
                FROM files WHERE status <> 'ignored'
                """)!
            var byKind: [FileKind: Int] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT COALESCE(kind, 'other') AS kind, COUNT(*) AS count FROM files WHERE status <> 'ignored' GROUP BY 1
                """) {
                let kind = FileKind(rawValue: try row.decode(forColumn: "kind")) ?? .other
                byKind[kind, default: 0] += try row.decode(Int.self, forColumn: "count")
            }
            return LibraryStatistics(
                fileCount: try totals.decode(forColumn: "total"),
                unavailableCount: try totals.decode(forColumn: "unavailable"),
                countsByKind: byKind
            )
        }
    }

    /// What the index holds directly inside a folder: subfolders (with totals for everything below
    /// them) and files, both sorted by name. Works for roots that are offline or missing, since it only
    /// reads the database. Ignored files are left out.
    public func folderContents(of location: FolderLocation) async throws -> FolderContents {
        try await database.read { db in
            let scope = Self.folderScope(location)
            let files = try Row.fetchAll(db, sql: """
                SELECT \(FileItem.columns) FROM files
                WHERE root_id = :root AND status <> 'ignored' \(scope.range) AND instr(substr(rel_path, :start), '/') = 0
                """, arguments: scope.arguments).map(FileItem.init(row:))
            return FolderContents(
                location: location,
                subfolders: try Self.subfolders(of: location, in: db),
                files: files.sorted { Self.finderOrder($0.name, $1.name) }
            )
        }
    }

    /// The folders directly inside a folder, with totals for everything below each, sorted by name.
    /// Reads no file rows, so it stays quick for folders holding many files.
    public func subfolders(of location: FolderLocation) async throws -> [FolderSummary] {
        try await database.read { db in try Self.subfolders(of: location, in: db) }
    }

    private static func subfolders(of location: FolderLocation, in db: Database) throws -> [FolderSummary] {
        let scope = folderScope(location)
        let rows = try Row.fetchAll(db, sql: """
            SELECT substr(rest, 1, instr(rest, '/') - 1) AS name, COUNT(*) AS files,
                   SUM(status IN ('missing', 'offline')) AS unavailable, MAX(mtime) AS latest,
                   MAX(instr(substr(rest, instr(rest, '/') + 1), '/') > 0) AS nested
            FROM (SELECT substr(rel_path, :start) AS rest, status, mtime FROM files
                  WHERE root_id = :root AND status <> 'ignored' \(scope.range))
            WHERE instr(rest, '/') > 0
            GROUP BY name
            """, arguments: scope.arguments)
        return try rows.map { row in
            let name: String = try row.decode(forColumn: "name")
            return FolderSummary(
                location: location.appending(name),
                name: name,
                fileCount: try row.decode(forColumn: "files"),
                unavailableCount: try row.decode(forColumn: "unavailable"),
                latestModified: try row.decode(Int64?.self, forColumn: "latest").map(Date.init(unixMilliseconds:)),
                hasSubfolders: try row.decode(forColumn: "nested")
            )
        }
        .sorted { finderOrder($0.name, $1.name) }
    }

    /// The rows below a folder. Everything below "P/" sorts between "P/" and "P0" byte for byte
    /// ("0" follows "/"), which the (root_id, rel_path) index answers as a range; the root has no
    /// prefix. `:start` is where the part below the folder begins (SQLite's substr and instr count
    /// characters, that is code points, not bytes).
    private static func folderScope(_ location: FolderLocation) -> (range: String, arguments: StatementArguments) {
        let prefix = location.isRoot ? "" : location.path + "/"
        var arguments: StatementArguments = ["root": location.rootID, "start": prefix.unicodeScalars.count + 1]
        if !location.isRoot { arguments += ["low": prefix, "high": location.path + "0"] }
        return (location.isRoot ? "" : "AND rel_path >= :low AND rel_path < :high", arguments)
    }

    /// Finder-like name order: case-insensitive, numbers by value ("file 2" before "file 10").
    static func finderOrder(_ a: String, _ b: String) -> Bool {
        switch a.localizedStandardCompare(b) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: Array(a.utf8).lexicographicallyPrecedes(b.utf8) // NFC vs NFD twins: stable order
        }
    }

    /// Whether one relative path is the other or lies inside it, compared by whole components
    /// ("Photos" overlaps "Photos/2024", not "Photos 2"). The volume's own root overlaps everything.
    static func overlaps(_ a: String, _ b: String) -> Bool {
        let first = a.split(separator: "/"), second = b.split(separator: "/")
        let shorter = min(first.count, second.count)
        return zip(first.prefix(shorter), second.prefix(shorter)).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }
}

extension FileItem {
    static let columns = "id, root_id, rel_path, name, ext, kind, uti, size, mtime, btime, added_at, status"

    /// The columns `FileItem.columns` selects, from a `files` row.
    init(row: Row) throws {
        self.init(
            id: try row.decode(forColumn: "id"),
            rootID: try row.decode(forColumn: "root_id"),
            relativePath: try row.decode(forColumn: "rel_path"),
            name: try row.decode(forColumn: "name"),
            fileExtension: try row.decode(String?.self, forColumn: "ext") ?? "",
            kind: try row.decode(String?.self, forColumn: "kind").flatMap(FileKind.init(rawValue:)) ?? .other,
            typeIdentifier: try row.decode(forColumn: "uti"),
            size: try row.decode(forColumn: "size"),
            modified: try row.decode(Int64?.self, forColumn: "mtime").map(Date.init(unixMilliseconds:)),
            created: try row.decode(Int64?.self, forColumn: "btime").map(Date.init(unixMilliseconds:)),
            added: Date(unixMilliseconds: try row.decode(forColumn: "added_at")),
            status: Status(rawValue: try row.decode(forColumn: "status")) ?? .missing
        )
    }
}

private extension LibraryRoot {
    init(row: Row) throws {
        let relativePath: String = try row.decode(forColumn: "rel_path")
        let mount: String? = try row.decode(forColumn: "last_mount_path")
        self.init(
            id: try row.decode(forColumn: "id"),
            name: try row.decode(String?.self, forColumn: "display_name") ?? relativePath,
            path: VolumeLocator.join(mount ?? "/", relativePath),
            status: Status(rawValue: try row.decode(forColumn: "status")) ?? .offline,
            fileCount: try row.decode(forColumn: "file_count"),
            volumeLabel: try row.decode(forColumn: "label"),
            isRemovable: try row.decode(Bool?.self, forColumn: "is_removable") ?? false,
            lastScannedAt: try row.decode(Int64?.self, forColumn: "last_scanned_at").map(Date.init(unixMilliseconds:))
        )
    }
}
