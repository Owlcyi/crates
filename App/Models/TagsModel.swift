import CratesCore
import Foundation
import Observation

/// One library's tags for every window that shows it: the tag graph (names, aliases, hierarchy)
/// and how many files each tag finds, kept current after each change.
///
/// Every change goes through `perform`: CratesCore writes it in one transaction and returns exact
/// Undo and Redo states, which are registered with the window's undo manager. Changes and undos run
/// one after another, in the order they were asked for.
@MainActor @Observable
final class TagsModel {
    private let library: Library
    private(set) var graph = TagGraph.empty
    /// Files each tag finds (with its subtags), for the sidebar badges. Loaded after the graph.
    private(set) var counts: [Int64: Int] = [:]
    /// Increases after every tag change, so views showing tags or tagged files reload.
    private(set) var revision = 0
    /// Increases when files' tags may have changed (assignments, deletion, merge, a move that
    /// changes what a parent finds): result sets of tags and Untagged must reload.
    private(set) var filesRevision = 0
    /// The latest failure of a change or an undo, for an alert.
    var actionError: String?

    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var countsTask: Task<Void, Never>?
    /// Whether `countsTask` counts every tag (rather than a few after a change).
    @ObservationIgnored private var isCountingAll = false

    init(library: Library) {
        self.library = library
    }

    func load() async {
        // Read in a task of its own, as `LibraryModel.refresh()` does: the caller is often a view's
        // `.task`, which SwiftUI cancels when the view changes, and that mustn't stop the load.
        let library = library
        do {
            graph = try await Task { try await library.tagGraph() }.value
        } catch is CancellationError {
            // Nothing to report: a later load replaces this one.
        } catch {
            actionError = error.localizedDescription
        }
        loadCounts()
    }

    /// Counts every tag's files (when the library opens or is scanned), in the background.
    private func loadCounts() {
        countsTask?.cancel()
        isCountingAll = true
        let library = library
        countsTask = Task {
            guard let counts = try? await library.tagFileCounts(), !Task.isCancelled else { return }
            self.counts = counts
            isCountingAll = false
        }
    }

    /// Counts again only the tags a change touched and their ancestors (before and after it).
    private func updateCounts(touching tags: Set<Int64>, previous: TagGraph) {
        // A full count still running started before the change: start it again instead.
        if isCountingAll { return loadCounts() }
        var affected = tags
        for tag in tags { affected.formUnion(previous.ancestors(of: tag)); affected.formUnion(graph.ancestors(of: tag)) }
        let library = library
        let previousTask = countsTask
        countsTask = Task {
            await previousTask?.value
            guard let updated = try? await library.tagFileCounts(only: affected) else { return }
            for (tag, count) in updated { counts[tag] = count > 0 ? count : nil }
        }
    }

    // MARK: - Changes

    /// Runs a change after those already asked for, registers its Undo under `name`, and reloads
    /// the tags. Throws the change's error (a `TagError` for a refused change); nothing was written.
    @discardableResult
    func perform(_ name: String, undoManager: UndoManager?,
                 _ change: @escaping @Sendable (Library) async throws -> TagChange) async throws -> TagChange {
        try await perform(name, undoManager: undoManager, steps: [change]).last!
    }

    /// Several changes as one undoable action (an editor's Save: rename, colour, aliases, move).
    /// Steps stop at the first error; steps already done stay done and are undoable together.
    @discardableResult
    func perform(_ name: String, undoManager: UndoManager?,
                 steps: [@Sendable (Library) async throws -> TagChange]) async throws -> [TagChange] {
        let library = library
        let previous = queue
        let task = Task { () -> ([TagChange], (any Error)?) in
            await previous?.value
            var done: [TagChange] = []
            for step in steps {
                do { done.append(try await step(library)) } catch { return (done, error) }
            }
            return (done, nil)
        }
        queue = Task { _ = await task.value }
        let (done, error) = await task.value
        if !done.isEmpty {
            register(done, name: name, undo: true, undoManager: undoManager)
            await changed(touching: done.map(\.undo))
        }
        if let error { throw error }
        return done
    }

    /// Registers the action that undoes (or redoes) `changes`; running it registers the opposite.
    private func register(_ changes: [TagChange], name: String, undo: Bool, undoManager: UndoManager?) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                model.register(changes, name: name, undo: !undo, undoManager: undoManager)
                let points = undo ? changes.reversed().map(\.undo) : changes.map(\.redo)
                model.restore(points)
            }
        }
        undoManager.setActionName(name)
    }

    private func restore(_ points: [TagRestorePoint]) {
        let library = library
        let previous = queue
        let task = Task { () -> (any Error)? in
            await previous?.value
            do {
                for point in points { try await library.restore(point) }
                return nil
            } catch {
                return error
            }
        }
        queue = Task { _ = await task.value }
        Task {
            if let error = await task.value {
                actionError = String(localized: "The change couldn’t be undone: \(error.localizedDescription)")
            }
            await changed(touching: points)
        }
    }

    /// Reloads the graph after a change and recounts what it touched. Each point describes the
    /// scope of one change (its Undo or Redo state: both have the same scope).
    private func changed(touching points: [TagRestorePoint]) async {
        let previous = graph
        if let graph = try? await library.tagGraph() { self.graph = graph }
        revision += 1
        // Moves change which files a parent finds as much as assignments do.
        filesRevision += 1
        updateCounts(touching: points.reduce(into: Set<Int64>()) { $0.formUnion($1.touchedTags) }, previous: previous)
    }

    // MARK: - Reading for views

    func tagCounts(forFiles ids: [Int64]) async throws -> [Int64: Int] {
        try await library.tagCounts(forFiles: ids)
    }

    func deletionImpact(of id: Int64) async throws -> TagDeletionImpact {
        try await library.tagDeletionImpact(id)
    }

    func fileIDs(at urls: [URL]) async throws -> [Int64] {
        try await library.fileIDs(at: urls)
    }
}
