import BasilCore
import BasilOperations
import Foundation

extension OperationKind {
    public static let gitStash: OperationKind = "gitstash"
    public static let gitApplyStash: OperationKind = "gitapplystash"
    public static let gitRevert: OperationKind = "gitrevert"
    public static let gitCherryPick: OperationKind = "gitcherrypick"
    public static let gitResolve: OperationKind = "gitresolve"
    public static let gitContinue: OperationKind = "gitcontinue"
    public static let gitAbort: OperationKind = "gitabort"
}

/// Everything else that changes the working tree's files, so it goes through the queue:
/// stashing, revert, cherry-pick, checking out a tag, and getting out of conflicts.
public struct GitTreeOperation: QueueOperation {
    public enum Action: Sendable, Equatable {
        case stash(message: String, untracked: Bool)
        case applyStash(GitStash)
        /// Applies, and drops the stash when that worked without conflicts.
        case popStash(GitStash)
        case revert(GitCommit)
        case cherryPick(GitCommit)
        /// Leaves HEAD detached at the tag.
        case checkoutTag(String)
        /// Takes one side of the conflicts in the files and marks them resolved.
        case resolve([String], GitSide)
        case continueUnfinished(GitUnfinished)
        case abort(GitUnfinished)
    }

    public let action: Action
    public let root: String
    let git: GitService

    public init(_ action: Action, root: String, git: GitService) {
        self.action = action
        self.root = root
        self.git = git
    }

    public var kind: OperationKind {
        switch action {
        case .stash: .gitStash
        case .applyStash, .popStash: .gitApplyStash
        case .revert: .gitRevert
        case .cherryPick: .gitCherryPick
        case .checkoutTag: .gitCheckout
        case .resolve: .gitResolve
        case .continueUnfinished: .gitContinue
        case .abort: .gitAbort
        }
    }

    public var title: String {
        switch action {
        case .stash: "Stash changes of \((root as NSString).lastPathComponent)"
        case .applyStash(let stash): "Apply stash \(stash.title)"
        case .popStash(let stash): "Pop stash \(stash.title)"
        case .revert(let commit): "Revert \(commit.shortHash)"
        case .cherryPick(let commit): "Cherry-pick \(commit.shortHash)"
        case .checkoutTag(let tag): "Check out \(tag)"
        case .resolve(let paths, let side):
            "Use \(side == .ours ? "ours" : "theirs") for \(paths.count == 1 ? (paths[0] as NSString).lastPathComponent : "\(paths.count) files")"
        case .continueUnfinished(let state): "Continue \(state.name)"
        case .abort(let state): "Abort \(state.name)"
        }
    }

    public func run(_ context: OperationContext) async throws {
        try await context.checkpoint()
        context.progress(nil, title)
        switch action {
        case .stash(let message, let untracked):
            let before = try await git.stashes(root: root).first?.hash
            var arguments = ["stash", "push"]
            if untracked { arguments.append("--include-untracked") }
            if !message.isEmpty { arguments.append("--message=" + message) }
            try await git(arguments, context)
            // With nothing to stash git only says so and ends well.
            guard try await git.stashes(root: root).first?.hash != before else { throw GitError("There are no changes to stash.") }
        case .applyStash(let stash):
            try await git(["stash", "apply", try await git.reference(of: stash, root: root)], context)
        case .popStash(let stash):
            try await git(["stash", "pop", try await git.reference(of: stash, root: root)], context)
        case .revert(let commit):
            try await commitChange(["revert", "--no-edit"], commit, .revert, context)
        case .cherryPick(let commit):
            try await commitChange(["cherry-pick"], commit, .cherryPick, context)
        case .checkoutTag(let tag):
            try await git(["switch", "--detach", "refs/tags/" + tag], context)
        case .resolve(let paths, let side):
            try await resolve(paths, side, context)
        case .continueUnfinished(let state):
            try await check(state)
            // Nothing left of a commit once the conflicts were resolved: git would stop again
            // ("the previous cherry-pick is now empty"), so that commit is left out.
            if state == .cherryPick || state == .revert,
               try await git.conflictStages(root: root).isEmpty,
               try await git.output(["diff", "--cached", "--quiet", "HEAD", "--"], in: root).succeeded {
                context.log("Nothing is left to commit, so the \(state.name) is left out")
                try await git([state.rawValue, "--skip"], context)
            } else {
                try await git([state.rawValue, "--continue"], context)
            }
        case .abort(let state):
            try await check(state)
            try await git([state.rawValue, "--abort"], context)
        }
        context.progress(1, "Done")
    }

    /// Runs git with its messages in the item's log.
    private func git(_ arguments: [String], _ context: OperationContext) async throws {
        let output = try await git.output(arguments, in: root)
        for line in (output.text + output.stderr).split(whereSeparator: \.isNewline)
        where !line.trimmingCharacters(in: .whitespaces).isEmpty && !line.hasPrefix("hint: ") {
            context.log(String(line))
        }
        guard output.succeeded else { throw await git.failure(output, root: root) }
    }

    /// The queue may run this long after it was asked for: the state must still be the same.
    private func check(_ state: GitUnfinished) async throws {
        guard await git.unfinished(root: root) == state else { throw GitError("There is no \(state.name) in progress any more.") }
    }

    /// Revert and cherry-pick. A merge commit is taken against its first parent. A run that
    /// failed without conflicts (nothing to change, a hook) leaves nothing half done.
    private func commitChange(_ arguments: [String], _ commit: GitCommit, _ state: GitUnfinished,
                              _ context: OperationContext) async throws {
        if let unfinished = await git.unfinished(root: root) {
            throw GitError("A \(unfinished.name) is in progress. Continue or abort it in the Commit window first.")
        }
        do {
            try await git(arguments + (commit.parents.count > 1 ? ["-m", "1"] : []) + [commit.hash], context)
        } catch {
            if await git.unfinished(root: root) == state, (try? await git.conflictStages(root: root).isEmpty) == true {
                let empty = (try? await git.output(["diff", "--cached", "--quiet", "HEAD", "--"], in: root))?.succeeded == true
                _ = try? await git.output([state.rawValue, "--abort"], in: root)
                if empty { throw GitError("The current branch already has these changes.") }
            }
            throw error
        }
    }

    private func resolve(_ paths: [String], _ side: GitSide, _ context: OperationContext) async throws {
        let stages = try await git.conflictStages(root: root)
        for (index, path) in paths.enumerated() {
            try await context.checkpoint()
            guard let versions = stages[path] else {
                context.log("No conflict any more: \(path)")
                continue
            }
            if versions.contains(side.stage) {
                try await git(["checkout", side == .ours ? "--ours" : "--theirs", "--"] + GitService.pathspecs([path]), context)
                try await git.stage([path], root: root)
                context.log("Resolved \(path)")
            } else {
                // That side deleted the file.
                try await git(["rm", "-f", "-q", "--"] + GitService.pathspecs([path]), context)
                context.log("Deleted \(path), as on the chosen side")
            }
            context.items(done: index + 1, total: paths.count)
        }
    }
}
