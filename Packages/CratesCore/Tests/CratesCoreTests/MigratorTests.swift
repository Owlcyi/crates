import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Every test uses an in-memory database.
struct MigratorTests {
    static let libraryTables: Set<String> = [
        "volumes", "roots", "files", "tags", "tag_aliases", "tag_edges", "tag_closure", "file_tags",
        "field_defs", "field_values", "collections", "collection_items", "fts_names", "fts_content",
        "thumbs", "sidecar_settings", "file_op_log", "meta",
    ]

    @Test func freshAppDatabaseReachesVersion1() throws {
        let queue = try DatabaseQueue()
        #expect(try Migrator.app.migrate(queue) == [1])
        #expect(try queue.read(Migrator.userVersion) == 1)
        #expect(try queue.read(tableNames) == ["libraries", "prefs"])
    }

    @Test func freshLibraryDatabaseReachesVersion2() throws {
        let queue = try DatabaseQueue()
        #expect(try Migrator.library.migrate(queue) == [1, 2])
        #expect(try queue.read(Migrator.userVersion) == 2)
        #expect(try queue.read(tableNames) == Self.libraryTables)
        // Version 2's additions.
        let rootColumns = try queue.read { try $0.columns(in: "roots").map(\.name) }
        #expect(rootColumns.contains("last_scanned_at"))
        let fileIndexes = try queue.read { try Set($0.indexes(on: "files").map(\.name)) }
        #expect(fileIndexes.isSuperset(of: ["files_by_status", "files_by_name", "files_by_size"]))
    }

    @Test func runningAgainChangesNothing() throws {
        let queue = try DatabaseQueue()
        try Migrator.library.migrate(queue)
        let before = try queue.read(schemaObjects)
        #expect(try Migrator.library.migrate(queue) == [])
        #expect(try queue.read(schemaObjects) == before)
    }

    /// A library created before version 2 shipped is upgraded in place and keeps its rows.
    @Test func upgradesAVersion1LibraryAndKeepsItsData() throws {
        let queue = try DatabaseQueue()
        let version1Only = Migrator(migrations: Array(Migrator.library.migrations.prefix(1)))
        try version1Only.migrate(queue)
        try queue.write { db in
            try db.execute(sql: "INSERT INTO roots (id, rel_path, added_at) VALUES (1, 'Photos', 0)")
            try db.execute(sql: "INSERT INTO files (root_id, rel_path, name, added_at) VALUES (1, 'a.jpg', 'a.jpg', 0)")
        }

        #expect(try Migrator.library.migrate(queue) == [2])

        let fresh = try DatabaseQueue()
        try Migrator.library.migrate(fresh)
        let upgraded = try queue.read(schemaObjects)
        #expect(try upgraded == fresh.read(schemaObjects))
        #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM files") } == 1)
        let lastScanned = try queue.read { try Row.fetchOne($0, sql: "SELECT last_scanned_at FROM roots") }
        #expect(lastScanned?["last_scanned_at"] == nil as Int?)
    }

    /// A newer app has added a version 3; this build must leave that database untouched.
    @Test func refusesADatabaseFromANewerApp() throws {
        let queue = try DatabaseQueue()
        let newerApp = Migrator(migrations: Migrator.library.migrations + ["CREATE TABLE future (x);"])
        try newerApp.migrate(queue)
        let before = try queue.read(schemaObjects)

        #expect(throws: CratesError.schemaTooNew(found: 3, supported: 2)) {
            try Migrator.library.migrate(queue)
        }
        #expect(try queue.read(Migrator.userVersion) == 3)
        #expect(try queue.read(schemaObjects) == before)
    }

    @Test func refusesANegativeVersion() throws {
        let queue = try DatabaseQueue()
        try queue.writeWithoutTransaction { try $0.execute(sql: "PRAGMA user_version = -1") }
        #expect(throws: CratesError.self) { try Migrator.library.migrate(queue) }
        #expect(try queue.read(tableNames).isEmpty)
    }

    /// Two processes upgrade the same file at once. B holds the write lock with every script applied
    /// but not committed; A starts and must wait. When B commits, A finds nothing left to do.
    @Test func concurrentUpgradeAppliesEachScriptOnce() async throws {
        try await withTemporaryFolder { folder in
            let outcome = try Self.raceAgainstAnotherUpgrade(in: folder) { try Migrator.library.migrate($0) }
            #expect(try outcome.get() == [])
        }
    }

    /// Control: the legacy algorithm (read the version first, then lock per script) fails in the
    /// same interleaving, so the test above really exercises the race.
    @Test func legacyReadFirstAlgorithmFailsTheSameRace() async throws {
        try await withTemporaryFolder { folder in
            let outcome = try Self.raceAgainstAnotherUpgrade(in: folder) { queue in
                try queue.barrierWriteWithoutTransaction { db in
                    let current = try Migrator.userVersion(db) // read before taking the lock
                    for (index, sql) in Migrator.library.migrations.enumerated().dropFirst(current) {
                        try db.inTransaction(.immediate) {
                            try db.execute(sql: sql)
                            try db.execute(sql: "PRAGMA user_version = \(index + 1)")
                            return .commit
                        }
                    }
                    return []
                }
            }
            #expect(throws: DatabaseError.self) { try outcome.get() }
        }
    }

    /// Runs `upgrade` on connection A while connection B holds an uncommitted, complete upgrade.
    static func raceAgainstAnotherUpgrade(
        in folder: URL, upgrade: @escaping @Sendable (DatabaseQueue) throws -> [Int]
    ) throws -> Result<[Int], any Error> {
        let path = folder.appending(path: "library.db").path
        let b = try DatabaseQueue(path: path)
        try b.writeWithoutTransaction { try $0.execute(sql: "PRAGMA journal_mode = WAL") }

        // A's busy handler signals as soon as A is blocked on B's lock, then keeps retrying.
        let aIsWaiting = DispatchSemaphore(value: 0)
        var aConfiguration = Configuration()
        aConfiguration.busyMode = .callback { _ in
            aIsWaiting.signal()
            Thread.sleep(forTimeInterval: 0.001)
            return true
        }
        let a = try DatabaseQueue(path: path, configuration: aConfiguration)
        let aOutcome = OutcomeBox()
        let aFinished = DispatchSemaphore(value: 0)

        try b.writeWithoutTransaction { db in
            try db.execute(sql: "BEGIN IMMEDIATE")
            for (index, sql) in Migrator.library.migrations.enumerated() {
                try db.execute(sql: sql)
                try db.execute(sql: "PRAGMA user_version = \(index + 1)")
            }
            DispatchQueue.global().async {
                aOutcome.value = Result { try upgrade(a) }
                aFinished.signal()
            }
            #expect(aIsWaiting.wait(timeout: .now() + 10) == .success, "A never waited for B's lock")
            try db.execute(sql: "COMMIT")
        }
        #expect(aFinished.wait(timeout: .now() + 10) == .success)
        #expect(try b.read(Migrator.userVersion) == 2)
        return try #require(aOutcome.value)
    }

    /// Hands A's result back to the test; written before `aFinished.signal()`, read after `wait()`.
    final class OutcomeBox: @unchecked Sendable {
        var value: Result<[Int], any Error>?
    }

    /// Each script commits on its own: a failure keeps earlier scripts and rolls back only the failing one.
    @Test func failingScriptRollsBackOnlyItself() throws {
        let queue = try DatabaseQueue()
        let migrator = Migrator(migrations: [
            "CREATE TABLE first (x);",
            "CREATE TABLE second (x); CREATE TABLE broken (;",
        ])
        #expect(throws: DatabaseError.self) { try migrator.migrate(queue) }
        #expect(try queue.read(Migrator.userVersion) == 1)
        #expect(try queue.read(tableNames) == ["first"])
    }
}
