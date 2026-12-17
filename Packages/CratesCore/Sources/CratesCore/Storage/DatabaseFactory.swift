import Darwin
import Foundation
import GRDB

/// Opens Crates' SQLite databases with the connection settings of the legacy Rust `db::open`:
/// WAL journal, `synchronous = NORMAL`, foreign keys on, a 5 s busy timeout and in-memory temp storage.
///
/// Opening never migrates. Callers run `Migrator` when they mean to, as the Rust `AppStore` does,
/// so code that only reads (listing libraries, say) cannot upgrade a file as a side effect.
enum DatabaseFactory {
    /// `app.db` is small and rarely written, so a single serialized connection is enough.
    static func openAppDatabase(at url: URL) throws -> DatabaseQueue {
        var configuration = configuration
        // A queue keeps the file's journal mode unless asked; a pool always switches to WAL.
        configuration.journalMode = .wal
        return try DatabaseQueue(path: url.path, configuration: configuration)
    }

    /// `library.db` gets one writer plus concurrent read-only connections, which WAL lets
    /// read while the writer commits (scanning on one side, grid and search on the other).
    static func openLibraryDatabase(at url: URL) throws -> DatabasePool {
        try DatabasePool(path: url.path, configuration: configuration)
    }

    /// One read-only connection to an existing database: a short look (counting rows for the library
    /// list, reading it for a backup) or `app.db`'s reader until its first write. It can't change the
    /// file: no WAL setup, no checkpoint when it closes. See `prepareReadOnlyOpen`.
    static func openDatabaseForInspection(at url: URL) throws -> DatabaseQueue {
        try prepareReadOnlyOpen(url)
        return try DatabaseQueue(path: url.path, configuration: readOnlyConfiguration)
    }

    /// Read-only connections to an existing `library.db`, for reading until the first write.
    static func openReadOnlyLibraryDatabase(at url: URL) throws -> DatabasePool {
        try prepareReadOnlyOpen(url)
        return try DatabasePool(path: url.path, configuration: readOnlyConfiguration)
    }

    /// SQLite opens a WAL database read-only only if its `-wal` file exists (it creates the `-shm`
    /// index itself). When it doesn't, an empty one is made, as any SQLite connection would make it:
    /// an empty WAL holds no changes, so the database itself is untouched. A database in rollback
    /// mode needs nothing. (Header bytes 18 and 19 are 2 in WAL mode.)
    private static func prepareReadOnlyOpen(_ url: URL) throws {
        let wal = url.path + "-wal"
        guard !FileManager.default.fileExists(atPath: wal),
              let handle = FileHandle(forReadingAtPath: url.path) else { return }
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 20), header.count == 20,
              header[header.startIndex + 18] == 2, header[header.startIndex + 19] == 2 else { return }
        // O_EXCL: never replaces a `-wal` another connection created meanwhile (it may hold changes).
        let descriptor = open(wal, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        if descriptor >= 0 {
            close(descriptor)
        } else if errno != EEXIST {
            throw CratesError.invalidInput("can't open \(url.lastPathComponent) for reading: no \(url.lastPathComponent)-wal (errno \(errno))")
        }
    }

    private static var readOnlyConfiguration: Configuration {
        var configuration = configuration
        configuration.readonly = true
        return configuration
    }

    static var configuration: Configuration {
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true // PRAGMA foreign_keys = ON (GRDB's default, made explicit)
        // Per-connection settings GRDB leaves out or sets differently: `synchronous` only on the WAL
        // writer, a 10 s busy timeout on pool readers. `prepareDatabase` runs last in the setup of
        // every connection, including each new reader, so these values are the ones that stick.
        configuration.prepareDatabase { db in
            try db.execute(sql: """
                PRAGMA synchronous = NORMAL;
                PRAGMA busy_timeout = 5000;
                PRAGMA temp_store = MEMORY;
                """)
        }
        return configuration
    }
}
