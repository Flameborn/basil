import AppKit
import BasilCore
import BasilOperations
import BasilVFS
import SwiftUI

/// The pack dialog (Option+F5, Total Commander's Alt+F5).
@MainActor @Observable
final class PackModel {
    let what: String
    let formats: [PackFormat]
    var archivePath: String
    var formatID: String {
        didSet { replaceExtension(old: oldValue, new: formatID) }
    }
    var level: PackLevel
    var moveToArchive = false
    var perItem = false
    var storePaths = true
    var testAfterPacking = false
    var solid = true
    var password = ""
    var showPassword = false
    var encryptNames = false
    var rememberPassword = false
    /// "Only files matching", empty each time (every file).
    var mask = ""
    var maskHistory: [String] = []
    /// Whether any item is a folder (a single compressed file can't hold one).
    let hasFolders: Bool
    let itemCount: Int

    @ObservationIgnored var onPack: ((PackModel) -> Void)?
    @ObservationIgnored var onCancel: (() -> Void)?

    init(what: String, formats: [PackFormat], archivePath: String, formatID: String, level: PackLevel,
         hasFolders: Bool, itemCount: Int) {
        self.what = what
        self.formats = formats
        self.archivePath = archivePath
        self.formatID = formatID
        self.level = level
        self.hasFolders = hasFolders
        self.itemCount = itemCount
    }

    var format: PackFormat? { formats.first { $0.id == formatID } }

    /// Why Pack is disabled, if it is.
    var problem: String? {
        if archivePath.trimmingCharacters(in: .whitespaces).isEmpty { return "Type a name for the archive." }
        if let format, format.singleFile {
            if hasFolders { return "\(format.name) holds one file; folders cannot be packed into it." }
            if itemCount > 1, !perItem { return "\(format.name) holds one file. Turn on One archive per item." }
        }
        return nil
    }

    /// The password to encrypt with, if the format takes one and one was typed.
    var encryptionPassword: String? {
        guard format?.encryption == true, !password.isEmpty else { return nil }
        return password
    }

    private func replaceExtension(old: String, new: String) {
        let oldExtension = formats.first { $0.id == old }?.fileExtension ?? old
        let suffix = "." + oldExtension
        if archivePath.lowercased().hasSuffix(suffix), let format {
            archivePath = String(archivePath.dropLast(suffix.count)) + "." + format.fileExtension
        }
        if let format, !format.levels.isEmpty, !format.levels.contains(level) { level = .normal }
        if format?.storesContents == false { moveToArchive = false }
    }
}

struct PackView: View {
    @Bindable var model: PackModel
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pack \(model.what)")
                .font(.headline)
            Form {
                TextField("Archive", text: $model.archivePath)
                    .accessibilityLabel("Archive")
                    .focused($nameFocused)
                MaskField(text: $model.mask, history: model.maskHistory)
                Picker("Format", selection: $model.formatID) {
                    ForEach(model.formats) { Text($0.name).tag($0.id) }
                }
                .accessibilityLabel("Format")
                if let levels = model.format?.levels, !levels.isEmpty {
                    Picker("Compression", selection: $model.level) {
                        ForEach(levels, id: \.self) { Text($0.title).tag($0) }
                    }
                    .accessibilityLabel("Compression")
                }
                if model.format?.solid == true {
                    Toggle(isOn: $model.solid) { ControlLabel("Solid archive") }
                        .accessibilityLabel("Solid archive")
                }
                if model.format?.encryption == true {
                    Group {
                        if model.showPassword {
                            TextField("Password", text: $model.password)
                        } else {
                            SecureField("Password", text: $model.password)
                        }
                    }
                    .accessibilityLabel("Password")
                    Toggle(isOn: $model.showPassword) { ControlLabel("Show password") }
                        .accessibilityLabel("Show password")
                    if model.encryptionPassword != nil {
                        if model.format?.nameEncryption == true {
                            Toggle(isOn: $model.encryptNames) { ControlLabel("Encrypt file names") }
                                .accessibilityLabel("Encrypt file names")
                        }
                        Toggle(isOn: $model.rememberPassword) { ControlLabel("Remember in Keychain") }
                            .accessibilityLabel("Remember in Keychain")
                    }
                    Text(model.encryptionPassword == nil ? "Leave the password empty for an archive that is not encrypted."
                                                         : "The files are encrypted with AES-256.")
                        .font(.callout)
                        .foregroundStyle(Theme.secondaryTextColor)
                }
                Toggle(isOn: $model.storePaths) { ControlLabel("Store folder paths") }
                    .accessibilityLabel("Store folder paths")
                Toggle(isOn: $model.perItem) { ControlLabel("One archive per item") }
                    .accessibilityLabel("One archive per item")
                if model.format?.storesContents != false {
                    Toggle(isOn: $model.moveToArchive) { ControlLabel("Move to archive") }
                        .accessibilityLabel("Move to archive")
                } else {
                    Text("A file list holds names, sizes and dates, not the files. It can be browsed like a folder.")
                        .font(.callout)
                        .foregroundStyle(Theme.secondaryTextColor)
                }
                Toggle(isOn: $model.testAfterPacking) { ControlLabel("Test archive after packing") }
                    .accessibilityLabel("Test archive after packing")
                if model.perItem {
                    Text("Each item is packed into its own archive, named after it, in the folder of the archive above.")
                        .font(.callout)
                        .foregroundStyle(Theme.secondaryTextColor)
                }
                if model.moveToArchive {
                    Text(model.mask.trimmingCharacters(in: .whitespaces).isEmpty
                         ? "The items are deleted once the archive is written and checked."
                         : "The files packed are deleted once the archive is written and checked, and folders left empty by that.")
                        .font(.callout)
                        .foregroundStyle(Theme.secondaryTextColor)
                }
                if let problem = model.problem {
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(Theme.errorTextColor)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { model.onCancel?() }
                    .keyboardShortcut(.cancelAction)
                Button("Pack") { model.onPack?(model) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.problem != nil)
            }
        }
        .padding(16)
        .frame(width: 520)
        .onAppear { nameFocused = true }
    }
}

extension MainWindowController {
    /// Option+F5: packs the selected items (or the cursor item) into an archive, by default in
    /// the other pane's folder.
    func packItems() {
        let items = targetItems
        guard !items.isEmpty else { return announceImmediately("No items") }
        guard let window, ensureReadable(activePane.model.directory) else { return }
        let formats = providers.packFormats
        guard !formats.isEmpty else { return announceImmediately("No archive formats available") }
        let s = settings.settings
        let formatID = formats.contains { $0.id == s.packFormat } ? s.packFormat : formats[0].id
        let fileExtension = formats.first { $0.id == formatID }?.fileExtension ?? formatID
        let level = PackLevel(rawValue: s.packLevel) ?? .normal
        let home = VFSPath.local(FileManager.default.homeDirectoryForCurrentUser.path)
        let folder = [otherPane.model.directory, activePane.model.directory].first { $0.location == .local } ?? home
        let base = items.count == 1 ? Self.archiveBaseName(items[0])
            : (activePane.model.directory.isRoot ? "Archive" : activePane.model.directory.displayName)
        let what = items.count == 1 ? items[0].name : FeedbackText.items(items.count)
        let model = PackModel(what: what, formats: formats,
                              archivePath: folder.appending(base + "." + fileExtension).path,
                              formatID: formatID, level: level,
                              hasFolders: items.contains { $0.isDirectoryLike }, itemCount: items.count)
        model.testAfterPacking = s.packTestAfter
        model.solid = s.packSolid
        model.encryptNames = s.packEncryptNames
        model.maskHistory = maskHistory
        let hosting = NSHostingController(rootView: PackView(model: model))
        hosting.sizingOptions = [.preferredContentSize]
        hosting.view.setAccessibilityLabel("Pack \(what)")
        let sheet = EscapableSheet(contentViewController: hosting)
        sheet.title = "Pack"
        let pane = activePane
        sheet.onCancel = { model.onCancel?() }
        model.onCancel = { [weak window, weak sheet] in
            if let sheet { window?.endSheet(sheet) }
        }
        model.onPack = { [weak self, weak window, weak sheet] model in
            if let sheet { window?.endSheet(sheet) }
            self?.queuePack(items, model: model, from: pane)
        }
        window.beginSheet(sheet) { [weak window] _ in
            window?.makeFirstResponder(pane.tableView)
        }
    }

    /// "Photos" for a folder, "notes" for notes.txt.
    static func archiveBaseName(_ item: FileItem) -> String {
        item.isDirectoryLike ? item.name : item.nameAndExtension.base
    }

    private func queuePack(_ items: [FileItem], model: PackModel, from pane: PaneViewController) {
        guard var archive = resolve(model.archivePath, relativeTo: pane.model.directory) else { return }
        if archive.location != .local { archive = .local(archive.path) }
        settings.settings.packFormat = model.formatID
        settings.settings.packLevel = model.level.rawValue
        settings.settings.packTestAfter = model.testAfterPacking
        if model.format?.solid == true { settings.settings.packSolid = model.solid }
        if model.encryptionPassword != nil, model.format?.nameEncryption == true {
            settings.settings.packEncryptNames = model.encryptNames
        }
        let jobs: [PackOperation.Job]
        if model.perItem, let folder = archive.parent {
            jobs = items.map { PackOperation.Job(archive: folder.appending(Self.archiveBaseName($0) + "." + (model.format?.fileExtension ?? model.formatID)),
                                                 sources: [$0.path]) }
        } else {
            jobs = [PackOperation.Job(archive: archive, sources: items.map(\.path))]
        }
        let s = settings.settings
        let password = model.encryptionPassword
        let options = PackOptions(format: model.formatID, level: model.level, macMetadata: s.packMacMetadata,
                                  solid: model.solid, password: password,
                                  encryptNames: model.encryptNames && model.format?.nameEncryption == true)
        let remember = model.rememberPassword
        let moveSources = model.moveToArchive && model.format?.storesContents != false
        rememberMask(model.mask)
        let queued = queue.add(PackOperation(jobs: jobs, options: options, storePaths: model.storePaths,
                                             moveSources: moveSources, unstableRetries: s.unstableSourceRetries,
                                             fileFilter: NameFilter.fileMask(model.mask), registry: providers))
        pane.model.deselectAll()
        let test = model.testAfterPacking
        queued.whenDone = { [weak self] state in
            guard let self else { return }
            // Opening (or testing) the new archive does not ask for the password just typed.
            if let password, state == .finished, let passwords = providers.passwords as? RememberingPasswords {
                for job in jobs { passwords.remember(password, for: job.archive, inKeychain: remember) }
            }
            for job in jobs { reloadPanes(showingArchive: job.archive) }
            // A separate Test Archive item, with its own result, sound and speech.
            if test, state == .finished {
                queue.add(TestArchiveOperation(archives: jobs.map(\.archive), registry: providers))
            }
        }
    }

    /// Rereads panes that show the inside of `archive` (archives are not watched).
    func reloadPanes(showingArchive archive: VFSPath) {
        for pane in [left, right] where pane.model.directory.location.container == archive {
            pane.model.refresh()
        }
    }
}
