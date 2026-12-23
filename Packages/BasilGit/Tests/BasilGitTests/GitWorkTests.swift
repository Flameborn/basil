import Foundation
import Testing
@testable import BasilGit
import BasilOperations
import BasilVFS

extension TestRepository {
    func commit(_ files: [String: String], _ message: String) async throws {
        for (name, text) in files { try write(name, text) }
        try await run("add", "-A")
        try await run("commit", "-q", "-m", message)
    }

    func text(_ name: String) -> String? {
        try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
    }

    func head() async throws -> GitCommit { try #require(try await git.log(root: path, limit: 1).first) }
}

@MainActor
func finish(_ operation: any QueueOperation) async throws -> QueueItem {
    let queue = FileOperationQueue()
    let item = queue.add(operation)
    while !item.state.isDone { try await Task.sleep(for: .milliseconds(20)) }
    return item
}

@MainActor
func failureReason(_ item: QueueItem) -> String {
    if case .failed(let reason) = item.state { return reason }
    return "not failed: \(item.state) \(item.log)"
}

func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("basil-git-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@MainActor
@Suite struct GitSetupTests {
    @Test func initMakesARepositoryWithTheBranch() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let git = GitService(executable: try #require(GitService.findExecutable()))
        #expect(await git.repositoryRoot(of: folder.path) == nil)
        #expect(!(await git.defaultBranch(in: folder.path)).isEmpty)
        #expect(await git.isValidBranchName("trunk", root: folder.path))
        try await git.initialize(folder.path, branch: "trunk")
        #expect(await git.currentBranch(root: folder.path) == "trunk")
        #expect(try await git.status(root: folder.path).branch.commit == nil)
    }

    @Test func cloneMakesAFolderAndFailsOnAnExistingOne() async throws {
        let repo = try await TestRepository()
        try await repo.commit(["a.txt": "a"], "first")
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        func clone(_ url: String, _ name: String) async throws -> QueueItem {
            try await finish(GitCloneOperation(url: url, parent: folder.path, name: name, git: repo.git, login: nil))
        }
        let item = try await clone(repo.path, "copy")
        #expect(item.state == .finished, "\(item.log)")
        #expect(FileManager.default.fileExists(atPath: folder.path + "/copy/a.txt"))
        #expect(failureReason(try await clone(repo.path, "copy")).contains("already exists"))
        _ = failureReason(try await clone(repo.path + "-missing", "none"))
        #expect(!FileManager.default.fileExists(atPath: folder.path + "/none"))
        #expect(failureReason(try await clone("https://a:b@example.invalid/x.git", "x")).contains("password"))
    }

    /// Cancelling the queue item stops git itself, and git removes what it had made.
    @Test func cancelledCloneStopsGit() async throws {
        let repo = try await TestRepository()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // A server that takes the connection and never answers.
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let port: UInt16 = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(listener, $0, length)
                _ = listen(listener, 4)
                _ = getsockname(listener, $0, &length)
            }
            return UInt16(bigEndian: pointer.pointee.sin_port)
        }
        let queue = FileOperationQueue()
        let item = queue.add(GitCloneOperation(url: "git://127.0.0.1:\(port)/x.git", parent: folder.path, name: "x", git: repo.git, login: nil))
        try await Task.sleep(for: .milliseconds(500))
        #expect(!item.state.isDone, "\(item.log)")
        queue.cancel(item.id)
        let start = ContinuousClock.now
        while !item.state.isDone, ContinuousClock.now - start < .seconds(10) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(item.state == .cancelled, "\(item.state)")
        #expect(!FileManager.default.fileExists(atPath: folder.path + "/x"))
    }

    @Test func cloneProgressLines() {
        #expect(CloneProgress.parse("Receiving objects:  50% (1/2), 1.00 MiB | 2 MiB/s")?.fraction == 0.4)
        #expect(CloneProgress.parse("Receiving objects:  50% (1/2)")?.detail == "Receiving, 50 percent")
        #expect(CloneProgress.parse("Resolving deltas: 100% (5/5), done.")?.fraction == 0.9)
        #expect(CloneProgress.parse("Cloning into 'x'...") == nil)
        let progress = CloneProgress()
        #expect(progress.add(Data("Receiving obj".utf8)) == nil)
        #expect(progress.add(Data("ects:  25% (1/4)\rReceiving".utf8))?.fraction == 0.2)
    }

    @Test func urls() {
        #expect(GitURL.folderName(for: "https://github.com/user/repo.git") == "repo")
        #expect(GitURL.folderName(for: "git@github.com:user/repo") == "repo")
        #expect(GitURL.folderName(for: "host:repo.git/") == "repo")
        #expect(GitURL.folderName(for: "/a/project/.git") == "project")
        #expect(GitURL.folderName(for: "https://github.com") == "")
        #expect(GitURL.fromClipboard("  git@github.com:user/repo.git\n") == "git@github.com:user/repo.git")
        #expect(GitURL.fromClipboard("https://github.com/user/repo") != nil)
        #expect(GitURL.fromClipboard("https://example.org/x/y.git") != nil)
        #expect(GitURL.fromClipboard("https://github.com/user/repo/issues") == nil)
        #expect(GitURL.fromClipboard("https://example.org/page") == nil)
        #expect(GitURL.fromClipboard("me@example.org") == nil)
        #expect(GitURL.fromClipboard("some text") == nil)
        #expect(GitURL.withoutPassword("https://me:secret@example.org/x.git") == "https://me@example.org/x.git")
        #expect(GitURL.withoutPassword("https://example.org:8443/a@b") == "https://example.org:8443/a@b")
        #expect(GitURL.problem("https://me:secret@example.org/x.git") != nil)
        #expect(GitURL.problem("https://example.org:8443/x.git") == nil)
    }

    @Test func ignoreWritesExactPatterns() async throws {
        let repo = try await TestRepository()
        let names = ["a [1]*.txt", "plain.txt", "end ", "sub/#x.txt", "!bang", "cafe\u{301}.txt"]
        for name in names { try repo.write(name, "x") }
        try repo.write("a 1.txt", "stays")
        try repo.write("build/out.o", "x")
        try repo.write("old.log", "x")
        // Windows line ends and no line break at the end.
        try repo.write(".gitignore", "*.log\r\n*.tmp")
        let items = names.map { GitIgnoreOperation.Item(path: $0, isFolder: false) }
            + [.init(path: "build", isFolder: true), .init(path: "old.log", isFolder: false)]
        let item = try await finish(GitIgnoreOperation(items, root: repo.path, git: repo.git))
        #expect(item.state == .finished, "\(item.log)")
        let text = try #require(repo.text(".gitignore"))
        #expect(text.hasPrefix("*.log\r\n*.tmp\r\n/a \\[1]\\*.txt\r\n/plain.txt\r\n"))
        #expect(text.hasSuffix("/build/\r\n"))
        let status = try await repo.git.status(root: repo.path, untrackedFiles: true)
        #expect(status.entries.filter { $0.change == .untracked }.map(\.path) == [".gitignore", "a 1.txt"], "\(status.entries)")
        // A second time nothing is added.
        _ = try await finish(GitIgnoreOperation(items, root: repo.path, git: repo.git))
        #expect(repo.text(".gitignore") == text)
    }

    @Test func ignoreAddsAPatternAsTyped() async throws {
        let repo = try await TestRepository()
        try await repo.commit(["sub/kept.log": "k", "a.txt": "a"], "first")
        try repo.write("new.log", "x")
        try repo.write("sub/new.log", "x")
        #expect(try await repo.git.tracked(matching: "*.log", root: repo.path) == ["sub/kept.log"])
        #expect(try await repo.git.tracked(matching: "/*.log", root: repo.path).isEmpty)
        #expect(try await repo.git.tracked(matching: "!*.log", root: repo.path).isEmpty)
        for _ in 1...2 {
            let item = try await finish(GitIgnoreOperation(pattern: "*.log", root: repo.path, git: repo.git))
            #expect(item.state == .finished, "\(item.log)")
            #expect(repo.text(".gitignore") == "*.log\n")
        }
        let status = try await repo.git.status(root: repo.path, untrackedFiles: true)
        #expect(status.entries.filter { $0.change == .untracked }.map(\.path) == [".gitignore"])
        // After a line that stops ignoring, the pattern has a meaning again.
        _ = try await finish(GitIgnoreOperation(pattern: "!new.log", root: repo.path, git: repo.git))
        _ = try await finish(GitIgnoreOperation(pattern: "*.log", root: repo.path, git: repo.git))
        #expect(repo.text(".gitignore") == "*.log\n!new.log\n*.log\n")
        for bad in ["", "# note", "/", "!", "a\nb"] { #expect(GitIgnoreOperation.problem(bad) != nil) }
        #expect(GitIgnoreOperation.problem("!/build/") == nil)
    }

    @Test func trackedItems() async throws {
        let repo = try await TestRepository()
        try await repo.commit(["a.txt": "a", "dir/b.txt": "b"], "first")
        try repo.write("new.txt", "n")
        #expect(try await repo.git.tracked(["a.txt", "dir", "new.txt"], root: repo.path) == ["a.txt", "dir"])
    }

    @Test func remotesAddChangeRenameRemove() async throws {
        let repo = try await TestRepository()
        #expect(try await repo.git.remoteDetails(root: repo.path).isEmpty)
        try await repo.git.addRemote("origin", url: "https://example.invalid/a.git", root: repo.path)
        try await repo.git.addRemote("back.up", url: "/tmp/b.git", root: repo.path)
        try await repo.run("remote", "set-url", "--push", "origin", "/tmp/push.git")
        try await repo.git.setRemoteURL("back.up", url: "/tmp/c.git", root: repo.path)
        try await repo.git.renameRemote("back.up", to: "backup", root: repo.path)
        #expect(try await repo.git.remoteDetails(root: repo.path) == [
            GitRemote(name: "backup", url: "/tmp/c.git"),
            GitRemote(name: "origin", url: "https://example.invalid/a.git", pushURL: "/tmp/push.git"),
        ])
        try await repo.git.removeRemote("origin", root: repo.path)
        #expect(try await repo.git.remotes(root: repo.path) == ["backup"])
        await #expect(throws: GitError.self) {
            try await repo.git.addRemote("x", url: "https://a:b@example.invalid/a.git", root: repo.path)
        }
    }
}

@MainActor
@Suite struct GitTreeOperationTests {
    func run(_ action: GitTreeOperation.Action, _ repo: TestRepository) async throws -> QueueItem {
        try await finish(GitTreeOperation(action, root: repo.path, git: repo.git))
    }

    @Test func stashApplyPopDrop() async throws {
        let repo = try await TestRepository()
        try await repo.commit(["a.txt": "one\n"], "first")
        #expect(try await repo.git.stashes(root: repo.path).isEmpty)
        #expect(failureReason(try await run(.stash(message: "", untracked: true), repo)) == "There are no changes to stash.")

        try repo.write("a.txt", "two\n")
        try repo.write("new.txt", "new\n")
        #expect(try await run(.stash(message: "-my: work", untracked: true), repo).state == .finished)
        #expect(repo.text("a.txt") == "one\n" && repo.text("new.txt") == nil)
        try repo.write("a.txt", "three\n")
        #expect(try await run(.stash(message: "", untracked: false), repo).state == .finished)

        let stashes = try await repo.git.stashes(root: repo.path)
        #expect(stashes.map(\.index) == [0, 1])
        #expect(stashes.map(\.branch) == ["main", "main"])
        #expect(stashes[1].title == "-my: work")
        #expect(stashes[0].title.hasPrefix("Changes on top of ") && stashes[0].title.hasSuffix(" first"))
        let diffs = try await repo.git.diffs(of: stashes[1], root: repo.path)
        #expect(diffs.map(\.file.path) == ["a.txt", "new.txt"])
        #expect(diffs[1].diff.lines.contains { $0.kind == .added && $0.text == "new" })

        // The older one by its hash, though its number changes when the newer one goes.
        try await repo.git.dropStash(stashes[0], root: repo.path)
        #expect(try await run(.applyStash(stashes[1]), repo).state == .finished)
        #expect(repo.text("a.txt") == "two\n" && repo.text("new.txt") == "new\n")
        #expect(try await repo.git.stashes(root: repo.path).count == 1)
        #expect(failureReason(try await run(.popStash(stashes[0]), repo)) == "This stash does not exist any more.")

        try await repo.run("reset", "-q", "--hard")
        try await repo.run("clean", "-fdq")
        #expect(try await run(.popStash(stashes[1]), repo).state == .finished)
        #expect(try await repo.git.stashes(root: repo.path).isEmpty)
    }

    @Test func stashConflictKeepsTheStash() async throws {
        let repo = try await TestRepository()
        try await repo.commit(["a.txt": "one\n"], "first")
        try repo.write("a.txt", "stashed\n")
        _ = try await run(.stash(message: "", untracked: false), repo)
        try await repo.commit(["a.txt": "committed\n"], "second")
        let stash = try #require(try await repo.git.stashes(root: repo.path).first)
        #expect(failureReason(try await run(.popStash(stash), repo)) == "Conflicts in 1 file. Resolve them in the Commit window.")
        #expect(try await repo.git.stashes(root: repo.path).count == 1)
        #expect(await repo.git.unfinished(root: repo.path) == nil)
        #expect(GitService.hasConflictMarkers("a.txt", root: repo.path))
        #expect(try await run(.resolve(["a.txt"], .theirs), repo).state == .finished)
        #expect(repo.text("a.txt") == "stashed\n")
    }

    @Test func tags() async throws {
        let repo = try await TestRepository()
        try await repo.commit(["a.txt": "1"], "first")
        try await repo.git.createTag("v1", message: "", root: repo.path)
        try await repo.commit(["a.txt": "2"], "second")
        try await repo.git.createTag("rel/2", message: "Second release\n\nbody", root: repo.path)
        let tags = try await repo.git.tags(root: repo.path)
        let plain = try #require(tags.first { $0.name == "v1" }), annotated = try #require(tags.first { $0.name == "rel/2" })
        let head = try await repo.head()
        #expect(plain.message.isEmpty && plain.subject == "first")
        #expect(annotated.message == "Second release" && annotated.subject == "second" && annotated.commit == head.shortHash)
        #expect(await repo.git.isValidTagName("v1.0", root: repo.path))
        #expect(!(await repo.git.isValidTagName("a b", root: repo.path)))

        #expect(try await run(.checkoutTag("v1"), repo).state == .finished)
        #expect(await repo.git.currentBranch(root: repo.path) == nil && repo.text("a.txt") == "1")

        let origin = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: origin) }
        try await repo.run("init", "-q", "--bare", origin.path)
        try await repo.git.addRemote("origin", url: origin.path, root: repo.path)
        let push = try await finish(GitRemoteOperation(.pushTag("v1", remote: "origin"), root: repo.path, git: repo.git, login: nil))
        #expect(push.state == .finished, "\(push.log)")
        #expect(try await repo.run("ls-remote", "--tags", "origin").contains("refs/tags/v1"))
        let fetch = try await finish(GitRemoteOperation(.fetchRemote("origin"), root: repo.path, git: repo.git, login: nil))
        #expect(fetch.state == .finished, "\(fetch.log)")
        try await repo.git.deleteTag("v1", root: repo.path)
        #expect(try await repo.git.tags(root: repo.path).map(\.name) == ["rel/2"])
    }

    @Test func revertAndCherryPick() async throws {
        let repo = try await TestRepository()
        try await repo.commit(["a.txt": "one\n"], "first")
        try await repo.run("switch", "-q", "-c", "topic")
        try await repo.commit(["b.txt": "b\n"], "add b")
        let picked = try await repo.head()
        try await repo.run("switch", "-q", "main")
        #expect(try await repo.git.log(root: repo.path, revision: "refs/heads/topic").map(\.subject) == ["add b", "first"])
        #expect(try await !repo.git.currentBranchHas(picked.hash, root: repo.path))
        #expect(try await run(.cherryPick(picked), repo).state == .finished)
        #expect(repo.text("b.txt") == "b\n")
        // Again there is nothing to do, and nothing stays half done.
        #expect(failureReason(try await run(.cherryPick(picked), repo)) == "The current branch already has these changes.")
        #expect(await repo.git.unfinished(root: repo.path) == nil)

        #expect(try await run(.revert(try await repo.head()), repo).state == .finished)
        #expect(repo.text("b.txt") == nil)

        // A merge commit goes back to its first parent.
        try await repo.commit(["c.txt": "c"], "main work")
        try await repo.run("switch", "-q", "topic")
        try await repo.commit(["d.txt": "d"], "topic work")
        try await repo.run("switch", "-q", "main")
        try await repo.run("merge", "-q", "--no-edit", "topic")
        #expect(repo.text("d.txt") == "d")
        let merge = try await repo.head()
        #expect(merge.parents.count == 2)
        let item = try await run(.revert(merge), repo)
        #expect(item.state == .finished, "\(item.log)")
        #expect(repo.text("d.txt") == nil && repo.text("c.txt") == "c")

        try await repo.git.createBranch("here", at: picked.hash, root: repo.path)
        #expect(try await repo.run("rev-parse", "here").hasPrefix(picked.hash))
    }

    /// main and topic both change a.txt; topic changes gone.txt, which main deleted.
    func conflicted() async throws -> TestRepository {
        let repo = try await TestRepository()
        try await repo.commit(["a.txt": "base\n", "gone.txt": "base\n"], "first")
        try await repo.run("switch", "-q", "-c", "topic")
        try await repo.commit(["a.txt": "topic\n", "gone.txt": "topic\n"], "topic work")
        try await repo.run("switch", "-q", "main")
        try await repo.run("rm", "-q", "gone.txt")
        try await repo.commit(["a.txt": "main\n"], "main work")
        return repo
    }

    @Test func mergeConflictResolvedAndContinued() async throws {
        let repo = try await conflicted()
        let topic = try #require(try await repo.git.branches(root: repo.path).first { $0.name == "topic" })
        let merge = try await finish(GitBranchOperation(.merge(topic, into: "main"), root: repo.path, git: repo.git))
        #expect(failureReason(merge) == "Conflicts in 2 files. Resolve them in the Commit window.")
        #expect(await repo.git.unfinished(root: repo.path) == .merge)
        #expect(GitService.hasConflictMarkers("a.txt", root: repo.path))
        let status = try await repo.git.status(root: repo.path)
        #expect(status.entries.filter { $0.change == .conflict }.map(\.path).sorted() == ["a.txt", "gone.txt"])
        #expect(failureReason(try await run(.revert(try await repo.head()), repo)).hasPrefix("A merge is in progress."))

        #expect(try await run(.resolve(["a.txt"], .theirs), repo).state == .finished)
        #expect(repo.text("a.txt") == "topic\n")
        // Not all resolved yet.
        if case .failed = try await run(.continueUnfinished(.merge), repo).state {} else { Issue.record("continued with a conflict") }
        // Our side deleted the file.
        #expect(try await run(.resolve(["gone.txt"], .ours), repo).state == .finished)
        #expect(repo.text("gone.txt") == nil)
        let done = try await run(.continueUnfinished(.merge), repo)
        #expect(done.state == .finished, "\(done.log)")
        #expect(await repo.git.unfinished(root: repo.path) == nil)
        #expect(try await repo.head().parents.count == 2)
        #expect(failureReason(try await run(.abort(.merge), repo)) == "There is no merge in progress any more.")
    }

    @Test func abortGoesBack() async throws {
        let repo = try await conflicted()
        let before = try await repo.head()
        let topic = try #require(try await repo.git.log(root: repo.path, revision: "refs/heads/topic").first)
        _ = failureReason(try await run(.cherryPick(topic), repo))
        #expect(await repo.git.unfinished(root: repo.path) == .cherryPick)
        #expect(try await run(.abort(.cherryPick), repo).state == .finished)
        #expect(await repo.git.unfinished(root: repo.path) == nil)
        #expect(repo.text("a.txt") == "main\n")
        #expect(try await repo.head() == before)
    }

    /// Everything of the commit resolved to our side: Continue leaves the commit out.
    @Test func continueWithNothingLeft() async throws {
        let repo = try await conflicted()
        let before = try await repo.head()
        let topic = try #require(try await repo.git.log(root: repo.path, revision: "refs/heads/topic").first)
        _ = try await run(.cherryPick(topic), repo)
        _ = try await run(.resolve(["a.txt", "gone.txt"], .ours), repo)
        let item = try await run(.continueUnfinished(.cherryPick), repo)
        #expect(item.state == .finished, "\(item.log)")
        #expect(await repo.git.unfinished(root: repo.path) == nil)
        #expect(try await repo.head() == before)
    }

    @Test func rebaseContinues() async throws {
        let repo = try await conflicted()
        try await repo.run("switch", "-q", "topic")
        _ = try await repo.git.output(["rebase", "main"], in: repo.path)
        #expect(await repo.git.unfinished(root: repo.path) == .rebase)
        // In a rebase "theirs" is the commit being moved.
        #expect(try await run(.resolve(["a.txt", "gone.txt"], .theirs), repo).state == .finished)
        #expect(repo.text("a.txt") == "topic\n" && repo.text("gone.txt") == "topic\n")
        let item = try await run(.continueUnfinished(.rebase), repo)
        #expect(item.state == .finished, "\(item.log)")
        #expect(await repo.git.unfinished(root: repo.path) == nil)
        #expect(await repo.git.currentBranch(root: repo.path) == "topic")
        #expect(try await repo.git.log(root: repo.path).map(\.subject) == ["topic work", "main work", "first"])
    }
}
