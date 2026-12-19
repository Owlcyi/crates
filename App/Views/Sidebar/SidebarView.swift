import CratesCore
import SwiftUI

/// The library switcher, then the library's places: Library (whole-library results), Saved Searches
/// (once there is one), Tags (the tag tree), Collections (groups of files the user made) and
/// Locations (its folders as a tree). Every place opens the same results grid.
struct SidebarView: View {
    @Bindable var browser: BrowserModel
    let store: LibraryStore
    let actions: WindowActions
    let switchLibrary: (UUID) -> Void

    private var library: LibraryModel { browser.library }

    var body: some View {
        List(selection: $browser.sidebarSelection) {
            Section("Library") {
                ForEach(SidebarItem.libraryPlaces, id: \.self) { place in
                    LibraryPlaceRow(place: place, library: library)
                }
            }
            SidebarSavedSearchesSection(browser: browser)
            SidebarTagsSection(browser: browser)
            SidebarCollectionsSection(browser: browser)
            Section("Locations") {
                ForEach(library.roots) { root in
                    FolderTreeNode(browser: browser, location: FolderLocation(rootID: root.id), root: root, summary: nil)
                }
                if library.roots.isEmpty {
                    Text("No folders yet")
                        .foregroundStyle(.secondary)
                        .selectionDisabled()
                }
            }
        }
        .listStyle(.sidebar)
        // Delete (⌫) on a selected tag, collection or saved search asks to delete it.
        .onDeleteCommand {
            if let tag = browser.place?.tagID { Task { await browser.confirmDeletion(of: tag) } }
            if let collection = browser.place?.collectionID ?? browser.place?.savedSearchID {
                browser.confirmCollectionDeletion(collection)
            }
        }
        .sidebarBar(edge: .top) {
            LibrarySwitcher(library: library, store: store, actions: actions, switchLibrary: switchLibrary) {
                browser.go(to: .overview)
            }
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 6)
        }
        .sidebarBar(edge: .bottom) {
            HStack {
                Button { browser.isImportingFolders = true } label: {
                    Label("Add Folders", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .help("Add folders or drives to this library")
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }
}

private extension View {
    /// Pins content above or below the sidebar list. Rows that scroll beneath it are covered:
    /// macOS 26 draws its scroll edge effect under a bar; earlier systems get a bar background.
    @ViewBuilder
    func sidebarBar<Content: View>(edge: VerticalEdge, @ViewBuilder content: () -> Content) -> some View {
        if #available(macOS 26, *) {
            safeAreaBar(edge: edge, spacing: 0, content: content)
        } else {
            safeAreaInset(edge: edge, spacing: 0) { content().background(.bar) }
        }
    }
}

/// All Files, Untagged, Recently Added or Missing & Offline, with a count where it is known.
private struct LibraryPlaceRow: View {
    let place: SidebarItem
    let library: LibraryModel

    var body: some View {
        Label(title, systemImage: symbol)
            .badge(badge)
            .tag(place)
    }

    private var title: String {
        switch place {
        case .allFiles: String(localized: "All Files")
        case .untagged: String(localized: "Untagged")
        case .recentlyAdded: String(localized: "Recently Added")
        case .unavailable: String(localized: "Missing & Offline")
        default: ""
        }
    }

    private var symbol: String {
        switch place {
        case .allFiles: "photo.on.rectangle.angled"
        case .untagged: "tag.slash"
        case .recentlyAdded: "clock"
        case .unavailable: "exclamationmark.triangle"
        default: "questionmark"
        }
    }

    private var badge: Text? {
        guard let statistics = library.statistics else { return nil }
        switch place {
        case .allFiles: return Text(statistics.fileCount, format: .number)
        case .unavailable where statistics.unavailableCount > 0: return Text(statistics.unavailableCount, format: .number)
        default: return nil
        }
    }
}

/// A folder in the sidebar tree. Children load when the row is first expanded, from the same cached
/// listing the browser uses, so a library with deep trees costs nothing until it is explored.
private struct FolderTreeNode: View {
    let browser: BrowserModel
    let location: FolderLocation
    /// Set for a root, whose subfolders are unknown until its listing loads.
    let root: LibraryRoot?
    /// Set for a subfolder, as its parent's listing describes it.
    let summary: FolderSummary?

    @State private var children: [FolderSummary]?

    private var library: LibraryModel { browser.library }

    private var hasChildren: Bool {
        if let summary { return summary.hasSubfolders }
        return children?.isEmpty == false
    }

    private var isExpanded: Binding<Bool> {
        Binding(
            get: { browser.expandedFolders.contains(location) },
            set: { if $0 { browser.expandedFolders.insert(location) } else { browser.expandedFolders.remove(location) } }
        )
    }

    var body: some View {
        Group {
            if hasChildren {
                DisclosureGroup(isExpanded: isExpanded) {
                    ForEach(children ?? []) { child in
                        FolderTreeNode(browser: browser, location: child.location, root: nil, summary: child)
                    }
                } label: {
                    label
                }
            } else {
                label
            }
        }
        // Roots load at once (to know whether to show a disclosure triangle), subfolders when opened.
        .task(id: LoadKey(revision: library.revision, isExpanded: isExpanded.wrappedValue)) {
            guard root != nil || isExpanded.wrappedValue else { return }
            children = try? await library.subfolders(of: location)
        }
    }

    private var label: some View {
        Label {
            Text(root?.name ?? summary?.name ?? "")
                .lineLimit(1)
                .truncationMode(.middle)
        } icon: {
            Image(systemName: root?.symbol ?? "folder")
        }
        .foregroundStyle(isUnavailable ? .secondary : .primary)
        .badge(badge)
        .tag(SidebarItem.folder(location))
        .contextMenu { menu }
        .help(root.map { "\($0.path)\n\($0.statusDescription)" } ?? location.path)
    }

    private var isUnavailable: Bool {
        if let root { return root.status != .online }
        return summary.map { $0.unavailableCount == $0.fileCount } ?? false
    }

    private var badge: Text? {
        guard let root else { return nil }
        if library.isScanning(root.id) { return Text("Scanning") }
        return Text(root.fileCount, format: .number)
    }

    @ViewBuilder private var menu: some View {
        if let root {
            if library.isScanning(root.id) {
                Button("Stop Scanning") { library.cancelScan(root.id) }
            } else {
                Button("Scan “\(root.name)”") { library.scan(root.id) }
            }
        }
        Button("Show in Finder") { browser.showInFinder(location) }
            .disabled(library.url(for: location) == nil)
    }

    private struct LoadKey: Equatable {
        let revision: Int
        let isExpanded: Bool
    }
}

/// The current library, and a menu to switch to another, make one, or see them all.
private struct LibrarySwitcher: View {
    let library: LibraryModel
    let store: LibraryStore
    let actions: WindowActions
    let switchLibrary: (UUID) -> Void
    let showOverview: () -> Void

    var body: some View {
        Menu {
            Section("Switch Library") {
                ForEach(store.libraries) { summary in
                    Toggle(isOn: Binding(get: { summary.id == library.id }, set: { if $0 { switchLibrary(summary.id) } })) {
                        Text(summary.name)
                        if let reason = summary.unavailableReason { Text(reason) }
                    }
                    .disabled(!summary.isAvailable)
                }
            }
            Divider()
            Button("Library Overview", action: showOverview)
            Divider()
            Button("New Library…", action: actions.newLibrary)
            if let rename = actions.renameLibrary { Button("Rename “\(library.name)”…", action: rename) }
            if let showAll = actions.showAllLibraries { Button("Show All Libraries", action: showAll) }
        } label: {
            HStack(spacing: 10) {
                LibraryMark(size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(library.name)
                        .font(.headline)
                        .lineLimit(1)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(6)
            .contentShape(.rect(cornerRadius: 8))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 9))
        .help("Switch library")
        .accessibilityLabel("Library: \(library.name)")
    }

    private var detail: String {
        let files = library.statistics?.fileCount ?? 0
        let folders = library.roots.count
        return inflected("^[\(files) file](inflect: true) · ^[\(folders) folder](inflect: true)")
    }
}
