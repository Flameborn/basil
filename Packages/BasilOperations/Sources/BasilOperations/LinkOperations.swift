import BasilCore
import BasilVFS

/// Option+Shift+F5 (Total Commander's Create Symbolic Link): makes one symbolic or hard link.
/// The link and what it points to are in the same place (the UI maps both to local paths when it
/// can, so mounted shares work).
public struct CreateLinkOperation: QueueOperation {
    public enum Kind: Sendable, Equatable {
        /// A symbolic link storing the target's absolute path, or its path relative to the link's folder.
        case symbolic(relative: Bool)
        case hard
    }

    public let link: VFSPath
    public let target: VFSPath
    public let linkKind: Kind
    let registry: ProviderRegistry

    public init(link: VFSPath, target: VFSPath, kind: Kind, registry: ProviderRegistry) {
        self.link = link
        self.target = target
        self.linkKind = kind
        self.registry = registry
    }

    public var kind: OperationKind { .createLink }
    public var title: String {
        linkKind == .hard ? "Hard link \(link.name) to \(target.name)" : "Link \(link.name) to \(target.name)"
    }

    /// The text a symbolic link stores.
    public var storedTarget: String {
        guard case .symbolic(relative: true) = linkKind, let folder = link.parent else { return target.path }
        return LinkPaths.relative(from: folder.path, to: target.path)
    }

    public func run(_ context: OperationContext) async throws {
        guard link.location == target.location else {
            throw VFSError.failed("A link and what it points to must be in the same place")
        }
        context.items(done: 0, total: 1)
        let provider = try registry.writableProvider(for: link.location)
        switch linkKind {
        case .symbolic:
            let stored = storedTarget
            try await provider.createSymlink(link, target: stored)
            context.log("Created \(link.path) pointing to \(stored)")
        case .hard:
            try await provider.createHardLink(link, to: target)
            context.log("Created \(link.path) as a hard link to \(target.path)")
        }
        context.items(done: 1, total: 1)
    }
}

public enum LinkPaths {
    /// The path of `target` as seen from the folder `folder` ("../b/c"), both absolute.
    public static func relative(from folder: String, to target: String) -> String {
        let from = folder.split(separator: "/").map(String.init)
        let to = target.split(separator: "/").map(String.init)
        var common = 0
        while common < from.count, common < to.count, from[common] == to[common] { common += 1 }
        let parts = Array(repeating: "..", count: from.count - common) + to[common...]
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }
}
