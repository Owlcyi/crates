import CratesCore
import SwiftUI

/// Details of what is selected: the library, a folder, a file or several items. Sections are grouped
/// by subject (Tags, Information) so later milestones add theirs (notes, ratings) beside them.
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
            case .files(let ids):
                MultipleFilesDetails(browser: browser, ids: ids)
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                FilePreview(file: file, library: library)
            }
            Section("Tags") {
                TagAssignmentEditor(browser: browser, ids: [file.id])
            }
            Section("Collections") {
                CollectionMembershipEditor(browser: browser, ids: [file.id])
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
                    Button("Open") { browser.open([file]) }
                        .disabled(library.url(for: file) == nil)
                }
                if browser.place?.location != file.folder {
                    Button("Show in Enclosing Folder") { browser.showInEnclosingFolder(file) }
                        .frame(maxWidth: .infinity)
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

/// The file's thumbnail at inspector size (Quick Look's, cached like the grid's), or its icon.
private struct FilePreview: View {
    let file: FileItem
    let library: LibraryModel
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 2)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(.rect(cornerRadius: 4))
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.separator, lineWidth: 0.5) }
                    .frame(maxWidth: 240, maxHeight: 200)
            } else {
                Image(nsImage: FileIcon.image(for: file)).resizable().frame(width: 64, height: 64)
            }
        }
        .opacity(file.status == .ok ? 1 : 0.5)
        .task(id: file) {
            let request = ThumbnailRequest(file: file, url: library.url(for: file), sizeClass: .medium)
            image = library.thumbnails.cachedImage(for: request)
            if image == nil { image = try? await library.thumbnails.image(for: request) }
        }
    }
}

/// Several files: how many and how large together. Works for any number of files, since the total
/// is computed in the database from ids.
private struct MultipleFilesDetails: View {
    let browser: BrowserModel
    let ids: Set<Int64>
    private var library: LibraryModel { browser.library }
    @State private var totalSize: Int64?

    var body: some View {
        Form {
            Header(title: inflected("^[\(ids.count) file](inflect: true)"), subtitle: String(localized: "Multiple Selection")) {
                Image(systemName: "square.on.square").font(.system(size: 40)).foregroundStyle(.tint)
            }
            Section("Tags") {
                TagAssignmentEditor(browser: browser, ids: ids.sorted())
            }
            Section("Collections") {
                CollectionMembershipEditor(browser: browser, ids: ids.sorted())
            }
            Section("Information") {
                LabeledContent("Files", value: ids.count.formatted())
                LabeledContent("Total Size") {
                    if let totalSize { Text(totalSize.fileSize) } else { ProgressView().controlSize(.small) }
                }
            }
        }
        .formStyle(.grouped)
        .task(id: ids) {
            totalSize = nil
            totalSize = try? await library.totalSize(ids: Array(ids))
        }
    }
}
