import CratesCore
import SwiftUI
import UniformTypeIdentifiers

/// A library's window. Opens the library (backup, then migration) when it appears.
struct LibraryWindow: View {
    let libraryID: UUID?
    let libraries: LibraryListModel

    @State private var model: LibraryModel?
    @State private var failure: String?

    var body: some View {
        Group {
            if let model {
                LibraryView(model: model)
            } else if let failure {
                ContentUnavailableView("Can’t Open Library", systemImage: "exclamationmark.triangle", description: Text(failure))
            } else {
                ProgressView("Opening…")
            }
        }
        .frame(minWidth: 520, idealWidth: 680, minHeight: 360, idealHeight: 480)
        .task(id: libraryID) {
            guard let libraryID else { return }
            do {
                model = try await libraries.libraryModel(for: libraryID)
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

struct LibraryView: View {
    let model: LibraryModel

    @State private var isImporting = false
    @State private var isDropTargeted = false

    var body: some View {
        content
            .navigationTitle(model.library.summary.name)
            .navigationSubtitle(subtitle)
            .toolbar {
                ToolbarItemGroup {
                    if model.isScanning {
                        Button("Stop Scanning", systemImage: "stop.circle") { model.cancelAll() }
                    } else {
                        Button("Scan All", systemImage: "arrow.clockwise") { model.scanAll() }
                            .disabled(model.roots.isEmpty)
                    }
                    Button("Add Folder", systemImage: "folder.badge.plus") { isImporting = true }
                }
            }
            .fileImporter(isPresented: $isImporting, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): Task { await model.addFolders(urls) }
                case .failure(let error): model.actionError = error.localizedDescription
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                guard !folders.isEmpty else { return false }
                Task { await model.addFolders(folders) }
                return true
            } isTargeted: { isDropTargeted = $0 }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(.tint, lineWidth: 3).padding(4)
                }
            }
            .task { await model.refresh() }
            .alert("Something Went Wrong", isPresented: hasActionError) {
                Button("OK") {}
            } message: {
                Text(model.actionError ?? "")
            }
    }

    @ViewBuilder private var content: some View {
        if model.roots.isEmpty {
            ContentUnavailableView {
                Label("No Folders", systemImage: "folder")
            } description: {
                Text("Add folders or drives to index their files. Files stay where they are.")
            } actions: {
                Button("Add Folder…") { isImporting = true }
            }
        } else {
            List {
                Section("Folders") {
                    ForEach(model.roots) { root in
                        RootRow(root: root, progress: model.progress[root.id], lastResult: model.lastResults[root.id]) {
                            model.scan(root.id)
                        } cancel: {
                            model.cancelScan(root.id)
                        }
                    }
                }
                if let statistics = model.statistics, !statistics.countsByKind.isEmpty {
                    Section("Kinds") {
                        ForEach(statistics.countsByKind.sorted { $0.value > $1.value }, id: \.key) { kind, count in
                            LabeledContent(kind.displayName) {
                                Text(count, format: .number).monospacedDigit()
                            }
                        }
                    }
                }
            }
        }
    }

    private var subtitle: String {
        guard let statistics = model.statistics else { return "" }
        let files = statistics.fileCount.formatted()
        let unavailable = statistics.unavailableCount
        return unavailable == 0 ? "\(files) files" : "\(files) files · \(unavailable.formatted()) unavailable"
    }

    private var hasActionError: Binding<Bool> {
        Binding(get: { model.actionError != nil }, set: { if !$0 { model.actionError = nil } })
    }
}

private struct RootRow: View {
    let root: LibraryRoot
    let progress: ScanProgress?
    let lastResult: ScanProgress?
    let scan: () -> Void
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: root.isRemovable ? "externaldrive" : "folder")
                .font(.title2)
                .foregroundStyle(root.status == .online ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(root.name).font(.headline)
                Text(root.path)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                detail
            }
            Spacer()
            if let progress {
                ProgressView().controlSize(.small)
                Button("Stop", systemImage: "stop.circle", action: cancel)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Stop scanning \(root.name)")
                    .accessibilityValue(progressText(progress))
            } else {
                Button("Scan", action: scan)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var detail: some View {
        if let progress {
            Text(progressText(progress)).font(.callout).monospacedDigit()
        } else {
            switch root.status {
            case .offline:
                Label("Drive not connected · ^[\(root.fileCount) file](inflect: true) kept", systemImage: "externaldrive.badge.xmark")
                    .font(.callout).foregroundStyle(.orange)
            case .missing:
                Label("Folder not found", systemImage: "questionmark.folder")
                    .font(.callout).foregroundStyle(.red)
            case .online:
                HStack(spacing: 4) {
                    Text("^[\(root.fileCount) file](inflect: true)")
                    if let result = lastResult {
                        Text("· \(resultText(result))")
                    } else if let lastScannedAt = root.lastScannedAt {
                        Text("· scanned \(lastScannedAt, format: .relative(presentation: .named))")
                    } else {
                        Text("· not scanned yet")
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func progressText(_ progress: ScanProgress) -> String {
        switch progress.phase {
        case .locating: "Looking for the folder…"
        case .walking: "Reading folders… \(progress.filesSeen.formatted()) files"
        case .saving: "Saving \(progress.filesSeen.formatted()) files…"
        default: resultText(progress)
        }
    }

    private func resultText(_ result: ScanProgress) -> String {
        switch result.phase {
        case .cancelled: return "scan stopped"
        case .volumeUnavailable: return "drive not connected"
        case .folderMissing: return "folder not found"
        default:
            let changes = [
                (result.added, "added"), (result.updated, "updated"), (result.relinked, "moved or renamed"), (result.missing, "missing"),
            ].filter { $0.0 > 0 }.map { "\($0.0.formatted()) \($0.1)" }
            var text = changes.isEmpty ? "up to date" : changes.joined(separator: ", ")
            if result.unreadableFolders > 0 { text += " · \(result.unreadableFolders) folders unreadable" }
            return text
        }
    }
}

extension FileKind {
    var displayName: String {
        switch self {
        case .image: "Images"
        case .video: "Videos"
        case .audio: "Audio"
        case .pdf: "PDFs"
        case .document: "Documents"
        case .spreadsheet: "Spreadsheets"
        case .presentation: "Presentations"
        case .code: "Code"
        case .font: "Fonts"
        case .archive: "Archives"
        case .model: "3D Models"
        case .package: "Packages"
        case .other: "Other"
        }
    }
}
