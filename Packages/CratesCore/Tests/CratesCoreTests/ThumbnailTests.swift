import CoreGraphics
import Foundation
import ImageIO
import QuickLookThumbnailing
import Testing
import UniformTypeIdentifiers
@testable import CratesCore

/// `ThumbnailService` with Quick Look on generated files, in temporary folders.
struct ThumbnailTests {
    /// Writes a PNG (600×400 unless asked otherwise) and returns its URL.
    private func writeImage(in folder: URL, name: String = "picture.png", width: Int = 600, height: Int = 400) throws -> URL {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let url = folder.appending(path: name)
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    private func request(_ url: URL?, id: Int64 = 1, size: Int64 = 100, modified: Date = Date(timeIntervalSince1970: 1_000),
                         sizeClass: ThumbnailSize = .small) -> ThumbnailRequest {
        ThumbnailRequest(fileID: id, size: size, modified: modified, url: url, sizeClass: sizeClass)
    }

    @Test func keysChangeWithEverythingThatChangesThePicture() {
        let base = request(nil)
        let key = ThumbnailDiskCache.key(for: base, generator: "g1")
        #expect(key == ThumbnailDiskCache.key(for: request(URL(filePath: "/elsewhere")), generator: "g1")) // the url isn't part of it
        #expect(key != ThumbnailDiskCache.key(for: request(nil, id: 2), generator: "g1"))
        #expect(key != ThumbnailDiskCache.key(for: request(nil, size: 101), generator: "g1"))
        #expect(key != ThumbnailDiskCache.key(for: request(nil, modified: Date(timeIntervalSince1970: 1_001)), generator: "g1"))
        #expect(key != ThumbnailDiskCache.key(for: request(nil, sizeClass: .large), generator: "g1"))
        #expect(key != ThumbnailDiskCache.key(for: base, generator: "g2"))
        #expect(key.count == 64)
    }

    @Test func sizeClassesFitThePixelsNeeded() {
        #expect(ThumbnailSize.fitting(pixels: 100) == .small)
        #expect(ThumbnailSize.fitting(pixels: 256) == .small)
        #expect(ThumbnailSize.fitting(pixels: 300) == .medium)
        #expect(ThumbnailSize.fitting(pixels: 5_000) == .large)
    }

    @Test func aThumbnailIsMadeOnceThenComesFromMemoryAndDisk() async throws {
        try await withTemporaryFolder { folder in
            let image = try writeImage(in: folder)
            let cache = folder.appending(path: "cache")
            let service = ThumbnailService(folder: cache)
            let first = try #require(try await service.image(for: request(image)))
            #expect(max(first.width, first.height) <= 256 && max(first.width, first.height) >= 200)
            #expect(service.statistics.generated == 1)
            #expect(service.cachedImage(for: request(image)) != nil)
            _ = try await service.image(for: request(image))
            #expect(service.statistics.generated == 1 && service.statistics.memoryHits >= 2)

            // A new service (the app was relaunched) reads it from disk, even with the file unreachable.
            let relaunched = ThumbnailService(folder: cache)
            #expect(relaunched.cachedImage(for: request(nil)) == nil)
            let result1 = try await relaunched.image(for: request(nil))
            #expect(result1 != nil)
            #expect(relaunched.statistics.diskHits == 1 && relaunched.statistics.generated == 0)
        }
    }

    @Test func anUnreachableFileWithoutACachedThumbnailHasNone() async throws {
        try await withTemporaryFolder { folder in
            let service = ThumbnailService(folder: folder.appending(path: "cache"))
            let result2 = try await service.image(for: request(nil))
            #expect(result2 == nil)
            #expect(service.statistics.generated == 0 && service.statistics.failed == 0)
        }
    }

    @Test func anEditedFileGetsANewThumbnail() async throws {
        try await withTemporaryFolder { folder in
            let image = try writeImage(in: folder)
            let service = ThumbnailService(folder: folder.appending(path: "cache"))
            _ = try await service.image(for: request(image))
            _ = try await service.image(for: request(image, modified: Date(timeIntervalSince1970: 2_000)))
            #expect(service.statistics.generated == 2)
        }
    }

    /// A type Quick Look has no thumbnail for is asked once, then remembered at every size, even
    /// by a service started later (the marker is on disk).
    @Test func aTypeWithoutAThumbnailIsRememberedAtEverySize() async throws {
        try await withTemporaryFolder { folder in
            let junk = folder.appending(path: "data.cratesjunk")
            try Data([0, 1, 2, 3]).write(to: junk)
            let cache = folder.appending(path: "cache")
            let service = ThumbnailService(folder: cache)
            let result3 = try await service.image(for: request(junk, sizeClass: .medium))
            #expect(result3 == nil)
            #expect(service.statistics.unavailable == 1 && service.statistics.failed == 0)
            let result4 = try await service.image(for: request(junk, sizeClass: .medium))
            let result5 = try await ThumbnailService(folder: cache).image(for: request(junk, sizeClass: .large))
            #expect(result4 == nil && result5 == nil)
            #expect(service.statistics.unavailable == 1 && service.statistics.generated == 0)
            #expect(try cacheFiles(cache).map(\.pathExtension) == ["unavailable"])
        }
    }

    /// A file this process can't read fails without leaving anything behind, and gets its thumbnail
    /// once it can be read again (real Quick Look, a real permission change on a temporary file).
    @Test func anUnreadableFileIsRetriedOnceItCanBeRead() async throws {
        try await withTemporaryFolder { folder in
            let image = try writeImage(in: folder)
            let cache = folder.appending(path: "cache")
            let service = ThumbnailService(folder: cache)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: image.path)
            let denied = try await service.image(for: request(image))
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: image.path)
            #expect(denied == nil)
            #expect(service.statistics.failed == 1 && service.statistics.unavailable == 0)
            #expect(try cacheFiles(cache).isEmpty)
            let retried = try await service.image(for: request(image))
            #expect(retried != nil)
            #expect(service.statistics.generated == 1)
        }
    }

    /// A Quick Look failure that may pass is not remembered: the next request asks again and can
    /// succeed. "No thumbnail" is remembered and not asked again.
    @Test func onlyAMissingThumbnailIsRemembered() async throws {
        try await withTemporaryFolder { folder in
            let file = try writeImage(in: folder)
            let picture = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
            let answers = Answers([.failed, .failed, .image(picture)])
            let flaky = ThumbnailService(folder: folder.appending(path: "cache-1")) { _, _ in await answers.next() }
            let first = try await flaky.image(for: request(file))
            let second = try await flaky.image(for: request(file))
            let third = try await flaky.image(for: request(file))
            #expect(first == nil && second == nil && third != nil)
            #expect(flaky.statistics.failed == 2 && flaky.statistics.generated == 1)
            #expect(await answers.asked == 3)

            let none = Answers([.unavailable, .image(picture)])
            let typeless = ThumbnailService(folder: folder.appending(path: "cache-2")) { _, _ in await none.next() }
            _ = try await typeless.image(for: request(file))
            let again = try await typeless.image(for: request(file, sizeClass: .large))
            #expect(again == nil)
            #expect(await none.asked == 1 && typeless.statistics.unavailable == 1)
        }
    }

    /// Quick Look's errors, as measured on macOS 27.2 (see `ThumbnailService.classify`).
    @Test func quickLookFailuresAreReadAsMissingOnlyWithoutAFileError() {
        func error(_ domain: String, _ code: Int, _ underlying: NSError? = nil) -> NSError {
            NSError(domain: domain, code: code, userInfo: underlying.map { [NSUnderlyingErrorKey: $0] } ?? [:])
        }
        let ql = QLThumbnailError.errorDomain
        func isUnavailable(_ error: NSError?) -> Bool {
            if case .unavailable = ThumbnailService.classify(error) { true } else { false }
        }
        #expect(isUnavailable(error(ql, 0, error(ql, 102))))                              // .o, .toml, a folder
        #expect(!isUnavailable(error(ql, 0, error(ql, 102, error(NSPOSIXErrorDomain, 13))))) // no read permission
        #expect(!isUnavailable(error(NSCocoaErrorDomain, NSFileNoSuchFileError)))          // deleted
        #expect(!isUnavailable(error(ql, QLThumbnailError.Code.savingToURLFailed.rawValue)))
        #expect(!isUnavailable(nil))
        #expect(ThumbnailService.isCancellation(error(ql, QLThumbnailError.Code.requestCancelled.rawValue)))
        #expect(ThumbnailService.isCancellation(error(NSCocoaErrorDomain, NSUserCancelledError)))
        #expect(!ThumbnailService.isCancellation(error(ql, 0)))
    }

    /// Markers from the first S4 builds (`.none`), which also recorded failures that may pass,
    /// are ignored: the file is tried again. They are left where they are.
    @Test func earlierFailureMarkersAreIgnored() async throws {
        try await withTemporaryFolder { folder in
            let image = try writeImage(in: folder)
            let cache = folder.appending(path: "cache")
            let key = ThumbnailDiskCache.key(for: request(image), generator: ThumbnailService.generatorVersion)
            let old = ThumbnailDiskCache(folder: cache).imageURL(key).deletingPathExtension().appendingPathExtension("none")
            try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: old)
            let service = ThumbnailService(folder: cache)
            let result = try await service.image(for: request(image))
            #expect(result != nil && service.statistics.generated == 1)
            #expect(FileManager.default.fileExists(atPath: old.path))
        }
    }

    /// Zooming in asks for the larger size class: a sharper picture is made, the smaller one stays.
    @Test func aLargerSizeClassGivesASharperThumbnail() async throws {
        try await withTemporaryFolder { folder in
            let image = try writeImage(in: folder, width: 2_000, height: 1_500)
            let service = ThumbnailService(folder: folder.appending(path: "cache"))
            let medium = try #require(try await service.image(for: request(image, sizeClass: .medium)))
            let large = try #require(try await service.image(for: request(image, sizeClass: .large)))
            #expect(max(medium.width, medium.height) <= 512)
            #expect(max(large.width, large.height) > 512 && max(large.width, large.height) <= 1_024)
            #expect(service.statistics.generated == 2)
            #expect(service.cachedImage(for: request(image, sizeClass: .medium)) != nil)
        }
    }

    @Test func makingAThumbnailLeavesTheFileUntouched() async throws {
        try await withTemporaryFolder { folder in
            let image = try writeImage(in: folder)
            let before = try Data(contentsOf: image)
            let attributes = try FileManager.default.attributesOfItem(atPath: image.path)
            _ = try await ThumbnailService(folder: folder.appending(path: "cache")).image(for: request(image, sizeClass: .large))
            #expect(try Data(contentsOf: image) == before)
            let after = try FileManager.default.attributesOfItem(atPath: image.path)
            #expect(after[.modificationDate] as? Date == attributes[.modificationDate] as? Date)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["cache", "picture.png"])
        }
    }

    @Test func theDiskCacheDropsTheLeastRecentlyUsedEntries() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "CratesTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = ThumbnailDiskCache(folder: folder)
        let image = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
        var sizes: [String: Int] = [:]
        for (index, key) in ["aa11", "bb22", "cc33"].enumerated() {
            sizes[key] = try cache.write(image, key: key)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1_000 * (index + 1)))],
                                                  ofItemAtPath: cache.imageURL(key).path)
        }
        let total = Int64(sizes.values.reduce(0, +))
        let result = cache.trim(to: total - 1)
        #expect(result.before == total && result.after < total)
        #expect(!FileManager.default.fileExists(atPath: cache.imageURL("aa11").path)) // the oldest went first
        #expect(FileManager.default.fileExists(atPath: cache.imageURL("cc33").path))
        if case .image = cache.read("cc33", unavailableKey: "cc33") {} else { Issue.record("the newest entry should still read") }
    }

    /// The service's default budget (2 GiB) at full scale: a cache of 2.25 GiB, written as sparse
    /// files (their full size counts, but they take almost no disk space), is trimmed to at most
    /// 2 GiB, least recently used first, and later entries survive.
    @Test func theDefaultBudgetKeepsTheCacheUnderTwoGigabytes() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "CratesTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = ThumbnailDiskCache(folder: folder)
        let entrySize: Int64 = 1 << 20
        let count = 2_304 // 2.25 GiB
        for index in 0..<count {
            let key = String(format: "%064x", index)
            let url = cache.imageURL(key)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(entrySize))
            try handle.close()
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1_000 + index))], ofItemAtPath: url.path)
        }
        #expect(ThumbnailService.defaultDiskBudget == 2 << 30)
        let service = ThumbnailService(folder: folder)
        let result = service.trimDiskCache()
        #expect(result.before == Int64(count) * entrySize)
        #expect(result.after <= ThumbnailService.defaultDiskBudget)
        #expect(result.after == 2_048 * entrySize)
        #expect(!FileManager.default.fileExists(atPath: cache.imageURL(String(format: "%064x", 0)).path))
        #expect(!FileManager.default.fileExists(atPath: cache.imageURL(String(format: "%064x", 255)).path))
        #expect(FileManager.default.fileExists(atPath: cache.imageURL(String(format: "%064x", 256)).path))
        #expect(FileManager.default.fileExists(atPath: cache.imageURL(String(format: "%064x", count - 1)).path))
    }

    @Test func theLimiterServesTheNewestWaiterFirst() async throws {
        let limiter = AsyncLimiter(limit: 1)
        try await limiter.acquire()
        let order = Order()
        let first = Task { try await limiter.acquire(); await order.append(1); limiter.release() }
        try await Task.sleep(for: .milliseconds(50))
        let second = Task { try await limiter.acquire(); await order.append(2); limiter.release() }
        try await Task.sleep(for: .milliseconds(50))
        limiter.release()
        try await first.value
        try await second.value
        #expect(await order.values == [2, 1])
    }

    @Test func aCancelledWaiterLeavesTheQueue() async throws {
        let limiter = AsyncLimiter(limit: 1)
        try await limiter.acquire()
        let waiter = Task { try await limiter.acquire() }
        try await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        limiter.release()
        // The permit is free again, not held by the cancelled waiter.
        try await limiter.acquire()
        limiter.release()
    }

    /// Every file in a cache folder.
    private func cacheFiles(_ cache: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: cache, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        return enumerator.compactMap { $0 as? URL }.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
    }

    /// Answers a test generator gives, in turn; counts how often it was asked.
    private actor Answers {
        private var queue: [ThumbnailService.Generation]
        private(set) var asked = 0
        init(_ answers: [ThumbnailService.Generation]) { queue = answers }
        func next() -> ThumbnailService.Generation {
            asked += 1
            return queue.isEmpty ? .failed : queue.removeFirst()
        }
    }

    private actor Order {
        var values: [Int] = []
        func append(_ value: Int) { values.append(value) }
    }
}
