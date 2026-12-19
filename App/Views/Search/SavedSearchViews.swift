import CratesCore
import SwiftUI

/// The top of the search bar for a saved search: its name and description, and, while it has edits
/// in this window, Edited with Revert and Save. Edits stay in this window until saved.
struct SavedSearchHeader: View {
    let browser: BrowserModel
    let session: SavedSearchSession

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "magnifyingglass.circle.fill")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(session.name)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if session.isEdited {
                    Text("Edited")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: .capsule)
                        .accessibilityLabel("Edited, not saved")
                }
                Spacer()
                if session.isEdited {
                    Button("Revert") { browser.revertSavedSearch() }
                        .help("Go back to the saved search as it was last saved")
                    Button("Save") { browser.saveSearch() }
                        .buttonStyle(.borderedProminent)
                        .help("Save these changes to “\(session.name)” (⌘S)")
                }
            }
            .controlSize(.small)
            TextField("Description", text: Binding(get: { session.description ?? "" }, set: { browser.setDescription($0) }),
                      prompt: Text("Add a description"), axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...3)
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Description")
            if session.isEdited {
                Text("Changes apply to this window only and are lost when it closes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// What a saved search names that can't be found, what that does to its results, and the repairs.
/// Each repair edits the search in this window only; Save keeps it. Nothing widens by itself.
struct SavedSearchWarnings: View {
    let browser: BrowserModel
    let session: SavedSearchSession
    let chooseFolder: () -> Void

    private var graph: TagGraph { browser.library.tags.graph }
    private var search: LibrarySearch { session.search }

    /// Included and excluded tags that don't exist now: stored as missing, or deleted while open.
    private var missingIncluded: [String] {
        search.missing.includedTags.map(\.name) + search.includedTags.filter { graph[$0] == nil }.map(name)
    }

    private var missingExcluded: [String] {
        search.missing.excludedTags.map(\.name) + search.excludedTags.filter { graph[$0] == nil }.map(name)
    }

    private func name(_ id: Int64) -> String {
        browser.lastKnownName(ofTag: id) ?? String(localized: "Deleted Tag")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let problem = session.problem {
                warning(problem == .unreadable
                        ? String(localized: "This saved search can’t be read: its saved criteria are damaged. It matches no files.")
                        : String(localized: "This saved search was made by a newer version of Crates and can’t be read here. It matches no files."))
            }
            if !missingIncluded.isEmpty || !missingExcluded.isEmpty {
                warning(tagMessage) {
                    Button("Remove Missing Tags") { removeMissingTags() }
                        .help("Take the missing tags out of this search. Save to keep the change.")
                }
            }
            if let location = search.missing.location, session.problem == nil {
                locationWarning(location)
            }
        }
    }

    private var tagMessage: String {
        let included = names(missingIncluded)
        let excluded = names(missingExcluded)
        var parts: [String] = []
        if !missingIncluded.isEmpty {
            let liveIncluded = search.includedTags.filter { graph[$0] != nil }
            let what = missingIncluded.count == 1
                ? String(localized: "The tag \(included) no longer exists,")
                : String(localized: "The tags \(included) no longer exist,")
            if search.tagMatch == .any && !liveIncluded.isEmpty {
                parts.append(what + " " + String(localized: "so files are found through the other tags only."))
            } else {
                parts.append(what + " " + String(localized: "so this search matches no files."))
            }
        }
        if !missingExcluded.isEmpty {
            parts.append(missingExcluded.count == 1
                         ? String(localized: "The excluded tag \(excluded) no longer exists and is ignored.")
                         : String(localized: "The excluded tags \(excluded) no longer exist and are ignored."))
        }
        return parts.joined(separator: " ")
    }

    private func names(_ list: [String]) -> String {
        ListFormatter.localizedString(byJoining: list.map { "“\($0)”" })
    }

    private func removeMissingTags() {
        var edited = browser.activeSearch
        edited.removeMissingTags()
        edited.includedTags.removeAll { graph[$0] == nil }
        edited.excludedTags.removeAll { graph[$0] == nil }
        browser.activeSearch = edited
    }

    @ViewBuilder private func locationWarning(_ location: LibrarySearch.UnresolvedLocation) -> some View {
        let folder = location.reference.displayName
        switch location.state {
        case .moved(_, let to):
            warning(String(localized: "The folder “\(folder)” seems to have been renamed or moved to “\(title(to))”. Until you update the location, this search matches no files.")) {
                Button("Update Location") { browser.activeSearch.setLocation(to) }
                    .help("Search in “\(title(to))” instead. Save to keep the change.")
            }
        case .replaced(let here):
            warning(String(localized: "The folder “\(folder)” now holds different files from when this search was saved. Until you choose, it matches no files.")) {
                Button("Use This Folder") { browser.activeSearch.setLocation(here) }
                    .help("Search the folder at this path, with the files it holds now")
                Button("Choose Folder…", action: chooseFolder)
            }
        case .notFound:
            warning(String(localized: "The folder “\(folder)” can’t be found in the library. Until you choose a folder, this search matches no files.")) {
                Button("Choose Folder…", action: chooseFolder)
            }
        case .rootMissing, .found:
            warning(String(localized: "Location missing: “\(location.reference.root.name)” is no longer in this library. Until you choose a folder, this search matches no files.")) {
                Button("Choose Folder…", action: chooseFolder)
            }
        }
    }

    private func title(_ location: FolderLocation) -> String {
        let root = browser.library.root(location.rootID)?.name ?? ""
        return location.isRoot ? root : ([root] + location.path.split(separator: "/").map(String.init)).joined(separator: " › ")
    }

    private func warning(_ message: String, @ViewBuilder actions: () -> some View = { EmptyView() }) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            // At most three lines, like the deleted-tag notice: a free text would set the window's minimum height.
            Text(message)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(message)
            actions()
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.yellow.opacity(0.12), in: .rect(cornerRadius: 6))
        .accessibilityElement(children: .contain)
    }
}

/// Names a new saved search: the window's search, or a saved one's edits (Save as New).
struct SaveSearchSheet: View {
    let browser: BrowserModel

    @State private var name = ""
    @State private var description = ""
    @State private var error: String?
    @State private var isSaving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(browser.activeSession == nil ? "Save Search" : "Save as New Search").font(.headline)
            Text("Saved searches appear in the sidebar and run again whenever you open them, so they always show the files that match now.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Name", text: $name, prompt: Text("Search name"))
                    .onSubmit(save)
                    .onChange(of: name) { error = nil }
                TextField("Description", text: $description, prompt: Text("Optional"), axis: .vertical)
                    .lineLimit(2...4)
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || isSaving)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear { description = browser.activeSession?.description ?? "" }
    }

    private func save() {
        guard !isSaving, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                try await browser.createSavedSearch(named: name, description: description)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
