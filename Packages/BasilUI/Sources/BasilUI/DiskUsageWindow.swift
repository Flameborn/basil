import AppKit
import BasilCore
import BasilIntegrations
import BasilOperations
import BasilSearch
import BasilUsage
import BasilVFS

/// Disk Usage (Option+Shift+F7), like WinDirStat and macOS Storage settings: what takes the space
/// in a folder (the active pane's), as a volume overview, a folder tree with a treemap, the
/// largest files, file types, suggestions (known space hogs, files and apps not opened for long),
/// duplicates and what changed since an earlier scan. Lists read one sentence per row; Space
/// selects like the panes, F8 and Shift+F8 delete through the queue, Return goes to the item in
/// the active pane and Show in Pane lists items there.
@MainActor
final class DiskUsageWindowController: NSWindowController, NSWindowDelegate, NSTabViewDelegate {
    private weak var controller: MainWindowController?
    private let defaults: UserDefaults
    private let settings: SettingsStore
    private let store: UsageSnapshotStore
    private let home = FileManager.default.homeDirectoryForCurrentUser.path

    private(set) var tree: UsageTree?
    /// Goes up with every change of the tree: background results for an older one are dropped.
    private var treeVersion = 0
    private var mode: UsageSizeMode
    private var snapshot: UsageSnapshot?
    private var snapshotInfos: [UsageSnapshot.Info] = []
    /// Items selected with Space (or the helpers), by node.
    private var marked: Set<Int32> = []
    private var suggestions: [UsageSuggestion] = []
    private var agedFiles: [AgedItem]?
    private var agedApps: [AgedItem]?
    private var duplicates: [DuplicateGroup]?
    private var localSnapshots: [LocalSnapshot] = []
    private var capacity: VolumeCapacity?
    private var categories: [StorageCategory] = []

    /// What the lists show that takes a pass over the whole tree, worked out off the main thread
    /// (a scan of "/" has nearly 4 million nodes: done on the main thread it took seconds in
    /// Release and well over ten in Debug, and the window stopped responding). Nil while it runs.
    private struct Analysis: Sendable {
        var categories: [StorageCategory]
        var unreadable: [Int32]
        var kinds: [KindTotal]
        var suggestions: [UsageSuggestion]
        /// Against the compared scan; nil when nothing is compared.
        var changes: [UsageChange]?
    }
    private var analysis: Analysis?
    /// The files the Largest Files tab shows.
    private var largestShown: [Int32]?
    /// Goes up with every analysis and largest-files request: older results are dropped.
    private var analysisGeneration = 0
    private var largestGeneration = 0

    private var scanTask: Task<Void, Never>?
    private var duplicateTask: Task<Void, Never>?
    private var agedTask: Task<Void, Never>?
    private var analysisTask: Task<Void, Never>?
    private var largestTask: Task<Void, Never>?
    var isBusy: Bool { scanTask != nil || duplicateTask != nil }
    /// The place the scan is of (kept open while the window shows it).
    var locationsInUse: Set<ProviderLocation> { tree.map { [$0.root.location] } ?? [] }

    // Controls
    private let folderField = NSTextField()
    private let modePopup = NSPopUpButton()
    private let comparePopup = NSPopUpButton()
    private var scanButton: NSButton!
    private var stopButton: NSButton!
    private let status = NSTextField(wrappingLabelWithString: "")
    private let tabs = NSTabView()

    private let overviewText = NSTextField(wrappingLabelWithString: "")
    private let usageBar = UsageBarView()
    private let overviewList = UsageList(label: "Overview", identifier: "diskUsage.overview")
    private var adminButton: NSButton!
    private var snapshotButton: NSButton!

    private let folderList = UsageList(label: "Folders", identifier: "diskUsage.folders")
    private let treemap = TreemapView()
    private let treemapCaption = NSTextField(labelWithString: "")

    private let largestList = UsageList(label: "Largest files", identifier: "diskUsage.largest")
    private let largestKind = NSPopUpButton()

    private let typesList = UsageList(label: "File types", identifier: "diskUsage.types")

    private let suggestionsList = UsageList(label: "Suggestions", identifier: "diskUsage.suggestions")
    private let monthsPopup = NSPopUpButton()
    private let oldSizePopup = NSPopUpButton()
    private let suggestionDetail = NSTextField(wrappingLabelWithString: "")

    private let duplicatesList = UsageList(label: "Duplicates", identifier: "diskUsage.duplicates")
    private let duplicateMinimum = NSPopUpButton()
    private let duplicateStatus = NSTextField(wrappingLabelWithString: "")
    private var findDuplicatesButton: NSButton!

    private let changesList = UsageList(label: "Changes", identifier: "diskUsage.changes")
    private let changesText = NSTextField(wrappingLabelWithString: "")

    private enum Tab: Int, CaseIterable {
        case overview, folders, largest, types, suggestions, duplicates, changes
        var title: String {
            switch self {
            case .overview: "Overview"
            case .folders: "Folders"
            case .largest: "Largest Files"
            case .types: "File Types"
            case .suggestions: "Suggestions"
            case .duplicates: "Duplicates"
            case .changes: "Changes"
            }
        }
    }

    private enum Key {
        static let mode = "diskUsage.mode"
        static let tab = "diskUsage.tab"
        static let months = "diskUsage.months"
        static let oldSize = "diskUsage.oldSize"
        static let duplicateMinimum = "diskUsage.duplicateMinimum"
    }

    private static let monthChoices: [(String, Int)] = [("3 months", 3), ("6 months", 6), ("1 year", 12), ("2 years", 24)]
    private static let sizeChoices: [(String, Int64)] = [("10 MB", 10_000_000), ("100 MB", 100_000_000), ("500 MB", 500_000_000),
                                                         ("1 GB", 1_000_000_000)]
    private static let duplicateChoices: [(String, Int64)] = [("Any size", 1), ("100 KB", 100_000), ("1 MB", 1_000_000),
                                                              ("10 MB", 10_000_000), ("100 MB", 100_000_000)]
    private static let largestLimit = 1000
    private static let childLimit = 500

    /// Saved scans live in "<data folder>/Disk Usage".
    static func snapshotStore(in dataDirectory: URL) -> UsageSnapshotStore {
        UsageSnapshotStore(folder: dataDirectory.appendingPathComponent("Disk Usage", isDirectory: true))
    }

    init(controller: MainWindowController) {
        self.controller = controller
        defaults = controller.defaults
        settings = controller.settings
        store = Self.snapshotStore(in: controller.dataDirectory)
        mode = UsageSizeMode(rawValue: controller.defaults.string(forKey: Key.mode) ?? "") ?? .onDisk
        let window = CompareNSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 760),
                                     styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                     backing: .buffered, defer: false)
        window.title = "Disk Usage"
        window.basilAutosave("BasilDiskUsageWindow")
        window.contentMinSize = NSSize(width: 860, height: 600)
        super.init(window: window)
        window.delegate = self
        window.onKey = { [weak self] chord in self?.handle(chord) ?? false }
        build()
        if !window.setFrameUsingName("BasilDiskUsageWindow") { window.center() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: Showing

    /// Shows the window for `folder`: a folder inside the last scan is shown in it (Folders tab),
    /// any other folder is scanned.
    func show(folder: VFSPath) {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        if scanTask != nil { return }
        if let tree, let index = tree.index(of: folder) {
            if index != 0 {
                select(tab: .folders)
                revealInFolders(index)
                window?.makeFirstResponder(folderList.outline)
            } else {
                focusCurrentTab()
            }
            say(summary(of: tree), show: false)
            return
        }
        folderField.stringValue = Self.text(for: folder)
        startScan(folder)
    }

    func windowWillClose(_ notification: Notification) {
        scanTask?.cancel()
        duplicateTask?.cancel()
        agedTask?.cancel()
        analysisTask?.cancel()
        largestTask?.cancel()
    }

    private static func text(for folder: VFSPath) -> String {
        folder.location == .local ? folder.path : folder.displayDescription
    }

    // MARK: Layout

    private func build() {
        guard let content = window?.contentView else { return }
        folderField.setAccessibilityLabel("Folder")
        folderField.setAccessibilityIdentifier("diskUsage.folder")
        folderField.placeholderString = "Folder to scan"
        folderField.target = self
        folderField.action = #selector(scanTyped)
        modePopup.addItems(withTitles: UsageSizeMode.allCases.map(\.title))
        modePopup.selectItem(at: UsageSizeMode.allCases.firstIndex(of: mode) ?? 0)
        modePopup.setAccessibilityLabel("Measure")
        modePopup.target = self
        modePopup.action = #selector(modeChanged)
        comparePopup.setAccessibilityLabel("Compare with")
        comparePopup.setAccessibilityIdentifier("diskUsage.compare")
        comparePopup.target = self
        comparePopup.action = #selector(compareChanged)
        scanButton = NSButton(title: "Scan Folder", target: self, action: #selector(scanTyped))
        scanButton.setAccessibilityHelp("Return in the folder field, or Cmd+R to scan again")
        stopButton = NSButton(title: "Stop Scan", target: self, action: #selector(stopScan))
        stopButton.setAccessibilityHelp("Escape while scanning")
        stopButton.isEnabled = false
        let top = Self.row(Self.label("Folder:"), folderField, scanButton, stopButton)
        let second = Self.row(Self.label("Measure:"), modePopup, Self.label("Compare with:"), comparePopup)
        folderField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        status.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        status.setAccessibilityLabel("Status")
        status.setAccessibilityIdentifier("diskUsage.status")
        status.stringValue = "Type a folder and press Return to see what takes its space."

        for tab in Tab.allCases {
            let item = NSTabViewItem(identifier: tab.rawValue)
            item.label = tab.title
            item.view = view(for: tab)
            tabs.addTabViewItem(item)
        }
        tabs.delegate = self
        tabs.setAccessibilityIdentifier("diskUsage.tabs")

        let goButton = NSButton(title: "Go to Item", target: self, action: #selector(goToCursor))
        goButton.setAccessibilityHelp("Return. Shows the item in the active pane")
        let paneButton = NSButton(title: "Show in Pane", target: self, action: #selector(showInPane))
        paneButton.setAccessibilityHelp("Cmd+Return. Lists these items in the active pane, where file commands work on them")
        let trashButton = NSButton(title: "Move to Trash", target: self, action: #selector(trashItems))
        trashButton.setAccessibilityHelp("F8. The selected items, or the item under the cursor")
        let deleteButton = NSButton(title: "Delete Permanently", target: self, action: #selector(deleteItems))
        deleteButton.setAccessibilityHelp("Shift+F8")
        let close = NSButton(title: "Close", target: self, action: #selector(closeWindow))
        close.setAccessibilityHelp("Escape")
        let buttons = Self.row(goButton, paneButton, trashButton, deleteButton, NSView(), close)

        let stack = NSStackView(views: [top, second, status, tabs, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        for view in [top, second, status, tabs, buttons] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true
        }
        tabs.setContentHuggingPriority(.defaultLow, for: .vertical)
        tabs.heightAnchor.constraint(greaterThanOrEqualToConstant: 380).isActive = true
        select(tab: Tab(rawValue: defaults.integer(forKey: Key.tab)) ?? .overview)

        for list in allLists {
            list.isMarked = { [weak self] row in row.node.map { self?.marked.contains($0) ?? false } ?? false }
            list.onActivate = { [weak self] row in self?.activate(row) }
            list.outline.onKey = { [weak self] chord in self?.listKey(chord) ?? false }
        }
        folderList.onCursor = { [weak self] row in
            guard let self, let node = row?.node else { return }
            self.treemap.follow(node)
        }
        suggestionsList.onCursor = { [weak self] row in self?.showSuggestionDetail(row) }
        updateCompareMenu()
    }

    private var allLists: [UsageList] { [overviewList, folderList, largestList, typesList, suggestionsList, duplicatesList, changesList] }

    static func row(_ views: NSView...) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = 10
        return stack
    }

    static func label(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.textColor = Theme.text
        // The controls carry the same names; VoiceOver would read the label twice.
        label.setAccessibilityElement(false)
        return label
    }

    private static func vertical(_ views: [NSView], fill: NSView) -> NSView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 8, bottom: 8, right: 8)
        for view in views {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
            if view !== fill { view.setContentHuggingPriority(.defaultHigh, for: .vertical) }
        }
        fill.setContentHuggingPriority(.init(1), for: .vertical)
        fill.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        // A tab item's view is sized by the tab view through its autoresizing mask; the stack is
        // pinned inside it, so the list fills the tab (a bare stack left the lists of tabs not
        // shown first at zero height).
        let container = NSView()
        container.autoresizingMask = [.width, .height]
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func view(for tab: Tab) -> NSView {
        switch tab {
        case .overview:
            overviewText.setAccessibilityIdentifier("diskUsage.overviewText")
            overviewText.textColor = Theme.text
            usageBar.heightAnchor.constraint(equalToConstant: 26).isActive = true
            adminButton = NSButton(title: "Scan as Administrator", target: self, action: #selector(scanAsAdministrator))
            adminButton.setAccessibilityHelp("Scans the folders that could not be read, after the administrator password")
            snapshotButton = NSButton(title: "Delete Snapshot", target: self, action: #selector(deleteSnapshot))
            snapshotButton.setAccessibilityHelp("Deletes the local Time Machine snapshot under the cursor, after the administrator password")
            return Self.vertical([overviewText, usageBar, overviewList.scroll, Self.row(adminButton, snapshotButton)],
                                 fill: overviewList.scroll)
        case .folders:
            let split = NSSplitView()
            split.isVertical = true
            split.dividerStyle = .thin
            split.addArrangedSubview(folderList.scroll)
            treemapCaption.textColor = Theme.text
            treemapCaption.lineBreakMode = .byTruncatingMiddle
            treemapCaption.setAccessibilityElement(false)
            let mapStack = NSStackView(views: [treemapCaption, treemap])
            mapStack.orientation = .vertical
            mapStack.alignment = .leading
            mapStack.spacing = 4
            treemap.widthAnchor.constraint(equalTo: mapStack.widthAnchor).isActive = true
            mapStack.distribution = .fill
            treemapCaption.setContentHuggingPriority(.required, for: .vertical)
            treemap.setContentHuggingPriority(.init(1), for: .vertical)
            treemap.setContentCompressionResistancePriority(.init(1), for: .vertical)
            treemap.heightAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
            split.addArrangedSubview(mapStack)
            folderList.scroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 360).isActive = true
            mapStack.widthAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
            treemap.colorOf = { [weak self] node in self?.color(of: node) ?? Theme.treemapOther }
            treemap.describe = { [weak self] node in self?.treemapSentence(node) ?? "" }
            treemap.isMarked = { [weak self] node in self?.marked.contains(node) ?? false }
            treemap.onActivate = { [weak self] node in self?.goTo(node) }
            treemap.onZoom = { [weak self] folder in self?.treemapZoomed(folder) }
            treemap.onCursor = { [weak self] node in self?.treemapMoved(node) }
            treemap.setAccessibilityHelp("Arrow keys move between the items, Return goes into a folder, Backspace goes back out")
            return Self.vertical([split], fill: split)
        case .largest:
            largestKind.addItem(withTitle: "All kinds")
            largestKind.addItems(withTitles: FileKind.allCases.map(\.title))
            largestKind.setAccessibilityLabel("Show")
            largestKind.target = self
            largestKind.action = #selector(refreshLargest)
            return Self.vertical([Self.row(Self.label("Show:"), largestKind), largestList.scroll], fill: largestList.scroll)
        case .types:
            return Self.vertical([typesList.scroll], fill: typesList.scroll)
        case .suggestions:
            monthsPopup.addItems(withTitles: Self.monthChoices.map(\.0))
            monthsPopup.selectItem(at: defaults.object(forKey: Key.months) as? Int ?? 1)
            monthsPopup.setAccessibilityLabel("Not opened for")
            oldSizePopup.addItems(withTitles: Self.sizeChoices.map(\.0))
            oldSizePopup.selectItem(at: defaults.object(forKey: Key.oldSize) as? Int ?? 1)
            oldSizePopup.setAccessibilityLabel("Larger than")
            for popup in [monthsPopup, oldSizePopup] {
                popup.target = self
                popup.action = #selector(agedOptionsChanged)
            }
            suggestionDetail.textColor = Theme.text
            suggestionDetail.setAccessibilityLabel("About the suggestion")
            suggestionDetail.setAccessibilityIdentifier("diskUsage.suggestionDetail")
            return Self.vertical([Self.row(Self.label("Files and apps not opened for:"), monthsPopup,
                                           Self.label("Files larger than:"), oldSizePopup),
                                  suggestionsList.scroll, suggestionDetail], fill: suggestionsList.scroll)
        case .duplicates:
            duplicateMinimum.addItems(withTitles: Self.duplicateChoices.map(\.0))
            duplicateMinimum.selectItem(at: defaults.object(forKey: Key.duplicateMinimum) as? Int ?? 2)
            duplicateMinimum.setAccessibilityLabel("Smallest file")
            findDuplicatesButton = NSButton(title: "Find Duplicates", target: self, action: #selector(findDuplicates))
            findDuplicatesButton.setAccessibilityHelp("Reads the files of the same size and compares their content")
            duplicateStatus.textColor = Theme.text
            duplicateStatus.setAccessibilityIdentifier("diskUsage.duplicateStatus")
            duplicateStatus.stringValue = "Find Duplicates reads files of the same size and compares their content."
            let oldest = NSButton(title: "Select All but Oldest", target: self, action: #selector(selectAllButOldest))
            let newest = NSButton(title: "Select All but Newest", target: self, action: #selector(selectAllButNewest))
            let none = NSButton(title: "Deselect All", target: self, action: #selector(deselectAll))
            return Self.vertical([Self.row(Self.label("Smallest file:"), duplicateMinimum, findDuplicatesButton),
                                  duplicateStatus, duplicatesList.scroll, Self.row(oldest, newest, none)],
                                 fill: duplicatesList.scroll)
        case .changes:
            changesText.textColor = Theme.text
            changesText.setAccessibilityIdentifier("diskUsage.changesText")
            return Self.vertical([changesText, changesList.scroll], fill: changesList.scroll)
        }
    }

    private var currentTab: Tab {
        tabs.selectedTabViewItem.flatMap { $0.identifier as? Int }.flatMap(Tab.init) ?? .overview
    }

    private func select(tab: Tab) {
        tabs.selectTabViewItem(at: tab.rawValue)
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        defaults.set(currentTab.rawValue, forKey: Key.tab)
        if currentTab == .suggestions, agedFiles == nil { refreshAged() }
    }

    private var primaryList: UsageList {
        switch currentTab {
        case .overview: overviewList
        case .folders: folderList
        case .largest: largestList
        case .types: typesList
        case .suggestions: suggestionsList
        case .duplicates: duplicatesList
        case .changes: changesList
        }
    }

    private func focusCurrentTab() {
        window?.makeFirstResponder(primaryList.outline)
    }

    // MARK: Words

    private var formatters: DisplayFormatters { settings.formatters }
    private func size(_ bytes: Int64) -> String { formatters.size.string(bytes) }

    private func percent(_ part: Int64, of whole: Int64) -> String {
        guard whole > 0 else { return "" }
        let value = Double(part) / Double(whole) * 100
        if value > 0, value < 1 { return "less than 1 percent" }
        return "\(Int(value.rounded())) percent"
    }

    private func count(_ n: Int, _ word: String) -> String {
        guard n != 1 else { return "1 \(word)" }
        let plural = word.hasSuffix("y") && !"aeiou".contains(word.dropLast().last ?? "a")
            ? word.dropLast() + "ies" : word + "s"
        return "\(n.formatted()) \(plural)"
    }

    private func summary(of tree: UsageTree) -> String {
        let root = tree.rootNode
        var text = "\(placeName(tree)), \(size(root.size(mode))) \(mode == .onDisk ? "on disk" : "in files"), "
            + "\(count(Int(root.files), "file")), \(count(Int(root.folders), "folder"))"
        let unreadable = analysis?.unreadable.count ?? 0
        if unreadable > 0 { text += ", \(count(unreadable, "folder")) could not be read" }
        return text
    }

    private func placeName(_ tree: UsageTree) -> String {
        tree.root.isRoot ? (capacity?.name ?? Self.text(for: tree.root)) : tree.root.displayName
    }

    /// "Movies/Trips" for a node's folder, "" for the root.
    private func folderText(_ node: Int32) -> String {
        guard let tree else { return "" }
        let parent = tree[node].parent
        return parent <= 0 ? placeName(tree) : tree.relativePath(parent)
    }

    private func color(of node: Int32) -> NSColor {
        switch tree?.kind(of: node) ?? .other {
        case .video: Theme.treemapVideo
        case .audio: Theme.treemapAudio
        case .images: Theme.treemapImages
        case .documents: Theme.treemapDocuments
        case .archives: Theme.treemapArchives
        case .apps: Theme.treemapApps
        case .code: Theme.treemapCode
        case .system: Theme.treemapSystem
        case .other: Theme.treemapOther
        }
    }

    private func kindWord(_ node: Int32) -> String {
        guard let tree else { return "" }
        let value = tree[node]
        switch value.kind {
        case .folder: return value.flags.contains(.package) ? (tree.fileExtension(node) == "app" ? "app" : "package") : "folder"
        case .symlink: return "link"
        case .volume: return "other volume"
        case .other: return "special file"
        case .file: return tree.kind(of: node)?.word ?? "file"
        }
    }

    /// Facts about a node beyond name and size: files inside, sharing, change since the compared scan.
    private func notes(_ node: Int32) -> [String] {
        guard let tree else { return [] }
        let value = tree[node]
        var notes: [String] = []
        if value.kind == .folder {
            notes.append(count(Int(value.files), "file"))
            if value.flags.contains(.unreadable) { notes.append("could not be read") }
        }
        if value.kind == .volume, let used = tree.volumeUsed[node] { notes.append("another volume, \(size(used)) used, not counted") }
        if value.flags.contains(.hardLinkCopy) { notes.append("another name of a file counted elsewhere") }
        if value.flags.contains(.shared), mode == .onDisk {
            notes.append("shares space with copies, deleting frees \(size(value.privateSize))")
        }
        if let change = change(of: node) { notes.append(change) }
        return notes
    }

    /// "plus 2 GB since 3 December", "new since 3 December", nil when unchanged or not compared.
    private func change(of node: Int32) -> String? {
        guard let tree, let snapshot else { return nil }
        let when = snapshot.date.formatted(date: .abbreviated, time: .omitted)
        guard let before = snapshot.size(of: node, in: tree, mode: mode) else {
            return tree[node].kind == .folder ? "new since \(when)" : nil
        }
        let delta = tree[node].size(mode) - before
        guard abs(delta) >= max(1_000_000, before / 100) else { return nil }
        return "\(delta > 0 ? "plus" : "minus") \(size(abs(delta))) since \(when)"
    }

    private func treemapSentence(_ node: Int32) -> String {
        guard let tree else { return "" }
        let value = tree[node]
        let parentSize = tree[max(0, value.parent)].size(mode)
        return ([tree.name(node), size(value.size(mode)), percent(value.size(mode), of: parentSize), kindWord(node)] + notes(node))
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func say(_ message: String, show: Bool = true) {
        if show { status.stringValue = message }
        controller?.announce(message)
    }

    // MARK: Scanning

    @objc private func scanTyped() {
        guard scanTask == nil, let controller else { return }
        let text = folderField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return say("Type the folder to scan.") }
        let current = tree?.root ?? controller.activePane.model.directory
        guard let folder = text == tree.map({ Self.text(for: $0.root) }) ? tree?.root
                : controller.resolve(text, relativeTo: current) else {
            return say("Not found: \(text)")
        }
        startScan(folder)
    }

    @objc private func rescan() {
        guard let root = tree?.root else { return scanTyped() }
        startScan(root)
    }

    private func startScan(_ folder: VFSPath) {
        guard scanTask == nil, let controller else { return }
        let registry = controller.providers
        let name = folder.isRoot ? Self.text(for: folder) : folder.displayName
        status.stringValue = "Scanning \(name)"
        scanButton.isEnabled = false
        stopButton.isEnabled = true
        duplicateTask?.cancel()
        let notice = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled, self.scanTask != nil else { return }
            self.controller?.announce("Scanning")
        }
        let me = WeakReference(self)
        scanTask = Task { [weak self] in
            let started = ContinuousClock.now
            let result: Result<UsageTree, Error>
            do {
                let tree = try await UsageScanner.scan(folder, registry: registry) { progress in
                    Task { @MainActor in me.value?.showProgress(progress, in: name) }
                }
                result = .success(tree)
            } catch {
                result = .failure(error)
            }
            notice.cancel()
            guard let self else { return }
            self.scanTask = nil
            self.scanButton.isEnabled = true
            self.stopButton.isEnabled = false
            switch result {
            case .success(let tree):
                self.adopt(tree, took: ContinuousClock.now - started)
            case .failure(is CancellationError):
                self.say("Scan stopped")
            case .failure(let error):
                self.say("Could not scan \(name): \(error.localizedDescription)")
            }
        }
    }

    private func showProgress(_ progress: UsageScanProgress, in name: String) {
        guard scanTask != nil else { return }
        let place = progress.folder.isEmpty ? name : progress.folder
        status.stringValue = "Scanning \(place), \(progress.items.formatted()) items, \(size(progress.bytes)) so far"
    }

    @objc private func stopScan() {
        scanTask?.cancel()
    }

    private func adopt(_ scanned: UsageTree, took: Duration) {
        tree = scanned
        treeVersion += 1
        marked = []
        duplicates = nil
        agedFiles = nil
        agedApps = nil
        snapshot = nil
        analysis = nil
        largestShown = nil
        for list in allLists { list.forgetCache() }
        folderField.stringValue = Self.text(for: scanned.root)
        let localPath = controller?.providers.localPath(of: scanned.root)?.path
        capacity = localPath.flatMap(VolumeCapacity.of)
        // Earlier scans of this folder (the newest is loaded with the analysis), then this one
        // saved for next time.
        snapshotInfos = store.list(for: scanned.root)
        let save = store
        Task.detached(priority: .utility) { try? save.save(scanned) }
        updateCompareMenu()
        status.stringValue = "Scanned, reading the results"
        rebuildAll(loading: snapshotInfos.first, announceScan: took)
        if let localPath { loadLocalSnapshots(for: localPath) }
        refreshAged()
        focusCurrentTab()
    }

    // MARK: Building the lists

    /// Every list: the cheap ones at once, the rest once `analyze` is done.
    private func rebuildAll(loading info: UsageSnapshot.Info? = nil, announceScan took: Duration? = nil) {
        guard tree != nil else { return }
        rebuildFolders()
        refreshLargest()
        rebuildDuplicates()
        analyze(loading: info, announceScan: took)
    }

    /// Works out categories, unreadable folders, file types, space hogs and changes in the
    /// background, then shows them. `info` is a saved scan to load and compare with first.
    /// `took` (after a scan) says the scan's summary once the results are shown.
    private func analyze(loading info: UsageSnapshot.Info? = nil, announceScan took: Duration? = nil) {
        guard let tree, let registry = controller?.providers else { return }
        analysisTask?.cancel()
        analysisGeneration += 1
        let generation = analysisGeneration
        // A new tree shows "looking" until its results are in; a changed one (deletions, the
        // measure) keeps the previous results meanwhile.
        if analysis == nil {
            rebuildOverview()
            rebuildTypes()
            rebuildSuggestions()
            rebuildChanges()
        }
        let mode = mode, home = home, store = store
        let compared = snapshot
        analysisTask = Task { [weak self] in
            let (result, loaded) = await Task.detached(priority: .userInitiated) { () -> (Analysis, UsageSnapshot?) in
                let local: (VFSPath) -> String? = { registry.localPath(of: $0)?.path }
                let snapshot = info.map { try? store.load($0) } ?? compared
                let isLocal = local(tree.root) != nil
                let changes = snapshot.map {
                    $0.changes(in: tree, mode: mode, minimum: max(1_000_000, tree.rootNode.size(mode) / 2000))
                }
                let result = Analysis(
                    categories: isLocal ? StorageCategories.find(in: tree, mode: mode, home: home, localPath: local) : [],
                    unreadable: tree.unreadable,
                    kinds: tree.kindTotals(by: mode),
                    suggestions: SpaceHogs.find(in: tree, mode: mode, home: home, localPath: local),
                    changes: changes)
                return (result, snapshot)
            }.value
            guard let self, !Task.isCancelled, self.analysisGeneration == generation else { return }
            self.analysisTask = nil
            self.analysis = result
            self.categories = result.categories
            self.suggestions = result.suggestions
            if info != nil {
                // Folder and largest-file rows say what changed since the compared scan.
                self.snapshot = loaded
                self.updateCompareMenu()
                self.rebuildFolders()
                if let files = self.largestShown { self.showLargest(files) }
            }
            self.rebuildOverview()
            self.rebuildTypes()
            self.rebuildSuggestions()
            self.rebuildChanges()
            if let took, let tree = self.tree {
                let seconds = took.components.seconds
                var text = self.summary(of: tree)
                if seconds >= 2 { text += ", scanned in \(self.count(Int(seconds), "second"))" }
                self.say(text)
            }
        }
    }

    /// After deletions: every list again, keeping cursors.
    private func treeChanged() {
        treeVersion += 1
        marked = marked.filter { !(tree?.isGone($0) ?? true) }
        rebuildAll()
        treemap.tree = tree
        if let tree { treemap.show(folder: tree.isGone(treemap.zoom) ? 0 : treemap.zoom, cursor: treemap.cursor) }
    }

    private func nodeRow(_ list: UsageList, _ node: Int32, share whole: Int64, details: [String]? = nil,
                         children: Bool = false) -> UsageRow {
        guard let tree else { return list.row("none") }
        let value = tree[node]
        let row = list.row("n\(node)", .node(node))
        row.name = tree.name(node) + (value.kind == .folder && !value.flags.contains(.package) ? "/" : "")
        row.size = size(value.size(mode))
        row.share = whole > 0 ? Double(value.size(mode)) / Double(whole) : nil
        row.barColor = value.kind == .file ? color(of: node) : nil
        let facts = details ?? notes(node)
        row.details = facts.joined(separator: ", ")
        row.spoken = ([tree.name(node), size(value.size(mode)), whole > 0 ? percent(value.size(mode), of: whole) : "",
                       value.kind == .file || value.kind == .folder ? "" : kindWord(node)] + facts)
            .filter { !$0.isEmpty }.joined(separator: ", ")
        if children, value.kind == .folder, value.childCount > 0 {
            row.makeChildren = { [weak self, weak list] in
                guard let self, let list else { return [] }
                return self.folderChildren(list, of: node)
            }
        }
        return row
    }

    /// A folder's items, largest first; past 500 one row sums up the rest.
    private func folderChildren(_ list: UsageList, of folder: Int32) -> [UsageRow] {
        guard let tree else { return [] }
        let whole = tree[folder].size(mode)
        let items = tree.sortedChildren(folder, by: mode)
        var rows = items.prefix(Self.childLimit).map { nodeRow(list, $0, share: whole, children: true) }
        if items.count > Self.childLimit {
            let rest = items.dropFirst(Self.childLimit)
            let bytes = rest.reduce(0) { $0 + tree[$1].size(mode) }
            let row = list.row("more\(folder)", .more(folder))
            row.name = "\(rest.count.formatted()) smaller items"
            row.size = size(bytes)
            row.spoken = "\(rest.count.formatted()) smaller items, \(size(bytes)) together. Show in Pane lists the folder"
            rows.append(row)
        }
        return rows
    }

    private func rebuildFolders() {
        guard let tree else { return }
        let root = nodeRow(folderList, 0, share: 0, children: true)
        root.name = placeName(tree)
        root.spoken = ([placeName(tree), size(tree.rootNode.size(mode))] + notes(0)).joined(separator: ", ")
        folderList.show([root])
        if !folderList.outline.isItemExpanded(root) { folderList.outline.expandItem(root) }
        treemap.mode = mode
        treemap.tree = tree
        treemap.show(folder: treemap.zoom < tree.count && !tree.isGone(treemap.zoom) ? treemap.zoom : 0, cursor: treemap.cursor)
        updateTreemapCaption()
    }

    /// Opens the Folders tab's rows down to `node` and puts the cursor there.
    private func revealInFolders(_ node: Int32) {
        guard let tree else { return }
        var chain: [Int32] = []
        var current = node
        while current > 0 {
            chain.append(current)
            current = tree[current].parent
        }
        folderList.reveal(["n0"] + chain.reversed().map { "n\($0)" })
    }

    private func treemapZoomed(_ folder: Int32) {
        guard let tree else { return }
        updateTreemapCaption()
        let items = tree.children(folder).count
        controller?.announce("\(tree.name(folder)), \(size(tree[folder].size(mode))), \(count(items, "item"))")
    }

    private func treemapMoved(_ node: Int32?) {
        guard let node, window?.firstResponder === treemap else { return }
        revealInFolders(node)
    }

    private func updateTreemapCaption() {
        guard let tree else { return }
        let zoom = treemap.zoom
        treemapCaption.stringValue = "Treemap of \(zoom == 0 ? placeName(tree) : tree.relativePath(zoom)), "
            + "\(size(tree[zoom].size(mode))). Return goes in, Backspace goes out."
    }

    private func rebuildOverview() {
        guard let tree else { return }
        let localPath = controller?.providers.localPath(of: tree.root)?.path
        var lines: [String] = []
        var segments: [UsageBarView.Segment] = []
        let palette: [NSColor] = [Theme.treemapDocuments, Theme.treemapApps, Theme.treemapImages, Theme.treemapAudio,
                                  Theme.treemapVideo, Theme.treemapArchives, Theme.treemapCode, Theme.treemapSystem]
        if let capacity {
            lines.append("\(capacity.name): \(size(capacity.used)) used of \(size(capacity.total)), \(size(capacity.free)) free.")
            if capacity.purgeable > 0 {
                lines.append("macOS can free \(size(capacity.purgeable)) more when space runs out (purgeable: caches, iCloud files kept offline, snapshots).")
            }
            let scanned = tree.rootNode.allocated
            if tree.root.isRoot || localPath == "/" {
                let hidden = capacity.used - scanned
                if hidden > 0 {
                    lines.append("\(size(hidden)) of used space is not in this scan: local snapshots, other volumes of the disk, and folders that could not be read.")
                }
            }
            if categories.isEmpty {
                segments.append(.init(title: placeName(tree), bytes: scanned, color: Theme.treemapDocuments))
                segments.append(.init(title: "Rest of the used space", bytes: max(0, capacity.used - scanned), color: Theme.treemapSystem))
            } else {
                for (i, category) in categories.enumerated() where category.bytes > 0 {
                    segments.append(.init(title: category.title, bytes: category.bytes, color: palette[i % palette.count]))
                }
                let counted = categories.reduce(0) { $0 + $1.bytes }
                if capacity.used > counted, mode == .onDisk {
                    segments.append(.init(title: "Not in this scan", bytes: capacity.used - counted, color: Theme.treemapOther))
                }
            }
            segments.append(.init(title: "Free", bytes: capacity.free, color: nil))
            usageBar.show(segments, total: capacity.total, label: "Space on \(capacity.name)", formatter: { [weak self] in
                self?.size($0) ?? ""
            })
        } else {
            lines.append("\(placeName(tree)): \(size(tree.rootNode.size(mode))).")
            usageBar.show([], total: 0, label: "Space", formatter: { _ in "" })
        }
        usageBar.isHidden = capacity == nil
        lines.append(summary(of: tree) + ".")
        if analysis == nil { lines.append("Sorting the results by place.") }
        overviewText.stringValue = lines.joined(separator: " ")

        var rows: [UsageRow] = []
        if !categories.isEmpty {
            let heading = overviewList.row("categories")
            heading.name = "Space by place"
            heading.isHeading = true
            heading.spoken = "Space by place, \(count(categories.count, "entry"))"
            let whole = tree.rootNode.size(mode)
            heading.makeChildren = { [weak self] in
                guard let self else { return [] }
                return self.categories.map { category in
                    let row = self.overviewList.row("c" + category.id, .category(category))
                    row.name = category.title
                    row.size = self.size(category.bytes)
                    row.share = whole > 0 ? Double(category.bytes) / Double(whole) : nil
                    row.spoken = "\(category.title), \(self.size(category.bytes)), \(self.percent(category.bytes, of: whole))"
                    return row
                }
            }
            rows.append(heading)
        }
        let unreadable = analysis?.unreadable ?? []
        if !unreadable.isEmpty {
            let heading = overviewList.row("unreadable")
            heading.name = "Folders that could not be read"
            heading.isHeading = true
            heading.spoken = "\(count(unreadable.count, "folder")) could not be read. Scan as Administrator reads them"
            heading.details = "\(unreadable.count.formatted())"
            heading.makeChildren = { [weak self] in
                guard let self, let tree = self.tree else { return [] }
                return unreadable.filter { !tree.isGone($0) }.prefix(Self.childLimit).map { node in
                    let row = self.overviewList.row("u\(node)", .node(node))
                    row.name = tree.relativePath(node)
                    row.spoken = "\(tree.relativePath(node)), could not be read"
                    return row
                }
            }
            rows.append(heading)
        }
        let heading = overviewList.row("snapshots")
        heading.name = "Local snapshots"
        heading.isHeading = true
        let timeMachine = localSnapshots.filter(\.isTimeMachine).count
        heading.spoken = localSnapshots.isEmpty ? "Local snapshots, none"
            : "Local snapshots, \(count(localSnapshots.count, "snapshot")), \(timeMachine) by Time Machine. Their size cannot be measured"
        heading.details = localSnapshots.isEmpty ? "none" : "\(localSnapshots.count)"
        if !localSnapshots.isEmpty {
            heading.makeChildren = { [weak self] in
                guard let self else { return [] }
                return self.localSnapshots.map { snapshot in
                    let row = self.overviewList.row("s" + snapshot.name, .snapshot(snapshot))
                    row.name = snapshot.title
                    row.details = snapshot.isTimeMachine ? "Time Machine; Delete Snapshot removes it" : "made by macOS, kept"
                    row.spoken = "\(snapshot.title), " + (snapshot.isTimeMachine ? "can be deleted" : "made by macOS, cannot be deleted here")
                    return row
                }
            }
        }
        rows.append(heading)
        overviewList.show(rows)
        for row in rows where row.isExpandable { overviewList.outline.expandItem(row) }
        adminButton.isEnabled = !unreadable.isEmpty && controller?.administratorFiles != nil && localPath != nil
        snapshotButton.isEnabled = localSnapshots.contains(where: \.isTimeMachine)
    }

    private func loadLocalSnapshots(for path: String) {
        let version = treeVersion
        Task { [weak self] in
            let found = await LocalSnapshot.list(for: path)
            guard let self, self.treeVersion == version else { return }
            self.localSnapshots = found
            self.rebuildOverview()
        }
    }

    /// Finds the largest files in the background (a pass over every node), shows them, then asks
    /// what deleting each would free (APFS clones share space).
    @objc private func refreshLargest() {
        guard let tree, let registry = controller?.providers else { return }
        let kind = largestKind.indexOfSelectedItem > 0 ? FileKind.allCases[largestKind.indexOfSelectedItem - 1] : nil
        largestTask?.cancel()
        largestGeneration += 1
        let generation = largestGeneration
        let mode = mode, limit = Self.largestLimit
        let snapshot = tree
        largestTask = Task { [weak self] in
            let files = await Task.detached(priority: .userInitiated) {
                snapshot.largestFiles(limit: limit, by: mode, kind: kind)
            }.value
            guard let self, !Task.isCancelled, self.largestGeneration == generation else { return }
            self.largestShown = files
            self.showLargest(files)
            guard mode == .onDisk else { return }
            let sizes = await Task.detached(priority: .utility) {
                snapshot.privateSizes(of: files) { registry.localPath(of: $0)?.path }
            }.value
            guard !Task.isCancelled, self.largestGeneration == generation,
                  self.tree?.applyPrivateSizes(sizes) == true else { return }
            self.showLargest(files)
        }
    }

    private func showLargest(_ files: [Int32]) {
        guard let tree else { return }
        let files = files.filter { !tree.isGone($0) }
        let whole = tree.rootNode.size(mode)
        largestList.show(files.map { node in
            let value = tree[node]
            var facts = ["in \(folderText(node))"]
            if let date = value.modifiedDate { facts.append("modified \(formatters.date(date))") }
            return nodeRow(largestList, node, share: whole, details: facts + notes(node))
        })
    }

    private func rebuildTypes() {
        guard let tree else { return }
        guard let kinds = analysis?.kinds else {
            let row = typesList.row("looking")
            row.name = "Sorting files by type"
            row.spoken = "Sorting files by type"
            return typesList.show([row])
        }
        let whole = tree.rootNode.size(mode)
        typesList.show(kinds.map { total in
            let row = typesList.row("k\(total.kind.rawValue)", .kind(total.kind))
            row.name = total.kind.title
            row.size = size(total.bytes)
            row.share = whole > 0 ? Double(total.bytes) / Double(whole) : nil
            row.barColor = color(for: total.kind)
            row.details = count(total.files, "file")
            row.spoken = "\(total.kind.title), \(size(total.bytes)), \(percent(total.bytes, of: whole)), \(count(total.files, "file"))"
            row.makeChildren = { [weak self] in
                guard let self else { return [] }
                return total.extensions.prefix(Self.childLimit).map { ext in
                    let row = self.typesList.row("e\(total.kind.rawValue).\(ext.ext)", .fileType(total.kind, ext.ext))
                    let name = ext.ext.isEmpty ? "No extension" : ext.ext
                    row.name = name
                    row.size = self.size(ext.bytes)
                    row.share = whole > 0 ? Double(ext.bytes) / Double(whole) : nil
                    row.barColor = self.color(for: total.kind)
                    row.details = self.count(ext.files, "file")
                    row.spoken = "\(name), \(self.size(ext.bytes)), \(self.percent(ext.bytes, of: whole)), \(self.count(ext.files, "file"))"
                    return row
                }
            }
            return row
        })
    }

    private func color(for kind: FileKind) -> NSColor {
        switch kind {
        case .video: Theme.treemapVideo
        case .audio: Theme.treemapAudio
        case .images: Theme.treemapImages
        case .documents: Theme.treemapDocuments
        case .archives: Theme.treemapArchives
        case .apps: Theme.treemapApps
        case .code: Theme.treemapCode
        case .system: Theme.treemapSystem
        case .other: Theme.treemapOther
        }
    }

    private var months: Int { Self.monthChoices[safe: monthsPopup.indexOfSelectedItem]?.1 ?? 6 }
    private var oldMinimum: Int64 { Self.sizeChoices[safe: oldSizePopup.indexOfSelectedItem]?.1 ?? 100_000_000 }

    @objc private func agedOptionsChanged() {
        defaults.set(monthsPopup.indexOfSelectedItem, forKey: Key.months)
        defaults.set(oldSizePopup.indexOfSelectedItem, forKey: Key.oldSize)
        refreshAged()
    }

    /// Files and apps not opened for long: Spotlight is asked in the background.
    private func refreshAged() {
        guard let tree, let registry = controller?.providers else { return }
        agedTask?.cancel()
        agedFiles = nil
        agedApps = nil
        rebuildSuggestions()
        let version = treeVersion
        let snapshot = tree
        let cutoff = Calendar.current.date(byAdding: .month, value: -months, to: Date()) ?? Date()
        let minimum = oldMinimum
        let mode = mode
        let home = home
        agedTask = Task { [weak self] in
            let found = await Task.detached(priority: .utility) { () -> ([AgedItem], [AgedItem], [Int32: Int64]) in
                let local: (VFSPath) -> String? = { registry.localPath(of: $0)?.path }
                let files = AgedItems.files(in: snapshot, mode: mode, minimumSize: minimum, cutoff: cutoff, home: home, localPath: local)
                let apps = AgedItems.apps(in: snapshot, mode: mode, cutoff: cutoff, localPath: local)
                return (files, apps, snapshot.privateSizes(of: files.map(\.index), localPath: local))
            }.value
            guard let self, !Task.isCancelled, self.treeVersion == version else { return }
            self.tree?.applyPrivateSizes(found.2)
            self.agedFiles = found.0
            self.agedApps = found.1
            self.rebuildSuggestions()
        }
    }

    private func rebuildSuggestions() {
        guard let tree else { return }
        let whole = tree.rootNode.size(mode)
        var rows: [UsageRow] = []

        let hogs = suggestionsList.row("hogs")
        hogs.name = "Known space hogs"
        hogs.isHeading = true
        let hogBytes = suggestions.reduce(0) { $0 + $1.bytes(in: tree, by: mode) }
        hogs.size = size(hogBytes)
        if analysis == nil {
            hogs.size = ""
            hogs.details = "looking"
            hogs.spoken = "Known space hogs, looking"
        } else {
            hogs.details = ""
            hogs.spoken = suggestions.isEmpty ? "Known space hogs, none found"
                : "Known space hogs, \(count(suggestions.count, "suggestion")), \(size(hogBytes))"
        }
        if analysis != nil, !suggestions.isEmpty {
            hogs.makeChildren = { [weak self] in
                guard let self, let tree = self.tree else { return [] }
                return self.suggestions.map { suggestion in
                    let bytes = suggestion.bytes(in: tree, by: self.mode)
                    let row = self.suggestionsList.row("h" + suggestion.id, .suggestion(suggestion))
                    let safety = suggestion.safety == .safe ? "safe to remove" : "look before removing"
                    let targets = suggestion.liveTargets(in: tree)
                    row.name = suggestion.title
                    row.size = self.size(bytes)
                    row.share = whole > 0 ? Double(bytes) / Double(whole) : nil
                    row.details = "\(safety), \(self.count(targets.count, "item"))"
                    row.spoken = "\(suggestion.title), \(self.size(bytes)), \(safety), \(self.count(targets.count, "item"))"
                    row.makeChildren = { [weak self] in
                        guard let self, let tree = self.tree else { return [] }
                        return suggestion.liveTargets(in: tree).sorted { tree[$0].size(self.mode) > tree[$1].size(self.mode) }
                            .prefix(Self.childLimit).map { node in
                                self.nodeRow(self.suggestionsList, node, share: bytes,
                                             details: ["in \(self.folderText(node))"] + self.notes(node))
                            }
                    }
                    return row
                }
            }
        }
        rows.append(hogs)

        for (id, title, items) in [("oldFiles", "Files not opened for \(Self.monthChoices[safe: monthsPopup.indexOfSelectedItem]?.0 ?? "")", agedFiles),
                                   ("oldApps", "Apps not opened for \(Self.monthChoices[safe: monthsPopup.indexOfSelectedItem]?.0 ?? "")", agedApps)] {
            let heading = suggestionsList.row(id)
            heading.name = title
            heading.isHeading = true
            guard let items else {
                heading.details = "looking"
                heading.spoken = "\(title), looking"
                rows.append(heading)
                continue
            }
            let live = items.filter { !tree.isGone($0.index) }
            let bytes = live.reduce(0) { $0 + tree[$1.index].size(mode) }
            heading.size = size(bytes)
            heading.spoken = live.isEmpty ? "\(title), none" : "\(title), \(count(live.count, "item")), \(size(bytes))"
            if !live.isEmpty {
                heading.makeChildren = { [weak self] in
                    guard let self else { return [] }
                    return live.prefix(Self.largestLimit).map { item in
                        let used = item.lastUsed.map { "last opened \(self.formatters.date($0))" } ?? "never opened"
                        return self.nodeRow(self.suggestionsList, item.index, share: bytes,
                                            details: ["in \(self.folderText(item.index))", used] + self.notes(item.index))
                    }
                }
            }
            rows.append(heading)
        }
        suggestionsList.show(rows)
        suggestionsList.outline.expandItem(hogs)
    }

    private func showSuggestionDetail(_ row: UsageRow?) {
        guard let row else { return suggestionDetail.stringValue = "" }
        switch row.payload {
        case .suggestion(let suggestion):
            suggestionDetail.stringValue = suggestion.explanation
        default:
            if row.id == "oldFiles" {
                suggestionDetail.stringValue = "Large files outside Library and system folders that Spotlight says were not opened since then, and not changed or added either."
            } else if row.id == "oldApps" {
                suggestionDetail.stringValue = "Apps (not Apple's) not opened since then. Deleting an app offers to remove what it left in Library."
            } else if row.id == "hogs" {
                suggestionDetail.stringValue = "Places known to grow: caches, build folders, installers, backups. \"Safe to remove\" ones are made again when needed."
            }
        }
    }

    private func rebuildDuplicates() {
        guard let tree else { return }
        guard let duplicates else {
            duplicatesList.show([])
            return
        }
        let groups = duplicates.filter { $0.liveFiles(in: tree).count > 1 }
        let rows = groups.prefix(2000).map { group -> UsageRow in
            let files = group.liveFiles(in: tree)
            let freeable = group.freeable(in: tree)
            let row = duplicatesList.row("d\(group.id)", .duplicates(group))
            let name = tree.name(files[0])
            row.name = "\(files.count) copies of \(name)"
            row.size = size(group.size)
            row.isHeading = true
            row.details = group.isCloned(in: tree) ? "clones sharing their space, nothing to free" : "\(size(freeable)) can be freed"
            row.spoken = "\(files.count) copies of \(name), \(size(group.size)) each, " + row.details
            row.makeChildren = { [weak self] in
                guard let self, let tree = self.tree else { return [] }
                return group.liveFiles(in: tree).map { node in
                    var facts = ["in \(self.folderText(node))"]
                    if let date = tree[node].modifiedDate { facts.append("modified \(self.formatters.date(date))") }
                    return self.nodeRow(self.duplicatesList, node, share: 0, details: facts)
                }
            }
            return row
        }
        duplicatesList.show(rows)
        if rows.count <= 300 { for row in rows { duplicatesList.outline.expandItem(row) } }
    }

    private func rebuildChanges() {
        guard let tree else { return }
        guard let snapshot else {
            changesText.stringValue = "No earlier scan of this folder to compare with. The next scan will show what changed since this one."
            changesList.show([])
            return
        }
        let when = snapshot.date.formatted(date: .long, time: .shortened)
        guard let changes = analysis?.changes else {
            changesText.stringValue = "Comparing with the scan of \(when)."
            changesList.show([])
            return
        }
        let delta = tree.rootNode.size(mode) - snapshot.total(mode)
        let minimum = max(1_000_000, tree.rootNode.size(mode) / 2000)
        changesText.stringValue = "Compared with the scan of \(when): \(delta >= 0 ? "plus" : "minus") \(size(abs(delta))) in all. "
            + (changes.isEmpty ? "Nothing changed by more than \(size(minimum))." : "\(count(changes.count, "place")) changed by \(size(minimum)) or more.")
        changesList.show(changes.prefix(Self.largestLimit).map { change in
            let row = changesList.row("ch" + change.relativePath, .change(change))
            row.name = change.relativePath + (change.isFolder ? "/" : "")
            let what: String = switch (change.before, change.after) {
            case (nil, let after?): "new, \(size(after))"
            case (let before?, nil): "gone, was \(size(before))"
            case (let before?, let after?): "\(change.delta >= 0 ? "plus" : "minus") \(size(abs(change.delta))), now \(size(after)), was \(size(before))"
            default: ""
            }
            row.size = (change.delta >= 0 ? "+" : "-") + size(abs(change.delta))
            row.details = what
            row.spoken = "\(change.relativePath), \(what)"
            return row
        })
    }

    // MARK: Compare and mode

    private func updateCompareMenu() {
        comparePopup.removeAllItems()
        comparePopup.addItem(withTitle: "Nothing")
        let ownDate = tree?.scannedAt
        for info in snapshotInfos where info.date != ownDate {
            comparePopup.addItem(withTitle: "Scan of \(info.date.formatted(date: .abbreviated, time: .shortened))")
            comparePopup.lastItem?.representedObject = info.url
        }
        comparePopup.menu?.addItem(.separator())
        comparePopup.addItem(withTitle: "Delete Saved Scans of This Folder")
        comparePopup.lastItem?.tag = 1
        comparePopup.lastItem?.isEnabled = !snapshotInfos.isEmpty
        if let snapshot, let index = comparePopup.itemArray.firstIndex(where: {
            ($0.representedObject as? URL).flatMap { url in snapshotInfos.first { $0.url == url }?.date } == snapshot.date
        }) {
            comparePopup.selectItem(at: index)
        } else {
            comparePopup.selectItem(at: 0)
        }
    }

    /// Settings deleted every saved scan: nothing left to compare with.
    func savedScansDeleted() {
        snapshotInfos = []
        snapshot = nil
        updateCompareMenu()
        guard tree != nil else { return }
        rebuildChanges()
        rebuildFolders()
        if let largestShown { showLargest(largestShown) }
    }

    @objc private func compareChanged() {
        guard let item = comparePopup.selectedItem else { return }
        if item.tag == 1 {
            if let root = tree?.root { for info in store.list(for: root) { store.delete(info) } }
            snapshotInfos = []
            snapshot = nil
            updateCompareMenu()
            say("Saved scans of this folder deleted")
        } else if let url = item.representedObject as? URL, let info = snapshotInfos.first(where: { $0.url == url }) {
            // Loaded and compared in the background; the lists follow when it is done.
            guard tree != nil else { return }
            changesText.stringValue = "Comparing with the scan of \(info.date.formatted(date: .long, time: .shortened))."
            changesList.show([])
            return analyze(loading: info)
        } else {
            snapshot = nil
        }
        guard tree != nil else { return }
        rebuildChanges()
        rebuildFolders()
        if let largestShown { showLargest(largestShown) }
    }

    @objc private func modeChanged() {
        mode = UsageSizeMode.allCases[safe: modePopup.indexOfSelectedItem] ?? .onDisk
        defaults.set(mode.rawValue, forKey: Key.mode)
        guard tree != nil else { return }
        rebuildAll()
        refreshAged()
        say(mode.title)
    }

    // MARK: Keys

    private func handle(_ chord: KeyChord) -> Bool {
        let responder = window?.firstResponder
        let inList = responder is UsageOutlineView || responder === treemap
        switch chord {
        case KeyChord(.escape):
            if scanTask != nil { stopScan() } else if duplicateTask != nil { duplicateTask?.cancel() } else { closeWindow() }
        case KeyChord(.character("w"), .command): closeWindow()
        case KeyChord(.character("r"), .command), KeyChord(.function(2)): rescan()
        case KeyChord(.function(8)), KeyChord(.forwardDelete):
            guard inList else { return false }
            delete(permanently: false)
        case KeyChord(.function(8), .shift), KeyChord(.forwardDelete, .shift):
            guard inList else { return false }
            delete(permanently: true)
        case KeyChord(.space):
            guard inList else { return false }
            toggleMark()
        case KeyChord(.enter, .command):
            showInPane()
        case KeyChord(.character("a"), .command):
            guard inList else { return false }
            selectAllInList()
        default:
            if case .character(let digit) = chord.key, chord.modifiers == .command, let n = Int(digit), (1...Tab.allCases.count).contains(n) {
                select(tab: Tab(rawValue: n - 1) ?? .overview)
                focusCurrentTab()
                return true
            }
            return false
        }
        return true
    }

    /// Keys of the lists themselves.
    private func listKey(_ chord: KeyChord) -> Bool {
        switch chord {
        case KeyChord(.enter):
            goToCursor()
            return true
        default:
            return false
        }
    }

    // MARK: Selection

    /// The node under the cursor of the focused list or the treemap (or the current tab's list).
    private var cursorNode: Int32? {
        if window?.firstResponder === treemap { return treemap.cursor }
        return focusedList.selected?.node
    }

    private var focusedList: UsageList {
        allLists.first { window?.firstResponder === $0.outline } ?? primaryList
    }

    private func toggleMark() {
        guard let node = cursorNode, let tree, node != 0 else { return NSSound.beep() }
        if marked.contains(node) { marked.remove(node) } else { marked.insert(node) }
        let message = marked.isEmpty ? "Deselected" : "\(marked.contains(node) ? "Selected" : "Deselected"), \(FeedbackText.items(marked.count))"
        refreshMarks()
        Announcement.postImmediately(message)
        _ = tree
        if window?.firstResponder === treemap {
            treemap.postCursor()
        } else {
            let list = focusedList
            let row = list.outline.selectedRow
            if row + 1 < list.outline.numberOfRows {
                list.outline.selectRowIndexes(IndexSet(integer: row + 1), byExtendingSelection: false)
                list.outline.scrollRowToVisible(row + 1)
            }
        }
    }

    private func selectAllInList() {
        let list = focusedList
        var added = 0
        for i in 0..<list.outline.numberOfRows {
            if let node = (list.outline.item(atRow: i) as? UsageRow)?.node, node != 0, marked.insert(node).inserted { added += 1 }
        }
        refreshMarks()
        controller?.announce("Selected, \(FeedbackText.items(marked.count))")
    }

    private func refreshMarks() {
        for list in allLists { list.redisplay() }
        treemap.refresh()
    }

    @objc private func deselectAll() {
        marked = []
        refreshMarks()
        controller?.announce("Deselected")
    }

    @objc private func selectAllButOldest() { selectDuplicates(keepingNewest: false) }
    @objc private func selectAllButNewest() { selectDuplicates(keepingNewest: true) }

    private func selectDuplicates(keepingNewest: Bool) {
        guard let tree, let duplicates else { return say("Find duplicates first.") }
        var count = 0
        for group in duplicates {
            let files = group.liveFiles(in: tree) // Oldest first.
            guard files.count > 1, !group.isCloned(in: tree) else { continue }
            let keep = keepingNewest ? files.last : files.first
            for file in files where file != keep {
                marked.insert(file)
                count += 1
            }
        }
        refreshMarks()
        let freed = marked.reduce(Int64(0)) { $0 + tree[$1].privateSize }
        say("Selected \(FeedbackText.items(count)), \(size(freed)) can be freed")
    }

    // MARK: Actions

    private func activate(_ row: UsageRow) {
        switch row.payload {
        case .node(let node): goTo(node)
        case .change(let change): if let node = change.index { goTo(node) } else { NSSound.beep() }
        case .suggestion(let suggestion): if let place = suggestion.places.first { goTo(place) }
        case .category(let category): if let place = category.places.first { goTo(place) } else { NSSound.beep() }
        case .kind, .fileType: showInPane()
        case .more(let folder): goTo(folder)
        case .duplicates, .none, .snapshot:
            let outline = focusedList.outline
            if row.isExpandable {
                if outline.isItemExpanded(row) { outline.collapseItem(row) } else { outline.expandItem(row) }
            } else {
                NSSound.beep()
            }
        }
    }

    @objc private func goToCursor() {
        if window?.firstResponder === treemap, let node = treemap.cursor { return goTo(node) }
        guard let row = focusedList.selected else { return NSSound.beep() }
        activate(row)
    }

    /// The active pane shows the item: a folder is opened, anything else is shown in its folder with the cursor on it.
    private func goTo(_ node: Int32) {
        guard let tree, let controller else { return }
        let path = tree.path(node)
        let pane = controller.activePane
        let value = tree[node]
        if value.kind == .folder, !value.flags.contains(.package) || node == 0 {
            pane.navigate(to: path, cursor: nil)
        } else if let folder = path.parent {
            pane.navigate(to: folder, cursor: path)
        }
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.makeFirstResponder(pane.tableView)
    }

    private func fileItem(_ node: Int32) -> FileItem? {
        guard let tree else { return nil }
        let value = tree[node]
        let kind: FileItem.Kind = switch value.kind {
        case .folder, .volume: .directory
        case .symlink: .symlink(target: .unknown)
        case .file: .file
        case .other: .other
        }
        return FileItem(path: tree.path(node), kind: kind, size: value.kind == .file ? value.logical : nil,
                        modified: value.modifiedDate, isHidden: value.flags.contains(.hidden))
    }

    /// The nodes the current list is about (for Show in Pane): the selected ones, else the list's items.
    private func listedNodes() -> (nodes: [Int32], title: String)? {
        guard let tree else { return nil }
        if !marked.isEmpty { return (marked.filter { !tree.isGone($0) }.sorted(), "Disk Usage: selected items") }
        let row = focusedList.selected
        switch currentTab {
        case .largest:
            return (largestList.rows.compactMap(\.node), "Disk Usage: largest files")
        case .types:
            switch row?.payload {
            case .kind(let kind): return (tree.largestFiles(limit: 10_000, by: mode, kind: kind), "Disk Usage: \(kind.title)")
            case .fileType(_, let ext):
                return (tree.largestFiles(limit: 10_000, by: mode, ext: ext), "Disk Usage: \(ext.isEmpty ? "no extension" : ext) files")
            default: return nil
            }
        case .suggestions:
            switch row?.payload {
            case .suggestion(let suggestion): return (suggestion.liveTargets(in: tree), "Disk Usage: \(suggestion.title)")
            default:
                if row?.id == "oldFiles" { return ((agedFiles ?? []).map(\.index), "Disk Usage: files not opened") }
                if row?.id == "oldApps" { return ((agedApps ?? []).map(\.index), "Disk Usage: apps not opened") }
                if let node = row?.node { return ([node], "Disk Usage") }
                return (suggestions.flatMap { $0.liveTargets(in: tree) }, "Disk Usage: suggestions")
            }
        case .duplicates:
            return ((duplicates ?? []).flatMap { $0.liveFiles(in: tree) }, "Disk Usage: duplicates")
        case .changes:
            return (changesList.rows.compactMap(\.node), "Disk Usage: changes")
        case .overview, .folders:
            return nil
        }
    }

    @objc private func showInPane() {
        guard let tree, let controller else { return }
        if currentTab == .folders || currentTab == .overview, marked.isEmpty {
            // A folder opens in the pane itself.
            let node = cursorNode ?? 0
            if case .more(let folder)? = focusedList.selected?.payload { return goTo(folder) }
            if case .category(let category)? = focusedList.selected?.payload, let place = category.places.first { return goTo(place) }
            return goTo(tree[node].isFolder ? node : max(0, tree[node].parent))
        }
        guard let (nodes, title) = listedNodes(), !nodes.isEmpty else { return say("Nothing to show") }
        let items = nodes.compactMap(fileItem)
        let listing = SearchResultsProvider(items: items, origin: tree.root, title: title, registry: controller.providers)
        controller.providers.register(listing: listing)
        let pane = controller.activePane
        pane.navigate(to: listing.root, cursor: cursorNode.map { tree.path($0) })
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.makeFirstResponder(pane.tableView)
    }

    @objc private func trashItems() { delete(permanently: false) }
    @objc private func deleteItems() { delete(permanently: true) }

    /// What F8 works on: the selected items, else the cursor's item (a suggestion's items, a snapshot).
    private func deleteTargets() -> (nodes: [Int32], emptiesTrash: Bool)? {
        guard let tree else { return nil }
        if !marked.isEmpty { return (marked.filter { !tree.isGone($0) }.sorted(), false) }
        if window?.firstResponder === treemap { return treemap.cursor.map { ([$0], false) } }
        switch focusedList.selected?.payload {
        case .node(let node): return node == 0 ? nil : ([node], false)
        case .change(let change): return change.index.map { ([$0], false) }
        case .suggestion(let suggestion): return (suggestion.liveTargets(in: tree), suggestion.action == .emptyTrash)
        default: return nil
        }
    }

    private func delete(permanently: Bool) {
        if case .snapshot? = focusedList.selected?.payload { return deleteSnapshot() }
        guard let tree, let controller, let window, let targets = deleteTargets(), !targets.nodes.isEmpty else {
            return say("No items to delete. Select items with Space, or put the cursor on one.")
        }
        let nodes = targets.nodes.filter { node in !targets.nodes.contains { $0 != node && tree.isAncestor($0, of: node) } }
        let paths = nodes.map { tree.path($0) }
        let canTrash = paths.allSatisfy { (try? controller.providers.writableProvider(for: $0.location))?.canTrash($0) ?? false }
        let toTrash = !permanently && !targets.emptiesTrash && canTrash
        let bytes = nodes.reduce(Int64(0)) { $0 + tree[$1].size(mode) }
        let what = nodes.count == 1 ? tree.name(nodes[0]) : FeedbackText.items(nodes.count)
        let alert = NSAlert()
        alert.messageText = targets.emptiesTrash ? "Empty the Trash?" : toTrash ? "Move \(what) to the Trash?" : "Delete \(what) permanently?"
        alert.informativeText = targets.emptiesTrash ? "\(FeedbackText.items(nodes.count)), \(size(bytes)). This cannot be undone."
            : toTrash ? "\(size(bytes)). The space is freed when the Trash is emptied." : "\(size(bytes)). This cannot be undone."
        alert.alertStyle = toTrash ? .informational : .warning
        alert.addButton(withTitle: targets.emptiesTrash ? "Empty Trash" : toTrash ? "Move to Trash" : "Delete")
        alert.addButton(withTitle: "Cancel")
        // Settings > Confirmations decides for Trash moves and permanent deletes; emptying the
        // Trash always asks.
        let settings = controller.settings.settings
        let ask = targets.emptiesTrash || (toTrash ? settings.confirmTrash : settings.confirmPermanentDelete)
        Task {
            if ask { guard await controller.present(alert, in: window) == 0 else { return } }
            let items = nodes.compactMap(self.fileItem)
            controller.queueDiskUsageDelete(items, toTrash: toTrash) { [weak self] in
                Task { await self?.afterDelete(nodes, toTrash: toTrash) }
            }
        }
    }

    /// Takes what is gone out of the tree and says what it freed.
    private func afterDelete(_ nodes: [Int32], toTrash: Bool) async {
        guard let controller, let snapshot = tree else { return }
        var gone: [Int32] = []
        for node in nodes {
            let path = snapshot.path(node)
            do {
                _ = try await controller.providers.provider(for: path.location).item(at: path)
            } catch {
                gone.append(node)
            }
        }
        guard var tree, !gone.isEmpty else { return }
        let bytes = gone.reduce(Int64(0)) { $0 + tree[$1].size(mode) }
        for node in gone { tree.remove(node) }
        self.tree = tree
        treeChanged()
        let what = FeedbackText.items(gone.count)
        controller.announce(toTrash ? "Moved \(what) to the Trash. \(size(bytes)) will be freed when the Trash is emptied."
                                    : "Deleted \(what), \(size(bytes)) freed.", interrupting: false)
        status.stringValue = summary(of: tree)
    }

    @objc private func deleteSnapshot() {
        guard let controller, let window else { return }
        let chosen: [LocalSnapshot]
        if case .snapshot(let snapshot)? = overviewList.selected?.payload { chosen = [snapshot] } else { chosen = [] }
        let deletable = chosen.filter(\.isTimeMachine)
        guard !deletable.isEmpty else {
            return say(chosen.isEmpty ? "Put the cursor on a local snapshot in the list first." : "This snapshot was made by macOS and is kept.")
        }
        let alert = NSAlert()
        alert.messageText = "Delete the local snapshot \(deletable[0].title)?"
        alert.informativeText = "Time Machine can no longer restore from it. macOS asks for an administrator password."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete Snapshot")
        alert.addButton(withTitle: "Cancel")
        Task {
            guard await controller.present(alert, in: window) == 0 else { return }
            let queued = controller.queue.add(DeleteLocalSnapshotsOperation(snapshots: deletable))
            queued.whenDone = { [weak self] _ in
                guard let self, let path = self.tree.flatMap({ controller.providers.localPath(of: $0.root)?.path }) else { return }
                self.loadLocalSnapshots(for: path)
            }
        }
    }

    /// Folders that could not be read are scanned again through the administrator helper.
    @objc private func scanAsAdministrator() {
        guard let tree, let controller, let administrator = controller.administratorFiles,
              let base = controller.providers.localPath(of: tree.root)?.path else { return }
        let folders = tree.unreadable
        guard !folders.isEmpty else { return say("Every folder could be read") }
        guard scanTask == nil else { return say("Wait until the scan has finished") }
        let version = treeVersion
        status.stringValue = "Waiting for the administrator password"
        scanButton.isEnabled = false
        stopButton.isEnabled = true
        scanTask = Task { [weak self] in
            var parts: [(Int32, UsageTree)] = []
            var failure: Error?
            do {
                try await administrator.begin(prompt: "Basil wants to read \(FeedbackText.items(folders.count)) to measure their size.")
                let provider = try controller.providers.provider(for: .localAdministrator)
                for folder in folders {
                    let relative = tree.relativePath(folder)
                    let local = base == "/" ? "/" + relative : base + "/" + relative
                    self?.status.stringValue = "Scanning \(relative) as administrator"
                    let part = try await UsageScanner.scan(VFSPath(location: .localAdministrator, path: local), through: provider,
                                                           tree: tree.path(folder))
                    parts.append((folder, part))
                }
            } catch {
                failure = error
            }
            await administrator.end()
            guard let self else { return }
            self.scanTask = nil
            self.scanButton.isEnabled = true
            self.stopButton.isEnabled = false
            guard self.treeVersion == version, var current = self.tree else { return }
            for (folder, part) in parts { current.replaceChildren(of: folder, with: part) }
            self.tree = current
            if !parts.isEmpty { self.treeChanged() }
            if failure is PrivilegedAccessDeclined || failure is CancellationError {
                self.say("Not scanned as administrator")
            } else if let failure, parts.isEmpty {
                self.say("Could not scan as administrator: \(failure.localizedDescription)")
            } else {
                self.say("Scanned \(FeedbackText.items(parts.count)) as administrator. " + self.summary(of: current))
            }
        }
    }

    @objc private func findDuplicates() {
        guard let tree, let registry = controller?.providers else { return }
        if duplicateTask != nil {
            duplicateTask?.cancel()
            return
        }
        defaults.set(duplicateMinimum.indexOfSelectedItem, forKey: Key.duplicateMinimum)
        let minimum = Self.duplicateChoices[safe: duplicateMinimum.indexOfSelectedItem]?.1 ?? 1_000_000
        let version = treeVersion
        findDuplicatesButton.title = "Stop Finding"
        duplicateStatus.stringValue = "Looking for files of the same size"
        let notice = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.controller?.announce("Finding duplicates")
        }
        let me = WeakReference(self)
        duplicateTask = Task { [weak self] in
            let result: Result<[DuplicateGroup], Error>
            do {
                result = .success(try await DuplicateFinder.find(in: tree, minimumSize: minimum, registry: registry) { progress in
                    Task { @MainActor in
                        guard let self = me.value, self.duplicateTask != nil else { return }
                        let percent = progress.bytesToRead > 0 ? Int(Double(progress.bytesRead) / Double(progress.bytesToRead) * 100) : 0
                        self.duplicateStatus.stringValue = "Comparing content, \(percent) percent of \(self.size(progress.bytesToRead))"
                    }
                })
            } catch {
                result = .failure(error)
            }
            notice.cancel()
            guard let self else { return }
            self.duplicateTask = nil
            self.findDuplicatesButton.title = "Find Duplicates"
            guard self.treeVersion == version else { return }
            switch result {
            case .success(let groups):
                self.duplicates = groups
                self.rebuildDuplicates()
                let freeable = groups.reduce(Int64(0)) { $0 + $1.freeable(in: tree) }
                let text = groups.isEmpty ? "No duplicates found"
                    : "Found \(self.count(groups.count, "group")) of copies, \(self.size(freeable)) can be freed"
                self.duplicateStatus.stringValue = text
                self.controller?.announce(text)
                if !groups.isEmpty { self.window?.makeFirstResponder(self.duplicatesList.outline) }
            case .failure(is CancellationError):
                self.duplicateStatus.stringValue = "Stopped"
                self.controller?.announce("Stopped")
            case .failure(let error):
                self.duplicateStatus.stringValue = "Could not compare: \(error.localizedDescription)"
                self.controller?.announce(self.duplicateStatus.stringValue)
            }
        }
    }

    @objc private func closeWindow() { window?.close() }
}

/// A bar of the volume's space by category, like macOS Storage settings. Each segment is an
/// element VoiceOver reads ("Applications, 62 GB, 6 percent of the disk").
final class UsageBarView: NSView {
    struct Segment {
        let title: String
        let bytes: Int64
        /// nil: free space (drawn as the empty track).
        let color: NSColor?
    }

    private var segments: [Segment] = []
    private var total: Int64 = 0
    private var formatter: (Int64) -> String = { _ in "" }
    private var elements: [UsageBarElement] = []

    override var isFlipped: Bool { true }

    func show(_ segments: [Segment], total: Int64, label: String, formatter: @escaping (Int64) -> String) {
        self.segments = segments
        self.total = total
        self.formatter = formatter
        elements = segments.indices.map { UsageBarElement(index: $0, view: self) }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(label)
        needsDisplay = true
    }

    fileprivate func frames() -> [NSRect] {
        guard total > 0 else { return [] }
        let track = bounds.insetBy(dx: 1, dy: 1)
        var x = track.minX
        return segments.map { segment in
            let width = CGFloat(Double(segment.bytes) / Double(total)) * track.width
            defer { x += width }
            return NSRect(x: x, y: track.minY, width: max(0, width), height: track.height)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        Theme.paneBackground.setFill()
        bounds.fill()
        for (segment, frame) in zip(segments, frames()) {
            guard let color = segment.color, frame.width >= 0.5 else { continue }
            color.setFill()
            frame.fill()
            Theme.paneBackground.setStroke()
            NSBezierPath.strokeLine(from: NSPoint(x: frame.maxX, y: frame.minY), to: NSPoint(x: frame.maxX, y: frame.maxY))
        }
        Theme.progressOutline.setStroke()
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        border.lineWidth = 1
        border.stroke()
    }

    override func accessibilityChildren() -> [Any]? { elements }

    fileprivate func label(of index: Int) -> String {
        guard let segment = segments[safe: index] else { return "" }
        let share = total > 0 ? Int((Double(segment.bytes) / Double(total) * 100).rounded()) : 0
        return "\(segment.title), \(formatter(segment.bytes)), \(share < 1 && segment.bytes > 0 ? "less than 1" : String(share)) percent of the disk"
    }

    fileprivate func screenFrame(of index: Int) -> NSRect {
        guard let frame = frames()[safe: index] else { return .zero }
        return NSAccessibility.screenRect(fromView: self, rect: frame)
    }
}

final class UsageBarElement: NSAccessibilityElement {
    let index: Int
    weak var view: UsageBarView?

    init(index: Int, view: UsageBarView) {
        self.index = index
        self.view = view
        super.init()
    }

    override func accessibilityParent() -> Any? { view }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityLabel() -> String? { view?.label(of: index) }
    override func accessibilityValue() -> Any? {
        view?.label(of: index)
    }
    override func accessibilityFrame() -> NSRect { view?.screenFrame(of: index) ?? .zero }
}

extension MainWindowController {
    /// Option+Shift+F7: Disk Usage of the active pane's folder.
    func diskUsage() {
        let folder = Listings.info(activePane.model.directory.location)?.origin ?? activePane.model.directory
        if diskUsageWindow == nil { diskUsageWindow = DiskUsageWindowController(controller: self) }
        diskUsageWindow?.show(folder: folder)
    }

    /// Deletes items for Disk Usage through the queue, like F8 (apps offer their leftovers
    /// afterwards). `whenDone` runs when the item stopped, whatever happened.
    func queueDiskUsageDelete(_ items: [FileItem], toTrash: Bool, whenDone: @escaping () -> Void) {
        let apps = appIdentities(in: items)
        let queued = queue.add(DeleteOperation(paths: items.map(\.path), toTrash: toTrash, registry: providers,
                                               administrator: administrator, administratorFiles: administratorFiles))
        queued.whenDone = { [weak self] _ in
            whenDone()
            if !apps.isEmpty { self?.offerLeftovers(of: apps, toTrash: toTrash) }
        }
    }
}

/// A weak reference that can be handed to code running elsewhere (progress callbacks).
final class WeakReference<Value: AnyObject & Sendable>: Sendable {
    nonisolated(unsafe) weak var value: Value?
    init(_ value: Value) { self.value = value }
}
