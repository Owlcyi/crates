import Foundation
import GRDB

private let logger = Log.logger("LibraryRegistry")

/// The registry of libraries (`app.db`) and their life cycle: the Swift port of the legacy `AppStore`.
///
/// On-disk layout, shared with the legacy app:
/// ```text
/// <data directory>/app.db
/// <data directory>/libraries/<uuid>/library.db
/// <data directory>/libraries/<uuid>/thumbs/
/// ```
///
/// Every method does blocking file and database work; call them off the main thread.
/// The class is `Sendable` because its state is immutable and `DatabaseQueue` serializes access
/// to `app.db` (the job of the `Mutex<Connection>` in Rust).
public final class LibraryRegistry: Sendable {
    public static let maximumNameLength = 120

    /// Where the legacy app keeps its data: Tauri derives the folder from its bundle identifier.
    /// Outside the App Sandbox this is `~/Library/Application Support/dev.filelibrary.desktop`.
    public static var defaultDataDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "dev.filelibrary.desktop", directoryHint: .isDirectory)
    }

    public let dataDirectory: URL
    private let appDatabase: DatabaseQueue

    /// Opens the registry in `dataDirectory`, creating it on first launch and bringing `app.db`'s
    /// schema up to date, as `AppStore::open` does. An existing `app.db` is backed up first (see
    /// `DatabaseBackup`). Library databases are not touched.
    public init(dataDirectory: URL) throws {
        self.dataDirectory = dataDirectory
        try FileManager.default.createDirectory(
            at: dataDirectory.appending(path: "libraries"), withIntermediateDirectories: true
        )
        let appDatabaseURL = dataDirectory.appending(path: "app.db")
        // Opening for writing can change the file (WAL setup, migrations), so back up an existing registry first.
        if FileManager.default.fileExists(atPath: appDatabaseURL.path) {
            try DatabaseBackup.ensureRecentBackup(
                of: appDatabaseURL, in: dataDirectory.appending(path: "backups"), prefix: "app"
            )
        }
        appDatabase = try DatabaseFactory.openAppDatabase(at: appDatabaseURL)
        try Migrator.app.migrate(appDatabase)
    }

    // MARK: - Listing

    /// All registered libraries, most recently used first, plus any registry rows that couldn't be read.
    ///
    /// Reads `app.db`, then looks inside each `library.db` for its counts. Nothing is migrated or
    /// written by this code, but opening a connection is not a read-only open (see
    /// `DatabaseFactory.openDatabaseForInspection`). A library that can't be read is listed
    /// with a status saying why, and a malformed registry row is reported next to the valid ones.
    /// Only an `app.db` that can't be queried at all makes the call throw.
    public func listLibraries() throws -> LibraryListing {
        let rows = try appDatabase.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, name, created_at, last_opened_at FROM libraries
                ORDER BY COALESCE(last_opened_at, created_at) DESC
                """)
        }
        var listing = LibraryListing(libraries: [], unreadableEntries: [])
        for row in rows {
            do {
                let id = try Self.libraryID(try row.decode(String.self, forColumn: "id"))
                listing.libraries.append(LibrarySummary(
                    id: id,
                    name: try row.decode(forColumn: "name"),
                    createdAt: Date(unixMilliseconds: try row.decode(forColumn: "created_at")),
                    lastOpenedAt: try row.decode(Int64?.self, forColumn: "last_opened_at").map(Date.init(unixMilliseconds:)),
                    status: inspectLibrary(id)
                ))
            } catch {
                let rawID = (row["id"] as DatabaseValue).description
                logger.error("Unreadable registry entry \(rawID, privacy: .public): \(error)")
                listing.unreadableEntries.append(UnreadableRegistryEntry(
                    rawID: rawID,
                    name: try? row.decode(String.self, forColumn: "name"),
                    reason: (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                ))
            }
        }
        return listing
    }

    // MARK: - Life cycle

    /// Creates `libraries/<id>/` with `thumbs/` and a migrated `library.db`, then registers it.
    /// If any step fails, the new folder is removed again.
    public func createLibrary(named name: String) throws -> LibrarySummary {
        let name = try Self.validatedName(name)
        let id = UUID()
        let directory = libraryDirectory(for: id)
        let createdAt = Date.now.unixMilliseconds

        do {
            try FileManager.default.createDirectory(
                at: directory.appending(path: "thumbs"), withIntermediateDirectories: true
            )
            try initializeLibraryDatabase(id: id, createdAt: createdAt)
            try appDatabase.write { db in
                try db.execute(
                    sql: "INSERT INTO libraries(id, name, created_at) VALUES (?, ?, ?)",
                    arguments: [id.storageString, name, createdAt]
                )
            }
        } catch {
            // Only ever removes the folder just created, inside our own data directory.
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        logger.info("Created library \(id.storageString, privacy: .public)")
        return LibrarySummary(
            id: id, name: name, createdAt: Date(unixMilliseconds: createdAt), lastOpenedAt: nil,
            status: .available(fileCount: 0, tagCount: 0)
        )
    }

    /// Opens a library for reading and writing: checks its database, backs it up (unless a backup
    /// from the last 24 hours exists), brings its schema up to date and records it as opened.
    /// Nothing is written to `library.db` when the backup fails.
    public func openLibrary(id: UUID) throws -> Library {
        guard let row = try appDatabase.read({ db in
            try Row.fetchOne(db, sql: "SELECT name, created_at FROM libraries WHERE id = ?", arguments: [id.storageString])
        }) else {
            throw CratesError.libraryNotFound(id.storageString)
        }
        // Look before opening for real: opening a pool would turn a missing or emptied file into a
        // fresh empty library (as the Rust app does), hiding that the library's data is gone.
        switch inspectLibrary(id) {
        case .available:
            break
        case .missing:
            throw CratesError.libraryDatabaseMissing(id.storageString)
        case .newerSchema(let found, let supported):
            throw CratesError.schemaTooNew(found: found, supported: supported)
        case .unreadable(let reason):
            throw CratesError.libraryDatabaseUnreadable(id: id.storageString, reason: reason)
        }
        // Before the first connection that can write: even opening a pool may change the file.
        try DatabaseBackup.ensureRecentBackup(
            of: libraryDatabaseURL(for: id), in: libraryDirectory(for: id).appending(path: "backups"), prefix: "library"
        )
        let database = try DatabaseFactory.openLibraryDatabase(at: libraryDatabaseURL(for: id))
        try Migrator.library.migrate(database)

        let openedAt = Date.now.unixMilliseconds
        try appDatabase.write { db in
            try db.execute(
                sql: "UPDATE libraries SET last_opened_at = ? WHERE id = ?",
                arguments: [openedAt, id.storageString]
            )
        }
        let summary = LibrarySummary(
            id: id,
            name: try row.decode(forColumn: "name"),
            createdAt: Date(unixMilliseconds: try row.decode(forColumn: "created_at")),
            lastOpenedAt: Date(unixMilliseconds: openedAt),
            status: inspectLibrary(id)
        )
        return Library(summary: summary, database: database)
    }

    public func renameLibrary(id: UUID, to name: String) throws {
        let name = try Self.validatedName(name)
        let changed = try appDatabase.write { db in
            try db.execute(sql: "UPDATE libraries SET name = ? WHERE id = ?", arguments: [name, id.storageString])
            return db.changesCount
        }
        if changed == 0 {
            throw CratesError.libraryNotFound(id.storageString)
        }
    }

    // MARK: - Paths

    func libraryDirectory(for id: UUID) -> URL {
        dataDirectory.appending(path: "libraries").appending(path: id.storageString, directoryHint: .isDirectory)
    }

    func libraryDatabaseURL(for id: UUID) -> URL {
        libraryDirectory(for: id).appending(path: "library.db")
    }

    // MARK: - Validation

    /// Parses an id read from `app.db`. Only the form the legacy app writes is accepted (lowercase,
    /// hyphenated), because the string is also the folder name: anything else could point elsewhere.
    static func libraryID(_ string: String) throws -> UUID {
        guard let id = UUID(uuidString: string), id.storageString == string else {
            throw CratesError.invalidInput("bad library id: \(string)")
        }
        return id
    }

    /// Trims surrounding white space and enforces 1 to 120 characters, as the legacy app does.
    static func validatedName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CratesError.invalidInput("library name can't be empty")
        }
        // Rust's `chars().count()` counts Unicode scalars; `String.count` would count grapheme
        // clusters, so "👨‍👩‍👧" is 5 here, as in Rust, not 1.
        guard trimmed.unicodeScalars.count <= maximumNameLength else {
            throw CratesError.invalidInput("library name is longer than \(maximumNameLength) characters")
        }
        return trimmed
    }

    // MARK: - Private

    private func initializeLibraryDatabase(id: UUID, createdAt: Int64) throws {
        let library = try DatabaseFactory.openLibraryDatabase(at: libraryDatabaseURL(for: id))
        defer { try? library.close() }
        try Migrator.library.migrate(library)
        try library.write { db in
            try db.execute(
                sql: "INSERT INTO meta(key, value) VALUES ('library_id', ?), ('created_at', ?)",
                arguments: [id.storageString, String(createdAt)]
            )
        }
    }

    /// Never throws: every failure becomes a status, so one broken library can't hide the others.
    private func inspectLibrary(_ id: UUID) -> LibraryStatus {
        let url = libraryDatabaseURL(for: id)
        // Checked first because opening a missing path would create an empty database file.
        guard FileManager.default.fileExists(atPath: url.path) else {
            logger.error("Library \(id.storageString, privacy: .public) has no library.db")
            return .missing
        }
        do {
            let library = try DatabaseFactory.openDatabaseForInspection(at: url)
            defer { try? library.close() }
            return try library.read { db in
                let version = try Migrator.userVersion(db)
                guard version <= Migrator.library.supportedVersion else {
                    return .newerSchema(found: version, supported: Migrator.library.supportedVersion)
                }
                return .available(
                    fileCount: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM files") ?? 0,
                    tagCount: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tags") ?? 0
                )
            }
        } catch {
            logger.error("Library \(id.storageString, privacy: .public) is unreadable: \(error)")
            return .unreadable(reason: String(describing: error))
        }
    }
}

extension UUID {
    /// The legacy storage form: lowercase and hyphenated. `uuidString` alone is uppercase.
    var storageString: String { uuidString.lowercased() }
}

extension Date {
    /// The legacy storage form for times: whole milliseconds since 1970.
    init(unixMilliseconds: Int64) {
        self.init(timeIntervalSince1970: TimeInterval(unixMilliseconds) / 1000)
    }

    /// Rounds to the nearest millisecond: `x / 1000 * 1000` can come back as `x - 0.000…1`,
    /// and rounding down would then lose a millisecond on every round trip.
    var unixMilliseconds: Int64 {
        Int64((timeIntervalSince1970 * 1000).rounded())
    }
}
