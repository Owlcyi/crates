import AppKit

/// Asks before unsaved saved-search edits are lost: when their window closes, or the app quits.
/// Edits live in one window only (`SavedSearchSession`), so this is the last chance to keep them.
@MainActor
enum UnsavedSearches {
    enum Choice {
        case save, discard, cancel
    }

    private static var browsers: [Weak] = []

    private struct Weak {
        weak var browser: BrowserModel?
    }

    static func register(_ browser: BrowserModel) {
        browsers.removeAll { $0.browser == nil }
        browsers.append(Weak(browser: browser))
    }

    /// Open windows' browsers with unsaved edits.
    static var edited: [BrowserModel] {
        browsers.compactMap(\.browser).filter { !$0.editedSessions.isEmpty }
    }

    /// The prompt: for one search, "Save changes to the saved search “Name”?" with Save, Don't Save
    /// and Cancel; for several, Save All, Discard and Cancel.
    static func alert(for sessions: [SavedSearchSession]) -> NSAlert {
        let alert = NSAlert()
        if sessions.count == 1, let session = sessions.first {
            alert.messageText = String(localized: "Save changes to the saved search “\(session.name)”?")
            alert.informativeText = String(localized: "Your changes apply only to this window and are lost if you don’t save them.")
            alert.addButton(withTitle: String(localized: "Save"))
            let dontSave = alert.addButton(withTitle: String(localized: "Don’t Save"))
            dontSave.keyEquivalent = "d"
            dontSave.keyEquivalentModifierMask = [.command]
        } else {
            let names = ListFormatter.localizedString(byJoining: sessions.map { "“\($0.name)”" })
            alert.messageText = String(localized: "You have unsaved changes to \(sessions.count) saved searches.")
            alert.informativeText = String(localized: "Changes to \(names) are lost if you don’t save them.")
            alert.addButton(withTitle: String(localized: "Save All"))
            alert.addButton(withTitle: String(localized: "Discard"))
        }
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert
    }

    /// Before a window leaves its library (switching to another): asks about its edits, then
    /// goes on unless cancelled (or a save failed).
    static func confirmLeaving(_ browser: BrowserModel?, then proceed: @escaping @MainActor () -> Void) {
        guard let browser, !browser.editedSessions.isEmpty else { return proceed() }
        let alert = alert(for: browser.editedSessions)
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            MainActor.assumeIsolated {
                switch choice(response) {
                case .cancel:
                    break
                case .discard:
                    browser.discardEdits()
                    proceed()
                case .save:
                    Task { @MainActor in if await browser.saveAll() { proceed() } }
                }
            }
        }
        if let window = browser.window { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    static func choice(_ response: NSApplication.ModalResponse) -> Choice {
        switch response {
        case .alertFirstButtonReturn: .save
        case .alertSecondButtonReturn: .discard
        default: .cancel
        }
    }

    /// Quit: asks once for every window's edits. Saving finishes before the app quits; a failed
    /// save cancels the quit (its error shows).
    static func shouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        let browsers = edited
        let sessions = browsers.flatMap(\.editedSessions)
        guard !sessions.isEmpty else { return .terminateNow }
        switch choice(alert(for: sessions).runModal()) {
        case .cancel:
            return .terminateCancel
        case .discard:
            return .terminateNow
        case .save:
            Task { @MainActor in
                var saved = true
                for browser in browsers where !(await browser.saveAll()) { saved = false }
                app.reply(toApplicationShouldTerminate: saved)
            }
            return .terminateLater
        }
    }
}

/// Stands in as a browser window's delegate to ask before its unsaved edits are lost, and passes
/// everything else to the delegate SwiftUI gave the window.
@MainActor
final class WindowCloseGuard: NSObject, NSWindowDelegate {
    nonisolated(unsafe) weak var original: (any NSWindowDelegate)?
    weak var browser: BrowserModel?
    private var isClosingAfterPrompt = false

    /// Puts the guard in front of the window's current delegate (again, if SwiftUI replaced it).
    func install(on window: NSWindow) {
        guard window.delegate !== self else { return }
        original = window.delegate
        window.delegate = self
    }

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (original?.responds(to: selector) ?? false)
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        if let original, original.responds(to: selector) { return original }
        return super.forwardingTarget(for: selector)
    }

    func windowShouldClose(_ window: NSWindow) -> Bool {
        if !isClosingAfterPrompt, let browser, !browser.editedSessions.isEmpty {
            let alert = UnsavedSearches.alert(for: browser.editedSessions)
            alert.beginSheetModal(for: window) { [weak self] response in
                MainActor.assumeIsolated {
                    switch UnsavedSearches.choice(response) {
                    case .cancel:
                        break
                    case .discard:
                        browser.discardEdits()
                        self?.close(window)
                    case .save:
                        Task { @MainActor in
                            if await browser.saveAll() { self?.close(window) }
                        }
                    }
                }
            }
            return false
        }
        return original?.windowShouldClose?(window) ?? true
    }

    private func close(_ window: NSWindow) {
        isClosingAfterPrompt = true
        window.performClose(nil)
        isClosingAfterPrompt = false
    }
}

/// The app's delegate, for the quit prompt.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { UnsavedSearches.shouldTerminate(sender) }
    }
}
