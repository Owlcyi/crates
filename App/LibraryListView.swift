import CratesCore
import SwiftUI

/// The window that lists libraries and lets the user create, open and rename them.
struct LibraryListView: View {
    let model: LibraryListModel

    @Environment(\.openWindow) private var openWindow
    @State private var selection: LibrarySummary.ID?
    @State private var isCreating = false
    @State private var renaming: LibrarySummary?
    @State private var nameField = ""

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Libraries")
                .toolbar {
                    Button("New Library", systemImage: "plus") { startCreating() }
                        .disabled(model.phase != .ready)
                }
        }
        .task {
            await model.load()
            #if DEBUG
            // `-CratesOpenLibrary <id>`: opens a library's window at launch, for development.
            if let id = UserDefaults.standard.string(forKey: "CratesOpenLibrary").flatMap(UUID.init(uuidString:)),
               let library = model.libraries.first(where: { $0.id == id }) {
                open(library)
            }
            #endif
        }
        .alert("New Library", isPresented: $isCreating) {
            TextField("Name", text: $nameField)
            Button("Create") { Task { await model.createLibrary(named: nameField) } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename Library", isPresented: isRenaming, presenting: renaming) { library in
            TextField("Name", text: $nameField)
            Button("Rename") { Task { await model.renameLibrary(library.id, to: nameField) } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Something Went Wrong", isPresented: hasActionError) {
            Button("OK") {}
        } message: {
            Text(model.actionError ?? "")
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView()
        case .failed(let message):
            ContentUnavailableView("Can’t Open Libraries", systemImage: "exclamationmark.triangle", description: Text(message))
        case .ready where model.libraries.isEmpty:
            ContentUnavailableView {
                Label("No Libraries", systemImage: "books.vertical")
            } description: {
                Text("A library collects files from folders and drives you choose.")
            } actions: {
                Button("New Library") { startCreating() }
            }
        case .ready:
            List(selection: $selection) {
                ForEach(model.libraries) { library in
                    LibraryRow(library: library)
                }
                if !model.unreadableEntries.isEmpty {
                    Section("Can’t Be Read") {
                        ForEach(model.unreadableEntries, id: \.self) { entry in
                            UnreadableEntryRow(entry: entry)
                                .selectionDisabled()
                        }
                    }
                }
            }
            .contextMenu(forSelectionType: LibrarySummary.ID.self) { ids in
                if let id = ids.first, let library = model.libraries.first(where: { $0.id == id }) {
                    Button("Open") { open(library) }
                    Button("Rename…") { startRenaming(library) }
                }
            } primaryAction: { ids in
                if let id = ids.first, let library = model.libraries.first(where: { $0.id == id }) { open(library) }
            }
        }
    }

    /// Only libraries Crates can read are opened; the others say why in their row.
    private func open(_ library: LibrarySummary) {
        guard case .available = library.status else { return }
        openWindow(id: "library", value: library.id)
    }

    private func startCreating() {
        nameField = ""
        isCreating = true
    }

    private func startRenaming(_ library: LibrarySummary) {
        nameField = library.name
        renaming = library
    }

    private var isRenaming: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }

    private var hasActionError: Binding<Bool> {
        Binding(get: { model.actionError != nil }, set: { if !$0 { model.actionError = nil } })
    }
}

private struct LibraryRow: View {
    let library: LibrarySummary

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(library.name).font(.headline)
                status
            }
            Spacer()
            if let lastOpenedAt = library.lastOpenedAt {
                Text(lastOpenedAt, format: .relative(presentation: .named))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var status: some View {
        switch library.status {
        case .available(let files, let tags):
            // `inflect: true` lets Foundation pick "1 file" or "2 files".
            Text("^[\(files) file](inflect: true) · ^[\(tags) tag](inflect: true)")
                .foregroundStyle(.secondary)
        case .missing:
            Label("Library database is missing", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        case .newerSchema:
            Label("Created by a newer version of Crates", systemImage: "arrow.up.circle.fill")
                .foregroundStyle(.orange)
        case .unreadable(let reason):
            Label("Can’t be read", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .help(reason)
        }
    }
}

/// A registry row with a malformed id or date: shown so nothing disappears silently.
private struct UnreadableEntryRow: View {
    let entry: UnreadableRegistryEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.name ?? "Unnamed library").font(.headline)
            Label(entry.reason, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.red)
            Text("Registry entry \(entry.rawID)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .padding(.vertical, 4)
    }
}
