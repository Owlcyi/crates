import Foundation

/// A folder that belongs to a library. Its files are indexed where they are; nothing is copied.
public struct LibraryRoot: Identifiable, Hashable, Sendable {
    /// `roots.status`: whether the folder could be reached at the last scan.
    public enum Status: String, Sendable {
        case online
        /// Its volume isn't mounted. Files stay in the library, marked offline, until it returns.
        case offline
        /// Its volume is mounted but the folder is gone (deleted, or moved where its bookmark can't follow).
        case missing
    }

    public let id: Int64
    public var name: String
    /// Best-known absolute path: the last mount point of its volume plus the stored relative path.
    public var path: String
    public var status: Status
    /// Indexed files in this folder, including missing and offline ones.
    public var fileCount: Int
    public var volumeLabel: String?
    public var isRemovable: Bool
    public var lastScannedAt: Date?
}

/// Totals for a library.
public struct LibraryStatistics: Hashable, Sendable {
    public var fileCount: Int
    /// Files currently missing or offline.
    public var unavailableCount: Int
    public var countsByKind: [FileKind: Int]
}
