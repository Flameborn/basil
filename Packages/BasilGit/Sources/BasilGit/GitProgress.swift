import Foundation

/// Something git started and has not finished, usually because of conflicts.
public enum GitUnfinished: String, Sendable {
    case merge, revert
    case cherryPick = "cherry-pick"
    case rebase

    /// "merge in progress", "Continue Merge".
    public var name: String { rawValue }
    public var title: String {
        switch self {
        case .merge: "Merge"
        case .revert: "Revert"
        case .cherryPick: "Cherry-Pick"
        case .rebase: "Rebase"
        }
    }

    /// What git calls "ours" and "theirs", in words: a rebase has them the other way round.
    public static func sides(_ state: GitUnfinished?) -> (ours: String, theirs: String) {
        switch state {
        case .merge: ("the current branch's version", "the version of the branch being merged")
        case .cherryPick: ("the current branch's version", "the version of the commit being cherry-picked")
        case .revert: ("the current branch's version", "the version from before the reverted commit")
        case .rebase: ("the version of the branch you are rebasing onto", "the version of your own commit")
        case nil: ("the last commit's version", "the version of the changes being applied")
        }
    }
}

/// Which side of a conflict to take.
public enum GitSide: Sendable, Equatable {
    case ours, theirs
    /// Index stage: 1 is the common ancestor.
    var stage: Int { self == .ours ? 2 : 3 }
}

extension GitService {
    /// What is unfinished in the repository, from the files git leaves in its folder.
    public func unfinished(root: String) async -> GitUnfinished? {
        guard let output = try? await output(["rev-parse", "--absolute-git-dir"], in: root), output.succeeded else { return nil }
        let folder = output.text.trimmingCharacters(in: .newlines)
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder + "/" + name) }
        // First: a stopped rebase has a CHERRY_PICK_HEAD too. "applying" is git am, not a rebase.
        if exists("rebase-merge") || (exists("rebase-apply") && !exists("rebase-apply/applying")) { return .rebase }
        if exists("MERGE_HEAD") { return .merge }
        if exists("CHERRY_PICK_HEAD") { return .cherryPick }
        if exists("REVERT_HEAD") { return .revert }
        return nil
    }

    /// The paths with conflicts, and which versions each has (2 ours, 3 theirs; a side that
    /// deleted the file has none).
    func conflictStages(root: String) async throws -> [String: Set<Int>] {
        var stages: [String: Set<Int>] = [:]
        // <mode> <hash> <stage> TAB <path>
        for record in String(decoding: try await run(["ls-files", "-u", "-z"], in: root), as: UTF8.self).split(separator: "\0") {
            let parts = record.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2, let stage = parts[0].split(separator: " ").last.flatMap({ Int($0) }) else { continue }
            stages[String(parts[1]), default: []].insert(stage)
        }
        return stages
    }

    /// The error for a failed git run: conflicts are told in words with where to resolve them,
    /// anything else is git's own message.
    func failure(_ output: GitProcess.Output, root: String) async -> GitError {
        guard (output.text + output.stderr).contains("CONFLICT"),
              let count = try? await conflictStages(root: root).count, count > 0 else { return GitError(output.message) }
        return GitError("Conflicts in \(count) file\(count == 1 ? "" : "s"). Resolve them in the Commit window.")
    }

    /// Whether a file still has the lines git marks a conflict with.
    public static func hasConflictMarkers(_ path: String, root: String) -> Bool {
        let file = (root as NSString).appendingPathComponent(path)
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file), options: .mappedIfSafe) else { return false }
        let start = Data("<<<<<<< ".utf8), end = Data(">>>>>>> ".utf8)
        func hasLine(_ marker: Data) -> Bool {
            data.starts(with: marker) || data.range(of: Data("\n".utf8) + marker) != nil
        }
        return hasLine(start) && hasLine(end)
    }
}
