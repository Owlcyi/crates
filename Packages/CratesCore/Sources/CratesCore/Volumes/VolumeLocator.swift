import Darwin
import Foundation

/// A volume as the `volumes` table records it.
struct VolumeIdentity: Sendable, Hashable {
    /// The file-system UUID, or "fp:<mount>:<capacity>" for volumes without one (some FAT and network volumes).
    var uuid: String
    /// The prefix that root paths are stored relative to. The Data volume counts as "/", because
    /// macOS firmlinks it into the root (a path under /Users never starts with /System/Volumes/Data).
    var mountPath: String
    var label: String
    var isRemovable: Bool
}

/// Where a root's folder is right now.
enum RootLocation: Sendable, Equatable {
    /// Found, at `path`. `relativePath` differs from the stored one when the folder was found
    /// through its bookmark after being renamed or moved; `bookmark` is set when it needs refreshing.
    case found(path: String, volume: VolumeIdentity, relativePath: String, bookmark: Data?)
    /// The root's volume isn't mounted (an external drive is disconnected).
    case volumeUnavailable
    /// The volume is mounted, but the folder is gone and its bookmark doesn't find it.
    case folderMissing
}

/// Anchors folders to volumes and finds them again, also after a drive remounts under another
/// path (`/Volumes/Photos 1`) or the folder is renamed.
enum VolumeLocator {
    /// The canonical form of a folder path: absolute, symbolic links resolved (`/tmp` → `/private/tmp`).
    static func canonicalPath(of url: URL) throws -> String {
        guard let resolved = realpath(url.path, nil) else {
            throw CratesError.invalidInput("can't open \(url.path): \(String(cString: strerror(errno)))")
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Splits a canonical path into its volume and the path below the volume's mount point.
    static func split(_ path: String) throws -> (volume: VolumeIdentity, relativePath: String) {
        let volume = try identify(path)
        if volume.mountPath == "/" {
            return (volume, String(path.drop { $0 == "/" }))
        }
        if path == volume.mountPath { return (volume, "") }
        if path.hasPrefix(volume.mountPath + "/") {
            return (volume, String(path.dropFirst(volume.mountPath.count + 1)))
        }
        return (volume, String(path.drop { $0 == "/" }))
    }

    static func identify(_ path: String) throws -> VolumeIdentity {
        let values = try URL(filePath: path, directoryHint: .isDirectory).resourceValues(forKeys: [
            .volumeURLKey, .volumeUUIDStringKey, .volumeLocalizedNameKey, .volumeIsRemovableKey, .volumeIsEjectableKey,
        ])
        guard let volumeURL = values.volume else {
            throw CratesError.invalidInput("no volume found for \(path)")
        }
        var mountPath = volumeURL.path(percentEncoded: false)
        while mountPath.count > 1, mountPath.hasSuffix("/") {
            mountPath.removeLast()
        }
        return VolumeIdentity(
            uuid: try values.volumeUUIDString ?? fingerprint(of: path),
            mountPath: mountPath,
            label: values.volumeLocalizedName ?? volumeURL.lastPathComponent,
            isRemovable: values.volumeIsRemovable == true || values.volumeIsEjectable == true
        )
    }

    /// Finds a root: first under its last mount point and "/", then on every mounted volume, and only
    /// where the volume UUID matches. Falls back to the folder's bookmark on the same volume.
    static func locate(volumeUUID: String, lastMountPath: String?, relativePath: String, bookmark: Data?) -> RootLocation {
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
        var candidates = [lastMountPath, "/"].compactMap { $0 }
        candidates += mounted.map { $0.path(percentEncoded: false) }
        for mount in candidates {
            let path = join(mount, relativePath)
            guard isDirectory(path), let volume = try? identify(path), volume.uuid == volumeUUID else { continue }
            return .found(path: path, volume: volume, relativePath: relativePath, bookmark: nil)
        }
        guard let bookmark else {
            return isMounted(volumeUUID, among: mounted) ? .folderMissing : .volumeUnavailable
        }
        var isStale = false
        if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &isStale),
           let path = try? canonicalPath(of: url), isDirectory(path),
           let (volume, newRelativePath) = try? split(path), volume.uuid == volumeUUID {
            let refreshed = isStale || newRelativePath != relativePath ? try? makeBookmark(for: path) : nil
            return .found(path: path, volume: volume, relativePath: newRelativePath, bookmark: refreshed)
        }
        return isMounted(volumeUUID, among: mounted) ? .folderMissing : .volumeUnavailable
    }

    /// Bookmark data that records the folder's file ID, so it resolves after a rename or move on the
    /// same volume. (A sandboxed build would ask for `.withSecurityScope` here.)
    static func makeBookmark(for path: String) throws -> Data {
        try URL(filePath: path, directoryHint: .isDirectory).bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func join(_ mount: String, _ relativePath: String) -> String {
        let base = mount.count > 1 && mount.hasSuffix("/") ? String(mount.dropLast()) : mount
        if relativePath.isEmpty { return base }
        return base == "/" ? "/" + relativePath : base + "/" + relativePath
    }

    // MARK: - Private

    private static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func isMounted(_ uuid: String, among volumes: [URL]) -> Bool {
        volumes.contains { (try? identify($0.path(percentEncoded: false)))?.uuid == uuid }
    }

    /// The legacy fallback identity for volumes without a UUID: mount point plus capacity.
    private static func fingerprint(of path: String) throws -> String {
        var info = statfs()
        guard statfs(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let mount = withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return "fp:\(mount):\(UInt64(info.f_blocks) * UInt64(info.f_bsize))"
    }
}
