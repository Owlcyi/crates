import Foundation
import GRDB
import Testing
@testable import CratesCore

/// Every test works in a fresh temporary data directory.
struct LibraryRegistryTests {
    // MARK: Listing and creating

    @Test func emptyRegistryListsNothing() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            #expect(try registry.listLibraries().libraries.isEmpty)
            #expect(FileManager.default.fileExists(atPath: folder.appending(path: "app.db").path))
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "libraries").path).isEmpty)
        }
    }

    @Test func createdLibraryHasTheLegacyLayoutAndMetadata() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            let library = try registry.createLibrary(named: "  Photos  ")
            #expect(library.name == "Photos")
            #expect(library.status == .available(fileCount: 0, tagCount: 0))

            let idString = library.id.uuidString.lowercased()
            let directory = folder.appending(path: "libraries/\(idString)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains("thumbs"))

            let databaseURL = directory.appending(path: "library.db")
            let meta = try DatabaseQueue(path: databaseURL.path).read { db in
                try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT key, value FROM meta").map {
                    (try $0.decode(String.self, forColumn: "key"), try $0.decode(String.self, forColumn: "value"))
                })
            }
            #expect(meta == ["library_id": idString, "created_at": String(library.createdAt.unixMilliseconds)])

            let registered = try DatabaseQueue(path: folder.appending(path: "app.db").path).read { db in
                try Row.fetchOne(db, sql: "SELECT id, name, created_at, last_opened_at FROM libraries")
            }
            #expect(registered?["id"] == idString)
            #expect(registered?["name"] == "Photos")
            #expect(registered?["created_at"] == library.createdAt.unixMilliseconds)
            #expect(registered?["last_opened_at"] == nil as Int64?)
        }
    }

    @Test func listsLibrariesMostRecentlyUsedFirst() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            let older = try registry.createLibrary(named: "Older")
            try await Task.sleep(for: .milliseconds(5)) // distinct created_at values
            let newer = try registry.createLibrary(named: "Newer")
            #expect(try registry.listLibraries().libraries.map(\.id) == [newer.id, older.id])

            // Opening alone doesn't count as use; the first change does.
            try await Task.sleep(for: .milliseconds(5))
            let opened = try registry.openLibrary(id: older.id)
            #expect(try registry.listLibraries().libraries.map(\.id) == [newer.id, older.id])
            _ = try await opened.addRoot(at: folder.appending(path: "libraries", directoryHint: .isDirectory))
            #expect(try registry.listLibraries().libraries.map(\.id) == [older.id, newer.id])
        }
    }

    @Test func idsNamesAndTimesSurviveReopeningTheRegistry() async throws {
        try await withTemporaryFolder { folder in
            // Decomposed "é" (e + U+0301) must come back byte for byte: names are not normalised.
            let names = ["Café ☕️", "Cafe\u{301} decomposed", "Archive 2026"]
            let created = try LibraryRegistry(dataDirectory: folder).then { registry in
                try names.map { try registry.createLibrary(named: $0) }
            }
            let listed = try LibraryRegistry(dataDirectory: folder).listLibraries().libraries
            #expect(Set(listed) == Set(created))
            #expect(Set(listed.map { Array($0.name.unicodeScalars) }) == Set(names.map { Array($0.unicodeScalars) }))
        }
    }

    // MARK: Validation

    @Test(arguments: ["", "   ", "\n\t", String(repeating: "a", count: 121), String(repeating: "👨‍👩‍👧", count: 25)])
    func rejectsInvalidNames(name: String) async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            #expect(throws: CratesError.self) { try registry.createLibrary(named: name) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "libraries").path).isEmpty)
        }
    }

    /// 120 Unicode scalars is the limit, counted as Rust counts `chars()`, not as `String.count` does.
    @Test func nameLengthIsCountedInUnicodeScalars() throws {
        #expect(try LibraryRegistry.validatedName(String(repeating: "a", count: 120)).count == 120)
        let family = "👨‍👩‍👧" // 1 character, 5 scalars
        #expect(try LibraryRegistry.validatedName(String(repeating: family, count: 24)).count == 24) // 120 scalars
        #expect(throws: CratesError.invalidInput("library name is longer than 120 characters")) {
            try LibraryRegistry.validatedName(String(repeating: family, count: 25)) // 25 characters, 125 scalars
        }
    }

    @Test(arguments: ["../../etc", "not-a-uuid", "", "46F5D766-F602-46E9-A1B7-A09C7FDE8F2E", "{46f5d766-f602-46e9-a1b7-a09c7fde8f2e}"])
    func rejectsIdsTheLegacyAppNeverWrites(id: String) throws {
        #expect(throws: CratesError.invalidInput("bad library id: \(id)")) { try LibraryRegistry.libraryID(id) }
    }

    @Test func aRegistryRowWithABadIdIsReportedAlongsideTheValidLibraries() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            let fine = try registry.createLibrary(named: "Fine")
            try DatabaseQueue(path: folder.appending(path: "app.db").path).write { db in
                try db.execute(sql: """
                    INSERT INTO libraries(id, name, created_at) VALUES ('../../etc', 'Evil', 0);
                    INSERT INTO libraries(id, name, created_at) VALUES ('\(UUID().uuidString.lowercased())', 'Bad time', 'yesterday');
                    """)
            }
            let listing = try registry.listLibraries()
            #expect(listing.libraries.map(\.id) == [fine.id])
            #expect(Set(listing.unreadableEntries.compactMap(\.name)) == ["Evil", "Bad time"])
            let evil = try #require(listing.unreadableEntries.first { $0.name == "Evil" })
            #expect(evil.rawID == "\"../../etc\"")
            #expect(evil.reason == "Invalid input: bad library id: ../../etc")
        }
    }

    // MARK: Missing, corrupted and incompatible libraries

    @Test func aMissingLibraryDatabaseIsReportedAndNotRecreated() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            let library = try registry.createLibrary(named: "Gone")
            let databaseURL = registry.libraryDatabaseURL(for: library.id)
            try FileManager.default.removeItem(at: databaseURL)

            #expect(try registry.listLibraries().libraries.map(\.status) == [.missing])
            #expect(throws: CratesError.libraryDatabaseMissing(library.id.uuidString.lowercased())) {
                try registry.openLibrary(id: library.id)
            }
            #expect(!FileManager.default.fileExists(atPath: databaseURL.path))
        }
    }

    @Test(arguments: [Data(), Data("this is not a database".utf8), Data(repeating: 0xAB, count: 8192)])
    func aCorruptedLibraryDatabaseIsReportedAndLeftAlone(contents: Data) async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            let library = try registry.createLibrary(named: "Broken")
            let databaseURL = registry.libraryDatabaseURL(for: library.id)
            try Self.removeDatabaseFiles(at: databaseURL)
            try contents.write(to: databaseURL)

            let status = try #require(try registry.listLibraries().libraries.first?.status)
            guard case .unreadable = status else {
                Issue.record("Expected .unreadable, got \(status)")
                return
            }
            let error = #expect(throws: CratesError.self) { try registry.openLibrary(id: library.id) }
            guard case .libraryDatabaseUnreadable = error else {
                Issue.record("Expected .libraryDatabaseUnreadable, got \(String(describing: error))")
                return
            }
            #expect(try Data(contentsOf: databaseURL) == contents)
        }
    }

    @Test func aLibraryFromANewerAppIsReportedAndRefused() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            let library = try registry.createLibrary(named: "Future")
            let databaseURL = registry.libraryDatabaseURL(for: library.id)
            try DatabaseQueue(path: databaseURL.path).writeWithoutTransaction {
                try $0.execute(sql: "PRAGMA user_version = 3")
            }

            #expect(try registry.listLibraries().libraries.map(\.status) == [.newerSchema(found: 3, supported: 2)])
            #expect(throws: CratesError.schemaTooNew(found: 3, supported: 2)) { try registry.openLibrary(id: library.id) }
            #expect(try DatabaseQueue(path: databaseURL.path).read(Migrator.userVersion) == 3)
        }
    }

    // MARK: Listing is side-effect free

    @Test func listingChangesNoVersionSchemaOrData() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            let library = try registry.createLibrary(named: "Busy")
            let databaseURL = registry.libraryDatabaseURL(for: library.id)
            do {
                let pool = try DatabaseFactory.openLibraryDatabase(at: databaseURL)
                try pool.write(Self.insertSampleData)
                try pool.close()
            }
            let appBefore = try DatabaseSnapshot(folder.appending(path: "app.db"))
            let libraryBefore = try DatabaseSnapshot(databaseURL)

            let listed = try registry.listLibraries().libraries
            #expect(listed.map(\.status) == [.available(fileCount: 2, tagCount: 1)])

            #expect(try DatabaseSnapshot(folder.appending(path: "app.db")) == appBefore)
            #expect(try DatabaseSnapshot(databaseURL) == libraryBefore)
        }
    }

    /// A version 1 library (before the legacy M1 migration) is counted but not upgraded by listing.
    @Test func listingDoesNotMigrateAnOlderLibrary() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            let library = try registry.createLibrary(named: "Old")
            let databaseURL = registry.libraryDatabaseURL(for: library.id)
            try Self.removeDatabaseFiles(at: databaseURL)
            let version1 = Migrator(migrations: Array(Migrator.library.migrations.prefix(1)))
            try version1.migrate(DatabaseFactory.openLibraryDatabase(at: databaseURL))

            #expect(try registry.listLibraries().libraries.map(\.status) == [.available(fileCount: 0, tagCount: 0)])
            #expect(try DatabaseQueue(path: databaseURL.path).read(Migrator.userVersion) == 1)

            _ = try registry.openLibrary(id: library.id)
            #expect(try DatabaseQueue(path: databaseURL.path).read(Migrator.userVersion) == 2)
        }
    }

    // MARK: Opening and renaming

    @Test func createdLibraryOpensWithTheFactory() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            let library = try registry.createLibrary(named: "Photos")
            let pool = try DatabaseFactory.openLibraryDatabase(at: registry.libraryDatabaseURL(for: library.id))
            #expect(try Migrator.library.migrate(pool) == [])
            #expect(try pool.read(ConnectionSettings.init) == .legacy)
            #expect(try pool.read(tableNames) == MigratorTests.libraryTables)
        }
    }

    @Test func theFirstChangeRecordsTheTimeAndUnknownIdsAreNotFound() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            let library = try registry.createLibrary(named: "Photos")
            let opened = try registry.openLibrary(id: library.id)
            #expect(opened.summary.lastOpenedAt == nil)
            #expect(opened.summary.createdAt == library.createdAt)
            #expect(try registry.listLibraries().libraries == [opened.summary])
            let before = Date.now.addingTimeInterval(-1)
            _ = try await opened.addRoot(at: folder.appending(path: "libraries", directoryHint: .isDirectory))
            let recorded = try #require(try registry.listLibraries().libraries.first?.lastOpenedAt)
            #expect(recorded >= before)

            let unknown = UUID()
            #expect(throws: CratesError.libraryNotFound(unknown.uuidString.lowercased())) {
                try registry.openLibrary(id: unknown)
            }
        }
    }

    @Test func renamingValidatesAndPersists() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            let library = try registry.createLibrary(named: "Photos")
            try registry.renameLibrary(id: library.id, to: "  Archive ")
            #expect(try registry.listLibraries().libraries.map(\.name) == ["Archive"])
            #expect(throws: CratesError.invalidInput("library name can't be empty")) {
                try registry.renameLibrary(id: library.id, to: " ")
            }
            #expect(throws: CratesError.libraryNotFound(UUID.zero.uuidString.lowercased())) {
                try registry.renameLibrary(id: .zero, to: "Other")
            }
        }
    }

    @Test func aFailedCreationLeavesNoFolderBehind() async throws {
        try await withTemporaryFolder { folder in
            let registry = try LibraryRegistry(dataDirectory: folder)
            // Break the registry table so the last step of creation fails.
            try DatabaseQueue(path: folder.appending(path: "app.db").path).write {
                try $0.execute(sql: "DROP TABLE libraries")
            }
            #expect(throws: DatabaseError.self) { try registry.createLibrary(named: "Doomed") }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "libraries").path).isEmpty)
        }
    }

    @Test func defaultDataDirectoryIsTheLegacyOne() {
        #expect(LibraryRegistry.defaultDataDirectory.path.hasSuffix("/Library/Application Support/dev.filelibrary.desktop"))
    }

    @Test func millisecondsRoundTripExactly() {
        for milliseconds: Int64 in [0, 1, 999, 1_734_123_456_789, 1_765_708_800_001] {
            #expect(Date(unixMilliseconds: milliseconds).unixMilliseconds == milliseconds)
        }
    }

    // MARK: Helpers

    static func insertSampleData(_ db: Database) throws {
        try db.execute(sql: """
            INSERT INTO roots (id, rel_path, added_at) VALUES (1, 'Photos', 0);
            INSERT INTO files (root_id, rel_path, name, added_at) VALUES (1, 'a.jpg', 'a.jpg', 0), (1, 'b.png', 'b.png', 0);
            INSERT INTO tags (id, name, created_at) VALUES (1, 'Holiday', 0);
            """)
    }

    static func removeDatabaseFiles(at url: URL) throws {
        for suffix in ["", "-wal", "-shm"] {
            let path = url.path + suffix
            if FileManager.default.fileExists(atPath: path) {
                try FileManager.default.removeItem(atPath: path)
            }
        }
    }
}

/// Everything about a closed database file that listing must not change.
struct DatabaseSnapshot: Equatable {
    var bytes: Data
    var userVersion: Int
    var schema: [String]
    var rows: [String]

    /// Reads a copy, so taking the snapshot can't touch the file (a read-only open of a WAL
    /// database also fails when its `-shm` file is missing).
    init(_ url: URL) throws {
        bytes = try Data(contentsOf: url)
        let copy = FileManager.default.temporaryDirectory.appending(path: "CratesSnapshot-\(UUID().uuidString).db")
        try FileManager.default.copyItem(at: url, to: copy)
        if FileManager.default.fileExists(atPath: url.path + "-wal") {
            try FileManager.default.copyItem(atPath: url.path + "-wal", toPath: copy.path + "-wal")
        }
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: copy.path + suffix) }
        }
        let queue = try DatabaseQueue(path: copy.path)
        defer { try? queue.close() }
        (userVersion, schema, rows) = try queue.read { db in
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM pragma_table_list
                WHERE schema = 'main' AND type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name
                """)
            let rows = try tables.flatMap { table in
                try Row.fetchAll(db, sql: "SELECT * FROM \(table)").map { "\(table): \($0)" }.sorted()
            }
            return (try Migrator.userVersion(db), try schemaObjects(db), rows)
        }
    }
}

extension UUID {
    static let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
}

extension LibraryRegistry {
    /// Runs `body` with the registry; for chaining in tests.
    func then<T>(_ body: (LibraryRegistry) throws -> T) rethrows -> T { try body(self) }
}
