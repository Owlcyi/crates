import CratesCore
import SwiftUI

/// Every tag in a searchable list: the tree, or matches by name or alias (accents ignored) with
/// their paths. Creates, edits and deletes tags.
struct TagManagerSheet: View {
    let browser: BrowserModel
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var selection: Int64?
    @State private var editor: TagSheet?
    @State private var pendingDeletion: PendingTagDeletion?

    private var tags: TagsModel { browser.library.tags }
    private var graph: TagGraph { tags.graph }

    private var rows: [(tag: CratesCore.Tag, depth: Int)] {
        search.trimmingCharacters(in: .whitespaces).isEmpty
            ? graph.flattened()
            : graph.search(search).map { ($0, 0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Tags").font(.headline)
                Text(inflected("^[\(graph.count) tag](inflect: true)")).foregroundStyle(.secondary)
                Spacer()
                TextField("Search", text: $search, prompt: Text("Search tags"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
            }
            .padding(14)
            Divider()
            if graph.isEmpty {
                ContentUnavailableView {
                    Label("No Tags", systemImage: "tag")
                } description: {
                    Text("Tags organise files across folders. A file can have many tags, and a tag can contain other tags.")
                } actions: {
                    Button("New Tag…") { editor = .create(parent: nil) }
                }
            } else if rows.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                List(selection: $selection) {
                    ForEach(rows, id: \.tag.id) { row in
                        ManagerRow(graph: graph, tag: row.tag, depth: row.depth, isSearching: !search.isEmpty,
                                   count: tags.counts[row.tag.id] ?? 0)
                            .tag(row.tag.id)
                            .contextMenu {
                                Button("Edit…") { editor = .edit(row.tag.id) }
                                Button("New Subtag…") { editor = .create(parent: row.tag.id) }
                                Button("Show Files") { show(row.tag.id) }
                                Divider()
                                Button("Delete “\(row.tag.name)”…") { confirmDeletion(row.tag.id) }
                            }
                    }
                }
                .listStyle(.inset)
                .contextMenu(forSelectionType: Int64.self) { _ in } primaryAction: { ids in
                    if let id = ids.first { editor = .edit(id) }
                }
                .onDeleteCommand { if let selection { confirmDeletion(selection) } }
            }
            Divider()
            HStack {
                Button("New Tag…") { editor = .create(parent: nil) }
                Button("New Subtag…") { if let selection { editor = .create(parent: selection) } }
                    .disabled(selection == nil)
                Button("Edit…") { if let selection { editor = .edit(selection) } }
                    .disabled(selection == nil)
                Button("Delete…") { if let selection { confirmDeletion(selection) } }
                    .disabled(selection == nil)
                Spacer()
                Button("Show Files") { if let selection { show(selection) } }
                    .disabled(selection == nil)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
        .frame(width: 560, height: 480)
        .sheet(item: $editor) { sheet in
            switch sheet {
            case .create(let parent): TagEditorSheet(browser: browser, mode: .create(parent: parent)) { selection = $0 }
            case .edit(let id): TagEditorSheet(browser: browser, mode: .edit(id))
            default: EmptyView()
            }
        }
        .tagDeletionAlert(browser: browser, pending: $pendingDeletion)
    }

    private func confirmDeletion(_ id: Int64) {
        Task {
            if let impact = try? await tags.deletionImpact(of: id) { pendingDeletion = PendingTagDeletion(id: id, impact: impact) }
        }
    }

    private func show(_ id: Int64) {
        browser.go(to: .tag(id))
        dismiss()
    }
}

private struct ManagerRow: View {
    let graph: TagGraph
    let tag: CratesCore.Tag
    let depth: Int
    let isSearching: Bool
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            TagIcon(tag: tag)
            Text(tag.name)
            if isSearching, let parent = graph.primaryParent(of: tag.id) {
                Text("in \(graph.pathDescription(of: parent))").foregroundStyle(.secondary).lineLimit(1)
            }
            if !tag.aliases.isEmpty {
                Text(tag.aliases.joined(separator: ", "))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .help("Other names")
            }
            Spacer()
            Text(count, format: .number)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.leading, CGFloat(depth) * 16)
        .accessibilityElement(children: .combine)
    }
}

/// Choosing where a tag goes: the top level or inside another tag (not inside itself).
struct TagMoveSheet: View {
    let browser: BrowserModel
    let id: Int64
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var destination: Destination?

    private enum Destination: Hashable {
        case top
        case tag(Int64)
    }

    private var graph: TagGraph { browser.library.tags.graph }

    private var choices: [(tag: CratesCore.Tag, depth: Int)] {
        let excluded = graph.descendants(of: id).union([id])
        let all = search.trimmingCharacters(in: .whitespaces).isEmpty ? graph.flattened() : graph.search(search).map { ($0, 0) }
        return all.filter { !excluded.contains($0.tag.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Move “\(graph[id]?.name ?? "")” To").font(.headline)
            TextField("Search", text: $search, prompt: Text("Search tags"))
                .textFieldStyle(.roundedBorder)
            List(selection: $destination) {
                Label("Top Level", systemImage: "list.bullet.indent").tag(Destination.top)
                ForEach(choices, id: \.tag.id) { row in
                    Label { Text(row.tag.name) } icon: { TagIcon(tag: row.tag) }
                        .padding(.leading, CGFloat(row.depth) * 16)
                        .tag(Destination.tag(row.tag.id))
                }
            }
            .listStyle(.bordered)
            .frame(height: 280)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Move") { move() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(destination == nil || destination == current)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    private var current: Destination {
        graph.primaryParent(of: id).map(Destination.tag) ?? .top
    }

    private func move() {
        guard let destination else { return }
        let parent: Int64? = if case .tag(let tag) = destination { tag } else { nil }
        Task {
            await browser.moveTag(id, to: parent)
            dismiss()
        }
    }
}

extension View {
    /// Asks to confirm deleting a tag, saying what happens to its subtags and files (D7). Delete is
    /// never the default button.
    func tagDeletionAlert(browser: BrowserModel, pending: Binding<PendingTagDeletion?>) -> some View {
        modifier(TagDeletionAlert(browser: browser, pending: pending))
    }
}

private struct TagDeletionAlert: ViewModifier {
    let browser: BrowserModel
    @Binding var pending: PendingTagDeletion?

    func body(content: Content) -> some View {
        content.alert(
            "Delete “\(pending?.impact.name ?? "")”?",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            presenting: pending
        ) { deletion in
            Button("Delete", role: .destructive) {
                Task { await browser.deleteTag(deletion.id) }
            }
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: { deletion in
            Text(TagDeletionText.message(deletion.impact))
        }
    }
}
