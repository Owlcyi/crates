import CratesCore
import SwiftUI
import UniformTypeIdentifiers

/// The sidebar's Collections section: manual collections, in their own order, with file counts.
/// Dropping files on a collection adds them; dragging a collection onto another moves it there.
/// Saved searches have a section of their own (S7.4): the two are different things.
struct SidebarCollectionsSection: View {
    let browser: BrowserModel

    private var collections: CollectionsModel { browser.library.collections }

    var body: some View {
        Section {
            ForEach(collections.collections) { collection in
                CollectionRow(browser: browser, collection: collection)
            }
            if collections.collections.isEmpty {
                Button {
                    browser.collectionSheet = .create(files: [])
                } label: {
                    Label("New Collection…", systemImage: "plus")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .selectionDisabled()
                .help("Make a collection: a group of files you choose, from anywhere in the library")
            }
        } header: {
            HStack {
                Text("Collections")
                Spacer()
                Button("New Collection", systemImage: "plus") { browser.collectionSheet = .create(files: []) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("New Collection")
            }
        }
    }
}

/// A collection's row: icon, name, count, menu, and drag and drop.
private struct CollectionRow: View {
    let browser: BrowserModel
    let collection: LibraryCollection
    @State private var isTargeted = false

    private var collections: CollectionsModel { browser.library.collections }

    var body: some View {
        Label {
            Text(collection.name)
                .lineLimit(1)
                .truncationMode(.middle)
        } icon: {
            Image(systemName: "rectangle.stack")
        }
        .badge(collections.counts[collection.id].map { Text($0, format: .number) })
        .tag(SidebarItem.collection(collection.id))
        .contextMenu { CollectionContextMenu(browser: browser, collection: collection) }
        .accessibilityLabel(inflected("Collection \(collection.name), ^[\(collections.counts[collection.id] ?? 0) file](inflect: true)"))
        .onDrag { CollectionDrop.provider(for: collection.id) }
        .onDrop(of: [.fileURL, .plainText], isTargeted: $isTargeted) { providers in drop(providers) }
        .listRowBackground(isTargeted ? RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.25)).padding(.horizontal, 10) : nil)
    }

    /// Files dropped on the collection join it; a collection dropped on it takes its place.
    private func drop(_ providers: [NSItemProvider]) -> Bool {
        if CollectionDrop.collectionID(from: providers, { moved in
            guard moved != collection.id, collections[moved]?.kind == .collection, let index = collections.collections.firstIndex(where: { $0.id == collection.id }) else { return }
            Task { await browser.moveCollection(moved, to: index) }
        }) { return true }
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        let id = collection.id
        let collector = DroppedURLs(expected: fileProviders.count) { urls in
            Task {
                let files = (try? await browser.library.tags.fileIDs(at: urls)) ?? []
                if files.isEmpty { NSSound.beep() } else { await browser.addFiles(files, to: id) }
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

/// The commands for one collection, in its sidebar context menu.
struct CollectionContextMenu: View {
    let browser: BrowserModel
    let collection: LibraryCollection

    private var siblings: [LibraryCollection] {
        browser.library.collections.all.filter { $0.kind == collection.kind }
    }

    var body: some View {
        Button("Rename…") { browser.collectionSheet = .rename(collection.id) }
        Button("Move Up") { Task { await move(by: -1) } }
            .disabled(siblings.first?.id == collection.id)
        Button("Move Down") { Task { await move(by: 1) } }
            .disabled(siblings.last?.id == collection.id)
        Divider()
        Button("New Collection…") { browser.collectionSheet = .create(files: []) }
        Divider()
        Button("Delete “\(collection.name)”…") { browser.confirmCollectionDeletion(collection.id) }
    }

    private func move(by offset: Int) async {
        guard let index = siblings.firstIndex(where: { $0.id == collection.id }) else { return }
        await browser.moveCollection(collection.id, to: index + offset)
    }
}

/// Dragging a collection within the sidebar, as plain text "crates-collection:<id>".
enum CollectionDrop {
    private static let prefix = "crates-collection:"

    static func provider(for id: Int64) -> NSItemProvider {
        NSItemProvider(object: "\(prefix)\(id)" as NSString)
    }

    /// Reads a dragged collection; returns false (and calls nothing) when the drop holds none.
    static func collectionID(from providers: [NSItemProvider], _ handle: @escaping @MainActor (Int64) -> Void) -> Bool {
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }),
              !providers.contains(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String, text.hasPrefix(prefix), let id = Int64(text.dropFirst(prefix.count)) else { return }
            Task { @MainActor in handle(id) }
        }
        return true
    }
}

/// Names a new collection, or renames one. A refused name (empty, or taken by another collection)
/// shows under the field and keeps the sheet open.
struct CollectionNameSheet: View {
    let browser: BrowserModel
    let sheet: CollectionSheet

    @State private var name = ""
    @State private var error: String?
    @State private var isSaving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            if case .create(let files) = sheet, !files.isEmpty {
                Text(inflected("With the ^[\(files.count) selected file](inflect: true)."))
                    .foregroundStyle(.secondary)
            }
            TextField("Name", text: $name, prompt: Text(isSavedSearch ? "Search name" : "Collection name"))
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
                .onChange(of: name) { error = nil }
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(actionTitle, action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || isSaving)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear {
            if case .rename(let id) = sheet { name = browser.library.collections[id]?.name ?? "" }
        }
    }

    private var isSavedSearch: Bool {
        if case .rename(let id) = sheet { return browser.library.collections[id]?.kind == .savedSearch }
        return false
    }

    private var title: String {
        switch sheet {
        case .create: String(localized: "New Collection")
        case .rename: isSavedSearch ? String(localized: "Rename Saved Search") : String(localized: "Rename Collection")
        }
    }

    private var actionTitle: String {
        switch sheet {
        case .create: String(localized: "Create")
        case .rename: String(localized: "Rename")
        }
    }

    private func save() {
        guard !isSaving else { return }
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                switch sheet {
                case .create(let files): try await browser.createCollection(named: name, files: files)
                case .rename(let id): try await browser.renameCollection(id, to: name)
                }
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

extension View {
    /// Asks before deleting a collection or a saved search, saying what it does (files are never
    /// touched) and that it can be undone.
    func collectionDeletionAlert(browser: BrowserModel, pending: Binding<LibraryCollection?>) -> some View {
        let collection = pending.wrappedValue
        let files = collection.flatMap { browser.library.collections.counts[$0.id] } ?? 0
        return alert(
            collection?.kind == .savedSearch
                ? String(localized: "Delete the saved search “\(collection?.name ?? "")”?")
                : String(localized: "Delete the collection “\(collection?.name ?? "")”?"),
            isPresented: Binding(get: { pending.wrappedValue != nil }, set: { if !$0 { pending.wrappedValue = nil } }),
            presenting: collection
        ) { collection in
            Button("Delete", role: .destructive) { Task { await browser.deleteCollection(collection.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { collection in
            if collection.kind == .savedSearch {
                Text("Its search criteria are deleted; no files are affected. You can undo this.")
            } else if files > 0 {
                Text(inflected("^[\(files) file](inflect: true) will leave this collection. The files themselves are not affected. You can undo this."))
            } else {
                Text("The collection is empty. You can undo this.")
            }
        }
    }
}
