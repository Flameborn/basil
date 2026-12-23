import AppKit
import BasilCore
import BasilIntegrations
import BasilOperations
import BasilVFS

extension MainWindowController {
    /// Shift+F3 (Files > View as Text or Hex): the text and hex viewer for the cursor file, like
    /// Total Commander's Lister. F3 keeps Basil's viewer and Quick Look.
    func viewAsTextOrHex() {
        guard let item = activePane.cursorItem else { return announceImmediately("No items") }
        if item.isDirectoryLike { return announceImmediately("\(item.name) is a folder") }
        guard ensureReadable(activePane.model.directory) else { return }
        guard let provider = try? providers.writableProvider(for: item.path.location) else {
            return announceImmediately("\(item.name) cannot be read here")
        }
        let pane = activePane
        let controller = ListerWindowController(item: item, provider: provider, settings: settings,
                                                announce: { [weak self] in self?.announce($0) })
        controller.onClose = { [weak self, weak pane] in
            guard let self, let pane else { return }
            window?.makeKeyAndOrderFront(nil)
            window?.makeFirstResponder(pane.tableView)
        }
        controller.show()
    }
}

/// The text and hex viewer: Text (lines in a chosen encoding, long lines wrapped or cut), Binary
/// (80 bytes a row as characters) and Hex (16 bytes a row) modes over a table whose rows VoiceOver
/// reads one by one ("line 12: text", "offset 16: 48 65 ..., characters He"). The file is read in
/// blocks as rows are shown, so its size does not matter. Keys like TC's Lister: 1 Text, 2 Binary,
/// 3 Hex, W wrap; Cmd+F find, Cmd+G and Cmd+Shift+G next and previous match, Escape closes.
@MainActor
final class ListerWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate,
    NSSearchFieldDelegate {
    enum Mode: Int, CaseIterable {
        case text, binary, hex
        var title: String { ["Text", "Binary", "Hex"][rawValue] }
    }

    private static var openWindows: Set<ListerWindowController> = []
    private static let blockSize = 65_536
    private static let maxBlocks = 512

    private let item: FileItem
    private let provider: any WritableProvider
    private let settings: SettingsStore
    private let announce: (String) -> Void
    var onClose: (() -> Void)?

    private var file: (any ReadableFile)?
    private var size: Int64 = 0
    private var mode: Mode = .text
    private var encoding: ListerEncoding = .utf8
    private var wrap: Bool
    private var index = ListerTextIndex()
    private var indexing = false
    private var indexTask: Task<Void, Never>?
    private var findTask: Task<Void, Never>?
    private var lastMatch: Int64?
    private var failure: String?

    private var blocks: [Int64: Data] = [:]
    private var blockOrder: [Int64] = []
    private var loadingBlocks: Set<Int64> = []

    private let status = NSTextField(labelWithString: "Reading")
    private let modePopUp = NSPopUpButton()
    private let encodingPopUp = NSPopUpButton()
    private let wrapBox = NSButton(checkboxWithTitle: "Wrap lines", target: nil, action: nil)
    private let findButton = NSButton(title: "Find Text", target: nil, action: nil)
    private let closeButton = NSButton(title: "Close Viewer", target: nil, action: nil)
    private let findBar = NSStackView()
    private let findField = NSSearchField()
    private let findStatus = NSTextField(labelWithString: "")
    private let previousMatch = NSButton(title: "Previous Match", target: nil, action: nil)
    private let nextMatch = NSButton(title: "Next Match", target: nil, action: nil)
    private let doneFinding = NSButton(title: "Done", target: nil, action: nil)
    private let table = CompareTableView()

    init(item: FileItem, provider: any WritableProvider, settings: SettingsStore, announce: @escaping (String) -> Void) {
        self.item = item
        self.provider = provider
        self.settings = settings
        self.announce = announce
        wrap = settings.settings.listerWrap
        let window = CompareNSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                                     styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                     backing: .buffered, defer: false)
        window.title = item.name
        window.basilAutosave("BasilListerWindow")
        window.contentMinSize = NSSize(width: 640, height: 320)
        super.init(window: window)
        window.delegate = self
        window.onKey = { [weak self] chord in self?.handle(chord) ?? false }
        window.onCharacter = { [weak self] text in self?.typed(text) ?? false }
        buildContent()
        if !window.setFrameUsingName("BasilListerWindow") { window.center() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show() {
        Self.openWindows.insert(self)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(table)
        Task { await open() }
    }

    func windowWillClose(_ notification: Notification) {
        indexTask?.cancel()
        findTask?.cancel()
        if let file { Task { await file.close() } }
        file = nil
        Self.openWindows.remove(self)
        DispatchQueue.main.async { [onClose] in onClose?() }
    }

    // MARK: Layout

    private func buildContent() {
        guard let content = window?.contentView else { return }
        status.setAccessibilityLabel("Status")
        status.setAccessibilityIdentifier("lister.status")
        status.textColor = Theme.text
        status.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)

        modePopUp.addItems(withTitles: Mode.allCases.map(\.title))
        modePopUp.target = self
        modePopUp.action = #selector(modeChosen)
        modePopUp.setAccessibilityLabel("Mode")
        modePopUp.setAccessibilityHelp("1 Text, 2 Binary, 3 Hex")
        encodingPopUp.addItems(withTitles: ListerEncoding.allCases.map(\.title))
        encodingPopUp.target = self
        encodingPopUp.action = #selector(encodingChosen)
        encodingPopUp.setAccessibilityLabel("Encoding")
        wrapBox.target = self
        wrapBox.action = #selector(wrapChanged)
        wrapBox.state = wrap ? .on : .off
        wrapBox.setAccessibilityHelp("W")
        func label(_ text: String) -> NSTextField {
            let l = NSTextField(labelWithString: text)
            l.setAccessibilityElement(false)
            l.textColor = Theme.text
            return l
        }
        for (button, action) in [(findButton, #selector(showFind)), (closeButton, #selector(closeViewer)),
                                 (previousMatch, #selector(findPrevious)), (nextMatch, #selector(findNext)),
                                 (doneFinding, #selector(hideFind))] {
            button.target = self
            button.action = action
            button.bezelStyle = .push
        }
        findButton.setAccessibilityHelp("Cmd+F")
        closeButton.setAccessibilityHelp("Escape")
        let controls = NSStackView(views: [label("Mode:"), modePopUp, label("Encoding:"), encodingPopUp, wrapBox, NSView(),
                                           findButton, closeButton])
        controls.orientation = .horizontal
        controls.spacing = 8

        findField.placeholderString = "Find text"
        findField.setAccessibilityLabel("Find text")
        findField.delegate = self
        findField.target = self
        findField.action = #selector(findFieldReturn)
        findField.sendsWholeSearchString = true
        findStatus.setAccessibilityLabel("Find result")
        findStatus.textColor = Theme.text
        for view in [label("Find:"), findField, previousMatch, nextMatch, findStatus, doneFinding] { findBar.addArrangedSubview(view) }
        findBar.orientation = .horizontal
        findBar.spacing = 8
        findBar.isHidden = true
        findField.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Content"))
        column.title = "Content"
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.style = .plain
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.allowsEmptySelection = false
        // The cursor row shows the focus; a ring fading in over the first row is only noise.
        table.focusRingType = .none
        table.setAccessibilityLabel("Content")
        table.setAccessibilityIdentifier("lister.table")
        table.dataSource = self
        table.delegate = self
        applyRowHeights()
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        let stack = NSStackView(views: [status, controls, findBar, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 0, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            controls.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            status.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -24),
            findBar.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -24),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    private var rowHeight: CGFloat { Theme.rowHeight + 2 }

    private func applyRowHeights() {
        let wraps = mode == .text && wrap
        table.usesAutomaticRowHeights = wraps
        table.rowHeight = rowHeight
        wrapBox.isEnabled = mode == .text
    }

    // MARK: Opening

    private func open() async {
        do {
            let opened = try await provider.openForReading(item.path, bypassCache: false)
            file = opened
            if let known = item.size { size = known } else { size = try await provider.fingerprint(of: item.path).size }
            let head = try await opened.read(at: 0, count: Self.blockSize)
            // The first screen shows at once, without "Loading" rows.
            blocks[0] = head
            blockOrder.append(0)
            encoding = ListerEncoding.detect(head)
            mode = ListerEncoding.looksBinary(head) ? .hex : .text
            modePopUp.selectItem(at: mode.rawValue)
            encodingPopUp.selectItem(at: ListerEncoding.allCases.firstIndex(of: encoding) ?? 0)
            applyRowHeights()
            if mode == .text { startIndexing() } else { reloadAll() }
        } catch {
            failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            updateStatus()
            announce("Could not read \(item.name): \(failure ?? "")")
        }
    }

    private func startIndexing() {
        guard let file else { return }
        indexTask?.cancel()
        indexing = true
        index = ListerTextIndex()
        updateStatus()
        let size = size
        let encoding = encoding
        let report: @Sendable (ListerTextIndex) async -> Void = { [weak self] partial in
            await self?.indexGrew(partial, encoding: encoding)
        }
        indexTask = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) {
                try await ListerIndexer.index(file, size: size, encoding: encoding) { _, partial in await report(partial) }
            }
            let result = try? await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled, encoding == self.encoding, let result else { return }
            self.indexing = false
            self.index = result
            self.reloadAll(keepRow: true)
        }
    }

    private func indexGrew(_ partial: ListerTextIndex, encoding: ListerEncoding) {
        guard indexing, encoding == self.encoding, mode == .text else { return }
        let first = index.count == 0
        index = partial
        if first { reloadAll() } else { table.noteNumberOfRowsChanged(); updateStatus() }
    }

    // MARK: Rows

    private var rowCount: Int {
        switch mode {
        case .text: index.count
        case .binary: Int((size + Int64(ListerRows.binaryWidth) - 1) / Int64(ListerRows.binaryWidth))
        case .hex: Int((size + Int64(ListerRows.hexWidth) - 1) / Int64(ListerRows.hexWidth))
        }
    }

    private func range(ofRow row: Int) -> Range<Int64> {
        switch mode {
        case .text: return index.range(ofRow: row)
        case .binary, .hex:
            let width = Int64(mode == .hex ? ListerRows.hexWidth : ListerRows.binaryWidth)
            let start = Int64(row) * width
            return start..<min(size, start + width)
        }
    }

    private func row(containing offset: Int64) -> Int {
        switch mode {
        case .text: index.row(containing: offset)
        case .binary: Int(offset / Int64(ListerRows.binaryWidth))
        case .hex: Int(offset / Int64(ListerRows.hexWidth))
        }
    }

    /// The bytes of `range` when every block holding them is loaded; otherwise starts loading.
    private func bytes(_ range: Range<Int64>) -> Data? {
        guard !range.isEmpty else { return Data() }
        let block = Int64(Self.blockSize)
        var data = Data()
        var missing = false
        var b = range.lowerBound / block
        while b * block < range.upperBound {
            if let chunk = blocks[b] {
                let start = max(range.lowerBound, b * block) - b * block
                let end = min(range.upperBound, (b + 1) * block) - b * block
                if !missing, start < Int64(chunk.count) {
                    data.append(chunk.subdata(in: Int(start)..<Int(min(end, Int64(chunk.count)))))
                }
            } else {
                missing = true
                load(block: b)
            }
            b += 1
        }
        return missing ? nil : data
    }

    private func load(block b: Int64) {
        guard let file, !loadingBlocks.contains(b) else { return }
        loadingBlocks.insert(b)
        let offset = b * Int64(Self.blockSize)
        Task { [weak self] in
            let data = try? await file.read(at: offset, count: Self.blockSize)
            guard let self else { return }
            self.loadingBlocks.remove(b)
            guard let data else { return }
            self.blocks[b] = data
            self.blockOrder.append(b)
            if self.blockOrder.count > Self.maxBlocks {
                let old = self.blockOrder.removeFirst()
                self.blocks[old] = nil
            }
            self.blockArrived()
        }
    }

    private var refreshScheduled = false

    /// Shows the rows that waited for data, once per run of the main loop.
    private func blockArrived() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            refreshScheduled = false
            let visible = table.rows(in: table.visibleRect)
            guard visible.length > 0 else { return }
            var rows = IndexSet(integersIn: visible.location..<(visible.location + visible.length))
            if table.selectedRow >= 0 { rows.insert(table.selectedRow) }
            // In place: new cells from reloadData(forRowIndexes:) lose the cursor row's style,
            // and VoiceOver's element for the row stays the same.
            for row in rows where row < rowCount {
                guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ListerCell,
                      let content = content(ofRow: row) else { continue }
                cell.show(content.cells, spoken: content.spoken)
            }
            if table.usesAutomaticRowHeights { table.noteHeightOfRows(withIndexesChanged: rows) }
        }
    }

    /// What a row shows (cells) and says; nil while its bytes are loading.
    private func content(ofRow row: Int) -> (cells: [String], spoken: String)? {
        guard row < rowCount, let data = bytes(range(ofRow: row)) else { return nil }
        switch mode {
        case .text:
            let text = ListerRows.text(data, encoding: encoding)
            let continued = index.continues(row)
            return ([continued ? "" : String(index.lines[row]), text],
                    ListerRows.spokenText(line: index.lines[row], continued: continued, text: text))
        case .binary:
            let r = ListerRows.binary(data, offset: Int64(row) * Int64(ListerRows.binaryWidth), encoding: encoding)
            return ([String(format: "%08llX", Int64(row) * Int64(ListerRows.binaryWidth)), r.text], r.spoken)
        case .hex:
            let r = ListerRows.hex(data, offset: Int64(row) * Int64(ListerRows.hexWidth))
            return ([r.offset, r.bytes, r.characters], r.spoken)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("lister.\(mode.rawValue).\(mode == .text && wrap ? "wrap" : "line")")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? ListerCell ?? ListerCell(identifier: id, mode: mode, wrap: wrap)
        if let content = content(ofRow: row) {
            cell.show(content.cells, spoken: content.spoken)
        } else {
            cell.show([], spoken: "Loading")
        }
        cell.backgroundStyle = tableView.isRowSelected(row) ? .emphasized : .normal
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { ListerRowView() }

    func tableViewSelectionDidChange(_ notification: Notification) { updateStatus() }

    private func reloadAll(keepRow: Bool = false) {
        let selected = keepRow ? table.selectedRow : 0
        table.reloadData()
        if rowCount > 0 {
            let row = min(max(0, selected), rowCount - 1)
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }
        updateStatus()
    }

    private func updateStatus() {
        let sizeText = settings.settings.size.string(size)
        if let failure {
            status.stringValue = "Could not read \(item.name): \(failure)"
            return
        }
        var parts = [item.name, sizeText, mode.title]
        if mode != .hex { parts.append(encoding.title) }
        switch mode {
        case .text:
            if indexing {
                parts.append("reading, \(index.lineCount) lines so far")
            } else {
                parts.append(size == 0 ? "empty file" : index.lineCount == 1 ? "1 line" : "\(index.lineCount) lines")
            }
            if table.selectedRow >= 0, table.selectedRow < index.count { parts.append("at line \(index.lines[table.selectedRow])") }
        case .binary, .hex:
            let width = Int64(mode == .hex ? ListerRows.hexWidth : ListerRows.binaryWidth)
            if table.selectedRow >= 0 { parts.append("at offset \(Int64(table.selectedRow) * width)") }
        }
        status.stringValue = parts.joined(separator: ", ")
    }

    // MARK: Modes

    private func setMode(_ new: Mode) {
        guard new != mode else { return announce(new.title) }
        let offset = table.selectedRow >= 0 && table.selectedRow < rowCount ? range(ofRow: table.selectedRow).lowerBound : 0
        mode = new
        modePopUp.selectItem(at: new.rawValue)
        applyRowHeights()
        if mode == .text, index.count == 0 || index.size != size, !indexing { startIndexing() }
        table.reloadData()
        let target = rowCount > 0 ? min(row(containing: offset), rowCount - 1) : 0
        if rowCount > 0 {
            table.selectRowIndexes(IndexSet(integer: target), byExtendingSelection: false)
            table.scrollRowToVisible(target)
        }
        updateStatus()
        announce("\(new.title) mode")
    }

    @objc private func modeChosen() { setMode(Mode(rawValue: modePopUp.indexOfSelectedItem) ?? .text) }

    @objc private func encodingChosen() {
        let new = ListerEncoding.allCases[encodingPopUp.indexOfSelectedItem]
        let old = encoding
        encoding = new
        // Rows are split differently by code unit size (and UTF-8 keeps characters whole).
        if mode == .text, new.unit != old.unit || (new == .utf8) != (old == .utf8) {
            startIndexing()
        } else {
            reloadAll(keepRow: true)
        }
        lastMatch = nil
    }

    @objc private func wrapChanged() {
        wrap = wrapBox.state == .on
        settings.settings.listerWrap = wrap
        applyRowHeights()
        reloadAll(keepRow: true)
        announce(wrap ? "Wrapping lines" : "Not wrapping lines")
    }

    // MARK: Find

    private var isEditingFind: Bool {
        guard let editor = window?.firstResponder as? NSText else { return false }
        return editor.delegate as? NSSearchField === findField
    }

    @objc private func showFind() {
        findBar.isHidden = false
        window?.makeFirstResponder(findField)
    }

    @objc private func hideFind() {
        findTask?.cancel()
        findBar.isHidden = true
        findStatus.stringValue = ""
        window?.makeFirstResponder(table)
    }

    @objc private func findFieldReturn() {
        if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { findPrevious() } else { findNext() }
    }

    @objc private func findNext() { find(backward: false) }
    @objc private func findPrevious() { find(backward: true) }

    private func find(backward: Bool) {
        let query = findField.stringValue
        guard !query.isEmpty else { return showFind() }
        guard let file, let needle = ListerSearch.needle(query, encoding: mode == .hex ? .windowsLatin1 : encoding) else {
            return say("\(query) cannot be written in \(encoding.title)")
        }
        let current = table.selectedRow >= 0 && table.selectedRow < rowCount ? range(ofRow: table.selectedRow).lowerBound : 0
        let start: Int64
        if let lastMatch, row(containing: lastMatch) == table.selectedRow {
            start = backward ? lastMatch : lastMatch + 1
        } else {
            start = current
        }
        findTask?.cancel()
        findStatus.stringValue = "Searching"
        let size = size
        findTask = Task { [weak self] in
            let found = try? await ListerSearch.find(needle, in: file, size: size, from: start, backward: backward)
            guard let self, !Task.isCancelled else { return }
            guard let found else {
                self.say("Not found: \(query)")
                return
            }
            self.lastMatch = found
            if self.mode == .text, self.indexing, found >= (self.index.starts.last ?? 0) {
                // Not indexed yet: wait for the rows.
                self.say("Found further on; the file is still being read")
                return
            }
            let row = self.row(containing: found)
            guard row < self.rowCount else { return }
            self.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            self.table.scrollRowToVisible(row)
            let place = self.mode == .text ? "line \(self.index.lines[row])" : "offset \(found)"
            self.findStatus.stringValue = "Found at \(place)"
            if self.isEditingFind {
                let text = self.content(ofRow: row)?.spoken ?? place
                self.announce("Found, \(text)")
            }
        }
    }

    private func say(_ message: String) {
        findStatus.stringValue = message
        announce(message)
    }

    // MARK: Keys

    private func typed(_ character: String) -> Bool {
        guard !isEditingFind, window?.firstResponder === table else { return false }
        switch character.lowercased() {
        case "1": setMode(.text)
        case "2": setMode(.binary)
        case "3": setMode(.hex)
        case "w":
            guard mode == .text else { return true }
            wrapBox.state = wrap ? .off : .on
            wrapChanged()
        default: return false
        }
        return true
    }

    private func handle(_ chord: KeyChord) -> Bool {
        let command = chord.modifiers.contains(.command)
        guard chord.modifiers.subtracting([.command, .shift]).isEmpty else { return false }
        switch chord.key {
        case .escape where chord.modifiers.isEmpty:
            if isEditingFind || !findBar.isHidden { hideFind() } else { closeViewer() }
        case .character(let c) where command:
            switch (c, chord.modifiers.contains(.shift)) {
            case ("w", false): closeViewer()
            case ("f", false): showFind()
            case ("g", false): findNext()
            case ("g", true): findPrevious()
            default: return false
            }
        default:
            return false
        }
        return true
    }

    @objc private func closeViewer() { window?.close() }
}

/// A row of the viewer: the line number (or offset) and the text (or the bytes in hex and as
/// characters), read by VoiceOver as one sentence.
final class ListerCell: NSTableCellView {
    private var labels: [NSTextField] = []
    private var spoken = ""

    init(identifier: NSUserInterfaceItemIdentifier, mode: ListerWindowController.Mode, wrap: Bool) {
        super.init(frame: .zero)
        self.identifier = identifier
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let digit = ("0" as NSString).size(withAttributes: [.font: font]).width
        let widths: [CGFloat?] = switch mode {
        case .text: [digit * 7, nil]
        case .binary: [digit * 9, nil]
        case .hex: [digit * 9, digit * 50, nil]
        }
        let wraps = mode == .text && wrap
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .top
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
        ])
        if wraps {
            // At least as tall as an unwrapped row; the text is never clipped.
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3).isActive = true
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3).isActive = true
            heightAnchor.constraint(greaterThanOrEqualToConstant: Theme.rowHeight + 2).isActive = true
        } else {
            stack.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        for (i, width) in widths.enumerated() {
            let label = NSTextField(labelWithString: "")
            if wraps, width == nil {
                label.maximumNumberOfLines = 0
                label.cell?.wraps = true
                label.cell?.isScrollable = false
            }
            label.font = font
            label.textColor = width != nil && i == 0 ? Theme.secondaryText : Theme.text
            label.lineBreakMode = wraps && width == nil ? .byCharWrapping : .byClipping
            label.setAccessibilityElement(false)
            label.cell?.setAccessibilityElement(false)
            if let width {
                label.widthAnchor.constraint(equalToConstant: width).isActive = true
                label.alignment = mode == .text ? .right : .left
            } else {
                label.setContentHuggingPriority(.init(1), for: .horizontal)
                label.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            }
            stack.addArrangedSubview(label)
            labels.append(label)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            for (i, label) in labels.enumerated() {
                label.textColor = backgroundStyle == .emphasized ? Theme.cursorText
                    : i == 0 ? Theme.secondaryText : Theme.text
            }
        }
    }

    func show(_ cells: [String], spoken: String) {
        for (i, label) in labels.enumerated() { label.stringValue = i < cells.count ? cells[i] : "" }
        self.spoken = spoken
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { spoken }
    override func accessibilityValue() -> Any? { spoken }
}

/// The cursor row in the theme's cursor colours (the system's white on the accent colour is
/// under 4.5 to 1).
final class ListerRowView: NSTableRowView {
    // Rows are always operable; without this, accessibility reports them as disabled.
    override func isAccessibilityEnabled() -> Bool { true }

    override var isEmphasized: Bool {
        get { true }
        set {}
    }

    override func drawSelection(in dirtyRect: NSRect) {
        Theme.cursorBackground.setFill()
        bounds.fill()
    }
}
