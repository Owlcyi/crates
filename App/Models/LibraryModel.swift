import CratesCore
import Foundation
import Observation

/// One open library, shared by every window that shows it: its folders, totals, scans, and a cache
/// of folder listings.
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
    /// Folder listings by location, valid for the current `revision`.
    private var contentsCache: [FolderLocation: FolderContents] = [:]
    @ObservationIgnored private var pendingContents: [PendingKey: Task<FolderContents, any Error>] = [:]
    private let onChange: @MainActor () async -> Void

    init(library: Library, onChange: @escaping @MainActor () async -> Void) {
        self.library = library
        self.name = library.summary.name
        self.onChange = onChange
    }

    // MARK: - Reading

    /// Loads folders and totals. The first call decides between `.ready` and `.failed`.
    func refresh() async {
        do {
            roots = try await library.roots()
            statistics = try await library.statistics()
            phase = .ready
        } catch {
            if phase == .loading { phase = .failed(error.localizedDescription) } else { actionError = error.localizedDescription }
        }
        contentsCache.removeAll()
        revision += 1
    }

    func root(_ id: LibraryRoot.ID) -> LibraryRoot? {
        roots.first { $0.id == id }
    }

    /// A folder's listing, from the cache when this revision already loaded it.
    /// Callers asking for the same folder at once (the sidebar tree and the browser) share one read.
    func contents(of location: FolderLocation) async throws -> FolderContents {
        if let cached = contentsCache[location] { return cached }
        let key = PendingKey(location: location, revision: revision)
        if let pending = pendingContents[key] { return try await pending.value }
        let library = library
        let task = Task { try await library.folderContents(of: location) }
        pendingContents[key] = task
        defer { pendingContents[key] = nil }
        let contents = try await task.value
        if revision == key.revision { contentsCache[location] = contents }
        return contents
    }

    private struct PendingKey: Hashable {
        let location: FolderLocation
        let revision: Int
    }

    func cachedContents(of location: FolderLocation) -> FolderContents? {
        contentsCache[location]
    }

    /// Where a folder is on disk now, if its root is reachable.
    func url(for location: FolderLocation) -> URL? {
        guard let root = root(location.rootID), root.status == .online else { return nil }
        return URL(filePath: location.isRoot ? root.path : root.path + "/" + location.path, directoryHint: .isDirectory)
    }

    func url(for file: FileItem) -> URL? {
        guard file.status == .ok, let root = root(file.rootID), root.status == .online else { return nil }
        return URL(filePath: root.path + "/" + file.relativePath)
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
