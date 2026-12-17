import Foundation
import GRDB
import Synchronization

/// A database opened so that opening it changes nothing.
///
/// Reads go through read-only connections, which can't change the file at all (not even the checkpoint
/// a read-write connection may run when it closes). The connection that can write is opened only for
/// the first write: `openWriter` backs the database up, opens it for writing, brings its schema up to
/// date and records what its owner records on a first change (a library's last-opened time). If that
/// fails, the write fails before anything was written, and the next write tries again.
///
/// So a launch that only looks (or that crashes or quits at once) leaves the database as it was: no
/// backup, no last-opened time, no WAL setup.
final class DeferredWriteDatabase: Sendable {
    private let reader: any DatabaseReader
    private let writer: Mutex<(any DatabaseWriter)?>
    private let openWriter: @Sendable () throws -> any DatabaseWriter

    /// - Parameters:
    ///   - reader: read-only connections to the database.
    ///   - writer: the writing connection, when it is already open (the schema needed migrating).
    ///   - openWriter: makes the writing connection; runs at most once successfully.
    init(reader: any DatabaseReader, writer: (any DatabaseWriter)? = nil,
         openWriter: @escaping @Sendable () throws -> any DatabaseWriter) {
        self.reader = reader
        self.writer = Mutex(writer)
        self.openWriter = openWriter
    }

    /// One connection for reading and writing, open for writing from the start: a database Crates
    /// has just created (nothing to protect yet), tools and tests.
    convenience init(writable: any DatabaseWriter) {
        self.init(reader: writable, writer: writable, openWriter: { writable })
    }

    /// Whether the database has been opened for writing (a write happened, or the schema was migrated).
    var isOpenForWriting: Bool {
        writer.withLock { $0 != nil }
    }

    /// The writing connection, opened (backup first) if this is the first write. Blocks while it opens,
    /// so callers waiting for their first write wait for the same backup.
    func writerConnection() throws -> any DatabaseWriter {
        try writer.withLock { current in
            if let current { return current }
            let opened = try openWriter()
            current = opened
            return opened
        }
    }

    // MARK: - Access (the same shapes as GRDB's)

    func read<T>(_ value: (Database) throws -> T) throws -> T {
        try reader.read(value)
    }

    func write<T>(_ updates: (Database) throws -> T) throws -> T {
        try writerConnection().write(updates)
    }

    func read<T: Sendable>(_ value: @Sendable (Database) throws -> T) async throws -> T {
        try await reader.read(value)
    }

    /// The first write opens the writer (a backup of the database first) on the calling thread.
    func write<T: Sendable>(_ updates: @Sendable (Database) throws -> T) async throws -> T {
        try await writerConnection().write(updates)
    }

    // MARK: - Opening

    /// Opens an existing database for reading only, and for writing at once only when its schema is
    /// older than `migrator` supports (migrating is a change, so it goes through `openWriter`, backup
    /// first). A newer schema is refused, as `Migrator.migrate` refuses it.
    static func open(_ url: URL, migrator: Migrator, reader openReader: (URL) throws -> any DatabaseReader,
                     openWriter: @escaping @Sendable () throws -> any DatabaseWriter) throws -> DeferredWriteDatabase {
        let version = try {
            let inspection = try DatabaseFactory.openDatabaseForInspection(at: url)
            defer { try? inspection.close() }
            return try inspection.read(Migrator.userVersion)
        }()
        guard version <= migrator.supportedVersion else {
            throw CratesError.schemaTooNew(found: version, supported: migrator.supportedVersion)
        }
        // Migrate before the readers open, so none of them starts with the old schema.
        let writer = version < migrator.supportedVersion ? try openWriter() : nil
        return DeferredWriteDatabase(reader: try openReader(url), writer: writer, openWriter: openWriter)
    }
}
