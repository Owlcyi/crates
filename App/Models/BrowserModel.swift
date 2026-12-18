import AppKit
import CratesCore
import Foundation
import Observation

/// A place the sidebar can select. Collections (S7) join this enum when their milestone adds them,
/// each mapping to a `ResultSource`.
enum SidebarItem: Hashable, Sendable {
    case allFiles
    case untagged
    case recentlyAdded
    case unavailable
    case overview
    case folder(FolderLocation)
    /// A tag: its files and its subtags' files.
    case tag(Int64)
    /// The window's search by tags, kind, location and date (`BrowserModel.search`).
    case search

    var location: FolderLocation? {
        if case .folder(let location) = self { location } else { nil }
    }

    var tagID: Int64? {
        if case .tag(let id) = self { id } else { nil }
    }

    /// Whether the files shown depend on tags, so they reload when tags change.
    var dependsOnTags: Bool {
        switch self {
        case .untagged, .tag, .search: true
        default: false
        }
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
        case .tag(let id): .tag(id)
        // The browser supplies the search itself (`BrowserModel.source(for:)`).
        case .search: .search(LibrarySearch())
        case .overview: nil
        }
    }

    /// Places of one kind share a remembered order.
    fileprivate var sortKey: String {
        switch self {
        case .folder: "folder"
        case .tag: "tag"
        default: String(describing: self)
        }
    }

    fileprivate var defaultSort: ResultSort {
        switch self {
        case .folder, .unavailable, .overview: .name
        case .allFiles, .untagged, .tag, .search: .newestFirst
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

/// A tag sheet a window shows.
enum TagSheet: Identifiable, Equatable {
    /// A new tag, at the top level or under a parent.
    case create(parent: Int64?)
    case edit(Int64)
    /// Choosing a new parent for a tag.
    case move(Int64)
    /// Adding and removing tags on files (Tag Selection, ⌘T).
    case assign([Int64])
    /// Every tag, searchable (Manage Tags).
    case manage

    var id: String {
        switch self {
        case .create(let parent): "create-\(parent.map(String.init) ?? "top")"
        case .edit(let id): "edit-\(id)"
        case .move(let id): "move-\(id)"
        case .assign(let ids): "assign-\(ids.count)-\(ids.first ?? 0)"
        case .manage: "manage"
        }
    }
}

/// A tag deletion waiting for confirmation, with what it would do.
struct PendingTagDeletion: Identifiable {
    let id: Int64
    let impact: TagDeletionImpact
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
    /// The window's search (shown at `.search`). It stays when the window goes elsewhere, so Back
    /// and the Search command return to it as it was.
    var search = LibrarySearch() {
        didSet {
            guard search != oldValue else { return }
            // An edit ends the notice about deleted tags; the pruning and Restore set it first.
            if let removed = removedSearchTags, !removed.isCurrent(for: search) { removedSearchTags = nil }
            rememberSearchTagNames()
            searchChanged()
        }
    }
    /// Tags deleted while in the search, for the search bar's notice (and Restore after Undo).
    private(set) var removedSearchTags: RemovedSearchTags?
    /// The current folder's subfolders, shown above its files.
    private(set) var subfolders: [FolderSummary] = []
    /// Sidebar folders whose disclosure triangle is open.
    var expandedFolders: Set<FolderLocation> = []
    /// Sidebar tags whose disclosure triangle is open.
    var expandedTags: Set<Int64> = []
    /// The tag sheet shown, if any.
    var tagSheet: TagSheet?
    /// A tag deletion the user is asked to confirm.
    var pendingTagDeletion: PendingTagDeletion?
    var isInspectorPresented = true
    var isImportingFolders = false
    /// A request from Edit ▸ Filter (⌘F): the view focuses the search field, then resets this.
    var wantsSearchFocus = false

    @ObservationIgnored private var sorts: [String: ResultSort] = [:]
    @ObservationIgnored private var filterTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    /// The names of the search's tags, kept so a deleted one can still be named.
    @ObservationIgnored private var searchTagNames: [Int64: String] = [:]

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
                guard let self else { return [] }
                var items: [ResultsMenuItem] = []
                if files.count == 1, place?.location != files[0].folder {
                    items.append(ResultsMenuItem(title: String(localized: "Show in Enclosing Folder")) { [weak self] in
                        self?.showInEnclosingFolder(files[0])
                    })
                }
                let ids = files.map(\.id)
                items.append(ResultsMenuItem(title: String(localized: "Tags…")) { [weak self] in
                    self?.tagSheet = .assign(ids)
                })
                if let tag = place?.tagID, let name = library.tags.graph[tag]?.name {
                    let title = files.count == 1
                        ? String(localized: "Remove Tag “\(name)”")
                        : String(localized: "Remove Tag “\(name)” from \(files.count) Files")
                    items.append(ResultsMenuItem(title: title) { [weak self] in
                        Task { await self?.removeTag(tag, from: ids) }
                    })
                }
                return items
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

    /// Forgets places that no longer exist (a root no longer in the library, a deleted tag).
    func dropUnknownPlaces() {
        let rootIDs = Set(library.roots.map(\.id))
        let graph = library.tags.graph
        let wasShowing = place
        history.removeAll { item in
            if let location = item.location { return !rootIDs.contains(location.rootID) }
            if let tag = item.tagID { return graph[tag] == nil }
            return false
        }
        if history.current == nil { history.visit(.allFiles) }
        // The search forgets deleted tags and removed folders (the results already leave them out),
        // and remembers the tags for the search bar's notice.
        var pruned = search
        let removed = pruned.removeDeletedTags(known: { graph[$0] != nil }, roots: rootIDs, names: searchTagNames)
        if pruned != search {
            removedSearchTags = RemovedSearchTags.updating(removedSearchTags, removing: removed, leaving: pruned)
            search = pruned
        }
        rememberSearchTagNames()
        if place != wasShowing { didMove() }
    }

    // MARK: - Tags

    /// The browser's window, set by the window's view.
    @ObservationIgnored weak var window: NSWindow?

    /// Where tag changes register their Undo: the browser window's own undo manager, the one Edit ▸ Undo
    /// reaches through the responder chain once the window is key. Read when a change is made, also
    /// from a sheet (a window of its own, whose undo actions would close with it).
    var undoManager: UndoManager? { window?.undoManager }

    /// Tags changed: forget deleted tags, and reload results that depend on tags, keeping the
    /// selection and the scroll position (nothing navigates).
    func tagsChanged() {
        dropUnknownPlaces()
        if place?.dependsOnTags == true { results.reload() }
    }

    /// Asks to confirm deleting a tag, with what it would do.
    func confirmDeletion(of tag: Int64) async {
        do {
            pendingTagDeletion = PendingTagDeletion(id: tag, impact: try await library.tags.deletionImpact(of: tag))
        } catch {
            library.tags.actionError = error.localizedDescription
        }
    }

    func deleteTag(_ tag: Int64) async {
        let name = library.tags.graph[tag]?.name ?? ""
        do {
            try await library.tags.perform(String(localized: "Delete Tag “\(name)”"), undoManager: undoManager) {
                try await $0.deleteTag(tag)
            }
        } catch {
            library.tags.actionError = error.localizedDescription
        }
    }

    func assignTags(_ tags: [Int64], to files: [Int64]) async {
        guard !tags.isEmpty, !files.isEmpty else { return }
        let name = tags.count == 1 ? String(localized: "Add Tag “\(library.tags.graph[tags[0]]?.name ?? "")”") : String(localized: "Add Tags")
        do {
            try await library.tags.perform(name, undoManager: undoManager) { try await $0.assignTags(tags, to: files) }
        } catch {
            library.tags.actionError = error.localizedDescription
        }
    }

    func removeTag(_ tag: Int64, from files: [Int64]) async {
        guard !files.isEmpty else { return }
        let name = String(localized: "Remove Tag “\(library.tags.graph[tag]?.name ?? "")”")
        do {
            try await library.tags.perform(name, undoManager: undoManager) { try await $0.removeTags([tag], from: files) }
        } catch {
            library.tags.actionError = error.localizedDescription
        }
    }

    /// Moves a tag under another (nil: the top level), as a drop or the Move commands do.
    func moveTag(_ tag: Int64, to parent: Int64?, at index: Int? = nil) async {
        let graph = library.tags.graph
        guard graph.canMove(tag, under: parent) else {
            NSSound.beep()
            return
        }
        let name = String(localized: "Move Tag “\(graph[tag]?.name ?? "")”")
        let from = graph.primaryParent(of: tag)
        do {
            try await library.tags.perform(name, undoManager: undoManager) {
                try await $0.moveTag(tag, to: parent, at: index, replacing: from)
            }
            if let parent { expandedTags.insert(parent) }
        } catch {
            library.tags.actionError = error.localizedDescription
        }
    }

    /// Moves a tag one place up or down among its siblings.
    func reorderTag(_ tag: Int64, by offset: Int) async {
        let graph = library.tags.graph
        let parent = graph.primaryParent(of: tag)
        let siblings = graph.siblings(under: parent)
        guard let index = siblings.firstIndex(of: tag) else { return }
        let target = index + offset
        guard siblings.indices.contains(target) else { return }
        await moveTag(tag, to: parent, at: target)
    }

    /// Opens Tag Selection for the selected files (⌘T).
    func tagSelection() {
        let ids = results.selection.sorted()
        guard !ids.isEmpty else { return }
        tagSheet = .assign(ids)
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

    private func showResults(revealing file: Int64? = nil, refining: Bool = false) {
        guard let place, let source = source(for: place) else { return }
        results.show(ResultQuery(source: source, sort: rememberedSort, nameFilter: filterText), revealing: file, refining: refining)
    }

    /// What a place shows; the search place shows the window's search.
    private func source(for place: SidebarItem) -> ResultSource? {
        place == .search ? .search(search) : place.resultSource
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

    // MARK: - Search

    /// Opens the search. From a tag or a folder it starts a new search for that tag or within that
    /// folder; from anywhere else it shows the window's search as it was left.
    func showSearch() {
        guard place != .search else { return }
        if let tag = place?.tagID {
            search = LibrarySearch(includedTags: [tag])
        } else if let location = currentLocation {
            search = LibrarySearch(location: location)
        }
        go(to: .search)
    }

    /// Adds a tag to the search (opening it), or, with `excluding`, leaves its files out.
    func searchFor(tag: Int64, excluding: Bool = false) {
        // Edited first, so opening the search shows it already edited (one query, no flash of the old one).
        if excluding { search.exclude(tag) } else { search.include(tag) }
        if place != .search { go(to: .search) }
    }

    func clearSearch() {
        search = LibrarySearch()
    }

    /// Puts deleted tags that exist again (after Undo) back in the search where they were.
    func restoreRemovedSearchTags() {
        guard let removed = removedSearchTags else { return }
        let (restored, rest) = removed.restore(into: search, exists: { library.tags.graph[$0] != nil })
        removedSearchTags = rest
        search = restored
    }

    func dismissRemovedSearchTags() {
        removedSearchTags = nil
    }

    /// Tag names as they are now, for the search's tags (renames included).
    private func rememberSearchTagNames() {
        let graph = library.tags.graph
        var names: [Int64: String] = [:]
        for id in search.includedTags + search.excludedTags {
            names[id] = graph[id]?.name ?? searchTagNames[id]
        }
        searchTagNames = names
    }

    /// Closes the search (the toolbar button): back to the place before it, past any earlier visit
    /// to the search that pruned history left next to it; All Files when there is none. Forward
    /// returns to the search.
    func closeSearch() {
        guard place == .search else { return }
        selectionCleared = false
        while history.current == .search, history.canGoBack { history.goBack() }
        if history.current == .search { history.visit(.allFiles) }
        didMove()
    }

    /// Edits show after a short pause, so clicking several kinds or typing quickly runs one query;
    /// the selected files that still match stay selected.
    private func searchChanged() {
        searchTask?.cancel()
        guard place == .search else { return }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(80))
            // Leaving the search during the pause shows that place instead; it must not inherit this.
            guard !Task.isCancelled, place == .search else { return }
            showResults(refining: true)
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
        case .tag(let id): library.tags.graph.displayName(of: id)
        case .search: String(localized: "Search")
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
