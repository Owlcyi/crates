import Foundation

/// A library as listed in the registry (`app.db`), with the state of its own `library.db`.
///
/// The database stores identifiers as lowercase UUID strings and times as Unix milliseconds
/// (the legacy format). This model uses `UUID` and `Date`; the storage layer converts at the boundary.
public struct LibrarySummary: Identifiable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public let createdAt: Date
    public var lastOpenedAt: Date?
    public var status: LibraryStatus

    public init(id: UUID, name: String, createdAt: Date, lastOpenedAt: Date?, status: LibraryStatus) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.lastOpenedAt = lastOpenedAt
        self.status = status
    }
}

/// What listing found when it looked inside a library's `library.db`.
///
/// Counts exist only in the `available` case, so a library that couldn't be read can't be
/// mistaken for an empty one. (The legacy app shows zero files and zero tags in every case.)
public enum LibraryStatus: Hashable, Sendable {
    case available(fileCount: Int, tagCount: Int)
    /// The registry lists the library but `libraries/<id>/library.db` doesn't exist.
    case missing
    /// Written by a newer version of the app; this version mustn't open it.
    case newerSchema(found: Int, supported: Int)
    /// The file exists but couldn't be read as a library (corrupted, not a database, tables missing).
    case unreadable(reason: String)
}

/// The result of listing the registry: the libraries, and the rows that couldn't be turned into one.
public struct LibraryListing: Hashable, Sendable {
    public var libraries: [LibrarySummary]
    /// Rows of `app.db` with a malformed id or values. Reported rather than dropped, so a damaged
    /// registry is visible without hiding the libraries that are fine.
    public var unreadableEntries: [UnreadableRegistryEntry]
}

public struct UnreadableRegistryEntry: Hashable, Sendable {
    /// The `id` column as stored, for diagnosis.
    public let rawID: String
    public let name: String?
    public let reason: String
}
