import BasilCore
@testable import BasilUsage
import BasilVFS
import Foundation
import Testing

/// A temporary folder removed when the test ends.
final class Scratch {
    let url: URL
    var path: String { url.path }

    init() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("basil-usage-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        // Unreadable folders made by tests are opened again so they can go.
        if let walker = FileManager.default.enumerator(atPath: path) {
            for case let name as String in walker { chmod(url.appendingPathComponent(name).path, 0o755) }
        }
        try? FileManager.default.removeItem(at: url)
    }

    func folder(_ relative: String) {
        try? FileManager.default.createDirectory(at: url.appendingPathComponent(relative), withIntermediateDirectories: true)
    }

    func file(_ relative: String, bytes: Int, fill: UInt8 = 0x41) {
        let target = url.appendingPathComponent(relative)
        folder((relative as NSString).deletingLastPathComponent)
        FileManager.default.createFile(atPath: target.path, contents: Data(repeating: fill, count: bytes))
    }

    func vfs(_ relative: String = "") -> VFSPath { .local(relative.isEmpty ? path : path + "/" + relative) }
}

@Suite struct UsageScanTests {
    let scratch = Scratch()
    let registry: ProviderRegistry = {
        let registry = ProviderRegistry()
        registry.register(LocalProvider())
        return registry
    }()

    func scan(_ relative: String = "") async throws -> UsageTree {
        try await UsageScanner.scan(scratch.vfs(relative), registry: registry)
    }

    @Test func totalsAddUpAndHardLinksCountOnce() async throws {
        scratch.file("a/one.bin", bytes: 100_000)
        scratch.file("a/b/two.mp4", bytes: 50_000)
        scratch.file("c/three.txt", bytes: 10)
        try FileManager.default.linkItem(atPath: scratch.path + "/a/one.bin", toPath: scratch.path + "/c/link.bin")
        let tree = try await scan()
        let root = tree.rootNode
        #expect(root.logical == 100_000 + 50_000 + 10 + 100_000)
        #expect(root.files == 4)
        #expect(root.folders == 3)
        // The second name of the hard link has no space of its own.
        let one = try #require(tree.index(of: scratch.vfs("a/one.bin")))
        let link = try #require(tree.index(of: scratch.vfs("c/link.bin")))
        let carrier = tree[one].flags.contains(.hardLinkCopy) ? link : one
        let copy = carrier == one ? link : one
        #expect(tree[copy].flags.contains(.hardLinkCopy))
        #expect(tree[copy].allocated == 0)
        #expect(tree[carrier].allocated >= 100_000)
        #expect(root.allocated == tree.nodes.filter { $0.kind == .file }.reduce(0) { $0 + $1.allocated })
        let a = try #require(tree.index(of: scratch.vfs("a")))
        #expect(tree[a].logical == 150_000)
        #expect(tree.path(a) == scratch.vfs("a"))
        #expect(tree.relativePath(try #require(tree.index(of: scratch.vfs("a/b/two.mp4")))) == "a/b/two.mp4")
    }

    @Test func clonesAreMarkedShared() async throws {
        scratch.file("orig.bin", bytes: 2_000_000)
        #expect(clonefile(scratch.path + "/orig.bin", scratch.path + "/clone.bin", 0) == 0)
        scratch.file("small.bin", bytes: 1000)
        #expect(clonefile(scratch.path + "/small.bin", scratch.path + "/small-clone.bin", 0) == 0)
        var tree = try await scan()
        // Scans do not ask for private sizes (too slow); the lists ask for what they show.
        let all = tree.files()
        #expect(all.allSatisfy { !tree[$0].flags.contains(.shared) })
        #expect(tree.learnPrivateSizes(of: tree.largestFiles(limit: 2, by: .onDisk)) { $0.path })
        #expect(tree.rootNode.privateSize < tree.rootNode.allocated)
        for name in ["orig.bin", "clone.bin"] {
            let node = tree[try #require(tree.index(of: scratch.vfs(name)))]
            #expect(node.flags.contains(.shared))
            #expect(node.privateSize == 0)
            #expect(node.allocated >= 2_000_000)
        }
        let small = tree[try #require(tree.index(of: scratch.vfs("small-clone.bin")))]
        #expect(!small.flags.contains(.shared))
    }

    @Test func unreadableFoldersAreListed() async throws {
        scratch.file("open/x.txt", bytes: 5)
        scratch.file("closed/secret.txt", bytes: 5)
        chmod(scratch.path + "/closed", 0)
        let tree = try await scan()
        let closed = try #require(tree.index(of: scratch.vfs("closed")))
        #expect(tree.unreadable == [closed])
        #expect(tree.rootNode.files == 1)
    }

    @Test func removingTakesSizesOut() async throws {
        scratch.file("a/one.bin", bytes: 1000)
        scratch.file("a/b/two.bin", bytes: 2000)
        var tree = try await scan()
        let b = try #require(tree.index(of: scratch.vfs("a/b")))
        tree.remove(b)
        #expect(tree.rootNode.logical == 1000)
        #expect(tree.rootNode.files == 1)
        #expect(tree.rootNode.folders == 1)
        #expect(tree.index(of: scratch.vfs("a/b")) == nil)
        #expect(tree.files().count == 1)
    }

    @Test func providerScanMatchesTheLocalOne() async throws {
        scratch.file("a/one.bin", bytes: 1000)
        scratch.file("a/b/two.bin", bytes: 2000)
        let tree = try await UsageScanner.scan(scratch.vfs(), through: LocalProvider(), tree: scratch.vfs())
        #expect(!tree.knowsAllocation)
        #expect(tree.rootNode.logical == 3000)
        #expect(tree.rootNode.allocated == 3000)
        #expect(tree.rootNode.folders == 2)
    }

    @Test func graftingAScanReplacesAnUnreadableFolder() async throws {
        scratch.file("open/x.txt", bytes: 5)
        scratch.file("closed/inner/secret.txt", bytes: 700)
        chmod(scratch.path + "/closed", 0)
        var tree = try await scan()
        chmod(scratch.path + "/closed", 0o755)
        let closed = try #require(tree.unreadable.first)
        let part = try await UsageScanner.scan(scratch.vfs("closed"), through: LocalProvider(), tree: scratch.vfs("closed"))
        tree.replaceChildren(of: closed, with: part)
        #expect(tree.unreadable.isEmpty)
        #expect(tree.rootNode.logical == 705)
        #expect(tree.rootNode.files == 2)
        #expect(tree.index(of: scratch.vfs("closed/inner/secret.txt")) != nil)
    }

    @Test func largestFilesAndKinds() async throws {
        scratch.file("v/movie.mp4", bytes: 9000)
        scratch.file("v/clip.MOV", bytes: 5000)
        scratch.file("d/song.mp3", bytes: 3000)
        scratch.file("d/notes.txt", bytes: 100)
        scratch.file("d/data", bytes: 50)
        let tree = try await scan()
        let largest = tree.largestFiles(limit: 2, by: .logical)
        #expect(largest.map(tree.name) == ["movie.mp4", "clip.MOV"])
        #expect(tree.largestFiles(limit: 10, by: .logical, kind: .audio).map(tree.name) == ["song.mp3"])
        #expect(tree.largestFiles(limit: 10, by: .logical, ext: "mov").map(tree.name) == ["clip.MOV"])
        let kinds = tree.kindTotals(by: .logical)
        #expect(kinds.first?.kind == .video)
        #expect(kinds.first?.bytes == 14_000)
        #expect(kinds.first?.extensions.map(\.ext) == ["mp4", "mov"])
        #expect(kinds.contains { $0.kind == .other && $0.extensions.contains { $0.ext == "" } })
    }

    @Test func snapshotsListWhatGrew() async throws {
        scratch.file("Library/Caches/app/blob", bytes: 1000)
        scratch.file("Documents/a.txt", bytes: 1000)
        let store = UsageSnapshotStore(folder: scratch.url.appendingPathComponent("store"))
        let first = try await scan("")
        try store.save(first)
        scratch.file("Library/Caches/app/more", bytes: 60_000)
        scratch.file("Library/Caches/app/again", bytes: 40_000)
        try FileManager.default.removeItem(atPath: scratch.path + "/Documents")
        let second = try await scan("")
        let saved = store.list(for: scratch.vfs())
        #expect(saved.count == 1)
        let snapshot = try store.load(try #require(saved.first))
        let changes = snapshot.changes(in: second, mode: .logical, minimum: 500)
        // Caches/app explains the growth of Library and Caches.
        #expect(changes.map(\.relativePath).contains("Library/Caches/app"))
        #expect(!changes.map(\.relativePath).contains("Library"))
        let gone = try #require(changes.first { $0.relativePath == "Documents" })
        #expect(gone.after == nil)
        #expect(gone.delta == -1000)
        let app = try #require(second.index(of: scratch.vfs("Library/Caches/app")))
        #expect(snapshot.size(of: app, in: second, mode: .logical) == 1000)
    }

    @Test func snapshotsKeepTheLastTen() async throws {
        scratch.file("a.txt", bytes: 10)
        let store = UsageSnapshotStore(folder: scratch.url.appendingPathComponent("store"))
        for i in 0..<12 {
            var tree = try await scan()
            tree = UsageTree(copying: tree, scannedAt: Date(timeIntervalSince1970: TimeInterval(1_000_000 + i)))
            try store.save(tree)
        }
        let saved = store.list(for: scratch.vfs())
        #expect(saved.count == 10)
        #expect(saved.first?.date == Date(timeIntervalSince1970: 1_000_011))
        #expect(store.totals().count == 10)
    }

    @Test func duplicatesAreFoundByContent() async throws {
        scratch.file("x/a.bin", bytes: 200_000, fill: 1)
        scratch.file("y/b.bin", bytes: 200_000, fill: 1)
        scratch.file("z/c.bin", bytes: 200_000, fill: 2) // Same size, other content.
        scratch.file("small1", bytes: 10, fill: 3)
        scratch.file("small2", bytes: 10, fill: 3)
        scratch.file("orig.bin", bytes: 300_000, fill: 4)
        #expect(clonefile(scratch.path + "/orig.bin", scratch.path + "/clone.bin", 0) == 0)
        let tree = try await scan()
        let groups = try await DuplicateFinder.find(in: tree, minimumSize: 1, registry: registry)
        let names = Set(groups.map { Set($0.files.map(tree.name)) })
        #expect(names == [["a.bin", "b.bin"], ["small1", "small2"], ["orig.bin", "clone.bin"]])
        let clones = try #require(groups.first { $0.files.map(tree.name).contains("clone.bin") })
        #expect(clones.freeable(in: tree) == 0)
        #expect(clones.isCloned(in: tree))
        let copies = try #require(groups.first { $0.size == 200_000 })
        #expect(copies.freeable(in: tree) >= 200_000)
        #expect(try await DuplicateFinder.find(in: tree, minimumSize: 100, registry: registry).count == 2)
    }

    @Test func spaceHogsAreFound() async throws {
        let home = scratch.path + "/home"
        scratch.file("home/Library/Caches/com.example/data", bytes: 5000)
        scratch.file("home/code/web/package.json", bytes: 10)
        scratch.file("home/code/web/node_modules/left-pad/index.js", bytes: 3000)
        scratch.file("home/code/other/node_modules/x.js", bytes: 3000) // No package.json beside it.
        scratch.file("home/Downloads/Setup.dmg", bytes: 7000)
        scratch.file("home/Library/Application Support/x.dmg", bytes: 7000) // Inside Library: not offered.
        scratch.file("home/.Trash/old.txt", bytes: 100)
        let tree = try await scan()
        let found = SpaceHogs.find(in: tree, mode: .logical, home: home) { $0.path }
        let ids = found.map(\.id)
        #expect(ids == ["installers", "caches", "nodeModules", "trash"])
        let node = try #require(found.first { $0.id == "nodeModules" })
        #expect(node.targets.map(tree.relativePath) == ["home/code/web/node_modules"])
        let caches = try #require(found.first { $0.id == "caches" })
        #expect(caches.targets.map(tree.relativePath) == ["home/Library/Caches/com.example"])
        #expect(found.first { $0.id == "trash" }?.action == .emptyTrash)
        #expect(found.first { $0.id == "installers" }?.targets.map(tree.name) == ["Setup.dmg"])
    }

    @Test func categoriesSplitTheHomeFolder() async throws {
        let home = scratch.path + "/home"
        scratch.file("home/Documents/a", bytes: 1000)
        scratch.file("home/Library/Mail/m", bytes: 300)
        scratch.file("home/Library/Prefs/p", bytes: 200)
        scratch.file("home/loose", bytes: 50)
        scratch.file("elsewhere/e", bytes: 7)
        let tree = try await scan()
        let categories = StorageCategories.find(in: tree, mode: .logical, home: home) { $0.path }
        let bytes = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.bytes) })
        #expect(bytes["documents"] == 1000)
        #expect(bytes["mail"] == 300)
        #expect(bytes["library"] == 200)
        #expect(bytes["home"] == 50)
        #expect(bytes["other"] == 7)
        #expect(categories.reduce(0) { $0 + $1.bytes } == tree.rootNode.logical)
    }

    @Test func oldFilesAreTheUntouchedLargeOnes() async throws {
        let home = scratch.path + "/home"
        scratch.file("home/old.iso", bytes: 5000)
        scratch.file("home/new.iso", bytes: 5000)
        scratch.file("home/tiny.txt", bytes: 5)
        let old = Date(timeIntervalSinceNow: -400 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: home + "/old.iso")
        let tree = try await scan()
        // Date added is when the file was made here, so it is "new" too: only modified dates
        // count when the cutoff is in the future.
        let found = AgedItems.files(in: tree, mode: .logical, minimumSize: 1000, cutoff: Date(timeIntervalSinceNow: 60),
                                    home: home) { $0.path }
        #expect(Set(found.map { tree.name($0.index) }) == ["old.iso", "new.iso"])
        let none = AgedItems.files(in: tree, mode: .logical, minimumSize: 1000, cutoff: Date(timeIntervalSinceNow: -86_400),
                                   home: home) { $0.path }
        #expect(none.isEmpty)
    }

    @Test func snapshotOperationScriptQuotesDates() {
        let script = DeleteLocalSnapshotsOperation.script(dates: ["2026-12-05-101010"])
        #expect(script.contains("quoted form of \"2026-12-05-101010\""))
        #expect(script.contains("with administrator privileges"))
        let snapshot = LocalSnapshot(name: "com.apple.TimeMachine.2026-12-05-101010.local",
                                     date: LocalSnapshot.date(in: "com.apple.TimeMachine.2026-12-05-101010.local"),
                                     isTimeMachine: true, isPurgeable: true)
        #expect(snapshot.timeMachineDate == "2026-12-05-101010")
        #expect(snapshot.date != nil)
        #expect(DeleteLocalSnapshotsOperation(snapshots: [snapshot,
                                                          LocalSnapshot(name: "com.apple.os.update-ABC", date: nil,
                                                                        isTimeMachine: false, isPurgeable: false)])
            .snapshots.count == 1)
    }

    @Test func fileKinds() {
        #expect(FileKind.of(extension: "mp4") == .video)
        #expect(FileKind.of(extension: "flac") == .audio)
        #expect(FileKind.of(extension: "heic") == .images)
        #expect(FileKind.of(extension: "pdf") == .documents)
        #expect(FileKind.of(extension: "dmg") == .archives)
        #expect(FileKind.of(extension: "app") == .apps)
        #expect(FileKind.of(extension: "swift") == .code)
        #expect(FileKind.of(extension: "dylib") == .system)
        #expect(FileKind.of(extension: "") == .other)
    }
}
