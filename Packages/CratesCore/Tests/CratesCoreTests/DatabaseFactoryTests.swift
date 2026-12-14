import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Every test opens files in a fresh temporary folder (a pool can't be in-memory).
struct DatabaseFactoryTests {
    @Test func appDatabaseIsAQueueWithTheLegacySettings() async throws {
        try await withTemporaryFolder { folder in
            // The declared type is the check: this doesn't compile if the factory returns another writer.
            let queue: DatabaseQueue = try DatabaseFactory.openAppDatabase(at: folder.appending(path: "app.db"))
            #expect(try queue.read(ConnectionSettings.init) == .legacy)
        }
    }

    @Test func libraryDatabaseIsAPoolWithTheLegacySettingsOnEveryConnection() async throws {
        try await withTemporaryFolder { folder in
            let pool: DatabasePool = try DatabaseFactory.openLibraryDatabase(at: folder.appending(path: "library.db"))
            #expect(try await pool.writeWithoutTransaction(ConnectionSettings.init) == .legacy)

            // Overlapping reads make the pool open several reader connections; each must be configured.
            let readers = try await withThrowingTaskGroup(of: (String, ConnectionSettings).self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        try await pool.read { db in
                            Thread.sleep(forTimeInterval: 0.1)
                            return (db.description, try ConnectionSettings(db))
                        }
                    }
                }
                return try await group.reduce(into: [String: ConnectionSettings]()) { $0[$1.0] = $1.1 }
            }
            #expect(readers.count > 1, "Only one reader connection was opened: \(readers.keys)")
            for (connection, settings) in readers {
                #expect(settings == .legacy, "\(connection)")
            }
        }
    }

    /// A second connection, standing in for the Tauri app, commits while a pool reader holds its snapshot.
    /// With a rollback journal that commit would wait 5 s for the reader and fail with SQLITE_BUSY.
    @Test func libraryWALLetsAWriterCommitDuringARead() async throws {
        try await withTemporaryFolder { folder in
            let url = folder.appending(path: "library.db")
            let pool = try DatabaseFactory.openLibraryDatabase(at: url)
            try Migrator.library.migrate(pool)
            let otherApp = try DatabaseQueue(path: url.path, configuration: DatabaseFactory.configuration)

            let countBefore = "SELECT COUNT(*) FROM volumes"
            let (seenBefore, seenAfter) = try pool.read { db in
                let before = try Int.fetchOne(db, sql: countBefore)
                try otherApp.write { try $0.execute(sql: "INSERT INTO volumes (uuid) VALUES ('test-volume')") }
                return (before, try Int.fetchOne(db, sql: countBefore))
            }
            #expect(seenBefore == 0)
            #expect(seenAfter == 0, "The reader's snapshot should not see the other connection's commit")
            #expect(try pool.read { try Int.fetchOne($0, sql: countBefore) } == 1)
            #expect(FileManager.default.fileExists(atPath: url.path + "-wal"))
        }
    }

    @Test func foreignKeysAreEnforced() async throws {
        try await withTemporaryFolder { folder in
            let pool = try DatabaseFactory.openLibraryDatabase(at: folder.appending(path: "library.db"))
            try Migrator.library.migrate(pool)

            let error = #expect(throws: DatabaseError.self) {
                try pool.write { try $0.execute(sql: Self.insertFileInRoot99) }
            }
            #expect(error?.extendedResultCode == .SQLITE_CONSTRAINT_FOREIGNKEY)

            // ON DELETE CASCADE only happens when enforcement is on.
            try pool.write { db in
                try db.execute(sql: "INSERT INTO roots (id, rel_path, added_at) VALUES (99, 'Photos', 0)")
                try db.execute(sql: Self.insertFileInRoot99)
            }
            try pool.write { try $0.execute(sql: "DELETE FROM roots WHERE id = 99") }
            #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM files") } == 0)
        }
    }

    /// Control for the test above: SQLite's own default is OFF, so the same insert goes through.
    @Test func withoutEnforcementTheOrphanInsertSucceeds() throws {
        var configuration = Configuration()
        configuration.foreignKeysEnabled = false
        let queue = try DatabaseQueue(configuration: configuration)
        try Migrator.library.migrate(queue)
        try queue.write { try $0.execute(sql: Self.insertFileInRoot99) }
        #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM files") } == 1)
    }

    @Test func openingDoesNotMigrate() async throws {
        try await withTemporaryFolder { folder in
            let app = try DatabaseFactory.openAppDatabase(at: folder.appending(path: "app.db"))
            let library = try DatabaseFactory.openLibraryDatabase(at: folder.appending(path: "library.db"))
            #expect(try app.read(Migrator.userVersion) == 0)
            #expect(try library.read(Migrator.userVersion) == 0)
            #expect(try app.read(tableNames).isEmpty)
            #expect(try library.read(tableNames).isEmpty)
        }
    }

    /// The app's sequence: open, migrate, close; later open again, find nothing to do and the schema unchanged.
    @Test func worksWithMigratorAcrossReopening() async throws {
        try await withTemporaryFolder { folder in
            let appURL = folder.appending(path: "app.db")
            let libraryURL = folder.appending(path: "library.db")

            let app = try DatabaseFactory.openAppDatabase(at: appURL)
            let library = try DatabaseFactory.openLibraryDatabase(at: libraryURL)
            #expect(try Migrator.app.migrate(app) == [1])
            #expect(try Migrator.library.migrate(library) == [1, 2])
            let appSchema = try app.read(schemaObjects)
            let librarySchema = try library.read(schemaObjects)
            try app.close()
            try library.close()

            let reopenedApp = try DatabaseFactory.openAppDatabase(at: appURL)
            let reopenedLibrary = try DatabaseFactory.openLibraryDatabase(at: libraryURL)
            #expect(try Migrator.app.migrate(reopenedApp) == [])
            #expect(try Migrator.library.migrate(reopenedLibrary) == [])
            // Reopening leaves no trace in the schema (GRDB briefly creates and drops a table to seed the WAL file).
            #expect(try reopenedApp.read(schemaObjects) == appSchema)
            #expect(try reopenedLibrary.read(schemaObjects) == librarySchema)
            #expect(try reopenedLibrary.read(ConnectionSettings.init) == .legacy)
        }
    }

    static let insertFileInRoot99 = "INSERT INTO files (root_id, rel_path, name, added_at) VALUES (99, 'a.jpg', 'a.jpg', 0)"
}

/// The five settings of the legacy Rust `db::open`, as one connection reports them.
struct ConnectionSettings: Equatable, Sendable {
    var journalMode: String
    var synchronous: Int // 1 = NORMAL
    var foreignKeys: Bool
    var busyTimeoutMilliseconds: Int
    var tempStore: Int // 2 = MEMORY

    static let legacy = ConnectionSettings(
        journalMode: "wal", synchronous: 1, foreignKeys: true, busyTimeoutMilliseconds: 5000, tempStore: 2
    )
}

extension ConnectionSettings {
    init(_ db: Database) throws {
        func pragma<T: DatabaseValueConvertible>(_ name: String) throws -> T? {
            try T.fetchOne(db, sql: "PRAGMA \(name)")
        }
        self.init(
            journalMode: try pragma("journal_mode") ?? "",
            synchronous: try pragma("synchronous") ?? -1,
            foreignKeys: try pragma("foreign_keys") ?? false,
            busyTimeoutMilliseconds: try pragma("busy_timeout") ?? -1,
            tempStore: try pragma("temp_store") ?? -1
        )
    }
}
