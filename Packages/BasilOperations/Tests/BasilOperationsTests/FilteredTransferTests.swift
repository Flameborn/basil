import BasilCore
import BasilVFS
import Foundation
import Testing
@testable import BasilOperations

/// "Only files matching" in F5 / F6: only matching files go, folders only when a matching file
/// goes into them, and a move removes only the source folders it emptied.
@MainActor
@Suite struct FilteredTransferTests {
    let registry: ProviderRegistry = {
        let r = ProviderRegistry()
        r.register(LocalProvider())
        return r
    }()

    func run(_ queue: FileOperationQueue, _ op: any QueueOperation) async -> QueueItem {
        let item = queue.add(op)
        _ = await waitUntil { item.state.isDone }
        return item
    }

    /// src/a.txt, src/b.jpg, src/sub/c.txt, src/empty/, src/pictures/x.jpg, src/notes/n.txt,
    /// d.txt, e.jpg, and the folder out.
    func makeTree(_ box: Sandbox) throws -> [VFSPath] {
        try box.mkdir("out")
        try box.mkdir("src/sub")
        try box.mkdir("src/empty")
        try box.mkdir("src/pictures")
        try box.mkdir("src/notes")
        for name in ["src/a.txt", "src/b.jpg", "src/sub/c.txt", "src/pictures/x.jpg", "src/notes/n.txt", "d.txt", "e.jpg"] {
            try box.write(name, Data(name.utf8))
        }
        return [box.path("src"), box.path("d.txt"), box.path("e.jpg")]
    }

    @Test(arguments: [true, false])
    func copyTakesOnlyMatchingFilesAndTheFoldersHoldingThem(secure: Bool) async throws {
        let box = try Sandbox()
        let sources = try makeTree(box)
        let options = SecureCopyOptions(secure: secure, fileFilter: NameFilter.fileMask("*.txt"))
        let item = await run(FileOperationQueue(), TransferOperation(mode: .copy, sources: sources, target: box.path("out"),
                                                                    registry: registry, options: options))
        #expect(item.state == .finished)
        #expect(try box.names("out") == ["d.txt", "src"])
        #expect(try box.names("out/src") == ["a.txt", "notes", "sub"])
        #expect(try box.names("out/src/sub") == ["c.txt"])
        #expect(try contents(box.path("out/src/notes/n.txt")) == Data("src/notes/n.txt".utf8))
        #expect(item.log.contains("Left out 3 files not matching *.txt"))
        // The sources are all still there.
        #expect(try box.names("src") == ["a.txt", "b.jpg", "empty", "notes", "pictures", "sub"])
        #expect(exists(box.path("e.jpg")))
    }

    @Test(arguments: [true, false])
    func moveTakesMatchingFilesAndRemovesOnlyTheFoldersItEmptied(secure: Bool) async throws {
        let box = try Sandbox()
        let sources = try makeTree(box)
        let options = SecureCopyOptions(secure: secure, fileFilter: NameFilter.fileMask("*.txt"))
        let item = await run(FileOperationQueue(), TransferOperation(mode: .move, sources: sources, target: box.path("out"),
                                                                    registry: registry, options: options))
        #expect(item.state == .finished)
        #expect(try box.names("out/src") == ["a.txt", "notes", "sub"])
        // sub and notes held only text files: emptied, removed. empty was empty before and
        // pictures holds no match: both stay. src still holds b.jpg.
        #expect(try box.names("src") == ["b.jpg", "empty", "pictures"])
        #expect(!exists(box.path("d.txt")))
        #expect(exists(box.path("e.jpg")))
        #expect(!item.log.contains { $0.hasPrefix("Kept source") })
    }

    @Test func aMoveThatEmptiesTheTopFolderRemovesIt() async throws {
        let box = try Sandbox()
        try box.mkdir("out")
        try box.mkdir("docs/inner")
        try box.write("docs/one.txt", Data("1".utf8))
        try box.write("docs/inner/two.txt", Data("2".utf8))
        let options = SecureCopyOptions(fileFilter: NameFilter.fileMask("*.txt"))
        let item = await run(FileOperationQueue(), TransferOperation(mode: .move, sources: [box.path("docs")],
                                                                    target: box.path("out"), registry: registry, options: options))
        #expect(item.state == .finished)
        #expect(!exists(box.path("docs")))
        #expect(try box.names("out/docs/inner") == ["two.txt"])
    }

    @Test(arguments: [true, false])
    func streamedMoveRemovesOnlyMatchingSourcesAndEmptiedFolders(secure: Bool) async throws {
        let box = try Sandbox()
        _ = try makeTree(box)
        let engine = makeEngine(TestMonitor(), options: SecureCopyOptions(retryDelay: .milliseconds(1), secure: secure,
                                                                          fileFilter: NameFilter.fileMask("*.txt")),
                                hooks: streamOnly())
        let summary = try await engine.transfer(box.path("src"), to: box.path("out/src"), mode: .move)
        #expect(summary.files == 3 && summary.leftOut == 2 && summary.failed.isEmpty)
        #expect(try box.names("src") == ["b.jpg", "empty", "pictures"])
        #expect(try box.names("out/src") == ["a.txt", "notes", "sub"])
        #expect(try noPartials(box, "out/src"))
    }

    @Test func nothingMatchingCopiesNothingAndSaysSo() async throws {
        let box = try Sandbox()
        let sources = try makeTree(box)
        let options = SecureCopyOptions(fileFilter: NameFilter.fileMask("*.mp3"))
        let item = await run(FileOperationQueue(), TransferOperation(mode: .copy, sources: sources, target: box.path("out"),
                                                                    registry: registry, options: options))
        #expect(item.state == .finished)
        #expect(try box.names("out") == [])
        #expect(item.log.contains("No files match *.mp3"))
    }

    @Test func exclusionsAndAllFilesMasks() throws {
        #expect(NameFilter.fileMask("") == nil)
        #expect(NameFilter.fileMask(" *.* ") == nil)
        #expect(NameFilter.fileMask("*") == nil)
        let filter = try #require(NameFilter.fileMask("*.* | *.tmp"))
        #expect(filter.matches("a.txt"))
        #expect(!filter.matches("a.tmp"))
    }

    @Test func checksumsHashOnlyMatchingFiles() async throws {
        let box = try Sandbox()
        _ = try makeTree(box)
        let provider = LocalProvider()
        let src = try await provider.item(at: box.path("src"))
        let target = box.path("sums.sha256")
        let item = await run(FileOperationQueue(), CreateChecksumsOperation(
            items: [src], directory: box.path(""), algorithm: .sha256, output: .single(target),
            fileFilter: NameFilter.fileMask("*.txt"), registry: registry))
        #expect(item.state == .finished)
        let text = String(decoding: try contents(target), as: UTF8.self)
        let names = text.split(separator: "\n").map { $0.split(separator: " ", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? "" }
        #expect(names.sorted() == ["src/a.txt", "src/notes/n.txt", "src/sub/c.txt"])
    }

    @Test func archiveAddsTakeOnlyMatchingFilesAndTheirFolders() async throws {
        let box = try Sandbox()
        _ = try makeTree(box)
        var duplicates: [VFSPath] = []
        var used = Set<String>()
        let changes = try await ContainerChange.adds(for: box.path("src"), at: "/src", filter: NameFilter.fileMask("*.txt"),
                                                     registry: registry, duplicates: &duplicates, used: &used)
        #expect(changes.compactMap(\.addedPath).sorted()
            == ["/src", "/src/a.txt", "/src/notes", "/src/notes/n.txt", "/src/sub", "/src/sub/c.txt"])
        var none = Set<String>()
        let jpg = try await ContainerChange.adds(for: box.path("d.txt"), at: "/d.txt", filter: NameFilter.fileMask("*.jpg"),
                                                 registry: registry, duplicates: &duplicates, used: &none)
        #expect(jpg.isEmpty)
    }

    @Test func filteredMoveIntoAnArchiveRemovesOnlyWhatWentIn() async throws {
        let box = try Sandbox()
        _ = try makeTree(box)
        var duplicates: [VFSPath] = []
        var used = Set<String>()
        let changes = try await ContainerChange.adds(for: box.path("src"), at: "/src", filter: NameFilter.fileMask("*.txt"),
                                                     registry: registry, duplicates: &duplicates, used: &used)
        let queue = FileOperationQueue()
        let item = await run(queue, RemoveMovedProbe(changes: changes, keep: [box.path("src/notes/n.txt")], registry: registry))
        #expect(item.state == .finished)
        // a.txt and sub/c.txt went; sub was emptied. notes/n.txt was kept (changed while packed).
        #expect(try box.names("src") == ["b.jpg", "empty", "notes", "pictures"])
        #expect(try box.names("src/notes") == ["n.txt"])
    }
}

/// Runs `ArchiveSteps.removeMoved` as a queue item.
private struct RemoveMovedProbe: QueueOperation {
    let changes: [ContainerChange]
    let keep: [VFSPath]
    let registry: ProviderRegistry
    var title: String { "Remove moved" }
    func run(_ context: OperationContext) async throws {
        try await ArchiveSteps.removeMoved(changes, keep: keep, registry: registry,
                                           errors: ItemErrorPolicy(context: context, action: "move"), context: context)
    }
}
