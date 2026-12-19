import CratesCore
import SwiftUI
import UniformTypeIdentifiers

/// The search's constraints above its results: tags (All or Any, each included or excluded), kind,
/// location and date, and Clear. Every control edits `BrowserModel.activeSearch` (the window's
/// search, or the saved search shown, as edited in this window); the results follow after a short
/// pause and keep the selected files that still match. What the search means is decided in
/// CratesCore (`LibrarySearch`); this view only shows and edits it.
///
/// A saved search adds a header (its name, description, Edited, Revert and Save) and warnings for
/// what it names that can't be found, each with its repair.
struct SearchBar: View {
    @Bindable var browser: BrowserModel

    @State private var text = ""
    @State private var highlighted = 0
    @State private var isDropTargeted = false
    @State private var isChoosingDates = false
    @FocusState private var isFieldFocused: Bool

    private var graph: TagGraph { browser.library.tags.graph }
    private var search: LibrarySearch { browser.activeSearch }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let session = browser.activeSession {
                SavedSearchHeader(browser: browser, session: session)
                SavedSearchWarnings(browser: browser, session: session, chooseFolder: chooseFolder)
            }
            if browser.place == .search, let removed = browser.removedSearchTags {
                RemovedTagsNotice(removed: removed, search: search,
                                  canRestore: !removed.restorable(exists: { graph[$0] != nil }).isEmpty,
                                  restore: browser.restoreRemovedSearchTags,
                                  dismiss: browser.dismissRemovedSearchTags)
            }
            HStack(alignment: .center, spacing: 8) {
                Text("Tags")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Picker("Match", selection: $browser.activeSearch.tagMatch) {
                    Text("All").tag(LibrarySearch.TagMatch.all)
                    Text("Any").tag(LibrarySearch.TagMatch.any)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(search.includedTags.count < 2)
                .help(search.tagMatch == .all
                      ? String(localized: "Files with all of the tags (and their subtags)")
                      : String(localized: "Files with any of the tags (and their subtags)"))
                .accessibilityLabel("Match")
                FlowLayout {
                    ForEach(search.includedTags, id: \.self) { chip($0, excluded: false) }
                    ForEach(search.missing.includedTags, id: \.self) { reference in
                        missingChip(reference.name, excluded: false) { browser.activeSearch.missing.includedTags.removeAll { $0 == reference } }
                    }
                    ForEach(search.excludedTags, id: \.self) { chip($0, excluded: true) }
                    ForEach(search.missing.excludedTags, id: \.self) { reference in
                        missingChip(reference.name, excluded: true) { browser.activeSearch.missing.excludedTags.removeAll { $0 == reference } }
                    }
                    field
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Inline, under the tags: AppKit results views would cover a list floating over them.
            if isFieldFocused, !suggestions.isEmpty {
                suggestionList
            }
            HStack(spacing: 10) {
                kindMenu
                locationMenu
                dateMenu
                Spacer()
                Button("Clear") { browser.clearSearch() }
                    .disabled(search.isEmpty)
                    .help("Remove every tag and filter from the search")
                if browser.place == .search {
                    Button("Save…") { browser.saveSearch() }
                        .disabled(!browser.canSaveSearch)
                        .help("Save this search to the sidebar, to run it again any time (⌘S)")
                }
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 6).strokeBorder(.tint, lineWidth: 2).padding(2)
            }
        }
        // A tag dragged from the sidebar joins the search.
        .onDrop(of: [.plainText], isTargeted: $isDropTargeted) { providers in
            TagDrop.tagID(from: providers) { browser.searchFor(tag: $0) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search")
    }

    // MARK: - Tags

    /// A tag that no longer exists, as the saved search still names it: it keeps the search from
    /// widening (see `SavedSearchWarnings`) until removed.
    private func missingChip(_ name: String, excluded: Bool, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            Text(name.isEmpty ? String(localized: "Deleted Tag") : name)
                .strikethrough(excluded, color: .secondary)
                .foregroundStyle(.secondary)
            Button(action: remove) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Remove \(name)"))
        }
        .font(.callout)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .overlay(Capsule().strokeBorder(.secondary.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
        .fixedSize()
        .help(excluded
              ? String(localized: "The tag “\(name)” no longer exists. A missing excluded tag is ignored.")
              : String(localized: "The tag “\(name)” no longer exists."))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(localized: "Missing tag \(name)"))
    }

    @ViewBuilder private func chip(_ id: Int64, excluded: Bool) -> some View {
        if graph[id] == nil, browser.activeSession != nil {
            // Deleted while this saved search is open: still named, so it can't widen the search.
            missingChip(browser.lastKnownName(ofTag: id) ?? "", excluded: excluded) { browser.activeSearch.remove(id) }
        } else if let tag = graph[id] {
            Menu {
                if excluded {
                    Button("Include Files Tagged “\(tag.name)”") { browser.activeSearch.include(id) }
                } else {
                    Button("Exclude Files Tagged “\(tag.name)”") { browser.activeSearch.exclude(id) }
                }
                Button("Remove from Search") { browser.activeSearch.remove(id) }
            } label: {
                TagChip(tag: tag) {
                    Button {
                        browser.activeSearch.remove(id)
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Remove \(tag.name)"))
                }
                .overlay(alignment: .leading) {
                    // Excluded tags read "not …": a minus over the colour dot, and a struck-through name.
                    if excluded {
                        Image(systemName: "minus.circle.fill")
                            .foregroundStyle(.white, .red)
                            .font(.caption)
                            .padding(.leading, 4)
                            .accessibilityHidden(true)
                    }
                }
                .strikethrough(excluded, color: .secondary)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(excluded
                  ? String(localized: "Leaving out files tagged “\(graph.pathDescription(of: id))” or a tag inside it")
                  : String(localized: "Files tagged “\(graph.pathDescription(of: id))” or a tag inside it"))
            .accessibilityLabel(excluded ? String(localized: "Not \(tag.name)") : tag.name)
        }
    }

    private var field: some View {
        TextField("Add Tag", text: $text, prompt: Text(search.includedTags.isEmpty && search.excludedTags.isEmpty
                                                        ? "Add a tag (start with – to exclude)" : "Add a tag…"))
            .textFieldStyle(.plain)
            .labelsHidden()
            .frame(minWidth: 180)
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
            // Delete in an empty field removes the last tag, as in a token field.
            .onKeyPress(.delete) {
                guard text.isEmpty, let last = search.excludedTags.last ?? search.includedTags.last else { return .ignored }
                browser.activeSearch.remove(last)
                return .handled
            }
            .accessibilityHint("Type to find a tag, then press Return to add it. Start with a minus sign to exclude it.")
    }

    /// Typed text, and whether it asks to exclude ("-cat" or "–cat").
    private var query: (text: String, excluding: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = trimmed.first, first == "-" || first == "–" || first == "−" {
            return (String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces), true)
        }
        return (trimmed, false)
    }

    private var suggestions: [Int64] {
        let (text, _) = query
        guard !text.isEmpty else { return [] }
        let chosen = Set(search.includedTags + search.excludedTags)
        return graph.search(text, limit: 8).map(\.id).filter { !chosen.contains($0) }
    }

    private var suggestionList: some View {
        let excluding = query.excluding
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element) { index, id in
                Button { choose(index) } label: {
                    HStack(spacing: 6) {
                        if excluding {
                            Image(systemName: "minus.circle").foregroundStyle(.red)
                        }
                        TagIcon(tag: graph[id])
                        Text(graph[id]?.name ?? "")
                        if let parent = graph.primaryParent(of: id) {
                            Text(graph.pathDescription(of: parent))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(.rect)
                    .background(index == highlighted ? Color.accentColor.opacity(0.25) : .clear, in: .rect(cornerRadius: 4))
                }
                .buttonStyle(.plain)
            }
        }
        .font(.callout)
        .padding(4)
        .frame(maxWidth: 360, alignment: .leading)
        .background(.background.secondary, in: .rect(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(excluding ? "Tags to exclude" : "Tags to add")
    }

    private func choose(_ index: Int) {
        let list = suggestions
        guard list.indices.contains(index) else { return }
        let excluding = query.excluding
        text = ""
        if excluding { browser.activeSearch.exclude(list[index]) } else { browser.activeSearch.include(list[index]) }
    }

    // MARK: - Kind

    private var kindMenu: some View {
        Menu {
            ForEach(FileKind.allCases, id: \.self) { kind in
                Toggle(kind.displayName, isOn: Binding(
                    get: { browser.activeSearch.kinds.contains(kind) },
                    set: { on in
                        if on { browser.activeSearch.kinds.insert(kind) } else { browser.activeSearch.kinds.remove(kind) }
                    }))
            }
            Divider()
            Button("Any Kind") { browser.activeSearch.kinds = [] }
                .disabled(search.kinds.isEmpty)
        } label: {
            Text(kindTitle)
        }
        .fixedSize()
        .help("Only files of these kinds")
    }

    private var kindTitle: String {
        let kinds = FileKind.allCases.filter(search.kinds.contains)
        switch kinds.count {
        case 0: return String(localized: "Kind: Any")
        case 1, 2: return String(localized: "Kind: \(ListFormatter.localizedString(byJoining: kinds.map(\.displayName)))")
        default: return String(localized: "Kind: \(kinds.count) Kinds")
        }
    }

    // MARK: - Location

    private var locationMenu: some View {
        Menu {
            Picker("Location", selection: Binding(get: { search.location }, set: { browser.activeSearch.setLocation($0) })) {
                Text("Anywhere").tag(FolderLocation?.none)
                ForEach(browser.library.roots) { root in
                    Text(root.name).tag(Optional(FolderLocation(rootID: root.id)))
                }
                // A folder the search was started in stays offered while chosen.
                if let location = search.location, !location.isRoot {
                    Text(folderTitle(location)).tag(Optional(location))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Button("Choose Folder…", action: chooseFolder)
        } label: {
            if let missing = search.missing.location {
                Label(String(localized: "In: \(missing.reference.displayName) (missing)"), systemImage: "exclamationmark.triangle.fill")
            } else {
                Text(search.location.map { String(localized: "In: \(folderTitle($0))") } ?? String(localized: "In: Anywhere"))
            }
        }
        .fixedSize()
        .help("Only files in this folder or a folder inside it")
    }

    /// Picks a folder in Finder for the search's location; it must be in this library.
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose a folder in this library to search in.")
        if let first = browser.library.roots.first { panel.directoryURL = URL(fileURLWithPath: first.path) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let folder = browser.folderLocation(at: url) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "That folder isn’t in this library.")
            alert.informativeText = String(localized: "Choose a folder inside one of the library’s folders, or add it to the library first.")
            alert.runModal()
            return
        }
        browser.activeSearch.setLocation(folder)
    }

    private func folderTitle(_ location: FolderLocation) -> String {
        let root = browser.library.root(location.rootID)?.name ?? ""
        return location.isRoot ? root : ([root] + location.path.split(separator: "/").map(String.init)).joined(separator: " › ")
    }

    // MARK: - Date

    private var dateMenu: some View {
        Menu {
            Picker("Date", selection: dateField) {
                ForEach(LibrarySearch.DateField.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            Divider()
            Button("Any Date") { browser.activeSearch.dateRange = nil }
                .disabled(search.dateRange == nil)
            ForEach(LibrarySearch.DatePreset.allCases, id: \.self) { preset in
                Toggle(preset.title, isOn: Binding(
                    get: { search.dateRange?.preset == preset },
                    set: { _ in browser.activeSearch.dateRange = LibrarySearch.DateRange(field: dateField.wrappedValue, preset: preset) }))
            }
            Button("Custom Range…") { isChoosingDates = true }
        } label: {
            Text(dateTitle)
        }
        .fixedSize()
        .help("Only files whose date falls in this range")
        .popover(isPresented: $isChoosingDates, arrowEdge: .bottom) {
            DateRangeEditor(range: search.dateRange, field: dateField.wrappedValue) { browser.activeSearch.dateRange = $0 }
        }
    }

    /// The date the range applies to; kept while no range is set, so choosing one uses it.
    private var dateField: Binding<LibrarySearch.DateField> {
        Binding(get: { search.dateRange?.field ?? lastDateField },
                set: { field in
                    lastDateField = field
                    browser.activeSearch.dateRange?.field = field
                })
    }

    @State private var lastDateField = LibrarySearch.DateField.modified

    private var dateTitle: String {
        guard let range = search.dateRange else { return String(localized: "Date: Any") }
        if let preset = range.preset {
            return "\(range.field.title): \(preset.title)"
        }
        return "\(range.field.title): \(DateRangeEditor.describe(range))"
    }
}

/// Says which deleted tags left the search and what it now shows; Restore once they exist again
/// (Undo of the deletion), and a close button. Editing the search also ends it.
struct RemovedTagsNotice: View {
    let removed: RemovedSearchTags
    let search: LibrarySearch
    let canRestore: Bool
    let restore: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            // At most three lines: a text free to grow would report its height at zero width (one
            // letter a line) as the window's minimum.
            Text(message)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(message)
            if canRestore {
                Button("Restore", action: restore)
                    .help(String(localized: "Put \(names) back in the search"))
            }
            Button(action: dismiss) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 6))
        .accessibilityElement(children: .contain)
    }

    private var names: String {
        ListFormatter.localizedString(byJoining: removed.tags.map { $0.name.isEmpty ? String(localized: "an unnamed tag") : "“\($0.name)”" })
    }

    private var message: String {
        let what = removed.tags.count == 1
            ? String(localized: "The tag \(names) was deleted, so it was removed from this search.")
            : String(localized: "The tags \(names) were deleted, so they were removed from this search.")
        let effect: String
        if search.isEmpty {
            effect = String(localized: "The search has no tags or filters left, so it shows all files.")
        } else if search.includedTags.isEmpty && search.excludedTags.isEmpty {
            effect = String(localized: "It no longer filters by tag, so it shows every file that matches its other filters.")
        } else {
            effect = ""
        }
        return effect.isEmpty ? what : what + " " + effect
    }
}

extension LibrarySearch.DateField {
    var title: String {
        switch self {
        case .modified: String(localized: "Modified")
        case .created: String(localized: "Created")
        case .added: String(localized: "Added")
        }
    }
}

/// The ranges offered in the Date menu, from the start of a day until now (open-ended), worked out
/// again each time the search runs (`LibrarySearch.DatePreset`).
extension LibrarySearch.DatePreset {
    var title: String {
        switch self {
        case .today: String(localized: "Today")
        case .last7Days: String(localized: "Last 7 Days")
        case .last30Days: String(localized: "Last 30 Days")
        case .last12Months: String(localized: "Last 12 Months")
        case .thisYear: String(localized: "This Year")
        }
    }
}

/// Two dates, each day included, for a custom range.
struct DateRangeEditor: View {
    let field: LibrarySearch.DateField
    let apply: (LibrarySearch.DateRange) -> Void
    @State private var from: Date
    @State private var through: Date
    @Environment(\.dismiss) private var dismiss

    init(range: LibrarySearch.DateRange?, field: LibrarySearch.DateField, apply: @escaping (LibrarySearch.DateRange) -> Void) {
        self.field = field
        self.apply = apply
        let calendar = Calendar.current
        let bounds = range?.bounds()
        let start = bounds?.start ?? calendar.date(byAdding: .month, value: -1, to: calendar.startOfDay(for: .now))!
        // The stored end is the start of the day after the last one included.
        let end = bounds?.end.flatMap { calendar.date(byAdding: .day, value: -1, to: $0) } ?? .now
        _from = State(initialValue: start)
        _through = State(initialValue: end)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(field.title) Between").font(.headline)
            Form {
                DatePicker("From", selection: $from, displayedComponents: .date)
                DatePicker("Through", selection: $through, in: from..., displayedComponents: .date)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Apply") {
                    let calendar = Calendar.current
                    let start = calendar.startOfDay(for: from)
                    let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: max(through, from)))
                    apply(LibrarySearch.DateRange(field: field, start: start, end: end))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 280)
    }

    /// "1 Mar 2026 – 14 Apr 2026", "since 1 Mar 2026" or "before 14 Apr 2026", each day included.
    static func describe(_ range: LibrarySearch.DateRange) -> String {
        let style = Date.FormatStyle(date: .abbreviated, time: .omitted)
        let last = range.end.flatMap { Calendar.current.date(byAdding: .day, value: -1, to: $0) }
        switch (range.start, last) {
        case let (start?, last?): return "\(start.formatted(style)) – \(last.formatted(style))"
        case let (start?, nil): return String(localized: "since \(start.formatted(style))")
        case let (nil, last?): return String(localized: "through \(last.formatted(style))")
        case (nil, nil): return String(localized: "Any")
        }
    }
}
