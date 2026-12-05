import AppKit
import BasilCore
import BasilUsage

/// One row of a Disk Usage list: what it shows, what VoiceOver reads, what it is about, and its
/// children (made when it is first expanded).
@MainActor
final class UsageRow: NSObject {
    enum Payload {
        case none
        case node(Int32)
        case suggestion(UsageSuggestion)
        case category(StorageCategory)
        case snapshot(LocalSnapshot)
        case duplicates(DuplicateGroup)
        case change(UsageChange)
        case kind(FileKind)
        case fileType(FileKind, String)
        case more(Int32)
    }

    let id: String
    var payload: Payload
    /// Name, size, share (0...1, nil: no bar), details.
    var name = ""
    var size = ""
    var share: Double?
    var details = ""
    /// The sentence VoiceOver reads (selection and expansion are added by the list).
    var spoken = ""
    /// Shown in bold: group headings.
    var isHeading = false
    /// Children made on first expansion; nil when the row has none.
    var makeChildren: (() -> [UsageRow])?
    var loadedChildren: [UsageRow]?
    /// Fill of the share bar (kind colour); the progress colour when nil.
    var barColor: NSColor?

    init(id: String, payload: Payload = .none) {
        self.id = id
        self.payload = payload
    }

    var isExpandable: Bool { makeChildren != nil }

    var children: [UsageRow] {
        if let loadedChildren { return loadedChildren }
        let made = makeChildren?() ?? []
        loadedChildren = made
        return made
    }

    var node: Int32? {
        switch payload {
        case .node(let index): index
        case .change(let change): change.index
        default: nil
        }
    }
}

/// The outline of a Disk Usage list. Each row reads as one sentence; Right and Left expand and
/// collapse like any outline.
final class UsageOutlineView: NSOutlineView {
    var onKey: ((KeyChord) -> Bool)?

    override func keyDown(with event: NSEvent) {
        if let chord = KeyChord(event: event), onKey?(chord) == true { return }
        super.keyDown(with: event)
    }

    override var accessibilityFocusedUIElement: Any? {
        guard selectedRow >= 0, let cell = view(atColumn: 0, row: selectedRow, makeIfNecessary: false) else { return self }
        return cell
    }

    override func selectRowIndexes(_ indexes: IndexSet, byExtendingSelection extend: Bool) {
        super.selectRowIndexes(indexes, byExtendingSelection: extend)
        announceCursor()
    }

    /// Moves VoiceOver to the cursor row (it reads the row's sentence).
    func announceCursor() {
        guard window?.firstResponder === self, selectedRow >= 0,
              let cell = view(atColumn: 0, row: selectedRow, makeIfNecessary: true) else { return }
        NSAccessibility.post(element: cell, notification: .focusedUIElementChanged)
    }
}

/// A Disk Usage list: rows with a name, a share bar, a size and details.
@MainActor
final class UsageList: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    let outline = UsageOutlineView()
    let scroll = NSScrollView()
    private(set) var rows: [UsageRow] = []
    /// What the list reads in front of a selected row's sentence, and the selection itself.
    var isMarked: (UsageRow) -> Bool = { _ in false }
    var onActivate: ((UsageRow) -> Void)?
    var onCursor: ((UsageRow?) -> Void)?
    /// Rows by id, so a refresh keeps the same objects (and their expansion).
    private var cache: [String: UsageRow] = [:]

    init(label: String, identifier: String) {
        super.init()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Items"))
        column.title = label
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.style = .plain
        outline.rowHeight = Theme.rowHeight + 3
        outline.intercellSpacing = NSSize(width: 0, height: 0)
        outline.indentationPerLevel = 14
        outline.autoresizesOutlineColumn = false
        outline.setAccessibilityLabel(label)
        outline.setAccessibilityIdentifier(identifier)
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked)
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
    }

    /// A row object for `id`: the cached one (so the outline keeps its expansion) or a new one.
    func row(_ id: String, _ payload: UsageRow.Payload = .none) -> UsageRow {
        if let cached = cache[id] {
            cached.payload = payload
            cached.loadedChildren = nil
            cached.makeChildren = nil
            cached.barColor = nil
            cached.share = nil
            cached.isHeading = false
            return cached
        }
        let made = UsageRow(id: id, payload: payload)
        cache[id] = made
        return made
    }

    /// Shows new rows, keeping the cursor on the same row (by id) where it still exists.
    func show(_ rows: [UsageRow], keepCursor: Bool = true) {
        let cursor = keepCursor ? selected?.id : nil
        let wasFocused = outline.window?.firstResponder === outline
        self.rows = rows
        outline.reloadData()
        // Expanded rows keep their state, but their children were made again.
        if let cursor, let row = findLoaded(cursor) {
            let index = outline.row(forItem: row)
            if index >= 0 {
                outline.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                outline.scrollRowToVisible(index)
            }
        } else if !rows.isEmpty, wasFocused || outline.selectedRow < 0 {
            outline.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        onCursor?(selected)
    }

    func forgetCache() { cache = [:] }

    private func findLoaded(_ id: String) -> UsageRow? {
        var pending = rows
        while let row = pending.popLast() {
            if row.id == id { return row }
            if let children = row.loadedChildren { pending += children }
        }
        return nil
    }

    var selected: UsageRow? { outline.item(atRow: outline.selectedRow) as? UsageRow }

    /// Puts the cursor on the row with `id` among the shown rows, expanding nothing.
    func select(id: String) {
        guard let row = findLoaded(id) else { return }
        let index = outline.row(forItem: row)
        guard index >= 0 else { return }
        outline.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        outline.scrollRowToVisible(index)
    }

    /// Expands the rows leading to `path` (row ids from the top) and puts the cursor on the last.
    func reveal(_ path: [String]) {
        var level = rows
        var target: UsageRow?
        for id in path {
            guard let row = level.first(where: { $0.id == id }) else { break }
            target = row
            if id != path.last {
                outline.expandItem(row)
                level = row.children
            }
        }
        guard let target else { return }
        let index = outline.row(forItem: target)
        guard index >= 0 else { return }
        outline.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        outline.scrollRowToVisible(index)
    }

    /// Redraws the rows (selection changed) without making them again.
    func redisplay() {
        let visible = outline.rows(in: outline.visibleRect)
        guard visible.length > 0 else { return }
        outline.reloadData(forRowIndexes: IndexSet(integersIn: visible.location..<(visible.location + visible.length)),
                           columnIndexes: IndexSet(integer: 0))
        if outline.selectedRow >= 0 {
            outline.reloadData(forRowIndexes: IndexSet(integer: outline.selectedRow), columnIndexes: IndexSet(integer: 0))
        }
    }

    @objc private func doubleClicked() {
        guard let row = outline.item(atRow: outline.clickedRow) as? UsageRow else { return }
        onActivate?(row)
    }

    // MARK: Data source and delegate

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let row = item as? UsageRow else { return rows.count }
        return row.children.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let row = item as? UsageRow else { return rows[index] }
        return row.children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? UsageRow)?.isExpandable ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let row = item as? UsageRow else { return nil }
        let id = NSUserInterfaceItemIdentifier("usageRow")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? UsageRowCell ?? UsageRowCell(identifier: id)
        var sentence = row.spoken
        if isMarked(row) { sentence = Self.insertSelected(into: sentence) }
        if row.isExpandable { sentence += outlineView.isItemExpanded(row) ? ", expanded" : ", collapsed" }
        cell.show(row, marked: isMarked(row), spoken: sentence)
        return cell
    }

    /// "song.mp3, selected, 1.5 MB" like the panes: "selected" right after the name.
    static func insertSelected(into sentence: String) -> String {
        guard let comma = sentence.firstIndex(of: ",") else { return sentence + ", selected" }
        return sentence[..<comma] + ", selected" + sentence[comma...]
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { UsageRowBackground() }

    func outlineViewSelectionDidChange(_ notification: Notification) { onCursor?(selected) }

    func outlineViewItemDidExpand(_ notification: Notification) { refreshDisclosure(notification) }
    func outlineViewItemDidCollapse(_ notification: Notification) { refreshDisclosure(notification) }

    private func refreshDisclosure(_ notification: Notification) {
        guard let row = notification.userInfo?["NSObject"] as? UsageRow else { return }
        let index = outline.row(forItem: row)
        guard index >= 0 else { return }
        outline.reloadData(forRowIndexes: IndexSet(integer: index), columnIndexes: IndexSet(integer: 0))
        if index == outline.selectedRow { outline.announceCursor() }
    }
}

/// A Disk Usage row: name, size, details and share bar side by side, read as one sentence.
final class UsageRowCell: NSTableCellView {
    private let nameLabel = NSTextField(labelWithString: "")
    private let bar = ShareBar()
    private let sizeLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private var spoken = ""
    private var marked = false

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        for label in [nameLabel, sizeLabel, detailLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.setAccessibilityElement(false)
            label.cell?.setAccessibilityElement(false)
            label.textColor = Theme.text
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        nameLabel.font = Theme.listFont
        nameLabel.lineBreakMode = .byTruncatingMiddle
        sizeLabel.font = Theme.listDigitsFont
        sizeLabel.alignment = .right
        detailLabel.font = Theme.listFont
        bar.setAccessibilityElement(false)
        // The bar goes last and stays out of the accessibility frame (see `accessibilityFrame`).
        let stack = NSStackView(views: [nameLabel, sizeLabel, detailLabel, bar])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            bar.widthAnchor.constraint(equalToConstant: 70),
            bar.heightAnchor.constraint(equalToConstant: 10),
            sizeLabel.widthAnchor.constraint(equalToConstant: 86),
            detailLabel.widthAnchor.constraint(equalTo: nameLabel.widthAnchor, multiplier: 0.9),
        ])
        nameLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        detailLabel.setContentHuggingPriority(.init(1), for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ row: UsageRow, marked: Bool, spoken: String) {
        nameLabel.stringValue = row.name
        nameLabel.font = row.isHeading ? Theme.listBoldFont : Theme.listFont
        sizeLabel.stringValue = row.size
        detailLabel.stringValue = row.details
        bar.share = row.share
        bar.fill = row.barColor ?? Theme.progressFill
        bar.needsDisplay = true
        self.marked = marked
        self.spoken = spoken
        applyColors()
    }

    private func applyColors() {
        let emphasized = backgroundStyle == .emphasized
        for label in [nameLabel, sizeLabel, detailLabel] {
            label.textColor = emphasized ? (marked ? Theme.cursorSelectedText : Theme.cursorText) : marked ? Theme.selectedText : Theme.text
        }
        bar.outline = emphasized ? Theme.cursorText : Theme.progressOutline
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { spoken }
    override func accessibilityValue() -> Any? { spoken }
    /// The text part of the row, without the share bar: the accessibility audit takes every
    /// pixel in the frame for text, and the bar's kind colours failed its contrast check.
    override func accessibilityFrame() -> NSRect {
        let barStart = convert(bar.frame, from: bar.superview).minX
        let text = NSRect(x: bounds.minX, y: bounds.minY, width: max(1, min(bounds.width, barStart - 4)), height: bounds.height)
        return NSAccessibility.screenRect(fromView: self, rect: text)
    }
}

/// The share of the whole a row takes, as a small bar (the text says the same in words).
final class ShareBar: NSView {
    var share: Double?
    var fill: NSColor = Theme.progressFill
    var outline: NSColor = Theme.progressOutline

    override func draw(_ dirtyRect: NSRect) {
        guard let share else { return }
        let frame = bounds.insetBy(dx: 0.5, dy: 0.5)
        outline.setStroke()
        let border = NSBezierPath(rect: frame)
        border.lineWidth = 1
        border.stroke()
        let width = max(0, min(1, share)) * (frame.width - 2)
        guard width > 0 else { return }
        fill.setFill()
        NSRect(x: frame.minX + 1, y: frame.minY + 1, width: max(1, width), height: frame.height - 2).fill()
    }
}

/// Rows on the pane background; the cursor row in the theme's cursor colour (the system's
/// selection colour, white on the accent colour, is under 4.5 to 1).
final class UsageRowBackground: NSTableRowView {
    override func drawBackground(in dirtyRect: NSRect) {
        Theme.paneBackground.setFill()
        bounds.fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        if isEmphasized {
            Theme.cursorBackground.setFill()
            bounds.fill()
        } else {
            // Like the other pane's cursor: an outline on the normal background.
            Theme.paneBackground.setFill()
            bounds.fill()
            Theme.inactiveCursor.setStroke()
            let outline = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
            outline.lineWidth = 2
            outline.stroke()
        }
    }
}
