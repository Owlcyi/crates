import AppKit
import CratesCore
import Foundation
import Observation

/// A place the sidebar can select. Collections and tags join this enum when their milestones add them.
enum SidebarItem: Hashable, Sendable {
    case overview
    case folder(FolderLocation)

    var location: FolderLocation? {
        if case .folder(let location) = self { location } else { nil }
    }
}

/// A row of the folder browser: a subfolder or a file.
enum BrowserItem: Identifiable, Hashable {
    case folder(FolderSummary)
    case file(FileItem)

    enum ID: Hashable {
        case folder(FolderLocation)
        case file(Int64)
    }

    var id: ID {
        switch self {
        case .folder(let folder): .folder(folder.location)
        case .file(let file): .file(file.id)
        }
    }

    var name: String {
        switch self {
        case .folder(let folder): folder.name
        case .file(let file): file.name
        }
    }

    // Sort keys: `Table` sorts with key paths, which need non-optional `Comparable` values.
    var sortModified: Date {
        switch self {
        case .folder(let folder): folder.latestModified ?? .distantPast
        case .file(let file): file.modified ?? .distantPast
        }
    }

    var sortSize: Int64 {
        switch self {
        case .folder(let folder): Int64(folder.fileCount)
        case .file(let file): file.size ?? -1
        }
    }

    var kindName: String {
        switch self {
        case .folder: String(localized: "Folder")
        case .file(let file): file.kind.singularName
        }
    }
}

/// What the inspector describes.
enum InspectorSubject {
    case library
    case root(LibraryRoot)
    case folder(FolderLocation, FolderSummary?)
    case file(FileItem)
    case multiple(folders: Int, files: [FileItem])
    case nothing
}

/// One window's browsing state: where it is, what is listed and selected, and how it is sorted and
/// filtered. Business logic stays in `LibraryModel` and CratesCore; this type only decides what the
/// window shows.
@MainActor @Observable
final class BrowserModel {
    enum ContentState: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    let library: LibraryModel
    private(set) var history = NavigationHistory<SidebarItem>(current: .overview)
    /// Set when the user clears the sidebar selection; the history keeps its place.
    private var selectionCleared = false

    private(set) var contentState = ContentState.idle
    private(set) var contents: FolderContents?
    /// Rows to show: the current folder's contents, filtered and sorted, folders first.
    private(set) var visibleItems: [BrowserItem] = []
    var selection: Set<BrowserItem.ID> = []
    var sortOrder = [KeyPathComparator(\BrowserItem.name, comparator: .localizedStandard)] {
        didSet { rebuildItems() }
    }
    var filterText = "" {
        didSet { rebuildItems() }
    }
    /// Sidebar folders whose disclosure triangle is open.
    var expandedFolders: Set<FolderLocation> = []
    var isInspectorPresented = true
    var isImportingFolders = false
    /// A request from Edit ▸ Find in Folder (⌘F): the folder view focuses its search field, then resets this.
    var wantsSearchFocus = false

    init(library: LibraryModel) {
        self.library = library
    }

    // MARK: - Navigation

    /// The selected sidebar item; nil when the user cleared the selection.
    var place: SidebarItem? {
        selectionCleared ? nil : history.current
    }

    var currentLocation: FolderLocation? { place?.location }

    var currentRoot: LibraryRoot? { currentLocation.flatMap { library.root($0.rootID) } }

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
        let target: SidebarItem = location.parent.map { .folder($0) } ?? .overview
        go(to: target)
        // Select the folder we came from, as the Finder does.
        if location.parent != nil { selection = [.folder(location)] }
    }

    private func didMove() {
        selection = []
        filterText = ""
        contents = nil
        visibleItems = []
        contentState = .idle
        // Reveal the place in the sidebar tree.
        if let location = currentLocation {
            for ancestor in location.ancestry.dropLast() { expandedFolders.insert(ancestor) }
        }
    }

    /// Forgets places that no longer exist (a root no longer in the library).
    func dropUnknownPlaces() {
        let rootIDs = Set(library.roots.map(\.id))
        history.removeAll { item in item.location.map { !rootIDs.contains($0.rootID) } ?? false }
        if history.current == nil { history.visit(.overview) }
    }

    // MARK: - Contents

    /// Loads the current folder's listing (cached by `LibraryModel` per index revision).
    func loadContents() async {
        guard let location = currentLocation else { return }
        if contents?.location != location { contentState = .loading }
        do {
            let loaded = try await library.contents(of: location)
            guard loaded.location == currentLocation else { return } // the user moved on meanwhile
            contents = loaded
            contentState = .loaded
            let known = Set(loaded.subfolders.map { BrowserItem.ID.folder($0.location) } + loaded.files.map { .file($0.id) })
            selection.formIntersection(known)
            rebuildItems()
        } catch is CancellationError {
            return
        } catch {
            contentState = .failed(error.localizedDescription)
        }
    }

    private func rebuildItems() {
        guard let contents else {
            visibleItems = []
            return
        }
        let query = filterText.trimmingCharacters(in: .whitespaces)
        func matches(_ name: String) -> Bool {
            query.isEmpty || name.localizedStandardContains(query)
        }
        let folders = contents.subfolders.filter { matches($0.name) }.map(BrowserItem.folder).sorted(using: sortOrder)
        let files = contents.files.filter { matches($0.name) }.map(BrowserItem.file).sorted(using: sortOrder)
        visibleItems = folders + files
    }

    func item(_ id: BrowserItem.ID) -> BrowserItem? {
        visibleItems.first { $0.id == id }
    }

    /// Double-click or Return: a folder opens in the browser, a file in its default app.
    func open(_ ids: Set<BrowserItem.ID>) {
        let items = ids.compactMap(item)
        if items.count == 1, case .folder(let folder) = items[0] {
            go(to: .folder(folder.location))
            return
        }
        for case .file(let file) in items {
            if let url = library.url(for: file) { NSWorkspace.shared.open(url) }
        }
    }

    /// Selects the files and folders in the Finder; only items on a reachable root.
    func showInFinder(_ ids: Set<BrowserItem.ID>) {
        let urls: [URL] = ids.compactMap(item).compactMap { item in
            switch item {
            case .folder(let folder): library.url(for: folder.location)
            case .file(let file): library.url(for: file)
            }
        }
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    func showInFinder(_ location: FolderLocation) {
        if let url = library.url(for: location) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    // MARK: - Presentation

    var title: String {
        switch place {
        case .overview, nil: library.name
        case .folder(let location): location.name ?? library.root(location.rootID)?.name ?? library.name
        }
    }

    var inspectorSubject: InspectorSubject {
        switch place {
        case nil: return .nothing
        case .overview: return .library
        case .folder(let location):
            let items = selection.compactMap(item)
            switch items.count {
            case 0:
                if location.isRoot, let root = library.root(location.rootID) { return .root(root) }
                return .folder(location, parentSummary(of: location))
            case 1:
                switch items[0] {
                case .file(let file): return .file(file)
                case .folder(let folder): return .folder(folder.location, folder)
                }
            default:
                let files = items.compactMap { if case .file(let file) = $0 { file } else { nil } }
                return .multiple(folders: items.count - files.count, files: files)
            }
        }
    }

    /// The summary of a folder as its parent lists it (totals for everything below it), if cached.
    private func parentSummary(of location: FolderLocation) -> FolderSummary? {
        guard let parent = location.parent else { return nil }
        return library.cachedContents(of: parent)?.subfolders.first { $0.location == location }
    }
}
