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

    /// One connection to an existing database for a short look, such as counting rows for the
    /// library list or reading it for a backup. It leaves the journal mode alone, so unlike a pool it doesn't run GRDB's WAL
    /// setup (which can write a temporary table). It is still not a read-only open: SQLite may create
    /// the `-wal` and `-shm` files and checkpoint committed WAL content when the connection closes.
    static func openDatabaseForInspection(at url: URL) throws -> DatabaseQueue {
        try DatabaseQueue(path: url.path, configuration: configuration)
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
