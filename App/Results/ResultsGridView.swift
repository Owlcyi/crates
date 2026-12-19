import AppKit
import CratesCore
@preconcurrency import Quartz
import SwiftUI

/// The grid of results: an `NSCollectionView` with a uniform layout computed arithmetically for the
/// visible rectangle only, and layer-backed cells, so a whole library scrolls smoothly (S0: no
/// dropped frames at 1 M items). Rows come from `ResultsModel` a page at a time; thumbnails from
/// `ThumbnailService`, asynchronously, cancelled when a cell is reused.
struct ResultsGridView: NSViewRepresentable {
    let model: ResultsModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true

        let layout = ResultsGridLayout()
        layout.itemWidth = model.gridItemWidth
        let collectionView = ResultsCollectionView()
        collectionView.collectionViewLayout = layout
        collectionView.backgroundColors = [.clear]
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.allowsEmptySelection = true
        collectionView.register(ResultsGridCell.self, forItemWithIdentifier: ResultsGridCell.identifier)
        collectionView.dataSource = coordinator
        collectionView.delegate = coordinator
        collectionView.prefetchDataSource = coordinator
        collectionView.setDraggingSourceOperationMask(ResultsInteraction.dragOperations, forLocal: false)
        collectionView.setDraggingSourceOperationMask(ResultsInteraction.dragOperations, forLocal: true)
        collectionView.setAccessibilityLabel(String(localized: "Results"))
        collectionView.coordinator = coordinator
        scrollView.documentView = collectionView
        coordinator.attach(collectionView, layout: layout, scrollView: scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.update()
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate, NSCollectionViewPrefetching {
        let model: ResultsModel
        private(set) weak var collectionView: ResultsCollectionView?
        private weak var layout: ResultsGridLayout?
        private var shownGeneration = -1
        private var appliedSelection: Set<Int64> = []
        private(set) var quickLook: ResultsQuickLook?

        init(model: ResultsModel) {
            self.model = model
        }

        func attach(_ collectionView: ResultsCollectionView, layout: ResultsGridLayout, scrollView: NSScrollView) {
            self.collectionView = collectionView
            self.layout = layout
            let quickLook = ResultsQuickLook(model: model, view: collectionView)
            quickLook.sourceFrame = { [weak self] file in self?.screenFrame(of: file) }
            quickLook.transitionImage = { [weak self] file in self?.cell(showing: file)?.currentImage }
            self.quickLook = quickLook
            claimModel()
            update()
        }

        /// Makes this view the one the model reports to (the grid and the list take turns).
        func claimModel() {
            model.rowsDidLoad = { [weak self] range in self?.rowsDidLoad(range) }
            model.scrollRequest = { [weak self] index in self?.scroll(to: index) }
            model.quickLook = { [weak self] in self?.quickLook?.toggle() }
        }

        func detach() {
            if let panel = QLPreviewPanel.sharedPreviewPanelExists() ? QLPreviewPanel.shared() : nil { quickLook?.detach(panel) }
        }

        func update() {
            guard let collectionView, let layout else { return }
            if layout.itemWidth != model.gridItemWidth {
                let anchor = collectionView.indexPathsForVisibleItems().min()
                layout.itemWidth = model.gridItemWidth
                layout.invalidateLayout()
                // Bigger cells need sharper thumbnails; cells that come into view later ask for them anyway.
                for item in collectionView.visibleItems() {
                    (item as? ResultsGridCell)?.refreshThumbnailSize(model: model)
                }
                // update() runs inside SwiftUI's layout pass; scrolling lays the grid out, so it waits a turn.
                if let anchor {
                    DispatchQueue.main.async { [weak collectionView] in
                        collectionView?.scrollToItems(at: [anchor], scrollPosition: .top)
                    }
                }
            }
            if shownGeneration != model.generation {
                shownGeneration = model.generation
                collectionView.reloadData()
                appliedSelection = []
            }
            if appliedSelection != model.selection {
                applySelection()
            }
            if ResultsBenchmark.isEnabled, model.count > 0, let scrollView = collectionView.enclosingScrollView {
                DispatchQueue.main.async { ResultsBenchmark.resultsAppeared(scrollView: scrollView, model: self.model) }
            }
        }

        private func applySelection() {
            guard let collectionView else { return }
            appliedSelection = model.selection
            let paths = Set(model.selectedIndexes.map { IndexPath(item: $0, section: 0) })
            if collectionView.selectionIndexPaths != paths { collectionView.selectionIndexPaths = paths }
            quickLook?.selectionChanged()
        }

        private func rowsDidLoad(_ range: Range<Int>) {
            ResultsBenchmark.count("grid.rowsDidLoad")
            guard let collectionView else { return }
            for path in collectionView.indexPathsForVisibleItems() where range.contains(path.item) {
                (collectionView.item(at: path) as? ResultsGridCell)?.configure(file: model.file(at: path.item), model: model)
            }
        }

        private func scroll(to index: Int) {
            guard let collectionView, index < model.count else { return }
            collectionView.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: .centeredVertically)
        }

        private func cell(showing file: FileItem) -> ResultsGridCell? {
            guard let collectionView, let index = model.ids.firstIndex(of: file.id) else { return nil }
            return collectionView.item(at: IndexPath(item: index, section: 0)) as? ResultsGridCell
        }

        private func screenFrame(of file: FileItem) -> NSRect? {
            guard let cell = cell(showing: file), let window = cell.view.window else { return nil }
            let frame = cell.view.convert(cell.thumbnailFrame, to: nil)
            return window.convertToScreen(frame)
        }

        // MARK: Actions from the collection view

        func openSelection() {
            let files = model.selectedFiles
            if !files.isEmpty { model.actions.open(files) }
        }

        func menu(at indexPath: IndexPath?) -> NSMenu? {
            guard let collectionView else { return nil }
            if let indexPath, !collectionView.selectionIndexPaths.contains(indexPath) {
                collectionView.selectionIndexPaths = [indexPath]
                selectionDidChange()
            }
            let files = model.selectedFiles
            guard !files.isEmpty else { return nil }
            return ResultsInteraction.menu(for: files, model: model) { [weak self] in self?.quickLook?.toggle() }
        }

        func selectionDidChange() {
            guard let collectionView else { return }
            let indexes = IndexSet(collectionView.selectionIndexPaths.map(\.item))
            model.select(indexes: indexes)
            appliedSelection = model.selection
            quickLook?.selectionChanged()
        }

        // MARK: NSCollectionViewDataSource

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            model.count
        }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let cell = collectionView.makeItem(withIdentifier: ResultsGridCell.identifier, for: indexPath) as! ResultsGridCell
            ResultsBenchmark.count("grid.itemForIndex")
            cell.configure(file: model.file(at: indexPath.item), model: model)
            return cell
        }

        // MARK: NSCollectionViewPrefetching

        func collectionView(_ collectionView: NSCollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
            guard let low = indexPaths.map(\.item).min(), let high = indexPaths.map(\.item).max() else { return }
            model.prefetch(low..<(high + 1))
        }

        // MARK: NSCollectionViewDelegate

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
            selectionDidChange()
        }

        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
            selectionDidChange()
        }

        func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent) -> Bool {
            indexPaths.contains { ResultsInteraction.pasteboardWriter(for: file(at: $0.item), model: model) != nil }
        }

        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
            ResultsInteraction.pasteboardWriter(for: file(at: indexPath.item), model: model)
        }

        /// A row for dragging: from the visible pages or the selection's prefetched rows.
        private func file(at index: Int) -> FileItem? {
            guard model.ids.indices.contains(index) else { return nil }
            return model.file(id: model.ids[index])
        }
    }
}

/// Uniform cells in rows; frames are arithmetic, so the cost doesn't grow with the number of items.
/// Spare width is shared between the gaps, so rows always fill the width.
final class ResultsGridLayout: NSCollectionViewLayout {
    var itemWidth: Double = 150
    static let inset: CGFloat = 14
    static let minimumSpacing: CGFloat = 10
    private var columns = 1
    private var spacing: CGFloat = 10
    private var width: CGFloat = 0

    var itemSize: CGSize {
        // A thumbnail box about 4:3 tall of the width, then two lines of name.
        CGSize(width: itemWidth, height: (itemWidth * 0.8).rounded() + 42)
    }

    private var itemCount: Int { collectionView?.numberOfItems(inSection: 0) ?? 0 }

    override func prepare() {
        super.prepare()
        width = collectionView?.enclosingScrollView?.contentSize.width ?? 800
        let available = width - 2 * Self.inset
        columns = max(1, Int((available + Self.minimumSpacing) / (itemSize.width + Self.minimumSpacing)))
        spacing = columns > 1 ? max(Self.minimumSpacing, (available - CGFloat(columns) * itemSize.width) / CGFloat(columns - 1))
                              : Self.minimumSpacing
    }

    override var collectionViewContentSize: NSSize {
        let rows = (itemCount + columns - 1) / columns
        let height = CGFloat(rows) * (itemSize.height + Self.minimumSpacing) - Self.minimumSpacing + 2 * Self.inset
        return NSSize(width: width, height: max(height, collectionView?.enclosingScrollView?.contentSize.height ?? 0))
    }

    private func frame(_ index: Int) -> NSRect {
        let row = index / columns, column = index % columns
        return NSRect(x: Self.inset + CGFloat(column) * (itemSize.width + spacing),
                      y: Self.inset + CGFloat(row) * (itemSize.height + Self.minimumSpacing),
                      width: itemSize.width, height: itemSize.height)
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        let count = itemCount
        guard count > 0 else { return [] }
        let rowHeight = itemSize.height + Self.minimumSpacing
        let firstRow = max(0, Int((rect.minY - Self.inset) / rowHeight))
        let lastRow = max(firstRow, Int((rect.maxY - Self.inset) / rowHeight))
        var result: [NSCollectionViewLayoutAttributes] = []
        for row in firstRow...lastRow {
            for column in 0..<columns {
                let index = row * columns + column
                guard index < count else { return result }
                let attributes = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: index, section: 0))
                attributes.frame = frame(index)
                result.append(attributes)
            }
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        let attributes = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
        attributes.frame = frame(indexPath.item)
        return attributes
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        newBounds.width != width
    }
}

/// The collection view itself: keyboard (Return opens, Space previews), double-click, the context
/// menu, pinch to zoom, and Quick Look panel control.
final class ResultsCollectionView: NSCollectionView {
    weak var coordinator: ResultsGridView.Coordinator?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: coordinator?.openSelection() // Return, Enter
        case 49: coordinator?.quickLook?.toggle() // Space
        case 51, 117: if let model = coordinator?.model { ResultsInteraction.deleteSelection(model: model) } // Delete, Forward Delete
        default: super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.clickCount == 2, indexPathForItem(at: convert(event.locationInWindow, from: nil)) != nil {
            coordinator?.openSelection()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let indexPath = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        guard indexPath != nil || !selectionIndexPaths.isEmpty else { return nil }
        return coordinator?.menu(at: indexPath)
    }

    override func magnify(with event: NSEvent) {
        guard let model = coordinator?.model else { return }
        let width = model.gridItemWidth * (1 + event.magnification)
        model.gridItemWidth = min(max(width, ResultsModel.gridItemWidths.lowerBound), ResultsModel.gridItemWidths.upperBound)
    }

    override func becomeFirstResponder() -> Bool {
        defer { refreshSelectionAppearance() }
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        defer { refreshSelectionAppearance() }
        return super.resignFirstResponder()
    }

    /// The window-key observations this view added. Only these are removed: NSCollectionView observes
    /// its clip view itself, and removing every observation of `self` stops it tiling when scrolled.
    private var windowObservers: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshSelectionAppearance() }
            })
        }
    }


    /// Selected cells are drawn in the accent colour while the grid has focus, grey otherwise.
    var isEmphasized: Bool { window?.isKeyWindow == true && window?.firstResponder === self }

    private func refreshSelectionAppearance() {
        for item in visibleItems() { (item as? ResultsGridCell)?.updateSelection() }
    }

    // MARK: Quick Look panel control (QLPreviewPanelController)

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    // Quick Look calls these on the main thread.
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { coordinator?.quickLook?.attach(panel) }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { coordinator?.quickLook?.detach(panel) }
    }
}

/// One cell: a thumbnail (the file's icon until the thumbnail arrives) and the name below it.
final class ResultsGridCell: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("ResultsGridCell")

    private let cellView = GridCellView()
    private var file: FileItem?
    /// The size of the thumbnail shown or being fetched. Never lowered for the same file: a larger
    /// picture than needed stays sharp, so shrinking the cells asks for nothing.
    private var thumbnailSize: ThumbnailSize?
    private var thumbnailTask: Task<Void, Never>?
    private(set) var currentImage: NSImage?

    override func loadView() {
        view = cellView
    }

    var thumbnailFrame: NSRect { cellView.imageFrame }

    override var isSelected: Bool {
        didSet { updateSelection() }
    }

    override var highlightState: NSCollectionViewItem.HighlightState {
        didSet { updateSelection() }
    }

    func updateSelection() {
        let selected = isSelected || highlightState == .forSelection
        let emphasized = (collectionView as? ResultsCollectionView)?.isEmphasized ?? false
        cellView.setSelected(selected && highlightState != .forDeselection, emphasized: emphasized)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        thumbnailTask?.cancel()
        thumbnailTask = nil
        file = nil
        thumbnailSize = nil
        currentImage = nil
    }

    /// Shows a file, or a blank cell while its row loads.
    func configure(file: FileItem?, model: ResultsModel) {
        updateSelection()
        guard let file else {
            ResultsBenchmark.count("grid.configureBlank")
            cellView.show(name: "", image: nil, isThumbnail: false, status: .ok)
            return
        }
        let scale = view.window?.backingScaleFactor ?? 2
        let size = ThumbnailSize.fitting(pixels: model.gridItemWidth * scale)
        let sameFile = self.file?.id == file.id
        // Already showing it, sharp enough (or asking for that).
        if sameFile, let shown = thumbnailSize, shown.rawValue >= size.rawValue { return }
        ResultsBenchmark.count("grid.configureFile")
        thumbnailTask?.cancel() // a smaller size still on its way is no longer wanted
        self.file = file
        thumbnailSize = size
        if !sameFile {
            let icon = FileIcon.image(for: file)
            currentImage = icon
            cellView.show(name: file.name, image: icon, isThumbnail: false, status: file.status)
            view.setAccessibilityLabel(file.name)
        }
        // Moving to a larger size keeps the current picture until the sharper one arrives.

        let request = ThumbnailRequest(file: file, url: model.url(for: file), sizeClass: size)
        let thumbnails = model.thumbnails
        if let cached = thumbnails.cachedImage(for: request) {
            setThumbnail(cached, for: file)
            return
        }
        thumbnailTask = Task { [weak self] in
            guard let image = try? await thumbnails.image(for: request), !Task.isCancelled else { return }
            self?.setThumbnail(image, for: file)
        }
    }

    /// The cells were resized: asks for a larger thumbnail if the current one would look blurry.
    func refreshThumbnailSize(model: ResultsModel) {
        if let file { configure(file: file, model: model) }
    }

    private func setThumbnail(_ image: CGImage, for file: FileItem) {
        guard self.file?.id == file.id else { return }
        let nsImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        currentImage = nsImage
        cellView.show(name: file.name, image: nsImage, isThumbnail: true, status: file.status)
    }
}

/// The cell's drawing: layers for the picture, a text field for the name.
final class GridCellView: NSView {
    private let selectionLayer = CALayer()
    private let imageLayer = CALayer()
    private let badge = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private let labelBackground = NSView()
    private var image: NSImage?
    private var isThumbnail = false
    private var status = FileItem.Status.ok
    private var isSelected = false
    private var isEmphasized = false
    private(set) var imageFrame = NSRect.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        selectionLayer.cornerRadius = 8
        layer?.addSublayer(selectionLayer)
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull()]
        selectionLayer.actions = imageLayer.actions
        layer?.addSublayer(imageLayer)
        labelBackground.wantsLayer = true
        labelBackground.layer?.cornerRadius = 4
        addSubview(labelBackground)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize + 1)
        label.alignment = .center
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingMiddle
        label.isSelectable = false
        addSubview(label)
        badge.imageScaling = .scaleProportionallyUpOrDown
        addSubview(badge)
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    func show(name: String, image: NSImage?, isThumbnail: Bool, status: FileItem.Status) {
        label.stringValue = name
        self.image = image
        self.isThumbnail = isThumbnail
        self.status = status
        imageLayer.contents = image
        imageLayer.opacity = status == .ok ? 1 : 0.45
        if status == .ok {
            badge.image = nil
        } else {
            let symbol = status == .offline ? "bolt.horizontal.circle.fill" : "questionmark.circle.fill"
            badge.image = NSImage(systemSymbolName: symbol, accessibilityDescription: status == .offline ? "Offline" : "Missing")
            badge.contentTintColor = status == .offline ? .systemOrange : .systemRed
        }
        needsLayout = true
    }

    func setSelected(_ selected: Bool, emphasized: Bool) {
        isSelected = selected
        isEmphasized = emphasized
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            selectionLayer.backgroundColor = isSelected ? NSColor.quaternaryLabelColor.cgColor : nil
            labelBackground.layer?.backgroundColor = isSelected
                ? (isEmphasized ? NSColor.selectedContentBackgroundColor : NSColor.unemphasizedSelectedContentBackgroundColor).cgColor
                : nil
            imageLayer.borderColor = NSColor.separatorColor.cgColor
        }
        label.textColor = isSelected && isEmphasized ? .alternateSelectedControlTextColor : .labelColor
    }

    override func layout() {
        super.layout()
        let box = NSRect(x: 0, y: 0, width: bounds.width, height: (bounds.width * 0.8).rounded())
        selectionLayer.frame = box
        let inner = box.insetBy(dx: 8, dy: 8)
        // The picture's own rectangle inside the box, so the border hugs it.
        var fitted = inner
        if let size = image?.size, size.width > 0, size.height > 0 {
            let scale = isThumbnail ? min(inner.width / size.width, inner.height / size.height)
                                    : min(inner.width, inner.height) / max(size.width, size.height)
            let width = (size.width * scale).rounded(), height = (size.height * scale).rounded()
            fitted = NSRect(x: inner.midX - width / 2, y: inner.midY - height / 2, width: width, height: height)
        }
        imageLayer.frame = fitted
        imageLayer.borderWidth = isThumbnail ? 0.5 : 0
        imageLayer.cornerRadius = isThumbnail ? 3 : 0
        imageLayer.masksToBounds = isThumbnail
        imageFrame = fitted
        badge.frame = NSRect(x: fitted.maxX - 14, y: fitted.maxY - 14, width: 18, height: 18)

        let labelWidth = bounds.width - 6
        let fits = label.sizeThatFits(NSSize(width: labelWidth, height: 40))
        let textWidth = min(labelWidth, ceil(fits.width)), textHeight = min(36, ceil(fits.height))
        label.frame = NSRect(x: (bounds.width - textWidth) / 2, y: box.maxY + 3, width: textWidth, height: textHeight)
        labelBackground.frame = label.frame.insetBy(dx: -4, dy: -1)
    }
}
