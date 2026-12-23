import AppKit
import BasilCore
import BasilGit
import BasilVFS

/// Create Repository, Clone Repository, Add to .gitignore (items or a pattern) and Stash Changes.
extension MainWindowController {
    /// The active pane's folder on this Mac when something can be made in it; otherwise the
    /// reason is spoken.
    private func localFolderForGit() -> String? {
        let directory = activePane.model.directory
        guard ensureWritable(directory, archives: false) else { return nil }
        guard let local = providers.localPath(of: directory) else {
            announceImmediately("Git works only in local folders and folders on mounted shares")
            return nil
        }
        return local.path
    }

    /// git init in the active pane's folder. Refused at the top of a repository; inside another
    /// one it asks first.
    func createRepository() {
        guard let git, let window, let folder = localFolderForGit() else { return }
        let name = (folder as NSString).lastPathComponent
        Task {
            if let root = await git.repositoryRoot(of: folder) {
                if GitService.relative(folder, to: root) == "" { return announceImmediately("\(name) is a Git repository already") }
                guard await confirmGit("Create a repository inside another one?",
                                       info: "\(name) is inside the Git repository \((root as NSString).lastPathComponent). That one will not track the files of the new one.",
                                       action: "Create", in: window) else { return }
            }
            let form = GitForm()
            let field = form.addField("First branch", value: await git.defaultBranch(in: folder))
            let box = form.addCheckbox("Open the Commit window afterwards", on: true)
            var created = false
            _ = await askGitForm(form, in: window, message: "Create a Git repository in \(name)", confirm: "Create") {
                guard await git.isValidBranchName(field.trimmed, root: folder) else {
                    return field.trimmed.isEmpty ? "Type a name for the first branch." : "\(field.trimmed) is not a valid branch name."
                }
                do {
                    try await git.initialize(folder, branch: field.trimmed)
                    created = true
                    return nil
                } catch {
                    return "Could not create the repository: \(error.localizedDescription)"
                }
            }
            guard created else { return }
            gitStateChanged()
            announceImmediately("Created a Git repository in \(name)")
            if box.state == .on, let root = await git.repositoryRoot(of: folder) {
                CommitWindowController.show(root: root, git: git, controller: self)
            }
        }
    }

    /// git clone into a new folder of the active pane's folder, as a queue item.
    func cloneRepository() {
        guard let git, let window, let folder = localFolderForGit() else { return }
        let pane = activePane, directory = pane.model.directory
        Task {
            let form = GitForm()
            let urlField = form.addField("URL", value: GitURL.fromClipboard(NSPasteboard.general.string(forType: .string)) ?? "", placeholder: "git@github.com:user/repo.git")
            let nameField = form.addField("Folder name", placeholder: "From the URL")
            var name = "", url = ""
            guard await askGitForm(form, in: window, message: "Clone a repository into \((folder as NSString).lastPathComponent)",
                                   confirm: "Clone", check: {
                url = (urlField.trimmed as NSString).expandingTildeInPath
                if let problem = GitURL.problem(url) { return problem }
                name = nameField.trimmed.isEmpty ? GitURL.folderName(for: url) : nameField.trimmed
                if name.isEmpty || name == "." || name == ".." || name.contains("/") { return "Type a folder name." }
                if FileManager.default.fileExists(atPath: (folder as NSString).appendingPathComponent(name)) {
                    return "\(name) exists already. Type another folder name."
                }
                return nil
            }) else { return }
            let item = queue.add(GitCloneOperation(url: url, parent: folder, name: name, git: git,
                                                   login: GitLoginUI(controller: self, secrets: remoteSecrets)))
            item.whenDone = { state in
                if state == .finished, pane.model.directory == directory { pane.model.reload(cursor: directory.appending(name)) }
            }
        }
    }

    /// Adds the selected (or cursor) items to the .gitignore at the repository's top. Ignoring
    /// does nothing for files git tracks already, so that is said first.
    func addToGitIgnore() {
        guard let git, let window else { return }
        let items = targetItems
        guard !items.isEmpty else { return announceImmediately("No items") }
        Task {
            guard let root = await activeRepositoryRoot() else { return }
            let entries = items.compactMap { item -> GitIgnoreOperation.Item? in
                // Through the folder: the item itself may be a link to somewhere else.
                guard let local = providers.localPath(of: item.path), let parent = local.parent,
                      let folder = GitService.relative(parent.path, to: root) else { return nil }
                let path = folder.isEmpty ? local.name : folder + "/" + local.name
                guard path != ".git", !path.hasPrefix(".git/") else { return nil }
                return .init(path: path, isFolder: item.kind == .directory)
            }
            guard !entries.isEmpty else { return announceImmediately("Nothing to ignore") }
            do {
                let tracked = try await git.tracked(entries.map(\.path), root: root)
                guard await confirmIgnoring(tracked: tracked, of: "items", in: window) else { return }
            } catch {
                return announceImmediately("Could not ask Git: \(error.localizedDescription)")
            }
            queueGit(GitIgnoreOperation(entries, root: root, git: git))
            activePane.model.deselectAll()
        }
    }

    /// True when nothing is tracked, or the user wants the line in .gitignore all the same.
    private func confirmIgnoring(tracked: [String], of what: String, in window: NSWindow) async -> Bool {
        guard !tracked.isEmpty else { return true }
        return await confirmGit("Git tracks \(tracked.count == 1 ? tracked[0] : "\(tracked.count) of the \(what)") already",
                                info: "Ignoring has no effect on tracked files: their changes still show up. Add to .gitignore anyway?",
                                action: "Add Anyway", in: window)
    }

    /// Asks for a pattern and adds it to the .gitignore at the repository's top as it was typed.
    /// Starts with the extension of the first selected (or cursor) file.
    func addPatternToGitIgnore() {
        guard let git, let window else { return }
        let ext = targetItems.first { !$0.isDirectoryLike }?.nameAndExtension.ext ?? ""
        Task {
            guard let root = await activeRepositoryRoot() else { return }
            let form = GitForm()
            let field = form.addField("Pattern", value: ext.isEmpty ? "" : "*." + ext, placeholder: "*.log")
            guard await askGitForm(form, in: window, message: "Add a pattern to .gitignore",
                                   info: "*.log ignores every name ending in .log, build/ every folder named build, /notes.txt only the one at the top of the repository. A pattern that starts with ! stops ignoring what it matches.",
                                   confirm: "Add", check: { GitIgnoreOperation.problem(field.trimmed) }) else { return }
            let pattern = field.trimmed
            do {
                let tracked = try await git.tracked(matching: pattern, root: root)
                guard await confirmIgnoring(tracked: tracked, of: "matching files", in: window) else { return }
            } catch {
                return announceImmediately("Could not ask Git: \(error.localizedDescription)")
            }
            queueGit(GitIgnoreOperation(pattern: pattern, root: root, git: git))
        }
    }

    func stashChanges() {
        guard let window else { return }
        Task {
            guard let root = await activeRepositoryRoot() else { return }
            stashChanges(root: root, in: window)
        }
    }

    func stashChanges(root: String, in window: NSWindow) {
        guard let git else { return }
        Task {
            do {
                guard try await !git.status(root: root, ignored: false).entries.isEmpty else {
                    return announceImmediately("No changes to stash")
                }
            } catch {
                return announceImmediately("Could not read the changes: \(error.localizedDescription)")
            }
            let form = GitForm()
            let message = form.addField("Message", placeholder: "Optional")
            let untracked = form.addCheckbox("Include untracked files", on: false)
            guard await askGitForm(form, in: window, message: "Stash the changes of \((root as NSString).lastPathComponent)",
                                   info: "The files go back to the last commit. The Stashes window brings the changes back.",
                                   confirm: "Stash", check: { nil }) else { return }
            queueGit(GitTreeOperation(.stash(message: message.trimmed, untracked: untracked.state == .on), root: root, git: git))
        }
    }

    /// Opens a Git list window for the active pane's repository.
    func openGitList(_ type: GitListWindowController.Type) {
        guard let git else { return }
        Task {
            guard let root = await activeRepositoryRoot() else { return }
            type.show(root: root, git: git, controller: self)
        }
    }

    /// The remote to use: the only one, or the one chosen. nil: none (spoken) or cancelled.
    func askRemote(for message: String, root: String, in window: NSWindow) async -> String? {
        guard let git else { return nil }
        let remotes = (try? await git.remotes(root: root)) ?? []
        guard remotes.count > 1 else {
            if remotes.isEmpty { announce("This repository has no remote. Add one in the Remotes window.") }
            return remotes.first
        }
        let popUp = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
        popUp.addItems(withTitles: remotes)
        if remotes.contains("origin") { popUp.selectItem(withTitle: "origin") }
        popUp.setAccessibilityLabel("Remote")
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "Push")
        alert.addButton(withTitle: "Cancel")
        alert.accessoryView = popUp
        return await present(alert, in: window) == 0 ? popUp.titleOfSelectedItem : nil
    }
}
