import AppKit
import CratesCore
@preconcurrency import Quartz

/// Quick Look for a results view (grid or list): previews the selected files that can be reached,
/// in result order, and keeps the panel in step with the selection. Arrow keys pressed in the panel
/// go to the view, so moving the selection moves the preview, as in the Finder.
@MainActor
final class ResultsQuickLook: NSObject, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    private let model: ResultsModel
    private weak var view: NSView?
    /// Where an item is on screen and what it looks like, for the panel's zoom animation.
    var sourceFrame: (FileItem) -> NSRect? = { _ in nil }
    var transitionImage: (FileItem) -> NSImage? = { _ in nil }
    private var items: [(file: FileItem, url: URL)] = []

    init(model: ResultsModel, view: NSView) {
        self.model = model
        self.view = view
    }

    static var isVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    /// Space or File ▸ Quick Look: shows the panel, or hides it if it is showing.
    func toggle() {
        guard let panel = QLPreviewPanel.shared() else { return }
        if Self.isVisible {
            panel.orderOut(nil)
        } else {
            refreshItems()
            guard !items.isEmpty else { NSSound.beep(); return }
            // The panel finds its controller through the responder chain: from the menu (⌘Y) the
            // results view may not have focus yet (after switching grid and list, or from the sidebar).
            if let view, let window = view.window, window.firstResponder !== view {
                window.makeFirstResponder(view)
            }
            panel.makeKeyAndOrderFront(nil)
        }
    }

    /// The selection changed: previews the new selection if the panel is open.
    func selectionChanged() {
        guard Self.isVisible, let panel = QLPreviewPanel.shared(), panel.dataSource === self else { return }
        refreshItems()
        panel.reloadData()
        panel.currentPreviewItemIndex = 0
    }

    func attach(_ panel: QLPreviewPanel) {
        refreshItems()
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
    }

    func detach(_ panel: QLPreviewPanel) {
        if panel.dataSource === self { panel.dataSource = nil }
        if panel.delegate === self { panel.delegate = nil }
    }

    private func refreshItems() {
        items = model.selectedFiles.compactMap { file in model.url(for: file).map { (file, $0) } }
    }

    // MARK: QLPreviewPanelDataSource

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        items.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        items.indices.contains(index) ? items[index].url as NSURL : nil
    }

    // MARK: QLPreviewPanelDelegate

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        // Arrow keys move the selection in the view; the panel then follows it.
        guard event.type == .keyDown, let view else { return false }
        view.keyDown(with: event)
        return true
    }

    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        guard let url = item as? URL ?? (item as? NSURL) as URL?,
              let file = items.first(where: { $0.url == url })?.file else { return .zero }
        return sourceFrame(file) ?? .zero
    }

    func previewPanel(_ panel: QLPreviewPanel!, transitionImageFor item: (any QLPreviewItem)!,
                                  contentRect: UnsafeMutablePointer<NSRect>!) -> Any! {
        guard let url = item as? URL ?? (item as? NSURL) as URL?,
              let file = items.first(where: { $0.url == url })?.file else { return nil }
        return transitionImage(file)
    }
}

/// Behaviour the grid and the list share: the context menu, dragging out, and opening.
@MainActor
enum ResultsInteraction {
    /// Files can only be copied out, never moved: a drag to the Finder on the same disk
    /// would otherwise move the original, and a drag to the Trash would delete it.
    static let dragOperations: NSDragOperation = [.copy]

    /// A file URL for dragging, or nil when the file can't be reached.
    static func pasteboardWriter(for file: FileItem?, model: ResultsModel) -> (any NSPasteboardWriting)? {
        guard let file, let url = model.url(for: file) else { return nil }
        return url as NSURL
    }

    static func menu(for files: [FileItem], model: ResultsModel, quickLook: @escaping @MainActor () -> Void) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false // each item says whether it applies
        guard !files.isEmpty else { return menu }
        let reachable = files.contains { model.url(for: $0) != nil }
        menu.addItem(ClosureMenuItem(String(localized: "Open"), enabled: reachable) { model.actions.open(files) })
        let quickLookTitle = files.count == 1 ? String(localized: "Quick Look “\(files[0].name)”")
                                              : inflected("Quick Look ^[\(files.count) Item](inflect: true)")
        menu.addItem(ClosureMenuItem(quickLookTitle, enabled: reachable, action: quickLook))
        menu.addItem(ClosureMenuItem(String(localized: "Show in Finder"), enabled: reachable) {
            let urls = model.urls(for: files)
            if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
        })
        let extra = model.actions.extraMenuItems(files)
        if !extra.isEmpty {
            menu.addItem(.separator())
            for item in extra { menu.addItem(menuItem(item)) }
        }
        return menu
    }

    private static func menuItem(_ item: ResultsMenuItem) -> NSMenuItem {
        if item.isSeparator { return .separator() }
        guard let children = item.children else { return ClosureMenuItem(item.title, enabled: item.enabled, action: item.action) }
        let parent = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: item.title)
        submenu.autoenablesItems = false
        for child in children { submenu.addItem(menuItem(child)) }
        parent.submenu = submenu
        return parent
    }

    /// Delete or Forward Delete on the selection: what it means is the host's (`ResultsActions.delete`).
    static func deleteSelection(model: ResultsModel) {
        if !model.actions.delete(model.selection) { NSSound.beep() }
    }
}

/// A menu item that runs a closure. Menus are used on the main thread only.
@MainActor
final class ClosureMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(_ title: String, enabled: Bool, action handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        isEnabled = enabled
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func run() { handler() }
}
