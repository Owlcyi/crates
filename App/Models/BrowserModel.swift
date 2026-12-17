import AppKit
import CratesCore
import Foundation
import Observation

/// A place the sidebar can select. Tags (S5) and collections (S7) join this enum when their
/// milestones add them, each mapping to a `ResultSource`.
enum SidebarItem: Hashable, Sendable {
    case allFiles
    case untagged
    case recentlyAdded
    case unavailable
    case overview
    case folder(FolderLocation)

    var location: FolderLocation? {
        if case .folder(let location) = self { location } else { nil }
    }

    /// The library-wide places, in sidebar order.
    static let libraryPlaces: [SidebarItem] = [.allFiles, .untagged, .recentlyAdded, .unavailable]

    /// Recently Added covers this many days.
    static let recentDays = 30

    /// What the place shows as results; nil for the overview.
    var resultSource: ResultSource? {
        switch self {
        case .allFiles: .allFiles
        case .untagged: .untagged
        case .recentlyAdded:
            // From the start of the day, so the query stays the same all day long.
            .recentlyAdded(since: Calendar.current.startOfDay(for: .now.addingTimeInterval(-Double(Self.recentDays) * 86_400)))
        case .unavailable: .unavailable
        case .folder(let location): .folder(location)
        case .overview: nil
        }
    }

    /// Places of one kind share a remembered order.
    fileprivate var sortKey: String {
        switch self {
        case .folder: "folder"
        default: String(describing: self)
        }
    }

    fileprivate var defaultSort: ResultSort {
        switch self {
        case .folder, .unavailable, .overview: .name
        case .allFiles, .untagged: .newestFirst
        case .recentlyAdded: .recentlyAddedFirst
        }
    }
}

/// What the inspector describes.
enum InspectorSubject: Equatable {
    case library
    case root(LibraryRoot)
    case folder(FolderLocation, FolderSummary?)
    case file(FileItem)
    /// Several files; their rows may not all be loaded, so only ids.
    case files(Set<Int64>)
    /// A selected file whose row is still loading.
    case loading
    case nothing
}

/// One window's browsing state: where it is, and the results it shows there. Business logic stays
/// in `LibraryModel` and CratesCore; the results component (`ResultsModel`) only displays and
/// selects. This type connects the two: it turns places into result sources and acts on what the
/// user does with results.
@MainActor @Observable
final class BrowserModel {
    let library: LibraryModel
    let results: ResultsModel
    private(set) var history = NavigationHistory<SidebarItem>(current: .allFiles)
    /// Set when the user clears the sidebar selection; the history keeps its place.
    private var selectionCleared = false

    /// Text in the toolbar's search field: filters the results by name.
    var filterText = "" {
        didSet { scheduleFilter() }
    }
    /// The current folder's subfolders, shown above its files.
    private(set) var subfolders: [FolderSummary] = []
    /// Sidebar folders whose disclosure triangle is open.
    var expandedFolders: Set<FolderLocation> = []
    var isInspectorPresented = true
    var isImportingFolders = false
    /// A request from Edit ▸ Filter (⌘F): the view focuses the search field, then resets this.
    var wantsSearchFocus = false

    @ObservationIgnored private var sorts: [String: ResultSort] = [:]
    @ObservationIgnored private var filterTask: Task<Void, Never>?

    init(library: LibraryModel) {
        self.library = library
        results = ResultsModel(provider: library)
        results.actions = ResultsActions(
            open: { [weak self] files in self?.open(files) },
            sortChanged: { [weak self] sort in
                guard let self, let place else { return }
                sorts[place.sortKey] = sort
            },
            extraMenuItems: { [weak self] files in
                guard let self, files.count == 1, place?.location != files[0].folder else { return [] }
                return [ResultsMenuItem(title: String(localized: "Show in Enclosing Folder")) { [weak self] in
                    self?.showInEnclosingFolder(files[0])
                }]
            }
        )
        showResults()
    }

    // MARK: - Navigation

    /// The selected sidebar item; nil when the user cleared the selection.
    var place: SidebarItem? {
        selectionCleared ? nil : history.current
    }

    var currentLocation: FolderLocation? { place?.location }

    var currentRoot: LibraryRoot? { currentLocation.flatMap { library.root($0.rootID) } }

    /// Whether the window shows results (every place but the overview).
    var showsResults: Bool { place?.resultSource != nil }

    /// For `List(selection:)`: selecting visits the item, so Back returns to the previous one.
    var sidebarSelection: SidebarItem? {
        get { place }
        set {
            guard let newValue else {
                selectionCleared = true
                return
            }
            go(to: newValue)
        }
    }

    func go(to item: SidebarItem) {
        // Choosing the place already shown (clicking its sidebar row again) keeps the selection and filter.
        guard item != place else { return }
        selectionCleared = false
        history.visit(item)
        didMove()
    }

    /// The current folder's root can be scanned: there is one and no scan of it is running.
    var canScanCurrentRoot: Bool {
        guard let root = currentRoot else { return false }
        return !library.isScanning(root.id)
    }

    var canGoBack: Bool { history.canGoBack }
    var canGoForward: Bool { history.canGoForward }
    var canGoToEnclosingFolder: Bool { currentLocation != nil }

    func goBack() {
        selectionCleared = false
        history.goBack()
        didMove()
    }

    func goForward() {
        selectionCleared = false
        history.goForward()
        didMove()
    }

    /// Up one folder; from a root, up to the overview.
    func goToEnclosingFolder() {
        guard let location = currentLocation else { return }
        go(to: location.parent.map { .folder($0) } ?? .overview)
    }

    /// Opens a file's folder in this window with the file selected.
    func showInEnclosingFolder(_ file: FileItem) {
        selectionCleared = false
        let target = SidebarItem.folder(file.folder)
        if target != place { history.visit(target) }
        didMove(revealing: file.id)
    }

    private func didMove(revealing file: Int64? = nil) {
        filterTask?.cancel()
        if !filterText.isEmpty { filterText = "" }
        subfolders = []
        // Reveal the place in the sidebar tree.
        if let location = currentLocation {
            for ancestor in location.ancestry.dropLast() { expandedFolders.insert(ancestor) }
        }
        showResults(revealing: file)
    }

    /// Forgets places that no longer exist (a root no longer in the library).
    func dropUnknownPlaces() {
        let rootIDs = Set(library.roots.map(\.id))
        history.removeAll { item in item.location.map { !rootIDs.contains($0.rootID) } ?? false }
        if history.current == nil { history.visit(.allFiles) }
    }

    // MARK: - Results

    /// The order the results are in now, as the Sort menus show it. Read from the results' own query
    /// (observed), so a change from anywhere (a list column header, either menu) shows at once, and
    /// switching between grid and list changes nothing.
    var sort: ResultSort {
        if showsResults, let current = results.query?.sort { return current }
        return rememberedSort
    }

    /// The order a place opens in: the last one chosen at places of its kind, or its default.
    private var rememberedSort: ResultSort {
        guard let place else { return .name }
        return sorts[place.sortKey] ?? place.defaultSort
    }

    func setSort(_ sort: ResultSort) {
        results.sort(by: sort)
    }

    private func showResults(revealing file: Int64? = nil) {
        guard let place, let source = place.resultSource else { return }
        results.show(ResultQuery(source: source, sort: rememberedSort, nameFilter: filterText), revealing: file)
    }

    /// Typing filters after a short pause, so a query doesn't run for every keystroke.
    private func scheduleFilter() {
        filterTask?.cancel()
        guard let place, place.resultSource != nil else {
            // Typing in the overview filters the whole library.
            if !filterText.isEmpty {
                let text = filterText
                go(to: .allFiles)
                filterText = text
            }
            return
        }
        if filterText.isEmpty {
            showResults()
            return
        }
        filterTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            showResults()
        }
    }

    /// The index changed (a scan finished, a folder was added): reload what is shown.
    func indexChanged() async {
        results.reload()
        await loadSubfolders()
    }

    /// Loads the current folder's subfolders (cached by `LibraryModel` per index revision).
    func loadSubfolders() async {
        guard let location = currentLocation else {
            subfolders = []
            return
        }
        guard let loaded = try? await library.subfolders(of: location), location == currentLocation else { return }
        subfolders = loaded
    }

    /// Opens files in their default apps. Many at once asks first, as the Finder does.
    func open(_ files: [FileItem]) {
        let urls = files.compactMap(library.url(for:))
        guard !urls.isEmpty else {
            NSSound.beep()
            return
        }
        if urls.count > 10 {
            let alert = NSAlert()
            alert.messageText = String(localized: "Open \(urls.count) files?")
            alert.informativeText = String(localized: "Each file opens in its default app.")
            alert.addButton(withTitle: String(localized: "Open"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        for url in urls { NSWorkspace.shared.open(url) }
    }

    /// Opens the selection (Go ▸ Open, ⌘↓).
    func openSelection() {
        open(results.selectedFiles)
    }

    func showInFinder(_ location: FolderLocation) {
        if let url = library.url(for: location) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    // MARK: - Presentation

    var title: String {
        switch place {
        case .allFiles: String(localized: "All Files")
        case .untagged: String(localized: "Untagged")
        case .recentlyAdded: String(localized: "Recently Added")
        case .unavailable: String(localized: "Missing & Offline")
        case .overview, nil: library.name
        case .folder(let location): location.name ?? library.root(location.rootID)?.name ?? library.name
        }
    }

    var inspectorSubject: InspectorSubject {
        guard let place else { return .nothing }
        if place == .overview { return .library }
        switch results.selection.count {
        case 0:
            guard let location = place.location else { return .library }
            if location.isRoot, let root = library.root(location.rootID) { return .root(root) }
            return .folder(location, parentSummary(of: location))
        case 1:
            return results.file(id: results.selection.first!).map(InspectorSubject.file) ?? .loading
        default:
            return .files(results.selection)
        }
    }

    /// The summary of a folder as its parent lists it (totals for everything below it), if cached.
    private func parentSummary(of location: FolderLocation) -> FolderSummary? {
        guard let parent = location.parent else { return nil }
        return library.cachedSubfolders(of: parent)?.first { $0.location == location }
    }
}
