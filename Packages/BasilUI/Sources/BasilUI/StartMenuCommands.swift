import AppKit
import BasilCore
import BasilIntegrations
import BasilVFS

/// The user's Start menu (Total Commander's Start menu): entries from `BasilSettings.startMenu`
/// become registry commands `start.entry.<id>` (so they can have keys, in Settings > Start Menu
/// or Settings > Keys) and the items of the menu bar's Start menu. Changes in Settings apply at once.
extension MainWindowController {
    func installStartMenu() {
        _ = Self.startScratch
        commands.register(CommandRegistry.Command(id: "start.change", title: "Change Start Menu...") { [weak self] _ in
            self?.showSettings(tab: .startMenu)
        })
        applyStartMenu()
        startMenuToken = settings.onChange { [weak self] _ in self?.applyStartMenu() }
    }

    /// Registers the entries' commands and rebuilds the Start menu, when the entries changed.
    private func applyStartMenu() {
        let entries = settings.settings.startMenu
        guard entries != appliedStartMenu else { return }
        let old = Set(StartMenu.commands(in: appliedStartMenu ?? []).map(\.commandID))
        appliedStartMenu = entries
        let current = StartMenu.commands(in: entries)
        for id in old.subtracting(current.map(\.commandID)) { commands.unregister(id) }
        for entry in current {
            let id = entry.id
            commands.register(CommandRegistry.Command(id: entry.commandID, title: Self.startTitle(entry)) { [weak self] _ in
                guard let self, let entry = StartMenu.entry(id, in: settings.settings.startMenu) else { return }
                runStartEntry(entry)
            })
        }
        commands.menus.setItems(StartMenu.menuNodes(entries), of: StartMenu.menuTitle)
    }

    static func startTitle(_ entry: StartMenuEntry) -> String {
        let title = entry.title.trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? "Untitled entry" : title
    }

    /// Takes away the keys of entries that are gone (Settings > Start Menu calls it after Delete).
    func removeStartMenuKeys(of ids: [CommandID]) {
        for id in ids {
            for chord in commands.chords(for: id) { commands.removeKey(chord, from: id) }
        }
    }

    // MARK: Running an entry

    /// Start entries that run Basil commands may run other Start entries; this stops a loop.
    private static var startDepth = 0

    func runStartEntry(_ entry: StartMenuEntry) {
        guard Self.startDepth < 8 else { return announceImmediately("\(Self.startTitle(entry)) runs itself in a loop") }
        Task { await runStartEntryNow(entry) }
    }

    private func runStartEntryNow(_ entry: StartMenuEntry) async {
        let title = Self.startTitle(entry)
        guard let window else { return }
        // Questions (%[...]) in every field the entry uses, asked once each, in order.
        let fields: [String] = switch entry.action {
        case .shell: [entry.startFolder, entry.command]
        case .open: entry.openTarget == .text ? [entry.command] : []
        case .goTo: [entry.command]
        case .basilCommand: []
        }
        var answers: [StartMenuPlaceholders.Question: String] = [:]
        for question in fields.flatMap(StartMenuPlaceholders.questions(in:)) where answers[question] == nil {
            guard let answer = await askText(in: window, message: "\(title): \(question.prompt)", initial: question.defaultAnswer,
                                             confirm: "OK", fieldLabel: question.prompt) else { return }
            answers[question] = answer
        }
        let values = startValues()
        func expand(_ text: String, shell: Bool) -> String? {
            do {
                return try StartMenuPlaceholders.expand(text, values: values, forShell: shell, answers: answers,
                                                        listFile: Self.writeListFile)
            } catch {
                announceImmediately("Could not write the list file: \(error.localizedDescription)")
                return nil
            }
        }

        switch entry.action {
        case .shell:
            guard var command = expand(entry.command, shell: true) else { return }
            if entry.askFirst {
                guard let edited = await askText(in: window, message: "\(title): run this command?", initial: command,
                                                 confirm: "Run", fieldLabel: "Command") else { return }
                command = edited
            }
            guard !command.trimmingCharacters(in: .whitespaces).isEmpty else { return announceImmediately("\(title) has no command") }
            guard let folder = expand(entry.startFolder, shell: false) else { return }
            runStartShell(command, title: title, startFolder: folder, output: entry.output)
        case .open:
            var text = ""
            if entry.openTarget == .text {
                guard let expanded = expand(entry.command, shell: false) else { return }
                text = expanded
                if entry.askFirst {
                    guard let edited = await askText(in: window, message: "\(title): open this?", initial: text,
                                                     confirm: "Open", fieldLabel: "Path or address") else { return }
                    text = edited
                }
            }
            await openForStartEntry(entry, title: title, text: text)
        case .goTo:
            guard var text = expand(entry.command, shell: false) else { return }
            if entry.askFirst {
                guard let edited = await askText(in: window, message: "\(title): go to this folder?", initial: text,
                                                 confirm: "Go", fieldLabel: "Path") else { return }
                text = edited
            }
            await goForStartEntry(text, title: title, pane: entry.pane)
        case .basilCommand:
            let id = CommandID(rawValue: entry.command.trimmingCharacters(in: .whitespaces))
            guard commands.command(id) != nil else { return announceImmediately("\(title): the command \(id.rawValue) does not exist") }
            Self.startDepth += 1
            defer { Self.startDepth -= 1 }
            if !commands.perform(id, in: self) { announceImmediately("\(title) cannot run now") }
        }
    }

    /// The placeholder values from both panes. Local folders give their local paths (mounted
    /// shares too), other places their paths there.
    private func startValues() -> StartMenuPlaceholders.Values {
        func folder(_ pane: PaneViewController) -> String {
            let path = providers.localPath(of: pane.model.directory)?.path ?? pane.model.directory.path
            return path.hasSuffix("/") ? path : path + "/"
        }
        func items(_ pane: PaneViewController) -> [FileItem] {
            let selected = pane.model.selectedItems
            return selected.isEmpty ? pane.cursorItem.map { [$0] } ?? [] : selected
        }
        let mine = items(activePane)
        return StartMenuPlaceholders.Values(
            sourceFolder: folder(activePane), targetFolder: folder(otherPane),
            cursorName: activePane.cursorItem?.name ?? "", targetCursorName: otherPane.cursorItem?.name ?? "",
            selectedNames: mine.map(\.name), targetSelectedNames: items(otherPane).map(\.name),
            selectedPaths: mine.map { providers.localPath(of: $0.path)?.path ?? $0.path.path })
    }

    /// Scratch files of the Start menu (list files for %L and %F, Terminal scripts), emptied at launch.
    static let startScratch: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Basil Start menu", isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        return url
    }()

    nonisolated static func writeListFile(_ lines: [String]) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Basil Start menu", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("list-\(UUID().uuidString).txt")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file, options: [.atomic])
        return file.path
    }

    // MARK: Shell commands

    private func runStartShell(_ command: String, title: String, startFolder: String, output: StartMenuEntry.Output) {
        let directory = activePane.model.directory
        let trimmed = startFolder.trimmingCharacters(in: .whitespaces)
        let base = trimmed.isEmpty ? directory : resolve(trimmed, relativeTo: directory)
        guard let base, let local = providers.localPath(of: base) else {
            return announceImmediately("Shell commands run only in folders on this Mac or on mounted shares")
        }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: local.path, isDirectory: &isFolder), isFolder.boolValue else {
            return announceImmediately("\(title): the start folder \(local.path) does not exist")
        }
        let folderURL = URL(fileURLWithPath: local.path, isDirectory: true)
        let shell = settings.settings.commandLineShell
        switch output {
        case .window:
            CommandOutputWindowController.run(command, in: folderURL, folderName: (local.path as NSString).lastPathComponent,
                                              shell: shell, announce: { [weak self] in self?.announceImmediately($0) },
                                              finished: { [weak self] in self?.commandLineFinished(in: directory) })
        case .silent:
            StartShellRuns.run(command, in: folderURL, shell: shell) { [weak self] outcome, output in
                guard let self else { return }
                switch outcome {
                case .exited(0): announceImmediately(output.result(orIfEmpty: "\(title), finished"))
                case .exited(let code):
                    announceImmediately(output.failure("\(title) failed, exit code \(code)"))
                case .stopped: announceImmediately("\(title) stopped")
                }
                commandLineFinished(in: directory)
            }
        case .terminal:
            Task {
                do {
                    try await openInTerminal(command, folder: folderURL, shell: shell)
                } catch {
                    announceImmediately("Could not open the terminal: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Runs the command in a new terminal window through a `.command` script, which Terminal and
    /// iTerm2 run when they open it. The window stays open with the shell afterwards. Other
    /// terminals chosen in Settings cannot be handed a command, so Terminal is used for them.
    private func openInTerminal(_ command: String, folder: URL, shell: String) async throws {
        let shellPath = shell.trimmingCharacters(in: .whitespaces).isEmpty ? ShellCommand.loginShell : shell
        let q = StartMenuPlaceholders.shellQuoted
        let script = """
        #!/bin/sh
        rm -f "$0"
        cd \(q(folder.path)) || exit 1
        clear
        \(q(shellPath)) -l -c \(q(command))
        exec \(q(shellPath)) -l
        """
        let scratch = Self.startScratch
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let file = scratch.appendingPathComponent("run-\(UUID().uuidString).command")
        try Data(script.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        let chosen = TerminalCatalog.terminal(id: settings.settings.terminalID)
        let ids = ["com.apple.Terminal", "com.googlecode.iterm2"]
        let bundleID = chosen?.bundleID.flatMap { ids.contains($0) ? $0 : nil } ?? "com.apple.Terminal"
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            throw TerminalLaunchError.notInstalled(bundleID == "com.apple.Terminal" ? "Terminal" : "iTerm2")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.open([file], withApplicationAt: app, configuration: configuration)
    }

    // MARK: Open and Go To

    private func openForStartEntry(_ entry: StartMenuEntry, title: String, text: String) async {
        var urls: [URL] = []
        switch entry.openTarget {
        case .selection:
            let items = targetItems
            guard !items.isEmpty else { return announceImmediately("No items") }
            let local = items.compactMap { providers.localPath(of: $0.path) }
            guard local.count == items.count else {
                return announceImmediately("Only items on this Mac or on mounted shares can be opened with an app")
            }
            urls = local.map { URL(fileURLWithPath: $0.path) }
        case .folder:
            guard let local = providers.localPath(of: activePane.model.directory) else {
                return announceImmediately("Only folders on this Mac or on mounted shares can be opened with an app")
            }
            urls = [URL(fileURLWithPath: local.path, isDirectory: true)]
        case .nothing:
            break
        case .text:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return announceImmediately("\(title) has nothing to open") }
            if let url = URL(string: trimmed), let scheme = url.scheme, scheme.count > 1, !trimmed.hasPrefix("/") {
                urls = [url]
            } else if let path = resolve(trimmed, relativeTo: activePane.model.directory),
                      let local = providers.localPath(of: path) {
                guard FileManager.default.fileExists(atPath: local.path) else { return announceImmediately("Not found: \(local.path)") }
                urls = [URL(fileURLWithPath: local.path)]
            } else {
                return announceImmediately("\(title): \(trimmed) is not on this Mac")
            }
        }
        let appPath = (entry.app.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            if appPath.isEmpty {
                guard !urls.isEmpty else { return announceImmediately("\(title) has no app and nothing to open") }
                for url in urls { _ = try await NSWorkspace.shared.open(url, configuration: configuration) }
            } else {
                let app = URL(fileURLWithPath: appPath)
                guard FileManager.default.fileExists(atPath: app.path) else { return announceImmediately("\(title): \(appPath) does not exist") }
                if urls.isEmpty {
                    _ = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
                } else {
                    _ = try await NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: configuration)
                }
            }
        } catch {
            announceImmediately("\(title): \(error.localizedDescription)")
        }
    }

    private func goForStartEntry(_ text: String, title: String, pane choice: StartMenuEntry.PaneChoice) async {
        let source = activePane
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return announceImmediately("\(title) has no folder") }
        guard let target = await resolveTarget(text, relativeTo: source.model.directory) else { return }
        guard let item = try? await providers.provider(for: target.location).item(at: target) else {
            return announceImmediately("Not found: \(target.description)")
        }
        let folder = item.isDirectoryLike ? target : (target.parent ?? target)
        let cursor = item.isDirectoryLike ? nil : target
        switch choice {
        case .active:
            source.navigate(to: folder, cursor: cursor)
        case .newTab:
            source.newTab(at: folder, cursor: cursor)
        case .other:
            otherPane.navigate(to: folder, cursor: cursor)
            announceImmediately("\(Listings.info(folder.location)?.title ?? folder.displayName), other pane")
        }
    }

    // MARK: Cmd+G

    /// Cmd+G: goes to the path on the clipboard in the active pane, like Cmd+Shift+G without the
    /// sheet. Finder's copied files, a path as text ("~/x", "file://", quoted or with escaped
    /// spaces), or an address of an open server connection. A file opens its folder with the
    /// cursor on it.
    func goToClipboardPath() {
        let pasteboard = NSPasteboard.general
        var target: VFSPath?
        if let url = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first {
            target = .local(url.standardizedFileURL.path)
        } else if let text = pasteboard.string(forType: .string) {
            if let path = ClipboardPath.parse(text) {
                target = .local(path)
            } else {
                let line = text.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                target = openConnectionPath(line)
            }
        }
        guard let target else { return announceImmediately("No path on the clipboard") }
        go(to: target)
    }

    /// Folders and files another app opens with Basil (Mint's Show in Basil, `open -a Basil path`):
    /// shown in the active pane like Cmd+G does. Nothing is opened or run. With several, the first.
    public func show(_ urls: [URL]) {
        guard let url = urls.first(where: \.isFileURL) else { return }
        showWindow(nil)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        // A sheet keeps the keys; it stays in front.
        if window?.attachedSheet == nil { window?.makeFirstResponder(activePane.tableView) }
        go(to: .local(url.standardizedFileURL.path))
    }

    /// A folder is opened in the active pane, of anything else its folder with the cursor on it.
    private func go(to target: VFSPath) {
        let pane = activePane
        Task {
            guard let item = try? await providers.provider(for: target.location).item(at: target) else {
                return announceImmediately("Not found: \(target.location == .local ? target.path : target.displayDescription)")
            }
            if item.isDirectoryLike {
                pane.navigate(to: target)
            } else if let parent = target.parent {
                pane.navigate(to: parent, cursor: target)
            }
        }
    }

    /// "sftp://alice@host/path" naming a server Basil is connected to; nil for anything else.
    /// By the instance or the name shown for it ("dropbox://erion@example.com/Photos" for a
    /// Dropbox named by its account ID).
    func openConnectionPath(_ text: String) -> VFSPath? {
        guard text.contains("://") else { return nil }
        for connection in providers.openConnections {
            let location = connection.location
            for instance in Set([location.instance, location.displayInstance]) {
                let prefix = location.provider.rawValue + "://" + instance
                guard text.lowercased().hasPrefix(prefix.lowercased()) else { continue }
                let rest = String(text.dropFirst(prefix.count))
                guard rest.isEmpty || rest.hasPrefix("/") else { continue }
                return VFSPath(location: location, path: rest.isEmpty ? "/" : rest)
            }
        }
        return nil
    }
}

@MainActor
private final class CollectedOutput {
    var output = SpokenOutput()
}

/// Shell commands of Start entries running in the background; kept here until they end.
@MainActor
enum StartShellRuns {
    private static var running: [ObjectIdentifier: ShellCommand] = [:]

    static func run(_ command: String, in folder: URL, shell: String,
                    finished: @escaping @MainActor (ShellCommand.Outcome, SpokenOutput) -> Void) {
        let process = ShellCommand(command, in: folder, shell: shell)
        let key = ObjectIdentifier(process)
        let collected = CollectedOutput()
        do {
            try process.start(output: { text in
                collected.output.append(text)
            }, finished: { outcome in
                running[key] = nil
                finished(outcome, collected.output)
            })
            running[key] = process
        } catch {
            collected.output.append(error.localizedDescription)
            finished(.exited(127), collected.output)
        }
    }
}
