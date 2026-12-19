import CratesCore
import Foundation
import Observation

/// One open library, shared by every window that shows it: its folders, totals, scans, a cache of
/// subfolder listings, and its thumbnails. It is also what the results component reads from
/// (`ResultsProvider`).
///
/// Main-actor state, background work: `Library` reads and writes on GRDB's queues and scans run in
/// the `LibraryIndexer` actor, so nothing here blocks a window.
@MainActor @Observable
final class LibraryModel {
    enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    let library: Library
    let thumbnails: ThumbnailService
    /// The library's tags, shared by its windows.
    let tags: TagsModel
    /// The library's collections and saved searches, shared by its windows.
    let collections: CollectionsModel
    var id: UUID { library.summary.id }
    /// Kept current by `LibraryStore` when the library is renamed.
    var name: String
    private(set) var phase = Phase.loading
    private(set) var roots: [LibraryRoot] = []
    private(set) var statistics: LibraryStatistics?
    /// Increases whenever the index may have changed (a scan finished, a folder was added), so views
    /// showing folder contents know to load them again.
    private(set) var revision = 0
    /// Latest progress of each running scan, by root id.
    private(set) var progress: [LibraryRoot.ID: ScanProgress] = [:]
    /// How each root's most recent scan in this session ended.
    private(set) var lastResults: [LibraryRoot.ID: ScanProgress] = [:]
    /// The latest failure of an action, for an alert.
    var actionError: String?

    private var scanTasks: [LibraryRoot.ID: Task<Void, Never>] = [:]
    /// Subfolders by location, valid for the current `revision`.
    private var subfolderCache: [FolderLocation: [FolderSummary]] = [:]
    @ObservationIgnored private var pendingSubfolders: [PendingKey: Task<[FolderSummary], any Error>] = [:]
    private let onChange: @MainActor () async -> Void

    /// - Parameter thumbnailFolder: this library's own thumbnail cache folder.
    init(library: Library, thumbnailFolder: URL, onChange: @escaping @MainActor () async -> Void) {
        self.library = library
        self.name = library.summary.name
        self.onChange = onChange
        thumbnails = ThumbnailService(folder: thumbnailFolder)
        tags = TagsModel(library: library)
        collections = CollectionsModel(library: library)
        // Keeps the disk cache within its budget; it lists the whole cache, so not on the main actor.
        let thumbnails = thumbnails
        Task.detached(priority: .background) { thumbnails.trimDiskCache() }
    }

    // MARK: - Reading

    /// Loads folders and totals. The first call decides between `.ready` and `.failed`. The reads run in a
    /// task of their own, so a view whose task is cancelled while the library opens can't mark it failed.
    func refresh() async {
        let library = library
        let loaded = await Task { () async throws -> ([LibraryRoot], LibraryStatistics) in
            (try await library.roots(), try await library.statistics())
        }.result
        do {
            let (newRoots, newStatistics) = try loaded.get()
            roots = newRoots
            statistics = newStatistics
            phase = .ready
        } catch {
            if phase == .loading { phase = .failed(error.localizedDescription) } else { actionError = error.localizedDescription }
        }
        subfolderCache.removeAll()
        revision += 1
        // Tags are read with the rest; a scan can change which files they find.
        if phase == .ready {
            await tags.load()
            await collections.indexChanged()
        }
    }

    func root(_ id: LibraryRoot.ID) -> LibraryRoot? {
        roots.first { $0.id == id }
    }

    /// A folder's subfolders, from the cache when this revision already loaded them.
    /// Callers asking for the same folder at once (the sidebar tree and the browser) share one read.
    func subfolders(of location: FolderLocation) async throws -> [FolderSummary] {
        if let cached = subfolderCache[location] { return cached }
        let key = PendingKey(location: location, revision: revision)
        if let pending = pendingSubfolders[key] { return try await pending.value }
        let library = library
        let task = Task { try await library.subfolders(of: location) }
        pendingSubfolders[key] = task
        defer { pendingSubfolders[key] = nil }
        let subfolders = try await task.value
        if revision == key.revision { subfolderCache[location] = subfolders }
        return subfolders
    }

    private struct PendingKey: Hashable {
        let location: FolderLocation
        let revision: Int
    }

    func cachedSubfolders(of location: FolderLocation) -> [FolderSummary]? {
        subfolderCache[location]
    }

    /// Where a folder is on disk now, if its root is reachable.
    func url(for location: FolderLocation) -> URL? {
        guard let root = root(location.rootID), root.status == .online else { return nil }
        return URL(filePath: location.isRoot ? root.path : root.path + "/" + location.path, directoryHint: .isDirectory)
    }

    func url(for file: FileItem) -> URL? {
        root(file.rootID)?.url(for: file)
    }

    // MARK: - Folders and scans

    var isScanning: Bool { !scanTasks.isEmpty }

    func isScanning(_ rootID: LibraryRoot.ID) -> Bool { scanTasks[rootID] != nil }

    /// Adds folders and scans each one that was added. Folders that can't be added are reported together.
    /// Returns the roots that were added.
    @discardableResult
    func addFolders(_ urls: [URL]) async -> [LibraryRoot] {
        var problems: [String] = []
        var added: [LibraryRoot] = []
        for url in urls {
            // Grants access to a folder chosen in an open panel once the app is sandboxed.
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                added.append(try await library.addRoot(at: url))
            } catch {
                problems.append(error.localizedDescription)
            }
        }
        await refresh()
        if !problems.isEmpty { actionError = problems.joined(separator: "\n") }
        for root in added { scan(root.id) }
        return added
    }

    func scanAll() {
        for root in roots { scan(root.id) }
    }

    /// Starts a scan unless one is already running for this root. The indexer's progress callback
    /// runs on a background thread and only yields into an `AsyncStream`; this task, on the main
    /// actor, applies the values in order. `.bufferingNewest(1)` drops values the window had no time
    /// to show, but never the last one.
    func scan(_ rootID: LibraryRoot.ID) {
        guard scanTasks[rootID] == nil else { return }
        let indexer = library.indexer
        scanTasks[rootID] = Task {
            let (updates, continuation) = AsyncStream.makeStream(of: ScanProgress.self, bufferingPolicy: .bufferingNewest(1))
            let display = Task {
                for await update in updates { progress[rootID] = update }
            }
            do {
                lastResults[rootID] = try await indexer.scan(rootID: rootID) { continuation.yield($0) }
            } catch is CancellationError {
                lastResults[rootID] = progress[rootID]
            } catch {
                actionError = error.localizedDescription
            }
            continuation.finish()
            await display.value
            progress[rootID] = nil
            scanTasks[rootID] = nil
            await refresh()
            await onChange()
        }
    }

    /// Stops a scan. Cancelling the task cancels the indexer call it awaits.
    func cancelScan(_ rootID: LibraryRoot.ID) {
        scanTasks[rootID]?.cancel()
    }

    func cancelAll() {
        for task in scanTasks.values { task.cancel() }
    }
}

extension LibraryModel: ResultsProvider {
    func resultSet(for query: ResultQuery) async throws -> ResultSet {
        try await library.resultSet(for: query)
    }

    func files(ids: [Int64]) async throws -> [FileItem] {
        try await library.files(ids: ids)
    }

    func totalSize(ids: [Int64]) async throws -> Int64 {
        try await library.totalSize(ids: ids)
    }
}
