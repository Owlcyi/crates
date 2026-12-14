/// Where a scan of one root stands. Delivered repeatedly while scanning and once at the end.
public struct ScanProgress: Hashable, Sendable {
    public enum Phase: Hashable, Sendable {
        case locating, walking, saving
        case finished
        /// The root's volume isn't mounted; its files were marked offline and nothing else changed.
        case volumeUnavailable
        /// The volume is mounted but the folder is gone; its files were marked offline.
        case folderMissing
        /// Stopped on request. A cancelled walk writes nothing; a cancelled save keeps the batches
        /// already committed and never marks files missing.
        case cancelled
    }

    public let rootID: Int64
    public var phase: Phase = .locating
    /// Files and packages found on disk so far.
    public var filesSeen = 0
    public var added = 0
    public var updated = 0
    /// Files recognised under a new name or folder; they keep their id, tags and fields.
    public var relinked = 0
    public var missing = 0
    /// Folders that couldn't be read. The files the index knows below them are left unchanged.
    public var unreadableFolders = 0
    /// Entries whose names aren't valid UTF-8, which can't be stored.
    public var skippedEntries = 0
    public var elapsed: Duration = .zero

    public init(rootID: Int64) {
        self.rootID = rootID
    }
}
