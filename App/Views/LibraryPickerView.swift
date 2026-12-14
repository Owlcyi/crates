import CratesCore
import SwiftUI

/// Every library, for a window that shows none: choose one, or make the first.
struct LibraryPickerView: View {
    let store: LibraryStore
    let actions: WindowActions
    let open: (UUID) -> Void

    @State private var selection: LibrarySummary.ID?

    var body: some View {
        Group {
            if store.libraries.isEmpty && store.unreadableEntries.isEmpty {
                ContentUnavailableView {
                    Label("No Libraries", systemImage: "photo.stack")
                } description: {
                    Text("A library gathers files from the folders and drives you choose. Files stay where they are.")
                } actions: {
                    Button("New Library…", action: actions.newLibrary)
                        .buttonStyle(.borderedProminent)
                }
            } else {
                VStack(spacing: 24) {
                    VStack(spacing: 10) {
                        LibraryMark(size: 64)
                        Text("Choose a Library")
                            .font(.largeTitle.weight(.semibold))
                        Text("Open a library to browse its folders, or create a new one.")
                            .foregroundStyle(.secondary)
                    }
                    list
                        .scrollContentBackground(.hidden)
                        .background(.background.secondary, in: .rect(cornerRadius: 12))
                        .frame(maxWidth: 600, maxHeight: 420)
                    HStack {
                        Button("New Library…", action: actions.newLibrary)
                        Button("Open") { if let selection { open(selection) } }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                            .disabled(selection == nil)
                    }
                    .controlSize(.large)
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Crates")
    }

    private var list: some View {
        List(selection: $selection) {
            ForEach(store.libraries) { library in
                LibraryRow(library: library)
                    .selectionDisabled(!library.isAvailable)
            }
            if !store.unreadableEntries.isEmpty {
                Section("Can’t Be Read") {
                    ForEach(store.unreadableEntries, id: \.self) { entry in
                        UnreadableEntryRow(entry: entry)
                            .selectionDisabled()
                    }
                }
            }
        }
        .listStyle(.inset)
        .alternatingRowBackgrounds(.disabled)
        .contextMenu(forSelectionType: LibrarySummary.ID.self) { ids in
            if let id = ids.first, store.summary(for: id)?.isAvailable == true {
                Button("Open") { open(id) }
            }
        } primaryAction: { ids in
            if let id = ids.first, store.summary(for: id)?.isAvailable == true { open(id) }
        }
    }
}

private struct LibraryRow: View {
    let library: LibrarySummary

    var body: some View {
        HStack(spacing: 12) {
            LibraryMark(size: 32)
                .saturation(library.isAvailable ? 1 : 0)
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
        .padding(.vertical, 6)
    }

    @ViewBuilder private var status: some View {
        switch library.status {
        case .available(let files, let tags):
            // `inflect: true` lets Foundation pick "1 file" or "2 files".
            Text("^[\(files) file](inflect: true) · ^[\(tags) tag](inflect: true)")
                .foregroundStyle(.secondary)
        case .unreadable(let reason):
            Label(library.unavailableReason ?? "", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .help(reason)
        default:
            Label(library.unavailableReason ?? "", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(library.status == .missing ? .red : .orange)
        }
    }
}

/// A registry row with a malformed id or date: shown so nothing disappears silently.
private struct UnreadableEntryRow: View {
    let entry: UnreadableRegistryEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.name ?? String(localized: "Unnamed library")).font(.headline)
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
