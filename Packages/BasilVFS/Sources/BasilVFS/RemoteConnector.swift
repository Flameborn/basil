import BasilCore
import Foundation
import Synchronization

/// A question about a server's host key that only the user can answer.
public struct HostKeyQuestion: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        /// The host is not in known_hosts.
        case unknown
        /// known_hosts has a different key of the same type: possibly an attack.
        case changed
    }

    public var reason: Reason
    /// "example.com" or "[example.com]:2222", as known_hosts writes it.
    public var host: String
    /// "ED25519", "ECDSA", "RSA".
    public var keyType: String
    /// "SHA256:..." like ssh prints it.
    public var fingerprint: String
    /// Where the key would be saved.
    public var knownHostsFile: String

    public init(reason: Reason, host: String, keyType: String, fingerprint: String, knownHostsFile: String) {
        self.reason = reason
        self.host = host
        self.keyType = keyType
        self.fingerprint = fingerprint
        self.knownHostsFile = knownHostsFile
    }
}

public enum HostKeyAnswer: Sendable, Equatable {
    /// Connect and save the key in known_hosts (replacing a changed one).
    case trustAndRemember
    /// Connect this time only.
    case trustOnce
    case cancel
}

/// A secret a connection needs: a password, a key passphrase or a keyboard-interactive answer.
public struct SecretRequest: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case password
        /// The path of the encrypted private key.
        case passphrase(keyFile: String)
        /// A server question (keyboard-interactive), with its own prompt text.
        case serverPrompt(String)
        /// A password the service names otherwise ("Secret access key" for S3).
        case named(String)
    }

    public var kind: Kind
    /// "user@host" or "user@host:port".
    public var account: String
    /// The previous answer was wrong.
    public var retry: Bool
    /// Keychain key the UI may read before asking and save to after it worked.
    public var keychainKey: String?

    public init(kind: Kind, account: String, retry: Bool, keychainKey: String?) {
        self.kind = kind
        self.account = account
        self.retry = retry
        self.keychainKey = keychainKey
    }
}

public struct SecretAnswer: Sendable, Equatable {
    public var secret: String
    /// Save in the Keychain once it worked.
    public var remember: Bool
    public init(secret: String, remember: Bool) {
        self.secret = secret
        self.remember = remember
    }
}

/// A TLS certificate macOS does not trust (FTPS), or one that differs from the certificate the
/// user trusted before.
public struct CertificateQuestion: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        /// Not trusted by the system; the text says why ("is self-signed", "has expired").
        case untrusted(String)
        /// The user trusted another certificate for this server before: possibly an attack.
        case changed(String)
    }

    public var reason: Reason
    /// "example.com:990" (the port only when it is not the service's default).
    public var host: String
    /// The certificate's common name or, without one, its whole subject.
    public var subject: String
    public var issuer: String
    /// "until 22 November 2027"; empty when unknown.
    public var validity: String
    /// "SHA256:" and the hex SHA-256 of the certificate, in pairs separated by colons.
    public var fingerprint: String
    /// Where a remembered certificate is saved.
    public var trustFile: String

    public init(reason: Reason, host: String, subject: String, issuer: String, validity: String,
                fingerprint: String, trustFile: String) {
        self.reason = reason
        self.host = host
        self.subject = subject
        self.issuer = issuer
        self.validity = validity
        self.fingerprint = fingerprint
        self.trustFile = trustFile
    }
}

/// A sign-in on the service's website (Dropbox): the page to open in the browser.
public struct BrowserSignIn: Sendable, Equatable {
    /// "Dropbox"
    public var service: String
    public var url: URL
    /// The account a saved connection used before ("erion@example.com"), or nil.
    public var account: String?

    public init(service: String, url: URL, account: String? = nil) {
        self.service = service
        self.url = url
        self.account = account
    }
}

/// The UI's side of connecting: questions only the user can answer. Every call may wait for the
/// user; nil or `.cancel` stops the connection.
public protocol RemotePrompts: Sendable {
    func hostKey(_ question: HostKeyQuestion) async -> HostKeyAnswer
    /// A TLS certificate the system does not trust: trust and remember it, trust once, or stop.
    func certificate(_ question: CertificateQuestion) async -> HostKeyAnswer
    func secret(_ request: SecretRequest) async -> SecretAnswer?
    /// A secret worked: save it if the user asked to.
    func secretWorked(_ request: SecretRequest, _ answer: SecretAnswer) async
    /// Something the user should know about the connection (unsupported ssh config keys, ...).
    func note(_ message: String) async
    /// Opens `request.url` in the browser and shows that Basil waits for the sign-in there.
    /// Returns when the user gives up; the connector cancels the task once the sign-in came
    /// back to Basil, and the UI then stops waiting.
    func browserSignIn(_ request: BrowserSignIn) async
}

extension RemotePrompts {
    public func certificate(_ question: CertificateQuestion) async -> HostKeyAnswer { .cancel }
    public func secretWorked(_ request: SecretRequest, _ answer: SecretAnswer) async {}
    public func note(_ message: String) async {}
    /// Without a UI there is nobody to sign in: give up at once.
    public func browserSignIn(_ request: BrowserSignIn) async {}
}

/// The connection was stopped by the user (a cancelled prompt).
public struct RemoteCancelled: Error, LocalizedError, Sendable {
    public init() {}
    public var errorDescription: String? { "Connection cancelled" }
}

/// A setting of one service that the connection editor shows (FTP: active mode, name encoding).
/// The value is kept in `RemoteTarget.options` under `key`.
public struct RemoteOption: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        /// A checkbox; the value is "true" or "false".
        case toggle(default: Bool)
        /// A pop-up of (value, title) pairs.
        case choice([Choice], default: String)
    }

    public struct Choice: Sendable, Equatable, Hashable {
        public var value: String
        public var title: String
        public init(value: String, title: String) {
            self.value = value
            self.title = title
        }
    }

    public var key: String
    public var title: String
    public var kind: Kind
    /// A sentence under the control, or nil.
    public var help: String?
    public var id: String { key }

    public init(key: String, title: String, kind: Kind, help: String? = nil) {
        self.key = key
        self.title = title
        self.kind = kind
        self.help = help
    }

    /// The value as stored, or the default.
    public func value(in target: RemoteTarget) -> String {
        if let value = target.option(key) { return value }
        switch kind {
        case .toggle(let on): return on ? "true" : "false"
        case .choice(_, let value): return value
        }
    }
}

/// How a service can log in, for the editor's "Log in with" pop-up.
public enum RemoteLogin: Sendable, Equatable, Hashable {
    case automatic, password, keyFile
}

/// A remote service (SFTP, FTP, FTPS; Dropbox and others later, also from plugins). Registered in
/// `ProviderRegistry`; the UI only asks the registry.
public protocol RemoteConnector: Sendable {
    var service: ProviderID { get }
    /// "SFTP"
    var displayName: String { get }
    var defaultPort: Int { get }
    /// Host aliases the service knows on its own (SFTP: ~/.ssh/config), for suggestions.
    func knownHosts() -> [String]
    /// The login choices the editor offers; with only one the editor shows none.
    var logins: [RemoteLogin] { get }
    /// What the editor's "Log in with" pop-up says for `.automatic`.
    var automaticLoginTitle: String { get }
    /// Placeholder texts for the editor's Host and User fields.
    var hostPlaceholder: String { get }
    var userPlaceholder: String { get }
    /// The service's own settings, shown in the editor below the common fields.
    var options: [RemoteOption] { get }
    /// False for services that are an account rather than a server (Dropbox): the editor shows
    /// no Host, Port, User or login fields, and Quick Connect does not offer the service.
    var usesServerAddress: Bool { get }
    /// A sentence the editor shows about logging in (Dropbox: signing in on its website).
    var loginNote: String? { get }
    /// True when this target sends the password and files unencrypted (plain FTP, WebDAV and S3
    /// over HTTP): the UI warns once per server before connecting.
    func isUnencrypted(_ target: RemoteTarget) -> Bool
    /// Placeholder text for the editor's Start folder field; nil: the usual one.
    var pathPlaceholder: String? { get }
    /// Other URL schemes Quick Connect reads as this service ("https" for WebDAV over HTTPS).
    var schemeAliases: [String] { get }
    /// A saved connection is being deleted: forget what only it needed (Dropbox: revoke the
    /// account's token and remove it from the Keychain, unless one of `remaining`, the
    /// connections still saved, uses the same account).
    func forget(_ target: RemoteTarget, remaining: [RemoteTarget]) async
    /// Opens a connection. The provider's location identifies it (same server and user: same
    /// location); `start` is the folder to show first.
    func connect(_ target: RemoteTarget, prompts: any RemotePrompts) async throws
        -> (provider: any FileSystemProvider, start: VFSPath)
}

extension RemoteConnector {
    public func knownHosts() -> [String] { [] }
    public var logins: [RemoteLogin] { [.password] }
    public var automaticLoginTitle: String { "Automatic" }
    public var hostPlaceholder: String { "Name or address" }
    public var userPlaceholder: String { NSUserName() }
    public var options: [RemoteOption] { [] }
    public var usesServerAddress: Bool { true }
    public func isUnencrypted(_ target: RemoteTarget) -> Bool { false }
    public var loginNote: String? { nil }
    public var pathPlaceholder: String? { nil }
    public var schemeAliases: [String] { [] }
    public func forget(_ target: RemoteTarget, remaining: [RemoteTarget]) async {}
}

/// A provider that holds a connection. Disconnect closes it.
public protocol ConnectedProvider: FileSystemProvider {
    /// "erion@example.com", for menus and the path bar.
    var connectionTitle: String { get }
    /// The folder the server starts in (the user's home there).
    var homeDirectory: VFSPath { get }
    /// What a saved connection should hold after this connection was made, when that changed
    /// (Dropbox: the account that signed in). nil: keep it as it is.
    var signedInTarget: RemoteTarget? { get }
    /// The name shown for `location.instance` when the instance is not meant to be read (an
    /// account service's email, while the instance is the account's ID). nil: the instance.
    var locationName: String? { get }
    /// Added to `locationName` when another open connection of the service has the same name
    /// ("erion@example.com (Acme)"): the account's name or workspace.
    var locationDetail: String? { get }
    func disconnect() async
}

extension ConnectedProvider {
    public var signedInTarget: RemoteTarget? { nil }
    public var locationName: String? { nil }
    public var locationDetail: String? { nil }
}

extension ProviderRegistry {
    public func register(connector: any RemoteConnector) {
        connectors.withLock { list in
            list.removeAll { $0.service == connector.service }
            list.append(connector)
        }
    }

    public var remoteConnectors: [any RemoteConnector] { connectors.withLock { $0 } }

    public func connector(for service: ProviderID) -> (any RemoteConnector)? {
        connectors.withLock { list in list.first { $0.service == service } }
    }

    /// Connects (or reuses an open connection to the same location) and returns the start folder.
    public func connect(_ target: RemoteTarget, prompts: any RemotePrompts) async throws -> VFSPath {
        guard let connector = connector(for: target.service) else {
            throw VFSError.unsupported("connecting with \(target.service)")
        }
        let (provider, start) = try await connector.connect(target, prompts: prompts)
        if let open = try? self.provider(for: provider.location), open is any ConnectedProvider {
            // Already connected: keep the open connection, drop the new one.
            if let fresh = provider as? any ConnectedProvider { await fresh.disconnect() }
            return VFSPath(location: open.location, path: start.path)
        }
        register(provider)
        updateLocationNames(service: provider.location.provider)
        return start
    }

    /// Names the open connections of `service` in `LocationNames`: their `locationName`; where
    /// two share it, with `locationDetail` added, or the instance when that is shared too.
    func updateLocationNames(service: ProviderID) {
        let open = openConnections.filter { $0.location.provider == service && $0.location.container == nil }
        let named = open.compactMap { c in c.locationName.map { (connection: c, name: $0) } }
        let byName = Dictionary(grouping: named) { $0.name.lowercased() }
        for group in byName.values {
            let details = Dictionary(grouping: group) { $0.connection.locationDetail?.lowercased() ?? "" }
            for (connection, name) in group {
                let detail = connection.locationDetail ?? ""
                let shown = group.count == 1 ? name
                    : !detail.isEmpty && details[detail.lowercased()]?.count == 1 ? "\(name) (\(detail))"
                    : "\(name) (\(connection.location.instance))"
                LocationNames.set(shown, for: connection.location)
            }
        }
    }

    /// The open connections, in no particular order.
    public var openConnections: [any ConnectedProvider] {
        allProviders().compactMap { $0 as? any ConnectedProvider }
    }

    /// Closes a connection and every container opened inside it.
    public func disconnect(_ location: ProviderLocation) async {
        let provider = try? provider(for: location)
        _ = removeProviders { candidate in
            var current: ProviderLocation? = candidate
            while let c = current {
                if c == location { return true }
                current = c.container?.location
            }
            return false
        }
        if let connected = provider as? any ConnectedProvider {
            LocationNames.set(nil, for: location)
            updateLocationNames(service: location.provider)
            await connected.disconnect()
        }
    }
}
