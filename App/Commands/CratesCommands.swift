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

/// The File, Go and Library menu items. Each acts on the key window through its focused values,
/// and is disabled when that window can't do it.
struct CratesCommands: Commands {
    @FocusedValue(\.browser) private var browser
    @FocusedValue(\.windowActions) private var window

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Library…") { window?.newLibrary() }
                .disabled(window == nil)
            Button("Add Folders…") { browser?.isImportingFolders = true }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(browser?.library.phase != .ready)
        }

        CommandGroup(after: .textEditing) {
            Button("Find in Folder") { browser?.wantsSearchFocus = true }
                .keyboardShortcut("f")
                .disabled(browser?.currentLocation == nil)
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
            Button("Open") {
                if let browser { browser.open(browser.selection) }
            }
            .keyboardShortcut(.downArrow)
            .disabled(browser?.selection.isEmpty != false)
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
            Button("Rename Library…") { window?.renameLibrary?() }
                .disabled(window?.renameLibrary == nil)
            Button("Show All Libraries") { window?.showAllLibraries?() }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(window?.showAllLibraries == nil)
        }
    }
}
