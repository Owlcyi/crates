import AppKit
import CratesCore
@preconcurrency import Quartz
import SwiftUI

/// The list of results: a view-based `NSTableView` over the same `ResultsModel` as the grid. Rows
/// are created only for what is visible and filled a page at a time; clicking a column header
/// re-orders the results in the database (the whole result set, not just what is loaded).
struct ResultsListView: NSViewRepresentable {
    let model: ResultsModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let tableView = ResultsTableView()
        tableView.style = .inset
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.rowHeight = 24
        tableView.intercellSpacing = NSSize(width: 6, height: 0)
        for column in Column.allCases {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title
            tableColumn.minWidth = column.minWidth
            tableColumn.width = column.width
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.sortField.rawValue, ascending: column.ascendingFirst)
            if column == .size { tableColumn.headerCell.alignment = .right }
            tableView.addTableColumn(tableColumn)
        }
        tableView.autosaveName = "CratesResultsList"
        tableView.autosaveTableColumns = true
        tableView.dataSource = coordinator
        tableView.delegate = coordinator
        tableView.target = coordinator
        tableView.doubleAction = #selector(Coordinator.doubleClicked)
        tableView.setDraggingSourceOperationMask(ResultsInteraction.dragOperations, forLocal: false)
        tableView.setDraggingSourceOperationMask(ResultsInteraction.dragOperations, forLocal: true)
        tableView.setAccessibilityLabel(String(localized: "Results"))
        tableView.coordinator = coordinator

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(coordinator, selector: #selector(Coordinator.didScroll),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        coordinator.attach(tableView)
        if ResultsBenchmark.isEnabled { DispatchQueue.main.async { ResultsBenchmark.listAppeared(scrollView: scrollView) } }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.update()
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
        coordinator.detach()
    }

    enum Column: String, CaseIterable {
        case name, modified, size, kind, added

        var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }

        var title: String {
            switch self {
            case .name: String(localized: "Name")
            case .modified: String(localized: "Date Modified")
            case .size: String(localized: "Size")
            case .kind: String(localized: "Kind")
            case .added: String(localized: "Date Added")
            }
        }

        var sortField: ResultSort.Field {
            switch self {
            case .name: .name
            case .modified: .dateModified
            case .size: .size
            case .kind: .kind
            case .added: .dateAdded
            }
        }

        /// Names and kinds start A to Z; dates and sizes start with the newest and largest.
        var ascendingFirst: Bool { self == .name || self == .kind }

        var width: CGFloat {
            switch self {
            case .name: 320
            case .modified, .added: 170
            case .size: 80
            case .kind: 120
            }
        }

        var minWidth: CGFloat { self == .name ? 160 : 60 }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let model: ResultsModel
        private(set) weak var tableView: ResultsTableView?
        private var shownGeneration = -1
        private var appliedSelection: Set<Int64> = []
        private var isApplyingSelection = false
        private(set) var quickLook: ResultsQuickLook?
        private static let dateFormat = Date.FormatStyle(date: .abbreviated, time: .shortened)

        init(model: ResultsModel) {
            self.model = model
        }

        func attach(_ tableView: ResultsTableView) {
            self.tableView = tableView
            let quickLook = ResultsQuickLook(model: model, view: tableView)
            quickLook.sourceFrame = { [weak self] file in self?.screenFrame(of: file) }
            quickLook.transitionImage = { file in FileIcon.image(for: file) }
            self.quickLook = quickLook
            model.rowsDidLoad = { [weak self] range in self?.rowsDidLoad(range) }
            model.scrollRequest = { [weak self] index in self?.tableView?.scrollRowToVisible(index) }
            model.quickLook = { [weak self] in self?.quickLook?.toggle() }
            update()
        }

        func detach() {
            if QLPreviewPanel.sharedPreviewPanelExists() { quickLook?.detach(QLPreviewPanel.shared()) }
        }

        func update() {
            guard let tableView else { return }
            if shownGeneration != model.generation {
                shownGeneration = model.generation
                tableView.reloadData()
                appliedSelection = []
            }
            if let sort = model.query?.sort {
                let descriptor = NSSortDescriptor(key: sort.field.rawValue, ascending: sort.ascending)
                if tableView.sortDescriptors.first != descriptor { tableView.sortDescriptors = [descriptor] }
            }
            if appliedSelection != model.selection {
                appliedSelection = model.selection
                let indexes = model.selectedIndexes
                if tableView.selectedRowIndexes != indexes {
                    isApplyingSelection = true
                    tableView.selectRowIndexes(indexes, byExtendingSelection: false)
                    isApplyingSelection = false
                }
                quickLook?.selectionChanged()
            }
        }

        private func rowsDidLoad(_ range: Range<Int>) {
            guard let tableView else { return }
            let visible = tableView.rows(in: tableView.visibleRect)
            // Only the loaded rows that are on screen; a prefetched page may lie wholly outside it.
            let lower = max(range.lowerBound, visible.location)
            let upper = min(range.upperBound, visible.location + visible.length)
            guard lower < upper else { return }
            let rows = IndexSet(integersIn: lower..<upper)
            tableView.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integersIn: 0..<tableView.numberOfColumns))
        }

        @objc func didScroll() {
            guard let tableView else { return }
            let visible = tableView.rows(in: tableView.visibleRect)
            // The rows on screen plus a page either side.
            model.prefetch((visible.location - ResultsModel.pageSize)..<(visible.location + visible.length + ResultsModel.pageSize))
        }

        private func screenFrame(of file: FileItem) -> NSRect? {
            guard let tableView, let window = tableView.window, let row = model.ids.firstIndex(of: file.id) else { return nil }
            let rect = tableView.frameOfCell(atColumn: 0, row: row)
            let icon = NSRect(x: rect.minX + 2, y: rect.minY + 2, width: rect.height - 4, height: rect.height - 4)
            return window.convertToScreen(tableView.convert(icon, to: nil))
        }

        @objc func doubleClicked() {
            guard let tableView, tableView.clickedRow >= 0 else { return }
            openSelection()
        }

        func openSelection() {
            let files = model.selectedFiles
            if !files.isEmpty { model.actions.open(files) }
        }

        func menu(forRow row: Int) -> NSMenu? {
            guard let tableView else { return nil }
            if row >= 0, !tableView.selectedRowIndexes.contains(row) {
                tableView.selectRowIndexes([row], byExtendingSelection: false)
            }
            let files = model.selectedFiles
            guard !files.isEmpty else { return nil }
            return ResultsInteraction.menu(for: files, model: model) { [weak self] in self?.quickLook?.toggle() }
        }

        // MARK: NSTableViewDataSource

        func numberOfRows(in tableView: NSTableView) -> Int { model.count }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
                  let field = ResultSort.Field(rawValue: key) else { return }
            model.sort(by: ResultSort(field, ascending: descriptor.ascending))
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard model.ids.indices.contains(row) else { return nil }
            return ResultsInteraction.pasteboardWriter(for: model.file(id: model.ids[row]), model: model)
        }

        // MARK: NSTableViewDelegate

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue) else { return nil }
            let file = model.file(at: row)
            if column == .name { ResultsBenchmark.count(file == nil ? "list.rowBlank" : "list.rowFile") }
            if column == .name {
                let cell = tableView.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? NameCellView ?? NameCellView()
                cell.identifier = tableColumn.identifier
                cell.show(file, model: model)
                return cell
            }
            let cell = tableView.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? TextCellView ?? TextCellView()
            cell.identifier = tableColumn.identifier
            cell.alignment = column == .size ? .right : .left
            cell.show(text(for: column, file), dimmed: file?.status != .ok)
            return cell
        }

        private func text(for column: Column, _ file: FileItem?) -> String {
            guard let file else { return "" }
            return switch column {
            case .name: file.name
            case .modified: file.modified?.formatted(Self.dateFormat) ?? "--"
            case .added: file.added.formatted(Self.dateFormat)
            case .size: file.size?.fileSize ?? "--"
            case .kind: file.kind.singularName
            }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let tableView, !isApplyingSelection else { return }
            model.select(indexes: tableView.selectedRowIndexes)
            appliedSelection = model.selection
            quickLook?.selectionChanged()
        }
    }
}

/// The table itself: Return opens, Space previews, the context menu, and Quick Look panel control.
final class ResultsTableView: NSTableView {
    weak var coordinator: ResultsListView.Coordinator?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: coordinator?.openSelection()
        case 49: coordinator?.quickLook?.toggle()
        case 51, 117: if let model = coordinator?.model { ResultsInteraction.deleteSelection(model: model) } // Delete, Forward Delete
        default: super.keyDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        coordinator?.menu(forRow: row(at: convert(event.locationInWindow, from: nil)))
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    // Quick Look calls these on the main thread.
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { coordinator?.quickLook?.attach(panel) }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { coordinator?.quickLook?.detach(panel) }
    }
}

/// The Name column: the file's icon (or its thumbnail, if one is already in memory), its name,
/// and a mark for a missing or offline file.
private final class NameCellView: NSTableCellView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let badge = NSImageView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.imageScaling = .scaleProportionallyUpOrDown
        label.lineBreakMode = .byTruncatingMiddle
        label.cell?.truncatesLastVisibleLine = true
        for view in [icon, label, badge] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        imageView = icon
        textField = label
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 4),
            badge.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 14),
            badge.heightAnchor.constraint(equalToConstant: 14),
        ])
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ file: FileItem?, model: ResultsModel) {
        guard let file else {
            icon.image = nil
            label.stringValue = ""
            badge.image = nil
            return
        }
        let request = ThumbnailRequest(file: file, url: nil, sizeClass: .fitting(pixels: model.gridItemWidth * 2))
        icon.image = model.thumbnails.cachedImage(for: request).map { NSImage(cgImage: $0, size: .zero) } ?? FileIcon.image(for: file)
        icon.alphaValue = file.status == .ok ? 1 : 0.45
        label.stringValue = file.name
        label.textColor = file.status == .ok ? .labelColor : .secondaryLabelColor
        if file.status == .ok {
            badge.image = nil
        } else {
            badge.image = NSImage(systemSymbolName: file.status == .offline ? "bolt.horizontal.circle" : "questionmark.circle",
                                  accessibilityDescription: file.status == .offline ? "Offline" : "Missing")
            badge.contentTintColor = file.status == .offline ? .systemOrange : .systemRed
        }
    }
}

/// A plain text column.
private final class TextCellView: NSTableCellView {
    private let label = NSTextField(labelWithString: "")

    var alignment: NSTextAlignment {
        get { label.alignment }
        set { label.alignment = newValue }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ text: String, dimmed: Bool) {
        label.stringValue = text
        label.textColor = dimmed ? .tertiaryLabelColor : .secondaryLabelColor
    }
}
