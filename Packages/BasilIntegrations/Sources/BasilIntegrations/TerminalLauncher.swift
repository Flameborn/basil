import AppKit

/// A terminal that "Open terminal here" (Cmd+Shift+T) can start in a folder. Built-in terminals
/// register in `TerminalCatalog`; plugins can add more the same way.
public struct TerminalApp: Sendable, Identifiable, Hashable {
    public enum Launch: Sendable, Hashable {
        /// Open the folder with the app (the app opens a new window there).
        case openFolder
        /// Run an executable inside the app bundle; `{dir}` in the arguments is the folder path.
        case run(executable: String, arguments: [String])
        /// The user's shell command from Settings; `{dir}` is the quoted folder path.
        case shellCommand
    }

    /// How the app runs a script that Basil wrote.
    public enum Scripts: Sendable, Hashable {
        /// It cannot; Terminal does it.
        case unsupported
        /// It runs a `.command` file it is told to open.
        case open
        /// As `open`, but at the prompt of a shell that stays and tells the exit status. Versions
        /// that do not declare the file type would only show the script's folder.
        case openInShell
        /// Run an executable inside the app bundle; `{script}` in the arguments is the script's path.
        case run(executable: String, arguments: [String])
    }

    public let id: String
    public let name: String
    /// Nil for the custom command.
    public let bundleID: String?
    public let launch: Launch
    public let scripts: Scripts

    public init(id: String, name: String, bundleID: String?, launch: Launch, scripts: Scripts = .unsupported) {
        self.scripts = scripts
        self.id = id
        self.name = name
        self.bundleID = bundleID
        self.launch = launch
    }
}

@MainActor
public enum TerminalCatalog {
    public static let custom = TerminalApp(id: "custom", name: "Custom command", bundleID: nil, launch: .shellCommand)

    public private(set) static var all: [TerminalApp] = [
        TerminalApp(id: "terminal", name: "Terminal", bundleID: "com.apple.Terminal", launch: .openFolder, scripts: .open),
        TerminalApp(id: "mint", name: "Mint", bundleID: "com.flameborn.mint", launch: .openFolder, scripts: .openInShell),
        TerminalApp(id: "iterm2", name: "iTerm2", bundleID: "com.googlecode.iterm2", launch: .openFolder, scripts: .open),
        TerminalApp(id: "ghostty", name: "Ghostty", bundleID: "com.mitchellh.ghostty", launch: .openFolder),
        TerminalApp(id: "warp", name: "Warp", bundleID: "dev.warp.Warp-Stable", launch: .openFolder),
        TerminalApp(id: "wezterm", name: "WezTerm", bundleID: "com.github.wez.wezterm",
                    launch: .run(executable: "Contents/MacOS/wezterm", arguments: ["start", "--cwd", "{dir}"]),
                    scripts: .run(executable: "Contents/MacOS/wezterm", arguments: ["start", "--", "{script}"])),
        TerminalApp(id: "kitty", name: "Kitty", bundleID: "net.kovidgoyal.kitty",
                    launch: .run(executable: "Contents/MacOS/kitty", arguments: ["--single-instance", "--directory", "{dir}"])),
        TerminalApp(id: "alacritty", name: "Alacritty", bundleID: "org.alacritty",
                    launch: .run(executable: "Contents/MacOS/alacritty", arguments: ["--working-directory", "{dir}"])),
        custom,
    ]

    public static func register(_ terminal: TerminalApp) {
        all.removeAll { $0.id == terminal.id }
        all.insert(terminal, at: max(0, all.count - 1))
    }

    public static func terminal(id: String) -> TerminalApp? { all.first { $0.id == id } }

    /// The app bundle of an installed terminal, or nil.
    public static func appURL(_ terminal: TerminalApp) -> URL? {
        terminal.bundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    }

    /// The terminal that runs commands: the chosen one if it is installed and can, else Terminal.
    public static func scriptRunner(id: String) -> TerminalApp {
        if let chosen = terminal(id: id), let app = appURL(chosen) {
            switch chosen.scripts {
            case .unsupported: break
            case .open, .run: return chosen
            case .openInShell: if opensScripts(Bundle(url: app)?.infoDictionary ?? [:]) { return chosen }
            }
        }
        return terminal(id: "terminal")!
    }

    /// Whether an app's Info.plist names shell scripts among the files it opens.
    nonisolated static func opensScripts(_ info: [String: Any]) -> Bool {
        (info["CFBundleDocumentTypes"] as? [[String: Any]] ?? []).contains {
            ($0["LSItemContentTypes"] as? [String])?.contains("com.apple.terminal.shell-script") == true
        }
    }

    /// Terminals that are installed, plus the custom command.
    public static var available: [TerminalApp] {
        all.filter { $0.bundleID == nil || appURL($0) != nil }
    }
}

public enum TerminalLaunchError: LocalizedError {
    case unknownTerminal(String)
    case notInstalled(String)
    case emptyCommand
    case cannotRunCommands(String)

    public var errorDescription: String? {
        switch self {
        case .unknownTerminal(let id): "Unknown terminal \(id)"
        case .notInstalled(let name): "\(name) is not installed"
        case .cannotRunCommands(let name): "\(name) cannot be handed a command"
        case .emptyCommand: "The custom terminal command is empty. Set it in Settings, Editor and Terminal"
        }
    }
}

@MainActor
public enum TerminalLauncher {
    /// Opens `terminalID` in `folder`. `command` is the custom shell command.
    public static func open(_ folder: URL, terminalID: String, command: String) async throws {
        guard let terminal = TerminalCatalog.terminal(id: terminalID) else {
            throw TerminalLaunchError.unknownTerminal(terminalID)
        }
        switch terminal.launch {
        case .shellCommand:
            let text = command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw TerminalLaunchError.emptyCommand }
            try run(URL(fileURLWithPath: "/bin/sh"), ["-c", expand(text, folder: folder.path)], in: folder)
        case .openFolder:
            guard let app = TerminalCatalog.appURL(terminal) else { throw TerminalLaunchError.notInstalled(terminal.name) }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try await NSWorkspace.shared.open([folder], withApplicationAt: app, configuration: configuration)
        case .run(let executable, let arguments):
            guard let app = TerminalCatalog.appURL(terminal) else { throw TerminalLaunchError.notInstalled(terminal.name) }
            try run(app.appendingPathComponent(executable),
                    arguments.map { $0.replacingOccurrences(of: "{dir}", with: folder.path) }, in: folder, focusing: terminal)
        }
    }

    /// Runs `command` in `folder` in a new window of `terminal` (see `TerminalCatalog.scriptRunner`),
    /// through a script in `scratch` that deletes itself. The window stays open with a shell.
    public static func run(_ command: String, in folder: URL, shell: String, terminal: TerminalApp, scratch: URL) async throws {
        guard let app = TerminalCatalog.appURL(terminal) else { throw TerminalLaunchError.notInstalled(terminal.name) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let file = scratch.appendingPathComponent("run-\(UUID().uuidString).command")
        try Data(script(command, folder: folder.path, shell: shell, scripts: terminal.scripts).utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        switch terminal.scripts {
        case .unsupported: throw TerminalLaunchError.cannotRunCommands(terminal.name)
        case .open, .openInShell:
            _ = try await NSWorkspace.shared.open([file], withApplicationAt: app, configuration: configuration)
        case .run(let executable, let arguments):
            try run(app.appendingPathComponent(executable),
                    arguments.map { $0.replacingOccurrences(of: "{script}", with: file.path) }, in: folder, focusing: terminal)
        }
    }

    nonisolated static func script(_ command: String, folder: String, shell: String, scripts: TerminalApp.Scripts) -> String {
        // Mint's own shell stays behind the script and reads the exit status.
        let end = scripts == .openInShell ? "exit $?" : "exec \(shellQuoted(shell)) -l"
        return """
        #!/bin/sh
        rm -f "$0"
        cd \(shellQuoted(folder)) || exit 1
        clear
        \(shellQuoted(shell)) -l -c \(shellQuoted(command))
        \(end)
        """
    }

    /// Replaces `{dir}` with the folder path, single-quoted for the shell.
    nonisolated static func expand(_ template: String, folder: String) -> String {
        template.replacingOccurrences(of: "{dir}", with: shellQuoted(folder))
    }

    nonisolated static func shellQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func run(_ executable: URL, _ arguments: [String], in folder: URL, focusing terminal: TerminalApp? = nil) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        if let bundleID = terminal?.bundleID { Task { await focus(bundleID, startedBy: process) } }
    }

    /// Brings a terminal to the front that was started as a program, which macOS does not do.
    /// Such a program either becomes the app, or hands over to the running one and ends; before
    /// that the new window is not there yet.
    private static func focus(_ bundleID: String, startedBy process: Process) async {
        for _ in 0..<50 {
            try? await Task.sleep(for: .milliseconds(100))
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            let own = apps.first { $0.processIdentifier == process.processIdentifier }
            guard let app = own ?? (process.isRunning ? nil : apps.first), app.isFinishedLaunching else { continue }
            NSApplication.shared.yieldActivation(to: app)
            app.activate(from: .current)
            return
        }
    }
}
