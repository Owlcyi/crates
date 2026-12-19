import CratesCore
import SwiftUI

/// The sidebar's Saved Searches section, under Library: searches saved by name, in their own order.
/// A row shows a warning when something the search names can't be found, and a dot when it has
/// unsaved edits in this window. Shown once there is a saved search (File ▸ Save Search, ⌘S).
struct SidebarSavedSearchesSection: View {
    let browser: BrowserModel

    @State private var problems: Set<Int64> = []

    private var library: LibraryModel { browser.library }
    private var searches: [LibraryCollection] { library.collections.savedSearches }

    var body: some View {
        if !searches.isEmpty {
            Section("Saved Searches") {
                ForEach(searches) { search in
                    SavedSearchRow(browser: browser, search: search, hasProblem: problems.contains(search.id))
                }
            }
            // Checked again whenever what they name may have changed.
            .task(id: CheckKey(collections: library.collections.revision, tags: library.tags.revision, index: library.revision,
                               roots: library.roots.map(\.id))) {
                guard let resolved = try? await library.collections.resolvedSavedSearches() else { return }
                problems = Set(resolved.filter { $0.value.problem != nil || !$0.value.search.missing.isEmpty }.keys)
            }
        }
    }

    private struct CheckKey: Equatable {
        let collections: Int
        let tags: Int
        let index: Int
        let roots: [Int64]
    }
}

private struct SavedSearchRow: View {
    let browser: BrowserModel
    let search: LibraryCollection
    let hasProblem: Bool
    @State private var isTargeted = false

    private var siblings: [LibraryCollection] { browser.library.collections.savedSearches }

    var body: some View {
        Label {
            HStack(spacing: 4) {
                Text(search.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if browser.isEdited(search.id) {
                    Circle()
                        .fill(.secondary)
                        .frame(width: 6, height: 6)
                        .help("Edited in this window, not saved")
                        .accessibilityLabel("Edited")
                }
                Spacer(minLength: 0)
                if hasProblem {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                        .help("Something this search names can’t be found. Open it to see what and to fix it.")
                        .accessibilityLabel("Needs attention")
                }
            }
        } icon: {
            Image(systemName: "magnifyingglass")
        }
        .tag(SidebarItem.savedSearch(search.id))
        .contextMenu {
            Button("Rename…") { browser.collectionSheet = .rename(search.id) }
            Button("Duplicate") { Task { await browser.duplicateSavedSearch(search.id) } }
            Button("Move Up") { Task { await move(by: -1) } }
                .disabled(siblings.first?.id == search.id)
            Button("Move Down") { Task { await move(by: 1) } }
                .disabled(siblings.last?.id == search.id)
            Divider()
            Button("Delete “\(search.name)”…") { browser.confirmCollectionDeletion(search.id) }
        }
        .onDrag { CollectionDrop.provider(for: search.id) }
        .onDrop(of: [.plainText], isTargeted: $isTargeted) { providers in
            CollectionDrop.collectionID(from: providers) { moved in
                guard moved != search.id, browser.library.collections[moved]?.kind == .savedSearch,
                      let index = siblings.firstIndex(where: { $0.id == search.id }) else { return }
                Task { await browser.moveCollection(moved, to: index) }
            }
        }
        .listRowBackground(isTargeted ? RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.25)).padding(.horizontal, 10) : nil)
    }

    private func move(by offset: Int) async {
        guard let index = siblings.firstIndex(where: { $0.id == search.id }) else { return }
        await browser.moveCollection(search.id, to: index + offset)
    }
}
