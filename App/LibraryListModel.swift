import CratesCore
import Foundation
import Observation

/// State and actions behind the library list.
///
/// Runs on the main actor because SwiftUI reads it; the registry's blocking database work is
/// handed to `background`, which runs off the main actor, so the window never stalls on disk I/O.
@MainActor @Observable
final class LibraryListModel {
    enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    private(set) var phase = Phase.loading
    private(set) var libraries: [LibrarySummary] = []
    /// Registry rows that couldn't be read, shown next to the libraries instead of hidden.
    private(set) var unreadableEntries: [UnreadableRegistryEntry] = []
    /// An action's failure, shown as an alert; the list stays usable.
    var actionError: String?

    private let dataDirectory: URL?
    private var registry: LibraryRegistry?
    /// Libraries opened in this session, one model per window.
    private var openLibraries: [LibrarySummary.ID: LibraryModel] = [:]

    /// `nil` means no data directory may be used (a Debug build started without one).
    init(dataDirectory: URL?) {
        self.dataDirectory = dataDirectory
    }

    func load() async {
        guard let dataDirectory else {
            phase = .failed("Debug builds only use a data directory passed with -CratesDataDirectory <folder>, so they never touch real libraries.")
            return
        }
        do {
            let registry: LibraryRegistry
            if let existing = self.registry {
                registry = existing
            } else {
                // Creates the folder and migrates app.db on first use, so it runs off the main actor too.
                registry = try await Self.background { try LibraryRegistry(dataDirectory: dataDirectory) }
                self.registry = registry
            }
            apply(try await Self.background { try registry.listLibraries() })
            phase = .ready
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func createLibrary(named name: String) async {
        await perform { registry in _ = try registry.createLibrary(named: name) }
    }

    /// The open library for a window, opening it the first time: the registry backs the database up,
    /// migrates it and records the time, all off the main actor.
    func libraryModel(for id: LibrarySummary.ID) async throws -> LibraryModel {
        if let open = openLibraries[id] { return open }
        if registry == nil { await load() }
        guard let registry else { throw CocoaError(.fileReadUnknown) }
        let library = try await Self.background { try registry.openLibrary(id: id) }
        if let open = openLibraries[id] { return open } // opened meanwhile by another window
        let model = LibraryModel(library: library) { [weak self] in await self?.reload() }
        openLibraries[id] = model
        await reload()
        return model
    }

    /// Reloads the list, for instance after a scan changed a library's counts.
    func reload() async {
        guard let registry else { return }
        do {
            apply(try await Self.background { try registry.listLibraries() })
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func apply(_ listing: LibraryListing) {
        libraries = listing.libraries
        unreadableEntries = listing.unreadableEntries
    }

    func renameLibrary(_ id: LibrarySummary.ID, to name: String) async {
        await perform { registry in try registry.renameLibrary(id: id, to: name) }
    }

    /// Runs a registry change in the background, then reloads the list (order and counts may change).
    private func perform(_ change: @escaping @Sendable (LibraryRegistry) throws -> Void) async {
        guard let registry else { return }
        do {
            try await Self.background { try change(registry) }
            apply(try await Self.background { try registry.listLibraries() })
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// `@concurrent` runs the function on the global concurrent executor instead of the caller's
    /// actor; `Sendable` on the closure and result is what makes crossing that boundary safe.
    @concurrent
    private nonisolated static func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try work()
    }
}
