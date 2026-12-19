import CratesCore
import Foundation
import Observation

/// What the results component needs from a library: result sets, rows by id, where files are, and
/// their thumbnails. `LibraryModel` provides it; the component never sees folders, tags or SQL.
@MainActor
protocol ResultsProvider: AnyObject {
    func resultSet(for query: ResultQuery) async throws -> ResultSet
    func files(ids: [Int64]) async throws -> [FileItem]
    func totalSize(ids: [Int64]) async throws -> Int64
    /// Where a file is on disk now, or nil when it can't be reached (missing, offline).
    func url(for file: FileItem) -> URL?
    var thumbnails: ThumbnailService { get }
}

/// One list of results: the ids of a `ResultQuery`, rows loaded a page at a time for what is on
/// screen, the selection (by file id), and how it is presented (grid or list, cell size).
///
/// Reusable for any source: the host sets `query` (a folder, All Files, later a tag search or a
/// collection) and reacts to `open` and the context menu through `ResultsActions`. Nothing in here
/// knows what a source means.
@MainActor @Observable
final class ResultsModel {
    enum State: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    enum ViewMode: String, CaseIterable, Sendable {
        case grid
        case list
    }

    /// Rows are read in pages of this many ids.
    static let pageSize = 200
    /// Pages kept in memory (least recently used dropped first): 120 × 200 = 24 000 rows.
    static let maxCachedPages = 120
    /// Selected rows are kept loaded (for drag and Quick Look) up to this many.
    static let maxPrefetchedSelection = 20_000

    @ObservationIgnored let provider: any ResultsProvider
    private(set) var query: ResultQuery?
    private(set) var state = State.idle
    /// The matching file ids, in order.
    private(set) var ids: [Int64] = []
    /// Increases each time `ids` is replaced, so views know to reload.
    private(set) var generation = 0
    /// Increases when rows arrive, so SwiftUI views reading `file(id:)` (the inspector) update.
    private(set) var loadedRowsVersion = 0

    /// Selected file ids. Set by the grid and the list; survives re-sorting and reloading.
    var selection: Set<Int64> = [] {
        didSet {
            guard selection != oldValue else { return }
            prefetchSelection()
        }
    }
    var viewMode: ViewMode {
        didSet { UserDefaults.standard.set(viewMode.rawValue, forKey: "ResultsViewMode") }
    }
    /// The grid's cell width in points.
    var gridItemWidth: Double {
        didSet { UserDefaults.standard.set(gridItemWidth, forKey: "ResultsGridItemWidth") }
    }
    static let gridItemWidths: ClosedRange<Double> = 88...280

    /// Called by the active view when rows it may be showing have loaded, with their positions.
    @ObservationIgnored var rowsDidLoad: ((Range<Int>) -> Void)?
    /// Called by the active view to scroll a position into view (after a reload).
    @ObservationIgnored var scrollRequest: ((Int) -> Void)?
    /// Shows or hides Quick Look for the selection, through the active view (File ▸ Quick Look).
    @ObservationIgnored var quickLook: (() -> Void)?
    /// What the host does with results (open, menu). Set once by the host.
    @ObservationIgnored var actions = ResultsActions()

    @ObservationIgnored private var rows: [Int64: FileItem] = [:]
    @ObservationIgnored private var loadedPages: [Int: Int] = [:] // page → last use
    @ObservationIgnored private var pendingPages: Set<Int> = []
    @ObservationIgnored private var useCounter = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var selectionTask: Task<Void, Never>?
    /// Rows of selected files that may lie outside the cached pages.
    @ObservationIgnored private var selectedRows: [Int64: FileItem] = [:]
    @ObservationIgnored private var pendingReveal: Int64?

    init(provider: any ResultsProvider) {
        self.provider = provider
        // The benchmark script always starts in the grid, whatever the last window showed.
        viewMode = ResultsBenchmark.isEnabled ? .grid : UserDefaults.standard.string(forKey: "ResultsViewMode").flatMap(ViewMode.init) ?? .grid
        let width = UserDefaults.standard.double(forKey: "ResultsGridItemWidth")
        gridItemWidth = width == 0 || ResultsBenchmark.isEnabled ? 150 : min(max(width, Self.gridItemWidths.lowerBound), Self.gridItemWidths.upperBound)
    }

    var count: Int { ids.count }

    // MARK: - Loading

    /// Shows a query's results. A different source starts with an empty selection (or `revealing`
    /// a file, selected and scrolled to); the same source (another order, a filter, a rescan) keeps
    /// the selected files that are still there. So does a `refining` change: the host says the new
    /// source narrows or widens the one shown (an edited search) rather than going somewhere else.
    func show(_ newQuery: ResultQuery, revealing file: Int64? = nil, refining: Bool = false) {
        guard newQuery != query || file != nil else { return }
        let sameSource = query?.source == newQuery.source || (refining && query != nil)
        query = newQuery
        if !sameSource {
            selection = []
            ids = []
            clearRows()
            generation += 1
        }
        pendingReveal = file
        load(keepingPosition: sameSource)
    }

    /// Orders the results differently (a column header, the Sort menu); the host remembers it.
    func sort(by sort: ResultSort) {
        guard var newQuery = query, newQuery.sort != sort else { return }
        newQuery.sort = sort
        show(newQuery)
        actions.sortChanged(sort)
    }

    /// Loads the current query again (the index changed).
    func reload() {
        guard query != nil else { return }
        load(keepingPosition: true)
    }

    private func load(keepingPosition: Bool) {
        guard let query else { return }
        loadTask?.cancel()
        if ids.isEmpty { state = .loading }
        let anchor = keepingPosition ? selection.first : nil
        let provider = provider
        loadTask = Task {
            do {
                let set = try await provider.resultSet(for: query)
                guard !Task.isCancelled, query == self.query else { return }
                ids = set.ids
                clearRows()
                generation += 1
                state = .loaded
                // Keep only selected files that are still in the results.
                if !selection.isEmpty {
                    let present = Set(set.ids)
                    selection = selection.filter(present.contains)
                }
                if let reveal = pendingReveal, let index = ids.firstIndex(of: reveal) {
                    pendingReveal = nil
                    selection = [reveal]
                    // After the view has reloaded with the new ids.
                    Task { self.scrollRequest?(index) }
                } else if let anchor, let index = ids.firstIndex(of: anchor) {
                    scrollRequest?(index)
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed(error.localizedDescription)
            }
        }
    }

    private func clearRows() {
        rows = [:]
        loadedPages = [:]
        pendingPages = []
    }

    // MARK: - Rows

    /// The row at a position, if its page is loaded. Asking for an unloaded row starts loading its
    /// page; `rowsDidLoad` reports when it arrives.
    func file(at index: Int) -> FileItem? {
        guard ids.indices.contains(index) else { return nil }
        let page = index / Self.pageSize
        if let row = rows[ids[index]] {
            touch(page)
            return row
        }
        loadPages(page...page)
        return nil
    }

    /// The row of a file id, if loaded (from the visible pages or the selection).
    func file(id: Int64) -> FileItem? {
        _ = loadedRowsVersion
        return rows[id] ?? selectedRows[id]
    }

    /// Loads the pages covering these positions (visible rows plus a margin).
    func prefetch(_ range: Range<Int>) {
        let clamped = range.clamped(to: 0..<ids.count)
        guard !clamped.isEmpty else { return }
        loadPages((clamped.lowerBound / Self.pageSize)...((clamped.upperBound - 1) / Self.pageSize))
    }

    private func loadPages(_ pages: ClosedRange<Int>) {
        let wanted = pages.filter { loadedPages[$0] == nil && !pendingPages.contains($0) }
        guard !wanted.isEmpty else { return }
        pendingPages.formUnion(wanted)
        let generation = generation
        let provider = provider
        for page in wanted {
            let range = (page * Self.pageSize)..<min(ids.count, (page + 1) * Self.pageSize)
            let pageIDs = Array(ids[range])
            Task {
                let loaded = try? await provider.files(ids: pageIDs)
                guard generation == self.generation else { return }
                pendingPages.remove(page)
                guard let loaded else { return }
                for row in loaded { rows[row.id] = row }
                touch(page)
                evictPages()
                rowsDidLoad?(range)
                if !selection.isDisjoint(with: pageIDs) { loadedRowsVersion += 1 }
            }
        }
    }

    private func touch(_ page: Int) {
        useCounter += 1
        loadedPages[page] = useCounter
    }

    private func evictPages() {
        guard loadedPages.count > Self.maxCachedPages else { return }
        let oldest = loadedPages.sorted { $0.value < $1.value }.prefix(loadedPages.count - Self.maxCachedPages)
        for (page, _) in oldest {
            loadedPages[page] = nil
            let range = (page * Self.pageSize)..<min(ids.count, (page + 1) * Self.pageSize)
            for id in ids[range] { rows[id] = nil }
        }
    }

    /// Keeps the selected files' rows loaded, so drag and Quick Look have them all.
    private func prefetchSelection() {
        selectionTask?.cancel()
        selectedRows = selectedRows.filter { selection.contains($0.key) }
        let missing = selection.filter { rows[$0] == nil && selectedRows[$0] == nil }
        guard !missing.isEmpty, selection.count <= Self.maxPrefetchedSelection else { return }
        let provider = provider
        selectionTask = Task {
            guard let loaded = try? await provider.files(ids: Array(missing)), !Task.isCancelled else { return }
            for row in loaded where selection.contains(row.id) { selectedRows[row.id] = row }
            loadedRowsVersion += 1
        }
    }

    // MARK: - Selection

    /// Selected files in result order, as far as their rows are loaded.
    var selectedFiles: [FileItem] {
        guard !selection.isEmpty else { return [] }
        if selection.count == 1, let id = selection.first { return file(id: id).map { [$0] } ?? [] }
        return ids.lazy.filter(selection.contains).compactMap(file(id:))
    }

    /// Selected ids in result order (all of them, loaded or not).
    var selectedIDsInOrder: [Int64] {
        guard !selection.isEmpty else { return [] }
        return ids.filter(selection.contains)
    }

    /// Positions of the selected files.
    var selectedIndexes: IndexSet {
        guard !selection.isEmpty else { return [] }
        var indexes = IndexSet()
        for (index, id) in ids.enumerated() where selection.contains(id) { indexes.insert(index) }
        return indexes
    }

    func select(indexes: IndexSet) {
        selection = Set(indexes.lazy.filter { $0 < self.ids.count }.map { self.ids[$0] })
    }

    // MARK: - Files

    func url(for file: FileItem) -> URL? { provider.url(for: file) }

    /// Reachable files among these, for opening, dragging and Quick Look.
    func urls(for files: [FileItem]) -> [URL] { files.compactMap(provider.url(for:)) }

    var thumbnails: ThumbnailService { provider.thumbnails }
}

/// What the host does with results. The component calls these; it doesn't decide what they mean.
struct ResultsActions {
    /// Double-click or Return on files.
    var open: @MainActor ([FileItem]) -> Void = { _ in }
    /// The user chose another order.
    var sortChanged: @MainActor (ResultSort) -> Void = { _ in }
    /// Extra context-menu items for a selection (after Open, Quick Look and Show in Finder).
    var extraMenuItems: @MainActor ([FileItem]) -> [ResultsMenuItem] = { _ in [] }
    /// Delete (⌫) on the selection. Returns whether the host did something; if not, the key beeps.
    var delete: @MainActor (Set<Int64>) -> Bool = { _ in false }
}

/// A context-menu item the host adds: an action, a submenu (`children`), or a separator.
struct ResultsMenuItem {
    let title: String
    var enabled = true
    var children: [ResultsMenuItem]?
    var isSeparator = false
    var action: @MainActor () -> Void = {}

    init(title: String, enabled: Bool = true, action: @escaping @MainActor () -> Void) {
        self.title = title
        self.enabled = enabled
        self.action = action
    }

    init(title: String, children: [ResultsMenuItem]) {
        self.title = title
        self.children = children
    }

    private init(separator: Void) {
        title = ""
        isSeparator = true
    }

    static let separator = ResultsMenuItem(separator: ())
}
