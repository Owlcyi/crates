import Darwin
import Foundation

/// A file found on disk, with the metadata the index stores.
struct DiscoveredFile: Sendable, Hashable {
    /// Path below the root, "/"-separated, exactly as the file system spells it (no Unicode normalisation).
    var relativePath: String
    var name: String
    var size: Int64
    /// Milliseconds since 1970; 0 for a time before 1970 (what the index has always stored).
    var modified: Int64
    /// Milliseconds since 1970, or `nil` for a time before 1970.
    var created: Int64?
    var fileID: Int64
}

/// What reading one directory produced.
struct DirectoryListing: Sendable {
    var relativePath: String
    var files: [DiscoveredFile] = []
    var subdirectories: [String] = []
    /// Set when the directory couldn't be read (for example, no permission). Its files are unknown,
    /// not gone.
    var failure: Int32?
    /// Entries skipped because their name isn't valid UTF-8.
    var undecodableNames = 0
}

/// Walks a folder tree with `getattrlistbulk`, which returns name, type and metadata for many
/// entries per system call (S0: 42 ms for 100k files, against 751 ms for `FileManager`).
///
/// Directories are read concurrently: a task group runs up to `width` directory reads at once, while
/// one coordinating loop owns the list of directories still to read, so no locks are needed. The
/// reads block in the kernel, so `width` stays small to leave Swift's cooperative threads available.
struct DirectoryWalker: Sendable {
    var rules = IndexingRules.standard
    var width = 4

    /// Streams one `DirectoryListing` per directory below `root` (an absolute, symlink-free path).
    /// Cancelling the consuming task stops the walk.
    func listings(under root: String) -> AsyncThrowingStream<DirectoryListing, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: DirectoryListing.self)
        let task = Task {
            do {
                var info = stat()
                guard stat(root, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                let device = info.st_dev
                try await withThrowingTaskGroup(of: DirectoryListing.self) { group in
                    var pending = [""]
                    var running = 0
                    while true {
                        while running < width, let next = pending.popLast() {
                            group.addTask { [rules] in Self.read(root: root, relativePath: next, device: device, rules: rules) }
                            running += 1
                        }
                        guard let listing = try await group.next() else { break }
                        running -= 1
                        try Task.checkCancellation()
                        pending.append(contentsOf: listing.subdirectories)
                        continuation.yield(listing)
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    // MARK: - One directory

    private static let bufferSize = 256 * 1024

    static func read(root: String, relativePath: String, device: dev_t, rules: IndexingRules) -> DirectoryListing {
        var listing = DirectoryListing(relativePath: relativePath)
        let path = relativePath.isEmpty ? root : root + "/" + relativePath
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else {
            listing.failure = errno
            return listing
        }
        defer { close(fd) }

        // A folder that is the mount point of another volume isn't entered (like `ignore`'s
        // same_file_system): the device of the opened folder tells, whatever the parent reported.
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            listing.failure = errno
            return listing
        }
        guard info.st_dev == device else { return listing }

        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_CRTIME) | attrgroup_t(ATTR_CMN_MODTIME)
            | attrgroup_t(ATTR_CMN_FILEID)
        request.fileattr = attrgroup_t(ATTR_FILE_DATALENGTH)

        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            // FSOPT_PACK_INVAL_ATTRS: every requested attribute is present in each entry (zeroed
            // when invalid, as the data length of a folder is), so the layout below is fixed.
            let count = getattrlistbulk(fd, &request, buffer, bufferSize, UInt64(FSOPT_PACK_INVAL_ATTRS))
            if count < 0 {
                listing.failure = errno
                return listing
            }
            if count == 0 { return listing }
            var entry = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                defer { entry += length }
                parse(entry: entry, into: &listing, rules: rules)
            }
        }
    }

    /// Entry layout, in attribute-bit order: length, returned-attributes set, name reference,
    /// object type, creation time, modification time, file ID, data length.
    private static func parse(entry: UnsafeRawPointer, into listing: inout DirectoryListing, rules: IndexingRules) {
        var cursor = entry + MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size
        let nameReference = cursor
        let nameOffset = Int(nameReference.loadUnaligned(as: Int32.self))
        let nameLength = Int(nameReference.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        cursor += MemoryLayout<attrreference_t>.size
        let objectType = cursor.loadUnaligned(as: fsobj_type_t.self)
        cursor += MemoryLayout<fsobj_type_t>.size
        let created = cursor.loadUnaligned(as: timespec.self)
        cursor += MemoryLayout<timespec>.size
        let modified = cursor.loadUnaligned(as: timespec.self)
        cursor += MemoryLayout<timespec>.size
        let fileID = cursor.loadUnaligned(as: UInt64.self)
        cursor += MemoryLayout<UInt64>.size
        let dataLength = cursor.loadUnaligned(as: off_t.self)

        // The name length includes the terminating NUL.
        let nameBytes = UnsafeRawBufferPointer(start: nameReference + nameOffset, count: max(0, nameLength - 1))
        guard let name = String(validating: nameBytes.bindMemory(to: UInt8.self), as: UTF8.self) else {
            listing.undecodableNames += 1
            return
        }
        guard rules.includes(name: name) else { return }
        let relativePath = listing.relativePath.isEmpty ? name : listing.relativePath + "/" + name

        let isPackage: Bool
        switch Int(objectType) {
        case Int(VDIR.rawValue):
            isPackage = rules.isPackage(folderNamed: name)
            if !isPackage {
                listing.subdirectories.append(relativePath)
                return
            }
        case Int(VREG.rawValue):
            isPackage = false
        default:
            return // symbolic links, devices, sockets, FIFOs
        }
        listing.files.append(DiscoveredFile(
            relativePath: relativePath,
            name: name,
            size: isPackage ? 0 : Int64(dataLength),
            modified: milliseconds(modified) ?? 0,
            created: milliseconds(created),
            fileID: Int64(bitPattern: fileID)
        ))
    }

    /// Whole milliseconds, truncated, as `std::time` reports them; `nil` before 1970.
    static func milliseconds(_ time: timespec) -> Int64? {
        guard time.tv_sec >= 0 else { return nil }
        return Int64(time.tv_sec) * 1000 + Int64(time.tv_nsec) / 1_000_000
    }
}
