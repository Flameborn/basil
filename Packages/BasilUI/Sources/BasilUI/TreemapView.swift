import AppKit
import BasilCore
import BasilUsage

/// WinDirStat's treemap: every file a rectangle sized by its space, coloured by kind, nested in
/// its folders. It shows one folder (the zoom) at a time. For VoiceOver and the keyboard, the
/// zoom folder's items are elements: arrow keys move to the neighbouring rectangle, Return goes
/// into a folder (or to a file in the pane), Backspace goes back out.
final class TreemapView: NSView {
    struct Block {
        let node: Int32
        let frame: NSRect
        /// 0 for the zoom folder's items, deeper inside them.
        let depth: Int
        let isFolder: Bool
    }

    var tree: UsageTree? { didSet { invalidate() } }
    var mode: UsageSizeMode = .onDisk { didSet { invalidate() } }
    private(set) var zoom: Int32 = 0
    private(set) var cursor: Int32?

    /// The kind colour of a file (folders too small to split use the "other" colour).
    var colorOf: (Int32) -> NSColor = { _ in Theme.treemapOther }
    /// What VoiceOver reads for an item.
    var describe: (Int32) -> String = { _ in "" }
    var isMarked: (Int32) -> Bool = { _ in false }
    /// The cursor moved (also by zooming).
    var onCursor: ((Int32?) -> Void)?
    /// Return on a file (or a folder that cannot be zoomed into): go to it.
    var onActivate: ((Int32) -> Void)?
    /// The zoom changed: what to say.
    var onZoom: ((Int32) -> Void)?

    private var blocks: [Block] = []
    /// The zoom folder's items with their frames, largest first.
    private var top: [(node: Int32, frame: NSRect)] = []
    private var elements: [Int32: TreemapElement] = [:]
    private var laidOutSize: NSSize = .zero
    private var isValid = false

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Treemap")
        setAccessibilityIdentifier("diskUsage.treemap")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func invalidate() {
        isValid = false
        needsDisplay = true
    }

    /// Shows `folder`, with the cursor on `cursor` (one of its items) or its largest item.
    func show(folder: Int32, cursor wanted: Int32? = nil) {
        guard let tree else { return }
        let target = tree[folder].isFolder ? folder : tree[folder].parent
        zoom = max(0, target)
        isValid = false
        layoutIfNeededForDrawing()
        cursor = wanted.flatMap { node in top.contains { $0.node == node } ? node : nil } ?? top.first?.node
        setAccessibilityLabel("Treemap of \(tree.name(zoom))")
        needsDisplay = true
        NSAccessibility.post(element: self, notification: .layoutChanged)
        postCursor()
    }

    /// Puts the cursor on `node` (zooming to its folder when it is elsewhere), without speaking.
    func follow(_ node: Int32) {
        guard let tree, node > 0, !tree.isGone(node) else { return }
        let parent = tree[node].parent
        if parent != zoom { show(folder: parent, cursor: node) } else {
            cursor = node
            needsDisplay = true
        }
    }

    // MARK: Layout

    private func layoutIfNeededForDrawing() {
        guard !isValid || laidOutSize != bounds.size else { return }
        isValid = true
        laidOutSize = bounds.size
        blocks = []
        top = []
        guard let tree, zoom < tree.count, !tree.isGone(zoom) else {
            elements = [:]
            return
        }
        let area = bounds.insetBy(dx: 2, dy: 2)
        lay(tree, folder: zoom, in: area, depth: 0)
        var kept: [Int32: TreemapElement] = [:]
        for item in top {
            kept[item.node] = elements[item.node] ?? TreemapElement(node: item.node, view: self)
        }
        elements = kept
        if cursor.map({ node in !top.contains { $0.node == node } }) ?? true { cursor = top.first?.node }
    }

    private func lay(_ tree: UsageTree, folder: Int32, in rect: NSRect, depth: Int) {
        guard rect.width >= 2, rect.height >= 2 else { return }
        let items = tree.children(folder).compactMap { child -> (Int32, Double)? in
            let size = Double(tree[child].size(mode))
            return size > 0 ? (child, size) : nil
        }.sorted { $0.1 > $1.1 }
        guard !items.isEmpty else { return }
        for (node, frame) in Self.squarify(items, in: rect) {
            let isFolder = tree[node].isFolder
            blocks.append(Block(node: node, frame: frame, depth: depth, isFolder: isFolder))
            if depth == 0 { top.append((node, frame)) }
            // Folders big enough are split into their items, inside a 1-point frame.
            if isFolder, frame.width > 6, frame.height > 6 {
                lay(tree, folder: node, in: frame.insetBy(dx: 1, dy: 1), depth: depth + 1)
            }
        }
    }

    /// Squarified treemap (Bruls, Huizing, van Wijk): rows of rectangles as close to squares as
    /// the sizes allow. `items` largest first.
    static func squarify(_ items: [(Int32, Double)], in rect: NSRect) -> [(Int32, NSRect)] {
        let total = items.reduce(0) { $0 + $1.1 }
        guard total > 0, rect.width > 0, rect.height > 0 else { return [] }
        let scale = Double(rect.width * rect.height) / total
        var remaining = rect
        var result: [(Int32, NSRect)] = []
        var i = 0
        func worst(_ row: ArraySlice<(Int32, Double)>, side: Double) -> Double {
            let sum = row.reduce(0) { $0 + $1.1 } * scale
            guard sum > 0, let largest = row.first?.1, let smallest = row.last?.1 else { return .infinity }
            let maxArea = largest * scale, minArea = smallest * scale
            return max(side * side * maxArea / (sum * sum), sum * sum / (side * side * minArea))
        }
        while i < items.count {
            let side = Double(min(remaining.width, remaining.height))
            guard side > 0 else { break }
            var end = i + 1
            while end < items.count, worst(items[i..<(end + 1)], side: side) <= worst(items[i..<end], side: side) { end += 1 }
            let row = items[i..<end]
            let rowArea = row.reduce(0) { $0 + $1.1 } * scale
            if remaining.width >= remaining.height {
                let width = CGFloat(rowArea / Double(remaining.height))
                var y = remaining.minY
                for item in row {
                    let height = CGFloat(item.1 * scale) / width
                    result.append((item.0, NSRect(x: remaining.minX, y: y, width: width, height: height)))
                    y += height
                }
                remaining = NSRect(x: remaining.minX + width, y: remaining.minY,
                                   width: max(0, remaining.width - width), height: remaining.height)
            } else {
                let height = CGFloat(rowArea / Double(remaining.width))
                var x = remaining.minX
                for item in row {
                    let width = CGFloat(item.1 * scale) / height
                    result.append((item.0, NSRect(x: x, y: remaining.minY, width: width, height: height)))
                    x += width
                }
                remaining = NSRect(x: remaining.minX, y: remaining.minY + height,
                                   width: remaining.width, height: max(0, remaining.height - height))
            }
            i = end
        }
        return result
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        layoutIfNeededForDrawing()
        Theme.paneBackground.setFill()
        bounds.fill()
        guard let tree else { return }
        for block in blocks where block.frame.intersects(dirtyRect) {
            let isSplit = block.isFolder && block.frame.width > 6 && block.frame.height > 6 && tree[block.node].childCount > 0
            if isSplit {
                Theme.separator.setFill()
                block.frame.fill()
            } else {
                (block.isFolder ? Theme.treemapOther : colorOf(block.node)).setFill()
                block.frame.insetBy(dx: 0.5, dy: 0.5).fill()
            }
        }
        // The zoom folder's items: a line around each, and the name where it fits.
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: Theme.text]
        for item in top {
            Theme.paneBackground.setStroke()
            let border = NSBezierPath(rect: item.frame.insetBy(dx: 0.5, dy: 0.5))
            border.lineWidth = 1
            border.stroke()
            guard item.frame.width > 70, item.frame.height > 18 else { continue }
            var text = tree.name(item.node)
            if isMarked(item.node) { text += " (selected)" }
            let label = NSAttributedString(string: text, attributes: attributes)
            let size = label.size()
            let box = NSRect(x: item.frame.minX + 3, y: item.frame.minY + 3,
                             width: min(size.width + 6, item.frame.width - 6), height: size.height + 2)
            Theme.paneBackground.setFill()
            NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
            label.draw(with: box.insetBy(dx: 3, dy: 1), options: [.truncatesLastVisibleLine, .usesLineFragmentOrigin])
        }
        if let cursor, let frame = top.first(where: { $0.node == cursor })?.frame {
            let focused = window?.firstResponder === self
            Theme.text.setStroke()
            let outline = NSBezierPath(rect: frame.insetBy(dx: 1.5, dy: 1.5))
            outline.lineWidth = focused ? 3 : 1.5
            outline.stroke()
            Theme.paneBackground.setStroke()
            let inner = NSBezierPath(rect: frame.insetBy(dx: 3.5, dy: 3.5))
            inner.lineWidth = 1
            inner.stroke()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        postCursor()
        return true
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    // MARK: Keys and mouse

    override func keyDown(with event: NSEvent) {
        guard let chord = KeyChord(event: event) else { return super.keyDown(with: event) }
        switch chord {
        case KeyChord(.left): move(dx: -1, dy: 0)
        case KeyChord(.right): move(dx: 1, dy: 0)
        case KeyChord(.up): move(dx: 0, dy: -1)
        case KeyChord(.down): move(dx: 0, dy: 1)
        case KeyChord(.home): moveTo(top.first?.node)
        case KeyChord(.end): moveTo(top.last?.node)
        case KeyChord(.enter), KeyChord(.down, .command): enterCursor()
        case KeyChord(.backspace), KeyChord(.up, .command): zoomOut()
        default: super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = top.first(where: { $0.frame.contains(point) }) else { return }
        moveTo(hit.node)
        if event.clickCount == 2 { enterCursor() }
    }

    override func rightMouseDown(with event: NSEvent) {
        zoomOut()
    }

    func enterCursor() {
        guard let tree, let cursor else { return }
        if tree[cursor].isFolder, !tree.children(cursor).isEmpty {
            show(folder: cursor)
            onZoom?(cursor)
        } else {
            onActivate?(cursor)
        }
    }

    func zoomOut() {
        guard let tree, zoom != 0 else {
            NSSound.beep()
            return
        }
        let previous = zoom
        show(folder: tree[zoom].parent, cursor: previous)
        onZoom?(zoom)
    }

    private func moveTo(_ node: Int32?) {
        guard let node else { return }
        cursor = node
        needsDisplay = true
        postCursor()
    }

    /// To the nearest item whose centre lies in that direction (the main direction weighs most).
    private func move(dx: CGFloat, dy: CGFloat) {
        guard let cursor, let from = top.first(where: { $0.node == cursor })?.frame else { return moveTo(top.first?.node) }
        let origin = NSPoint(x: from.midX, y: from.midY)
        var best: (node: Int32, score: CGFloat)?
        for item in top where item.node != cursor {
            let center = NSPoint(x: item.frame.midX, y: item.frame.midY)
            let along = (center.x - origin.x) * dx + (center.y - origin.y) * dy
            guard along > 0.5 else { continue }
            // Overlapping in the other direction counts as straight ahead.
            let across: CGFloat = dx != 0
                ? max(0, max(from.minY, item.frame.minY) < min(from.maxY, item.frame.maxY) ? 0 : abs(center.y - origin.y))
                : max(0, max(from.minX, item.frame.minX) < min(from.maxX, item.frame.maxX) ? 0 : abs(center.x - origin.x))
            let score = along + across * 3
            if best == nil || score < best!.score { best = (item.node, score) }
        }
        guard let best else { return NSSound.beep() }
        moveTo(best.node)
    }

    func postCursor() {
        needsDisplay = true
        onCursor?(cursor)
        guard window?.firstResponder === self, let cursor, let element = elements[cursor] else { return }
        NSAccessibility.post(element: element, notification: .focusedUIElementChanged)
    }

    /// Redraws labels after the selection changed.
    func refresh() { needsDisplay = true }

    // MARK: Accessibility

    override func accessibilityChildren() -> [Any]? {
        layoutIfNeededForDrawing()
        return top.compactMap { elements[$0.node] }
    }

    override var accessibilityFocusedUIElement: Any? {
        guard let cursor, let element = elements[cursor] else { return self }
        return element
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard let window else { return self }
        let local = convert(window.convertPoint(fromScreen: point), from: nil)
        guard let hit = top.first(where: { $0.frame.contains(local) }), let element = elements[hit.node] else { return self }
        return element
    }

    fileprivate func frame(of node: Int32) -> NSRect {
        guard let rect = top.first(where: { $0.node == node })?.frame else { return .zero }
        return NSAccessibility.screenRect(fromView: self, rect: rect)
    }

    fileprivate func label(of node: Int32) -> String {
        var text = describe(node)
        if isMarked(node) { text = UsageList.insertSelected(into: text) }
        return text
    }

    fileprivate func press(_ node: Int32) {
        moveTo(node)
        enterCursor()
    }

    fileprivate func focus(_ node: Int32) {
        window?.makeFirstResponder(self)
        moveTo(node)
    }
}

/// One rectangle of the treemap for VoiceOver.
final class TreemapElement: NSAccessibilityElement {
    let node: Int32
    weak var view: TreemapView?

    init(node: Int32, view: TreemapView) {
        self.node = node
        self.view = view
        super.init()
    }

    override func accessibilityParent() -> Any? { view }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityRoleDescription() -> String? { "item" }
    override func accessibilityLabel() -> String? { view?.label(of: node) }
    override func accessibilityFrame() -> NSRect { view?.frame(of: node) ?? .zero }
    override func isAccessibilityElement() -> Bool { true }
    override func isAccessibilityFocused() -> Bool {
        view?.cursor == node && view?.window?.firstResponder === view
    }
    override func setAccessibilityFocused(_ focused: Bool) {
        guard focused else { return }
        view?.focus(node)
    }

    override func accessibilityPerformPress() -> Bool {
        view?.press(node)
        return true
    }
}
