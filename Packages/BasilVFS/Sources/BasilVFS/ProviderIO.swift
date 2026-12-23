import BasilCore
import Foundation

/// Identity and change state of an item, used by the copy engine to detect a source that
/// changed while it was being copied. Fields a provider can't supply are nil and compare equal.
public struct FileFingerprint: Equatable, Sendable, CustomStringConvertible {
    public enum Kind: Sendable, Equatable { case file, directory, symlink, other }

    public var kind: Kind
    public var size: Int64
    /// Modification time in nanoseconds since 1970.
    public var modifiedNanos: Int64?
    /// Status change time (ctime) in nanoseconds since 1970.
    public var changedNanos: Int64?
    public var fileID: UInt64?
    /// Device or volume the item lives on, when known.
    public var device: Int64?

    public init(kind: Kind, size: Int64, modifiedNanos: Int64? = nil, changedNanos: Int64? = nil,
                fileID: UInt64? = nil, device: Int64? = nil) {
        self.kind = kind
        self.size = size
        self.modifiedNanos = modifiedNanos
        self.changedNanos = changedNanos
        self.fileID = fileID
        self.device = device
    }

    public var description: String {
        "size \(size), mtime \(modifiedNanos.map(String.init) ?? "unknown"), ctime \(changedNanos.map(String.init) ?? "unknown"), id \(fileID.map(String.init) ?? "unknown")"
    }
}

/// Metadata the copy engine carries from source to destination. Providers fill what they have.
public struct FileMetadata: Sendable, Equatable {
    public var permissions: UInt16?
    public var modified: timespec?
    public var created: timespec?
    public var accessed: timespec?
    /// BSD file flags (UF_HIDDEN and so on). Applied after the item is in place.
    public var flags: UInt32?
    /// Extended attributes, including Finder tags and Finder info.
    public var extendedAttributes: [ExtendedAttribute]
    /// Access control list in acl_to_text form.
    public var acl: String?

    public struct ExtendedAttribute: Sendable, Equatable {
        public var name: String
        public var value: Data
        public init(name: String, value: Data) { self.name = name; self.value = value }
    }

    public init(permissions: UInt16? = nil, modified: timespec? = nil, created: timespec? = nil,
                accessed: timespec? = nil, flags: UInt32? = nil,
                extendedAttributes: [ExtendedAttribute] = [], acl: String? = nil) {
        self.permissions = permissions
        self.modified = modified
        self.created = created
        self.accessed = accessed
        self.flags = flags
        self.extendedAttributes = extendedAttributes
        self.acl = acl
    }

    public static func == (a: Self, b: Self) -> Bool {
        func eq(_ x: timespec?, _ y: timespec?) -> Bool {
            switch (x, y) {
            case (nil, nil): true
            case let (x?, y?): x.tv_sec == y.tv_sec && x.tv_nsec == y.tv_nsec
            default: false
            }
        }
        return a.permissions == b.permissions && eq(a.modified, b.modified) && eq(a.created, b.created)
            && eq(a.accessed, b.accessed) && a.flags == b.flags
            && a.extendedAttributes == b.extendedAttributes && a.acl == b.acl
    }
}

/// An open file for reading. Reads at explicit offsets, so one handle can serve a pipeline.
public protocol ReadableFile: Sendable {
    /// Reads up to `count` bytes at `offset`. Returns fewer bytes only at end of file.
    func read(at offset: Int64, count: Int) async throws -> Data
    func close() async
}

/// An open file for writing (the copy engine's partial file).
public protocol WritableFile: Sendable {
    var path: VFSPath { get }
    func write(_ data: Data, at offset: Int64) async throws
    func truncate(to length: Int64) async throws
    /// Flushes data and metadata to permanent storage (F_FULLFSYNC locally).
    func synchronize() async throws
    /// Applies metadata except flags (those go on after the file is renamed into place).
    /// Returns warnings for parts that could not be applied.
    func apply(_ metadata: FileMetadata) async throws -> [String]
    func close() async
}

/// Mutating and low-level calls used by operations. Providers without a capability throw
/// `VFSError.unsupported`; operations check `capabilities` before choosing a strategy.
public protocol WritableProvider: FileSystemProvider {
    /// Fingerprint of the item itself (a symlink is not followed).
    func fingerprint(of path: VFSPath) async throws -> FileFingerprint
    func metadata(of path: VFSPath) async throws -> FileMetadata
    /// Applies metadata to an item in place (directories and symlinks, and flags of files).
    func applyMetadata(_ metadata: FileMetadata, to path: VFSPath) async throws -> [String]
    /// Opaque identity of the volume holding `path`; equal values mean rename/clone can work between them.
    func volumeIdentifier(of path: VFSPath) async throws -> String?

    func openForReading(_ path: VFSPath, bypassCache: Bool) async throws -> any ReadableFile
    /// Creates a new file. Fails with `.alreadyExists` if anything is at `path`.
    func createFile(_ path: VFSPath) async throws -> any WritableFile
    /// The same, told how many bytes the copy engine expects to write (the source's size when
    /// the pass starts), so a provider can send a large file without keeping it first (OneDrive).
    func createFile(_ path: VFSPath, expectedSize: Int64?) async throws -> any WritableFile
    /// Renames within this provider. Without `replacing`, fails with `.alreadyExists` if the target exists.
    func rename(_ from: VFSPath, to: VFSPath, replacing: Bool) async throws
    /// Copy-on-write clone of a file (target must not exist). Throws `.unsupported` if the volume can't.
    func clone(_ from: VFSPath, to: VFSPath) async throws
    /// Removes a file, symlink or empty directory.
    func remove(_ path: VFSPath) async throws
    /// `remove` when the caller already knows from a listing whether the item is a folder, so
    /// the provider can skip looking it up (one request less per file on a network volume).
    /// The default calls `remove`.
    func remove(_ path: VFSPath, isDirectory: Bool) async throws
    func makeDirectory(_ path: VFSPath) async throws
    /// Flushes an existing file to permanent storage (used after a clone).
    func synchronize(_ path: VFSPath) async throws
    func readSymlink(_ path: VFSPath) async throws -> String
    func createSymlink(_ path: VFSPath, target: String) async throws
    /// Makes `path` a hard link to the existing file `existing` (same provider and volume).
    /// Default: `.unsupported`.
    func createHardLink(_ path: VFSPath, to existing: VFSPath) async throws
    /// Change Attributes: permissions, dates, hidden and locked flags, owner and group of one
    /// item (links are not followed). Default: permissions and dates through `applyMetadata`.
    func changeAttributes(_ path: VFSPath, _ change: AttributeChange) async throws
    /// The attributes Change Attributes shows. Default: from `metadata`.
    func currentAttributes(of path: VFSPath) async throws -> CurrentAttributes
    /// Largest chunk the engine should use with this provider, or nil for no limit.
    var maxTransferChunkSize: Int? { get }
    /// Moves an item (file or whole folder) to the trash. Requires the `.trash` capability.
    func trash(_ path: VFSPath) async throws
    /// True when `path` can be moved to the trash. Default: the `.trash` capability. A provider
    /// whose places differ answers per path (LocalProvider: not on network volumes such as SMB
    /// shares under /Volumes, which have no Trash, so F8 deletes permanently there).
    func canTrash(_ path: VFSPath) -> Bool
    /// Where this provider as a copy source falls short of the secure copy contract (changes it
    /// cannot see), in sentences for the queue log. Empty when it does not.
    var sourceCaveats: [String] { get }
    /// Throws, in words, when a file can never be created at `path` because of the place (the
    /// list of an S3 server's buckets), before the user has written anything. Creates nothing.
    func checkNewFile(at path: VFSPath) async throws
    /// True when a link to a folder (Google Drive's folder shortcuts) is copied as the folder it
    /// leads to, when it is the item being copied (F5 on it). Moves, deletes and links found
    /// inside copied folders still treat it as a link.
    var copiesFolderLinksAsFolders: Bool { get }
    /// The same as a copy target (no fsync, replacing that is not atomic).
    var destinationCaveats: [String] { get }
    /// For providers whose new files appear only whole, when committed (`WritableFile.apply` or
    /// `synchronize`), and replace an existing one at once (S3): a file written straight at its
    /// final name, replacing what is there only when `replacing`. Closing it before the commit
    /// leaves the old file as it was, and the engine never removes it. Nil (the default): the
    /// engine writes a partial file and renames it into place.
    func createFileInPlace(_ path: VFSPath, replacing: Bool) async throws -> (any WritableFile)?
    /// True when `remove` takes a folder with everything in it in one call (a plugin's share of
    /// several files). Deleting then hands it the folder instead of emptying it file by file.
    var removesFolderTrees: Bool { get }
}

extension WritableProvider {
    public var maxTransferChunkSize: Int? { nil }
    public var sourceCaveats: [String] { [] }
    public func checkNewFile(at path: VFSPath) async throws {}
    public var copiesFolderLinksAsFolders: Bool { false }
    public func createFile(_ path: VFSPath, expectedSize: Int64?) async throws -> any WritableFile { try await createFile(path) }
    public var destinationCaveats: [String] { [] }
    public func createFileInPlace(_ path: VFSPath, replacing: Bool) async throws -> (any WritableFile)? { nil }
    public var removesFolderTrees: Bool { false }
    public func remove(_ path: VFSPath, isDirectory: Bool) async throws { try await remove(path) }
    public func createHardLink(_ path: VFSPath, to existing: VFSPath) async throws {
        throw VFSError.unsupported("hard links")
    }
    public func changeAttributes(_ path: VFSPath, _ change: AttributeChange) async throws {
        try await changeAttributesThroughMetadata(path, change)
    }
    public func currentAttributes(of path: VFSPath) async throws -> CurrentAttributes {
        try await currentAttributesFromMetadata(of: path)
    }
    public func trash(_ path: VFSPath) async throws { throw VFSError.unsupported("moving to the Trash") }
    public func canTrash(_ path: VFSPath) -> Bool { capabilities.contains(.trash) }
}
