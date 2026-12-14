import CratesCore
import SwiftUI

/// One folder's subfolders and files, as the index knows them, in a sortable list.
struct FolderBrowserView: View {
    @Bindable var browser: BrowserModel
    let location: FolderLocation

    @FocusState private var isSearchFocused: Bool

    private var library: LibraryModel { browser.library }
    private var root: LibraryRoot? { library.root(location.rootID) }

    var body: some View {
        VStack(spacing: 0) {
            if let root { RootStatusBanner(root: root, library: library) }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            PathBar(browser: browser, location: location)
        }
        .searchable(text: $browser.filterText, placement: .toolbar, prompt: Text("Filter This Folder"))
        .searchFocused($isSearchFocused)
        .onChange(of: browser.wantsSearchFocus, initial: true) { _, wants in
            guard wants else { return }
            isSearchFocused = true
            browser.wantsSearchFocus = false
        }
        .task(id: LoadKey(location: location, revision: library.revision)) {
            await browser.loadContents()
        }
    }

    @ViewBuilder private var content: some View {
        switch browser.contentState {
        case .idle, .loading:
            ProgressView()
        case .failed(let message):
            ContentUnavailableView("Can’t Show This Folder", systemImage: "exclamationmark.triangle", description: Text(message))
        case .loaded:
            if browser.contents?.isEmpty != false {
                emptyFolder
            } else if browser.visibleItems.isEmpty {
                ContentUnavailableView.search(text: browser.filterText)
            } else {
                FolderTable(browser: browser)
            }
        }
    }

    @ViewBuilder private var emptyFolder: some View {
        if let root, location.isRoot, root.lastScannedAt == nil {
            ContentUnavailableView {
                Label("Not Scanned Yet", systemImage: "clock")
            } description: {
                Text("Scan “\(root.name)” to list its files.")
            } actions: {
                Button("Scan Now") { library.scan(root.id) }
                    .disabled(library.isScanning(root.id) || root.status != .online)
            }
        } else {
            ContentUnavailableView("No Files", systemImage: "folder",
                                   description: Text("Crates hasn’t indexed any files in this folder."))
        }
    }

    private struct LoadKey: Equatable {
        let location: FolderLocation
        let revision: Int
    }
}

private struct FolderTable: View {
    @Bindable var browser: BrowserModel

    var body: some View {
        Table(browser.visibleItems, selection: $browser.selection, sortOrder: $browser.sortOrder) {
            TableColumn("Name", value: \.name, comparator: .localizedStandard) { item in
                NameCell(item: item)
            }
            .width(min: 180, ideal: 340)
            TableColumn("Date Modified", value: \.sortModified) { item in
                Text(item.sortModified == .distantPast ? "--" : item.sortModified.formatted(date: .abbreviated, time: .shortened))
                    .foregroundStyle(.secondary)
            }
            .width(min: 120, ideal: 170)
            TableColumn("Size", value: \.sortSize) { item in
                sizeText(item)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 90)
            TableColumn("Kind", value: \.kindName) { item in
                Text(item.kindName).foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 120)
        }
        .contextMenu(forSelectionType: BrowserItem.ID.self) { ids in
            menu(for: ids)
        } primaryAction: { ids in
            browser.open(ids)
        }
    }

    private func sizeText(_ item: BrowserItem) -> Text {
        switch item {
        case .folder(let folder): Text("^[\(folder.fileCount) file](inflect: true)")
        case .file(let file): Text(file.size?.fileSize ?? "--")
        }
    }

    @ViewBuilder private func menu(for ids: Set<BrowserItem.ID>) -> some View {
        if !ids.isEmpty {
            let items = ids.compactMap(browser.item)
            let reachable = items.contains { item in
                switch item {
                case .folder(let folder): browser.library.url(for: folder.location) != nil
                case .file(let file): browser.library.url(for: file) != nil
                }
            }
            Button("Open") { browser.open(ids) }
            Button("Show in Finder") { browser.showInFinder(ids) }
                .disabled(!reachable)
        }
    }
}

private struct NameCell: View {
    let item: BrowserItem

    var body: some View {
        HStack(spacing: 6) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 16, height: 16)
                .opacity(isUnavailable ? 0.45 : 1)
                .accessibilityHidden(true) // the Kind column says what it is
            Text(item.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(isUnavailable ? .secondary : .primary)
            if case .file(let file) = item, file.status != .ok {
                Image(systemName: file.status == .offline ? "bolt.horizontal.circle" : "questionmark.circle")
                    .foregroundStyle(file.status == .offline ? .orange : .red)
                    .help(file.status == .offline ? "On a drive that isn’t connected" : "Not found at its last location")
                    .accessibilityLabel(file.status == .offline ? "Offline" : "Missing")
            }
        }
    }

    private var icon: NSImage {
        switch item {
        case .folder: FileIcon.folder
        case .file(let file): FileIcon.image(for: file)
        }
    }

    private var isUnavailable: Bool {
        switch item {
        case .folder(let folder): folder.unavailableCount == folder.fileCount
        case .file(let file): file.status != .ok
        }
    }
}

/// Explains a root that can't be read now, or is being scanned or hasn't been.
private struct RootStatusBanner: View {
    let root: LibraryRoot
    let library: LibraryModel

    var body: some View {
        if let message {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    if library.isScanning(root.id) {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: message.symbol).foregroundStyle(message.tint)
                    }
                    Text(message.text)
                        .font(.callout)
                        .monospacedDigit()
                        .lineLimit(2)
                    Spacer()
                    if library.isScanning(root.id) {
                        Button("Stop") { library.cancelScan(root.id) }
                    } else if message.offersScan {
                        Button("Scan Now") { library.scan(root.id) }
                    }
                }
                .controlSize(.small)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(message.tint.opacity(0.08))
                Divider()
            }
        }
    }

    private struct Message {
        let text: String
        let symbol: String
        let tint: Color
        var offersScan = false
    }

    private var message: Message? {
        if let progress = library.progress[root.id] {
            return Message(text: progress.progressDescription, symbol: "arrow.clockwise", tint: .accentColor)
        }
        switch root.status {
        case .offline:
            let drive = root.volumeLabel.map { "“\($0)”" } ?? String(localized: "The drive")
            return Message(text: String(localized: "\(drive) isn’t connected. These are the files Crates remembers; connect the drive and scan to update them."),
                           symbol: "bolt.horizontal.circle", tint: .orange, offersScan: true)
        case .missing:
            return Message(text: String(localized: "This folder can’t be found at \(root.path). It may have been moved or deleted."),
                           symbol: "exclamationmark.triangle", tint: .red, offersScan: true)
        case .online:
            return nil
        }
    }
}

/// The current folder's path, each part a button, and what the folder holds.
private struct PathBar: View {
    let browser: BrowserModel
    let location: FolderLocation

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 4) {
                ScrollView(.horizontal) {
                    HStack(spacing: 2) {
                        segment(String(browser.library.name), symbol: "photo.stack") { browser.go(to: .overview) }
                        ForEach(location.ancestry, id: \.self) { part in
                            Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary)
                            segment(part.name ?? browser.library.root(part.rootID)?.name ?? "",
                                    symbol: part.isRoot ? (browser.library.root(part.rootID)?.symbol ?? "folder") : "folder") {
                                browser.go(to: .folder(part))
                            }
                            .disabled(part == location)
                        }
                    }
                }
                .scrollIndicators(.never)
                Spacer(minLength: 12)
                Text(summary)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize()
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .frame(height: 28)
        }
        .background(.bar)
    }

    private func segment(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
    }

    private var summary: String {
        guard let contents = browser.contents else { return "" }
        let shown = browser.visibleItems.count
        let total = contents.subfolders.count + contents.files.count
        guard shown == total else { return String(localized: "\(shown) of \(total) shown") }
        var parts: [String] = []
        if !contents.subfolders.isEmpty { parts.append(inflected("^[\(contents.subfolders.count) folder](inflect: true)")) }
        if !contents.files.isEmpty { parts.append(inflected("^[\(contents.files.count) file](inflect: true)")) }
        return parts.joined(separator: ", ")
    }
}
