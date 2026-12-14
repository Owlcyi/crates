import CratesCore
import SwiftUI

/// The library at a glance: totals, what kinds of files it holds, and its folders.
struct LibraryOverviewView: View {
    let browser: BrowserModel

    private var library: LibraryModel { browser.library }

    var body: some View {
        if library.roots.isEmpty {
            ContentUnavailableView {
                Label("No Folders Yet", systemImage: "folder.badge.plus")
            } description: {
                Text("Add folders or drives to “\(library.name)”. Crates indexes the files where they are and never moves them.")
            } actions: {
                Button("Add Folders…") { browser.isImportingFolders = true }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    header
                    if let statistics = library.statistics {
                        StatisticsRow(statistics: statistics, folderCount: library.roots.count)
                        if statistics.fileCount > 0 { KindsBreakdown(statistics: statistics) }
                    }
                    folders
                }
                .padding(28)
                .frame(maxWidth: 980, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            LibraryMark(size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(library.name)
                    .font(.largeTitle.weight(.semibold))
                Text("Library Overview")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var folders: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Folders").font(.title2.weight(.semibold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 14)], spacing: 14) {
                ForEach(library.roots) { root in
                    RootCard(root: root, library: library) {
                        browser.go(to: .folder(FolderLocation(rootID: root.id)))
                    }
                }
            }
        }
    }
}

private struct StatisticsRow: View {
    let statistics: LibraryStatistics
    let folderCount: Int

    var body: some View {
        HStack(spacing: 14) {
            Tile(value: statistics.fileCount, title: "Files", symbol: "doc.on.doc")
            Tile(value: folderCount, title: "Folders", symbol: "folder")
            Tile(value: statistics.countsByKind.count, title: "Kinds", symbol: "square.grid.3x3")
            Tile(value: statistics.unavailableCount, title: "Unavailable", symbol: "exclamationmark.triangle",
                 tint: statistics.unavailableCount > 0 ? .orange : nil)
        }
    }

    private struct Tile: View {
        let value: Int
        let title: LocalizedStringKey
        let symbol: String
        var tint: Color?

        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                Label(title, systemImage: symbol)
                    .font(.callout)
                    .foregroundStyle(tint ?? .secondary)
                Text(value, format: .number)
                    .font(.system(.title, design: .rounded, weight: .semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(.background.secondary, in: .rect(cornerRadius: 12))
            .accessibilityElement(children: .combine)
        }
    }
}

/// A proportional bar of the library's kinds, with a legend.
private struct KindsBreakdown: View {
    let statistics: LibraryStatistics

    private var kinds: [(kind: FileKind, count: Int)] {
        statistics.countsByKind.map { ($0.key, $0.value) }.sorted { $0.count > $1.count }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Kinds").font(.title2.weight(.semibold))
            GeometryReader { proxy in
                let total = max(1, kinds.reduce(0) { $0 + $1.count })
                let spacing: CGFloat = 2
                let available = proxy.size.width - spacing * CGFloat(max(0, kinds.count - 1))
                HStack(spacing: spacing) {
                    ForEach(kinds, id: \.kind) { entry in
                        Rectangle()
                            .fill(entry.kind.tint.gradient)
                            .frame(width: max(3, available * CGFloat(entry.count) / CGFloat(total)))
                            .help("\(entry.kind.displayName): \(entry.count.formatted())")
                    }
                }
                .clipShape(.capsule)
            }
            .frame(height: 12)
            .accessibilityHidden(true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 10, alignment: .leading)], alignment: .leading, spacing: 8) {
                ForEach(kinds, id: \.kind) { entry in
                    HStack(spacing: 8) {
                        Image(systemName: entry.kind.symbol)
                            .foregroundStyle(entry.kind.tint)
                            .frame(width: 18)
                        Text(entry.kind.displayName)
                        Spacer(minLength: 4)
                        Text(entry.count, format: .number)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

/// A folder of the library: where it is, whether it can be reached, and its scan.
private struct RootCard: View {
    let root: LibraryRoot
    let library: LibraryModel
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: root.symbol)
                    .font(.title2)
                    .foregroundStyle(root.status == .online ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(root.name).font(.headline).lineLimit(1)
                    Text(root.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            status
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Text("^[\(root.fileCount) file](inflect: true)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                if library.isScanning(root.id) {
                    Button("Stop") { library.cancelScan(root.id) }
                } else {
                    Button("Scan") { library.scan(root.id) }
                }
                Button("Open", action: open)
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        }
        .padding(14)
        .background(.background.secondary, in: .rect(cornerRadius: 12))
        .contentShape(.rect(cornerRadius: 12))
        .onTapGesture(count: 2, perform: open)
    }

    @ViewBuilder private var status: some View {
        if let progress = library.progress[root.id] {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(progress.progressDescription).monospacedDigit()
            }
        } else {
            switch root.status {
            case .offline:
                Label("Drive not connected", systemImage: "bolt.horizontal.circle").foregroundStyle(.orange)
            case .missing:
                Label("Folder not found", systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            case .online:
                if let result = library.lastResults[root.id] {
                    Label(result.resultDescription, systemImage: "checkmark.circle").foregroundStyle(.secondary)
                } else if let lastScannedAt = root.lastScannedAt {
                    Label("Scanned \(lastScannedAt, format: .relative(presentation: .named))", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                } else {
                    Label("Not scanned yet", systemImage: "clock").foregroundStyle(.secondary)
                }
            }
        }
    }
}
