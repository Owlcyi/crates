import Foundation

/// Errors that CratesCore itself raises. Database and file-system errors from GRDB and Foundation are
/// thrown as they are, so callers see the original cause.
///
/// Mirrors the domain errors of the legacy Rust core (`legacy/tauri/crates/core/src/error.rs`).
public enum CratesError: Error, Equatable, Sendable {
    /// No library with this identifier is registered in `app.db`.
    case libraryNotFound(String)
    /// The library is registered but its `library.db` is gone. (Rust would silently create an empty one.)
    case libraryDatabaseMissing(String)
    /// The library's `library.db` exists but isn't a readable library (corrupted, emptied, not a database).
    case libraryDatabaseUnreadable(id: String, reason: String)
    /// The caller passed something we refuse to store, such as an empty library name.
    case invalidInput(String)
    /// The database was written by a newer version of the app. We never downgrade a schema.
    case schemaTooNew(found: Int, supported: Int)
    /// No verified backup could be made, so the operation that would have written was not started.
    case backupFailed(path: String, reason: String)
    /// The library has no folder with this id.
    case rootNotFound(Int64)
    /// A scan of this folder is already running.
    case scanAlreadyRunning(rootID: Int64)
}

extension CratesError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .libraryNotFound(let id):
            "Library not found: \(id)"
        case .libraryDatabaseMissing(let id):
            "The database of library \(id) is missing."
        case .libraryDatabaseUnreadable(let id, let reason):
            "The database of library \(id) can't be read: \(reason)"
        case .invalidInput(let message):
            "Invalid input: \(message)"
        case .schemaTooNew(let found, let supported):
            "Database schema v\(found) is newer than this app supports (v\(supported))."
        case .rootNotFound(let id):
            "No folder with id \(id) in this library."
        case .scanAlreadyRunning(let id):
            "Folder \(id) is already being scanned."
        case .backupFailed(let path, let reason):
            "Couldn’t back up \(path), so nothing was changed: \(reason)"
        }
    }
}
