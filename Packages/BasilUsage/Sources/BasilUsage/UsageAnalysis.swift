import BasilCore
import Foundation

/// Space by file kind, and by extension inside each kind.
public struct KindTotal: Sendable, Identifiable {
    public struct Extension: Sendable, Identifiable {
        /// Lowercased, "" for files without one.
        public let ext: String
        public var bytes: Int64
        public var files: Int
        public var id: String { ext }
    }

    public let kind: FileKind
    public var bytes: Int64
    public var files: Int
    /// Largest first.
    public var extensions: [Extension]
    public var id: Int { kind.rawValue }
}

extension UsageTree {
    /// The kind of a node, for colours: files by extension, apps and other packages by theirs,
    /// folders `nil`.
    public func kind(of index: Int32) -> FileKind? {
        let node = nodes[Int(index)]
        switch node.kind {
        case .file: return FileKind.of(extension: fileExtension(index))
        case .folder: return node.flags.contains(.package) ? FileKind.of(extension: fileExtension(index)) : nil
        case .symlink, .other, .volume: return .system
        }
    }

    /// Indices of every live file below `folder` (the root by default), in storage order.
    public func files(below folder: Int32 = 0) -> [Int32] {
        var result: [Int32] = []
        var pending: [Int32] = [folder]
        while let current = pending.popLast() {
            for child in children(current) {
                switch nodes[Int(child)].kind {
                case .folder: pending.append(child)
                case .file: result.append(child)
                default: break
                }
            }
        }
        return result
    }

    /// The largest files, largest first, optionally of one kind or extension.
    public func largestFiles(limit: Int, by mode: UsageSizeMode, kind: FileKind? = nil, ext: String? = nil) -> [Int32] {
        let gone = goneMask()
        var candidates: [Int32] = []
        candidates.reserveCapacity(min(nodes.count, 100_000))
        // A running threshold keeps the candidate list small: sort and trim when it doubles.
        var threshold: Int64 = -1
        for i in nodes.indices where !gone[i] && nodes[i].kind == .file {
            let size = nodes[i].size(mode)
            if size <= threshold { continue }
            if kind != nil || ext != nil {
                let e = fileExtension(Int32(i))
                if let ext, e != ext { continue }
                if let kind, FileKind.of(extension: e) != kind { continue }
            }
            candidates.append(Int32(i))
            if candidates.count >= limit * 2 + 1000 {
                candidates.sort { nodes[Int($0)].size(mode) > nodes[Int($1)].size(mode) }
                candidates.removeLast(candidates.count - limit)
                threshold = nodes[Int(candidates[limit - 1])].size(mode)
            }
        }
        candidates.sort { a, b in
            let sa = nodes[Int(a)].size(mode), sb = nodes[Int(b)].size(mode)
            return sa != sb ? sa > sb : a < b
        }
        return Array(candidates.prefix(limit))
    }

    /// Space by kind and extension, largest first.
    public func kindTotals(by mode: UsageSizeMode) -> [KindTotal] {
        let gone = goneMask()
        var byExt: [String: (bytes: Int64, files: Int)] = [:]
        for i in nodes.indices where !gone[i] && nodes[i].kind == .file {
            let ext = fileExtension(Int32(i))
            byExt[ext, default: (0, 0)].bytes += nodes[i].size(mode)
            byExt[ext, default: (0, 0)].files += 1
        }
        var kinds: [FileKind: KindTotal] = [:]
        for (ext, total) in byExt {
            let kind = FileKind.of(extension: ext)
            kinds[kind, default: KindTotal(kind: kind, bytes: 0, files: 0, extensions: [])].bytes += total.bytes
            kinds[kind, default: KindTotal(kind: kind, bytes: 0, files: 0, extensions: [])].files += total.files
            kinds[kind]?.extensions.append(.init(ext: ext, bytes: total.bytes, files: total.files))
        }
        return kinds.values.map { total in
            var sorted = total
            sorted.extensions.sort { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.ext < $1.ext }
            return sorted
        }.sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.kind.rawValue < $1.kind.rawValue }
    }

    /// Live nodes whose names are in `names` (folders only), not looking inside matches.
    func folders(named names: Set<String>, where accept: (Int32) -> Bool = { _ in true }) -> [Int32] {
        var result: [Int32] = []
        var pending: [Int32] = [0]
        while let folder = pending.popLast() {
            for child in children(folder) where nodes[Int(child)].kind == .folder {
                if names.contains(name(child)), accept(child) {
                    result.append(child)
                } else {
                    pending.append(child)
                }
            }
        }
        return result
    }

    /// The live files whose extension is in `extensions`, anywhere below `folder`.
    func files(withExtensions extensions: Set<String>, below folder: Int32) -> [Int32] {
        var result: [Int32] = []
        var pending: [Int32] = [folder]
        while let current = pending.popLast() {
            for child in children(current) {
                let node = nodes[Int(child)]
                if node.kind == .folder, !node.flags.contains(.package) {
                    pending.append(child)
                } else if extensions.contains(fileExtension(child)) {
                    result.append(child)
                }
            }
        }
        return result
    }
}
