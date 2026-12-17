import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Backups are the safety net for every write Crates makes to a database the Tauri app created.
/// All databases here are made up and live in temporary folders.
struct DatabaseBackupTests {
    static let start = Date(timeIntervalSince1970: 1_797_000_000)

    // MARK: Making backups

    /// The reason for using SQLite's backup API: committed rows that are still only in the `-wal`
    /// file are in the backup, while copying `library.db` alone would lose them.
    @Test func aBackupIncludesRowsStillInTheWriteAheadLog() async throws {
        try await withTemporaryFolder { folder in
            let databaseURL = folder.appending(path: "library.db")
            let pool = try DatabaseFactory.openLibraryDatabase(at: databaseURL)
            try Migrator.library.migrate(pool)
            try await pool.write(LibraryRegistryTests.insertSampleData)
            // The pool stays open, so nothing has been checkpointed into library.db yet.
            let walSize = try FileManager.default.attributesOfItem(atPath: databaseURL.path + "-wal")[.size] as? Int
            #expect((walSize ?? 0) > 0)

            let naiveCopy = folder.appending(path: "naive.db")
            try FileManager.default.copyItem(at: databaseURL, to: naiveCopy)
            #expect(try Self.fileCount(naiveCopy) == nil) // schema and rows are all in the WAL

            let backup = try DatabaseBackup.makeBackup(of: databaseURL, in: folder.appending(path: "backups"), prefix: "library", now: Self.start)
            #expect(backup.lastPathComponent == "library-20261211-144000Z.db")
            #expect(try Self.fileCount(backup) == 2)
            #expect(try Self.userVersion(backup) == 2)
            try pool.close()
        }
    }

    /// A backup is a single self-contained file: it opens without `-wal`/`-shm` and is not in WAL mode.
    @Test func aBackupIsAStandaloneFile() async throws {
        try await withTemporaryFolder { folder in
            let databaseURL = try Self.makeLibrary(in: folder)
            let backups = folder.appending(path: "backups")
            let backup = try DatabaseBackup.makeBackup(of: databaseURL, in: backups, prefix: "library", now: Self.start)
            #expect(try FileManager.default.contentsOfDirectory(atPath: backups.path) == [backup.lastPathComponent])
            let mode = try DatabaseQueue(path: backup.path).read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }
            #expect(mode == "delete")
        }
    }

    /// Two backups in the same second get different names; nothing is overwritten.
    @Test func backupsNeverOverwriteEachOther() async throws {
        try await withTemporaryFolder { folder in
            let databaseURL = try Self.makeLibrary(in: folder)
            let backups = folder.appending(path: "backups")
            let first = try DatabaseBackup.makeBackup(of: databaseURL, in: backups, prefix: "library", now: Self.start)
            let firstBytes = try Data(contentsOf: first)
            try DatabaseQueue(path: databaseURL.path).write { try $0.execute(sql: "INSERT INTO tags (name, created_at) VALUES ('Later', 1)") }
            let second = try DatabaseBackup.makeBackup(of: databaseURL, in: backups, prefix: "library", now: Self.start)
            let third = try DatabaseBackup.makeBackup(of: databaseURL, in: backups, prefix: "library", now: Self.start)

            #expect(first.lastPathComponent == "library-20261211-144000Z.db")
            #expect(second.lastPathComponent == "library-20261211-144000Z-2.db")
            #expect(third.lastPathComponent == "library-20261211-144000Z-3.db")
            #expect(try Data(contentsOf: first) == firstBytes)
            #expect(DatabaseBackup.backups(in: backups, prefix: "library") == [first, second, third])
        }
    }

    @Test func aRecentBackupIsReusedAndAnOldOneIsNot() async throws {
        try await withTemporaryFolder { folder in
            let databaseURL = try Self.makeLibrary(in: folder)
            let backups = folder.appending(path: "backups")
            let first = try DatabaseBackup.ensureRecentBackup(of: databaseURL, in: backups, prefix: "library", now: Self.start)
            let soon = try DatabaseBackup.ensureRecentBackup(of: databaseURL, in: backups, prefix: "library", now: Self.start + 23 * 3600)
            let later = try DatabaseBackup.ensureRecentBackup(of: databaseURL, in: backups, prefix: "library", now: Self.start + 25 * 3600)
            #expect(soon == first)
            #expect(later != first)
            #expect(DatabaseBackup.backups(in: backups, prefix: "library") == [first, later])
        }
    }

    /// A file that is not a database can't be backed up: the error says so and no partial copy remains.
    @Test(arguments: [Data("not a database, just text".utf8), Data(repeating: 0xAB, count: 8192)])
    func aDamagedDatabaseFailsWithoutLeavingAnything(contents: Data) async throws {
        try await withTemporaryFolder { folder in
            let databaseURL = folder.appending(path: "library.db")
            try contents.write(to: databaseURL)
            let backups = folder.appending(path: "backups")
            #expect {
                try DatabaseBackup.makeBackup(of: databaseURL, in: backups, prefix: "library")
            } throws: { error in
                guard case CratesError.backupFailed(let path, _) = error else { return false }
                return path == databaseURL.path
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: backups.path) == [])
            #expect(try Data(contentsOf: databaseURL) == contents)
        }
    }

    @Test func aMissingDatabaseIsNotCreatedByBackingItUp() async throws {
        try await withTemporaryFolder { folder in
            let databaseURL = folder.appending(path: "library.db")
            #expect(throws: CratesError.self) {
                try DatabaseBackup.makeBackup(of: databaseURL, in: folder.appending(path: "backups"), prefix: "library")
            }
            #expect(!FileManager.default.fileExists(atPath: databaseURL.path))
        }
    }

    /// Partial files from an interrupted backup and unrelated files are never mistaken for backups.
    @Test func onlyFinishedBackupsAreListed() async throws {
        try await withTemporaryFolder { folder in
            for name in ["library-1B2C.partial", "library-20261211-144000Z.db-journal", "library-notes.db", "app-20261211-144000Z.db", "library-20261211-144000Z.db"] {
                try Data().write(to: folder.appending(path: name))
            }
            #expect(DatabaseBackup.backups(in: folder, prefix: "library").map(\.lastPathComponent) == ["library-20261211-144000Z.db"])
        }
    }

    // MARK: Restoring

    @Test func restoringPutsTheBackupBackAndKeepsTheReplacedFiles() async throws {
        try await withTemporaryFolder { folder in
            let databaseURL = try Self.makeLibrary(in: folder)
            let backups = folder.appending(path: "backups")
            let backup = try DatabaseBackup.makeBackup(of: databaseURL, in: backups, prefix: "library", now: Self.start)

            // Something goes wrong after the backup: a file row is lost.
            try DatabaseQueue(path: databaseURL.path).write { try $0.execute(sql: "DELETE FROM files WHERE name = 'a.jpg'") }
            #expect(try Self.fileCount(databaseURL) == 1)

            try DatabaseBackup.restore(backup, to: databaseURL, now: Self.start + 60)
            #expect(try Self.fileCount(databaseURL) == 2)
            #expect(try Self.userVersion(databaseURL) == 2)
            #expect(FileManager.default.fileExists(atPath: backup.path)) // the backup itself is kept

            let replacedFolders = try FileManager.default.contentsOfDirectory(atPath: backups.path).filter { $0.hasPrefix("replaced-20261211-144100Z-") }
            try #require(replacedFolders.count == 1)
            let replaced = backups.appending(path: replacedFolders[0]).appending(path: "library.db")
            #expect(try Self.fileCount(replaced) == 1) // the damaged state is kept too, not deleted

            // The restored database opens normally and is still a WAL library for both apps.
            let pool = try DatabaseFactory.openLibraryDatabase(at: databaseURL)
            #expect(try Migrator.library.migrate(pool) == [])
            #expect(try pool.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") } == "wal")
            try pool.close()
        }
    }

    @Test func aDamagedBackupIsNotRestored() async throws {
        try await withTemporaryFolder { folder in
            let databaseURL = try Self.makeLibrary(in: folder)
            let before = try Data(contentsOf: databaseURL)
            let backup = folder.appending(path: "backups/library-20261211-144000Z.db")
            try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("garbage".utf8).write(to: backup)
            #expect(throws: (any Error).self) { try DatabaseBackup.restore(backup, to: databaseURL) }
            #expect(try Data(contentsOf: databaseURL) == before)
        }
    }

    // MARK: The registry backs up before writing

    /// Reopening the registry only reads `app.db`; its first change backs it up first.
    @Test func reopeningTheRegistryWritesNothingUntilItsFirstChange() async throws {
        try await withTemporaryFolder { folder in
            let backups = folder.appending(path: "backups")
            let appURL = folder.appending(path: "app.db")
            let library = try LibraryRegistry(dataDirectory: folder).createLibrary(named: "Photos")
            #expect(DatabaseBackup.backups(in: backups, prefix: "app").isEmpty) // a new app.db has nothing to lose
            let before = try DatabaseSnapshot(appURL)

            let registry = try LibraryRegistry(dataDirectory: folder)
            _ = try registry.listLibraries()
            #expect(try DatabaseSnapshot(appURL) == before)
            #expect(!FileManager.default.fileExists(atPath: backups.path))

            try registry.renameLibrary(id: library.id, to: "Pictures")
            let appBackups = DatabaseBackup.backups(in: backups, prefix: "app")
            try #require(appBackups.count == 1)
            let names = try DatabaseQueue(path: appBackups[0].path).read { try String.fetchAll($0, sql: "SELECT name FROM libraries") }
            #expect(names == ["Photos"])
            #expect(try registry.listLibraries().libraries.map(\.name) == ["Pictures"])
        }
    }

    /// A library at the current schema opens even when no backup could be made, since opening
    /// writes nothing; its first change then fails before writing, and succeeds once a backup can be made.
    @Test func aFailedBackupStopsTheFirstChangeBeforeAnyWrite() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            let created = try registry.createLibrary(named: "Current")
            let databaseURL = registry.libraryDatabaseURL(for: created.id)
            let backups = registry.libraryDirectory(for: created.id).appending(path: "backups")
            try Data().write(to: backups) // a file where the folder should be: every backup fails
            let before = try DatabaseSnapshot(databaseURL)

            let library = try registry.openLibrary(id: created.id)
            let content = folder.appending(path: "libraries", directoryHint: .isDirectory)
            await #expect {
                _ = try await library.addRoot(at: content)
            } throws: { error in
                guard case CratesError.backupFailed = error else { return false }
                return true
            }
            let after = try DatabaseSnapshot(databaseURL)
            #expect(after.schema == before.schema && after.rows == before.rows)
            #expect(try registry.listLibraries().libraries.first?.lastOpenedAt == nil)

            try FileManager.default.removeItem(at: backups)
            _ = try await library.addRoot(at: content)
            #expect(DatabaseBackup.backups(in: backups, prefix: "library").count == 1)
            #expect(try await library.roots().count == 1)
        }
    }

    /// The 2026-12-14 incident, replayed on a copy: a library whose `-wal` still holds committed
    /// changes. Opening it, reading it and listing the libraries leave every byte of `app.db`,
    /// `library.db` and both `-wal` files as they were, write no backup, and see the changes.
    @Test func openingAndReadingWriteNothingEvenWithChangesInTheWAL() async throws {
        try await withTemporaryFolder { folder in
            let source = folder.appending(path: "source", directoryHint: .isDirectory)
            let registry = try LibraryRegistry(dataDirectory: source)
            let created = try registry.createLibrary(named: "Busy")
            let library = try registry.openLibrary(id: created.id)
            _ = try await library.addRoot(at: folder)
            // Copied while the writer is open, so committed changes are still in the -wal files.
            let copy = folder.appending(path: "copy", directoryHint: .isDirectory)
            try FileManager.default.copyItem(at: source, to: copy)
            try? FileManager.default.removeItem(at: copy.appending(path: "backups"))
            try? FileManager.default.removeItem(at: copy.appending(path: "libraries/\(created.id.storageString)/backups"))
            let files = ["app.db", "app.db-wal", "libraries/\(created.id.storageString)/library.db",
                         "libraries/\(created.id.storageString)/library.db-wal"].map { copy.appending(path: $0) }
            let walSize = try #require(try files[3].resourceValues(forKeys: [.fileSizeKey]).fileSize)
            #expect(walSize > 0)
            let before = try files.map { try Data(contentsOf: $0) }

            let reopened = try LibraryRegistry(dataDirectory: copy)
            let listed = try reopened.listLibraries().libraries
            let opened = try reopened.openLibrary(id: created.id)
            #expect(try await opened.roots().count == 1) // the change in the WAL is seen
            _ = try await opened.statistics()
            #expect(listed.first?.lastOpenedAt == opened.summary.lastOpenedAt)

            #expect(try files.map { try Data(contentsOf: $0) } == before)
            #expect(!FileManager.default.fileExists(atPath: copy.appending(path: "backups").path))
            #expect(!FileManager.default.fileExists(atPath: copy.appending(path: "libraries/\(created.id.storageString)/backups").path))
        }
    }

    /// The backup holds the library as it was before Crates migrated it.
    @Test func openingALibraryBacksItUpBeforeMigrating() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            let library = try registry.createLibrary(named: "Old")
            let databaseURL = registry.libraryDatabaseURL(for: library.id)
            try LibraryRegistryTests.removeDatabaseFiles(at: databaseURL)
            let version1 = Migrator(migrations: Array(Migrator.library.migrations.prefix(1)))
            try version1.migrate(DatabaseFactory.openLibraryDatabase(at: databaseURL))

            let opened = try registry.openLibrary(id: library.id)
            let backups = DatabaseBackup.backups(in: registry.libraryDirectory(for: library.id).appending(path: "backups"), prefix: "library")
            try #require(backups.count == 1)
            #expect(try Self.userVersion(backups[0]) == 1)
            #expect(try opened.database.read(Migrator.userVersion) == 2)
        }
    }

    /// When no backup can be made, the library is not opened and its database is not changed.
    @Test func aFailedBackupStopsOpeningBeforeAnyWrite() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            let library = try registry.createLibrary(named: "Old")
            let databaseURL = registry.libraryDatabaseURL(for: library.id)
            try LibraryRegistryTests.removeDatabaseFiles(at: databaseURL)
            let version1 = Migrator(migrations: Array(Migrator.library.migrations.prefix(1)))
            try version1.migrate(DatabaseFactory.openLibraryDatabase(at: databaseURL))
            // A file where the backups folder should be makes every backup fail.
            try Data().write(to: registry.libraryDirectory(for: library.id).appending(path: "backups"))
            let before = try DatabaseSnapshot(databaseURL)
            let lastOpened = try registry.listLibraries().libraries.first?.lastOpenedAt

            #expect {
                try registry.openLibrary(id: library.id)
            } throws: { error in
                guard case CratesError.backupFailed = error else { return false }
                return true
            }
            let after = try DatabaseSnapshot(databaseURL)
            #expect(after.userVersion == 1)
            #expect(after.schema == before.schema && after.rows == before.rows)
            #expect(try registry.listLibraries().libraries.first?.lastOpenedAt == lastOpened)
        }
    }

    // MARK: Helpers

    static func makeLibrary(in folder: URL) throws -> URL {
        let databaseURL = folder.appending(path: "library.db")
        let pool = try DatabaseFactory.openLibraryDatabase(at: databaseURL)
        try Migrator.library.migrate(pool)
        try pool.write(LibraryRegistryTests.insertSampleData)
        try pool.close()
        return databaseURL
    }

    /// Rows in `files`, or nil when the table doesn't exist.
    static func fileCount(_ url: URL) throws -> Int? {
        try DatabaseQueue(path: url.path).read { db in
            try db.tableExists("files") ? try Int.fetchOne(db, sql: "SELECT count(*) FROM files") : nil
        }
    }

    static func userVersion(_ url: URL) throws -> Int {
        try DatabaseQueue(path: url.path).read(Migrator.userVersion)
    }
}
