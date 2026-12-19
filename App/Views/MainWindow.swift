import CratesCore
import SwiftUI

/// A Crates window: the library picker, or one library's browser. Owns the window-level states —
/// loading the library list, opening a library, and failing to — and the library dialogs.
struct MainWindow: View {
    @Binding var libraryID: UUID?
    let store: LibraryStore

    @State private var browser: BrowserModel?
    @State private var openFailure: String?
    /// A new window opens the most recent library once; after "Show All Libraries" it stays on the picker.
    @State private var didChooseInitialLibrary = false
    @State private var dialog: LibraryDialog?
    @State private var nameField = ""
    @State private var dialogError: String?

    var body: some View {
        content
            .task(id: libraryID) { await show(libraryID) }
            .focusedSceneValue(\.windowActions, actions)
            .alert(dialog?.title ?? "", isPresented: isShowingDialog, presenting: dialog) { dialog in
                TextField("Name", text: $nameField)
                Button(dialog.confirmTitle) { Task { await confirm(dialog) } }
                    .keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) {}
            }
            .alert("Something Went Wrong", isPresented: isShowingDialogError) {
                Button("OK") {}
            } message: {
                Text(dialogError ?? "")
            }
    }

    @ViewBuilder private var content: some View {
        switch store.phase {
        case .loading:
            ProgressView("Loading Libraries…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView("Can’t Open Libraries", systemImage: "exclamationmark.triangle", description: Text(message))
        case .ready:
            if let libraryID {
                if let browser, browser.library.id == libraryID {
                    BrowserView(browser: browser, store: store, actions: actions) { id in
                        UnsavedSearches.confirmLeaving(browser) { self.libraryID = id }
                    }
                } else if let openFailure {
                    LibraryFailureView(name: store.summary(for: libraryID)?.name, message: openFailure) {
                        self.libraryID = nil
                    }
                } else {
                    ProgressView("Opening Library…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                LibraryPickerView(store: store, actions: actions) { libraryID = $0 }
            }
        }
    }

    private var actions: WindowActions {
        WindowActions(
            newLibrary: { startDialog(.create) },
            renameLibrary: browser.map { browser in { startDialog(.rename(browser.library.id)) } },
            showAllLibraries: libraryID == nil ? nil : { UnsavedSearches.confirmLeaving(browser) { libraryID = nil } }
        )
    }

    /// Opens the window's library, or picks one for a new window. Opening backs the library up and
    /// migrates it the first time in a session (in `LibraryStore`), so it can take a moment.
    private func show(_ id: UUID?) async {
        await store.load()
        guard let id else {
            browser = nil
            if !didChooseInitialLibrary {
                didChooseInitialLibrary = true
                libraryID = Self.launchLibrary(in: store) ?? store.mostRecentAvailable?.id
            }
            return
        }
        didChooseInitialLibrary = true
        guard browser?.library.id != id else { return }
        browser = nil
        openFailure = nil
        do {
            let library = try await store.libraryModel(for: id)
            if library.phase == .loading { await library.refresh() }
            browser = BrowserModel(library: library)
        } catch is CancellationError {
            return
        } catch {
            openFailure = error.localizedDescription
        }
    }

    /// `-CratesOpenLibrary <id>` picks the first window's library in development builds (Debug and
    /// Release, not Distribution). Later windows (⌘N) start on the most recent library, as in distribution builds.
    private static func launchLibrary(in store: LibraryStore) -> UUID? {
        #if !CRATES_DISTRIBUTION
        guard !didUseLaunchLibrary else { return nil }
        didUseLaunchLibrary = true
        return UserDefaults.standard.string(forKey: "CratesOpenLibrary").flatMap(UUID.init(uuidString:))
            .flatMap { store.summary(for: $0)?.id }
        #else
        return nil
        #endif
    }

    #if !CRATES_DISTRIBUTION
    @MainActor private static var didUseLaunchLibrary = false
    #endif

    // MARK: - New and rename

    private func startDialog(_ dialog: LibraryDialog) {
        if case .rename(let id) = dialog { nameField = store.summary(for: id)?.name ?? "" } else { nameField = "" }
        self.dialog = dialog
    }

    private func confirm(_ dialog: LibraryDialog) async {
        do {
            switch dialog {
            case .create:
                let library = try await store.createLibrary(named: nameField)
                UnsavedSearches.confirmLeaving(browser) { libraryID = library.id }
            case .rename(let id):
                try await store.renameLibrary(id, to: nameField)
            }
        } catch {
            dialogError = error.localizedDescription
        }
    }

    private var isShowingDialog: Binding<Bool> {
        Binding(get: { dialog != nil }, set: { if !$0 { dialog = nil } })
    }

    private var isShowingDialogError: Binding<Bool> {
        Binding(get: { dialogError != nil }, set: { if !$0 { dialogError = nil } })
    }
}

private enum LibraryDialog {
    case create
    case rename(UUID)

    var title: String {
        switch self {
        case .create: String(localized: "New Library")
        case .rename: String(localized: "Rename Library")
        }
    }

    var confirmTitle: String {
        switch self {
        case .create: String(localized: "Create")
        case .rename: String(localized: "Rename")
        }
    }
}

/// A library that couldn't be opened: says why and offers the way back.
private struct LibraryFailureView: View {
    let name: String?
    let message: String
    let showAll: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(name.map { "Can’t Open “\($0)”" } ?? String(localized: "Can’t Open Library"), systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Show All Libraries", action: showAll)
        }
        .navigationTitle(name ?? "Crates")
    }
}
