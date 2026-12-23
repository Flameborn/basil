import Foundation

/// One entry of `git stash list`.
public struct GitStash: Sendable, Equatable, Identifiable {
    /// Its place in the list, 0 for the newest. It changes when others are added or dropped.
    public var index: Int
    public var hash: String
    /// The commit it was made on, then git's own commits for the index and untracked files.
    public var parents: [String]
    /// The branch it was made on; nil when HEAD was detached.
    public var branch: String?
    /// The message typed, or nil for git's default one.
    public var message: String?
    /// The commit it was made on, in words ("a1b2c3d first"), for a stash without a message.
    public var base: String
    public var date: Date
    public var id: String { hash }

    public var title: String { message ?? "Changes on top of \(base)" }
}

extension GitService {
    public func stashes(root: String) async throws -> [GitStash] {
        let output = try await output(["log", "-z", "-g", "--first-parent", "--format=%H%x1f%P%x1f%gs%x1f%ct", "refs/stash", "--"], in: root)
        guard output.succeeded else {
            // No stash yet: the ref does not exist.
            if let exists = try? await self.output(["show-ref", "--verify", "--quiet", "refs/stash"], in: root), !exists.succeeded { return [] }
            throw GitError(output.message)
        }
        return Self.parseStashes(output.text)
    }

    static func parseStashes(_ text: String) -> [GitStash] {
        text.split(separator: "\0").enumerated().compactMap { index, record in
            let f = record.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 4, let time = Double(f[f.count - 1]) else { return nil }
            var stash = GitStash(index: index, hash: f[0].trimmingCharacters(in: .whitespacesAndNewlines),
                                 parents: f[1].split(separator: " ").map(String.init), branch: nil, message: nil, base: "",
                                 date: Date(timeIntervalSince1970: time))
            // "WIP on main: a1b2c3d first" or "On main: my message"; "(no branch)" when detached.
            let subject = f[2]
            let automatic = subject.hasPrefix("WIP on ")
            if automatic || subject.hasPrefix("On "), let colon = subject.range(of: ": ") {
                let branch = subject[..<colon.lowerBound].dropFirst(automatic ? 7 : 3)
                stash.branch = branch == "(no branch)" ? nil : String(branch)
                let rest = String(subject[colon.upperBound...])
                if automatic { stash.base = rest } else { stash.message = rest }
            } else {
                stash.message = subject
            }
            return stash
        }
    }

    /// The stash's reference now ("stash@{1}"), after checking that it is still that stash:
    /// another one may have been added or dropped since the list was read.
    func reference(of stash: GitStash, root: String) async throws -> String {
        guard let now = try await stashes(root: root).first(where: { $0.hash == stash.hash }) else {
            throw GitError("This stash does not exist any more.")
        }
        return "stash@{\(now.index)}"
    }

    /// Deletes a stash (only git's database changes).
    public func dropStash(_ stash: GitStash, root: String) async throws {
        try await run(["stash", "drop", "-q", try await reference(of: stash, root: root)], in: root)
    }

    /// What a stash holds, file by file, untracked files last.
    public func diffs(of stash: GitStash, root: String) async throws -> [(file: GitCommitFile, diff: GitDiff)] {
        func commit(_ hash: String, _ parents: [String]) -> GitCommit {
            GitCommit(hash: hash, shortHash: String(hash.prefix(7)), parents: parents, author: "", email: "", date: stash.date,
                      subject: "", message: "")
        }
        var commits = [commit(stash.hash, Array(stash.parents.prefix(1)))]
        if stash.parents.count > 2 { commits.append(commit(stash.parents[2], [])) }
        var result: [(GitCommitFile, GitDiff)] = []
        for commit in commits {
            for file in try await files(of: commit, root: root) {
                result.append((file, try await diff(of: file, in: commit, root: root)))
            }
        }
        return result
    }
}
