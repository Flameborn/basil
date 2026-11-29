import DiskArbitration
import Foundation

/// The mounted volume a folder is on, for Eject (Cmd+Shift+E).
public struct MountedVolumeInfo: Sendable, Equatable {
    /// Where it is mounted ("/Volumes/KINGSTON").
    public let mountPoint: String
    /// The name Finder shows ("KINGSTON").
    public let name: String
    /// False for network volumes (SMB, NFS, AFP, WebDAV).
    public let isLocal: Bool

    /// The startup disk and the system's own volumes (/System/Volumes/Data holds the home
    /// folders) can't be ejected.
    public var isStartupDisk: Bool {
        mountPoint == "/" || mountPoint.hasPrefix("/System/Volumes/")
    }

    /// Whether `path` is on this volume.
    public func contains(_ path: String) -> Bool {
        path == mountPoint || path.hasPrefix(mountPoint.hasSuffix("/") ? mountPoint : mountPoint + "/")
    }

    /// The volume `path` (or the nearest folder above it that exists) is on.
    public static func containing(_ path: String) -> MountedVolumeInfo? {
        var current = path
        var info = statfs()
        while statfs(current, &info) != 0 {
            let parent = (current as NSString).deletingLastPathComponent
            guard parent != current, !parent.isEmpty else { return nil }
            current = parent
        }
        let mountPoint = withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let url = URL(fileURLWithPath: mountPoint, isDirectory: true)
        let name = (try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName)
            ?? (mountPoint == "/" ? "Startup disk" : (mountPoint as NSString).lastPathComponent)
        return MountedVolumeInfo(mountPoint: mountPoint, name: name, isLocal: info.f_flags & UInt32(MNT_LOCAL) != 0)
    }
}

/// Ejects volumes like Finder: a disk whose only mounted volume is this one is ejected whole
/// (it can then be unplugged); a volume that shares its disk with other mounted volumes is only
/// unmounted, so the others stay; network volumes are unmounted.
public enum VolumeEject {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    public static func eject(_ volume: MountedVolumeInfo) async throws {
        var options: FileManager.UnmountOptions = [.withoutUI]
        if volume.isLocal, isOnlyMountedVolumeOfItsDisk(volume.mountPoint) {
            options.insert(.allPartitionsAndEjectDisk)
        }
        let url = URL(fileURLWithPath: volume.mountPoint, isDirectory: true)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            FileManager.default.unmountVolume(at: url, options: options) { error in
                if let error {
                    continuation.resume(throwing: Failure(description: reason(error)))
                } else {
                    continuation.resume()
                }
            }
        }
    }

    /// The system's message without the trailing period, so it can go into a sentence.
    private static func reason(_ error: Error) -> String {
        let text = (error as NSError).localizedDescription
        return text.hasSuffix(".") ? String(text.dropLast()) : text
    }

    /// Whether no other mounted volume is on the same whole disk (for APFS, the same container).
    static func isOnlyMountedVolumeOfItsDisk(_ mountPoint: String) -> Bool {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let whole = wholeDisk(of: mountPoint, session: session) else { return false }
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return false }
        var mounts = Array<statfs>(repeating: statfs(), count: Int(count))
        let filled = mounts.withUnsafeMutableBufferPointer {
            getfsstat($0.baseAddress, Int32($0.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        }
        for mount in mounts.prefix(Int(max(0, filled))) {
            let other = withUnsafeBytes(of: mount.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard other != mountPoint, mount.f_flags & UInt32(MNT_LOCAL) != 0 else { continue }
            if wholeDisk(of: other, session: session) == whole { return false }
        }
        return true
    }

    private static func wholeDisk(of mountPoint: String, session: DASession) -> String? {
        let url = URL(fileURLWithPath: mountPoint, isDirectory: true) as CFURL
        guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url),
              let whole = DADiskCopyWholeDisk(disk),
              let name = DADiskGetBSDName(whole) else { return nil }
        return String(cString: name)
    }
}
