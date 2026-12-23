import BasilCore
import BasilOperations
import Foundation
import Synchronization

extension OperationKind {
    public static let gitClone: OperationKind = "gitclone"
    public static let gitIgnore: OperationKind = "gitignore"
}

/// Making repositories: init, clone and .gitignore.
extension GitService {
    /// The first branch's name for a new repository: git's init.defaultBranch, else "main".
    public func defaultBranch(in directory: String) async -> String {
        guard let output = try? await output(["config", "--get", "init.defaultBranch"], in: directory), output.succeeded else { return "main" }
        let name = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "main" : name
    }

    /// `git init` in an existing folder. It only makes the .git folder, so it runs at once.
    public func initialize(_ directory: String, branch: String) async throws {
        try await run(["init", "-q", "--initial-branch=" + branch], in: directory)
    }

    /// Those of `paths` (relative to the root) that git tracks, or that hold tracked files.
    public func tracked(_ paths: [String], root: String) async throws -> [String] {
        guard !paths.isEmpty else { return [] }
        let data = try await run(["ls-files", "-z", "--"] + Self.pathspecs(paths), in: root)
        let files = String(decoding: data, as: UTF8.self).split(separator: "\0").map(String.init)
        return paths.filter { path in
            // git keeps composed names; the file system may hand out decomposed ones (== treats them alike).
            files.contains { $0 == path || $0.hasPrefix(path + "/") }
        }
    }

    /// The tracked files a .gitignore pattern matches. None for one that stops ignoring ("!...").
    public func tracked(matching pattern: String, root: String) async throws -> [String] {
        guard !pattern.hasPrefix("!") else { return [] }
        let data = try await run(["ls-files", "-z", "--cached", "--ignored", "--exclude=" + pattern], in: root)
        return String(decoding: data, as: UTF8.self).split(separator: "\0").map(String.init)
    }

    func isIgnored(_ path: String, root: String) async throws -> Bool {
        let output = try await output(["check-ignore", "-q", "--no-index", "--", "./" + path], in: root)
        guard output.status <= 1 else { throw GitError(output.message) }
        return output.succeeded
    }
}

/// Clones a repository into a new folder (`parent`/`name`), as a queue item. Cancelling stops
/// git, which removes what it had made.
public struct GitCloneOperation: QueueOperation {
    public let url: String
    public let parent: String
    public let name: String
    let git: GitService
    let login: (any GitLogin)?

    public init(url: String, parent: String, name: String, git: GitService, login: (any GitLogin)?) {
        self.url = url
        self.parent = parent
        self.name = name
        self.git = git
        self.login = login
    }

    public var kind: OperationKind { .gitClone }
    public var title: String { "Clone \(name)" }

    public func run(_ context: OperationContext) async throws {
        try await context.checkpoint()
        if let problem = GitURL.problem(url) { throw GitError(problem) }
        context.progress(nil, "Connecting")
        context.log("Cloning \(url)")
        let target = (parent as NSString).appendingPathComponent(name)
        let git = git, login = login, url = url, parent = parent
        let progress = CloneProgress()
        let output = try await context.untilCancelled {
            try await git.outputWithLogin(["clone", "--progress", "--", url, target], in: parent, login: login) { data in
                if let state = progress.add(data) { context.progress(state.fraction, state.detail) }
            }
        }
        for line in output.stderr.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let last = line.split(separator: "\r").last.map(String.init) ?? ""
            if !last.trimmingCharacters(in: .whitespaces).isEmpty { context.log(last) }
        }
        guard output.succeeded else { throw GitError(output.message) }
        context.progress(1, "Done")
    }
}

/// git's progress lines ("Receiving objects:  45% (450/1000), 1.2 MiB | 2 MiB/s") as one
/// fraction: receiving is most of a clone, then resolving deltas, then writing the files.
final class CloneProgress: Sendable {
    private let rest = Mutex("")

    func add(_ data: Data) -> (fraction: Double?, detail: String)? {
        let line: String? = rest.withLock { rest in
            rest += String(decoding: data, as: UTF8.self)
            var lines = rest.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\r" || $0 == "\n" || $0 == "\r\n" })
            rest = String(lines.removeLast())
            return lines.last { !$0.isEmpty }.map(String.init)
        }
        return line.flatMap(Self.parse)
    }

    static func parse(_ line: String) -> (fraction: Double?, detail: String)? {
        let phases: [(String, String, Double, Double)] = [
            ("Receiving objects:", "Receiving", 0, 0.8), ("Resolving deltas:", "Resolving changes", 0.8, 0.1),
            ("Updating files:", "Writing files", 0.9, 0.1),
        ]
        for (prefix, name, start, share) in phases where line.hasPrefix(prefix) {
            let words = line.dropFirst(prefix.count).split(separator: " ")
            guard let percent = words.first, percent.hasSuffix("%"), let value = Double(percent.dropLast()) else { return nil }
            // Never 1: that is said when git has ended.
            return (min(0.99, start + share * value / 100), "\(name), \(Int(value)) percent")
        }
        return line.hasPrefix("remote: ") ? (nil, "The server is preparing the files") : nil
    }
}

/// Adds items to the .gitignore at the repository's top, as a queue item. Each gets a pattern
/// for exactly that item ("/build/", "/notes \[1\].txt"); items ignored already are left out.
public struct GitIgnoreOperation: QueueOperation {
    public struct Item: Sendable, Equatable {
        /// Relative to the repository's top.
        public var path: String
        public var isFolder: Bool
        public init(path: String, isFolder: Bool) {
            self.path = path
            self.isFolder = isFolder
        }
    }

    public let items: [Item]
    /// A line to add as it is, instead of items.
    public let pattern: String?
    public let root: String
    let git: GitService

    public init(_ items: [Item], root: String, git: GitService) {
        self.items = items
        self.pattern = nil
        self.root = root
        self.git = git
    }

    public init(pattern: String, root: String, git: GitService) {
        self.items = []
        self.pattern = pattern
        self.root = root
        self.git = git
    }

    /// Why a typed pattern would do nothing; nil when it can be added.
    public static func problem(_ pattern: String) -> String? {
        if pattern.isEmpty { return "Type a pattern, such as *.log." }
        if pattern.contains(where: \.isNewline) { return "Type one pattern on one line." }
        if pattern.hasPrefix("#") { return "Git reads a line that starts with # as a comment. For a name that starts with it, type \\# instead." }
        if pattern.allSatisfy({ $0 == "!" || $0 == "/" }) { return "\(pattern) matches nothing." }
        return nil
    }

    /// Whether the line is in the file and no later "!" line may undo it.
    static func contains(_ pattern: String, in data: Data) -> Bool {
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        guard let index = lines.lastIndex(of: pattern) else { return false }
        return !lines[(index + 1)...].contains { $0.hasPrefix("!") || pattern.hasPrefix("!") }
    }

    public var kind: OperationKind { .gitIgnore }
    public var title: String {
        "Add \(pattern ?? (items.count == 1 ? (items[0].path as NSString).lastPathComponent : "\(items.count) items")) to .gitignore"
    }

    static func pattern(for item: Item) -> String {
        var text = "/"
        for character in item.path.precomposedStringWithCanonicalMapping {
            if #"\*?["#.contains(character) { text.append("\\") }
            text.append(character)
        }
        if item.isFolder { return text + "/" }
        // git drops an unquoted space at the end.
        if text.hasSuffix(" ") { text.insert("\\", at: text.index(before: text.endIndex)) }
        return text
    }

    public func run(_ context: OperationContext) async throws {
        try await context.checkpoint()
        var added: [String] = []
        for item in items {
            guard !item.path.contains(where: \.isNewline) else {
                throw GitError("A name with a line break can't be written in .gitignore.")
            }
            if try await git.isIgnored(item.path, root: root) {
                context.log("Ignored already: \(item.path)")
            } else {
                added.append(Self.pattern(for: item))
            }
        }
        let file = URL(fileURLWithPath: root).appendingPathComponent(".gitignore")
        if let pattern {
            if let problem = Self.problem(pattern) { throw GitError(problem) }
            if let data = try? Data(contentsOf: file), Self.contains(pattern, in: data) {
                context.log("In .gitignore already: \(pattern)")
            } else {
                added.append(pattern)
            }
        }
        if !added.isEmpty {
            var data = Data()
            if (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
                throw GitError(".gitignore is a link, which git does not follow.")
            }
            // Read as bytes: whatever else is in the file stays exactly as it is.
            if FileManager.default.fileExists(atPath: file.path) { data = try Data(contentsOf: file) }
            let newline = data.range(of: Data("\r\n".utf8)) == nil ? "\n" : "\r\n"
            if let last = data.last, last != UInt8(ascii: "\n") { data.append(Data(newline.utf8)) }
            data.append(Data(added.map { $0 + newline }.joined().utf8))
            try data.write(to: file, options: .atomic)
            added.forEach { context.log("Added \($0)") }
        }
        let count = pattern == nil ? items.count : 1
        context.items(done: count, total: count)
        context.progress(1, added.isEmpty ? "Ignored already" : "Done")
    }
}
