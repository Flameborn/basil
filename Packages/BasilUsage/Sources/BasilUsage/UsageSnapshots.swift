import BasilCore
import CryptoKit
import Foundation

/// A saved scan: the sizes of every folder (and of files of 50 MB or more), so a later scan can
/// say what grew. Kept compressed in the data folder, the last 10 per scanned folder.
public struct UsageSnapshot: Sendable {
    public struct Info: Sendable, Hashable, Identifiable {
        public let url: URL
        public let date: Date
        public var id: URL { url }
    }

    struct Record: Sendable {
        var parent: Int32
        var isFolder: Bool
        var name: String
        var allocated: Int64
        var logical: Int64
        var files: Int32
    }

    public let date: Date
    var records: [Record]
    /// Children by name, per record.
    var children: [Int32: [String: Int32]]

    static let minimumFileSize: Int64 = 50 * 1024 * 1024
    static let magic = Array("BASILDU1".utf8)

    init(date: Date, records: [Record]) {
        self.date = date
        self.records = records
        var children: [Int32: [String: Int32]] = [:]
        for (i, record) in records.enumerated() where i > 0 {
            children[record.parent, default: [:]][record.name] = Int32(i)
        }
        self.children = children
    }

    /// Folders, and files of 50 MB or more, from a tree.
    init(tree: UsageTree) {
        var records: [Record] = [Record(parent: -1, isFolder: true, name: "", allocated: tree.rootNode.allocated,
                                        logical: tree.rootNode.logical, files: tree.rootNode.files)]
        var pending: [(Int32, Int32)] = [(0, 0)]
        while let (node, record) = pending.popLast() {
            for child in tree.children(node) {
                let value = tree[child]
                guard value.kind == .folder || (value.kind == .file && max(value.allocated, value.logical) >= Self.minimumFileSize)
                else { continue }
                records.append(Record(parent: record, isFolder: value.kind == .folder, name: tree.name(child),
                                      allocated: value.allocated, logical: value.logical, files: value.files))
                if value.kind == .folder { pending.append((child, Int32(records.count - 1))) }
            }
        }
        self.init(date: tree.scannedAt, records: records)
    }

    func size(_ record: Int32, _ mode: UsageSizeMode) -> Int64 {
        mode == .onDisk ? records[Int(record)].allocated : records[Int(record)].logical
    }

    /// The record of a path below the root ("" is the root).
    func record(at components: [String]) -> Int32? {
        var current: Int32 = 0
        for part in components {
            guard let next = children[current]?[part] else { return nil }
            current = next
        }
        return current
    }

    /// The size a node of `tree` had then; nil when it did not exist (or was not recorded).
    public func size(of index: Int32, in tree: UsageTree, mode: UsageSizeMode) -> Int64? {
        record(at: tree.components(index)).map { size($0, mode) }
    }

    // MARK: File format

    func encoded() -> Data {
        var data = Data(Self.magic)
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        append(Int64(date.timeIntervalSince1970 * 1000))
        append(UInt32(records.count))
        for record in records {
            append(record.parent)
            append(UInt8(record.isFolder ? 1 : 0))
            let name = Array(record.name.utf8)
            append(UInt16(min(name.count, Int(UInt16.max))))
            data.append(contentsOf: name.prefix(Int(UInt16.max)))
            append(record.allocated)
            append(record.logical)
            append(record.files)
        }
        return data
    }

    static func decode(_ data: Data) throws -> UsageSnapshot {
        struct Damaged: Error {}
        let bytes = [UInt8](data)
        var offset = 0
        func read<T: FixedWidthInteger>(_: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard offset + size <= bytes.count else { throw Damaged() }
            var value: T = 0
            withUnsafeMutableBytes(of: &value) { $0.copyBytes(from: bytes[offset..<(offset + size)]) }
            offset += size
            return T(littleEndian: value)
        }
        guard bytes.count >= magic.count, Array(bytes[0..<magic.count]) == magic else { throw Damaged() }
        offset = magic.count
        let date = Date(timeIntervalSince1970: TimeInterval(try read(Int64.self)) / 1000)
        let count = Int(try read(UInt32.self))
        var records: [Record] = []
        records.reserveCapacity(count)
        for _ in 0..<count {
            let parent = try read(Int32.self)
            let isFolder = try read(UInt8.self) == 1
            let length = Int(try read(UInt16.self))
            guard offset + length <= bytes.count else { throw Damaged() }
            let name = String(decoding: bytes[offset..<(offset + length)], as: UTF8.self)
            offset += length
            records.append(Record(parent: parent, isFolder: isFolder, name: name, allocated: try read(Int64.self),
                                  logical: try read(Int64.self), files: try read(Int32.self)))
        }
        return UsageSnapshot(date: date, records: records)
    }
}

/// Saved scans in "<data folder>/Disk Usage/<folder key>/<date>.basilusage".
public struct UsageSnapshotStore: Sendable {
    public let folder: URL
    public static let kept = 10

    public init(folder: URL) { self.folder = folder }

    /// One folder per scanned place, named by a hash of its address.
    func folder(for root: VFSPath) -> URL {
        let key = SHA256.hash(data: Data(root.description.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(key, isDirectory: true)
    }

    /// Saved scans of `root`, newest first.
    public func list(for root: VFSPath) -> [UsageSnapshot.Info] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder(for: root), includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url -> UsageSnapshot.Info? in
            guard url.pathExtension == "basilusage", let ms = Int64(url.deletingPathExtension().lastPathComponent) else { return nil }
            return UsageSnapshot.Info(url: url, date: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
        }.sorted { $0.date > $1.date }
    }

    /// Saves a scan and drops the oldest beyond the last 10.
    public func save(_ tree: UsageTree) throws {
        let snapshot = UsageSnapshot(tree: tree)
        let directory = folder(for: tree.root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try (snapshot.encoded() as NSData).compressed(using: .lzfse) as Data
        let name = "\(Int64(tree.scannedAt.timeIntervalSince1970 * 1000)).basilusage"
        try data.write(to: directory.appendingPathComponent(name), options: .atomic)
        for old in list(for: tree.root).dropFirst(Self.kept) { try? FileManager.default.removeItem(at: old.url) }
    }

    public func load(_ info: UsageSnapshot.Info) throws -> UsageSnapshot {
        let data = try (Data(contentsOf: info.url) as NSData).decompressed(using: .lzfse) as Data
        return try UsageSnapshot.decode(data)
    }

    public func delete(_ info: UsageSnapshot.Info) { try? FileManager.default.removeItem(at: info.url) }

    /// How many saved scans there are and their size on disk.
    public func totals() -> (count: Int, bytes: Int64) {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]) else { return (0, 0) }
        var count = 0
        var bytes: Int64 = 0
        for case let url as URL in walker where url.pathExtension == "basilusage" {
            count += 1
            bytes += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return (count, bytes)
    }

    public func deleteAll() { try? FileManager.default.removeItem(at: folder) }
}

/// What changed in one folder or large file since a saved scan.
public struct UsageChange: Sendable, Identifiable {
    /// The node now, nil when it is gone.
    public let index: Int32?
    /// Below the scanned folder ("Library/Caches").
    public let relativePath: String
    public let isFolder: Bool
    /// nil: new since then.
    public let before: Int64?
    /// nil: gone since then.
    public let after: Int64?
    public var delta: Int64 { (after ?? 0) - (before ?? 0) }
    public var id: String { relativePath }
}

extension UsageSnapshot {
    /// The changes that explain the growth or shrinking: a folder is listed when it changed by
    /// at least `minimum` and its own changed children do not explain at least half of that,
    /// so "Library grew because Caches grew" lists Caches, not both. Largest change first.
    public func changes(in tree: UsageTree, mode: UsageSizeMode, minimum: Int64) -> [UsageChange] {
        var result: [UsageChange] = []

        /// Returns the change of a node (or a gone record) after visiting below it.
        func visit(node: Int32?, record: Int32?, relative: String) -> Int64 {
            let after = node.map { tree[$0].size(mode) }
            let before = record.map { size($0, mode) }
            let delta = (after ?? 0) - (before ?? 0)
            let isFolder = node.map { tree[$0].kind == .folder } ?? record.map { records[Int($0)].isFolder } ?? false
            // Folders whose size did not change much need no closer look.
            var explained: Int64 = 0
            if isFolder, abs(delta) >= minimum || (node != nil && record == nil) || (node == nil && record != nil) {
                var seen: Set<String> = []
                if let node {
                    for child in tree.children(node) {
                        let value = tree[child]
                        let name = tree.name(child)
                        let old = record.flatMap { children[$0]?[name] }
                        let isBig = value.kind == .folder || max(value.allocated, value.logical) >= Self.minimumFileSize
                        guard isBig || old != nil else { continue }
                        seen.insert(name)
                        let path = relative.isEmpty ? name : relative + "/" + name
                        let d = visit(node: child, record: old, relative: path)
                        if abs(d) >= minimum, (d > 0) == (delta > 0) { explained += d }
                    }
                }
                if let record, let old = children[record] {
                    for (name, child) in old where !seen.contains(name) {
                        let path = relative.isEmpty ? name : relative + "/" + name
                        let d = visit(node: nil, record: child, relative: path)
                        if abs(d) >= minimum, (d > 0) == (delta > 0) { explained += d }
                    }
                }
            }
            if !relative.isEmpty, abs(delta) >= minimum, abs(explained) * 2 < abs(delta) {
                result.append(UsageChange(index: node, relativePath: relative, isFolder: isFolder, before: before, after: after))
            }
            return delta
        }

        _ = visit(node: 0, record: 0, relative: "")
        return result.sorted { abs($0.delta) != abs($1.delta) ? abs($0.delta) > abs($1.delta) : $0.relativePath < $1.relativePath }
    }

    /// The root's size then.
    public func total(_ mode: UsageSizeMode) -> Int64 { records.isEmpty ? 0 : size(0, mode) }
}
