import BasilCore
import BasilOperations
import Foundation

/// A volume's space, like macOS Storage settings.
public struct VolumeCapacity: Sendable, Equatable {
    public let name: String
    public let total: Int64
    /// Free right now.
    public let free: Int64
    /// Free once macOS removes purgeable data (caches, local snapshots it may remove, iCloud files kept offline).
    public let available: Int64
    public var purgeable: Int64 { max(0, available - free) }
    public var used: Int64 { max(0, total - free) }

    /// The volume holding a local path.
    public static func of(_ path: String) -> VolumeCapacity? {
        let url = URL(fileURLWithPath: path)
        guard let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                                              .volumeAvailableCapacityForImportantUsageKey,
                                                              .volumeLocalizedNameKey]),
              let total = values.volumeTotalCapacity, let free = values.volumeAvailableCapacity else { return nil }
        let important = values.volumeAvailableCapacityForImportantUsage ?? Int64(free)
        return VolumeCapacity(name: values.volumeLocalizedName ?? path, total: Int64(total), free: Int64(free),
                              available: max(Int64(free), important))
    }
}

/// Space by place, like macOS Storage settings' categories.
public struct StorageCategory: Sendable, Identifiable {
    public let id: String
    public let title: String
    public let bytes: Int64
    /// The folders it is made of (Go to opens the first).
    public let places: [Int32]
}

public enum StorageCategories {
    struct Rule {
        let id: String
        let title: String
        let paths: [String]
        /// Category IDs inside this one, whose space is not counted here again.
        var excluding: [String] = []
    }

    static let rules: [Rule] = [
        Rule(id: "apps", title: "Applications", paths: ["/Applications", "~/Applications"]),
        Rule(id: "documents", title: "Documents and Desktop", paths: ["~/Documents", "~/Desktop"]),
        Rule(id: "downloads", title: "Downloads", paths: ["~/Downloads"]),
        Rule(id: "photos", title: "Pictures and Photos", paths: ["~/Pictures"]),
        Rule(id: "music", title: "Music", paths: ["~/Music"]),
        Rule(id: "movies", title: "Movies", paths: ["~/Movies"]),
        Rule(id: "icloud", title: "iCloud Drive kept on this Mac", paths: ["~/Library/Mobile Documents"]),
        Rule(id: "mail", title: "Mail", paths: ["~/Library/Mail", "~/Library/Containers/com.apple.mail"]),
        Rule(id: "messages", title: "Messages", paths: ["~/Library/Messages"]),
        Rule(id: "developer", title: "Developer", paths: ["~/Library/Developer", "/Library/Developer"]),
        Rule(id: "trash", title: "Trash", paths: ["~/.Trash"]),
        Rule(id: "library", title: "Your Library (app data and caches)", paths: ["~/Library"],
             excluding: ["icloud", "mail", "messages", "developer"]),
        Rule(id: "home", title: "Other files in your home folder", paths: ["~"],
             excluding: ["apps", "documents", "downloads", "photos", "music", "movies", "trash", "library"]),
        Rule(id: "users", title: "Other users and Shared", paths: ["/Users"], excluding: ["home"]),
        Rule(id: "system", title: "macOS and system data",
             paths: ["/System", "/Library", "/private", "/usr", "/bin", "/sbin", "/opt", "/cores", "/.Spotlight-V100",
                     "/.fseventsd", "/.DocumentRevisions-V100"],
             excluding: ["developer"]),
    ]

    /// The categories found in `tree`, largest first, plus "Everything else" for the rest of
    /// the scanned folder. Only for local trees.
    public static func find(in tree: UsageTree, mode: UsageSizeMode, home: String,
                            localPath: (VFSPath) -> String?) -> [StorageCategory] {
        guard let rootPath = localPath(tree.root) else { return [] }
        func node(at absolute: String) -> Int32? {
            let path = absolute == "~" ? home : absolute.hasPrefix("~/") ? home + absolute.dropFirst(1) : absolute
            if path == rootPath { return 0 }
            guard path.hasPrefix(rootPath == "/" ? "/" : rootPath + "/") else { return nil }
            var current: Int32 = 0
            for part in path.dropFirst(rootPath == "/" ? 1 : rootPath.count + 1).split(separator: "/") {
                guard let next = tree.children(current).first(where: { tree.name($0) == part }) else { return nil }
                current = next
            }
            return tree[current].kind == .folder ? current : nil
        }
        var places: [String: [Int32]] = [:]
        var gross: [String: Int64] = [:]
        for rule in rules {
            // A category covering the whole scan says nothing.
            let found = rule.paths.compactMap(node).filter { $0 != 0 }
            places[rule.id] = found
            gross[rule.id] = found.reduce(0) { $0 + tree[$1].size(mode) }
        }
        func netSize(_ id: String) -> Int64 {
            guard let rule = rules.first(where: { $0.id == id }) else { return 0 }
            let mine = places[id] ?? []
            var value = gross[id] ?? 0
            for inner in rule.excluding {
                // Only the parts of the inner category that lie inside this one.
                for place in places[inner] ?? [] where mine.contains(where: { tree.isAncestor($0, of: place) }) {
                    value -= tree[place].size(mode)
                }
            }
            return max(0, value)
        }
        var result: [StorageCategory] = []
        var counted: Int64 = 0
        for rule in rules where !(places[rule.id] ?? []).isEmpty {
            let bytes = netSize(rule.id)
            counted += bytes
            if bytes > 0 { result.append(StorageCategory(id: rule.id, title: rule.title, bytes: bytes, places: places[rule.id] ?? [])) }
        }
        guard !result.isEmpty else { return [] }
        let rest = tree.rootNode.size(mode) - counted
        if rest > 0 { result.append(StorageCategory(id: "other", title: "Everything else", bytes: rest, places: [])) }
        return result.sorted { $0.bytes > $1.bytes }
    }
}

/// An APFS snapshot of a volume (Time Machine's local snapshots, macOS update snapshots).
public struct LocalSnapshot: Sendable, Hashable, Identifiable {
    public let name: String
    /// From the name, for Time Machine's ("com.apple.TimeMachine.2026-12-05-101010.local").
    public let date: Date?
    public let isTimeMachine: Bool
    public let isPurgeable: Bool
    public var id: String { name }

    /// The date part tmutil deletelocalsnapshots takes ("2026-12-05-101010").
    public var timeMachineDate: String? {
        guard isTimeMachine else { return nil }
        let parts = name.split(separator: ".")
        return parts.first { $0.count == 17 && $0.filter { $0 == "-" }.count == 3 }.map(String.init)
    }

    public var title: String {
        if isTimeMachine, let date { return "Time Machine, \(date.formatted(date: .abbreviated, time: .shortened))" }
        if name.hasPrefix("com.apple.os.update") { return "macOS update snapshot" }
        return name
    }

    /// The snapshots of the volume holding `path` (the data volume for the startup disk).
    public static func list(for path: String) async -> [LocalSnapshot] {
        var volume = path
        var info = statfs()
        if statfs(path, &info) == 0 {
            volume = withUnsafePointer(to: &info.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
        }
        if volume == "/" { volume = "/System/Volumes/Data" }
        guard let output = try? await run("/usr/sbin/diskutil", ["apfs", "listSnapshots", volume, "-plist"]),
              let plist = try? PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any],
              let snapshots = plist["Snapshots"] as? [[String: Any]] else { return [] }
        return snapshots.compactMap { entry in
            guard let name = entry["SnapshotName"] as? String else { return nil }
            return LocalSnapshot(name: name, date: date(in: name), isTimeMachine: name.hasPrefix("com.apple.TimeMachine."),
                                 isPurgeable: entry["Purgeable"] as? Bool ?? false)
        }.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    static func date(in name: String) -> Date? {
        guard let part = name.split(separator: ".").first(where: { $0.count == 17 && $0.filter { $0 == "-" }.count == 3 })
        else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter.date(from: String(part))
    }

    static func run(_ tool: String, _ arguments: [String]) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            let collected = Thread {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: data)
            }
            do {
                try process.run()
                try? pipe.fileHandleForWriting.close()
                collected.start()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

extension OperationKind {
    public static let deleteSnapshots: OperationKind = "deletesnapshots"
}

public enum UsageOperationKinds {
    @MainActor
    public static func register() {
        OperationKindCatalog.register(OperationKindInfo(kind: .deleteSnapshots, name: "Delete Local Snapshots", pastTense: "deleted"))
    }
}

/// Deletes Time Machine's local snapshots with tmutil, as administrator (macOS asks for the
/// password). macOS's own update snapshots are never deleted.
public struct DeleteLocalSnapshotsOperation: QueueOperation {
    public let snapshots: [LocalSnapshot]
    public var kind: OperationKind { .deleteSnapshots }

    public init(snapshots: [LocalSnapshot]) { self.snapshots = snapshots.filter(\.isTimeMachine) }

    public var title: String {
        snapshots.count == 1 ? "Delete local snapshot \(snapshots[0].title)" : "Delete \(snapshots.count) local snapshots"
    }

    static func script(dates: [String]) -> String {
        func literal(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var lines = ["set cmd to \"\""]
        for (i, date) in dates.enumerated() {
            let more = i < dates.count - 1 ? " & \" && \"" : ""
            lines.append("set cmd to cmd & \"/usr/bin/tmutil deletelocalsnapshots \" & quoted form of \(literal(date))\(more)")
        }
        let what = dates.count == 1 ? "a local Time Machine snapshot" : "\(dates.count) local Time Machine snapshots"
        let prompt = "Basil wants to delete \(what). An administrator password is needed."
        lines.append("do shell script cmd with prompt \(literal(prompt)) with administrator privileges")
        return lines.joined(separator: "\n")
    }

    public func run(_ context: OperationContext) async throws {
        let dates = snapshots.compactMap(\.timeMachineDate)
        guard !dates.isEmpty else { return }
        try await context.checkpoint()
        context.progress(0, "Waiting for the administrator password")
        do {
            try await AdministratorRemoval.runAppleScript(Self.script(dates: dates))
        } catch is AdministratorRemoval.Declined {
            throw CancellationError()
        }
        for snapshot in snapshots { context.log("Deleted \(snapshot.name)") }
        context.items(done: dates.count, total: dates.count)
        context.progress(1, "")
    }
}
