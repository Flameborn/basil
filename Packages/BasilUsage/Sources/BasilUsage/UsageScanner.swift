import BasilCore
import BasilVFS
import Darwin
import Foundation
import Synchronization

private func ag<T: BinaryInteger>(_ value: T) -> attrgroup_t { attrgroup_t(truncatingIfNeeded: value) }

/// How far a scan has come, for the status line.
public struct UsageScanProgress: Sendable, Equatable {
    public var items = 0
    public var bytes: Int64 = 0
    /// A folder being listed now ("Library/Caches"), below the root.
    public var folder = ""
}

/// Scans a folder tree into a `UsageTree`. Local folders (and mounted shares) are listed with
/// getattrlistbulk, many folders at a time, with allocated and private sizes and hard links; other
/// places through their provider. A scan stays on the volume it starts on: other volumes mounted
/// below are entries of their own and are not entered. The startup disk's system and data volumes
/// count as one.
public enum UsageScanner {
    /// `progress` is called from other threads, at most about ten times a second.
    public static func scan(_ root: VFSPath, registry: ProviderRegistry,
                            progress: @escaping @Sendable (UsageScanProgress) -> Void = { _ in }) async throws -> UsageTree {
        if let local = registry.localPath(of: root)?.path {
            let cancelled = Mutex(false)
            let work = Task.detached(priority: .userInitiated) {
                try LocalScan(rootPath: local, root: root, isCancelled: { cancelled.withLock { $0 } }, progress: progress).run()
            }
            return try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                cancelled.withLock { $0 = true }
            }
        }
        let provider = try registry.provider(for: root.location)
        return try await ProviderScan(root: root, provider: provider, progress: progress).run()
    }

    /// Scans with `provider` (for example the administrator provider), whatever the root's location.
    public static func scan(_ root: VFSPath, through provider: any FileSystemProvider, tree treeRoot: VFSPath,
                            progress: @escaping @Sendable (UsageScanProgress) -> Void = { _ in }) async throws -> UsageTree {
        try await ProviderScan(root: root, provider: provider, treeRoot: treeRoot, progress: progress).run()
    }
}

/// Calls `progress` at most every 100 ms.
final class ProgressThrottle: Sendable {
    private let state = Mutex((last: ContinuousClock.now, progress: UsageScanProgress()))
    private let report: @Sendable (UsageScanProgress) -> Void

    init(_ report: @escaping @Sendable (UsageScanProgress) -> Void) { self.report = report }

    func add(items: Int, bytes: Int64, folder: String) {
        let due: UsageScanProgress? = state.withLock { state in
            state.progress.items += items
            state.progress.bytes += bytes
            let now = ContinuousClock.now
            guard now - state.last >= .milliseconds(100) else { return nil }
            state.last = now
            state.progress.folder = folder
            return state.progress
        }
        if let due { report(due) }
    }
}

// MARK: Local

struct LocalScan {
    let rootPath: String
    let root: VFSPath
    let isCancelled: @Sendable () -> Bool
    let progress: @Sendable (UsageScanProgress) -> Void

    /// The data volume a second time below the system volume.
    static let dataVolume = "/System/Volumes/Data"

    func run() throws -> UsageTree {
        var info = Darwin.stat()
        guard lstat(rootPath, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT) }
        var devices: Set<Int32> = [info.st_dev]
        var boot: Set<Int32> = []
        for path in ["/", Self.dataVolume] {
            var other = Darwin.stat()
            if lstat(path, &other) == 0 { boot.insert(other.st_dev) }
        }
        if boot.contains(info.st_dev) { devices.formUnion(boot) }
        let insideData = rootPath == Self.dataVolume || rootPath.hasPrefix(Self.dataVolume + "/")
        let skipped: Set<String> = insideData ? [] : [Self.dataVolume, "/.vol"]

        var tree = UsageTree(root: root, knowsAllocation: true)
        tree.addRoot(name: root.isRoot ? rootPath : root.name)
        let throttle = ProgressThrottle(progress)
        var level: [(index: Int32, path: String, relative: String)] = [(0, rootPath, "")]
        var seenLinks: Set<UInt64> = []
        while !level.isEmpty {
            if isCancelled() { throw CancellationError() }
            let listed = listAll(level, throttle: throttle)
            var next: [(index: Int32, path: String, relative: String)] = []
            for (position, folder) in level.enumerated() {
                guard case .success(var entries) = listed[position] else {
                    if position == 0, folder.index == 0, case .failure(let error) = listed[position] { throw error }
                    tree.markUnreadable(folder.index)
                    continue
                }
                var mountPoints: [Int] = []
                entries.removeAll { entry in
                    entry.kind == .folder && skipped.contains(Self.join(folder.path, entry.name))
                }
                for i in entries.indices {
                    if entries[i].kind == .folder, !devices.contains(entries[i].device) {
                        entries[i].kind = .volume
                        mountPoints.append(i)
                    } else if entries[i].kind == .file, entries[i].linkCount > 1 {
                        // Hard links: the first name seen carries the space.
                        if !seenLinks.insert(entries[i].fileID).inserted {
                            entries[i].flags.insert(.hardLinkCopy)
                            entries[i].allocated = 0
                            entries[i].privateSize = 0
                        }
                    }
                }
                let range = tree.setChildren(of: folder.index, entries)
                for i in mountPoints {
                    var fs = statfs()
                    let path = Self.join(folder.path, entries[i].name)
                    if statfs(path, &fs) == 0 {
                        tree.setVolumeUsed(range.lowerBound + Int32(i), Int64(fs.f_blocks - fs.f_bfree) * Int64(fs.f_bsize))
                    }
                }
                for (offset, entry) in entries.enumerated() where entry.kind == .folder {
                    let name = entry.name
                    next.append((range.lowerBound + Int32(offset), Self.join(folder.path, name),
                                 folder.relative.isEmpty ? name : folder.relative + "/" + name))
                }
            }
            level = next
        }
        tree.computeTotals()
        return tree
    }

    /// A file's private size, nil where the file system does not know it.
    static func privateSize(_ path: String) -> Int64? {
        var attrs = attrlist()
        attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = ag(ATTR_CMN_RETURNED_ATTRS)
        attrs.forkattr = ag(ATTR_CMNEXT_PRIVATESIZE)
        var buffer = (UInt32(0), attribute_set_t(), off_t(0), off_t(0))
        let status = withUnsafeMutableBytes(of: &buffer) { raw in
            getattrlist(path, &attrs, raw.baseAddress, raw.count, UInt32(FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED))
        }
        guard status == 0 else { return nil }
        return withUnsafeBytes(of: &buffer) { raw in
            let base = raw.baseAddress!
            let returned = (base + 4).loadUnaligned(as: attribute_set_t.self)
            guard returned.forkattr & ag(ATTR_CMNEXT_PRIVATESIZE) != 0 else { return nil }
            return (base + 4 + MemoryLayout<attribute_set_t>.size).loadUnaligned(as: off_t.self)
        }
    }

    static func join(_ folder: String, _ name: String) -> String { folder == "/" ? "/" + name : folder + "/" + name }

    private func listAll(_ folders: [(index: Int32, path: String, relative: String)],
                         throttle: ProgressThrottle) -> [Result<[ScanEntry], Error>] {
        let results = Mutex([Result<[ScanEntry], Error>](repeating: .success([]), count: folders.count))
        let chunk = max(1, folders.count / 64)
        DispatchQueue.concurrentPerform(iterations: (folders.count + chunk - 1) / chunk) { part in
            let range = (part * chunk)..<min(folders.count, (part + 1) * chunk)
            for i in range {
                if isCancelled() { return }
                let result = Result { try Self.list(folders[i].path) }
                if case .success(let entries) = result {
                    throttle.add(items: entries.count, bytes: entries.reduce(0) { $0 + $1.allocated }, folder: folders[i].relative)
                }
                results.withLock { $0[i] = result }
            }
        }
        return results.withLock { $0 }
    }

    /// One folder's entries.
    static func list(_ folder: String) throws -> [ScanEntry] {
        let fd = open(folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var attrs = attrlist()
        attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = ag(ATTR_CMN_RETURNED_ATTRS) | ag(ATTR_CMN_ERROR) | ag(ATTR_CMN_NAME) | ag(ATTR_CMN_DEVID)
            | ag(ATTR_CMN_OBJTYPE) | ag(ATTR_CMN_MODTIME) | ag(ATTR_CMN_FLAGS) | ag(ATTR_CMN_FILEID) | ag(ATTR_CMN_ADDEDTIME)
        attrs.fileattr = ag(ATTR_FILE_LINKCOUNT) | ag(ATTR_FILE_ALLOCSIZE) | ag(ATTR_FILE_DATALENGTH)
        let size = 256 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        var result: [ScanEntry] = []
        while true {
            // Without FSOPT_PACK_INVAL_ATTRS: an attribute is in the buffer exactly when its
            // returned bit is set (folders have no file attributes, other file systems no private size).
            let count = getattrlistbulk(fd, &attrs, buffer, size, UInt64(FSOPT_ATTR_CMN_EXTENDED))
            if count < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if count == 0 { break }
            var entry = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                if let parsed = parse(entry) { result.append(parsed) }
                entry += length
            }
        }
        return result
    }

    static func parse(_ entry: UnsafeRawPointer) -> ScanEntry? {
        var p = entry + MemoryLayout<UInt32>.size
        let returned = p.loadUnaligned(as: attribute_set_t.self)
        p += MemoryLayout<attribute_set_t>.size
        func has<T: BinaryInteger>(_ bit: T) -> Bool { returned.commonattr & ag(bit) != 0 }
        if has(ATTR_CMN_ERROR) {
            let error = p.loadUnaligned(as: UInt32.self)
            p += MemoryLayout<UInt32>.size
            if error != 0 { return nil }
        }
        guard has(ATTR_CMN_NAME) else { return nil }
        let ref = p.loadUnaligned(as: attrreference_t.self)
        let name = String(cString: (p + Int(ref.attr_dataoffset)).assumingMemoryBound(to: CChar.self))
        p += MemoryLayout<attrreference_t>.size
        var entryValue = ScanEntry(name: name, kind: .other)
        if has(ATTR_CMN_DEVID) {
            entryValue.device = p.loadUnaligned(as: dev_t.self)
            p += MemoryLayout<dev_t>.size
        }
        var type = fsobj_type_t(VNON.rawValue)
        if has(ATTR_CMN_OBJTYPE) {
            type = p.loadUnaligned(as: fsobj_type_t.self)
            p += MemoryLayout<fsobj_type_t>.size
        }
        if has(ATTR_CMN_MODTIME) {
            entryValue.modified = seconds(p.loadUnaligned(as: timespec.self))
            p += MemoryLayout<timespec>.size
        }
        var flags: UInt32 = 0
        if has(ATTR_CMN_FLAGS) {
            flags = p.loadUnaligned(as: UInt32.self)
            p += MemoryLayout<UInt32>.size
        }
        if has(ATTR_CMN_FILEID) {
            entryValue.fileID = p.loadUnaligned(as: UInt64.self)
            p += MemoryLayout<UInt64>.size
        }
        if has(ATTR_CMN_ADDEDTIME) {
            entryValue.added = seconds(p.loadUnaligned(as: timespec.self))
            p += MemoryLayout<timespec>.size
        }
        let file = returned.fileattr
        if file & ag(ATTR_FILE_LINKCOUNT) != 0 {
            entryValue.linkCount = p.loadUnaligned(as: UInt32.self)
            p += MemoryLayout<UInt32>.size
        }
        var allocated: Int64 = 0, length: Int64 = 0
        var hasAllocation = false
        if file & ag(ATTR_FILE_ALLOCSIZE) != 0 {
            allocated = p.loadUnaligned(as: off_t.self)
            hasAllocation = true
            p += MemoryLayout<off_t>.size
        }
        if file & ag(ATTR_FILE_DATALENGTH) != 0 {
            length = p.loadUnaligned(as: off_t.self)
            p += MemoryLayout<off_t>.size
        }
        var privateSize: Int64?
        if returned.forkattr & ag(ATTR_CMNEXT_PRIVATESIZE) != 0 {
            privateSize = p.loadUnaligned(as: off_t.self)
            p += MemoryLayout<off_t>.size
        }
        entryValue.kind = switch type {
        case fsobj_type_t(VREG.rawValue): .file
        case fsobj_type_t(VDIR.rawValue): .folder
        case fsobj_type_t(VLNK.rawValue): .symlink
        default: .other
        }
        if name.hasPrefix(".") || flags & UInt32(UF_HIDDEN) != 0 { entryValue.flags.insert(.hidden) }
        switch entryValue.kind {
        case .file, .symlink, .other:
            entryValue.logical = length
            entryValue.allocated = hasAllocation ? allocated : length
            let free = min(privateSize ?? entryValue.allocated, entryValue.allocated)
            entryValue.privateSize = free
            if entryValue.kind == .file, free < entryValue.allocated { entryValue.flags.insert(.shared) }
        case .folder:
            if Packages.isPackage(name) { entryValue.flags.insert(.package) }
        case .volume:
            break
        }
        return entryValue
    }

    static func seconds(_ time: timespec) -> UInt32 { time.tv_sec <= 0 ? 0 : UInt32(clamping: time.tv_sec) }
}

// MARK: Through a provider

struct ProviderScan {
    let root: VFSPath
    let provider: any FileSystemProvider
    /// The root the tree names (the administrator provider lists `.localAdministrator` paths for a local tree).
    var treeRoot: VFSPath?
    let progress: @Sendable (UsageScanProgress) -> Void

    init(root: VFSPath, provider: any FileSystemProvider, treeRoot: VFSPath? = nil,
         progress: @escaping @Sendable (UsageScanProgress) -> Void) {
        self.root = root
        self.provider = provider
        self.treeRoot = treeRoot
        self.progress = progress
    }

    func run() async throws -> UsageTree {
        var tree = UsageTree(root: treeRoot ?? root, knowsAllocation: false)
        tree.addRoot(name: root.isRoot ? root.description : root.name)
        let throttle = ProgressThrottle(progress)
        var level: [(index: Int32, path: VFSPath, relative: String)] = [(0, root, "")]
        let provider = provider
        while !level.isEmpty {
            try Task.checkCancellation()
            // A few folders at a time: servers answer slowly but do not like many requests at once.
            var listed = [Result<[FileItem], Error>](repeating: .success([]), count: level.count)
            var start = 0
            while start < level.count {
                let end = min(level.count, start + 8)
                try await withThrowingTaskGroup(of: (Int, Result<[FileItem], Error>).self) { group in
                    for i in start..<end {
                        let folder = level[i]
                        group.addTask {
                            do {
                                var items: [FileItem] = []
                                for try await batch in provider.list(folder.path) { items += batch }
                                throttle.add(items: items.count, bytes: items.reduce(0) { $0 + ($1.size ?? 0) }, folder: folder.relative)
                                return (i, .success(items))
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                return (i, .failure(error))
                            }
                        }
                    }
                    for try await (i, result) in group { listed[i] = result }
                }
                start = end
            }
            var next: [(index: Int32, path: VFSPath, relative: String)] = []
            for (position, folder) in level.enumerated() {
                guard case .success(let items) = listed[position] else {
                    if folder.index == 0, case .failure(let error) = listed[position] { throw error }
                    tree.markUnreadable(folder.index)
                    continue
                }
                let entries = items.map(Self.entry)
                let range = tree.setChildren(of: folder.index, entries)
                for (offset, item) in items.enumerated() where entries[offset].kind == .folder {
                    next.append((range.lowerBound + Int32(offset), item.path,
                                 folder.relative.isEmpty ? item.name : folder.relative + "/" + item.name))
                }
            }
            level = next
        }
        tree.computeTotals()
        return tree
    }

    static func entry(_ item: FileItem) -> ScanEntry {
        var entry = ScanEntry(name: item.name, kind: .other)
        switch item.kind {
        case .file: entry.kind = .file
        case .directory: entry.kind = .folder
        case .symlink: entry.kind = .symlink
        case .other: entry.kind = .other
        }
        if entry.kind != .folder {
            let size = max(item.size ?? 0, 0)
            entry.logical = size
            entry.allocated = size
            entry.privateSize = size
        } else if Packages.isPackage(item.name) {
            entry.flags.insert(.package)
        }
        if item.isHidden { entry.flags.insert(.hidden) }
        if let modified = item.modified { entry.modified = UInt32(clamping: Int64(max(0, modified.timeIntervalSince1970))) }
        return entry
    }
}
