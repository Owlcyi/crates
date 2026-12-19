import CratesCore
import SwiftUI

/// Actions that belong to a window rather than to the library it shows.
struct WindowActions {
    var newLibrary: () -> Void
    /// nil while the window shows no library.
    var renameLibrary: (() -> Void)?
    /// nil while the window already shows the picker.
    var showAllLibraries: (() -> Void)?
}

extension FocusedValues {
    /// The browser of the key window, for menu commands.
    @Entry var browser: BrowserModel?
    @Entry var windowActions: WindowActions?
}

/// The File, Edit, View, Go and Library menu items. Each acts on the key window through its focused values,
/// and is disabled when that window can't do it.
struct CratesCommands: Commands {
    @FocusedValue(\.browser) private var browser
    @FocusedValue(\.windowActions) private var window

    private func resize(by factor: Double) {
        guard let results = browser?.results else { return }
        let width = results.gridItemWidth * factor
        results.gridItemWidth = min(max(width, ResultsModel.gridItemWidths.lowerBound), ResultsModel.gridItemWidths.upperBound)
    }

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Library…") { window?.newLibrary() }
                .disabled(window == nil)
            Button("Add Folders…") { browser?.isImportingFolders = true }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(browser?.library.phase != .ready)
            Divider()
            Button("Quick Look") { browser?.results.quickLook?() }
                .keyboardShortcut("y")
                .disabled(browser?.showsResults != true || browser?.results.selection.isEmpty != false)
        }

        // Saved searches: Save (⌘S) saves the saved search shown, or names the window's search;
        // Save as New keeps the original as it was stored.
        CommandGroup(after: .saveItem) {
            Button(browser?.activeSession == nil ? "Save Search…" : "Save") { browser?.saveSearch() }
                .keyboardShortcut("s")
                .disabled(browser?.canSaveSearch != true)
            Button("Save as New Search…") { browser?.saveAsNewSearch() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(browser?.place?.isSearch != true)
            Button("Revert to Saved") { browser?.revertSavedSearch() }
                .disabled(browser?.activeSession?.isEdited != true)
        }

        CommandGroup(after: .textEditing) {
            // Available in every place: from the overview, typing filters All Files.
            Button("Filter by Name") { browser?.wantsSearchFocus = true }
                .keyboardShortcut("f")
                .disabled(browser == nil)
            // By tags, kind, location and date across the library; from a tag or a folder, starts there.
            Button("Search Library") { browser?.showSearch() }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(browser?.library.phase != .ready)
        }

        CommandGroup(before: .toolbar) {
            Button("as Grid") { browser?.results.viewMode = .grid }
                .keyboardShortcut("1")
                .disabled(browser?.showsResults != true)
            Button("as List") { browser?.results.viewMode = .list }
                .keyboardShortcut("2")
                .disabled(browser?.showsResults != true)
            Divider()
            Button("Bigger Thumbnails") { resize(by: 1.25) }
                .keyboardShortcut("+")
                .disabled(browser?.showsResults != true || browser?.results.viewMode != .grid)
            Button("Smaller Thumbnails") { resize(by: 0.8) }
                .keyboardShortcut("-")
                .disabled(browser?.showsResults != true || browser?.results.viewMode != .grid)
            Menu("Sort By") {
                ForEach(browser?.sortFields ?? [], id: \.self) { field in
                    Toggle(field.title, isOn: Binding(
                        get: { browser?.sort.field == field },
                        set: { if $0 { browser?.setSort(ResultSort(field, ascending: field == .name || field == .kind)) } }
                    ))
                }
                Divider()
                if let browser {
                    Toggle(browser.sort.field.ascendingTitle, isOn: Binding(
                        get: { browser.sort.ascending },
                        set: { if $0 { browser.setSort(ResultSort(browser.sort.field, ascending: true)) } }
                    ))
                    Toggle(browser.sort.field.descendingTitle, isOn: Binding(
                        get: { !browser.sort.ascending },
                        set: { if $0 { browser.setSort(ResultSort(browser.sort.field, ascending: false)) } }
                    ))
                }
            }
            .disabled(browser?.showsResults != true)
            Divider()
        }

        CommandMenu("Go") {
            Button("Back") { browser?.goBack() }
                .keyboardShortcut("[")
                .disabled(browser?.canGoBack != true)
            Button("Forward") { browser?.goForward() }
                .keyboardShortcut("]")
                .disabled(browser?.canGoForward != true)
            Button("Enclosing Folder") { browser?.goToEnclosingFolder() }
                .keyboardShortcut(.upArrow)
                .disabled(browser?.canGoToEnclosingFolder != true)
            Button("Open") { browser?.openSelection() }
                .keyboardShortcut(.downArrow)
                .disabled(browser?.showsResults != true || browser?.results.selection.isEmpty != false)
            Divider()
            Button("All Files") { browser?.go(to: .allFiles) }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(browser == nil)
            Button("Untagged") { browser?.go(to: .untagged) }
                .disabled(browser == nil)
            Button("Recently Added") { browser?.go(to: .recentlyAdded) }
                .disabled(browser == nil)
            Button("Missing & Offline") { browser?.go(to: .unavailable) }
                .disabled(browser == nil)
            Divider()
            Button("Library Overview") { browser?.go(to: .overview) }
                .keyboardShortcut("0")
                .disabled(browser == nil)
        }

        CommandMenu("Library") {
            Button("Scan Folder") {
                if let browser, let root = browser.currentRoot { browser.library.scan(root.id) }
            }
            .keyboardShortcut("r")
            .disabled(browser?.canScanCurrentRoot != true)
            Button("Scan All Folders") { browser?.library.scanAll() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(browser?.library.roots.isEmpty != false)
            Button("Stop Scanning") { browser?.library.cancelAll() }
                .keyboardShortcut(".")
                .disabled(browser?.library.isScanning != true)
            Divider()
            Button("New Tag…") { browser?.tagSheet = .create(parent: browser?.place?.tagID) }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(browser?.library.phase != .ready)
            Button("Tags…") { browser?.tagSelection() }
                .keyboardShortcut("t")
                .disabled(browser?.showsResults != true || browser?.results.selection.isEmpty != false)
            Button("Manage Tags…") { browser?.tagSheet = .manage }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(browser?.library.phase != .ready)
            Divider()
            Button("New Collection…") { browser?.collectionSheet = .create(files: []) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(browser?.library.phase != .ready)
            Button("New Collection with Selection…") { browser?.newCollectionWithSelection() }
                .keyboardShortcut("n", modifiers: [.command, .control])
                .disabled(browser?.showsResults != true || browser?.results.selection.isEmpty != false)
            if let browser, let collection = browser.place?.collectionID {
                Button("Remove from Collection") {
                    let ids = browser.results.selectedIDsInOrder
                    Task { await browser.removeFiles(ids, from: collection) }
                }
                .disabled(browser.results.selection.isEmpty)
            }
            Divider()
            Button("Rename Library…") { window?.renameLibrary?() }
                .disabled(window?.renameLibrary == nil)
            Button("Show All Libraries") { window?.showAllLibraries?() }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(window?.showAllLibraries == nil)
        }
    }
}
