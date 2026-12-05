import BasilCore
import CoreServices
import Foundation

/// Something Disk Usage suggests removing: a known space hog (caches, build folders, installers,
/// the Trash), or files and apps not used for a long time.
public struct UsageSuggestion: Sendable, Identifiable {
    public enum Safety: Sendable {
        /// Made again by the app or tool when needed.
        case safe
        /// May hold something wanted: look first.
        case review
    }

    public enum Action: Sendable {
        /// Delete the targets (to the Trash or permanently, as the user chooses).
        case delete
        /// Empty the Trash: delete the targets permanently.
        case emptyTrash
    }

    public let id: String
    public let title: String
    /// Why it is there and what removing it means.
    public let explanation: String
    public let safety: Safety
    public let action: Action
    /// The folders it is about (Go to opens the first).
    public let places: [Int32]
    /// What deleting removes (the places, or what is inside them).
    public let targets: [Int32]

    public func bytes(in tree: UsageTree, by mode: UsageSizeMode) -> Int64 {
        targets.reduce(0) { tree.isGone($1) ? $0 : $0 + tree[$1].size(mode) }
    }

    public func liveTargets(in tree: UsageTree) -> [Int32] { targets.filter { !tree.isGone($0) } }
}

/// The known space hogs, by place or by name.
public enum SpaceHogs {
    struct Rule {
        enum Match {
            /// A folder at a path ("~" is the home folder).
            case path(String)
            /// Folders of this name anywhere, when `beside` is nil or a sibling of that name exists.
            case named(String, beside: String?)
            /// Files with these extensions anywhere in the home folder (outside Library).
            case extensions(Set<String>)
        }

        enum Targets {
            case folder, contents
        }

        let id: String
        let title: String
        let explanation: String
        let safety: UsageSuggestion.Safety
        let matches: [Match]
        let targets: Targets
        var action: UsageSuggestion.Action = .delete
    }

    static let rules: [Rule] = [
        Rule(id: "trash", title: "Trash",
             explanation: "Items moved to the Trash still take space until it is emptied. Emptying deletes them permanently.",
             safety: .review, matches: [.path("~/.Trash")], targets: .contents, action: .emptyTrash),
        Rule(id: "caches", title: "App caches",
             explanation: "Apps keep downloaded and computed data here and make it again when needed. Quit the apps first; some start slower once.",
             safety: .safe, matches: [.path("~/Library/Caches")], targets: .contents),
        Rule(id: "derivedData", title: "Xcode build data (DerivedData)",
             explanation: "Intermediate build products and indexes. Xcode makes them again on the next build.",
             safety: .safe, matches: [.path("~/Library/Developer/Xcode/DerivedData")], targets: .contents),
        Rule(id: "deviceSupport", title: "Xcode device support files",
             explanation: "Debugging symbols copied from devices for each system version. Xcode copies them again when a device connects.",
             safety: .safe, matches: [.path("~/Library/Developer/Xcode/iOS DeviceSupport"),
                                      .path("~/Library/Developer/Xcode/watchOS DeviceSupport"),
                                      .path("~/Library/Developer/Xcode/tvOS DeviceSupport"),
                                      .path("~/Library/Developer/Xcode/visionOS DeviceSupport")], targets: .contents),
        Rule(id: "xcodeArchives", title: "Xcode archives",
             explanation: "Builds you archived for distribution. They are needed to read crash reports of those builds.",
             safety: .review, matches: [.path("~/Library/Developer/Xcode/Archives")], targets: .contents),
        Rule(id: "simulators", title: "Simulator devices",
             explanation: "Simulated devices and their apps and data. Xcode makes new ones when needed; their data is lost.",
             safety: .review, matches: [.path("~/Library/Developer/CoreSimulator/Devices")], targets: .contents),
        Rule(id: "simulatorCaches", title: "Simulator caches",
             explanation: "Caches of the simulator runtimes, made again when needed.",
             safety: .safe, matches: [.path("~/Library/Developer/CoreSimulator/Caches")], targets: .contents),
        Rule(id: "nodeModules", title: "node_modules folders",
             explanation: "JavaScript packages installed for projects. npm install, yarn or pnpm put them back.",
             safety: .safe, matches: [.named("node_modules", beside: "package.json")], targets: .folder),
        Rule(id: "swiftBuild", title: "Swift package build folders (.build)",
             explanation: "Build products of Swift packages, made again by the next swift build.",
             safety: .safe, matches: [.named(".build", beside: "Package.swift")], targets: .folder),
        Rule(id: "rustTarget", title: "Rust build folders (target)",
             explanation: "Build products of Cargo projects, made again by the next cargo build.",
             safety: .safe, matches: [.named("target", beside: "Cargo.toml")], targets: .folder),
        Rule(id: "packageCaches", title: "Package manager caches",
             explanation: "Downloads kept by Homebrew, npm, pip, Cargo, Gradle, Maven and CocoaPods. They download again when needed.",
             safety: .safe, matches: [.path("~/Library/Caches/Homebrew"), .path("~/.npm/_cacache"), .path("~/Library/Caches/pip"),
                                      .path("~/.cargo/registry/cache"), .path("~/.gradle/caches"), .path("~/.m2/repository"),
                                      .path("~/Library/Caches/CocoaPods"), .path("~/Library/Caches/Yarn"),
                                      .path("~/Library/pnpm/store")], targets: .contents),
        Rule(id: "installers", title: "Installers and disk images",
             explanation: "Disk images, installer packages and Xcode downloads. Usually not needed once the app is installed.",
             safety: .review, matches: [.extensions(["dmg", "pkg", "mpkg", "xip", "iso"])], targets: .folder),
        Rule(id: "iosBackups", title: "iPhone and iPad backups",
             explanation: "Backups of your devices made by Finder. Deleting one loses what only it holds.",
             safety: .review, matches: [.path("~/Library/Application Support/MobileSync/Backup")], targets: .contents),
        Rule(id: "iosUpdates", title: "Downloaded device software updates",
             explanation: "System software downloaded for iPhones and iPads. Finder downloads it again when needed.",
             safety: .safe, matches: [.path("~/Library/iTunes/iPhone Software Updates"),
                                      .path("~/Library/iTunes/iPad Software Updates")], targets: .contents),
        Rule(id: "mailDownloads", title: "Mail attachments opened",
             explanation: "Copies of attachments opened from Mail. The messages keep their attachments.",
             safety: .safe, matches: [.path("~/Library/Containers/com.apple.mail/Data/Library/Mail Downloads")], targets: .contents),
        Rule(id: "messagesAttachments", title: "Messages attachments",
             explanation: "Photos, videos and files sent and received in Messages. Deleting them here removes them from the conversations.",
             safety: .review, matches: [.path("~/Library/Messages/Attachments")], targets: .contents),
        Rule(id: "logs", title: "Logs",
             explanation: "Log files written by apps and the system. Useful only to find problems.",
             safety: .safe, matches: [.path("~/Library/Logs"), .path("/Library/Logs")], targets: .contents),
        Rule(id: "docker", title: "Docker and OrbStack disk images",
             explanation: "The virtual disks holding containers and images. Remove images with Docker's own commands (docker system prune) instead of deleting this.",
             safety: .review, matches: [.path("~/Library/Containers/com.docker.docker/Data/vms"),
                                        .path("~/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data")], targets: .folder),
    ]

    /// The suggestions that apply to `tree`, largest first, with anything empty left out.
    /// `home` is the user's home folder; `localPath` gives the local path of a tree path.
    public static func find(in tree: UsageTree, mode: UsageSizeMode, home: String,
                            localPath: (VFSPath) -> String?) -> [UsageSuggestion] {
        guard let rootPath = localPath(tree.root) else { return [] }
        func node(at absolute: String) -> Int32? {
            let path = absolute.hasPrefix("~/") ? home + absolute.dropFirst(1) : absolute
            guard path == rootPath || path.hasPrefix(rootPath == "/" ? "/" : rootPath + "/") else { return nil }
            let relative = path == rootPath ? "" : String(path.dropFirst(rootPath == "/" ? 1 : rootPath.count + 1))
            var current: Int32 = 0
            for part in relative.split(separator: "/") {
                guard let next = tree.children(current).first(where: { tree.name($0) == part }) else { return nil }
                current = next
            }
            return current
        }
        var result: [UsageSuggestion] = []
        var claimed: Set<Int32> = []
        for rule in rules {
            var places: [Int32] = []
            for match in rule.matches {
                switch match {
                case .path(let path):
                    if let found = node(at: path), tree[found].kind == .folder { places.append(found) }
                case .named(let name, let beside):
                    places += tree.folders(named: [name]) { folder in
                        guard let beside else { return true }
                        return tree.children(tree[folder].parent).contains { tree.name($0) == beside }
                    }
                case .extensions(let extensions):
                    // Installers in the home folder, outside Library (apps keep their own downloads there).
                    guard let homeNode = node(at: home) ?? (rootPath.hasPrefix(home + "/") ? 0 : nil) else { continue }
                    let library = node(at: home + "/Library")
                    places += tree.files(withExtensions: extensions, below: homeNode).filter { file in
                        library.map { !tree.isAncestor($0, of: file) } ?? true
                    }
                }
            }
            // A folder already part of an earlier suggestion (node_modules inside Caches) is left out.
            places.removeAll { place in claimed.contains { tree.isAncestor($0, of: place) } }
            guard !places.isEmpty else { continue }
            let targets: [Int32] = switch rule.targets {
            case .folder: places
            case .contents: places.flatMap { tree.children($0) }
            }
            guard !targets.isEmpty else { continue }
            let suggestion = UsageSuggestion(id: rule.id, title: rule.title, explanation: rule.explanation, safety: rule.safety,
                                             action: rule.action, places: places, targets: targets)
            guard suggestion.bytes(in: tree, by: mode) > 0 else { continue }
            claimed.formUnion(places)
            result.append(suggestion)
        }
        return result.sorted { $0.bytes(in: tree, by: mode) > $1.bytes(in: tree, by: mode) }
    }
}

/// A file or app not used for a long time.
public struct AgedItem: Sendable, Identifiable {
    public let index: Int32
    /// When it was last opened (Spotlight), nil when never.
    public let lastUsed: Date?
    /// The newest of last opened, modified and added.
    public let lastActivity: Date
    public var id: Int32 { index }
}

/// Files and apps not used for a long time. Spotlight's "last opened" date decides; files it does
/// not know count from when they were changed or added.
public enum AgedItems {
    /// Folders whose files belong to apps or the system, not to the user.
    static func isSystemPlace(_ path: String, home: String) -> Bool {
        let prefixes = ["/System/", "/Library/", "/private/", "/usr/", "/bin/", "/sbin/", "/opt/", "/cores/", "/Applications/",
                        home + "/Library/"]
        return prefixes.contains { path.hasPrefix($0) }
    }

    public static func lastUsed(_ path: String) -> Date? {
        guard let item = MDItemCreate(kCFAllocatorDefault, path as CFString) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }

    /// Large files (at least `minimumSize`) not used since `cutoff`, largest first. Only for
    /// local trees; files inside apps, libraries and system folders are left out.
    public static func files(in tree: UsageTree, mode: UsageSizeMode, minimumSize: Int64, cutoff: Date, home: String,
                             localPath: (VFSPath) -> String?, isCancelled: () -> Bool = { false }) -> [AgedItem] {
        guard tree.knowsAllocation, let rootPath = localPath(tree.root) else { return [] }
        let limit = UInt32(clamping: Int64(cutoff.timeIntervalSince1970))
        var result: [AgedItem] = []
        var pending: [(Int32, String)] = [(0, rootPath)]
        while let (folder, path) = pending.popLast() {
            if isCancelled() { return [] }
            for child in tree.children(folder) {
                let node = tree[child]
                let childPath = path == "/" ? "/" + tree.name(child) : path + "/" + tree.name(child)
                if node.kind == .folder {
                    // Inside packages and system places nothing is the user's own file.
                    if node.flags.contains(.package) || isSystemPlace(childPath + "/", home: home) { continue }
                    if node.size(mode) >= minimumSize { pending.append((child, childPath)) }
                    continue
                }
                guard node.kind == .file, node.size(mode) >= minimumSize,
                      node.modified < limit, node.added < limit else { continue }
                let used = lastUsed(childPath)
                if let used, used >= cutoff { continue }
                let activity = [used, node.modifiedDate, node.addedDate].compactMap { $0 }.max() ?? .distantPast
                result.append(AgedItem(index: child, lastUsed: used, lastActivity: activity))
            }
        }
        return result.sorted { tree[$0.index].size(mode) > tree[$1.index].size(mode) }
    }

    /// Apps not opened since `cutoff`, largest first. Apple's own apps are left out.
    public static func apps(in tree: UsageTree, mode: UsageSizeMode, cutoff: Date,
                            localPath: (VFSPath) -> String?, isCancelled: () -> Bool = { false }) -> [AgedItem] {
        guard let rootPath = localPath(tree.root) else { return [] }
        var result: [AgedItem] = []
        var pending: [(Int32, String)] = [(0, rootPath)]
        while let (folder, path) = pending.popLast() {
            if isCancelled() { return [] }
            for child in tree.children(folder) where tree[child].kind == .folder {
                let childPath = path == "/" ? "/" + tree.name(child) : path + "/" + tree.name(child)
                if tree.fileExtension(child) == "app" {
                    guard !childPath.hasPrefix("/System/"),
                          let bundleID = Bundle(path: childPath)?.bundleIdentifier, !bundleID.hasPrefix("com.apple.") else { continue }
                    let used = lastUsed(childPath)
                    if let used, used >= cutoff { continue }
                    let node = tree[child]
                    if used == nil, let added = node.addedDate ?? node.modifiedDate, added >= cutoff { continue }
                    let activity = [used, node.addedDate].compactMap { $0 }.max() ?? .distantPast
                    result.append(AgedItem(index: child, lastUsed: used, lastActivity: activity))
                } else if !tree[child].flags.contains(.package), !childPath.hasPrefix("/System"),
                          !childPath.hasPrefix("/private"), !childPath.hasPrefix("/usr"),
                          !childPath.contains("/Library/") || childPath.hasSuffix("/Applications") {
                    pending.append((child, childPath))
                }
            }
        }
        return result.sorted { tree[$0.index].size(mode) > tree[$1.index].size(mode) }
    }
}
