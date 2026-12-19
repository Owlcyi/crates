import CratesCore
import Foundation
import Observation

/// One library's collections and saved searches for every window that shows it, with how many
/// files each collection holds, kept current after each change.
///
/// As with tags (`TagsModel`), every change goes through `perform`: CratesCore writes it in one
/// transaction and returns exact Undo and Redo states, registered with the window's undo manager.
/// Changes and undos run one after another, in the order they were asked for.
@MainActor @Observable
final class CollectionsModel {
    private let library: Library
    /// Collections and saved searches, each kind in sidebar order.
    private(set) var all: [LibraryCollection] = []
    /// Files in each collection (ignored files aren't counted).
    private(set) var counts: [Int64: Int] = [:]
    /// Increases after every change, so views listing collections reload.
    private(set) var revision = 0
    /// Increases when some collection's files may have changed: its results and the inspector reload.
    private(set) var filesRevision = 0
    /// The latest failure of a change or an undo, for an alert.
    var actionError: String?

    @ObservationIgnored private var queue: Task<Void, Never>?

    init(library: Library) {
        self.library = library
    }

    var collections: [LibraryCollection] { all.filter { $0.kind == .collection } }
    var savedSearches: [LibraryCollection] { all.filter { $0.kind == .savedSearch } }

    subscript(id: Int64) -> LibraryCollection? { all.first { $0.id == id } }

    func load() async {
        let library = library
        do {
            all = try await Task { try await library.collections() }.value
            counts = try await Task { try await library.collectionFileCounts() }.value
        } catch is CancellationError {
            // A later load replaces this one.
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// The library opened or its index changed (a scan, a removed folder): reload the list and
    /// the counts, and let collection results reload.
    func indexChanged() async {
        await load()
        filesRevision += 1
    }

    // MARK: - Changes

    /// Runs a change after those already asked for, registers its Undo under `name`, and reloads.
    /// Throws the change's error (a `CollectionError` for a refused change); nothing was written.
    @discardableResult
    func perform(_ name: String, undoManager: UndoManager?,
                 _ change: @escaping @Sendable (Library) async throws -> CollectionChange) async throws -> CollectionChange {
        let library = library
        let previous = queue
        let task = Task { () -> Result<CollectionChange, any Error> in
            await previous?.value
            do { return .success(try await change(library)) } catch { return .failure(error) }
        }
        queue = Task { _ = await task.value }
        let result = await task.value
        let done = try result.get()
        register(done, name: name, undo: true, undoManager: undoManager)
        await changed(affectingFiles: done.affectsFiles)
        return done
    }

    /// Registers the action that undoes (or redoes) `change`; running it registers the opposite.
    private func register(_ change: CollectionChange, name: String, undo: Bool, undoManager: UndoManager?) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                model.register(change, name: name, undo: !undo, undoManager: undoManager)
                model.restore(undo ? change.undo : change.redo, affectingFiles: change.affectsFiles)
            }
        }
        undoManager.setActionName(name)
    }

    private func restore(_ point: CollectionRestorePoint, affectingFiles: Bool) {
        let library = library
        let previous = queue
        let task = Task { () -> (any Error)? in
            await previous?.value
            do {
                try await library.restore(point)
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
            await changed(affectingFiles: affectingFiles)
        }
    }

    private func changed(affectingFiles: Bool) async {
        await load()
        revision += 1
        if affectingFiles { filesRevision += 1 }
    }

    // MARK: - Reading for views

    func collectionCounts(forFiles ids: [Int64]) async throws -> [Int64: Int] {
        try await library.collectionCounts(forFiles: ids)
    }

    func savedSearch(_ id: Int64) async throws -> (LibraryCollection, ResolvedSavedSearch) {
        try await library.savedSearch(id)
    }

    /// Every saved search read against the library now (for the sidebar's warnings).
    func resolvedSavedSearches() async throws -> [Int64: ResolvedSavedSearch] {
        try await library.resolvedSavedSearches()
    }

    func copyName(for id: Int64) async throws -> String {
        try await library.copyName(for: id)
    }
}
