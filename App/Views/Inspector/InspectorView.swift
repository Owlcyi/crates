import CratesCore
import SwiftUI

/// Details of what is selected: the library, a folder, a file or several items. Sections are grouped
/// by subject so later milestones add theirs (tags, notes, ratings) beside "Information".
struct InspectorView: View {
    let browser: BrowserModel

    private var library: LibraryModel { browser.library }

    var body: some View {
        Group {
            switch browser.inspectorSubject {
            case .nothing:
                ContentUnavailableView("No Selection", systemImage: "info.circle")
            case .library:
                libraryDetails
            case .root(let root):
                rootDetails(root)
            case .folder(let location, let summary):
                folderDetails(location, summary)
            case .file(let file):
                fileDetails(file)
            case .multiple(let folders, let files):
                multipleDetails(folders: folders, files: files)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Subjects

    private var libraryDetails: some View {
        Form {
            Header(title: library.name, subtitle: String(localized: "Library")) { LibraryMark(size: 56) }
            Section("Information") {
                if let statistics = library.statistics {
                    LabeledContent("Files", value: statistics.fileCount.formatted())
                    LabeledContent("Unavailable", value: statistics.unavailableCount.formatted())
                }
                LabeledContent("Folders", value: library.roots.count.formatted())
                LabeledContent("Created", value: library.library.summary.createdAt.formatted(date: .numeric, time: .shortened))
            }
        }
        .formStyle(.grouped)
    }

    private func rootDetails(_ root: LibraryRoot) -> some View {
        Form {
            Header(title: root.name, subtitle: root.statusDescription) {
                Image(nsImage: FileIcon.folder).resizable().frame(width: 56, height: 56)
                    .saturation(root.status == .online ? 1 : 0)
            }
            Section("Information") {
                LabeledContent("Files", value: root.fileCount.formatted())
                if let volume = root.volumeLabel { LabeledContent("Volume", value: volume) }
                LabeledContent("Last Scanned", value: root.lastScannedAt?.formatted(date: .numeric, time: .shortened) ?? String(localized: "Never"))
                PathRow(path: root.path)
            }
            Section {
                actions(url: library.url(for: FolderLocation(rootID: root.id))) {
                    if library.isScanning(root.id) {
                        Button("Stop Scanning") { library.cancelScan(root.id) }
                    } else {
                        Button("Scan Now") { library.scan(root.id) }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func folderDetails(_ location: FolderLocation, _ summary: FolderSummary?) -> some View {
        Form {
            Header(title: location.name ?? "", subtitle: String(localized: "Folder")) {
                Image(nsImage: FileIcon.folder).resizable().frame(width: 56, height: 56)
            }
            Section("Information") {
                if let summary {
                    LabeledContent("Files", value: summary.fileCount.formatted())
                    if summary.unavailableCount > 0 { LabeledContent("Unavailable", value: summary.unavailableCount.formatted()) }
                    if let latest = summary.latestModified {
                        LabeledContent("Latest Change", value: latest.formatted(date: .numeric, time: .shortened))
                    }
                }
                if let root = library.root(location.rootID) {
                    PathRow(path: root.path + "/" + location.path)
                }
            }
            Section {
                actions(url: library.url(for: location)) { EmptyView() }
            }
        }
        .formStyle(.grouped)
    }

    private func fileDetails(_ file: FileItem) -> some View {
        Form {
            Header(title: file.name, subtitle: file.kind.singularName) {
                Image(nsImage: FileIcon.image(for: file)).resizable().frame(width: 64, height: 64)
                    .opacity(file.status == .ok ? 1 : 0.5)
            }
            Section("Information") {
                if file.status != .ok {
                    LabeledContent("Status") {
                        Text(file.status == .offline ? "Drive not connected" : "Missing")
                            .foregroundStyle(file.status == .offline ? .orange : .red)
                    }
                }
                LabeledContent("Size", value: file.size?.fileSize ?? "--")
                if let created = file.created { LabeledContent("Created", value: created.formatted(date: .numeric, time: .shortened)) }
                if let modified = file.modified { LabeledContent("Modified", value: modified.formatted(date: .numeric, time: .shortened)) }
                LabeledContent("Added", value: file.added.formatted(date: .numeric, time: .shortened))
                if let type = file.typeIdentifier { LabeledContent("Type", value: type) }
                if let root = library.root(file.rootID) {
                    PathRow(path: root.path + "/" + file.relativePath)
                }
            }
            Section {
                actions(url: library.url(for: file)) {
                    Button("Open") { browser.open([.file(file.id)]) }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func multipleDetails(folders: Int, files: [FileItem]) -> some View {
        Form {
            Header(title: inflected("^[\(folders + files.count) item](inflect: true)"),
                   subtitle: String(localized: "Multiple Selection")) {
                Image(systemName: "square.on.square").font(.system(size: 40)).foregroundStyle(.tint)
            }
            Section("Information") {
                if folders > 0 { LabeledContent("Folders", value: folders.formatted()) }
                if !files.isEmpty {
                    LabeledContent("Files", value: files.count.formatted())
                    LabeledContent("Total Size", value: files.reduce(Int64(0)) { $0 + ($1.size ?? 0) }.fileSize)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// Show in Finder, plus the subject's own buttons; disabled when the item can't be reached.
    private func actions(url: URL?, @ViewBuilder _ extra: () -> some View) -> some View {
        HStack {
            extra()
            Button("Show in Finder") {
                if let url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            .disabled(url == nil)
        }
        .frame(maxWidth: .infinity)
    }
}

/// A large icon and title at the top of the inspector.
private struct Header<Icon: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let icon: Icon

    var body: some View {
        Section {
            VStack(spacing: 8) {
                icon
                Text(title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .textSelection(.enabled)
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
    }
}

private struct PathRow: View {
    let path: String

    var body: some View {
        LabeledContent("Where") {
            Text(path)
                .lineLimit(4)
                .truncationMode(.middle)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}
