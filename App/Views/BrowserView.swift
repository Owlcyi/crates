import CratesCore
import SwiftUI
import UniformTypeIdentifiers

/// One library's window: sidebar, content and inspector, and the toolbar over them.
struct BrowserView: View {
    @Bindable var browser: BrowserModel
    let store: LibraryStore
    let actions: WindowActions
    let switchLibrary: (UUID) -> Void

    @State private var isDropTargeted = false
    @FocusState private var isSearchFocused: Bool

    private var library: LibraryModel { browser.library }

    var body: some View {
        NavigationSplitView {
            SidebarView(browser: browser, store: store, actions: actions, switchLibrary: switchLibrary)
                .navigationSplitViewColumnWidth(min: 200, ideal: 236, max: 340)
        } detail: {
            // One search field for every place: a `.searchable` per place makes SwiftUI add the new
            // toolbar item before removing the old one, which NSToolbar refuses (a crash).
            detail
                .modifier(FilterField(browser: browser, isFocused: $isSearchFocused))
                .inspector(isPresented: $browser.isInspectorPresented) {
                    InspectorView(browser: browser)
                        .inspectorColumnWidth(min: 240, ideal: 290, max: 400)
                }
        }
        .navigationTitle(browser.title)
        .navigationSubtitle(subtitle)
        .toolbar { toolbar }
        .fileImporter(isPresented: $browser.isImportingFolders, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await addFolders(urls) }
            case .failure(let error): library.actionError = error.localizedDescription
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            guard !folders.isEmpty else { return false }
            Task { await addFolders(folders) }
            return true
        } isTargeted: { isDropTargeted = $0 }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(.tint, lineWidth: 3)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: library.roots) { browser.dropUnknownPlaces() }
        // Tags changed: results that depend on tags reload, keeping the selection.
        .onChange(of: library.tags.revision) { browser.tagsChanged() }
        // Tag changes register their Undo with the window's own undo manager: the one Edit ▸ Undo
        // reaches through the responder chain (SwiftUI's environment value is a different object).
        .background(WindowReader { browser.window = $0 })
        .sheet(item: $browser.tagSheet) { sheet in
            switch sheet {
            case .create(let parent): TagEditorSheet(browser: browser, mode: .create(parent: parent))
            case .edit(let id): TagEditorSheet(browser: browser, mode: .edit(id))
            case .move(let id): TagMoveSheet(browser: browser, id: id)
            case .assign(let ids): TagSelectionSheet(browser: browser, ids: ids)
            case .manage: TagManagerSheet(browser: browser)
            }
        }
        .tagDeletionAlert(browser: browser, pending: $browser.pendingTagDeletion)
        .sheet(item: $browser.collectionSheet) { sheet in CollectionNameSheet(browser: browser, sheet: sheet) }
        .sheet(item: $browser.savedSearchSheet) { _ in SaveSearchSheet(browser: browser) }
        .collectionDeletionAlert(browser: browser, pending: $browser.pendingCollectionDeletion)
        // Collections changed: a collection's results reload, keeping the selection.
        .onChange(of: library.collections.revision) { browser.collectionsChanged() }
        .alert("Something Went Wrong", isPresented: hasCollectionError) {
            Button("OK") {}
        } message: {
            Text(library.collections.actionError ?? "")
        }
        .alert("Something Went Wrong", isPresented: hasTagError) {
            Button("OK") {}
        } message: {
            Text(library.tags.actionError ?? "")
        }
        // A scan finished or a folder was added: what is shown may have changed.
        .onChange(of: library.revision) { Task { await browser.indexChanged() } }
        .focusedSceneValue(\.browser, browser)
        .alert("Something Went Wrong", isPresented: hasActionError) {
            Button("OK") {}
        } message: {
            Text(library.actionError ?? "")
        }
    }

    @ViewBuilder private var detail: some View {
        switch library.phase {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView("Can’t Read Library", systemImage: "exclamationmark.triangle", description: Text(message))
        case .ready:
            switch browser.place {
            case .overview:
                LibraryOverviewView(browser: browser)
            case .folder(let location):
                FolderBrowserView(browser: browser, location: location)
            case .some(let place):
                LibraryResultsView(browser: browser, place: place)
            case nil:
                ContentUnavailableView("Nothing Selected", systemImage: "sidebar.left",
                                       description: Text("Choose a place in the sidebar."))
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            ControlGroup {
                Button("Back", systemImage: "chevron.backward") { browser.goBack() }
                    .disabled(!browser.canGoBack)
                    .help("See the previous location")
                Button("Forward", systemImage: "chevron.forward") { browser.goForward() }
                    .disabled(!browser.canGoForward)
                    .help("See the next location")
            }
            .controlGroupStyle(.navigation)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if browser.showsResults {
                Picker("View", selection: Binding(get: { browser.results.viewMode }, set: { browser.results.viewMode = $0 })) {
                    Label("Grid", systemImage: "square.grid.2x2").tag(ResultsModel.ViewMode.grid)
                    Label("List", systemImage: "list.bullet").tag(ResultsModel.ViewMode.list)
                }
                .pickerStyle(.segmented)
                .help("Show the files as a grid of thumbnails or as a list")
                SortMenu(browser: browser)
            }
            if library.isScanning {
                Button("Stop Scanning", systemImage: "stop.circle") { library.cancelAll() }
                    .help("Stop every scan in this library")
            } else {
                Button("Scan", systemImage: "arrow.clockwise") { scan() }
                    .disabled(library.roots.isEmpty)
                    .help(browser.currentRoot.map { "Scan “\($0.name)” for changes" } ?? String(localized: "Scan all folders for changes"))
            }
            Button("Add Folders", systemImage: "folder.badge.plus") { browser.isImportingFolders = true }
                .help("Add folders or drives to this library")
            Toggle(isOn: Binding(get: { browser.place == .search },
                                 set: { on in if on { browser.showSearch() } else { browser.closeSearch() } })) {
                Label("Search Library", systemImage: "line.3.horizontal.decrease.circle")
            }
            .disabled(library.phase != .ready)
            .help(browser.place == .search ? "Close the search and go back" : "Search the library by tags, kind, location and date (⌥⌘F)")
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Inspector", systemImage: "sidebar.trailing") { browser.isInspectorPresented.toggle() }
                .help(browser.isInspectorPresented ? "Hide the inspector" : "Show the inspector")
        }
    }

    /// In a folder, scans its root; elsewhere, every root.
    private func scan() {
        if let root = browser.currentRoot { library.scan(root.id) } else { library.scanAll() }
    }

    private func addFolders(_ urls: [URL]) async {
        let added = await library.addFolders(urls)
        if added.count == 1, let root = added.first { browser.go(to: .folder(FolderLocation(rootID: root.id))) }
    }

    private var subtitle: String {
        if browser.place == .overview || browser.place == nil {
            guard let statistics = library.statistics else { return "" }
            return inflected("^[\(statistics.fileCount) file](inflect: true)")
        }
        // A saved search with unsaved edits: "Library — Edited" (the title already names the search).
        if let session = browser.activeSession, session.isEdited {
            return String(localized: "\(library.name) — Edited")
        }
        return library.name
    }

    private var hasTagError: Binding<Bool> {
        Binding(get: { library.tags.actionError != nil }, set: { if !$0 { library.tags.actionError = nil } })
    }

    private var hasCollectionError: Binding<Bool> {
        Binding(get: { library.collections.actionError != nil }, set: { if !$0 { library.collections.actionError = nil } })
    }

    private var hasActionError: Binding<Bool> {
        Binding(get: { library.actionError != nil }, set: { if !$0 { library.actionError = nil } })
    }
}

/// The toolbar's search field: filters the results shown by name. Edit ▸ Filter (⌘F) focuses it.
private struct FilterField: ViewModifier {
    @Bindable var browser: BrowserModel
    var isFocused: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        content
            .searchable(text: $browser.filterText, placement: .toolbar, prompt: Text("Filter by Name"))
            .searchFocused(isFocused)
            .onChange(of: browser.wantsSearchFocus, initial: true) { _, wants in
                guard wants else { return }
                isFocused.wrappedValue = true
                browser.wantsSearchFocus = false
            }
    }
}

/// How the results are ordered, for the grid (the list also sorts by its column headers).
struct SortMenu: View {
    let browser: BrowserModel

    var body: some View {
        Menu {
            Picker("Sort By", selection: field) {
                ForEach(browser.sortFields, id: \.self) { field in
                    Text(field.title).tag(field)
                }
            }
            .pickerStyle(.inline)
            Picker("Order", selection: ascending) {
                Text(browser.sort.field.ascendingTitle).tag(true)
                Text(browser.sort.field.descendingTitle).tag(false)
            }
            .pickerStyle(.inline)
        } label: {
            Label("Sort By", systemImage: "arrow.up.arrow.down")
        }
        .help("Change how the files are ordered")
    }

    private var field: Binding<ResultSort.Field> {
        Binding(get: { browser.sort.field }, set: { field in
            browser.setSort(ResultSort(field, ascending: field == .name || field == .kind))
        })
    }

    private var ascending: Binding<Bool> {
        Binding(get: { browser.sort.ascending }, set: { browser.setSort(ResultSort(browser.sort.field, ascending: $0)) })
    }
}

extension ResultSort.Field {
    var title: String {
        switch self {
        case .name: String(localized: "Name")
        case .kind: String(localized: "Kind")
        case .size: String(localized: "Size")
        case .dateModified: String(localized: "Date Modified")
        case .dateAdded: String(localized: "Date Added")
        case .collectionOrder: String(localized: "Collection Order")
        }
    }

    var ascendingTitle: String {
        switch self {
        case .name, .kind: String(localized: "A to Z")
        case .size: String(localized: "Smallest First")
        case .dateModified, .dateAdded: String(localized: "Oldest First")
        case .collectionOrder: String(localized: "First Added First")
        }
    }

    var descendingTitle: String {
        switch self {
        case .name, .kind: String(localized: "Z to A")
        case .size: String(localized: "Largest First")
        case .dateModified, .dateAdded: String(localized: "Newest First")
        case .collectionOrder: String(localized: "Last Added First")
        }
    }
}

/// Hands over the window the view is in, once it is in one.
private struct WindowReader: NSViewRepresentable {
    let update: (NSWindow) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.update = update
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.update = update
        if let window = view.window { update(window) }
    }

    final class ReaderView: NSView {
        var update: (NSWindow) -> Void = { _ in }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { update(window) }
        }
    }
}
