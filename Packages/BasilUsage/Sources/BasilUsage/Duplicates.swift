import BasilCore
import BasilVFS
import BLAKE3
import Foundation
import Synchronization

/// Files with the same content.
public struct DuplicateGroup: Sendable, Identifiable {
    public let id: Int
    /// Each file's length.
    public let size: Int64
    /// Oldest first.
    public var files: [Int32]
    /// Bytes deleting each file would free (blocks no clone shares), where known.
    public var privateSizes: [Int32: Int64] = [:]

    /// What deleting every copy but one would free: the private sizes of all but the one with
    /// the most (copies that are APFS clones of each other free nothing).
    public func freeable(in tree: UsageTree) -> Int64 {
        let live = files.filter { !tree.isGone($0) }
        guard live.count > 1 else { return 0 }
        let sizes = live.map { privateSizes[$0] ?? tree[$0].privateSize }
        return sizes.reduce(0, +) - (sizes.max() ?? 0)
    }

    /// Whether the copies share their blocks (APFS clones): deleting one frees nothing.
    public func isCloned(in tree: UsageTree) -> Bool {
        freeable(in: tree) == 0 && liveFiles(in: tree).count > 1
    }

    public func liveFiles(in tree: UsageTree) -> [Int32] { files.filter { !tree.isGone($0) } }
}

public struct DuplicateProgress: Sendable, Equatable {
    public var bytesRead: Int64 = 0
    public var bytesToRead: Int64 = 0
    public var groups = 0
}

/// Finds files with the same content: same length, then the same BLAKE3 hash of the first 64 KB,
/// then of the whole file. Another name of a hard-linked file is not a copy and is left out.
public enum DuplicateFinder {
    static let headLength = 64 * 1024
    static let chunk = 1024 * 1024

    public static func find(in tree: UsageTree, minimumSize: Int64, registry: ProviderRegistry,
                            progress: @escaping @Sendable (DuplicateProgress) -> Void = { _ in }) async throws -> [DuplicateGroup] {
        var bySize: [Int64: [Int32]] = [:]
        for file in tree.files() {
            let node = tree[file]
            guard node.logical >= max(minimumSize, 1), !node.flags.contains(.hardLinkCopy) else { continue }
            bySize[node.logical, default: []].append(file)
        }
        let candidates = bySize.filter { $0.value.count > 1 }
        let paths: [Int32: VFSPath] = Dictionary(uniqueKeysWithValues: candidates.values.joined().map { ($0, tree.path($0)) })
        let state = ProgressState(progress)
        state.total(candidates.reduce(0) { $0 + Int64($1.value.count) * min($1.key, Int64(headLength)) })

        // Stage 1: the first 64 KB.
        var groups: [(size: Int64, files: [Int32])] = []
        for (size, files) in candidates {
            let heads = try await hash(files, paths: paths, length: min(size, Int64(headLength)), registry: registry, state: state)
            groups += regroup(files, heads).map { (size, $0) }
        }
        // Stage 2: whole files longer than what was read.
        let longer = groups.filter { $0.size > Int64(headLength) }
        state.total(longer.reduce(0) { $0 + Int64($1.files.count) * $1.size })
        var result: [DuplicateGroup] = []
        for group in groups where group.size <= Int64(headLength) {
            result.append(DuplicateGroup(id: result.count, size: group.size, files: group.files))
        }
        for group in longer {
            let full = try await hash(group.files, paths: paths, length: group.size, registry: registry, state: state)
            for same in regroup(group.files, full) {
                result.append(DuplicateGroup(id: result.count, size: group.size, files: same))
                state.foundGroup()
            }
        }
        for i in result.indices {
            // The scan asks only files of 1 MB or more for their private size.
            for file in result[i].files {
                guard let path = paths[file], let local = registry.localPath(of: path)?.path,
                      let size = LocalScan.privateSize(local) else { continue }
                result[i].privateSizes[file] = min(size, tree[file].allocated)
            }
            result[i].files.sort { a, b in
                let da = tree[a].modified, db = tree[b].modified
                return da != db ? da < db : tree.relativePath(a) < tree.relativePath(b)
            }
        }
        return result.sorted { a, b in
            let fa = a.freeable(in: tree), fb = b.freeable(in: tree)
            return fa != fb ? fa > fb : a.size > b.size
        }
    }

    /// Groups of two or more files with the same hash (files that could not be read are left out).
    static func regroup(_ files: [Int32], _ hashes: [Int32: BLAKE3Digest]) -> [[Int32]] {
        var by: [BLAKE3Digest: [Int32]] = [:]
        for file in files {
            if let digest = hashes[file] { by[digest, default: []].append(file) }
        }
        return by.values.filter { $0.count > 1 }.map { $0.sorted() }
    }

    /// Hashes the first `length` bytes of each file, four files at a time.
    static func hash(_ files: [Int32], paths: [Int32: VFSPath], length: Int64, registry: ProviderRegistry,
                     state: ProgressState) async throws -> [Int32: BLAKE3Digest] {
        var result: [Int32: BLAKE3Digest] = [:]
        var start = 0
        while start < files.count {
            try Task.checkCancellation()
            let part = files[start..<min(files.count, start + 4)]
            try await withThrowingTaskGroup(of: (Int32, BLAKE3Digest?).self) { group in
                for file in part {
                    guard let path = paths[file] else { continue }
                    group.addTask {
                        do {
                            return (file, try await digest(of: path, length: length, registry: registry, state: state))
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            return (file, nil)
                        }
                    }
                }
                for try await (file, digest) in group {
                    if let digest { result[file] = digest }
                }
            }
            start += 4
        }
        return result
    }

    static func digest(of path: VFSPath, length: Int64, registry: ProviderRegistry, state: ProgressState) async throws -> BLAKE3Digest {
        if let local = registry.localPath(of: path)?.path {
            return try await Task.detached(priority: .userInitiated) {
                let fd = open(local, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                defer { close(fd) }
                _ = fcntl(fd, F_NOCACHE, 1)
                var hasher = BLAKE3Hasher()
                let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
                defer { buffer.deallocate() }
                var done: Int64 = 0
                while done < length {
                    try Task.checkCancellation()
                    let want = Int(min(Int64(chunk), length - done))
                    let got = pread(fd, buffer, want, off_t(done))
                    if got < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    if got == 0 { throw POSIXError(.EIO) } // Shorter than listed: changed meanwhile.
                    hasher.update(UnsafeRawBufferPointer(start: buffer, count: got))
                    done += Int64(got)
                    state.read(Int64(got))
                }
                return hasher.finalize()
            }.value
        }
        let provider = try registry.writableProvider(for: path.location)
        let file = try await provider.openForReading(path, bypassCache: false)
        var hasher = BLAKE3Hasher()
        var done: Int64 = 0
        do {
            while done < length {
                try Task.checkCancellation()
                let data = try await file.read(at: done, count: Int(min(Int64(chunk), length - done)))
                if data.isEmpty { throw VFSError.failed("shorter than listed") }
                data.withUnsafeBytes { hasher.update($0) }
                done += Int64(data.count)
                state.read(Int64(data.count))
            }
        } catch {
            await file.close()
            throw error
        }
        await file.close()
        return hasher.finalize()
    }
}

final class ProgressState: Sendable {
    private let state = Mutex<(progress: DuplicateProgress, last: ContinuousClock.Instant)>((DuplicateProgress(), .now))
    private let report: @Sendable (DuplicateProgress) -> Void

    init(_ report: @escaping @Sendable (DuplicateProgress) -> Void) { self.report = report }

    func total(_ bytes: Int64) {
        let now = state.withLock { state in
            state.progress.bytesToRead = bytes
            state.progress.bytesRead = 0
            return state.progress
        }
        report(now)
    }

    func read(_ bytes: Int64) {
        let due: DuplicateProgress? = state.withLock { state in
            state.progress.bytesRead += bytes
            let now = ContinuousClock.now
            guard now - state.last >= .milliseconds(200) else { return nil }
            state.last = now
            return state.progress
        }
        if let due { report(due) }
    }

    func foundGroup() { state.withLock { $0.progress.groups += 1 } }
}
