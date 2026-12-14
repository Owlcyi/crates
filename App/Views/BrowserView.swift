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

    private var library: LibraryModel { browser.library }

    var body: some View {
        NavigationSplitView {
            SidebarView(browser: browser, store: store, actions: actions, switchLibrary: switchLibrary)
                .navigationSplitViewColumnWidth(min: 200, ideal: 236, max: 340)
        } detail: {
            detail
                .inspector(isPresented: $browser.isInspectorPresented) {
                    InspectorView(browser: browser)
                        .inspectorColumnWidth(min: 240, ideal: 280, max: 380)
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
            case nil:
                ContentUnavailableView("Nothing Selected", systemImage: "sidebar.left",
                                       description: Text("Choose the overview or a folder in the sidebar."))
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
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Inspector", systemImage: "sidebar.trailing") { browser.isInspectorPresented.toggle() }
                .help(browser.isInspectorPresented ? "Hide the inspector" : "Show the inspector")
        }
    }

    /// In a folder, scans its root; in the overview, every root.
    private func scan() {
        if let root = browser.currentRoot { library.scan(root.id) } else { library.scanAll() }
    }

    private func addFolders(_ urls: [URL]) async {
        let added = await library.addFolders(urls)
        if added.count == 1, let root = added.first { browser.go(to: .folder(FolderLocation(rootID: root.id))) }
    }

    private var subtitle: String {
        if case .folder = browser.place { return library.name }
        guard let statistics = library.statistics else { return "" }
        return inflected("^[\(statistics.fileCount) file](inflect: true)")
    }

    private var hasActionError: Binding<Bool> {
        Binding(get: { library.actionError != nil }, set: { if !$0 { library.actionError = nil } })
    }
}
