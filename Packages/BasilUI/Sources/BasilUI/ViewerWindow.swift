import AppKit
import BasilCore
import BasilIntegrations
import BasilVFS
import WebKit

extension MainWindowController {
    /// F3 on a file a previewer claims (Markdown, CSV, ... from a plugin), with nothing selected:
    /// Basil's viewer instead of Quick Look. False when Quick Look should show it.
    func openViewerIfClaimed() -> Bool {
        let pane = activePane
        guard pane.model.selectedItems.isEmpty, let item = pane.cursorItem,
              let previewer = providers.previewer(for: item), (item.size ?? 0) <= previewer.maxSize else { return false }
        viewerWindow.show(item, with: previewer, from: pane)
        return true
    }

    var viewerWindow: ViewerWindowController {
        if let viewer { return viewer }
        let made = ViewerWindowController(registry: providers, settings: settings) { [weak self] in self?.announce($0) }
        made.quickLook = { [weak self] pane in self?.quickLook.toggle(for: pane) }
        made.returnFocus = { [weak self] in
            guard let self else { return }
            self.window?.makeKeyAndOrderFront(nil)
            self.window?.makeFirstResponder(self.activePane.tableView)
        }
        viewer = made
        return made
    }
}

/// Basil's viewer (F3 on files a previewer claims), like Total Commander's Lister with a plugin:
/// the file rendered as a web page (headings, lists, tables VoiceOver can move through), or
/// its text with Show Source (Cmd+U). N and P (or Cmd+Down, Cmd+Up) show the next and previous
/// viewable file of the pane and move its cursor there; Cmd+F finds in the page, Cmd+Plus,
/// Cmd+Minus and Cmd+0 zoom (remembered), Cmd+P prints, Escape, F3 or Cmd+W close it.
///
/// Pages run no scripts and load nothing from the network (a content security policy), and
/// the file is read through its provider into memory, so files on servers and in archives
/// need no temporary copies. One viewer per main window, reused.
@MainActor
final class ViewerWindowController: NSWindowController, NSWindowDelegate, WKNavigationDelegate, NSSearchFieldDelegate {
    enum Mode { case rendered, source }

    private let registry: ProviderRegistry
    private let settings: SettingsStore
    private let announce: (String) -> Void
    /// Shows a file in Quick Look instead (binary files, files too large once read).
    var quickLook: (PaneViewController) -> Void = { _ in }
    /// Gives the keyboard back to the pane when the viewer closes.
    var returnFocus: () -> Void = {}

    private weak var pane: PaneViewController?
    private var item: FileItem?
    private var previewer: (any FilePreviewer)?
    private var text = ""
    /// The rendered body, nil when the previewer had none (or failed): then only the text shows.
    private var rendered: String?
    private var renderProblem: String?
    private var mode: Mode = .rendered
    private var task: Task<Void, Never>?
    private var findTotal = 0
    private var findIndex = 0
    private var lastFind = ""

    private let webView: WKWebView
    private let status = NSTextField(labelWithString: "")
    private let sourceButton = NSButton(title: "Show Source", target: nil, action: nil)
    private let previousButton = NSButton(title: "Previous File", target: nil, action: nil)
    private let nextButton = NSButton(title: "Next File", target: nil, action: nil)
    private let findButton = NSButton(title: "Find in Page", target: nil, action: nil)
    private let closeButton = NSButton(title: "Close Viewer", target: nil, action: nil)
    private let findBar = NSStackView()
    private let findField = NSSearchField()
    private let findStatus = NSTextField(labelWithString: "")
    private let previousMatch = NSButton(title: "Previous Match", target: nil, action: nil)
    private let nextMatch = NSButton(title: "Next Match", target: nil, action: nil)
    private let doneFinding = NSButton(title: "Done Finding", target: nil, action: nil)

    static let zoomSteps: [Double] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]

    init(registry: ProviderRegistry, settings: SettingsStore, announce: @escaping (String) -> Void) {
        self.registry = registry
        self.settings = settings
        self.announce = announce
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        // Nothing kept on disk: no cache, cookies or local storage.
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        let window = CompareNSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                                     styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                     backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.basilAutosave("BasilViewerWindow")
        window.contentMinSize = NSSize(width: 480, height: 320)
        super.init(window: window)
        window.delegate = self
        window.onKey = { [weak self] chord in self?.handle(chord) ?? false }
        window.onCharacter = { [weak self] character in self?.typed(character) ?? false }
        webView.navigationDelegate = self
        webView.pageZoom = settings.settings.viewerZoom
        buildContent()
        if !window.setFrameUsingName("BasilViewerWindow") { window.center() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: Layout

    private func buildContent() {
        guard let content = window?.contentView else { return }
        status.setAccessibilityLabel("Viewer status")
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.textColor = Theme.text
        for (button, action) in [(sourceButton, #selector(toggleSource)), (findButton, #selector(showFind)),
                                 (previousButton, #selector(previousFile)), (nextButton, #selector(nextFile)),
                                 (closeButton, #selector(closeViewer)), (previousMatch, #selector(findPrevious)),
                                 (nextMatch, #selector(findNext)), (doneFinding, #selector(hideFind))] {
            button.target = self
            button.action = action
            button.bezelStyle = .push
        }
        let top = NSStackView(views: [status, NSView(), sourceButton, findButton, previousButton, nextButton, closeButton])
        top.orientation = .horizontal
        top.spacing = 8

        findField.placeholderString = "Find in page"
        findField.setAccessibilityLabel("Find in page")
        findField.delegate = self
        findField.target = self
        findField.action = #selector(findFieldReturn)
        findField.sendsWholeSearchString = true
        findStatus.setAccessibilityLabel("Matches")
        findStatus.textColor = Theme.text
        let findLabel = NSTextField(labelWithString: "Find:")
        findLabel.setAccessibilityElement(false)
        findLabel.textColor = Theme.text
        for view in [findLabel, findField, previousMatch, nextMatch, findStatus, doneFinding] { findBar.addArrangedSubview(view) }
        findBar.orientation = .horizontal
        findBar.spacing = 8
        findBar.isHidden = true
        findField.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true

        webView.setAccessibilityLabel("Document")
        let stack = NSStackView(views: [top, findBar, webView])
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
            top.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            findBar.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -24),
            webView.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    // MARK: Showing files

    /// Reads `item` and shows it; files that turn out to be binary go to Quick Look.
    func show(_ item: FileItem, with previewer: any FilePreviewer, from pane: PaneViewController) {
        self.pane = pane
        load(item, with: previewer)
    }

    private func load(_ item: FileItem, with previewer: any FilePreviewer) {
        task?.cancel()
        let registry = registry
        let isOpen = window?.isVisible == true
        task = Task { [weak self] in
            // Large files and files on servers: say why nothing happens yet.
            let slow = Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.announce("Reading \(item.name)")
            }
            defer { slow.cancel() }
            let read: Result<String?, Error> = await Result { try await Self.readText(item, registry: registry, limit: previewer.maxSize) }
            guard !Task.isCancelled, let self else { return }
            switch read {
            case .failure(let error):
                self.announce("Could not read \(item.name): \(error.localizedDescription)")
                return
            case .success(nil):
                // Binary: Quick Look shows it (only for a file F3 was pressed on).
                guard !isOpen, let pane = self.pane else {
                    return self.announce("\(item.name) is not a text file")
                }
                self.quickLook(pane)
                return
            case .success(let text?):
                var body: String?
                var problem: String?
                do { body = try await previewer.render(item, text: text) } catch {
                    let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                    problem = message.split(separator: "\n").first.map(String.init) ?? message
                }
                guard !Task.isCancelled else { return }
                self.item = item
                self.previewer = previewer
                self.text = text
                self.rendered = body
                self.renderProblem = problem
                self.mode = body == nil ? .source : .rendered
                self.lastFind = ""
                self.findTotal = 0
                self.findStatus.stringValue = ""
                self.present()
            }
        }
    }

    /// The file as text (UTF-8, else Windows-1252), nil when it has NUL bytes (binary).
    nonisolated static func readText(_ item: FileItem, registry: ProviderRegistry, limit: Int64) async throws -> String? {
        guard let provider = try registry.provider(for: item.path.location) as? any WritableProvider else {
            throw VFSError.unsupported("\(item.name) cannot be read")
        }
        let file = try await provider.openForReading(item.path, bypassCache: false)
        var data = Data()
        do {
            while Int64(data.count) <= limit {
                try Task.checkCancellation()
                let chunk = try await file.read(at: Int64(data.count), count: 1 << 20)
                if chunk.isEmpty { break }
                data += chunk
            }
        } catch {
            await file.close()
            throw error
        }
        await file.close()
        if Int64(data.count) > limit { data = data.prefix(Int(limit)) }
        if data.prefix(8192).contains(0) { return nil }
        var text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? ""
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    /// Shows the current file in the current mode and says what it is.
    private func present() {
        guard let item, let window else { return }
        let format = previewer?.title ?? "Text"
        window.title = "\(item.name) - Viewer"
        let showing = mode == .source || rendered == nil
        sourceButton.title = showing ? "Show Rendered" : "Show Source"
        sourceButton.isEnabled = rendered != nil
        var line: String
        if let renderProblem {
            line = "Could not show as \(format): \(renderProblem). Showing the text."
        } else if rendered == nil {
            line = "\(format), shown as text"
        } else {
            line = showing ? "\(format), source" : format
        }
        if let size = item.size { line += ", " + ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
        status.stringValue = line
        let body = showing ? "<pre class=\"source\">\(Self.escape(text))</pre>" : (rendered ?? "")
        webView.loadHTMLString(Self.page(title: item.name, body: body), baseURL: baseURL(for: item))
        if !window.isVisible {
            showWindow(nil)
        }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(webView)
        announce("\(item.name), \(line)")
    }

    /// The file's folder for relative images, when it is on this Mac or a mounted share.
    private func baseURL(for item: FileItem) -> URL? {
        guard let parent = item.path.parent, let local = registry.localPath(of: parent) else { return nil }
        return URL(fileURLWithPath: local.path, isDirectory: true)
    }

    // MARK: The page

    nonisolated static func escape(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// The whole page around a previewer's body: Basil's theme colours for light and dark
    /// mode, no scripts, no network (images only from the file's folder or inline data).
    nonisolated static func page(title: String, body: String) -> String {
        let theme = Theme.current
        func hex(_ token: ThemeToken, dark: Bool) -> String {
            String(format: "#%06X", theme.color(token).value(dark: dark))
        }
        func colours(dark: Bool) -> String {
            """
            --text: \(hex(.text, dark: dark)); --background: \(hex(.paneBackground, dark: dark));
            --secondary: \(hex(.secondaryText, dark: dark)); --link: \(hex(.directoryText, dark: dark));
            --code: \(hex(.alternateRow, dark: dark)); --line: \(hex(.separator, dark: dark));
            --header: \(hex(.barBackground, dark: dark)); --header-text: \(hex(.barText, dark: dark));
            """
        }
        return """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src file: data:; style-src 'unsafe-inline'">
        <title>\(escape(title))</title>
        <style>
        :root { color-scheme: light dark; \(colours(dark: false)) }
        @media (prefers-color-scheme: dark) { :root { \(colours(dark: true)) } }
        html { background: var(--background); color: var(--text); }
        body { font: 15px/1.55 -apple-system, sans-serif; margin: 0 auto; padding: 16px 24px 48px; max-width: 60em; }
        a { color: var(--link); text-decoration: underline; }
        h1, h2 { border-bottom: 1px solid var(--line); padding-bottom: 0.2em; }
        code, pre, kbd, samp { font-family: ui-monospace, Menlo, monospace; font-size: 0.92em; }
        code { background: var(--code); padding: 0.1em 0.3em; border-radius: 3px; }
        pre { background: var(--code); padding: 10px 12px; border-radius: 5px; overflow-x: auto; }
        pre code { background: none; padding: 0; }
        pre.source { background: none; padding: 0; white-space: pre-wrap; overflow-wrap: anywhere; }
        blockquote { margin: 0 0 1em; padding: 0 1em; border-left: 4px solid var(--line); color: var(--secondary); }
        table { border-collapse: collapse; margin: 0 0 1em; }
        th, td { border: 1px solid var(--line); padding: 4px 8px; text-align: left; vertical-align: top; }
        thead th { background: var(--header); color: var(--header-text); position: sticky; top: 0; }
        caption { text-align: left; color: var(--secondary); padding-bottom: 4px; }
        img { max-width: 100%; }
        hr { border: none; border-top: 1px solid var(--line); }
        dt { font-weight: 600; }
        .note, .admonition { border-left: 4px solid var(--line); padding: 0.2em 1em; margin: 0 0 1em; }
        </style></head>
        <body>
        \(body)
        </body></html>
        """
    }

    // MARK: Links

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url else {
            return decisionHandler(navigationAction.navigationType == .other ? .allow : .cancel)
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if ["http", "https", "mailto"].contains(scheme) {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
        } else if url.fragment != nil, url.absoluteString.hasPrefix((webView.url?.absoluteString ?? "") + "#") || scheme == "about" {
            decisionHandler(.allow)
        } else {
            announce("Only web and mail links open from the viewer")
            decisionHandler(.cancel)
        }
    }

    // MARK: Keys

    private var isEditingFind: Bool {
        guard let editor = window?.firstResponder as? NSText else { return false }
        return editor.delegate as? NSSearchField === findField
    }

    private func typed(_ character: String) -> Bool {
        guard !isEditingFind else { return false }
        switch character.lowercased() {
        case "n": nextFile()
        case "p": previousFile()
        default: return false
        }
        return true
    }

    private func handle(_ chord: KeyChord) -> Bool {
        let command = chord.modifiers.contains(.command)
        let others = chord.modifiers.subtracting([.command, .shift])
        guard others.isEmpty else { return false }
        switch chord.key {
        case .escape where chord.modifiers.isEmpty:
            if isEditingFind || !findBar.isHidden { hideFind() } else { closeViewer() }
        case .function(3) where chord.modifiers.isEmpty: closeViewer()
        case .down where command && !isEditingFind: nextFile()
        case .up where command && !isEditingFind: previousFile()
        case .character(let c) where command:
            switch (c, chord.modifiers.contains(.shift)) {
            case ("w", false): closeViewer()
            case ("f", false): showFind()
            case ("g", false): findNext()
            case ("g", true): findPrevious()
            case ("u", false): toggleSource()
            case ("p", false): printPage()
            case ("=", _), ("+", _): zoom(by: 1)
            case ("-", false): zoom(by: -1)
            case ("0", false): setZoom(1)
            default: return false
            }
        default:
            return false
        }
        return true
    }

    // MARK: Actions

    @objc private func closeViewer() {
        window?.orderOut(nil)
        windowDidClose()
    }

    func windowWillClose(_ notification: Notification) { windowDidClose() }

    private func windowDidClose() {
        task?.cancel()
        hideFindBar()
        webView.loadHTMLString("", baseURL: nil)
        guard item != nil else { return }
        item = nil
        // After the key event that closed it, so AppKit does not give the viewer the focus back.
        DispatchQueue.main.async { [weak self] in self?.returnFocus() }
    }

    @objc private func toggleSource() {
        guard rendered != nil else { return announce("This file is shown as text only") }
        mode = mode == .rendered ? .source : .rendered
        present()
    }

    @objc private func nextFile() { step(1) }
    @objc private func previousFile() { step(-1) }

    /// The next or previous file of the pane that a previewer claims; the pane's cursor follows.
    private func step(_ direction: Int) {
        guard let pane, let item else { return }
        let rows = pane.model.rows
        guard var index = rows.firstIndex(where: { $0.path == item.path }) else { return announce("\(item.name) is no longer in the pane") }
        while true {
            index += direction
            guard rows.indices.contains(index) else {
                return announce(direction > 0 ? "No next file to view" : "No previous file to view")
            }
            let candidate = rows[index]
            if let previewer = registry.previewer(for: candidate), (candidate.size ?? 0) <= previewer.maxSize {
                pane.moveCursor(to: index)
                load(candidate, with: previewer)
                return
            }
        }
    }

    // MARK: Zoom and print

    private func zoom(by step: Int) {
        let steps = Self.zoomSteps
        let current = webView.pageZoom
        let next = step > 0 ? steps.first { $0 > current + 0.001 } : steps.last { $0 < current - 0.001 }
        guard let next else { return announce(step > 0 ? "Largest zoom" : "Smallest zoom") }
        setZoom(next)
    }

    private func setZoom(_ value: Double) {
        webView.pageZoom = value
        settings.settings.viewerZoom = value
        announce("Zoom \(Int((value * 100).rounded())) percent")
    }

    @objc private func printPage() {
        guard let window, item != nil else { return }
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo.shared
        let operation = webView.printOperation(with: info)
        operation.view?.frame = webView.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    // MARK: Find

    @objc private func showFind() {
        findBar.isHidden = false
        window?.makeFirstResponder(findField)
    }

    @objc private func hideFind() {
        hideFindBar()
        window?.makeFirstResponder(webView)
    }

    private func hideFindBar() {
        findBar.isHidden = true
        findStatus.stringValue = ""
        lastFind = ""
    }

    @objc private func findFieldReturn() {
        let backwards = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
        backwards ? findPrevious() : findNext()
    }

    @objc private func findNext() { find(backwards: false) }
    @objc private func findPrevious() { find(backwards: true) }

    private func find(backwards: Bool) {
        let needle = findField.stringValue
        guard !needle.isEmpty else {
            if findBar.isHidden { showFind() }
            return
        }
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.caseSensitive = false
        configuration.wraps = true
        let isNew = needle != lastFind
        lastFind = needle
        Task {
            if isNew {
                findTotal = await countMatches(needle)
                findIndex = backwards ? findTotal + 1 : 0
            }
            let result = try? await webView.find(needle, configuration: configuration)
            guard result?.matchFound == true else {
                findStatus.stringValue = "Not found"
                return announce("Not found")
            }
            let message: String
            if findTotal > 0 {
                findIndex = backwards ? (findIndex - 2 + findTotal) % findTotal + 1 : findIndex % findTotal + 1
                message = "Match \(findIndex) of \(findTotal)"
            } else {
                message = "Found"
            }
            findStatus.stringValue = message
            announce(message)
        }
    }

    /// Matches in the page's text, without case (Basil's own script, run apart from the page).
    private func countMatches(_ needle: String) async -> Int {
        let script = """
        const text = (document.body ? document.body.innerText : "").toLowerCase();
        const n = needle.toLowerCase();
        let count = 0, at = 0;
        while ((at = text.indexOf(n, at)) !== -1) { count++; at += n.length; }
        return count;
        """
        let value = try? await webView.callAsyncJavaScript(script, arguments: ["needle": needle], in: nil, contentWorld: .defaultClient)
        return (value as? NSNumber)?.intValue ?? 0
    }

    func controlTextDidChange(_ notification: Notification) {
        findStatus.stringValue = ""
    }
}
