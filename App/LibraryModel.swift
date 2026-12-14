import CratesCore
import Foundation
import Observation

/// State and actions behind one library's window: its folders, their scans and the totals.
///
/// Main-actor state, background work: `Library` reads and writes on GRDB's own queues and scans
/// run inside the `LibraryIndexer` actor, so nothing here blocks the window.
@MainActor @Observable
final class LibraryModel {
    let library: Library
    private(set) var roots: [LibraryRoot] = []
    private(set) var statistics: LibraryStatistics?
    /// Latest progress of each running scan, by root id.
    private(set) var progress: [LibraryRoot.ID: ScanProgress] = [:]
    /// How each root's most recent scan in this session ended.
    private(set) var lastResults: [LibraryRoot.ID: ScanProgress] = [:]
    var actionError: String?

    private var scanTasks: [LibraryRoot.ID: Task<Void, Never>] = [:]
    /// Lets the library list refresh its counts after a scan.
    private let onChange: @MainActor () async -> Void

    init(library: Library, onChange: @escaping @MainActor () async -> Void) {
        self.library = library
        self.onChange = onChange
    }

    var isScanning: Bool { !scanTasks.isEmpty }

    func refresh() async {
        do {
            roots = try await library.roots()
            statistics = try await library.statistics()
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// Adds folders and scans each one that was added. Folders that can't be added are reported together.
    func addFolders(_ urls: [URL]) async {
        var problems: [String] = []
        var added: [LibraryRoot.ID] = []
        for url in urls {
            // Not needed while the app isn't sandboxed, but correct once it is.
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                added.append(try await library.addRoot(at: url).id)
            } catch {
                problems.append(error.localizedDescription)
            }
        }
        await refresh()
        if !problems.isEmpty { actionError = problems.joined(separator: "\n") }
        for id in added { scan(id) }
    }

    func scanAll() {
        for root in roots { scan(root.id) }
    }

    /// Starts a scan unless one is already running for this root. Progress arrives through an
    /// `AsyncStream`: the indexer's callback runs on a background thread and only yields; this task,
    /// on the main actor, applies the values in order. `.bufferingNewest(1)` drops intermediate
    /// values the window had no time to show, but never the last one.
    func scan(_ rootID: LibraryRoot.ID) {
        guard scanTasks[rootID] == nil else { return }
        let indexer = library.indexer
        scanTasks[rootID] = Task {
            let (updates, continuation) = AsyncStream.makeStream(of: ScanProgress.self, bufferingPolicy: .bufferingNewest(1))
            let display = Task {
                for await update in updates { progress[rootID] = update }
            }
            do {
                let result = try await indexer.scan(rootID: rootID) { continuation.yield($0) }
                lastResults[rootID] = result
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
