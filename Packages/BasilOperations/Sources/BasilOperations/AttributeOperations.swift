import BasilCore
import BasilVFS
import Foundation

/// Files > Change Attributes (Total Commander's): permissions, dates, hidden and locked flags,
/// owner and group of the chosen items, optionally of everything inside chosen folders too.
/// Items that fail with a permission error are changed at the end as administrator, through the
/// helper, after one password.
public struct ChangeAttributesOperation: QueueOperation {
    /// Which items inside folders get the permission part (TC: files, folders or both).
    public enum Inside: String, Sendable, CaseIterable {
        case all, files, folders
    }

    public let items: [VFSPath]
    public let change: AttributeChange
    /// Also change everything inside the chosen folders (links are not followed).
    public let recursive: Bool
    public let permissionsInside: Inside
    let registry: ProviderRegistry
    let administratorFiles: (any AdministratorFiles)?

    public init(items: [VFSPath], change: AttributeChange, recursive: Bool = false, permissionsInside: Inside = .all,
                registry: ProviderRegistry, administratorFiles: (any AdministratorFiles)? = nil) {
        self.items = items
        self.change = change
        self.recursive = recursive
        self.permissionsInside = permissionsInside
        self.registry = registry
        self.administratorFiles = administratorFiles
    }

    public var kind: OperationKind { .changeAttributes }
    public var title: String {
        "Change attributes of \(items.count == 1 ? items[0].name : itemsText(items.count))"
    }

    private struct Pending {
        let path: VFSPath
        let change: AttributeChange
    }

    public func run(_ context: OperationContext) async throws {
        let errors = ItemErrorPolicy(context: context, action: "change the attributes of")
        var done = 0
        var forAdministrator: [Pending] = []

        func apply(_ path: VFSPath, _ change: AttributeChange) async throws {
            try await context.checkpoint()
            guard !change.isEmpty else { return }
            do {
                let changed = try await errors.run(path) {
                    do {
                        try await registry.writableProvider(for: path.location).changeAttributes(path, change)
                    } catch where needsAdministrator(error, path) {
                        throw DeleteOperation.NeedsAdministrator()
                    }
                }
                if changed { done += 1 }
            } catch is DeleteOperation.NeedsAdministrator {
                forAdministrator.append(Pending(path: path, change: change))
            }
            if done % 50 == 0 { context.progress(nil, "\(itemsText(done)) changed, \(path.name)") }
        }

        let insideChange: (Bool) -> AttributeChange = { isFolder in
            switch permissionsInside {
            case .all: change
            case .files: isFolder ? change.withoutPermissions : change
            case .folders: isFolder ? change : change.withoutPermissions
            }
        }

        func walk(_ folder: VFSPath) async throws {
            let provider = try registry.provider(for: folder.location)
            var children: [FileItem] = []
            do {
                for try await batch in provider.list(folder) { children += batch }
            } catch {
                _ = try await errors.handle(error, at: folder)
                return
            }
            for child in children {
                let isFolder = child.kind == .directory
                try await apply(child.path, insideChange(isFolder))
                if isFolder { try await walk(child.path) }
            }
        }

        context.items(done: 0, total: items.count)
        for (index, path) in items.enumerated() {
            try await apply(path, change)
            if recursive, (try? await registry.provider(for: path.location).item(at: path))?.kind == .directory {
                try await walk(path)
            }
            context.items(done: index + 1, total: items.count)
        }
        if !forAdministrator.isEmpty {
            done += try await changeAsAdministrator(forAdministrator, errors, context)
        }
        context.log("Changed the attributes of \(itemsText(done))")
        context.progress(1, "\(itemsText(done)) changed")
    }

    func needsAdministrator(_ error: any Error, _ path: VFSPath) -> Bool {
        guard administratorFiles != nil, path.location == .local else { return false }
        if case .permissionDenied = error as? VFSError { return true }
        return false
    }

    /// One password for every item that needed it; a declined password asks per item.
    private func changeAsAdministrator(_ pending: [Pending], _ errors: ItemErrorPolicy,
                                       _ context: OperationContext) async throws -> Int {
        guard let files = administratorFiles else { return 0 }
        var left = pending
        var changed = 0
        while !left.isEmpty {
            try await context.checkpoint()
            let what = left.count == 1 ? left[0].path.name : itemsText(left.count)
            context.progress(nil, "Waiting for the administrator password to change the attributes of \(what)")
            do {
                let prompt = "Basil wants to change the attributes of \(what)."
                try await context.untilCancelled { try await files.begin(prompt: prompt) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let reason: any Error = error is PrivilegedAccessDeclined
                    ? VFSError.failed("An administrator password is needed and none was given.") : error
                var again: [Pending] = []
                for item in left {
                    if case .retry = try await errors.handle(reason, at: item.path) { again.append(item) }
                }
                left = again
                continue
            }
            do {
                guard let provider = try registry.provider(for: .localAdministrator) as? PrivilegedLocalProvider else {
                    throw VFSError.noProvider(.localAdministrator)
                }
                for item in left {
                    try await context.checkpoint()
                    let elevated = VFSPath(location: .localAdministrator, path: item.path.path)
                    if try await errors.run(item.path, { try await provider.changeAttributes(elevated, item.change) }) {
                        changed += 1
                        context.log("Changed the attributes of \(item.path.path) as administrator")
                    }
                }
            } catch {
                await files.end()
                throw error
            }
            await files.end()
            left = []
        }
        return changed
    }
}
