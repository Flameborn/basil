import BasilCore
import Darwin
import Foundation

/// What Change Attributes does to one item. Every field left nil (or with no bits) leaves that
/// part as it is, so one change can be applied to items that differ.
public struct AttributeChange: Codable, Sendable, Equatable {
    /// Permission bits (of 0o7777) to turn on, and to turn off.
    public var permissionsOn: UInt16
    public var permissionsOff: UInt16
    public var modified: Date?
    public var created: Date?
    public var accessed: Date?
    /// Finder's hidden flag (UF_HIDDEN).
    public var hidden: Bool?
    /// Finder's Locked (UF_IMMUTABLE, "uchg").
    public var locked: Bool?
    public var owner: UInt32?
    public var group: UInt32?

    public init(permissionsOn: UInt16 = 0, permissionsOff: UInt16 = 0, modified: Date? = nil, created: Date? = nil,
                accessed: Date? = nil, hidden: Bool? = nil, locked: Bool? = nil, owner: UInt32? = nil, group: UInt32? = nil) {
        self.permissionsOn = permissionsOn
        self.permissionsOff = permissionsOff
        self.modified = modified
        self.created = created
        self.accessed = accessed
        self.hidden = hidden
        self.locked = locked
        self.owner = owner
        self.group = group
    }

    public var changesPermissions: Bool { permissionsOn != 0 || permissionsOff != 0 }
    public var changesDates: Bool { modified != nil || created != nil || accessed != nil }
    public var changesFlags: Bool { hidden != nil || locked != nil }
    public var changesOwner: Bool { owner != nil || group != nil }
    public var isEmpty: Bool { !changesPermissions && !changesDates && !changesFlags && !changesOwner }

    /// `mode` (its 0o7777 part) with the change applied.
    public func permissions(from mode: UInt16) -> UInt16 {
        ((mode & 0o7777) | permissionsOn) & ~permissionsOff & 0o7777
    }

    /// The same change without its permission part (Change Attributes' "files only" or
    /// "folders only" for the items inside folders).
    public var withoutPermissions: AttributeChange {
        var c = self
        c.permissionsOn = 0
        c.permissionsOff = 0
        return c
    }

    /// The same change without the owner and group (for retrying the rest as the user).
    public var withoutOwner: AttributeChange {
        var c = self
        c.owner = nil
        c.group = nil
        return c
    }
}

/// What Change Attributes shows for one item. Nil where the provider does not say.
public struct CurrentAttributes: Sendable, Equatable {
    public var permissions: UInt16?
    public var modified: Date?
    public var created: Date?
    public var accessed: Date?
    public var hidden: Bool?
    public var locked: Bool?
    public var owner: UInt32?
    public var group: UInt32?

    public init(permissions: UInt16? = nil, modified: Date? = nil, created: Date? = nil, accessed: Date? = nil,
                hidden: Bool? = nil, locked: Bool? = nil, owner: UInt32? = nil, group: UInt32? = nil) {
        self.permissions = permissions
        self.modified = modified
        self.created = created
        self.accessed = accessed
        self.hidden = hidden
        self.locked = locked
        self.owner = owner
        self.group = group
    }
}

extension Date {
    init(_ ts: timespec) {
        self.init(timeIntervalSince1970: TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1_000_000_000)
    }
}

extension WritableProvider {
    /// Default for `currentAttributes`: what `metadata` gives.
    public func currentAttributesFromMetadata(of path: VFSPath) async throws -> CurrentAttributes {
        let m = try await metadata(of: path)
        var a = CurrentAttributes()
        a.permissions = m.permissions.map { $0 & 0o7777 }
        if let t = m.modified { a.modified = Date(t) }
        if let t = m.created { a.created = Date(t) }
        if let t = m.accessed { a.accessed = Date(t) }
        if let flags = m.flags {
            a.hidden = flags & UInt32(UF_HIDDEN) != 0
            a.locked = flags & UInt32(UF_IMMUTABLE) != 0
        }
        return a
    }

    /// Default for providers without `changeAttributes` of their own: permissions and dates
    /// through `metadata` / `applyMetadata`; flags and owners are not supported.
    public func changeAttributesThroughMetadata(_ path: VFSPath, _ change: AttributeChange) async throws {
        if change.changesFlags { throw VFSError.unsupported("hidden and locked flags here") }
        if change.changesOwner { throw VFSError.unsupported("changing the owner here") }
        var wanted = FileMetadata()
        if change.changesPermissions {
            let current = try await metadata(of: path)
            guard let mode = current.permissions else { throw VFSError.unsupported("permissions here") }
            wanted.permissions = change.permissions(from: mode)
        }
        wanted.modified = change.modified.map(timespec.init)
        wanted.created = change.created.map(timespec.init)
        wanted.accessed = change.accessed.map(timespec.init)
        let warnings = try await applyMetadata(wanted, to: path)
        if !warnings.isEmpty { throw VFSError.failed(warnings.joined(separator: "; ")) }
    }
}

extension timespec {
    init(_ date: Date) {
        let seconds = date.timeIntervalSince1970.rounded(.down)
        self.init(tv_sec: Int(seconds), tv_nsec: Int((date.timeIntervalSince1970 - seconds) * 1_000_000_000))
    }
}

extension LocalProvider {
    public func currentAttributes(of path: VFSPath) async throws -> CurrentAttributes {
        try await LocalIO.run {
            var st = Darwin.stat()
            guard lstat(path.path, &st) == 0 else { throw Self.posixError(errno, path) }
            return CurrentAttributes(permissions: UInt16(st.st_mode & 0o7777), modified: Date(st.st_mtimespec),
                                     created: Date(st.st_birthtimespec), accessed: Date(st.st_atimespec),
                                     hidden: st.st_flags & UInt32(UF_HIDDEN) != 0, locked: st.st_flags & UInt32(UF_IMMUTABLE) != 0,
                                     owner: st.st_uid, group: st.st_gid)
        }
    }

    public func changeAttributes(_ path: VFSPath, _ change: AttributeChange) async throws {
        try await LocalIO.run { try Self.changeAttributesSync(path, change) }
    }

    /// Owner first (chown clears setuid and setgid, which a permission change then sets), then
    /// permissions and dates with the Locked flag lifted, then the flags.
    static func changeAttributesSync(_ path: VFSPath, _ change: AttributeChange) throws {
        let p = path.path
        var st = Darwin.stat()
        guard lstat(p, &st) == 0 else { throw posixError(errno, path) }
        let wasLocked = st.st_flags & UInt32(UF_IMMUTABLE) != 0
        let others = change.changesOwner || change.changesPermissions || change.changesDates
        var flags = st.st_flags
        if wasLocked, others {
            guard lchflags(p, flags & ~UInt32(UF_IMMUTABLE)) == 0 else { throw posixError(errno, path) }
        }
        do {
            if change.changesOwner {
                let owner = change.owner.map { uid_t($0) } ?? uid_t(bitPattern: -1)
                let group = change.group.map { gid_t($0) } ?? gid_t(bitPattern: -1)
                guard lchown(p, owner, group) == 0 else { throw posixError(errno, path) }
            }
            if change.changesPermissions {
                guard lchmod(p, mode_t(change.permissions(from: UInt16(st.st_mode & 0o7777)))) == 0 else {
                    throw posixError(errno, path)
                }
            }
            if change.changesDates {
                let metadata = FileMetadata(modified: change.modified.map(timespec.init), created: change.created.map(timespec.init),
                                            accessed: change.accessed.map(timespec.init))
                guard Times.set(metadata, path: p) else { throw posixError(errno, path) }
            }
        } catch {
            if wasLocked, others { _ = lchflags(p, flags) }
            throw error
        }
        if let hidden = change.hidden {
            flags = hidden ? flags | UInt32(UF_HIDDEN) : flags & ~UInt32(UF_HIDDEN)
        }
        if let locked = change.locked {
            flags = locked ? flags | UInt32(UF_IMMUTABLE) : flags & ~UInt32(UF_IMMUTABLE)
        }
        let lifted = wasLocked && others
        if flags != st.st_flags || lifted {
            guard lchflags(p, flags) == 0 else { throw posixError(errno, path) }
        }
    }
}

/// Users and groups of this Mac for Change Attributes' Owner and Group pop-ups.
public enum LocalAccounts {
    public struct Account: Sendable, Hashable {
        public let id: UInt32
        public let name: String
    }

    /// root and the people's accounts (500 and up), plus `keeping` (current owners), by name.
    public static func users(keeping: Set<UInt32> = []) -> [Account] {
        var found: [UInt32: String] = [:]
        setpwent()
        while let entry = getpwent() {
            let name = String(cString: entry.pointee.pw_name)
            let id = entry.pointee.pw_uid
            if id == 0 || (id >= 500 && id < 4_000_000_000 && !name.hasPrefix("_")) || keeping.contains(id) { found[id] = found[id] ?? name }
        }
        endpwent()
        for id in keeping where found[id] == nil { found[id] = name(ofUser: id) }
        return found.map { Account(id: $0.key, name: $0.value) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Groups whose names do not start with "_" (system service groups), plus `keeping`, by name.
    public static func groups(keeping: Set<UInt32> = []) -> [Account] {
        var found: [UInt32: String] = [:]
        setgrent()
        while let entry = getgrent() {
            let name = String(cString: entry.pointee.gr_name)
            let id = entry.pointee.gr_gid
            if !name.hasPrefix("_") || keeping.contains(id) { found[id] = found[id] ?? name }
        }
        endgrent()
        for id in keeping where found[id] == nil { found[id] = name(ofGroup: id) }
        return found.map { Account(id: $0.key, name: $0.value) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func name(ofUser id: UInt32) -> String {
        guard let entry = getpwuid(id) else { return String(id) }
        return String(cString: entry.pointee.pw_name)
    }

    public static func name(ofGroup id: UInt32) -> String {
        guard let entry = getgrgid(id) else { return String(id) }
        return String(cString: entry.pointee.gr_name)
    }
}
