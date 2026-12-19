import CratesCore
import SwiftUI

/// The inspector's Collections row: which collections hold the selected files (for several files,
/// how many of them), each with a button that takes the files out, and a menu to add them to
/// another. Only manual collections: saved searches find files by their criteria.
struct CollectionMembershipEditor: View {
    let browser: BrowserModel
    let ids: [Int64]

    @State private var counts: [Int64: Int]?

    private var collections: CollectionsModel { browser.library.collections }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let counts {
                let holding = collections.collections.filter { counts[$0.id] != nil }
                if holding.isEmpty {
                    Text(ids.count == 1 ? "Not in a collection" : "None of these files is in a collection")
                        .foregroundStyle(.secondary)
                } else {
                    FlowLayout {
                        ForEach(holding) { collection in chip(collection, count: counts[collection.id] ?? 0) }
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
            Menu("Add to Collection") {
                ForEach(collections.collections) { collection in
                    Button(collection.name) { Task { await browser.addFiles(ids, to: collection.id) } }
                        .disabled(counts?[collection.id] == ids.count)
                }
                if !collections.collections.isEmpty { Divider() }
                Button("New Collection…") { browser.collectionSheet = .create(files: ids) }
            }
            .menuStyle(.button)
            .fixedSize()
            .controlSize(.small)
        }
        .task(id: LoadKey(ids: ids, revision: collections.filesRevision)) {
            guard let loaded = try? await collections.collectionCounts(forFiles: ids) else { return }
            counts = loaded
        }
    }

    private func chip(_ collection: LibraryCollection, count: Int) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "rectangle.stack").foregroundStyle(.secondary)
            Text(collection.name).lineLimit(1)
            if ids.count > 1 {
                Text("\(count) of \(ids.count)").foregroundStyle(.secondary)
            }
            Button {
                Task { await browser.removeFiles(ids, from: collection.id) }
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(ids.count == 1 ? String(localized: "Remove from “\(collection.name)”")
                                 : String(localized: "Remove these files from “\(collection.name)”"))
            .accessibilityLabel(String(localized: "Remove from \(collection.name)"))
        }
        .font(.callout)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(.quaternary, in: .capsule)
        .contextMenu {
            Button("Show “\(collection.name)”") { browser.go(to: .collection(collection.id)) }
        }
    }

    private struct LoadKey: Equatable {
        let ids: [Int64]
        let revision: Int
    }
}
