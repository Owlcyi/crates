import CratesCore
import SwiftUI

/// Creates a tag, or edits one: name, place in the tree, colour and aliases. The name is checked as
/// it is typed, by the same rules the library enforces when it saves.
struct TagEditorSheet: View {
    enum Mode: Equatable {
        case create(parent: Int64?)
        case edit(Int64)
    }

    let browser: BrowserModel
    let mode: Mode
    /// Files to tag with a new tag once it exists (when created from Tag Selection).
    var tagging: [Int64] = []
    var initialName = ""
    var onCreated: (Int64) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var parent: Int64?
    @State private var color: TagColor?
    @State private var aliases = ""
    @State private var disambiguate = false
    @State private var saveError: String?
    @State private var isSaving = false
    @State private var mergeTarget: Int64?
    @FocusState private var isNameFocused: Bool

    private var tags: TagsModel { browser.library.tags }
    private var graph: TagGraph { tags.graph }

    private var editedID: Int64? {
        if case .edit(let id) = mode { id } else { nil }
    }

    private var editedTag: CratesCore.Tag? { editedID.flatMap { graph[$0] } }

    /// The namespace the name must be unique in.
    private var namespace: Int64? {
        if let editedTag { return editedTag.disambiguationParentID }
        return disambiguate ? parent : nil
    }

    private var problem: TagError? {
        graph.problem(withName: name, for: editedID, namespace: namespace)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // A sheet shows no window title, so the title is the first line.
            Text(title)
                .font(.headline)
                .padding(.horizontal, 20)
                .padding(.top, 18)
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text("Tag name"))
                        .focused($isNameFocused)
                        .onSubmit(save)
                    if let problem, !name.isEmpty {
                        validation(problem)
                    }
                    Picker("Inside", selection: $parent) {
                        Text("Top Level").tag(Int64?.none)
                        Divider()
                        ForEach(parentChoices, id: \.tag.id) { row in
                            Text(String(repeating: "    ", count: row.depth) + row.tag.name).tag(Int64?.some(row.tag.id))
                        }
                    }
                    .onChange(of: parent) { if parent == nil { disambiguate = false } }
                    LabeledContent("Colour") {
                        ColourPicker(selection: $color)
                    }
                    TextField("Aliases", text: $aliases, prompt: Text("Other names, separated by commas"))
                        .help("Other names that find this tag, such as “Seaside” for “Beach”")
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            if let saveError {
                Text(saveError)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 20)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(editedID == nil ? "Create" : "Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil || isSaving)
            }
            .padding(20)
        }
        .frame(width: 440)
        .onAppear(perform: fill)
        .alert(mergeTitle, isPresented: Binding(get: { mergeTarget != nil }, set: { if !$0 { mergeTarget = nil } })) {
            Button("Merge") { merge() }
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: {
            Text("Its files, subtags and other names move to “\(mergeTarget.flatMap { graph[$0]?.name } ?? "")”, and “\(editedTag?.name ?? "")” becomes another name for it. You can undo this.")
        }
    }

    private var title: String {
        switch mode {
        case .create(let parent): parent.flatMap { graph[$0]?.name }.map { String(localized: "New Tag in “\($0)”") } ?? String(localized: "New Tag")
        case .edit: String(localized: "Edit Tag")
        }
    }

    private var mergeTitle: String {
        String(localized: "Merge “\(editedTag?.name ?? "")” into “\(mergeTarget.flatMap { graph[$0]?.name } ?? "")”?")
    }

    /// Every tag but the one edited and those below it (it can't move inside itself).
    private var parentChoices: [(tag: CratesCore.Tag, depth: Int)] {
        guard let editedID else { return graph.flattened() }
        let excluded = graph.descendants(of: editedID).union([editedID])
        return graph.flattened().filter { !excluded.contains($0.tag.id) }
    }

    @ViewBuilder private func validation(_ problem: TagError) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(problem.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.red)
                .symbolRenderingMode(.multicolor)
                .fixedSize(horizontal: false, vertical: true)
            if editedID == nil, let parent, let parentName = graph[parent]?.name, !disambiguate,
               graph.problem(withName: name, for: nil, namespace: parent) == nil {
                Button("Keep Both, Told Apart by “\(parentName)”") { disambiguate = true }
                    .help("Creates “\(name) (\(parentName))”: same name, a different tag")
            }
            if editedID != nil, let candidate = problem.mergeCandidate {
                Button("Merge into “\(graph[candidate]?.name ?? "")”…") { mergeTarget = candidate }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func fill() {
        switch mode {
        case .create(let parent):
            self.parent = parent
            name = initialName
        case .edit(let id):
            guard let tag = graph[id] else { return }
            name = tag.name
            parent = graph.primaryParent(of: id)
            color = tag.color.flatMap(TagColor.init(rawValue:))
            aliases = tag.aliases.joined(separator: ", ")
        }
        isNameFocused = true
    }

    private var aliasList: [String] {
        aliases.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func save() {
        guard problem == nil, !isSaving else { return }
        isSaving = true
        saveError = nil
        Task {
            defer { isSaving = false }
            do {
                if let id = editedID { try await saveEdits(id) } else { try await create() }
                dismiss()
            } catch let error as TagError {
                saveError = error.localizedDescription
                if let candidate = error.mergeCandidate, editedID != nil { mergeTarget = candidate }
            } catch {
                saveError = error.localizedDescription
            }
        }
    }

    private func create() async throws {
        let (name, parent, color, aliases, namespace, files) = (name, parent, color?.rawValue, aliasList, namespace, tagging)
        // Later steps need the new tag's id, which only the first step knows: they read it back.
        let created = CreatedTag()
        var steps: [@Sendable (Library) async throws -> TagChange] = [{ library in
            let change = try await library.createTag(named: name, parent: parent, color: color, disambiguatedBy: namespace)
            created.id = change.tagID
            return change
        }]
        if !aliases.isEmpty { steps.append { try await $0.setTagAliases(created.id!, to: aliases) } }
        if !files.isEmpty { steps.append { try await $0.assignTags([created.id!], to: files) } }
        let title = files.isEmpty ? String(localized: "New Tag") : String(localized: "Add New Tag")
        try await tags.perform(title, undoManager: browser.undoManager, steps: steps)
        if let parent { browser.expandedTags.insert(parent) }
        if let id = created.id { onCreated(id) }
    }

    private func saveEdits(_ id: Int64) async throws {
        guard let tag = graph[id] else { throw TagError.notFound(id) }
        var steps: [@Sendable (Library) async throws -> TagChange] = []
        let newName = name
        if (try? TagName.normalize(newName)) != tag.name {
            steps.append { try await $0.renameTag(id, to: newName) }
        }
        if color?.rawValue != tag.color, color != nil || tag.color.flatMap(TagColor.init(rawValue:)) != nil {
            let token = color?.rawValue
            steps.append { try await $0.setTagColor(id, to: token) }
        }
        let newAliases = aliasList
        if newAliases.compactMap({ try? TagName.normalize($0) }) != tag.aliases {
            steps.append { try await $0.setTagAliases(id, to: newAliases) }
        }
        let newParent = parent, oldParent = graph.primaryParent(of: id)
        if newParent != oldParent {
            steps.append { try await $0.moveTag(id, to: newParent, replacing: oldParent) }
        }
        guard !steps.isEmpty else { return }
        let title = steps.count == 1 && (try? TagName.normalize(newName)) != tag.name
            ? String(localized: "Rename Tag") : String(localized: "Edit Tag")
        try await tags.perform(title, undoManager: browser.undoManager, steps: steps)
        if let newParent { browser.expandedTags.insert(newParent) }
    }

    private func merge() {
        guard let source = editedID, let target = mergeTarget else { return }
        Task {
            do {
                try await tags.perform(String(localized: "Merge Tags"), undoManager: browser.undoManager) {
                    try await $0.mergeTag(source, into: target)
                }
                if browser.place == .tag(source) { browser.go(to: .tag(target)) }
                dismiss()
            } catch {
                saveError = error.localizedDescription
            }
        }
    }
}

/// Carries a created tag's id from the change that made it to the steps after it.
private final class CreatedTag: @unchecked Sendable {
    // Written by one step and read by the next, which runs after it.
    var id: Int64?
}

/// The tag colours as a row of swatches, plus None.
struct ColourPicker: View {
    @Binding var selection: TagColor?

    var body: some View {
        HStack(spacing: 5) {
            swatch(nil)
            ForEach(TagColor.allCases, id: \.self) { swatch($0) }
        }
    }

    private func swatch(_ color: TagColor?) -> some View {
        let isSelected = selection == color
        return Button {
            selection = color
        } label: {
            ZStack {
                Circle()
                    .fill(color?.color ?? Color.clear)
                    .overlay { Circle().strokeBorder(color == nil ? Color.secondary : Color.clear, lineWidth: 1) }
                if color == nil {
                    Image(systemName: "line.diagonal").font(.system(size: 9)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 14, height: 14)
            .padding(2)
            .overlay { Circle().strokeBorder(isSelected ? Color.primary : .clear, lineWidth: 1.5) }
        }
        .buttonStyle(.plain)
        .help(color?.title ?? String(localized: "No Colour"))
        .accessibilityLabel(color?.title ?? String(localized: "No Colour"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
