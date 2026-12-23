import AppKit
import BasilCore
import BasilIntegrations
import Quartz

@MainActor
protocol PaneTableViewKeyDelegate: AnyObject {
    /// Return true if the chord ran a command.
    func paneTable(_ table: PaneTableView, perform chord: KeyChord) -> Bool
    func paneTable(_ table: PaneTableView, typeAhead text: String)
    func paneTableDidBecomeFirstResponder(_ table: PaneTableView)
    /// The context menu for the cursor item.
    func paneTableMenu(_ table: PaneTableView) -> NSMenu?
    /// What VoiceOver reads for one cell (table column index); "" means the cell is not exposed.
    func paneTable(_ table: PaneTableView, spokenTextForRow row: Int, column: Int) -> String
    /// What a row shows (the item's path), so a reload keeps the elements of rows that still
    /// show the same item.
    func paneTable(_ table: PaneTableView, identityOfRow row: Int) -> AnyHashable?
}

/// The file list. Routes key presses to the command registry first, then to
/// type-ahead (plain printable characters jump to matching names), then to NSTableView.
final class PaneTableView: NSTableView {
    weak var keyDelegate: PaneTableViewKeyDelegate?
    /// F3: the Quick Look panel finds its controller through the responder chain, starting here.
    weak var quickLook: QuickLookController?

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { quickLook != nil }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { quickLook?.begin(panel) }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { quickLook?.end(panel) }
    /// Drawn with the full cursor colour only in the active pane.
    var isActivePane = false {
        didSet { if oldValue != isActivePane { needsDisplay = true; refreshVisibleRows() } }
    }

    private var typeAheadBuffer = ""
    private var lastTypeAhead = Date.distantPast

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            rowHasFocus = false
            spokenMessage = nil
            keyDelegate?.paneTableDidBecomeFirstResponder(self)
        }
        return ok
    }

    /// Command-key chords bound in the CommandRegistry win over menu items, including the ones
    /// AppKit adds by itself (the standard Window menu's Minimize takes Cmd+M, which is Multi-Rename).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Ctrl chords too: AppKit takes Ctrl+Tab for moving between controls before keyDown sees it.
        if window?.firstResponder === self, event.type == .keyDown,
           !event.modifierFlags.isDisjoint(with: [.command, .control]),
           let chord = KeyChord(event: event), keyDelegate?.paneTable(self, perform: chord) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        releaseAllFocusHolds()
        if let chord = KeyChord(event: event), keyDelegate?.paneTable(self, perform: chord) == true { return }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.isDisjoint(with: [.command, .control, .option]),
           let chars = event.characters, let scalar = chars.unicodeScalars.first,
           chars.count == 1, !CharacterSet.controlCharacters.contains(scalar),
           scalar.value < 0xF700 || scalar.value > 0xF8FF, chars != " " {
            let now = Date()
            if now.timeIntervalSince(lastTypeAhead) > 1.0 { typeAheadBuffer = "" }
            lastTypeAhead = now
            typeAheadBuffer += chars
            keyDelegate?.paneTable(self, typeAhead: typeAheadBuffer)
            return
        }
        super.keyDown(with: event)
    }

    // MARK: Context menu

    /// Right click: the cursor moves to the clicked row first (unless it is one of the selected
    /// items), like TC.
    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0, row != selectedRow { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        window?.makeFirstResponder(self)
        return keyDelegate?.paneTableMenu(self)
    }

    /// Shift+F10 and VO+Shift+M: the menu opens at the cursor row.
    func showContextMenuAtCursor() {
        guard let menu = keyDelegate?.paneTableMenu(self) else { return }
        let point: NSPoint
        if selectedRow >= 0 {
            let rect = rect(ofRow: selectedRow)
            point = NSPoint(x: rect.minX + 24, y: rect.maxY)
        } else {
            point = NSPoint(x: visibleRect.minX + 24, y: visibleRect.minY + 24)
        }
        menu.popUp(positioning: nil, at: point, in: self)
    }

    override func accessibilityPerformShowMenu() -> Bool {
        showContextMenuAtCursor()
        return true
    }

    // MARK: Accessibility
    //
    // NSTableView exposes one AXCell per column in every row. A cell with no text (a folder's empty
    // extension) makes VoiceOver say its position instead ("column 2, row 1"). Basil exposes its own
    // rows and cells instead, built from the model, and leaves out cells with nothing to say.
    // Only the visible rows and the cursor row are exposed, so 100k-row folders cost nothing here.

    private var rowElements: [Int: PaneRowElement] = [:]

    override func reloadData() {
        // Rows that still show the same item keep their element (a refresh, new columns), so
        // VoiceOver is not sent to the same row again and does not read it twice. The others are
        // detached: VoiceOver may still hold them, and they must no longer move the cursor.
        for (row, element) in rowElements {
            if row < numberOfRowsFromSource, element.identity != nil,
               keyDelegate?.paneTable(self, identityOfRow: row) == element.identity {
                element.forgetCells()
            } else {
                element.table = nil
                rowElements[row] = nil
            }
        }
        super.reloadData()
    }

    private var numberOfRowsFromSource: Int { dataSource?.numberOfRows?(in: self) ?? 0 }

    /// After the rows were replaced: VoiceOver gets the cursor row's element when it is a new one,
    /// also when the cursor stayed at the same index (no selection change is posted then).
    func rowsReplaced() {
        guard rowHasFocus else { return }
        postCursorFocus()
    }

    /// Selection changes inside `body` (AppKit moving the cursor during a reload, putting it back)
    /// are not announced; afterwards the cursor row is, once. With `force` it is posted even when
    /// its element did not change (after new columns VoiceOver is left on a cell otherwise).
    func withoutFocusAnnouncements(force: Bool = false, _ body: () -> Void) {
        holdFocusAnnouncements()
        body()
        releaseFocusAnnouncements(force: force)
    }

    /// Holds back announcing the cursor row until the matching release (holds nest): a folder
    /// change waits for the Git column, so VoiceOver reads the row once with it.
    func holdFocusAnnouncements() {
        if focusHolds == 0 { swallowedFocusPost = false; forceFocusPost = false }
        focusHolds += 1
    }

    func releaseFocusAnnouncements(force: Bool = false) {
        guard focusHolds > 0 else { return }
        focusHolds -= 1
        if force { forceFocusPost = true }
        guard focusHolds == 0 else { return }
        // A cursor move that was held back hands focus to the row, as it would have on its own.
        if swallowedFocusPost || (forceFocusPost && rowHasFocus) {
            postCursorFocus(force: forceFocusPost)
        } else {
            rowsReplaced()
        }
    }

    var isHoldingFocusAnnouncements: Bool { focusHolds > 0 }

    /// A key press ends every hold at once, so moving the cursor is never silent.
    private func releaseAllFocusHolds() {
        guard focusHolds > 0 else { return }
        focusHolds = 1
        releaseFocusAnnouncements()
    }

    func rowElement(_ row: Int) -> PaneRowElement {
        if let element = rowElements[row] { return element }
        if rowElements.count > 500 {
            // The cursor row keeps its element: a new one would be posted to VoiceOver again.
            let cursor = selectedRow >= 0 ? rowElements[selectedRow] : nil
            rowElements.removeAll()
            if let cursor { rowElements[cursor.row] = cursor }
        }
        let element = PaneRowElement(table: self, row: row)
        element.identity = keyDelegate?.paneTable(self, identityOfRow: row)
        rowElements[row] = element
        return element
    }

    private var exposedRows: [PaneRowElement] {
        var indexes = IndexSet()
        let visible = rows(in: visibleRect)
        if visible.length > 0 { indexes.insert(integersIn: visible.location..<(visible.location + visible.length)) }
        if selectedRow >= 0 { indexes.insert(selectedRow) }
        return indexes.filter { $0 < numberOfRows }.map(rowElement)
    }

    // Keeps AppKit's other children (columns, header) so parents and children stay consistent.
    // They are taken from the table itself, not from super: AppKit's own children include a proxy
    // for every row, which cost about 1 ms per call at 2,600 rows, and VoiceOver asks for the
    // children for almost every attribute it reads, so each cursor move in a big folder waited
    // hundreds of milliseconds (and VoiceOver read the row a second time once it caught up).
    override func accessibilityChildren() -> [Any]? {
        var others: [Any] = tableColumns.filter { !$0.isHidden }
        if let headerView { others.append(headerView) }
        return exposedRows + others
    }
    // VoiceOver also asks through the array calls (a count, then one child at a time). AppKit
    // answers those from its own proxies, one per row: 2,500 children in a 2,500-item folder,
    // which VoiceOver fetched one by one on every cursor move. That took about 0.6 s, so the
    // row was read once from the selection change and again 0.6 s later from the focus change.
    // The answers come from the same elements as the attributes above (AppKit does not mark
    // these main-actor isolated; accessibility calls them on the main thread).
    override func accessibilityArrayAttributeCount(_ attribute: NSAccessibility.Attribute) -> Int {
        let count: Int? = MainActor.assumeIsolated {
            attribute == .rows ? numberOfRows : ownArray(attribute)?.count
        }
        return count ?? super.accessibilityArrayAttributeCount(attribute)
    }

    override func accessibilityArrayAttributeValues(_ attribute: NSAccessibility.Attribute, index: Int,
                                                    maxCount: Int) -> [Any] {
        nonisolated(unsafe) var values: [Any]?
        MainActor.assumeIsolated {
            if attribute == .rows {
                let end = min(numberOfRows, index + max(0, maxCount))
                values = index >= 0 && index < end ? (index..<end).map { rowElement($0) } : []
            } else if let array = ownArray(attribute) {
                let end = min(array.count, index + max(0, maxCount))
                values = index >= 0 && index < end ? Array(array[index..<end]) : []
            }
        }
        return values ?? super.accessibilityArrayAttributeValues(attribute, index: index, maxCount: maxCount)
    }

    override func accessibilityIndex(ofChild child: Any) -> Int {
        nonisolated(unsafe) let child = child
        let index: Int? = MainActor.assumeIsolated {
            (accessibilityChildren() ?? []).firstIndex { ($0 as AnyObject) === (child as AnyObject) }
        }
        return index ?? super.accessibilityIndex(ofChild: child)
    }

    private func ownArray(_ attribute: NSAccessibility.Attribute) -> [Any]? {
        switch attribute {
        case .children, NSAccessibility.Attribute(rawValue: "AXChildrenInNavigationOrder"):
            accessibilityChildren()
        case .visibleRows: exposedRows
        case .selectedRows, .selectedChildren: cursorRowElements
        default: nil
        }
    }

    @objc func accessibilityRows() -> [Any]? { exposedRows }
    @objc func accessibilityVisibleRows() -> [Any]? { exposedRows }
    @objc func accessibilitySelectedRows() -> [Any]? { cursorRowElements }
    /// The same element as the selected row (AppKit's answer was empty, which did not match).
    override func accessibilitySelectedChildren() -> [Any]? { cursorRowElements }

    private var cursorRowElements: [Any] {
        selectedRow >= 0 && selectedRow < numberOfRows ? [rowElement(selectedRow)] : []
    }
    override func accessibilityCell(forColumn column: Int, row: Int) -> Any? {
        guard row >= 0, row < numberOfRows else { return nil }
        return rowElement(row).cell(column: column)
    }

    // The cursor row is the focused element. Without this, VoiceOver put its cursor on the first
    // cell of the row when the list got focus by Tab, and then read only that column on Up/Down.
    // Focused on the row, it reads every cell of each row the cursor moves to.
    override var accessibilityFocusedUIElement: Any? {
        nonisolated(unsafe) var focused: Any? = self
        MainActor.assumeIsolated {
            if let spokenMessage { focused = spokenMessage; return }
            if rowHasFocus, selectedRow >= 0, selectedRow < numberOfRows { focused = rowElement(selectedRow) }
        }
        return focused
    }

    /// False right after the list gets focus, so VoiceOver first reads the list ("Right pane, table,
    /// row 1 of 3, ..."); the first cursor move hands focus to the row.
    private var rowHasFocus = false
    private var selectionObserver: NSObjectProtocol?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard selectionObserver == nil else { return }
        selectionObserver = NotificationCenter.default.addObserver(
            forName: NSTableView.selectionDidChangeNotification, object: self, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.postCursorFocus() }
        }
    }

    /// AppKit's own selection notifications are not sent: Basil posts the focus to the cursor row
    /// on every move, so VoiceOver reads the whole row. With both, VoiceOver interacting with the
    /// table read the new cell for the selection change and then the row for the focus change,
    /// the first cut off ("A... Anubis"). Relying on the selection change alone (as Finder does)
    /// read one cell while interacting and left the first row silent. AppKit asks every view
    /// `accessibilityShouldSendNotification:` before it posts one.
    @objc(accessibilityShouldSendNotification:)
    func accessibilityShouldSend(_ notification: NSAccessibility.Notification) -> Bool {
        let blocked: Set<NSAccessibility.Notification> = [.selectedRowsChanged, .selectedCellsChanged, .selectedChildrenChanged]
        return !blocked.contains(notification)
    }

    private var focusHolds = 0
    private var swallowedFocusPost = false
    private var forceFocusPost = false
    /// The element VoiceOver was last sent to; the same one is not posted twice in a row.
    private weak var lastFocusPosted: PaneRowElement?

    private func postCursorFocus(force: Bool = false) {
        guard window?.firstResponder === self, selectedRow >= 0, selectedRow < numberOfRows else { return }
        if focusHolds > 0 { swallowedFocusPost = true; return }
        // A reload (sorting, a refresh) that leaves the cursor on the same item does not cut off
        // the message being read.
        if !force, spokenMessage != nil, let spokenMessageItem,
           keyDelegate?.paneTable(self, identityOfRow: selectedRow) == spokenMessageItem { return }
        rowHasFocus = true
        let element = rowElement(selectedRow)
        guard force || element !== lastFocusPosted else { return }
        spokenMessage = nil
        lastFocusPosted = element
        NSAccessibility.post(element: element, notification: .focusedUIElementChanged)
    }

    /// The message VoiceOver has focus on (`Announcement.postImmediately`), until the cursor row
    /// gets focus again.
    private var spokenMessage: SpokenMessageElement?
    /// The item the cursor was on when the message was spoken.
    private var spokenMessageItem: AnyHashable?

    func refreshVisibleRows() {
        let range = rows(in: visibleRect)
        guard range.length > 0 else { return }
        for row in range.location..<(range.location + range.length) {
            (rowView(atRow: row, makeIfNecessary: false) as? PaneRowView)?.isActivePane = isActivePane
        }
    }
}

/// One row as VoiceOver sees it. Its cells' text comes from the pane model, not from the cell
/// views, so it is correct even for rows whose views are not loaded.
final class PaneRowElement: NSAccessibilityElement {
    fileprivate weak var table: PaneTableView?
    let row: Int
    /// What the row showed when the element was made (the item's path).
    fileprivate var identity: AnyHashable?
    private var cells: [Int: PaneCellElement] = [:]

    /// The columns may have changed: cells are made again when asked for.
    fileprivate func forgetCells() { cells.removeAll() }

    init(table: PaneTableView, row: Int) {
        self.table = table
        self.row = row
        super.init()
        setAccessibilityParent(table)
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .row }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .tableRow }
    override func accessibilityRoleDescription() -> String? { "" }
    override func accessibilityIndex() -> Int { row }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? {
        guard let table else { return [] }
        return (0..<table.numberOfColumns).compactMap { cell(column: $0) }
    }

    /// The cell for a table column, or nil when it has nothing to say.
    func cell(column: Int) -> PaneCellElement? {
        guard let table, column >= 0, column < table.numberOfColumns,
              !PaneCellElement.text(table: table, row: row, column: column).isEmpty else { return nil }
        if let cell = cells[column] { return cell }
        let cell = PaneCellElement(rowElement: self, column: column)
        cells[column] = cell
        return cell
    }
    /// The whole row, read when the row has focus: "song, mp3, 1.5 MB, ...".
    override func accessibilityLabel() -> String? {
        guard let table else { return nil }
        return (0..<table.numberOfColumns)
            .map { PaneCellElement.text(table: table, row: row, column: $0) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }
    override func isAccessibilityFocused() -> Bool {
        guard let table else { return false }
        return table.selectedRow == row && table.window?.firstResponder === table
    }
    override func isAccessibilitySelected() -> Bool { table?.selectedRow == row }
    override func setAccessibilitySelected(_ selected: Bool) {
        guard selected, let table, row < table.numberOfRows else { return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }
    override func accessibilityFrame() -> NSRect {
        guard let table, row < table.numberOfRows else { return .zero }
        return NSAccessibility.screenRect(fromView: table, rect: table.rect(ofRow: row))
    }
    /// VO+Shift+M on a row: the cursor goes to it, then its context menu opens.
    override func accessibilityPerformShowMenu() -> Bool {
        guard let table, row < table.numberOfRows else { return false }
        if table.selectedRow != row { setAccessibilitySelected(true) }
        table.showContextMenuAtCursor()
        return true
    }
}

/// One non-empty cell of a PaneRowElement, e.g. "song, selected" or "1.5 MB".
final class PaneCellElement: NSAccessibilityElement {
    private weak var rowElement: PaneRowElement?
    let column: Int

    init(rowElement: PaneRowElement, column: Int) {
        self.rowElement = rowElement
        self.column = column
        super.init()
        setAccessibilityParent(rowElement)
    }

    static func text(table: PaneTableView, row: Int, column: Int) -> String {
        MainActor.assumeIsolated {
            guard row < table.numberOfRows else { return "" }
            return table.keyDelegate?.paneTable(table, spokenTextForRow: row, column: column) ?? ""
        }
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .cell }
    override func accessibilityLabel() -> String? {
        guard let rowElement, let table = rowElement.table else { return nil }
        return Self.text(table: table, row: rowElement.row, column: column)
    }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { [] }
    override func accessibilityRowIndexRange() -> NSRange { NSRange(location: rowElement?.row ?? 0, length: 1) }
    override func accessibilityColumnIndexRange() -> NSRange { NSRange(location: column, length: 1) }
    override func accessibilityPerformShowMenu() -> Bool { rowElement?.accessibilityPerformShowMenu() ?? false }
    override func accessibilityFrame() -> NSRect {
        guard let rowElement, let table = rowElement.table, rowElement.row < table.numberOfRows,
              column < table.numberOfColumns else { return .zero }
        return NSAccessibility.screenRect(fromView: table, rect: table.frameOfCell(atColumn: column, row: rowElement.row))
    }
}

/// The visible label inside a cell. Hidden from accessibility: the cell view speaks for it.
final class CellTextField: NSTextField {
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }
}

/// Draws the Total Commander-style cursor bar: filled in the active pane, outlined in the inactive one.
final class PaneRowView: NSTableRowView {
    var isActivePane = true {
        didSet { if oldValue != isActivePane { needsDisplay = true; updateCellStyles() } }
    }
    var isAlternate = false

    // Rows are always operable; without this, assistive tech sees them as disabled ("dimmed").
    override func isAccessibilityEnabled() -> Bool { true }

    override var isEmphasized: Bool {
        get { isActivePane }
        set {}
    }

    override var isSelected: Bool {
        didSet { updateCellStyles() }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        (isAlternate ? Theme.alternateRow : Theme.paneBackground).setFill()
        bounds.fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        if isActivePane {
            Theme.cursorBackground.setFill()
            bounds.fill()
        } else {
            (isAlternate ? Theme.alternateRow : Theme.paneBackground).setFill()
            bounds.fill()
            Theme.inactiveCursor.setStroke()
            let path = NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5))
            path.lineWidth = 1
            path.stroke()
        }
    }

    private func updateCellStyles() {
        for case let cell as PaneCellView in subviews {
            cell.showsCursor = isSelected && isActivePane
        }
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        (subview as? PaneCellView)?.showsCursor = isSelected && isActivePane
    }
}

/// One cell. Colours come from the theme and depend on selected/hidden/directory/cursor state.
final class PaneCellView: NSTableCellView {
    enum Style { case normal, directory, hidden }

    var style: Style = .normal { didSet { updateColors() } }
    var isSelectedItem = false { didSet { updateColors() } }
    var showsCursor = false { didSet { if oldValue != showsCursor { updateColors() } } }

    // VoiceOver reads whole rows (PaneRowElement); cells are not accessibility elements.
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }

    private func updateColors() {
        guard let textField else { return }
        if showsCursor {
            textField.textColor = isSelectedItem ? Theme.cursorSelectedText : Theme.cursorText
        } else if isSelectedItem {
            textField.textColor = Theme.selectedText
        } else {
            textField.textColor = switch style {
            case .normal: Theme.text
            case .directory: Theme.directoryText
            case .hidden: Theme.hiddenText
            }
        }
    }
}

extension KeyChord {
    /// Translates an AppKit key event; nil for keys Basil doesn't bind (e.g. bare modifiers).
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: Modifiers = []
        if flags.contains(.command) { mods.insert(.command) }
        if flags.contains(.option) { mods.insert(.option) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.shift) { mods.insert(.shift) }

        guard let raw = event.charactersIgnoringModifiers, let rawScalar = raw.unicodeScalars.first else { return nil }
        // Function/navigation keys (private-use range) are taken as reported. For ordinary characters,
        // charactersIgnoringModifiers still applies Shift (Shift+. gives ">"), so bind on the unshifted key.
        let isSpecialKey = (0xF700...0xF8FF).contains(rawScalar.value)
        let chars = isSpecialKey ? raw : (event.characters(byApplyingModifiers: []) ?? raw)
        guard let scalar = chars.unicodeScalars.first else { return nil }
        let key: Key
        switch Int(scalar.value) {
        case NSF1FunctionKey...NSF35FunctionKey: key = .function(Int(scalar.value) - NSF1FunctionKey + 1)
        case NSUpArrowFunctionKey: key = .up
        case NSDownArrowFunctionKey: key = .down
        case NSLeftArrowFunctionKey: key = .left
        case NSRightArrowFunctionKey: key = .right
        case NSHomeFunctionKey: key = .home
        case NSEndFunctionKey: key = .end
        case NSPageUpFunctionKey: key = .pageUp
        case NSPageDownFunctionKey: key = .pageDown
        case NSDeleteFunctionKey: key = .forwardDelete
        case 0x09, 0x19: key = .tab // 0x19 = back-tab (Shift+Tab)
        case 0x0D, 0x03: key = .enter
        case 0x7F, 0x08: key = .backspace
        case 0x1B: key = .escape
        case 0x20: key = .space
        default:
            if CharacterSet.controlCharacters.contains(scalar) { return nil }
            // Arrow/function keys carry .function/.numericPad flags; they don't count as modifiers.
            // Keypad keys (Numpad Minus deselects all, as in Total Commander) bind apart from the main keys.
            key = event.modifierFlags.contains(.numericPad) ? .numpad(chars) : .character(chars)
        }
        self.init(key, mods)
    }
}


extension PaneTableView: ImmediateSpeechHost {
    /// VoiceOver gets focus on an element that reads the message, which cuts off whatever it was
    /// saying (an announcement cannot cut off its reading of a row). The next cursor move gives
    /// focus back to the row.
    func speakImmediately(_ message: String) -> Bool {
        guard window?.firstResponder === self else { return false }
        let element = SpokenMessageElement(message, parent: self)
        spokenMessage = element
        spokenMessageItem = selectedRow >= 0 && selectedRow < numberOfRows
            ? keyDelegate?.paneTable(self, identityOfRow: selectedRow) : nil
        NSAccessibility.post(element: element, notification: .focusedUIElementChanged)
        return true
    }
}
