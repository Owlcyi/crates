import CratesCore
import Foundation
import Observation

/// The app's view of the library registry, shared by all windows: which libraries exist, and the
/// libraries opened in this session (one `LibraryModel` each, whichever windows show it).
///
/// The registry's calls block on SQLite, so they run in `background`, off the main actor.
@MainActor @Observable
final class LibraryStore {
    enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    private(set) var phase = Phase.loading
    /// Most recently used first.
    private(set) var libraries: [LibrarySummary] = []
    /// Registry rows that couldn't be read, shown next to the libraries instead of hidden.
    private(set) var unreadableEntries: [UnreadableRegistryEntry] = []

    private let dataDirectory: URL?
    /// Thumbnails go in a folder per library below this.
    private let cacheDirectory: URL?
    private var registry: LibraryRegistry?
    private var loading: Task<Void, Never>?
    private var openLibraries: [UUID: LibraryModel] = [:]
    private var opening: [UUID: Task<LibraryModel, any Error>] = [:]

    /// `nil` means no data directory may be used (a development build started without one).
    init(dataDirectory: URL?, cacheDirectory: URL?) {
        self.dataDirectory = dataDirectory
        self.cacheDirectory = cacheDirectory
    }

    /// Opens the registry and lists the libraries. Safe to call from every window: the work runs once.
    func load() async {
        if phase == .ready { return }
        if let loading {
            await loading.value
            return
        }
        let task = Task { await performLoad() }
        loading = task
        await task.value
        loading = nil
    }

    private func performLoad() async {
        guard let dataDirectory else {
            phase = .failed(String(localized: "Development builds only use a data folder passed with -CratesDataDirectory <folder>, so they never touch real libraries."))
            return
        }
        do {
            // Creates the folder and migrates app.db on first use (after backing it up).
            let registry = try await Self.background { try LibraryRegistry(dataDirectory: dataDirectory) }
            self.registry = registry
            try await reload(using: registry)
            phase = .ready
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Lists the libraries again, for instance after a scan changed their counts.
    func reload() async {
        guard let registry else { return }
        try? await reload(using: registry)
    }

    private func reload(using registry: LibraryRegistry) async throws {
        let listing = try await Self.background { try registry.listLibraries() }
        libraries = listing.libraries
        unreadableEntries = listing.unreadableEntries
        for library in listing.libraries {
            openLibraries[library.id]?.name = library.name
        }
    }

    func summary(for id: UUID) -> LibrarySummary? {
        libraries.first { $0.id == id }
    }

    /// The library a new window shows: the most recently used one that can be opened.
    var mostRecentAvailable: LibrarySummary? {
        libraries.first { if case .available = $0.status { true } else { false } }
    }

    /// Creates a library and returns it; throws with a message for the user when the name is invalid.
    func createLibrary(named name: String) async throws -> LibrarySummary {
        guard let registry else { throw CratesError.invalidInput(String(localized: "The library list isn’t available.")) }
        let created = try await Self.background { try registry.createLibrary(named: name) }
        try await reload(using: registry)
        return created
    }

    func renameLibrary(_ id: UUID, to name: String) async throws {
        guard let registry else { return }
        try await Self.background { try registry.renameLibrary(id: id, to: name) }
        try await reload(using: registry)
    }

    /// The open library, opening it the first time: the registry checks the database, backs it up,
    /// migrates it and records the time. Two windows asking at once share one open.
    func libraryModel(for id: UUID) async throws -> LibraryModel {
        if let open = openLibraries[id] { return open }
        if let pending = opening[id] { return try await pending.value }
        await load()
        guard let registry, let cacheDirectory else {
            throw CratesError.invalidInput(String(localized: "The library list isn’t available."))
        }
        let thumbnailFolder = cacheDirectory.appending(path: "Thumbnails/\(id.uuidString.lowercased())", directoryHint: .isDirectory)
        // Made outside the task, so the task itself doesn't capture `self` at all.
        let onChange: @MainActor () async -> Void = { [weak self] in await self?.reload() }
        let task = Task<LibraryModel, any Error> {
            let library = try await Self.background { try registry.openLibrary(id: id) }
            return LibraryModel(library: library, thumbnailFolder: thumbnailFolder, onChange: onChange)
        }
        opening[id] = task
        defer { opening[id] = nil }
        let model = try await task.value
        openLibraries[id] = model
        try? await reload(using: registry) // the last-opened time changed
        return model
    }

    /// `@concurrent` runs the closure on the global concurrent executor instead of the main actor;
    /// `Sendable` on the closure and its result is what makes crossing that boundary safe.
    @concurrent
    private nonisolated static func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try work()
    }
}
