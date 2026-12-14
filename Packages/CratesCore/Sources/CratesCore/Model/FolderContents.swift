import Foundation

/// What the index knows directly inside one folder: its subfolders and its files.
///
/// Folders exist in the index only through the files below them, so a folder with no indexed files
/// (empty, or holding only hidden or junk files) does not appear.
public struct FolderContents: Hashable, Sendable {
    public let location: FolderLocation
    public var subfolders: [FolderSummary]
    public var files: [FileItem]

    public init(location: FolderLocation, subfolders: [FolderSummary], files: [FileItem]) {
        self.location = location
        self.subfolders = subfolders
        self.files = files
    }

    public var isEmpty: Bool { subfolders.isEmpty && files.isEmpty }
}

/// A folder below the one being listed, with totals for everything inside it.
public struct FolderSummary: Hashable, Sendable, Identifiable {
    public let location: FolderLocation
    public let name: String
    /// Indexed files anywhere below this folder.
    public let fileCount: Int
    /// Of those, the ones currently missing or offline.
    public let unavailableCount: Int
    /// The newest modification time among those files.
    public let latestModified: Date?
    /// Whether it holds folders of its own (so a tree can show a disclosure triangle without loading them).
    public let hasSubfolders: Bool

    public init(location: FolderLocation, name: String, fileCount: Int, unavailableCount: Int, latestModified: Date?,
                hasSubfolders: Bool) {
        self.location = location
        self.name = name
        self.fileCount = fileCount
        self.unavailableCount = unavailableCount
        self.latestModified = latestModified
        self.hasSubfolders = hasSubfolders
    }

    public var id: FolderLocation { location }
}

/// A file as the index records it (`files` row): no disk access is needed to show it.
public struct FileItem: Hashable, Sendable, Identifiable {
    /// `files.status`.
    public enum Status: String, Sendable {
        case ok
        /// Not found at the last scan of an available folder.
        case missing
        /// On a volume or in a root folder that wasn't available at the last scan.
        case offline
    }

    public let id: Int64
    public let rootID: Int64
    public let relativePath: String
    public let name: String
    /// Lowercased extension without the dot, "" when there is none.
    public let fileExtension: String
    public let kind: FileKind
    public let typeIdentifier: String?
    public let size: Int64?
    public let modified: Date?
    public let created: Date?
    public let added: Date
    public let status: Status

    public init(id: Int64, rootID: Int64, relativePath: String, name: String, fileExtension: String, kind: FileKind,
                typeIdentifier: String?, size: Int64?, modified: Date?, created: Date?, added: Date, status: Status) {
        self.id = id
        self.rootID = rootID
        self.relativePath = relativePath
        self.name = name
        self.fileExtension = fileExtension
        self.kind = kind
        self.typeIdentifier = typeIdentifier
        self.size = size
        self.modified = modified
        self.created = created
        self.added = added
        self.status = status
    }

    /// The folder that holds the file.
    public var folder: FolderLocation {
        FolderLocation(rootID: rootID, path: relativePath).parent ?? FolderLocation(rootID: rootID)
    }
}
