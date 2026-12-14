import Foundation
import GRDB

private let logger = Log.logger("Migrator")

/// Brings a database's schema up to date, one ordered SQL script at a time.
///
/// Compatible with the legacy Rust runner: `PRAGMA user_version` holds the number of scripts applied,
/// each script commits together with its version bump, and a database written by a newer app is refused.
///
/// Unlike the Rust runner, the version is read inside each script's transaction, which is opened with
/// `BEGIN IMMEDIATE` and so holds SQLite's write lock from its first statement. When two processes
/// upgrade the same file at once, the second waits for the lock, then sees the new version and applies
/// nothing, instead of running the same script twice and failing.
struct Migrator: Sendable {
    /// Script `i` (counted from 0) moves the schema from version `i` to version `i + 1`.
    let migrations: [String]

    var supportedVersion: Int { migrations.count }

    /// Applies every script the database has not seen yet.
    /// - Returns: The versions applied, in order; empty when the schema was already current.
    @discardableResult
    func migrate(_ writer: some DatabaseWriter) throws -> [Int] {
        try writer.barrierWriteWithoutTransaction { db in
            var applied: [Int] = []
            while let version = try applyNextScript(db) {
                logger.info("Applied migration \(version)")
                applied.append(version)
            }
            return applied
        }
    }

    /// Applies the script after the current version, if any, and returns the new version.
    private func applyNextScript(_ db: Database) throws -> Int? {
        var appliedVersion: Int?
        try db.inTransaction(.immediate) {
            let current = try Self.userVersion(db)
            guard current <= supportedVersion else {
                throw CratesError.schemaTooNew(found: current, supported: supportedVersion)
            }
            // Only a foreign tool sets a negative version. Rust would silently skip every script; refuse instead.
            guard current >= 0 else {
                throw CratesError.invalidInput("Unexpected schema version \(current)")
            }
            guard current < supportedVersion else { return .commit }
            try db.execute(sql: migrations[current])
            // A PRAGMA value can't be a bound parameter; the version is our own integer.
            try db.execute(sql: "PRAGMA user_version = \(current + 1)")
            appliedVersion = current + 1
            return .commit
        }
        return appliedVersion
    }

    static func userVersion(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
    }
}

extension Migrator {
    /// `app.db`: the library registry and app-wide preferences.
    static let app = Migrator(bundledScriptsNamed: "app")

    /// `library.db`: one per library.
    static let library = Migrator(bundledScriptsNamed: "library")

    /// Loads `<prefix>-0001.sql`, `<prefix>-0002.sql`, … from the package's `Migrations` folder.
    private init(bundledScriptsNamed prefix: String) {
        var scripts: [String] = []
        while let url = Bundle.module.url(
            forResource: String(format: "%@-%04d", prefix, scripts.count + 1),
            withExtension: "sql",
            subdirectory: "Migrations"
        ) {
            // The scripts ship inside the package, so failing to read one is a build error, not a runtime condition.
            guard let sql = try? String(contentsOf: url, encoding: .utf8) else {
                fatalError("Unreadable migration script \(url.lastPathComponent)")
            }
            scripts.append(sql)
        }
        precondition(!scripts.isEmpty, "No migration scripts named \(prefix)-*.sql")
        self.init(migrations: scripts)
    }
}
