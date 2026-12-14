import Foundation
import GRDB

/// An open library: its database, its folders and its indexer.
///
/// Obtained from `LibraryRegistry.openLibrary(id:)`, which backs the database up and migrates it
/// first. The connection pool closes when the last reference to the library goes away.
public final class Library: Sendable {
    public let summary: LibrarySummary
    public let indexer: LibraryIndexer
    let database: DatabasePool

    init(summary: LibrarySummary, database: DatabasePool) {
        self.summary = summary
        self.database = database
        indexer = LibraryIndexer(database: database)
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
            try db.execute(sql: """
                INSERT INTO roots (volume_id, rel_path, display_name, bookmark, status, added_at)
                VALUES (?, ?, ?, ?, 'online', ?)
                """, arguments: [volumeID, relativePath, name, bookmark, now])
            return db.lastInsertedRowID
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

    /// Whether one relative path is the other or lies inside it, compared by whole components
    /// ("Photos" overlaps "Photos/2024", not "Photos 2"). The volume's own root overlaps everything.
    static func overlaps(_ a: String, _ b: String) -> Bool {
        let first = a.split(separator: "/"), second = b.split(separator: "/")
        let shorter = min(first.count, second.count)
        return zip(first.prefix(shorter), second.prefix(shorter)).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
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
