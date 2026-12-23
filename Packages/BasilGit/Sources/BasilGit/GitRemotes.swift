import Foundation

/// A remote as the repository's own configuration has it.
public struct GitRemote: Sendable, Equatable, Identifiable {
    public var name: String
    public var url: String
    /// Set only when pushes go somewhere else.
    public var pushURL: String?
    public var id: String { name }

    public init(name: String, url: String, pushURL: String? = nil) {
        self.name = name
        self.url = url
        self.pushURL = pushURL
    }
}

/// Addresses of repositories: what git accepts after clone and remote add.
public enum GitURL {
    /// "https://github.com/user/repo.git" and "git@github.com:user/repo" -> "repo": the folder a
    /// clone makes. Empty when there is no name in it.
    public static func folderName(for url: String) -> String {
        var text = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scheme = text.range(of: "://") {
            // Only what follows the host is a name.
            guard let slash = text[scheme.upperBound...].firstIndex(of: "/") else { return "" }
            text = String(text[slash...])
        }
        while text.hasSuffix("/") { text.removeLast() }
        if text.hasSuffix("/.git") { text.removeLast(5) }
        if text.hasSuffix(".git") { text.removeLast(4) }
        let name = text.split(whereSeparator: { $0 == "/" || $0 == ":" }).last.map(String.init) ?? ""
        return name == "." || name == ".." || name == "~" ? "" : name
    }

    /// The repository address in a clipboard's text: one line that is clearly one (ssh, git,
    /// user@host:path, an address ending in .git, or a repository page of a known host).
    public static func fromClipboard(_ text: String?) -> String? {
        guard let line = text?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty, line.count < 2000,
              !line.contains(where: \.isWhitespace), !hasPassword(line) else { return nil }
        let lower = line.lowercased()
        if lower.hasPrefix("ssh://") || lower.hasPrefix("git://") { return line }
        if line.range(of: #"^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:[^/].*$"#, options: .regularExpression) != nil { return line }
        guard lower.hasPrefix("https://") || lower.hasPrefix("http://"), let url = URLComponents(string: line) else { return nil }
        if url.path.hasSuffix(".git") { return line }
        let hosts = ["github.com", "www.github.com", "gitlab.com", "bitbucket.org", "codeberg.org"]
        guard hosts.contains(url.host?.lowercased() ?? ""), url.query == nil, url.fragment == nil,
              url.path.split(separator: "/").count == 2 else { return nil }
        return line
    }

    /// "https://user:secret@host/...": git would get the password on its command line, where
    /// other processes can read it, and keep it in the repository's configuration.
    public static func hasPassword(_ url: String) -> Bool { passwordRange(url) != nil }

    /// The address without its password, for showing and speaking.
    public static func withoutPassword(_ url: String) -> String {
        guard let range = passwordRange(url) else { return url }
        return url.replacingCharacters(in: range, with: "")
    }

    /// ":secret" of the part before the host.
    private static func passwordRange(_ url: String) -> Range<String.Index>? {
        guard let scheme = url.range(of: "://") else { return nil }
        let authority = url[scheme.upperBound...].prefix { $0 != "/" }
        guard let at = authority.lastIndex(of: "@"), let colon = authority[..<at].firstIndex(of: ":") else { return nil }
        return colon..<at
    }

    /// Why `url` can't be used, or nil.
    public static func problem(_ url: String) -> String? {
        if url.isEmpty { return "Type the repository's URL." }
        if url.hasPrefix("-") { return "A URL can't start with a minus sign." }
        if hasPassword(url) { return "Leave the password out of the URL. Basil asks for it when it is needed." }
        return nil
    }
}

extension GitService {
    /// The names of the repository's remotes.
    public func remotes(root: String) async throws -> [String] {
        String(decoding: try await run(["remote"], in: root), as: UTF8.self).split(separator: "\n").map(String.init)
    }

    /// The remotes with their addresses as configured (without insteadOf rewriting).
    public func remoteDetails(root: String) async throws -> [GitRemote] {
        let names = try await remotes(root: root)
        // Status 1: no such setting.
        let output = try await output(["config", "-z", "--get-regexp", #"^remote\..*\.(url|pushurl)$"#], in: root)
        guard output.status <= 1 else { throw GitError(output.message) }
        var urls: [String: String] = [:], pushURLs: [String: String] = [:]
        for record in output.text.split(separator: "\0") {
            let parts = record.split(separator: "\n", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let key = parts[0].dropFirst("remote.".count)
            if key.hasSuffix(".pushurl") {
                let name = String(key.dropLast(".pushurl".count))
                if pushURLs[name] == nil { pushURLs[name] = parts[1] }
            } else {
                let name = String(key.dropLast(".url".count))
                if urls[name] == nil { urls[name] = parts[1] }
            }
        }
        return names.map { GitRemote(name: $0, url: urls[$0] ?? "", pushURL: pushURLs[$0]) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Adds a remote. This and the changes below only touch git's configuration (and the
    /// remote-tracking branches), so they run at once.
    public func addRemote(_ name: String, url: String, root: String) async throws {
        if let problem = GitURL.problem(url) { throw GitError(problem) }
        try await run(["remote", "add", "--", name, url], in: root)
    }

    public func setRemoteURL(_ name: String, url: String, root: String) async throws {
        if let problem = GitURL.problem(url) { throw GitError(problem) }
        try await run(["remote", "set-url", "--", name, url], in: root)
    }

    public func renameRemote(_ name: String, to newName: String, root: String) async throws {
        try await run(["remote", "rename", "--", name, newName], in: root)
    }

    public func removeRemote(_ name: String, root: String) async throws {
        try await run(["remote", "remove", "--", name], in: root)
    }

    /// Why `name` can't name a new remote, or nil.
    public static func remoteNameProblem(_ name: String, existing: [String]) -> String? {
        if name.isEmpty || name.contains(where: \.isWhitespace) || name.hasPrefix("-") {
            return "Type a remote name without spaces, such as origin."
        }
        return existing.contains(name) ? "A remote named \(name) exists already." : nil
    }
}
