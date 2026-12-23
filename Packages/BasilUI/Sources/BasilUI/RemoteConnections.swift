import AppKit
import BasilCore
import BasilVFS
import SwiftUI
import Synchronization

// Remote connections in the window: Cmd+K's connection manager (saved connections and Quick
// Connect), the questions a connection asks (host keys, passwords, passphrases), connecting,
// and Disconnect. The services themselves (SFTP, FTP, FTPS) are `RemoteConnector`s in the
// registry; the editor shows each one's logins and options as the connector describes them.

// MARK: Questions

/// The window's answers to connection questions: NSAlert sheets, with secrets read from and
/// saved to the Keychain (`secrets`).
final class RemotePromptsUI: RemotePrompts, @unchecked Sendable {
    private weak var controller: MainWindowController?
    private let secrets: any SecretStore

    @MainActor init(controller: MainWindowController, secrets: any SecretStore) {
        self.controller = controller
        self.secrets = secrets
    }

    func hostKey(_ question: HostKeyQuestion) async -> HostKeyAnswer {
        await MainActor.run { controller }?.askHostKey(question) ?? .cancel
    }

    func certificate(_ question: CertificateQuestion) async -> HostKeyAnswer {
        await MainActor.run { controller }?.askCertificate(question) ?? .cancel
    }

    /// Keychain keys whose stored secret was just handed out (only touched from one connection's
    /// login at a time).
    private let fromKeychain = Mutex<Set<String>>([])

    func secret(_ request: SecretRequest) async -> SecretAnswer? {
        if let key = request.keychainKey {
            let wasStored = fromKeychain.withLock { $0.remove(key) != nil }
            // A stored secret is tried first. When it was refused, it is wrong: forget it and ask.
            if request.retry, wasStored { secrets.remove(for: key) }
            if !request.retry, let stored = secrets.secret(for: key) {
                fromKeychain.withLock { _ = $0.insert(key) }
                return SecretAnswer(secret: stored, remember: false)
            }
        }
        return await MainActor.run { controller }?.askSecret(request)
    }

    func secretWorked(_ request: SecretRequest, _ answer: SecretAnswer) async {
        guard answer.remember, let key = request.keychainKey else { return }
        secrets.save(answer.secret, for: key)
    }

    func note(_ message: String) async {
        await MainActor.run { controller?.activePane.report(message) }
    }

    func browserSignIn(_ request: BrowserSignIn) async {
        await MainActor.run { controller }?.waitForBrowserSignIn(request)
    }
}

extension MainWindowController {
    func askHostKey(_ question: HostKeyQuestion) async -> HostKeyAnswer {
        guard let window else { return .cancel }
        let alert = NSAlert()
        switch question.reason {
        case .unknown:
            alert.messageText = "Basil has not connected to \(question.host) before. Trust it?"
            alert.informativeText = """
            Its \(question.keyType) key fingerprint is \(question.fingerprint).
            Check that this matches the server's key before you trust it. Remembered keys are saved in \(question.knownHostsFile).
            """
            alert.alertStyle = .informational
            alert.addButton(withTitle: "Trust and Remember")
            alert.addButton(withTitle: "Trust Once")
            alert.addButton(withTitle: "Cancel")
            return switch await present(alert, in: window) {
            case 0: .trustAndRemember
            case 1: .trustOnce
            default: .cancel
            }
        case .changed:
            alert.messageText = "Warning: the host key of \(question.host) has changed."
            alert.informativeText = """
            Someone may be intercepting the connection, or the server was set up again. Do not connect unless you know why the key changed.
            The new \(question.keyType) key fingerprint is \(question.fingerprint). The old key is in \(question.knownHostsFile).
            """
            alert.alertStyle = .critical
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Connect Once")
            alert.addButton(withTitle: "Replace Key and Connect")
            return switch await present(alert, in: window) {
            case 1: .trustOnce
            case 2: .trustAndRemember
            default: .cancel
            }
        }
    }

    func askCertificate(_ question: CertificateQuestion) async -> HostKeyAnswer {
        guard let window else { return .cancel }
        let alert = NSAlert()
        var details = "Issued to \(question.subject) by \(question.issuer)"
        if !question.validity.isEmpty { details += ", \(question.validity)" }
        details += ". Fingerprint \(question.fingerprint)."
        switch question.reason {
        case .untrusted(let why):
            alert.messageText = "macOS does not trust the certificate of \(question.host). Connect anyway?"
            alert.informativeText = """
            \(why)
            \(details)
            Check the fingerprint with the server's administrator before you trust it. Remembered certificates are saved in \(question.trustFile).
            """
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Trust and Remember")
            alert.addButton(withTitle: "Trust Once")
            alert.addButton(withTitle: "Cancel")
            return switch await present(alert, in: window) {
            case 0: .trustAndRemember
            case 1: .trustOnce
            default: .cancel
            }
        case .changed(let why):
            alert.messageText = "Warning: the certificate of \(question.host) has changed."
            alert.informativeText = """
            Someone may be intercepting the connection, or the server got a new certificate. Do not connect unless you know why it changed.
            \(why)
            The new certificate: \(details)
            """
            alert.alertStyle = .critical
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Connect Once")
            alert.addButton(withTitle: "Replace Certificate and Connect")
            return switch await present(alert, in: window) {
            case 1: .trustOnce
            case 2: .trustAndRemember
            default: .cancel
            }
        }
    }

    func askSecret(_ request: SecretRequest) async -> SecretAnswer? {
        guard let window else { return nil }
        let alert = NSAlert()
        let fieldLabel: String
        switch request.kind {
        case .password:
            fieldLabel = "Password"
            alert.messageText = request.retry ? "Wrong password for \(request.account). Try again." : "Password for \(request.account):"
        case .passphrase(let keyFile):
            let name = (keyFile as NSString).lastPathComponent
            fieldLabel = "Passphrase"
            alert.messageText = request.retry ? "Wrong passphrase for the key \(name). Try again." : "Passphrase for the key \(name):"
            alert.informativeText = "To log in to \(request.account) with \(keyFile)."
        case .named(let name):
            fieldLabel = name
            let lower = name.prefix(1).lowercased() + name.dropFirst()
            alert.messageText = request.retry ? "Wrong \(lower) for \(request.account). Try again." : "\(name) for \(request.account):"
        case .serverPrompt(let prompt):
            fieldLabel = prompt.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            alert.messageText = prompt
            alert.informativeText = "\(request.account) asks this to log in."
        }
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let width: CGFloat = 300
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: width, height: 24))
        field.setAccessibilityLabel(fieldLabel)
        let remember = NSButton(checkboxWithTitle: "Remember in Keychain", target: nil, action: nil)
        remember.frame = NSRect(x: 0, y: 0, width: width, height: 22)
        remember.state = .off
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 54))
        accessory.addSubview(field)
        if request.keychainKey != nil { accessory.addSubview(remember) } else { field.frame.origin.y = 0; accessory.frame.size.height = 24 }
        alert.accessoryView = accessory
        alert.window.initialFirstResponder = field
        let confirmed: Bool = await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
            alert.window.makeFirstResponder(field)
        }
        guard confirmed else { return nil }
        return SecretAnswer(secret: field.stringValue, remember: request.keychainKey != nil && remember.state == .on)
    }

    /// Opens the service's sign-in page in the browser and shows a sheet until the sign-in
    /// comes back (the connector cancels this task, which ends the sheet) or the user cancels.
    func waitForBrowserSignIn(_ request: BrowserSignIn) async {
        guard let window else { return }
        if opensBrowser { NSWorkspace.shared.open(request.url) }
        let alert = NSAlert()
        alert.messageText = "Sign in to \(request.service) in your browser"
        let account = request.account.map { " as \($0)" } ?? ""
        alert.informativeText = """
        Basil opened the \(request.service) sign-in page in your browser. Sign in there\(account) and choose Allow, and Basil goes on by itself. Basil never sees your password.
        """
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Open Browser Again")
        nonisolated(unsafe) let sheet = alert.window
        await withTaskCancellationHandler {
            while !Task.isCancelled {
                let answer = await present(alert, in: window)
                if Task.isCancelled || answer != 1 { break }
                if opensBrowser { NSWorkspace.shared.open(request.url) }
            }
        } onCancel: {
            // The sign-in came back from the browser: Basil comes to the front again.
            Task { @MainActor in
                if sheet.sheetParent != nil { window.endSheet(sheet) }
                NSApp.activate()
                window.makeKeyAndOrderFront(nil)
            }
        }
        if alert.window.sheetParent != nil { window.endSheet(alert.window) }
    }

    // MARK: Connecting

    /// Connects in the active pane and shows the start folder. Spoken: "Connecting to ..." when it
    /// takes longer than a second, then "Connected to erion@example.com".
    func connect(_ target: RemoteTarget, saved id: UUID? = nil, in chosen: PaneViewController? = nil,
                 then destination: VFSPath? = nil) {
        let pane = chosen ?? activePane
        // "Connecting to erion@example.com", "Connecting to Dropbox".
        var name = target.address
        if let connector = providers.connector(for: target.service), !connector.usesServerAddress {
            name = target.user.map { "\(connector.displayName) (\($0))" } ?? connector.displayName
        }
        guard providers.connector(for: target.service) != nil else {
            return pane.report("Basil cannot connect with \(target.service.rawValue.uppercased()) yet")
        }
        pane.showStatus("Connecting to \(name)")
        let slow = Task { [weak self] in
            try await Task.sleep(for: .seconds(1))
            self?.announce("Connecting to \(name)")
        }
        Task {
            defer { slow.cancel() }
            do {
                guard await confirmUnencrypted(target) else { throw RemoteCancelled() }
                let start = try await providers.connect(target, prompts: remotePrompts)
                slow.cancel()
                let connected = try? providers.provider(for: start.location) as? any ConnectedProvider
                let title = connected?.connectionTitle ?? name
                // A sign-in tells the saved connection which account it is (Dropbox).
                if let id, let updated = connected?.signedInTarget,
                   let index = settings.settings.connections.firstIndex(where: { $0.id == id }) {
                    settings.settings.connections[index].target = updated
                }
                connectionTargets[start.location] = connected?.signedInTarget ?? target
                if let destination, destination.outermostContainer.location == start.location {
                    pane.navigate(to: destination)
                } else if let destination, destination.location.container == nil,
                          destination.location.provider == start.location.provider,
                          let email = connected?.locationName,
                          destination.location.instance.lowercased() == email.lowercased() {
                    // A place saved when account services were named by email.
                    pane.navigate(to: VFSPath(location: start.location, path: destination.path))
                } else {
                    pane.navigate(to: start)
                }
                connectionEvent(.connect, .finished, title: title)
            } catch is RemoteCancelled {
                slow.cancel()
                pane.showStatus("Connection cancelled")
                connectionEvent(.connect, .cancelled, title: name)
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                slow.cancel()
                pane.showStatus(message, isError: true)
                connectionEvent(.connect, .failed, title: name, reason: message)
            }
        }
    }

    /// The sound and speech of connecting and disconnecting (Settings > Sounds and Speech).
    private func connectionEvent(_ kind: OperationKind, _ outcome: QueueOutcome, title: String, reason: String = "") {
        feedbackPlayer.perform(settings.settings.feedback.feedback(for: kind, outcome),
                               values: FeedbackValues(kind: OperationKindCatalog.info(kind), title: title,
                                                      done: outcome == .finished ? 1 : 0, total: 1, reason: reason))
    }

    // MARK: Bookmarks and typed addresses

    /// A bookmark: local folders and folders of open connections at once; a server folder that is
    /// not connected connects first (with the bookmark's target, else a saved connection of that
    /// server), then goes there.
    func openBookmark(_ bookmark: Bookmark, in pane: PaneViewController) {
        let location = bookmark.path.outermostContainer.location
        if location.provider == .local || (try? providers.provider(for: location)) != nil {
            return pane.navigate(to: bookmark.path)
        }
        let saved = savedConnection(for: location)
        guard let target = bookmark.target ?? saved?.target else {
            return pane.report("\(bookmark.name) is on \(location.displayInstance), which is not connected, and no saved connection matches it")
        }
        connect(target, saved: saved?.id, in: pane, then: bookmark.path)
    }

    /// The saved connection that leads to a location: same service, and its account or host in
    /// the location's name ("alice@example.com:2222"; for account services such as Dropbox the
    /// account ID, or the email of a location saved before locations were named by ID).
    func savedConnection(for location: ProviderLocation) -> SavedConnection? {
        let instance = location.instance.lowercased()
        let candidates = settings.settings.connections.filter { $0.target.service == location.provider }
        if let connector = providers.connector(for: location.provider), !connector.usesServerAddress {
            return candidates.first { $0.target.host == location.instance }
                ?? candidates.first { $0.target.user?.lowercased() == instance }
        }
        return candidates.first { c in
            let t = c.target
            if let user = t.user?.lowercased(), !t.host.isEmpty,
               instance == "\(user)@\(t.host.lowercased())" || instance.hasPrefix("\(user)@\(t.host.lowercased()):") { return true }
            return false
        } ?? candidates.first { c in
            let t = c.target
            return (t.user.map { instance == $0.lowercased() } ?? false)
                || (!t.host.isEmpty && instance.contains(t.host.lowercased()))
        }
    }

    /// The F5/F6 target field: "sftp://alice@host/path" and the like name a server folder. An
    /// open connection whose address starts the text is used as it is; otherwise Basil connects
    /// (asking what connecting asks) and copies to the folder the address names. Anything else is
    /// a path in the active pane's place. Nil when connecting failed (reported) or was cancelled.
    func resolveTarget(_ text: String, relativeTo directory: VFSPath) async -> VFSPath? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("://") else { return resolve(trimmed, relativeTo: directory) }
        if let open = openConnectionPath(trimmed) { return open }
        guard var target = RemoteTarget.parse(trimmed, defaultService: ProviderID("sftp")) else {
            activePane.report("\(trimmed) is not an address Basil can connect to")
            return nil
        }
        if providers.connector(for: target.service) == nil,
           let named = providers.remoteConnectors.first(where: { $0.schemeAliases.contains(target.service.rawValue) }) {
            target.service = named.service
        }
        guard providers.connector(for: target.service) != nil else {
            activePane.report("Basil cannot connect with \(target.service.rawValue.uppercased())")
            return nil
        }
        guard await confirmUnencrypted(target) else { return nil }
        activePane.report("Connecting to \(target.address)")
        do {
            let start = try await providers.connect(target, prompts: remotePrompts)
            connectionTargets[start.location] = target
            activePane.report("Connected to \(target.address)")
            return start
        } catch is RemoteCancelled {
            activePane.report("Connection cancelled")
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            activePane.report(message)
            announce(message)
        }
        return nil
    }

    /// Plain FTP, WebDAV or S3 over HTTP: asks once per server (Connect Anyway / Cancel, with
    /// "Do not ask again for this server"). True when connecting may go on.
    func confirmUnencrypted(_ target: RemoteTarget) async -> Bool {
        guard let connector = providers.connector(for: target.service), connector.isUnencrypted(target) else { return true }
        let key = "\(target.service.rawValue)://\(target.host.lowercased()):\(target.port ?? connector.defaultPort)"
        if unencryptedAcceptedNow.contains(key) || settings.settings.unencryptedAccepted.contains(key) { return true }
        guard let window else { return false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "The connection to \(target.host) is not encrypted. Connect anyway?"
        alert.informativeText = """
        \(connector.displayName) sends your password and your files as plain text, so anyone on the same network can read them. Use an encrypted protocol (SFTP, FTPS or HTTPS) if the server offers one.
        """
        alert.addButton(withTitle: "Connect Anyway")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Do not ask again for this server"
        alert.suppressionButton?.state = .off
        guard await present(alert, in: window) == 0 else { return false }
        unencryptedAcceptedNow.insert(key)
        if alert.suppressionButton?.state == .on { settings.settings.unencryptedAccepted.append(key) }
        return true
    }

    /// The connection the active pane shows, if any.
    var activeConnection: (any ConnectedProvider)? {
        let location = activePane.model.directory.outermostContainer.location
        return try? providers.provider(for: location) as? any ConnectedProvider
    }

    /// Net > Disconnect: closes the active pane's connection. Panes and tabs that show it go to
    /// the home folder.
    func disconnectActive() {
        guard let connection = activeConnection else { return announceImmediately("This pane is not connected to a server") }
        disconnect(connection)
    }

    func disconnect(_ connection: any ConnectedProvider) {
        let location = connection.location
        let home = VFSPath.local(FileManager.default.homeDirectoryForCurrentUser.path)
        for pane in [left, right] {
            pane.leaveConnection(location, for: home)
        }
        let title = connection.connectionTitle
        Task {
            await providers.disconnect(location)
            connectionEvent(.disconnect, .finished, title: title)
        }
    }

    /// Panes showing a remote folder, or a plugin's folders, reread after an operation: those
    /// folders are not watched.
    func rereadRemotePanes() {
        for pane in [left, right] where !pane.model.isLoading {
            let location = pane.model.directory.outermostContainer.location
            guard let provider = try? providers.provider(for: location) else { continue }
            let unwatched = location.container == nil && Listings.info(location) == nil && location != .local
                && !provider.capabilities.contains(.watch)
            if provider is any ConnectedProvider || unwatched {
                pane.model.refresh()
            }
        }
    }

    /// A saved connection's title: its name, the address, or for an account service
    /// ("Dropbox") the service and the account's email.
    func connectionTitle(_ connection: SavedConnection) -> String {
        ConnectionsModel.title(connection, service: providers.connector(for: connection.target.service).map(ConnectionsModel.Service.init))
    }

    /// A saved connection was deleted: the connector forgets the account when no other saved
    /// connection uses it (Dropbox revokes its sign-in), after its open connection is closed.
    func forgetConnection(_ target: RemoteTarget, remaining: [RemoteTarget]) {
        guard let connector = providers.connector(for: target.service) else { return }
        if !connector.usesServerAddress, !target.host.isEmpty,
           !remaining.contains(where: { $0.service == target.service && $0.host == target.host }),
           let open = providers.openConnections.first(where: { $0.location.provider == target.service && $0.location.instance == target.host }) {
            disconnect(open)
        }
        Task { await connector.forget(target, remaining: remaining) }
    }

    // MARK: Cmd+K

    func showConnections() {
        guard let window else { return }
        let model = ConnectionsModel(saved: settings.settings.connections,
                                     services: providers.remoteConnectors.map(ConnectionsModel.Service.init),
                                     aliases: providers.remoteConnectors.flatMap { $0.knownHosts() })
        let hosting = NSHostingController(rootView: ConnectionsView(model: model))
        hosting.sizingOptions = [.preferredContentSize]
        hosting.view.setAccessibilityLabel("Connections")
        let sheet = EscapableSheet(contentViewController: hosting)
        sheet.title = "Connect to Server"
        let pane = activePane
        sheet.onCancel = { model.cancel() }
        model.onSave = { [weak self] saved in self?.settings.settings.connections = saved }
        model.onClose = { [weak window, weak sheet] in
            if let sheet { window?.endSheet(sheet) }
        }
        model.onConnect = { [weak self, weak window, weak sheet] target, id in
            if let sheet { window?.endSheet(sheet) }
            self?.connect(target, saved: id)
        }
        model.onForget = { [weak self] target, remaining in self?.forgetConnection(target, remaining: remaining) }
        model.announce = { [weak self] message in self?.announce(message) }
        window.beginSheet(sheet) { [weak window] _ in
            window?.makeFirstResponder(pane.tableView)
        }
        // A control must have the focus: SwiftUI left it on the sheet's group, and VoiceOver,
        // coming from the Net menu, then stayed on the dialog itself.
        let preferList = !model.saved.isEmpty
        DispatchQueue.main.async { [weak sheet, weak hosting] in
            guard let sheet, let root = hosting?.view else { return }
            let control = preferList ? Self.firstSubview(of: root, NSTableView.self) : nil
            if let control = control ?? Self.firstSubview(of: root, NSTextField.self, where: \.isEditable) {
                sheet.makeFirstResponder(control)
            }
        }
    }

    private static func firstSubview<V: NSView>(of view: NSView, _ type: V.Type, where test: (V) -> Bool = { _ in true }) -> V? {
        for subview in view.subviews {
            if let match = subview as? V, test(match) { return match }
            if let match = firstSubview(of: subview, type, where: test) { return match }
        }
        return nil
    }
}

extension PaneViewController {
    /// The pane and its tabs leave a connection that is being closed.
    func leaveConnection(_ location: ProviderLocation, for home: VFSPath) {
        leave(where: { $0.outermostContainer.location == location }, for: home)
    }

    /// The pane and its tabs leave the folders `inside` names (a connection being closed, a
    /// volume being ejected) for `home`.
    func leave(where inside: (VFSPath) -> Bool, for home: VFSPath) {
        for i in tabs.indices where i != activeTabIndex && inside(tabs[i].directory) {
            tabs[i].directory = home
            tabs[i].cursor = nil
        }
        if inside(model.directory) { navigate(to: home) }
    }
}

// MARK: The manager

@MainActor @Observable
final class ConnectionsModel {
    /// What the editor shows for one connector.
    struct Service: Equatable {
        let id: ProviderID
        let name: String
        let defaultPort: Int
        let logins: [RemoteLogin]
        let automaticLoginTitle: String
        let hostPlaceholder: String
        let userPlaceholder: String
        let options: [RemoteOption]
        /// False for an account rather than a server (Dropbox): no Host, Port, User or login.
        let usesServerAddress: Bool
        let loginNote: String?
        let pathPlaceholder: String?
        let schemeAliases: [String]

        init(_ connector: any RemoteConnector) {
            id = connector.service
            name = connector.displayName
            defaultPort = connector.defaultPort
            logins = connector.logins
            automaticLoginTitle = connector.automaticLoginTitle
            hostPlaceholder = connector.hostPlaceholder
            userPlaceholder = connector.userPlaceholder
            options = connector.options
            usesServerAddress = connector.usesServerAddress
            loginNote = connector.loginNote
            pathPlaceholder = connector.pathPlaceholder
            schemeAliases = connector.schemeAliases
        }
    }

    /// The name, else the address, else for an account service "Dropbox (erion@example.com)".
    static func title(_ connection: SavedConnection, service: Service?) -> String {
        let name = connection.name.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { return name }
        return subtitle(connection, service: service)
    }

    /// What the list shows under a named connection: the address, or the account.
    static func subtitle(_ connection: SavedConnection, service: Service?) -> String {
        guard let service, !service.usesServerAddress else { return connection.target.address }
        let account = connection.target.user.map { "(\($0))" } ?? "(not signed in yet)"
        return "\(service.name) \(account)"
    }

    func title(_ connection: SavedConnection) -> String { Self.title(connection, service: service(connection.target.service)) }
    func subtitle(_ connection: SavedConnection) -> String { Self.subtitle(connection, service: service(connection.target.service)) }

    var saved: [SavedConnection]
    var selection: UUID?
    var quick = ""
    /// The connection being edited (new or existing), shown while `isEditing`. Never optional:
    /// SwiftUI crashes reading a Binding(optional) that a field still holds after it became nil.
    var draft = ConnectionDraft(SavedConnection(name: "", target: RemoteTarget(service: ProviderID("sftp"), host: "")), isNew: true)
    var isEditing = false
    let services: [Service]
    let aliases: [String]

    @ObservationIgnored var onConnect: ((RemoteTarget, UUID?) -> Void)?
    /// A saved connection was deleted (target, the targets still saved).
    @ObservationIgnored var onForget: ((RemoteTarget, [RemoteTarget]) -> Void)?
    @ObservationIgnored var onSave: (([SavedConnection]) -> Void)?
    @ObservationIgnored var onClose: (() -> Void)?
    @ObservationIgnored var announce: ((String) -> Void)?

    init(saved: [SavedConnection], services: [Service], aliases: [String]) {
        self.saved = saved
        self.services = services
        self.aliases = aliases
        selection = saved.first?.id
    }

    var defaultService: ProviderID { addressServices.first?.id ?? ProviderID("sftp") }

    /// The services Quick Connect can reach by address.
    var addressServices: [Service] { services.filter(\.usesServerAddress) }

    func service(_ id: ProviderID) -> Service? { services.first { $0.id == id } }

    var selected: SavedConnection? { saved.first { $0.id == selection } }

    var quickTarget: RemoteTarget? {
        guard var target = RemoteTarget.parse(quick, defaultService: defaultService) else { return nil }
        // "https://host/dav" names WebDAV over HTTPS.
        if service(target.service) == nil,
           let named = services.first(where: { $0.schemeAliases.contains(target.service.rawValue) }) {
            target.service = named.id
        }
        guard service(target.service)?.usesServerAddress != false else { return nil }
        return target
    }

    func connectQuick() {
        guard let target = quickTarget else { return announce?("Type an address such as user@host") ?? () }
        onConnect?(target, nil)
    }

    func connectSelected() {
        guard let connection = selected else { return }
        onConnect?(connection.target, connection.id)
    }

    func newConnection() {
        let target = quickTarget ?? RemoteTarget(service: defaultService, host: "")
        draft = ConnectionDraft(SavedConnection(name: "", target: target), isNew: true)
        isEditing = true
    }

    func editSelected() {
        guard let connection = selected else { return }
        draft = ConnectionDraft(connection, isNew: false)
        isEditing = true
    }

    func duplicateSelected() {
        guard let connection = selected, let index = saved.firstIndex(where: { $0.id == connection.id }) else { return }
        let copy = SavedConnection(name: connection.name.isEmpty ? "" : "\(connection.name) copy", target: connection.target)
        saved.insert(copy, at: index + 1)
        selection = copy.id
        onSave?(saved)
        announce?("Duplicated \(title(connection))")
    }

    func deleteSelected() {
        guard let connection = selected, let index = saved.firstIndex(where: { $0.id == connection.id }) else { return }
        saved.remove(at: index)
        selection = saved.indices.contains(index) ? saved[index].id : saved.last?.id
        onSave?(saved)
        onForget?(connection.target, saved.map(\.target))
        announce?("Deleted \(title(connection))")
    }

    func move(by offset: Int) {
        guard let id = selection, let i = saved.firstIndex(where: { $0.id == id }), saved.indices.contains(i + offset) else { return }
        saved.swapAt(i, i + offset)
        onSave?(saved)
    }

    func finishEditing(save: Bool) {
        guard isEditing else { return }
        isEditing = false
        guard save, let connection = draft.connection(service: service(draft.service)) else { return }
        if let index = saved.firstIndex(where: { $0.id == connection.id }) {
            saved[index] = connection
        } else {
            saved.append(connection)
        }
        selection = connection.id
        onSave?(saved)
        announce?("Saved \(title(connection))")
    }

    /// Escape: leaves the editor, or closes the manager.
    func cancel() {
        if isEditing { finishEditing(save: false) } else { onClose?() }
    }
}

/// The editor's fields as typed.
struct ConnectionDraft {
    enum Auth: String, CaseIterable, Identifiable {
        case automatic, password, keyFile
        var id: String { rawValue }
        var login: RemoteLogin {
            switch self {
            case .automatic: .automatic
            case .password: .password
            case .keyFile: .keyFile
            }
        }
        func title(_ service: ConnectionsModel.Service?) -> String {
            switch self {
            case .automatic: service?.automaticLoginTitle ?? "Automatic"
            case .password: "Password"
            case .keyFile: "Key file"
            }
        }
    }

    let id: UUID
    let isNew: Bool
    var name: String
    var service: ProviderID
    var host: String
    var port: String
    var user: String
    var path: String
    var auth: Auth
    var keyFile: String
    /// The service's own options as set (missing: the default).
    var options: [String: String]
    /// What the connection held before editing; an account service keeps its account
    /// (host and user) only while its service stays the same.
    let original: RemoteTarget

    init(_ connection: SavedConnection, isNew: Bool) {
        id = connection.id
        self.isNew = isNew
        name = connection.name
        service = connection.target.service
        host = connection.target.host
        port = connection.target.port.map(String.init) ?? ""
        user = connection.target.user ?? ""
        path = connection.target.path ?? ""
        switch connection.target.authentication {
        case .automatic: auth = .automatic; keyFile = ""
        case .password: auth = .password; keyFile = ""
        case .keyFile(let file): auth = .keyFile; keyFile = file
        }
        options = connection.target.options ?? [:]
        original = connection.target
    }

    /// The login actually used: the chosen one when the service offers it, else its first.
    func effectiveAuth(_ service: ConnectionsModel.Service?) -> Auth {
        guard let logins = service?.logins, !logins.contains(auth.login), let first = logins.first else { return auth }
        return Auth.allCases.first { $0.login == first } ?? auth
    }

    func option(_ option: RemoteOption) -> String {
        options[option.key] ?? option.value(in: RemoteTarget(service: service, host: ""))
    }

    func problem(_ service: ConnectionsModel.Service?) -> String? {
        if service?.usesServerAddress == false { return nil }
        if host.trimmingCharacters(in: .whitespaces).isEmpty { return "Type the server's host name or address." }
        let trimmedPort = port.trimmingCharacters(in: .whitespaces)
        if !trimmedPort.isEmpty, Int(trimmedPort).map({ (1...65535).contains($0) }) != true { return "The port must be a number from 1 to 65535." }
        if effectiveAuth(service) == .keyFile, keyFile.trimmingCharacters(in: .whitespaces).isEmpty { return "Choose the private key file." }
        return nil
    }

    func connection(service info: ConnectionsModel.Service?) -> SavedConnection? {
        guard problem(info) == nil else { return nil }
        let trim = { (s: String) in s.trimmingCharacters(in: .whitespaces) }
        let authentication: RemoteTarget.Authentication = switch effectiveAuth(info) {
        case .automatic: .automatic
        case .password: .password
        case .keyFile: .keyFile(trim(keyFile))
        }
        var target = RemoteTarget(service: service, host: trim(host), port: Int(trim(port)),
                                  user: trim(user).isEmpty ? nil : trim(user),
                                  path: trim(path).isEmpty ? nil : trim(path), authentication: authentication)
        if info?.usesServerAddress == false {
            // The account comes from signing in, never from typing.
            let same = original.service == service
            target.host = same ? original.host : ""
            target.user = same ? original.user : nil
            target.port = nil
            target.authentication = .automatic
        }
        // Only this service's options, and only those that differ from their defaults.
        var kept: [String: String] = [:]
        for option in info?.options ?? [] {
            if let value = options[option.key], value != option.value(in: RemoteTarget(service: service, host: "")) {
                kept[option.key] = value
            }
        }
        target.options = kept.isEmpty ? nil : kept
        return SavedConnection(id: id, name: trim(name), target: target)
    }
}

struct ConnectionsView: View {
    @Bindable var model: ConnectionsModel

    var body: some View {
        Group {
            if model.isEditing {
                ConnectionEditor(model: model)
            } else {
                ConnectionList(model: model)
            }
        }
        .padding(16)
        .frame(width: 560)
    }
}

struct ConnectionList: View {
    @Bindable var model: ConnectionsModel
    @FocusState private var quickFocused: Bool
    /// The connection Delete asks about.
    @State private var deleting: SavedConnection?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect to Server").font(.headline)
            HStack {
                TextField("Address", text: $model.quick, prompt: Text("user@host:port/folder"))
                    .accessibilityLabel("Address")
                    .focused($quickFocused)
                    .onSubmit { model.connectQuick() }
                Button("Quick Connect") { model.connectQuick() }
                    .disabled(model.quickTarget == nil)
            }
            if model.addressServices.count > 1 {
                Text("Addresses can start with \(model.addressServices.map { "\($0.id.rawValue):// for \($0.name)" }.joined(separator: ", ")). Without one, \(model.addressServices.first?.name ?? "") is used.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
            }
            if !model.aliases.isEmpty {
                Text("Host aliases from ~/.ssh/config work too: \(model.aliases.prefix(8).joined(separator: ", ")).")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
            }
            Text("Saved connections").font(.subheadline)
            List(selection: $model.selection) {
                ForEach(model.saved) { connection in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.title(connection))
                        if !connection.name.isEmpty {
                            Text(model.subtitle(connection))
                                .font(.callout)
                                .foregroundStyle(Theme.secondaryTextColor)
                        }
                    }
                    .tag(connection.id)
                    .accessibilityElement(children: .combine)
                    .accessibilityAction(named: "Connect") { model.selection = connection.id; model.connectSelected() }
                    .accessibilityAction(named: "Edit") { model.selection = connection.id; model.editSelected() }
                    .accessibilityAction(named: "Move Up") { model.selection = connection.id; model.move(by: -1) }
                    .accessibilityAction(named: "Move Down") { model.selection = connection.id; model.move(by: 1) }
                    .accessibilityAction(named: "Delete") { model.selection = connection.id; askDelete() }
                }
            }
            .accessibilityLabel("Saved connections")
            .frame(minHeight: 160)
            .onKeyPress(.return) {
                model.connectSelected()
                return .handled
            }
            // Delete and Forward Delete ask before deleting; Cmd+Up and Cmd+Down move, like the queue.
            .onDeleteCommand { askDelete() }
            .onKeyPress(.deleteForward) {
                askDelete()
                return .handled
            }
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                guard press.modifiers == .command else { return .ignored }
                model.move(by: press.key == .upArrow ? -1 : 1)
                return .handled
            }
            if model.saved.isEmpty {
                Text("No saved connections. Use New to add one.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
            }
            HStack {
                Button("New") { model.newConnection() }
                    .keyboardShortcut("n", modifiers: .command)
                Button("Edit") { model.editSelected() }.disabled(model.selected == nil)
                    .keyboardShortcut("e", modifiers: .command)
                Button("Duplicate") { model.duplicateSelected() }.disabled(model.selected == nil)
                    .keyboardShortcut("d", modifiers: .command)
                Button("Delete") { askDelete() }.disabled(model.selected == nil)
                Spacer()
                Button("Close") { model.onClose?() }
                    .keyboardShortcut(.cancelAction)
                Button("Connect") { model.connectSelected() }
                    .disabled(model.selected == nil)
            }
        }
        .onAppear { quickFocused = model.saved.isEmpty }
        .alert(deleting.map { "Delete \(model.title($0))?" } ?? "", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { connection in
            Button("Delete", role: .destructive) {
                model.selection = connection.id
                model.deleteSelected()
            }
            Button("Cancel", role: .cancel) {}
        } message: { connection in
            Text(model.service(connection.target.service)?.usesServerAddress == false
                 ? "Basil forgets this connection and signs out of the account, unless another saved connection uses it. This cannot be undone."
                 : "Basil forgets this connection. This cannot be undone.")
        }
    }

    private func askDelete() {
        guard let connection = model.selected else { return }
        deleting = connection
    }
}

struct ConnectionEditor: View {
    @Bindable var model: ConnectionsModel
    @FocusState private var hostFocused: Bool

    var body: some View {
        let binding = $model.draft
        let draft = model.draft
        let service = model.service(draft.service)
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.isNew ? "New Connection" : "Edit \(draft.name.isEmpty ? model.title(SavedConnection(name: "", target: draft.original)) : draft.name)").font(.headline)
            Form {
                TextField("Name", text: binding.name, prompt: Text("Optional"))
                    .accessibilityLabel("Name")
                if model.services.count > 1 {
                    Picker("Protocol", selection: binding.service) {
                        ForEach(model.services, id: \.id) { Text($0.name).tag($0.id) }
                    }
                    .accessibilityLabel("Protocol")
                }
                let address = service?.usesServerAddress != false
                if address {
                    TextField("Host", text: binding.host, prompt: Text(service?.hostPlaceholder ?? "Name or address"))
                        .accessibilityLabel("Host")
                        .focused($hostFocused)
                    TextField("Port", text: binding.port, prompt: Text(defaultPortText(draft.service)))
                        .accessibilityLabel("Port")
                    TextField("User", text: binding.user, prompt: Text(service?.userPlaceholder ?? NSUserName()))
                        .accessibilityLabel("User")
                } else {
                    let account = draft.original.service == draft.service ? draft.original.user : nil
                    Text("Account: \(account ?? "not signed in yet")")
                }
                TextField("Start folder", text: binding.path, prompt: Text(service?.pathPlaceholder ?? (address ? "Home folder on the server" : "Top folder")))
                    .accessibilityLabel("Start folder")
                let logins = ConnectionDraft.Auth.allCases.filter { service?.logins.contains($0.login) ?? true }
                if address, logins.count > 1 {
                    Picker("Log in with", selection: binding.auth) {
                        ForEach(logins) { Text($0.title(service)).tag($0) }
                    }
                    .accessibilityLabel("Log in with")
                }
                if address, draft.effectiveAuth(service) == .keyFile {
                    HStack {
                        TextField("Key file", text: binding.keyFile, prompt: Text("~/.ssh/id_ed25519"))
                            .accessibilityLabel("Key file")
                        Button("Choose Key File") {
                            if let path = chooseKeyFile() { binding.wrappedValue.keyFile = path }
                        }
                    }
                }
                ForEach(service?.options ?? []) { option in
                    optionControl(option, binding)
                    if let help = option.help {
                        Text(help)
                            .font(.callout)
                            .foregroundStyle(Theme.secondaryTextColor)
                    }
                }
                Text(service?.loginNote ?? "Passwords and passphrases are asked for when connecting and can be remembered in the Keychain.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
                if let problem = draft.problem(service) {
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(Theme.errorTextColor)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { model.finishEditing(save: false) }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { model.finishEditing(save: true) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.problem(service) != nil)
            }
        }
        .onAppear { hostFocused = true }
    }

    @ViewBuilder
    private func optionControl(_ option: RemoteOption, _ binding: Binding<ConnectionDraft>) -> some View {
        switch option.kind {
        case .toggle:
            Toggle(isOn: Binding(
                get: { binding.wrappedValue.option(option) == "true" },
                set: { binding.wrappedValue.options[option.key] = $0 ? "true" : "false" })) { ControlLabel(option.title) }
                .accessibilityLabel(option.title)
        case .choice(let choices, _):
            Picker(option.title, selection: Binding(
                get: { binding.wrappedValue.option(option) },
                set: { binding.wrappedValue.options[option.key] = $0 })) {
                ForEach(choices, id: \.value) { Text($0.title).tag($0.value) }
            }
            .accessibilityLabel(option.title)
        }
    }

    private func defaultPortText(_ service: ProviderID) -> String {
        model.services.first { $0.id == service }.map { "\($0.defaultPort)" } ?? "Default"
    }

    private func chooseKeyFile() -> String? {
        let panel = NSOpenPanel()
        panel.title = "Choose a private key"
        panel.prompt = "Choose"
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return url.path.hasPrefix(home + "/") ? "~" + url.path.dropFirst(home.count) : url.path
    }
}
