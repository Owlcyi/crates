import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Thumbnails on disk, one file each, under a folder that belongs to one library:
/// `<folder>/ab/cd/<key>.thumb` (JPEG, or PNG when the image has transparency). The key hashes
/// everything that changes the picture (file id, size, modification time, size class, generator
/// version), so an edited file gets a new entry.
///
/// A file Quick Look has no thumbnail for at all (its type has none) gets an empty
/// `<unavailable key>.unavailable` marker instead, so it isn't asked again. That key leaves out the
/// size class: a file without a thumbnail has none at any size. Only that answer is remembered; a
/// failure that may pass (no permission, the file busy or gone, Quick Look failing) is never written
/// here, so the file is tried again next time. Empty `.none` markers from the first S4 builds, which
/// also remembered such failures, are no longer read; they cost no space and age out with the rest.
///
/// Crates keeps this cache outside the library database: the `thumbs` table and the library's own
/// `thumbs/` folder belong to the legacy app's cache, whose keys and eviction differ.
struct ThumbnailDiskCache: Sendable {
    let folder: URL

    enum Entry {
        case image(CGImage)
        /// Quick Look has no thumbnail for this file at any size.
        case unavailable
        case absent
    }

    static func key(for request: ThumbnailRequest, generator: String) -> String {
        let text = [String(request.fileID), String(request.size ?? -1),
                     String(request.modified?.unixMilliseconds ?? -1), String(request.sizeClass.rawValue), generator]
            .joined(separator: "|")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The key of the "no thumbnail" marker: the file in this state, at any size.
    static func unavailableKey(for request: ThumbnailRequest, generator: String) -> String {
        let text = ["unavailable", String(request.fileID), String(request.size ?? -1),
                    String(request.modified?.unixMilliseconds ?? -1), generator]
            .joined(separator: "|")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func base(_ key: String) -> URL {
        let a = key.prefix(2), b = key.dropFirst(2).prefix(2)
        return folder.appending(path: "\(a)/\(b)/\(key)", directoryHint: .notDirectory)
    }

    func imageURL(_ key: String) -> URL { base(key).appendingPathExtension("thumb") }
    func unavailableURL(_ key: String) -> URL { base(key).appendingPathExtension("unavailable") }

    /// Reads and decodes an entry (decoding happens here, off the main thread, not at first draw).
    func read(_ key: String, unavailableKey: String) -> Entry {
        let url = imageURL(key)
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
            // Marks the entry as recently used, for eviction.
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: url.path)
            return .image(image)
        }
        return FileManager.default.fileExists(atPath: unavailableURL(unavailableKey).path) ? .unavailable : .absent
    }

    /// Writes an image atomically (a reader never sees half a file). Returns the bytes written.
    @discardableResult
    func write(_ image: CGImage, key: String) throws -> Int {
        let url = imageURL(key)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = NSMutableData()
        let hasAlpha = ![CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let type = hasAlpha ? UTType.png : UTType.jpeg
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw CratesError.invalidInput("can't encode a thumbnail")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CratesError.invalidInput("can't encode a thumbnail") }
        try (data as Data).write(to: url, options: .atomic)
        return data.length
    }

    func writeUnavailable(key: String) throws {
        let url = unavailableURL(key)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url, options: .atomic)
    }

    /// Deletes the least recently used entries until the cache holds at most `target` bytes.
    /// Returns the bytes in the cache before and after.
    @discardableResult
    func trim(to target: Int64) -> (before: Int64, after: Int64) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return (0, 0) }
        var entries: [(url: URL, size: Int64, used: Date)] = []
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let size = Int64(values.fileSize ?? 0)
            entries.append((url, size, values.contentModificationDate ?? .distantPast))
            total += size
        }
        let before = total
        guard total > target else { return (before, total) }
        for entry in entries.sorted(by: { $0.used < $1.used }) {
            guard total > target else { break }
            if (try? FileManager.default.removeItem(at: entry.url)) != nil { total -= entry.size }
        }
        return (before, total)
    }
}
