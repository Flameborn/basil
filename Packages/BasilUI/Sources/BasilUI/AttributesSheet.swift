import AppKit
import BasilCore
import BasilOperations
import BasilVFS
import SwiftUI

/// Files > Change Attributes... (Total Commander's): permissions, dates, hidden and locked
/// flags, owner and group of the selected (or cursor) items. Every part starts as the items have
/// it; a checkbox whose items differ is mixed and stays as it is unless changed. Only what the
/// user changed is applied, also to the items inside folders.
@MainActor @Observable
final class AttributesModel {
    /// The permission bits in the dialog's order.
    static let permissionRows: [(title: String, bits: [(bit: UInt16, title: String, label: String)])] = [
        ("Owner", [(0o400, "Read", "Owner can read"), (0o200, "Write", "Owner can write"), (0o100, "Execute", "Owner can execute")]),
        ("Group", [(0o040, "Read", "Group can read"), (0o020, "Write", "Group can write"), (0o010, "Execute", "Group can execute")]),
        ("Others", [(0o004, "Read", "Others can read"), (0o002, "Write", "Others can write"), (0o001, "Execute", "Others can execute")]),
        ("Special", [(0o4000, "Set user ID", "Set user ID"), (0o2000, "Set group ID", "Set group ID"), (0o1000, "Sticky", "Sticky")]),
    ]

    let what: String
    let showPermissions: Bool
    let showDates: Bool
    let showFlags: Bool
    let showOwner: Bool
    let hasFolders: Bool

    let initialBits: [UInt16: NSControl.StateValue]
    var bits: [UInt16: NSControl.StateValue]
    /// The permissions as octal digits ("755"), empty while any bit is mixed.
    var octal: String = ""

    var setModified = false
    var modified: Date
    var setCreated = false
    var created: Date
    var setAccessed = false
    var accessed: Date

    let initialHidden: NSControl.StateValue
    var hidden: NSControl.StateValue
    let initialLocked: NSControl.StateValue
    var locked: NSControl.StateValue

    /// Nil leaves the owner (group) as it is.
    var owner: UInt32?
    var group: UInt32?
    let users: [LocalAccounts.Account]
    let groups: [LocalAccounts.Account]
    /// "erion" when every item has that owner, else "several".
    let currentOwner: String
    let currentGroup: String

    var recursive = false
    var inside: ChangeAttributesOperation.Inside = .all

    @ObservationIgnored var onChange: ((AttributesModel) -> Void)?
    @ObservationIgnored var onCancel: (() -> Void)?

    init(what: String, current: [CurrentAttributes], showPermissions: Bool, showDates: Bool, showFlags: Bool,
         showOwner: Bool, hasFolders: Bool) {
        self.what = what
        self.showPermissions = showPermissions
        self.showDates = showDates
        self.showFlags = showFlags
        self.showOwner = showOwner
        self.hasFolders = hasFolders
        func state(_ values: [Bool?]) -> NSControl.StateValue {
            let known = values.compactMap { $0 }
            if !known.isEmpty, known.allSatisfy({ $0 }) { return .on }
            if !known.isEmpty, known.allSatisfy({ !$0 }) { return .off }
            return .mixed
        }
        var bits: [UInt16: NSControl.StateValue] = [:]
        for row in Self.permissionRows {
            for b in row.bits { bits[b.bit] = state(current.map { $0.permissions.map { $0 & b.bit != 0 } }) }
        }
        initialBits = bits
        self.bits = bits
        let first = current.first
        modified = first?.modified ?? Date()
        created = first?.created ?? Date()
        accessed = first?.accessed ?? Date()
        initialHidden = state(current.map(\.hidden))
        hidden = initialHidden
        initialLocked = state(current.map(\.locked))
        locked = initialLocked
        let owners = Set(current.compactMap(\.owner))
        let groupIDs = Set(current.compactMap(\.group))
        users = showOwner ? LocalAccounts.users(keeping: owners) : []
        groups = showOwner ? LocalAccounts.groups(keeping: groupIDs) : []
        currentOwner = owners.count == 1 ? LocalAccounts.name(ofUser: owners.first!) : "several"
        currentGroup = groupIDs.count == 1 ? LocalAccounts.name(ofGroup: groupIDs.first!) : "several"
        updateOctal()
    }

    func setBit(_ bit: UInt16, _ value: NSControl.StateValue) {
        bits[bit] = value
        updateOctal()
    }

    private func updateOctal() {
        guard bits.values.allSatisfy({ $0 != .mixed }) else { octal = ""; return }
        let mode = bits.filter { $0.value == .on }.keys.reduce(UInt16(0), |)
        octal = mode > 0o777 ? String(mode, radix: 8) : String(format: "%03o", Int(mode))
    }

    /// Typed octal digits ("755", "0644", "4755") set every bit.
    func octalEdited() {
        let text = octal.trimmingCharacters(in: .whitespaces)
        guard (3...4).contains(text.count), let mode = UInt16(text, radix: 8), mode <= 0o7777 else { return }
        for key in bits.keys { bits[key] = mode & key != 0 ? .on : .off }
    }

    var octalProblem: String? {
        let text = octal.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return nil }
        guard (3...4).contains(text.count), let mode = UInt16(text, radix: 8), mode <= 0o7777 else {
            return "Type three or four digits from 0 to 7, like 755."
        }
        return nil
    }

    var change: AttributeChange {
        var c = AttributeChange()
        if showPermissions {
            for (bit, value) in bits where value != initialBits[bit] {
                if value == .on { c.permissionsOn |= bit }
                if value == .off { c.permissionsOff |= bit }
            }
        }
        if showDates {
            if setModified { c.modified = modified }
            if setCreated { c.created = created }
            if setAccessed { c.accessed = accessed }
        }
        if showFlags {
            if hidden != initialHidden, hidden != .mixed { c.hidden = hidden == .on }
            if locked != initialLocked, locked != .mixed { c.locked = locked == .on }
        }
        if showOwner {
            c.owner = owner
            c.group = group
        }
        return c
    }

    var problem: String? {
        if let octalProblem { return octalProblem }
        return change.isEmpty ? "Nothing is changed yet." : nil
    }
}

/// An AppKit checkbox that can show "mixed" (items that differ), with its own accessibility label.
struct TriStateCheckbox: NSViewRepresentable {
    let title: String
    let label: String
    let allowsMixed: Bool
    let state: NSControl.StateValue
    let onChange: (NSControl.StateValue) -> Void

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(checkboxWithTitle: title, target: context.coordinator, action: #selector(Coordinator.clicked(_:)))
        button.setAccessibilityLabel(label)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.onChange = onChange
        button.allowsMixedState = allowsMixed
        button.state = state
    }

    func makeCoordinator() -> Coordinator { Coordinator(onChange: onChange) }

    @MainActor final class Coordinator: NSObject {
        var onChange: (NSControl.StateValue) -> Void
        init(onChange: @escaping (NSControl.StateValue) -> Void) { self.onChange = onChange }
        @objc func clicked(_ sender: NSButton) { onChange(sender.state) }
    }
}

struct AttributesView: View {
    @Bindable var model: AttributesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Change attributes of \(model.what)")
                .font(.headline)
            Form {
                if model.showPermissions { permissions }
                if model.showDates { dates }
                if model.showFlags { flags }
                if model.showOwner { owner }
                if model.hasFolders { folders }
                if let problem = model.problem {
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(problem == model.octalProblem ? Theme.errorTextColor : Theme.secondaryTextColor)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { model.onCancel?() }
                    .keyboardShortcut(.cancelAction)
                Button("Change") { model.onChange?(model) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.problem != nil)
            }
        }
        .padding(16)
        .frame(width: 600)
    }

    private var permissions: some View {
        Section("Permissions") {
            ForEach(AttributesModel.permissionRows, id: \.title) { row in
                LabeledContent(row.title) {
                    HStack(spacing: 16) {
                        ForEach(row.bits, id: \.bit) { b in
                            TriStateCheckbox(title: b.title, label: b.label, allowsMixed: model.initialBits[b.bit] == .mixed,
                                             state: model.bits[b.bit] ?? .mixed) { model.setBit(b.bit, $0) }
                                .fixedSize()
                        }
                    }
                }
            }
            TextField("Octal", text: $model.octal, prompt: Text("Mixed"))
                .accessibilityLabel("Permissions as octal digits")
                .onChange(of: model.octal) { model.octalEdited() }
        }
    }

    private func dateRow(_ title: String, isOn: Binding<Bool>, date: Binding<Date>) -> some View {
        Group {
            Toggle(isOn: isOn) { ControlLabel("Set \(title.lowercased())") }
                .accessibilityLabel("Set \(title.lowercased())")
            if isOn.wrappedValue {
                HStack {
                    DatePicker(title, selection: date, displayedComponents: [.date, .hourAndMinute])
                        .accessibilityLabel(title)
                    Button("Set to Now") { date.wrappedValue = Date() }
                }
            }
        }
    }

    private var dates: some View {
        Section("Dates") {
            dateRow("Date modified", isOn: $model.setModified, date: $model.modified)
            dateRow("Date created", isOn: $model.setCreated, date: $model.created)
            dateRow("Date accessed", isOn: $model.setAccessed, date: $model.accessed)
        }
    }

    private var flags: some View {
        Section("Flags") {
            TriStateCheckbox(title: "Hidden", label: "Hidden", allowsMixed: model.initialHidden == .mixed,
                             state: model.hidden) { model.hidden = $0 }
                .fixedSize()
            TriStateCheckbox(title: "Locked", label: "Locked", allowsMixed: model.initialLocked == .mixed,
                             state: model.locked) { model.locked = $0 }
                .fixedSize()
        }
    }

    private var owner: some View {
        Section("Owner and group") {
            Picker("Owner", selection: $model.owner) {
                Text("Leave as is (\(model.currentOwner))").tag(UInt32?.none)
                ForEach(model.users, id: \.id) { Text($0.name).tag(UInt32?.some($0.id)) }
            }
            .accessibilityLabel("Owner")
            Picker("Group", selection: $model.group) {
                Text("Leave as is (\(model.currentGroup))").tag(UInt32?.none)
                ForEach(model.groups, id: \.id) { Text($0.name).tag(UInt32?.some($0.id)) }
            }
            .accessibilityLabel("Group")
            if model.owner != nil {
                Text("Giving items to another owner needs an administrator password.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
            }
        }
    }

    private var folders: some View {
        Section("Folders") {
            Toggle(isOn: $model.recursive) { ControlLabel("Also change the items inside folders") }
                .accessibilityLabel("Also change the items inside folders")
            if model.recursive, model.showPermissions {
                Picker("Permission changes inside folders go to", selection: $model.inside) {
                    Text("Files and folders").tag(ChangeAttributesOperation.Inside.all)
                    Text("Files only").tag(ChangeAttributesOperation.Inside.files)
                    Text("Folders only").tag(ChangeAttributesOperation.Inside.folders)
                }
                .accessibilityLabel("Permission changes inside folders go to")
            }
        }
    }
}

extension MainWindowController {
    /// Files > Change Attributes...: for the selected (or cursor) items.
    func changeAttributes() {
        let items = targetItems
        guard !items.isEmpty else { return announceImmediately("No items") }
        guard let window, ensureWritable(activePane.model.directory, archives: false, items: true) else { return }
        let pane = activePane
        let what = items.count == 1 ? items[0].name : FeedbackText.items(items.count)
        let capabilities = items.reduce(into: ProviderCapabilities(rawValue: ~0)) { all, item in
            all.formIntersection((try? providers.provider(for: item.path.location))?.capabilities ?? [])
        }
        let local = items.allSatisfy { providers.localPath(of: $0.path) != nil }
        let showPermissions = local || capabilities.contains(.setPermissions)
        let showDates = local || capabilities.contains(.setDates)
        guard showPermissions || showDates else { return announce("Attributes cannot be changed here") }
        Task {
            var current: [CurrentAttributes] = []
            for item in items {
                if let provider = try? providers.writableProvider(for: item.path.location),
                   let attributes = try? await provider.currentAttributes(of: item.path) {
                    current.append(attributes)
                }
            }
            let model = AttributesModel(what: what, current: current, showPermissions: showPermissions, showDates: showDates,
                                        showFlags: local, showOwner: local, hasFolders: items.contains { $0.kind == .directory })
            let hosting = NSHostingController(rootView: AttributesView(model: model))
            hosting.sizingOptions = [.preferredContentSize]
            hosting.view.setAccessibilityLabel("Change attributes of \(what)")
            let sheet = EscapableSheet(contentViewController: hosting)
            sheet.title = "Change Attributes"
            sheet.onCancel = { model.onCancel?() }
            model.onCancel = { [weak window, weak sheet] in
                if let sheet { window?.endSheet(sheet) }
            }
            model.onChange = { [weak self, weak window, weak sheet] model in
                if let sheet { window?.endSheet(sheet) }
                guard let self else { return }
                let op = ChangeAttributesOperation(items: items.map(\.path), change: model.change, recursive: model.recursive,
                                                   permissionsInside: model.inside, registry: providers,
                                                   administratorFiles: administratorFiles)
                let queued = queue.add(op)
                pane.model.deselectAll()
                queued.whenDone = { [weak self] _ in
                    guard let self else { return }
                    for p in [left, right] { p.model.reload(cursor: p.cursorPath) }
                }
            }
            window.beginSheet(sheet) { [weak window] _ in
                window?.makeFirstResponder(pane.tableView)
            }
        }
    }
}
