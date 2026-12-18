import CratesCore
import SwiftUI

/// The tags of one or more files, and a field to add more: what the inspector's Tags section and
/// Tag Selection (⌘T) show.
///
/// - A tag on every file shows plainly, with a button to remove it from all of them.
/// - A tag on some of the files shows dimmed with "3 of 7"; clicking it adds it to the others.
/// - A parent of an assigned tag (implied, D8: files find it through the hierarchy) shows dimmed,
///   and is never stored on the files.
///
/// Changing tags never changes the selection or the place shown.
struct TagAssignmentEditor: View {
    let browser: BrowserModel
    let ids: [Int64]
    /// Focus the field when shown (Tag Selection).
    var focusOnAppear = false

    @State private var counts: [Int64: Int]?
    @State private var text = ""
    @State private var highlighted = 0
    @State private var creating: String?
    @FocusState private var isFieldFocused: Bool

    private var tags: TagsModel { browser.library.tags }
    private var graph: TagGraph { tags.graph }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let counts {
                chips(counts)
            } else {
                ProgressView().controlSize(.small)
            }
            field
            if isFieldFocused, !suggestions.isEmpty {
                suggestionList
            }
        }
        .task(id: LoadKey(ids: ids, revision: tags.filesRevision)) {
            guard let loaded = try? await tags.tagCounts(forFiles: ids) else { return }
            counts = loaded
        }
        .onAppear { if focusOnAppear { isFieldFocused = true } }
        .sheet(item: Binding(get: { creating.map(CreateRequest.init) }, set: { if $0 == nil { creating = nil } })) { request in
            TagEditorSheet(browser: browser, mode: .create(parent: nil), tagging: ids, initialName: request.name)
        }
    }

    // MARK: - Assigned tags

    @ViewBuilder private func chips(_ counts: [Int64: Int]) -> some View {
        let assigned = counts.keys.filter { graph[$0] != nil }.sorted(by: pathOrder)
        let implied = Set(assigned.flatMap { graph.ancestors(of: $0) }).subtracting(assigned).sorted(by: pathOrder)
        if assigned.isEmpty {
            Text(ids.count == 1 ? "No tags" : "None of these files has a tag")
                .foregroundStyle(.secondary)
                .font(.callout)
        } else {
            FlowLayout {
                ForEach(assigned, id: \.self) { id in
                    chip(id, count: counts[id] ?? 0)
                }
                ForEach(implied, id: \.self) { id in
                    if let tag = graph[id] {
                        TagChip(tag: tag, isDimmed: true) { EmptyView() }
                            .help(String(localized: "Implied by a tag inside “\(tag.name)”: these files appear under it too."))
                            .accessibilityLabel(String(localized: "\(tag.name), implied by a subtag"))
                    }
                }
            }
        }
    }

    @ViewBuilder private func chip(_ id: Int64, count: Int) -> some View {
        if let tag = graph[id] {
            let isPartial = count < ids.count
            TagChip(tag: tag, isDimmed: isPartial) {
                if isPartial {
                    Text("\(count) of \(ids.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Button {
                    Task { await browser.removeTag(id, from: ids) }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(ids.count == 1 ? String(localized: "Remove “\(tag.name)”") : String(localized: "Remove “\(tag.name)” from all \(ids.count) files"))
                .accessibilityLabel(String(localized: "Remove \(tag.name)"))
            }
            .contentShape(.capsule)
            .onTapGesture {
                guard isPartial else { return }
                Task { await browser.assignTags([id], to: ids) }
            }
            .help(isPartial ? String(localized: "On \(count) of \(ids.count) files. Click to add it to all.") : graph.pathDescription(of: id))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(isPartial ? String(localized: "\(tag.name), on \(count) of \(ids.count) files") : tag.name)
            .accessibilityAction(named: Text("Add to All Files")) {
                Task { await browser.assignTags([id], to: ids) }
            }
        }
    }

    private func pathOrder(_ a: Int64, _ b: Int64) -> Bool {
        graph.pathDescription(of: a).localizedStandardCompare(graph.pathDescription(of: b)) == .orderedAscending
    }

    // MARK: - Adding

    private var field: some View {
        TextField("Add Tag", text: $text, prompt: Text(graph.isEmpty ? "New tag name" : "Add a tag…"))
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .focused($isFieldFocused)
            .onChange(of: text) { highlighted = 0 }
            .onSubmit { choose(highlighted) }
            .onKeyPress(.downArrow) {
                highlighted = min(highlighted + 1, max(suggestions.count - 1, 0))
                return .handled
            }
            .onKeyPress(.upArrow) {
                highlighted = max(highlighted - 1, 0)
                return .handled
            }
            .onKeyPress(.escape) {
                guard !text.isEmpty else { return .ignored }
                text = ""
                return .handled
            }
            .accessibilityHint("Type to find a tag, then press Return to add it")
    }

    private enum Suggestion: Hashable {
        case tag(Int64)
        case create(String)
    }

    /// Matching tags not yet on every file, then "Create" when no tag has exactly this name.
    private var suggestions: [Suggestion] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let full = Set((counts ?? [:]).filter { $0.value >= ids.count }.keys)
        var list = graph.search(trimmed, limit: 8).filter { !full.contains($0.id) }.map { Suggestion.tag($0.id) }
        if graph.tags(named: trimmed).isEmpty, TagName.isValid(trimmed) {
            list.append(.create(trimmed))
        }
        return list
    }

    private var suggestionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element) { index, suggestion in
                Button { choose(index) } label: {
                    HStack(spacing: 6) {
                        switch suggestion {
                        case .tag(let id):
                            TagIcon(tag: graph[id])
                            Text(graph[id]?.name ?? "")
                            if graph.primaryParent(of: id) != nil {
                                Text(graph.pathDescription(of: graph.primaryParent(of: id)!))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        case .create(let name):
                            Image(systemName: "plus.circle").foregroundStyle(.tint)
                            Text("Create “\(name)”")
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .contentShape(.rect)
                    .background(index == highlighted ? Color.accentColor.opacity(0.2) : .clear, in: .rect(cornerRadius: 4))
                }
                .buttonStyle(.plain)
            }
        }
        .font(.callout)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Suggestions")
    }

    private func choose(_ index: Int) {
        let list = suggestions
        guard list.indices.contains(index) else { return }
        switch list[index] {
        case .tag(let id):
            text = ""
            Task { await browser.assignTags([id], to: ids) }
        case .create(let name):
            Task { await createAndAssign(name) }
        }
    }

    /// Creates a top-level tag with the typed name and adds it to the files, as one undoable action.
    /// A name the library refuses opens the editor with the reason.
    private func createAndAssign(_ name: String) async {
        let files = ids
        let created = CreatedTagBox()
        do {
            try await tags.perform(String(localized: "Add New Tag “\(name)”"), undoManager: browser.undoManager, steps: [
                { library in
                    let change = try await library.createTag(named: name)
                    created.id = change.tagID
                    return change
                },
                { try await $0.assignTags([created.id!], to: files) },
            ])
            text = ""
        } catch {
            creating = name
        }
    }

    private struct LoadKey: Hashable {
        let ids: [Int64]
        let revision: Int
    }

    private struct CreateRequest: Identifiable {
        let name: String
        var id: String { name }
    }
}

/// Carries a created tag's id to the next step of the same action.
private final class CreatedTagBox: @unchecked Sendable {
    // Written by one step and read by the next, which runs after it.
    var id: Int64?
}

/// Tag Selection (⌘T): the selected files' tags, ready to type a tag.
struct TagSelectionSheet: View {
    let browser: BrowserModel
    let ids: [Int64]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(ids.count == 1 ? "Tags" : "Tags of \(ids.count) Files")
                .font(.headline)
            if ids.count == 1, let file = browser.results.file(id: ids[0]) {
                Text(file.name)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            TagAssignmentEditor(browser: browser, ids: ids, focusOnAppear: true)
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .frame(minHeight: 180, alignment: .top)
    }
}
