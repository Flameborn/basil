import AppKit
import BasilCore
import BasilOperations
import BasilVFS
import ServiceManagement
import Synchronization

/// Copies, moves, deletes and scans as an administrator through BasilHelper, a launchd daemon
/// that runs as root. Basil installs it the classic way: after the user agrees and gives an
/// administrator password, the bundled Contents/MacOS/BasilHelper is copied to
/// /Library/PrivilegedHelperTools and its launchd job to /Library/LaunchDaemons (both owned by
/// root), and installed again whenever the bundled helper differs. SMAppService is not used:
/// for a Basil signed with a self-signed certificate macOS registered the daemon but launchd
/// never started it ("Could not find and/or execute program"), and Basil waited for ever.
/// Each operation then connects, checks that the helper answers (`answerLimit`), the helper
/// shows macOS's password dialog, and `PrivilegedLocalProvider` is registered until it ends.
final class HelperAccess: AdministratorFiles, @unchecked Sendable {
    /// How long the password is remembered after an operation, like sudo.
    static let remembered: Duration = .seconds(300)
    /// How long a newly connected helper may take to answer before Basil gives up.
    static let answerLimit: Duration = .seconds(10)

    private let registry: ProviderRegistry
    @MainActor private weak var controller: MainWindowController?
    /// The authorized connection, kept for `remembered` after the last operation ended.
    @MainActor private var client: PrivilegedXPCClient?
    @MainActor private var provider: PrivilegedLocalProvider?
    @MainActor private var forget: Task<Void, Never>?

    @MainActor init(registry: ProviderRegistry, controller: MainWindowController) {
        self.registry = registry
        self.controller = controller
    }

    /// The user did not agree to install the helper: callers fall back where they can.
    struct NotAllowed: LocalizedError {
        var errorDescription: String? { "Basil's administrator helper was not installed" }
    }

    func begin(prompt: String) async throws {
        if let kept = await keptProvider(), (try? await kept.item(at: VFSPath(location: .localAdministrator, path: "/"))) != nil {
            registry.register(kept)
            return
        }
        await forgetNow()
        try await installIfNeeded()
        guard let client = PrivilegedXPCClient() else {
            throw VFSError.failed("Basil is not signed with a certificate, so its administrator helper cannot check it")
        }
        guard await client.answers(within: Self.answerLimit) else {
            try Task.checkCancellation()
            throw VFSError.failed("Basil's administrator helper did not start. It may be turned off under Allow in the Background in System Settings, General, Login Items and Extensions; otherwise remove it in Settings, General and try again")
        }
        let provider = PrivilegedLocalProvider(transport: client)
        do {
            try await provider.authorize(authorization: client.externalAuthorization, prompt: prompt)
        } catch {
            await client.close()
            throw error
        }
        registry.register(provider)
        await MainActor.run {
            self.client = client
            self.provider = provider
        }
    }

    /// Keeps the connection (and so the password) for `remembered`, then closes it.
    func end() async {
        await MainActor.run {
            forget?.cancel()
            forget = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.remembered)
                guard !Task.isCancelled else { return }
                await self?.forgetNow()
            }
        }
    }

    @MainActor private func keptProvider() -> PrivilegedLocalProvider? {
        forget?.cancel()
        forget = nil
        return provider
    }

    @MainActor private func forgetNow() async {
        registry.unregister(.localAdministrator)
        let old = client
        client = nil
        provider = nil
        await old?.close()
    }

    /// Installs the helper when it is missing or differs from the bundled one, after asking.
    /// Throws `NotAllowed` when the user says no, `PrivilegedAccessDeclined` when the password
    /// dialog is cancelled.
    private func installIfNeeded() async throws {
        let state = HelperInstallation.state()
        switch state {
        case .current: return
        case .missingFromApp: throw VFSError.failed("Basil's administrator helper is missing from the app")
        case .notInstalled, .outdated:
            guard let controller = await controller, try await controller.askToInstallHelper(update: state == .outdated) else {
                throw NotAllowed()
            }
            try await HelperInstallation.install()
            await MainActor.run { controller.announce("Helper installed") }
        }
    }
}

/// The installed helper: its files in /Library, compared with the one in the app.
enum HelperInstallation {
    enum State: Equatable { case current, outdated, notInstalled, missingFromApp }

    /// The helper inside this copy of Basil.
    static var bundledTool: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/BasilHelper") }

    /// UI tests: pretends to install and remove, so nothing in /Library changes.
    private static let simulated = Mutex<State?>(nil)
    static func simulate(_ state: State?) { simulated.withLock { $0 = state } }

    /// Install Helper in First Setup and in Settings > General: the outcome in words.
    static func installFromSetup() async -> (installed: Bool, message: String) {
        do {
            try await install()
            return (true, "The helper was installed.")
        } catch is PrivilegedAccessDeclined {
            return (false, "The helper was not installed.")
        } catch {
            return (false, "The helper could not be installed: \(error.localizedDescription)")
        }
    }

    static func state() -> State {
        if let simulated = simulated.withLock({ $0 }) { return simulated }
        guard let bundled = try? Data(contentsOf: bundledTool, options: .mappedIfSafe) else { return .missingFromApp }
        let fm = FileManager.default
        guard fm.fileExists(atPath: BasilHelper.installedToolPath) || fm.fileExists(atPath: BasilHelper.installedPlistPath) else {
            return .notInstalled
        }
        guard let installed = try? Data(contentsOf: URL(fileURLWithPath: BasilHelper.installedToolPath), options: .mappedIfSafe),
              installed == bundled,
              let plist = try? Data(contentsOf: URL(fileURLWithPath: BasilHelper.installedPlistPath)),
              plist == launchdPlist() else { return .outdated }
        return .current
    }

    /// The launchd job: started on demand through its mach service, quits by itself when idle.
    static func launchdPlist() -> Data {
        let job: [String: Any] = [
            "Label": BasilHelper.label,
            "Program": BasilHelper.installedToolPath,
            "MachServices": [BasilHelper.label: true],
            "AssociatedBundleIdentifiers": [BasilHelper.appIdentifier],
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)) ?? Data()
    }

    /// Copies the helper and its job into /Library as root (one macOS password dialog) and
    /// loads the job. An older SMAppService registration is removed first.
    static func install() async throws {
        if simulated.withLock({ $0 }) != nil { return simulate(.current) }
        await removeOldRegistration()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("Basil helper \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let plist = scratch.appendingPathComponent("helper.plist")
        try launchdPlist().write(to: plist)
        let commands = [
            "/bin/launchctl bootout system/\(BasilHelper.label) 2>/dev/null; true",
            "/bin/launchctl bootout system/\(BasilHelper.identifier) 2>/dev/null; true",
            "/bin/mkdir -p /Library/PrivilegedHelperTools",
            "/usr/bin/install -o root -g wheel -m 755 \(shellQuoted(bundledTool.path)) \(shellQuoted(BasilHelper.installedToolPath))",
            "/usr/bin/install -o root -g wheel -m 644 \(shellQuoted(plist.path)) \(shellQuoted(BasilHelper.installedPlistPath))",
            "/bin/launchctl bootstrap system \(shellQuoted(BasilHelper.installedPlistPath))",
        ]
        try await runAsAdministrator(commands.joined(separator: " && "),
                                     prompt: "Basil wants to install its administrator helper, which copies and moves items you may not change as yourself.")
    }

    /// Unloads the job and deletes both files (one macOS password dialog).
    static func remove() async throws {
        if simulated.withLock({ $0 }) != nil { return simulate(.notInstalled) }
        await removeOldRegistration()
        let commands = [
            "/bin/launchctl bootout system/\(BasilHelper.label) 2>/dev/null; true",
            "/bin/rm -f \(shellQuoted(BasilHelper.installedPlistPath)) \(shellQuoted(BasilHelper.installedToolPath))",
        ]
        try await runAsAdministrator(commands.joined(separator: " && "),
                                     prompt: "Basil wants to remove its administrator helper.")
    }

    /// Earlier versions registered the helper with SMAppService; macOS never started it for a
    /// self-signed Basil. Unregistered once, quietly (nothing to do when it never was).
    static func removeOldRegistration() async {
        let old = SMAppService.daemon(plistName: "com.flameborn.basil.helper.plist")
        guard old.status != .notRegistered, old.status != .notFound else { return }
        try? await old.unregister()
    }

    private static func runAsAdministrator(_ command: String, prompt: String) async throws {
        func literal(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let script = "do shell script \(literal(command)) with prompt \(literal(prompt)) with administrator privileges"
        let cancelled = CancelFlag()
        do {
            try await withTaskCancellationHandler {
                try await AdministratorRemoval.runAppleScript(script, isCancelled: { cancelled.isSet })
            } onCancel: {
                cancelled.set()
            }
        } catch is AdministratorRemoval.Declined {
            throw PrivilegedAccessDeclined()
        }
    }

    /// Set when the task waiting for osascript is cancelled; osascript is then stopped.
    private final class CancelFlag: Sendable {
        private let state = Mutex(false)
        var isSet: Bool { state.withLock { $0 } }
        func set() { state.withLock { $0 = true } }
    }

    private static func shellQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Settings > General and First Setup.
    static var statusText: String {
        switch state() {
        case .current: "Installed"
        case .outdated: "Installed, an older version (Basil installs it again when it is needed)"
        case .notInstalled: "Not installed"
        case .missingFromApp: "Missing from Basil"
        }
    }
}

extension FirstSetupWindowController {
    /// UI tests: the administrator helper counts as not installed, and installing it only
    /// pretends to.
    public static func simulateHelper() { HelperInstallation.simulate(.notInstalled) }
}

extension MainWindowController {
    /// The window an operation's sheet goes on: the progress window while it is open, else a tool
    /// window in front (Disk Usage asks from its own window, which covers the main one).
    var operationSheetWindow: NSWindow? {
        if progressWindow.isOpen { return progressWindow.window }
        if let key = NSApp.keyWindow, key !== window, key.isVisible, key.attachedSheet == nil,
           !(key is NSPanel), key.sheetParent == nil {
            return key
        }
        return window
    }

    /// Asks before installing (or updating) the administrator helper. False when cancelled.
    func askToInstallHelper(update: Bool) async throws -> Bool {
        guard let window = operationSheetWindow else { return false }
        let ask = NSAlert()
        if update {
            ask.messageText = "Update Basil's administrator helper"
            ask.informativeText = """
            The administrator helper installed on this Mac is not the one in this version of Basil, so it has to be \
            installed again. macOS asks for an administrator password for that, then once more for the operation.
            """
            ask.addButton(withTitle: "Update Helper")
        } else {
            ask.messageText = "Install Basil's administrator helper"
            ask.informativeText = """
            To work with items you may not change as yourself, Basil uses a helper that runs as the system \
            administrator. It is installed in the Library folder of the startup disk and only accepts Basil. \
            macOS asks for an administrator password to install it, then once more for the operation. \
            You can remove it in Settings, General.
            """
            ask.addButton(withTitle: "Install Helper")
        }
        ask.addButton(withTitle: "Cancel")
        return await present(ask, in: window) == 0
    }
}
