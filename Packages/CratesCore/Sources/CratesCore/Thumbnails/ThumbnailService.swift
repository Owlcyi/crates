import CoreGraphics
import Darwin
import Foundation
import os
import QuickLookThumbnailing

/// How big a thumbnail is, as its longest side in pixels.
public enum ThumbnailSize: Int, Hashable, Sendable, CaseIterable {
    /// Grid cells up to about 128 points wide on a Retina display.
    case small = 256
    /// Larger grid cells.
    case medium = 512
    /// The inspector's preview.
    case large = 1024

    /// The smallest size that stays sharp at `pixels` on its longest side.
    public static func fitting(pixels: CGFloat) -> ThumbnailSize {
        allCases.first { CGFloat($0.rawValue) >= pixels } ?? .large
    }
}

/// One thumbnail to show: which file, in which state, at which size. The file's size and
/// modification time are part of the request so an edited file isn't shown with an old picture.
public struct ThumbnailRequest: Hashable, Sendable {
    public let fileID: Int64
    public let size: Int64?
    public let modified: Date?
    /// Where the file is now, or nil when it can't be reached (missing, offline): then only a
    /// thumbnail cached earlier can be returned.
    public let url: URL?
    public let sizeClass: ThumbnailSize

    public init(fileID: Int64, size: Int64?, modified: Date?, url: URL?, sizeClass: ThumbnailSize) {
        self.fileID = fileID
        self.size = size
        self.modified = modified
        self.url = url
        self.sizeClass = sizeClass
    }

    public init(file: FileItem, url: URL?, sizeClass: ThumbnailSize) {
        self.init(fileID: file.id, size: file.size, modified: file.modified, url: url, sizeClass: sizeClass)
    }
}

/// Makes and caches thumbnails of one library's files. Knows nothing about where a file appears
/// (folder, search, tag): it is asked for a file id in a given state and answers with an image.
///
/// Lookup order: memory (decoded images, bounded by cost) → disk (`ThumbnailDiskCache`, decoded off
/// the main thread) → Quick Look (`QLThumbnailGenerator`, at most `maxConcurrentRequests` at once,
/// newest request first, so the cells the user is looking at now win over ones scrolled past).
/// A cancelled request (its cell was reused or scrolled away) stops waiting and is cancelled in
/// Quick Look too. Files are only ever read, never written.
///
/// Only one negative answer is cached: Quick Look has no thumbnail for the file's type. A failure that
/// may pass (no permission, the file gone or busy, Quick Look failing) caches nothing, so the next
/// request for the file tries again.
public final class ThumbnailService: Sendable {
    /// Changes whenever the way thumbnails are made changes, so older cached entries are not reused.
    public static let generatorVersion = "crates-ql-1"
    public static let defaultDiskBudget: Int64 = 2 << 30

    private let disk: ThumbnailDiskCache
    private let memory: MemoryCache
    private let limiter: AsyncLimiter
    private let generator: Generator
    private let diskBudget: Int64
    private let writesSinceTrim = OSAllocatedUnfairLock(initialState: 0)
    private let counters = OSAllocatedUnfairLock(initialState: Statistics())

    /// What the service has done since it was created, for measurements and tests.
    /// `cachedImage(for:)` counts only its hits (a miss is followed by `image(for:)`); `requests` counts
    /// calls of `image(for:)`. A request cancelled while it waits for a slot or while Quick Look works
    /// counts as cancelled. `unavailable` counts files found to have no thumbnail (remembered);
    /// `failed` counts failures that may pass (not remembered, so they are retried).
    public struct Statistics: Sendable, Equatable {
        public var requests = 0
        public var memoryHits = 0
        public var diskHits = 0
        public var generated = 0
        public var unavailable = 0
        public var failed = 0
        public var cancelled = 0
    }

    /// What one attempt at making a thumbnail gave.
    enum Generation: Sendable {
        case image(CGImage)
        /// The file's type has no thumbnail: remembered, not asked again.
        case unavailable
        /// It may work later: nothing is remembered.
        case failed
    }

    /// Makes a thumbnail of a file at a size in pixels; throws `CancellationError` when cancelled.
    /// Quick Look in the app; tests substitute their own.
    typealias Generator = @Sendable (URL, Int) async throws -> Generation

    /// - Parameters:
    ///   - folder: this library's own cache folder (created when first needed).
    ///   - memoryBudget: decoded bytes kept in memory.
    ///   - diskBudget: bytes kept on disk; the least recently used entries go first.
    public convenience init(folder: URL, memoryBudget: Int = 256 << 20, diskBudget: Int64 = ThumbnailService.defaultDiskBudget,
                            maxConcurrentRequests: Int = 6) {
        self.init(folder: folder, memoryBudget: memoryBudget, diskBudget: diskBudget,
                  maxConcurrentRequests: maxConcurrentRequests, generator: Self.quickLook)
    }

    init(folder: URL, memoryBudget: Int = 256 << 20, diskBudget: Int64 = ThumbnailService.defaultDiskBudget,
         maxConcurrentRequests: Int = 6, generator: @escaping Generator) {
        disk = ThumbnailDiskCache(folder: folder)
        memory = MemoryCache(budget: memoryBudget)
        limiter = AsyncLimiter(limit: maxConcurrentRequests)
        self.generator = generator
        self.diskBudget = diskBudget
    }

    public var statistics: Statistics { counters.withLock { $0 } }

    /// A thumbnail already decoded in memory, without waiting. For configuring a cell synchronously.
    public func cachedImage(for request: ThumbnailRequest) -> CGImage? {
        let image = memory.image(for: ThumbnailDiskCache.key(for: request, generator: Self.generatorVersion))
        if image != nil { counters.withLock { $0.memoryHits += 1 } }
        return image
    }

    /// The thumbnail of a file: nil when there is none (Quick Look can't make one, or the file
    /// can't be reached and none was cached). Throws `CancellationError` when the task is cancelled.
    public func image(for request: ThumbnailRequest) async throws -> CGImage? {
        let key = ThumbnailDiskCache.key(for: request, generator: Self.generatorVersion)
        let unavailableKey = ThumbnailDiskCache.unavailableKey(for: request, generator: Self.generatorVersion)
        counters.withLock { $0.requests += 1 }
        if let image = memory.image(for: key) {
            counters.withLock { $0.memoryHits += 1 }
            return image
        }
        switch disk.read(key, unavailableKey: unavailableKey) {
        case .image(let image):
            memory.insert(image, for: key)
            counters.withLock { $0.diskHits += 1 }
            return image
        case .unavailable:
            return nil
        case .absent:
            break
        }
        guard let url = request.url else { return nil }

        do {
            try await limiter.acquire()
            defer { limiter.release() }
            try Task.checkCancellation()
            // This process can't open the file (no permission, privacy protection, gone): Quick Look
            // would fail too, and it may pass, so nothing is remembered.
            guard Self.canOpen(url) else {
                counters.withLock { $0.failed += 1 }
                return nil
            }
            switch try await generator(url, request.sizeClass.rawValue) {
            case .image(let image):
                counters.withLock { $0.generated += 1 }
                memory.insert(image, for: key)
                _ = try? disk.write(image, key: key)
                trimOccasionally()
                return image
            case .unavailable:
                counters.withLock { $0.unavailable += 1 }
                try? disk.writeUnavailable(key: unavailableKey)
                return nil
            case .failed:
                counters.withLock { $0.failed += 1 }
                return nil
            }
        } catch is CancellationError {
            counters.withLock { $0.cancelled += 1 }
            throw CancellationError()
        }
    }

    /// Removes least recently used entries above the disk budget. Runs on the calling task; call it
    /// from a background task (it lists the whole cache folder).
    @discardableResult
    public func trimDiskCache() -> (before: Int64, after: Int64) {
        disk.trim(to: diskBudget)
    }

    /// Empties the memory cache (the disk cache stays).
    public func purgeMemory() {
        memory.removeAll()
    }

    private func trimOccasionally() {
        let due = writesSinceTrim.withLock { count -> Bool in
            count += 1
            guard count >= 2_000 else { return false }
            count = 0
            return true
        }
        guard due else { return }
        let disk = disk, budget = diskBudget
        Task.detached(priority: .background) { disk.trim(to: budget) }
    }

    /// Whether this process may read the file: opened read-only and closed at once, nothing read.
    static func canOpen(_ url: URL) -> Bool {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    /// Asks Quick Look for a real thumbnail (not an icon). Cancelling the task cancels the request.
    static let quickLook: Generator = { url, pixels in try await generate(url: url, pixels: pixels) }

    private static func generate(url: URL, pixels: Int) async throws -> Generation {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: pixels, height: pixels), scale: 1,
                                                   representationTypes: .thumbnail)
        // QLThumbnailGenerator is documented as thread-safe but isn't marked Sendable.
        let box = QuickLookRequest(generator: .shared, request: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Generation, any Error>) in
                box.generator.generateBestRepresentation(for: box.request) { representation, error in
                    if let representation {
                        continuation.resume(returning: .image(representation.cgImage))
                    } else if isCancellation(error) {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(returning: classify(error))
                    }
                }
            }
        } onCancel: {
            box.generator.cancel(box.request)
        }
    }
}

extension ThumbnailService {
    static func isCancellation(_ error: (any Error)?) -> Bool {
        guard let error = error as NSError? else { return false }
        return (error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError)
            || (error.domain == QLThumbnailError.errorDomain && error.code == QLThumbnailError.Code.requestCancelled.rawValue)
    }

    /// Reads Quick Look's failure. "No thumbnail for this type" only when it says generation failed
    /// and every error below that is Quick Look's own; anything else (no error, another code, a file
    /// or permission error underneath) may pass. Measured on macOS 27.2: a type without a thumbnail
    /// (`.o`, `.toml`, a folder) gives generationFailed ← Quick Look 102; a file without read permission
    /// gives the same with POSIX 13 (EACCES) below; a deleted file gives Cocoa 4 (no such file).
    static func classify(_ error: (any Error)?) -> Generation {
        guard let error = error as NSError?, error.domain == QLThumbnailError.errorDomain,
              error.code == QLThumbnailError.Code.generationFailed.rawValue else { return .failed }
        var cause = error.userInfo[NSUnderlyingErrorKey] as? NSError
        while let underlying = cause {
            guard underlying.domain == QLThumbnailError.errorDomain else { return .failed }
            cause = underlying.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return .unavailable
    }
}

private struct QuickLookRequest: @unchecked Sendable {
    let generator: QLThumbnailGenerator
    let request: QLThumbnailGenerator.Request
}

/// Decoded images by key, bounded by their decoded size. `NSCache` is thread-safe.
private final class MemoryCache: @unchecked Sendable {
    private let cache = NSCache<NSString, CGImageBox>()

    init(budget: Int) {
        cache.totalCostLimit = budget
    }

    func image(for key: String) -> CGImage? {
        cache.object(forKey: key as NSString)?.image
    }

    func insert(_ image: CGImage, for key: String) {
        cache.setObject(CGImageBox(image), forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }

    func removeAll() {
        cache.removeAllObjects()
    }

    private final class CGImageBox {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }
}

/// At most `limit` holders at once; waiters are served newest first, and a cancelled waiter leaves
/// the queue at once.
final class AsyncLimiter: Sendable {
    private struct State {
        var available: Int
        var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []
        var nextID: UInt64 = 0
    }

    private let state: OSAllocatedUnfairLock<State>

    init(limit: Int) {
        state = OSAllocatedUnfairLock(initialState: State(available: limit))
    }

    func acquire() async throws {
        let id = state.withLock { state -> UInt64 in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                // Cancelled before queueing: the cancellation handler has already run and found nothing.
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let resumeNow = state.withLock { state -> Bool in
                    if state.available > 0 {
                        state.available -= 1
                        return true
                    }
                    state.waiters.append((id, continuation))
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            let waiter = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return state.waiters.remove(at: index).continuation
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            if let waiter = state.waiters.popLast() { return waiter.continuation } // newest first
            state.available += 1
            return nil
        }
        next?.resume()
    }
}
