import BasilCore
import Foundation

/// Which size Disk Usage adds up.
public enum UsageSizeMode: String, Sendable, Codable, CaseIterable {
    /// Allocated blocks, hard-linked files counted once: roughly what deleting frees.
    case onDisk
    /// The files' lengths, as Finder's "size" and the Size column show them.
    case logical

    public var title: String {
        switch self {
        case .onDisk: "Space on disk"
        case .logical: "Logical size"
        }
    }
}

/// One file, folder, link or volume of a scan.
public struct UsageNode: Sendable {
    public enum Kind: UInt8, Sendable {
        case file, folder, symlink, other
        /// Another volume mounted here: not entered, not counted.
        case volume
    }

    public struct Flags: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let hidden = Flags(rawValue: 1)
        /// A folder that could not be read: its contents are missing.
        public static let unreadable = Flags(rawValue: 2)
        /// Another name of a hard-linked file seen earlier: its space is counted there.
        public static let hardLinkCopy = Flags(rawValue: 4)
        /// A file whose blocks are partly or wholly shared with APFS clones: deleting it frees
        /// only `privateSize`.
        public static let shared = Flags(rawValue: 8)
        /// Deleted since the scan.
        public static let removed = Flags(rawValue: 16)
        /// A bundle shown as one item by Finder (an app, a library).
        public static let package = Flags(rawValue: 32)
    }

    var nameOffset: UInt32
    var nameLength: UInt32
    public internal(set) var kind: Kind
    public internal(set) var flags: Flags
    public internal(set) var parent: Int32
    public internal(set) var firstChild: Int32
    public internal(set) var childCount: Int32
    /// Files: their length. Folders: the total below.
    public internal(set) var logical: Int64
    /// Files: allocated bytes (0 for another name of a hard link). Folders: the total below.
    public internal(set) var allocated: Int64
    /// Bytes deleting would free (blocks no clone shares). Equals `allocated` where unknown.
    public internal(set) var privateSize: Int64
    /// Folders: files (and links) below. Files: 0.
    public internal(set) var files: Int32
    /// Folders: folders below.
    public internal(set) var folders: Int32
    /// Seconds since 1970; 0 when unknown.
    public internal(set) var modified: UInt32
    /// When the item was put in its folder (APFS "date added"); 0 when unknown.
    public internal(set) var added: UInt32

    public func size(_ mode: UsageSizeMode) -> Int64 { mode == .onDisk ? allocated : logical }
    public var isFolder: Bool { kind == .folder }
    public var isRemoved: Bool { flags.contains(.removed) }
    public var modifiedDate: Date? { modified == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(modified)) }
    public var addedDate: Date? { added == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(added)) }
}

/// A scanned folder tree. Children of a folder are stored together, and a node always comes after
/// its parent. Folder totals cover everything below them that was not removed.
public struct UsageTree: Sendable {
    /// The folder scanned.
    public let root: VFSPath
    public let scannedAt: Date
    /// Whether allocated sizes are real (local disks and mounted shares); elsewhere they equal
    /// the logical sizes.
    public let knowsAllocation: Bool
    public internal(set) var nodes: [UsageNode]
    var names: [UInt8]
    /// Used space of volumes mounted below the root (their nodes), from statfs.
    public internal(set) var volumeUsed: [Int32: Int64]
    /// Files already asked for their private size.
    var asked: Set<Int32> = []

    init(root: VFSPath, scannedAt: Date = Date(), knowsAllocation: Bool) {
        self.root = root
        self.scannedAt = scannedAt
        self.knowsAllocation = knowsAllocation
        nodes = []
        names = []
        volumeUsed = [:]
    }

    /// The same tree with another scan date.
    init(copying other: UsageTree, scannedAt: Date) {
        root = other.root
        self.scannedAt = scannedAt
        knowsAllocation = other.knowsAllocation
        nodes = other.nodes
        names = other.names
        volumeUsed = other.volumeUsed
        asked = other.asked
    }

    public static let rootIndex: Int32 = 0
    public var rootNode: UsageNode { nodes[0] }
    public var count: Int { nodes.count }

    public subscript(_ index: Int32) -> UsageNode { nodes[Int(index)] }

    public func name(_ index: Int32) -> String {
        let node = nodes[Int(index)]
        return names.withUnsafeBufferPointer { buffer in
            String(decoding: UnsafeBufferPointer(rebasing: buffer[Int(node.nameOffset)..<Int(node.nameOffset + node.nameLength)]),
                   as: UTF8.self)
        }
    }

    /// The lowercased extension of a file ("mp4"), "" when it has none. Folders have none,
    /// except packages ("app").
    public func fileExtension(_ index: Int32) -> String {
        let node = nodes[Int(index)]
        guard node.kind == .file || node.flags.contains(.package) else { return "" }
        let start = Int(node.nameOffset), end = start + Int(node.nameLength)
        var dot = -1
        var i = end - 1
        while i > start {
            if names[i] == UInt8(ascii: ".") { dot = i; break }
            if names[i] == UInt8(ascii: "/") { break }
            i -= 1
        }
        guard dot > start, dot < end - 1, end - dot <= 16 else { return "" }
        return String(decoding: names[(dot + 1)..<end], as: UTF8.self).lowercased()
    }

    /// The names from the root down to `index` (empty for the root).
    public func components(_ index: Int32) -> [String] {
        var parts: [String] = []
        var current = index
        while current > 0 {
            parts.append(name(current))
            current = nodes[Int(current)].parent
        }
        return parts.reversed()
    }

    public func path(_ index: Int32) -> VFSPath {
        components(index).reduce(root) { $0.appending($1) }
    }

    /// The path below the root ("Library/Caches"); "" for the root.
    public func relativePath(_ index: Int32) -> String { components(index).joined(separator: "/") }

    /// The node at `path`, when it is in the tree and not removed.
    public func index(of path: VFSPath) -> Int32? {
        guard path.location == root.location else { return nil }
        if path == root { return 0 }
        guard path.hasPrefix(root) else { return nil }
        let rest = root.isRoot ? path.components : Array(path.components.dropFirst(root.components.count))
        var current: Int32 = 0
        for part in rest {
            guard let next = children(current).first(where: { name($0) == part }) else { return nil }
            current = next
        }
        return current
    }

    /// Children that were not removed, in storage order.
    public func children(_ index: Int32) -> [Int32] {
        let node = nodes[Int(index)]
        guard node.childCount > 0 else { return [] }
        return (node.firstChild..<(node.firstChild + node.childCount)).filter { !nodes[Int($0)].isRemoved }
    }

    /// Children, largest first (names break ties).
    public func sortedChildren(_ index: Int32, by mode: UsageSizeMode) -> [Int32] {
        children(index).sorted { a, b in
            let sa = nodes[Int(a)].size(mode), sb = nodes[Int(b)].size(mode)
            return sa != sb ? sa > sb : name(a).localizedStandardCompare(name(b)) == .orderedAscending
        }
    }

    public func isAncestor(_ ancestor: Int32, of index: Int32) -> Bool {
        var current = index
        while current >= 0 {
            if current == ancestor { return true }
            current = current == 0 ? -1 : nodes[Int(current)].parent
        }
        return false
    }

    /// Whether the node or a folder above it was removed.
    public func isGone(_ index: Int32) -> Bool {
        var current = index
        while true {
            if nodes[Int(current)].isRemoved { return true }
            if current == 0 { return false }
            current = nodes[Int(current)].parent
        }
    }

    /// For every node: whether it or a folder above it was removed (one pass, parents first).
    public func goneMask() -> [Bool] {
        var gone = [Bool](repeating: false, count: nodes.count)
        for i in 0..<nodes.count {
            gone[i] = nodes[i].isRemoved || (i > 0 && gone[Int(nodes[i].parent)])
        }
        return gone
    }

    /// Folders that could not be read (and were not removed).
    public var unreadable: [Int32] {
        let gone = goneMask()
        return nodes.indices.filter { nodes[$0].flags.contains(.unreadable) && !gone[$0] }.map(Int32.init)
    }

    /// Marks a node as deleted and takes its sizes out of every folder above it.
    public mutating func remove(_ index: Int32) {
        guard index > 0, !isGone(index) else { return }
        let node = nodes[Int(index)]
        nodes[Int(index)].flags.insert(.removed)
        let files: Int32 = node.kind == .folder ? node.files : (node.kind == .volume ? 0 : 1)
        let folders: Int32 = node.kind == .folder ? node.folders + 1 : 0
        var current = node.parent
        while current >= 0 {
            nodes[Int(current)].logical -= node.logical
            nodes[Int(current)].allocated -= node.allocated
            nodes[Int(current)].privateSize -= node.privateSize
            nodes[Int(current)].files -= files
            nodes[Int(current)].folders -= folders
            current = current == 0 ? -1 : nodes[Int(current)].parent
        }
        volumeUsed[index] = nil
    }

    /// Asks local files for their private size (blocks no APFS clone shares). Scans do not ask:
    /// on the startup disk that made them more than twice as slow, so the lists ask for the files
    /// they show. Blocking; files already asked are skipped.
    public func privateSizes(of files: [Int32], localPath: (VFSPath) -> String?) -> [Int32: Int64] {
        guard knowsAllocation, let base = localPath(root) else { return [:] }
        let wanted = files.filter { nodes[Int($0)].kind == .file && !asked.contains($0) && nodes[Int($0)].allocated > 0 }
        guard !wanted.isEmpty else { return [:] }
        let paths = wanted.map { index -> String in
            let relative = relativePath(index)
            return base == "/" ? "/" + relative : base + "/" + relative
        }
        var sizes = [Int64](repeating: -1, count: wanted.count)
        sizes.withUnsafeMutableBufferPointer { buffer in
            let shared = buffer
            DispatchQueue.concurrentPerform(iterations: wanted.count) { i in shared[i] = LocalScan.privateSize(paths[i]) ?? -1 }
        }
        var result: [Int32: Int64] = [:]
        for (position, index) in wanted.enumerated() { result[index] = sizes[position] }
        return result
    }

    /// Takes in sizes from `privateSizes` (-1: unknown) and marks files that share space.
    /// Returns whether anything changed.
    @discardableResult
    public mutating func applyPrivateSizes(_ sizes: [Int32: Int64]) -> Bool {
        var changed = false
        for (index, size) in sizes where index < nodes.count {
            asked.insert(index)
            guard size >= 0 else { continue }
            let node = nodes[Int(index)]
            let free = min(size, node.allocated)
            guard free != node.privateSize else { continue }
            let delta = free - node.privateSize
            nodes[Int(index)].privateSize = free
            if free < node.allocated { nodes[Int(index)].flags.insert(.shared) }
            var current = node.parent
            while current >= 0 {
                nodes[Int(current)].privateSize += delta
                current = current == 0 ? -1 : nodes[Int(current)].parent
            }
            changed = true
        }
        return changed
    }

    @discardableResult
    public mutating func learnPrivateSizes(of files: [Int32], localPath: (VFSPath) -> String?) -> Bool {
        applyPrivateSizes(privateSizes(of: files, localPath: localPath))
    }

    /// Puts the children of `other`'s root (a scan of the same folder, for example as
    /// administrator) under `index`, replacing what was there, and adds the totals up again.
    public mutating func replaceChildren(of index: Int32, with other: UsageTree) {
        guard other.count > 0 else { return }
        var map = [Int32](repeating: -1, count: other.count)
        map[0] = index
        let base = Int32(nodes.count)
        for i in 1..<other.count {
            map[i] = base + Int32(i - 1)
        }
        for i in 1..<other.count {
            var node = other.nodes[i]
            let name = other.names[Int(node.nameOffset)..<Int(node.nameOffset + node.nameLength)]
            node.nameOffset = UInt32(names.count)
            names.append(contentsOf: name)
            node.parent = map[Int(node.parent)]
            if node.childCount > 0 { node.firstChild = map[Int(node.firstChild)] }
            nodes.append(node)
        }
        for (volume, used) in other.volumeUsed where volume != 0 { volumeUsed[map[Int(volume)]] = used }
        let top = other.nodes[0]
        nodes[Int(index)].firstChild = top.childCount > 0 ? map[Int(top.firstChild)] : 0
        nodes[Int(index)].childCount = top.childCount
        nodes[Int(index)].flags.remove(.unreadable)
        computeTotals()
    }

    /// Adds up every folder's totals from the files below (parents always come before children).
    mutating func computeTotals() {
        for i in nodes.indices where nodes[i].kind == .folder {
            nodes[i].logical = 0
            nodes[i].allocated = 0
            nodes[i].privateSize = 0
            nodes[i].files = 0
            nodes[i].folders = 0
        }
        guard nodes.count > 1 else { return }
        for i in stride(from: nodes.count - 1, through: 1, by: -1) {
            let node = nodes[i]
            if node.isRemoved || node.kind == .volume { continue }
            let parent = Int(node.parent)
            nodes[parent].logical += node.logical
            nodes[parent].allocated += node.allocated
            nodes[parent].privateSize += node.privateSize
            if node.kind == .folder {
                nodes[parent].files += node.files
                nodes[parent].folders += node.folders + 1
            } else {
                nodes[parent].files += 1
            }
        }
    }

    // MARK: Building

    mutating func addRoot(name: String) {
        precondition(nodes.isEmpty)
        let offset = UInt32(names.count)
        names.append(contentsOf: Array(name.utf8))
        nodes.append(UsageNode(nameOffset: offset, nameLength: UInt32(name.utf8.count), kind: .folder, flags: [],
                               parent: -1, firstChild: 0, childCount: 0, logical: 0, allocated: 0, privateSize: 0,
                               files: 0, folders: 0, modified: 0, added: 0))
    }

    /// Appends the entries as `parent`'s children; returns their indices.
    @discardableResult
    mutating func setChildren(of parent: Int32, _ entries: [ScanEntry]) -> Range<Int32> {
        let first = Int32(nodes.count)
        for entry in entries {
            let offset = UInt32(names.count)
            names.append(contentsOf: entry.name.utf8)
            nodes.append(UsageNode(nameOffset: offset, nameLength: UInt32(entry.name.utf8.count), kind: entry.kind,
                                   flags: entry.flags, parent: parent, firstChild: 0, childCount: 0,
                                   logical: entry.logical, allocated: entry.allocated, privateSize: entry.privateSize,
                                   files: 0, folders: 0, modified: entry.modified, added: entry.added))
        }
        nodes[Int(parent)].firstChild = entries.isEmpty ? 0 : first
        nodes[Int(parent)].childCount = Int32(entries.count)
        return first..<Int32(nodes.count)
    }

    mutating func markUnreadable(_ index: Int32) { nodes[Int(index)].flags.insert(.unreadable) }
    mutating func setVolumeUsed(_ index: Int32, _ bytes: Int64) { volumeUsed[index] = bytes }
}

/// One listed item before it becomes a node.
struct ScanEntry: Sendable {
    var name: String
    var kind: UsageNode.Kind
    var flags: UsageNode.Flags = []
    var logical: Int64 = 0
    var allocated: Int64 = 0
    var privateSize: Int64 = 0
    var modified: UInt32 = 0
    var added: UInt32 = 0
    /// Local scans: device, file ID and link count, for volumes and hard links.
    var device: Int32 = 0
    var fileID: UInt64 = 0
    var linkCount: UInt32 = 1
}

/// Bundles Finder shows as one item.
enum Packages {
    static let extensions: Set<String> = ["app", "bundle", "framework", "plugin", "kext", "photoslibrary", "musiclibrary",
                                          "tvlibrary", "fcpbundle", "logicx", "xcarchive", "pkg", "mpkg", "rtfd", "playground",
                                          "xcodeproj", "xcworkspace", "imovielibrary", "band", "sparsebundle", "appex", "dSYM",
                                          "lrlibrary", "lrdata", "theater", "aplibrary", "photolibrary", "xpc", "qlgenerator",
                                          "mdimporter", "prefpane", "saver", "systemextension", "docarchive", "pages", "numbers",
                                          "key", "abbu", "wdgt"]

    static func isPackage(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        let ext = name[name.index(after: dot)...]
        return extensions.contains(String(ext)) || extensions.contains(ext.lowercased())
    }
}
