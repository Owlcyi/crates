import AppKit
import CratesCore
import Foundation
import Observation

/// A place the sidebar can select, each mapping to a `ResultSource`.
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
    /// A manual collection: the files the user put in it.
    case collection(Int64)
    /// A saved search, run as this window has it (`BrowserModel.sessions`).
    case savedSearch(Int64)

    var location: FolderLocation? {
        if case .folder(let location) = self { location } else { nil }
    }

    /// The manual collection shown, if any.
    var collectionID: Int64? {
        if case .collection(let id) = self { id } else { nil }
    }

    var tagID: Int64? {
        if case .tag(let id) = self { id } else { nil }
    }

    var savedSearchID: Int64? {
        if case .savedSearch(let id) = self { id } else { nil }
    }

    /// The window's search or a saved search: places that show the search bar.
    var isSearch: Bool {
        self == .search || savedSearchID != nil
    }

    /// Whether the files shown depend on tags, so they reload when tags change.
    var dependsOnTags: Bool {
        switch self {
        case .untagged, .tag, .search, .savedSearch: true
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
        case .search, .savedSearch: .search(LibrarySearch())
        case .collection(let id): .collection(id)
        case .overview: nil
        }
    }

    /// Places of one kind share a remembered order.
    fileprivate var sortKey: String {
        switch self {
        case .folder: "folder"
        case .tag: "tag"
        case .collection: "collection"
        case .savedSearch: "savedSearch"
        default: String(describing: self)
        }
    }

    fileprivate var defaultSort: ResultSort {
        switch self {
        case .folder, .unavailable, .overview: .name
        case .allFiles, .untagged, .tag, .search, .savedSearch: .newestFirst
        case .recentlyAdded: .recentlyAddedFirst
        case .collection: .collectionOrder
        }
    }
}

/// A collection sheet a window shows.
enum CollectionSheet: Identifiable, Equatable {
    /// A new collection, with these files (none: empty).
    case create(files: [Int64])
    case rename(Int64)

    var id: String {
        switch self {
        case .create(let files): "create-\(files.count)-\(files.first ?? 0)"
        case .rename(let id): "rename-\(id)"
        }
    }
}

/// A saved-search sheet a window shows.
enum SavedSearchSheet: Identifiable, Equatable {
    /// Save the search shown as a new saved search (from the window's search, or Save as New).
    case saveNew

    var id: String { "saveNew" }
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
    /// The collection sheet shown, if any.
    var collectionSheet: CollectionSheet?
    /// A collection the user is asked to confirm deleting.
    var pendingCollectionDeletion: LibraryCollection?
    /// Saved searches opened in this window, as stored and as edited here. Kept while the window is
    /// open, so going elsewhere and back keeps unsaved edits.
    private(set) var sessions: [Int64: SavedSearchSession] = [:]
    var savedSearchSheet: SavedSearchSheet?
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
                // A saved search keeps its own order, saved with it.
                if let id = place.savedSearchID { sessions[id]?.sort = sort } else { sorts[place.sortKey] = sort }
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
                items.append(addToCollectionMenu(ids))
                if let collection = place?.collectionID, let name = library.collections[collection]?.name {
                    let title = files.count == 1
                        ? String(localized: "Remove from “\(name)”")
                        : String(localized: "Remove \(files.count) Files from “\(name)”")
                    items.append(ResultsMenuItem(title: title) { [weak self] in
                        Task { await self?.removeFiles(ids, from: collection) }
                    })
                }
                if let tag = place?.tagID, let name = library.tags.graph[tag]?.name {
                    let title = files.count == 1
                        ? String(localized: "Remove Tag “\(name)”")
                        : String(localized: "Remove Tag “\(name)” from \(files.count) Files")
                    items.append(ResultsMenuItem(title: title) { [weak self] in
                        Task { await self?.removeTag(tag, from: ids) }
                    })
                }
                return items
            },
            delete: { [weak self] ids in
                // In a collection, Delete removes the selected files from it (never the files themselves).
                guard let self, let collection = place?.collectionID, !ids.isEmpty else { return false }
                Task { await self.removeFiles(ids.sorted(), from: collection) }
                return true
            }
        )
        closeGuard.browser = self
        UnsavedSearches.register(self)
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
            if let collection = item.collectionID { return library.collections[collection] == nil }
            if let saved = item.savedSearchID { return library.collections[saved] == nil }
            return false
        }
        sessions = sessions.filter { library.collections[$0.key] != nil }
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

    // MARK: - Collections

    /// Collections changed: forget deleted ones, and reload a collection's results, keeping the
    /// selection and the scroll position.
    func collectionsChanged() {
        dropUnknownPlaces()
        if place?.collectionID != nil { results.reload() }
        Task { await refreshSessions() }
    }

    /// The Add to Collection submenu for files: every collection, then a new one.
    func addToCollectionMenu(_ ids: [Int64]) -> ResultsMenuItem {
        var children = library.collections.collections.map { collection in
            ResultsMenuItem(title: collection.name, enabled: collection.id != place?.collectionID) { [weak self] in
                Task { await self?.addFiles(ids, to: collection.id) }
            }
        }
        if !children.isEmpty { children.append(.separator) }
        children.append(ResultsMenuItem(title: String(localized: "New Collection with Selection…")) { [weak self] in
            self?.collectionSheet = .create(files: ids)
        })
        return ResultsMenuItem(title: String(localized: "Add to Collection"), children: children)
    }

    /// Creates a collection (with files) and shows it. Throws a refused name for the sheet to show.
    func createCollection(named name: String, files: [Int64]) async throws {
        let change = try await library.collections.perform(String(localized: "New Collection"), undoManager: undoManager) {
            try await $0.createCollection(named: name, files: files)
        }
        if let id = change.collectionID { go(to: .collection(id)) }
    }

    func renameCollection(_ id: Int64, to name: String) async throws {
        try await library.collections.perform(String(localized: "Rename Collection"), undoManager: undoManager) {
            try await $0.renameCollection(id, to: name)
        }
    }

    /// Asks to confirm deleting a collection or saved search.
    func confirmCollectionDeletion(_ id: Int64) {
        pendingCollectionDeletion = library.collections[id]
    }

    func deleteCollection(_ id: Int64) async {
        let collection = library.collections[id]
        let name = collection?.kind == .savedSearch
            ? String(localized: "Delete Saved Search “\(collection?.name ?? "")”")
            : String(localized: "Delete Collection “\(collection?.name ?? "")”")
        do {
            try await library.collections.perform(name, undoManager: undoManager) { try await $0.deleteCollection(id) }
        } catch {
            library.collections.actionError = error.localizedDescription
        }
    }

    func moveCollection(_ id: Int64, to index: Int) async {
        let name = String(localized: "Move “\(library.collections[id]?.name ?? "")”")
        do {
            try await library.collections.perform(name, undoManager: undoManager) { try await $0.moveCollection(id, to: index) }
        } catch {
            library.collections.actionError = error.localizedDescription
        }
    }

    func addFiles(_ files: [Int64], to id: Int64) async {
        guard !files.isEmpty else { return }
        let name = String(localized: "Add to “\(library.collections[id]?.name ?? "")”")
        do {
            try await library.collections.perform(name, undoManager: undoManager) { try await $0.addFiles(files, to: id) }
        } catch {
            library.collections.actionError = error.localizedDescription
        }
    }

    func removeFiles(_ files: [Int64], from id: Int64) async {
        guard !files.isEmpty else { return }
        let name = String(localized: "Remove from “\(library.collections[id]?.name ?? "")”")
        do {
            try await library.collections.perform(name, undoManager: undoManager) { try await $0.removeFiles(files, from: id) }
        } catch {
            library.collections.actionError = error.localizedDescription
        }
    }

    /// New Collection with Selection (⌃⌘N): names a new collection holding the selected files.
    func newCollectionWithSelection() {
        let ids = results.selectedIDsInOrder
        guard !ids.isEmpty else { return }
        collectionSheet = .create(files: ids)
    }

    // MARK: - Saved searches

    /// The saved search shown, as this window has it.
    var activeSession: SavedSearchSession? {
        place?.savedSearchID.flatMap { sessions[$0] }
    }

    /// Saved searches with unsaved edits in this window, for the close and quit prompts.
    var editedSessions: [SavedSearchSession] {
        sessions.values.filter(\.isEdited).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func isEdited(_ id: Int64) -> Bool {
        sessions[id]?.isEdited ?? false
    }

    private func openSession(_ id: Int64) async {
        guard sessions[id] == nil else { return }
        do {
            let (collection, resolved) = try await library.collections.savedSearch(id)
            if sessions[id] == nil { sessions[id] = SavedSearchSession(collection: collection, resolved: resolved) }
            rememberSearchTagNames()
        } catch {
            library.collections.actionError = error.localizedDescription
        }
    }

    /// Reads every open saved search again (it was saved, undone, or the library changed under
    /// it), keeping this window's edits; then shows the current one again.
    func refreshSessions(reloading: Bool = true) async {
        guard !sessions.isEmpty else { return }
        let before = activeSession
        for id in Array(sessions.keys) {
            guard let (collection, resolved) = try? await library.collections.savedSearch(id) else {
                sessions[id] = nil
                continue
            }
            sessions[id]?.storedChanged(collection: collection, resolved: resolved)
        }
        rememberSearchTagNames()
        if reloading, place?.savedSearchID != nil, activeSession != before { showResults(refining: true) }
    }

    /// Edits the description of the saved search shown (an edit like any other: Save keeps it).
    func setDescription(_ text: String) {
        guard let id = place?.savedSearchID else { return }
        sessions[id]?.description = text
    }

    /// File ▸ Save (⌘S): saves the saved search shown, or asks to name the window's search.
    func saveSearch() {
        if let session = activeSession {
            guard session.isEdited else { return }
            Task { _ = await save(session.id) }
        } else if place == .search {
            savedSearchSheet = .saveNew
        }
    }

    var canSaveSearch: Bool {
        if let session = activeSession { return session.isEdited }
        return place == .search && !search.isEmpty
    }

    /// Saves a session's edits. Returns whether it was saved.
    @discardableResult
    func save(_ id: Int64) async -> Bool {
        guard let session = sessions[id] else { return false }
        do {
            try await library.collections.perform(String(localized: "Save Search “\(session.name)”"), undoManager: undoManager) {
                try await $0.updateSavedSearch(id, search: session.search, description: session.description, sort: session.sort)
            }
            await refreshSessions()
            return true
        } catch {
            library.collections.actionError = error.localizedDescription
            return false
        }
    }

    /// File ▸ Revert to Saved.
    func revertSavedSearch() {
        guard let id = place?.savedSearchID, sessions[id]?.isEdited == true else { return }
        sessions[id]?.revert()
        rememberSearchTagNames()
        showResults(refining: true)
    }

    /// Drops every unsaved edit (Don't Save when closing).
    func discardEdits() {
        for id in sessions.keys { sessions[id]?.revert() }
    }

    /// Saves every edited session (Save All when closing). Returns whether all were saved.
    func saveAll() async -> Bool {
        var saved = true
        for session in editedSessions where !(await save(session.id)) { saved = false }
        return saved
    }

    /// Saves the search shown as a new saved search and shows it. From a saved search (Save as
    /// New), the original keeps what it had stored; its edits move to the new one.
    func createSavedSearch(named name: String, description: String?) async throws {
        let original = activeSession
        let search = activeSearch
        let sort = self.sort
        let change = try await library.collections.perform(String(localized: "Save Search"), undoManager: undoManager) {
            try await $0.createSavedSearch(named: name, search: search, description: description, sort: sort)
        }
        if let original { sessions[original.id]?.revert() }
        if let id = change.collectionID { go(to: .savedSearch(id)) }
    }

    /// File ▸ Save as New Search… (⇧⌘S).
    func saveAsNewSearch() {
        guard place?.isSearch == true else { return }
        savedSearchSheet = .saveNew
    }

    /// A copy of a saved search, as stored, named "… copy"; shows it.
    func duplicateSavedSearch(_ id: Int64) async {
        do {
            let name = try await library.collections.copyName(for: id)
            let change = try await library.collections.perform(String(localized: "Duplicate “\(library.collections[id]?.name ?? "")”"),
                                                               undoManager: undoManager) {
                try await $0.duplicateSavedSearch(id, named: name)
            }
            if let copy = change.collectionID { go(to: .savedSearch(copy)) }
        } catch {
            library.collections.actionError = error.localizedDescription
        }
    }

    /// The library folder at a URL chosen in Finder (Choose Folder…), if it is in the library.
    func folderLocation(at url: URL) -> FolderLocation? {
        let path = url.standardizedFileURL.path
        for root in library.roots {
            let rootPath = URL(fileURLWithPath: root.path).standardizedFileURL.path
            if path == rootPath { return FolderLocation(rootID: root.id) }
            if path.hasPrefix(rootPath + "/") { return FolderLocation(rootID: root.id, path: String(path.dropFirst(rootPath.count + 1))) }
        }
        return nil
    }

    // MARK: - Tags

    /// The browser's window, set by the window's view. Closing it asks first while saved searches
    /// have unsaved edits (`WindowCloseGuard`).
    @ObservationIgnored weak var window: NSWindow? {
        didSet { if let window { closeGuard.install(on: window) } }
    }
    @ObservationIgnored private let closeGuard = WindowCloseGuard()

    /// Where tag changes register their Undo: the browser window's own undo manager, the one Edit ▸ Undo
    /// reaches through the responder chain once the window is key. Read when a change is made, also
    /// from a sheet (a window of its own, whose undo actions would close with it).
    var undoManager: UndoManager? { window?.undoManager }

    /// Tags changed: forget deleted tags, and reload results that depend on tags, keeping the
    /// selection and the scroll position (nothing navigates).
    func tagsChanged() {
        dropUnknownPlaces()
        if place?.dependsOnTags == true { results.reload() }
        Task { await refreshSessions() }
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
        if let id = place.savedSearchID { return sessions[id]?.sort ?? place.defaultSort }
        return sorts[place.sortKey] ?? place.defaultSort
    }

    /// The orders the current place offers: Collection Order only in a collection.
    var sortFields: [ResultSort.Field] {
        ResultSort.Field.allCases.filter { $0 != .collectionOrder || place?.collectionID != nil }
    }

    func setSort(_ sort: ResultSort) {
        results.sort(by: sort)
    }

    private func showResults(revealing file: Int64? = nil, refining: Bool = false) {
        guard let place else { return }
        if let id = place.savedSearchID, sessions[id] == nil {
            // Opened for the first time in this window: read it, then show it.
            Task {
                await openSession(id)
                if self.place == place { showResults(revealing: file) }
            }
            return
        }
        guard let source = source(for: place) else { return }
        results.show(ResultQuery(source: source, sort: rememberedSort, nameFilter: filterText), revealing: file, refining: refining)
    }

    /// What a place shows; the search place shows the window's search.
    private func source(for place: SidebarItem) -> ResultSource? {
        if place == .search { return .search(search) }
        if let id = place.savedSearchID { return sessions[id].map { .search($0.search) } }
        return place.resultSource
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

    /// Adds a tag to the search shown (a saved one, as an edit), or opens the window's search with
    /// it; with `excluding`, leaves its files out.
    func searchFor(tag: Int64, excluding: Bool = false) {
        if place?.savedSearchID != nil {
            if excluding { activeSearch.exclude(tag) } else { activeSearch.include(tag) }
            return
        }
        // Edited first, so opening the search shows it already edited (one query, no flash of the old one).
        if excluding { search.exclude(tag) } else { search.include(tag) }
        if place != .search { go(to: .search) }
    }

    /// The search the search bar edits: a saved search's (as edited in this window) or the window's.
    var activeSearch: LibrarySearch {
        get {
            if let id = place?.savedSearchID, let session = sessions[id] { return session.search }
            return search
        }
        set {
            if let id = place?.savedSearchID {
                // Still being read: nothing to edit yet (and the window's own search isn't shown).
                guard sessions[id] != nil, sessions[id]?.search != newValue else { return }
                sessions[id]?.search = newValue
                rememberSearchTagNames()
                searchChanged()
            } else {
                search = newValue
            }
        }
    }

    func clearSearch() {
        if place?.savedSearchID != nil {
            // Clear is explicit, so it clears what can't be found too; nothing is stored until Save.
            var cleared = LibrarySearch()
            cleared.strictTags = true
            activeSearch = cleared
        } else {
            search = LibrarySearch()
        }
    }

    /// The name a search's tag had when last seen, for a tag deleted while in the search.
    func lastKnownName(ofTag id: Int64) -> String? {
        library.tags.graph[id]?.name ?? searchTagNames[id]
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
        var ids = search.includedTags + search.excludedTags
        for session in sessions.values { ids += session.search.includedTags + session.search.excludedTags }
        for id in ids {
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
        guard let shown = place, shown.isSearch else { return }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(80))
            // Leaving the search during the pause shows that place instead; it must not inherit this.
            guard !Task.isCancelled, place == shown else { return }
            showResults(refining: true)
        }
    }

    /// The index changed (a scan finished, a folder was added): reload what is shown.
    func indexChanged() async {
        // Saved searches first: a scan may have found that a saved folder moved, which changes the
        // search itself, not only its results.
        let before = activeSession
        await refreshSessions(reloading: false)
        if activeSession != before { showResults(refining: true) } else { results.reload() }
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
        case .collection(let id): library.collections[id]?.name ?? String(localized: "Collection")
        case .savedSearch(let id): sessions[id]?.name ?? library.collections[id]?.name ?? String(localized: "Saved Search")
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
