import Foundation
import GRDB

private let logger = Log.logger("DatabaseBackup")

/// Verified point-in-time copies of a database, taken before Crates writes to it.
///
/// Copies are made with SQLite's online backup API, which reads pages through SQLite: committed
/// transactions still in the `-wal` file are included, which a plain file copy would lose. Each copy
/// is written as `<name>.partial`, converted to a standalone rollback-journal file (no `-wal`/`-shm`
/// needed to open it), verified, and only then renamed to its final name. An existing backup is never
/// overwritten, and Crates never deletes backups.
///
/// Layout: `libraries/<id>/backups/library-<UTC time>.db` and `<data directory>/backups/app-<UTC time>.db`.
enum DatabaseBackup {
    /// A backup younger than this is fresh enough; otherwise a new one is taken before writing.
    static let maximumAge: TimeInterval = 24 * 60 * 60

    /// Returns a verified backup of `database` no older than `maximumAge`, making one if needed.
    /// Throws `CratesError.backupFailed` when no backup could be made; the caller must then not write.
    @discardableResult
    static func ensureRecentBackup(of database: URL, in folder: URL, prefix: String, now: Date = .now) throws -> URL {
        if let latest = backups(in: folder, prefix: prefix).last,
           let takenAt = timestamp(of: latest, prefix: prefix),
           now.timeIntervalSince(takenAt) < maximumAge {
            return latest
        }
        return try makeBackup(of: database, in: folder, prefix: prefix, now: now)
    }

    /// Writes and verifies a new backup. Leaves no partial file behind when it fails.
    static func makeBackup(of database: URL, in folder: URL, prefix: String, now: Date = .now) throws -> URL {
        let partial = folder.appending(path: "\(prefix)-\(UUID().uuidString).partial")
        defer { removeDatabaseFiles(at: partial) }
        do {
            // Opening a missing file would create an empty database; there is nothing to back up.
            guard FileManager.default.fileExists(atPath: database.path) else {
                throw CratesError.libraryDatabaseMissing(database.path)
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let source = try DatabaseFactory.openDatabaseForInspection(at: database)
            defer { try? source.close() }
            let expected = try source.read(Fingerprint.init)

            let destination = try DatabaseQueue(path: partial.path)
            try source.backup(to: destination)
            // The copied header says WAL; switch the copy to a self-contained rollback-journal file.
            try destination.writeWithoutTransaction { try $0.execute(sql: "PRAGMA journal_mode = DELETE") }
            try destination.close()

            try verify(partial, matches: expected)
            let final = try unusedName(in: folder, prefix: prefix, now: now)
            // moveItem fails rather than replace an existing file.
            try FileManager.default.moveItem(at: partial, to: final)
            logger.info("Backed up \(database.lastPathComponent, privacy: .public) to \(final.path, privacy: .public)")
            return final
        } catch {
            logger.error("Backup of \(database.path, privacy: .public) failed: \(error)")
            throw CratesError.backupFailed(path: database.path, reason: String(describing: error))
        }
    }

    /// Puts `backup` in place of `database`. Nothing is deleted: the current database and its
    /// `-wal`/`-shm` files move to `<backups>/replaced-<time>/`. No connection to `database` may be open.
    static func restore(_ backup: URL, to database: URL, now: Date = .now) throws {
        let queue = try DatabaseQueue(path: backup.path, configuration: readOnly)
        let expected = try queue.read(Fingerprint.init)
        try queue.close()
        try verify(backup, matches: expected)

        let replaced = backup.deletingLastPathComponent().appending(path: "replaced-\(stamp(now))-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: replaced, withIntermediateDirectories: true)
        for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: database.path + suffix) {
            try FileManager.default.moveItem(
                atPath: database.path + suffix,
                toPath: replaced.appending(path: database.lastPathComponent + suffix).path
            )
        }
        try FileManager.default.copyItem(at: backup, to: database)
        logger.info("Restored \(database.path, privacy: .public) from \(backup.lastPathComponent, privacy: .public)")
    }

    /// Finished backups for `prefix`, oldest first.
    static func backups(in folder: URL, prefix: String) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        // Sort by time, then by collision number: plain name order would put "…Z-2.db" before "…Z.db".
        func order(_ name: String) -> (Date, Int)? {
            guard let date = timestamp(ofName: name, prefix: prefix) else { return nil }
            let stem = name.dropLast(3).dropFirst(prefix.count + 1 + 16)
            return (date, Int(stem.dropFirst()) ?? 1)
        }
        return names
            .compactMap { name in order(name).map { (name, $0) } }
            .sorted { $0.1 < $1.1 }
            .map { folder.appending(path: $0.0) }
    }

    // MARK: - Verification

    /// What a correct copy must have in common with its source.
    struct Fingerprint: Equatable {
        var userVersion: Int
        var schema: [String]

        init(_ db: Database) throws {
            userVersion = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            schema = try String.fetchAll(db, sql: "SELECT type || ' ' || name || ' ' || COALESCE(sql, '') FROM sqlite_master ORDER BY 1")
        }
    }

    static func verify(_ backup: URL, matches expected: Fingerprint) throws {
        let queue = try DatabaseQueue(path: backup.path, configuration: readOnly)
        defer { try? queue.close() }
        let (integrity, actual) = try queue.read { db in
            (try String.fetchOne(db, sql: "PRAGMA integrity_check"), try Fingerprint(db))
        }
        guard integrity == "ok" else {
            throw CratesError.backupFailed(path: backup.path, reason: "integrity check: \(integrity ?? "no result")")
        }
        guard actual == expected else {
            throw CratesError.backupFailed(path: backup.path, reason: "the copy's schema or version differs from the source")
        }
    }

    // MARK: - Names

    private static var readOnly: Configuration {
        var configuration = Configuration()
        configuration.readonly = true
        return configuration
    }

    private static func unusedName(in folder: URL, prefix: String, now: Date) throws -> URL {
        let base = "\(prefix)-\(stamp(now))"
        for attempt in 0..<100 {
            let name = attempt == 0 ? "\(base).db" : "\(base)-\(attempt + 1).db"
            let url = folder.appending(path: name)
            if !FileManager.default.fileExists(atPath: url.path) { return url }
        }
        throw CratesError.backupFailed(path: folder.path, reason: "no free backup name for \(base)")
    }

    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    /// `YYYYMMDD-HHMMSSZ` in UTC: fixed width, so names sort by time.
    static func stamp(_ date: Date) -> String {
        let c = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        func pad(_ value: Int?, _ width: Int) -> String {
            let digits = String(value ?? 0)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
        return pad(c.year, 4) + pad(c.month, 2) + pad(c.day, 2) + "-" + pad(c.hour, 2) + pad(c.minute, 2) + pad(c.second, 2) + "Z"
    }

    private static func timestamp(of url: URL, prefix: String) -> Date? {
        timestamp(ofName: url.lastPathComponent, prefix: prefix)
    }

    /// Parses `<prefix>-YYYYMMDD-HHMMSSZ[-n].db`; nil for any other name.
    static func timestamp(ofName name: String, prefix: String) -> Date? {
        guard name.hasPrefix(prefix + "-"), name.hasSuffix(".db") else { return nil }
        let rest = Array(name.utf8.dropFirst(prefix.utf8.count + 1).dropLast(3))
        guard rest.count >= 16, rest[8] == UInt8(ascii: "-"), rest[15] == UInt8(ascii: "Z") else { return nil }
        let suffix = rest[16...]
        if !suffix.isEmpty {
            // A collision suffix: "-2", "-3", ...
            guard suffix.first == UInt8(ascii: "-"), suffix.count > 1,
                  suffix.dropFirst().allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        }
        func number(_ range: Range<Int>) -> Int? {
            let bytes = rest[range]
            guard bytes.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
            return bytes.reduce(0) { $0 * 10 + Int($1 - 0x30) }
        }
        guard let year = number(0..<4), let month = number(4..<6), let day = number(6..<8),
              let hour = number(9..<11), let minute = number(11..<13), let second = number(13..<15) else { return nil }
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard let date = utc.date(from: components), stamp(date) == String(decoding: rest[0..<16], as: UTF8.self) else {
            return nil // rejects impossible dates such as month 13
        }
        return date
    }

    private static func removeDatabaseFiles(at url: URL) {
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }
}
