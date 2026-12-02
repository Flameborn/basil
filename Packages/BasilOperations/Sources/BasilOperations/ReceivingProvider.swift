import BasilCore
import BasilVFS
import Foundation

/// A provider that takes everything copied or moved into it at once instead of file by file
/// (an upload service that makes one share of the whole batch). F5 and F6 hand it the items;
/// it reads them through their own providers and reports through `monitor` and `context`.
public protocol ReceivingProvider: WritableProvider {
    /// True when copies into `folder` go to `receive` rather than the copy engine.
    func receives(into folder: VFSPath) -> Bool
    /// The place's name, as the F5 / F6 dialog shows it above its controls ("Choices for Wormhole:").
    var receiverTitle: String { get }
    /// Controls the F5 / F6 dialog adds for copies into `folder` (pop-ups and checkboxes, in
    /// order). What was chosen reaches `receive` as `choices`, by option key. None by default.
    func transferOptions(into folder: VFSPath, mode: TransferMode) async throws -> [RemoteOption]
    /// Takes `items` (files and folders of other providers) into `folder`. Throws when they
    /// were not all taken; a move then keeps its sources. `choices` holds the values chosen in
    /// the dialog's controls; a key that is missing (a copy started without the dialog, by a
    /// plugin) means that option's default.
    func receive(_ items: [VFSPath], into folder: VFSPath, choices: [String: String], context: OperationContext,
                 monitor: any TransferMonitor) async throws
}

extension ReceivingProvider {
    public var receiverTitle: String { location.provider.rawValue }
    public func transferOptions(into folder: VFSPath, mode: TransferMode) async throws -> [RemoteOption] { [] }
}

extension RemoteOption {
    /// The value used when nothing was chosen.
    public var defaultValue: String {
        switch kind {
        case .toggle(let on): on ? "true" : "false"
        case .choice(_, let value): value
        }
    }
}

extension TransferOperation {
    /// F5 / F6 into a receiving provider: one `receive` call for all sources. In secure mode the
    /// sources' fingerprints are compared before and after, and a source that changed meanwhile
    /// fails the item (what was sent may mix old and new data); a move deletes its sources only
    /// when nothing changed.
    func receiveAll(_ receiver: any ReceivingProvider, _ context: OperationContext) async throws -> [VFSPath] {
        context.items(done: 0, total: sources.count)
        context.progress(nil, "Counting")
        var counting = TransferProgress()
        context.transfer(counting, force: true)
        var total: Int64 = 0
        var files = 0
        for source in sources {
            let c = try await Self.count(source, registry, context)
            total += c.bytes
            files += c.files
            counting.bytesTotal = total
            counting.filesTotal = files
            context.transfer(counting)
        }
        context.log(options.secure ? "Secure mode" : "Total Commander style mode")
        let before = options.secure ? try await fingerprints(of: sources, context) : [:]
        if options.secure {
            logCaveats(context, sources: sources.compactMap { try? registry.writableProvider(for: $0.location) },
                       destination: receiver)
        }
        let errors = ItemErrorPolicy(context: context, action: mode == .copy ? "copy" : "move")
        let monitor = QueueTransferMonitor(context: context, registry: registry, totalBytes: total, totalFiles: files,
                                           errors: errors)
        try await receiver.receive(sources, into: target, choices: choices, context: context, monitor: monitor)
        monitor.settle(bytes: total, files: files)

        if options.secure {
            let after = try await fingerprints(of: sources, context)
            let changed = before.keys.filter { after[$0] != before[$0] }.sorted { $0.path < $1.path }
                + after.keys.filter { before[$0] == nil }.sorted { $0.path < $1.path }
            if !changed.isEmpty {
                for path in changed { context.log("Changed while it was sent: \(path.path)") }
                let what = changed.count == 1 ? changed[0].name : itemsText(changed.count)
                throw VFSError.failed("\(what) changed while \(changed.count == 1 ? "it was" : "they were") sent. "
                    + "Send \(changed.count == 1 ? "it" : "them") again once \(changed.count == 1 ? "it stops" : "they stop") changing.")
            }
        }
        var complete = sources
        if mode == .move {
            complete = []
            for source in sources where try await DeleteOperation.removeTree(source, registry, errors, context) {
                complete.append(source)
            }
        }
        context.items(done: complete.count, total: sources.count)
        context.progress(1, "\(itemsText(complete.count)) \(mode == .copy ? "copied" : "moved")")
        return complete
    }

    /// The fingerprint of every file, link and folder below the sources (links not followed).
    private func fingerprints(of paths: [VFSPath], _ context: OperationContext) async throws -> [VFSPath: FileFingerprint] {
        var result: [VFSPath: FileFingerprint] = [:]
        var pending = paths
        while let path = pending.popLast() {
            try await context.checkpoint()
            let provider = try registry.writableProvider(for: path.location)
            let print = try await provider.fingerprint(of: path)
            result[path] = print
            guard print.kind == .directory else { continue }
            for try await batch in provider.list(path) { pending += batch.map(\.path) }
        }
        return result
    }
}
