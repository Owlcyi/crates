import CratesCore
import SwiftUI
import UniformTypeIdentifiers

/// The sidebar's Tags section: the tag tree with file counts. A tag with several stored parents
/// appears once, under its first parent. Dropping files on a tag tags them; dropping a tag on
/// another moves it there. Each tag's context menu creates, renames, moves and deletes.
struct SidebarTagsSection: View {
    let browser: BrowserModel

    private var tags: TagsModel { browser.library.tags }

    var body: some View {
        Section {
            ForEach(tags.graph.roots, id: \.self) { id in
                TagTreeNode(browser: browser, id: id, depth: 0)
            }
            if tags.graph.isEmpty {
                Button {
                    browser.tagSheet = .create(parent: nil)
                } label: {
                    Label("New Tag…", systemImage: "plus")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .selectionDisabled()
                .help("Create a tag to organise files across folders")
            }
        } header: {
            HStack {
                Text("Tags")
                Spacer()
                Button("New Tag", systemImage: "plus") { browser.tagSheet = .create(parent: nil) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("New Tag")
            }
            // A tag dropped on the header moves to the top level.
            .onDrop(of: [.plainText], isTargeted: nil) { providers in
                TagDrop.tagID(from: providers) { id in
                    Task { await browser.moveTag(id, to: nil) }
                }
            }
        }
    }
}

/// One tag and, when expanded, the tags under it.
private struct TagTreeNode: View {
    let browser: BrowserModel
    let id: Int64
    let depth: Int

    private var graph: TagGraph { browser.library.tags.graph }

    private var isExpanded: Binding<Bool> {
        Binding(
            get: { browser.expandedTags.contains(id) },
            set: { if $0 { browser.expandedTags.insert(id) } else { browser.expandedTags.remove(id) } }
        )
    }

    var body: some View {
        let children = graph.displayedChildren(of: id)
        // A depth limit guards against a cycle in stored data, which would otherwise recurse forever.
        if !children.isEmpty, depth < 64 {
            DisclosureGroup(isExpanded: isExpanded) {
                ForEach(children, id: \.self) { child in
                    TagTreeNode(browser: browser, id: child, depth: depth + 1)
                }
            } label: {
                TagRow(browser: browser, id: id)
            }
        } else {
            TagRow(browser: browser, id: id)
        }
    }
}

/// A tag's row: icon, name, count, menu, and drag and drop.
private struct TagRow: View {
    let browser: BrowserModel
    let id: Int64
    @State private var isTargeted = false

    private var tags: TagsModel { browser.library.tags }
    private var graph: TagGraph { tags.graph }

    var body: some View {
        if let tag = graph[id] {
            Label {
                Text(tag.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } icon: {
                TagIcon(tag: tag)
            }
            .badge(tags.counts[id].map { Text($0, format: .number) })
            .tag(SidebarItem.tag(id))
            .contextMenu { TagContextMenu(browser: browser, id: id) }
            .help(help(tag))
            .accessibilityLabel(accessibilityLabel(tag))
            .onDrag { TagDrop.provider(for: id) }
            .onDrop(of: [.fileURL, .plainText], isTargeted: $isTargeted) { providers in
                drop(providers)
            }
            .listRowBackground(isTargeted ? RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.25)).padding(.horizontal, 10) : nil)
        }
    }

    private func help(_ tag: CratesCore.Tag) -> String {
        var lines = [graph.pathDescription(of: id)]
        let others = graph.otherParents(of: id).compactMap { graph[$0]?.name }
        if !others.isEmpty {
            lines.append(String(localized: "Also under \(ListFormatter.localizedString(byJoining: others))"))
        }
        if !tag.aliases.isEmpty {
            lines.append(String(localized: "Also called \(ListFormatter.localizedString(byJoining: tag.aliases))"))
        }
        return lines.joined(separator: "\n")
    }

    private func accessibilityLabel(_ tag: CratesCore.Tag) -> String {
        let count = tags.counts[id] ?? 0
        return inflected("Tag \(tag.name), ^[\(count) file](inflect: true)")
    }

    /// Files dropped on the tag get it; a tag dropped on it moves under it.
    private func drop(_ providers: [NSItemProvider]) -> Bool {
        if TagDrop.tagID(from: providers, { moved in
            Task { await browser.moveTag(moved, to: id) }
        }) { return true }
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        let collector = DroppedURLs(expected: fileProviders.count) { urls in
            Task {
                let files = (try? await tags.fileIDs(at: urls)) ?? []
                if files.isEmpty {
                    NSSound.beep()
                } else {
                    await browser.assignTags([id], to: files)
                }
            }
        }
        for provider in fileProviders {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                Task { @MainActor in collector.add(url) }
            }
        }
        return true
    }
}

/// The commands for one tag, in its sidebar context menu and in Manage Tags.
struct TagContextMenu: View {
    let browser: BrowserModel
    let id: Int64

    private var graph: TagGraph { browser.library.tags.graph }

    var body: some View {
        if let tag = graph[id] {
            Button("New Subtag…") { browser.tagSheet = .create(parent: id) }
            Button("Rename…") { browser.tagSheet = .edit(id) }
            Menu("Colour") {
                Picker("Colour", selection: Binding(
                    get: { tag.color.flatMap(TagColor.init(rawValue:)) },
                    set: { color in setColor(color) }
                )) {
                    Text("None").tag(TagColor?.none)
                    ForEach(TagColor.allCases, id: \.self) { color in
                        Text(color.title).tag(TagColor?.some(color))
                    }
                }
                .pickerStyle(.inline)
            }
            Divider()
            Button("Move To…") { browser.tagSheet = .move(id) }
            Button("Move to Top Level") {
                Task { await browser.moveTag(id, to: nil) }
            }
            .disabled(graph.parents[id] == nil)
            Button("Move Up") { Task { await browser.reorderTag(id, by: -1) } }
                .disabled(graph.siblings(under: graph.primaryParent(of: id)).first == id)
            Button("Move Down") { Task { await browser.reorderTag(id, by: 1) } }
                .disabled(graph.siblings(under: graph.primaryParent(of: id)).last == id)
            Divider()
            if browser.place?.isSearch == true {
                Button("Add to Search") { browser.searchFor(tag: id) }
                    .disabled(browser.activeSearch.includedTags.contains(id))
                Button("Exclude from Search") { browser.searchFor(tag: id, excluding: true) }
                    .disabled(browser.activeSearch.excludedTags.contains(id))
            } else {
                Button("Search for Files Tagged “\(tag.name)”") {
                    browser.search = LibrarySearch(includedTags: [id])
                    browser.go(to: .search)
                }
            }
            Divider()
            Button("Delete “\(tag.name)”…") { Task { await browser.confirmDeletion(of: id) } }
        }
    }

    private func setColor(_ color: TagColor?) {
        let name = String(localized: "Change Colour")
        Task {
            do {
                try await browser.library.tags.perform(name, undoManager: browser.undoManager) {
                    try await $0.setTagColor(id, to: color?.rawValue)
                }
            } catch {
                browser.library.tags.actionError = error.localizedDescription
            }
        }
    }
}

/// Dragging a tag carries its id as text with a prefix, so other text dropped on a tag is ignored.
enum TagDrop {
    private static let prefix = "crates-tag:"

    static func provider(for id: Int64) -> NSItemProvider {
        NSItemProvider(object: "\(prefix)\(id)" as NSString)
    }

    /// Reads a dragged tag; returns false (and calls nothing) when the drop holds none.
    static func tagID(from providers: [NSItemProvider], _ handle: @escaping @MainActor (Int64) -> Void) -> Bool {
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }),
              !providers.contains(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String, text.hasPrefix(prefix), let id = Int64(text.dropFirst(prefix.count)) else { return }
            Task { @MainActor in handle(id) }
        }
        return true
    }
}

/// Gathers the URLs of a drop as their providers deliver them, then hands them over once.
@MainActor
final class DroppedURLs {
    private var remaining: Int
    private var urls: [URL] = []
    private let completion: ([URL]) -> Void

    init(expected: Int, completion: @escaping ([URL]) -> Void) {
        remaining = expected
        self.completion = completion
    }

    func add(_ url: URL?) {
        if let url { urls.append(url) }
        remaining -= 1
        if remaining == 0 { completion(urls) }
    }
}
