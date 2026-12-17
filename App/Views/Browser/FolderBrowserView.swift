import CratesCore
import SwiftUI

/// One folder: its subfolders in a strip, then its files in the reusable results component (the
/// same grid and list as every other place), with the folder's path below. The folder is only the
/// results' source (`.folder`); the grid and list know nothing about folders.
struct FolderBrowserView: View {
    let browser: BrowserModel
    let location: FolderLocation

    private var library: LibraryModel { browser.library }
    private var root: LibraryRoot? { library.root(location.rootID) }

    var body: some View {
        VStack(spacing: 0) {
            if let root { RootStatusBanner(root: root, library: library) }
            if !browser.subfolders.isEmpty {
                SubfolderStrip(browser: browser, subfolders: browser.subfolders)
            }
            ResultsView(model: browser.results) { empty }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            ResultsStatusBar(model: browser.results) {
                PathBar(browser: browser, location: location)
            }
        }
        .task(id: LoadKey(location: location, revision: library.revision)) {
            await browser.loadSubfolders()
        }
    }

    @ViewBuilder private var empty: some View {
        if let root, location.isRoot, root.lastScannedAt == nil {
            ContentUnavailableView {
                Label("Not Scanned Yet", systemImage: "clock")
            } description: {
                Text("Scan “\(root.name)” to list its files.")
            } actions: {
                Button("Scan Now") { library.scan(root.id) }
                    .disabled(library.isScanning(root.id) || root.status != .online)
            }
        } else if !browser.subfolders.isEmpty {
            ContentUnavailableView("No Files Here", systemImage: "folder",
                                   description: Text("This folder’s files are in its subfolders."))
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

/// The current folder's subfolders, as buttons that open them.
private struct SubfolderStrip: View {
    let browser: BrowserModel
    let subfolders: [FolderSummary]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 6) {
                    ForEach(subfolders) { folder in
                        Button { browser.go(to: .folder(folder.location)) } label: {
                            HStack(spacing: 6) {
                                Image(nsImage: FileIcon.folder)
                                    .resizable()
                                    .frame(width: 18, height: 18)
                                    .accessibilityHidden(true)
                                Text(folder.name)
                                    .lineLimit(1)
                                Text(folder.fileCount, format: .number)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
                            .opacity(folder.unavailableCount == folder.fileCount ? 0.5 : 1)
                        }
                        .buttonStyle(.plain)
                        .help(inflected("^[\(folder.fileCount) file](inflect: true) in “\(folder.name)”"))
                        .accessibilityLabel(inflected("\(folder.name), ^[\(folder.fileCount) file](inflect: true)"))
                        .contextMenu {
                            Button("Open") { browser.go(to: .folder(folder.location)) }
                            Button("Show in Finder") { browser.showInFinder(folder.location) }
                                .disabled(browser.library.url(for: folder.location) == nil)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .scrollIndicators(.never)
            .fixedSize(horizontal: false, vertical: true) // a horizontal scroll view would take half the height
            .accessibilityLabel("Subfolders")
            Divider()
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

/// The current folder's path, each part a button.
private struct PathBar: View {
    let browser: BrowserModel
    let location: FolderLocation

    var body: some View {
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
    }

    private func segment(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
    }
}
