import Foundation
import Testing
import BasilCore
import BasilVFS
@testable import BasilOperations

@MainActor
@Suite struct LinkOperationTests {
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

    @Test func relativePaths() {
        #expect(LinkPaths.relative(from: "/a/b", to: "/a/c/d.txt") == "../c/d.txt")
        #expect(LinkPaths.relative(from: "/a/b", to: "/a/b/x") == "x")
        #expect(LinkPaths.relative(from: "/a/b/c", to: "/x") == "../../../x")
        #expect(LinkPaths.relative(from: "/", to: "/x/y") == "x/y")
        #expect(LinkPaths.relative(from: "/a", to: "/a") == ".")
    }

    @Test func symbolicLinksAbsoluteAndRelative() async throws {
        let box = try Sandbox()
        try box.mkdir("src")
        try box.mkdir("dst")
        let target = try box.write("src/file.txt", Data("hello".utf8))
        let queue = FileOperationQueue()

        let absolute = await run(queue, CreateLinkOperation(link: box.path("dst/abs.txt"), target: target,
                                                            kind: .symbolic(relative: false), registry: registry))
        #expect(absolute.state == .finished)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: box.path("dst/abs.txt").path) == target.path)

        let relative = await run(queue, CreateLinkOperation(link: box.path("dst/rel.txt"), target: target,
                                                            kind: .symbolic(relative: true), registry: registry))
        #expect(relative.state == .finished)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: box.path("dst/rel.txt").path) == "../src/file.txt")
        #expect(try Data(contentsOf: URL(fileURLWithPath: box.path("dst/rel.txt").path)) == Data("hello".utf8))

        // A folder can be linked symbolically; an existing name is never replaced.
        let folder = await run(queue, CreateLinkOperation(link: box.path("dst/srcLink"), target: box.path("src"),
                                                          kind: .symbolic(relative: true), registry: registry))
        #expect(folder.state == .finished)
        let taken = await run(queue, CreateLinkOperation(link: box.path("dst/abs.txt"), target: target,
                                                         kind: .symbolic(relative: false), registry: registry))
        if case .failed = taken.state {} else { Issue.record("a link over an existing item should fail") }
    }

    @Test func hardLinks() async throws {
        let box = try Sandbox()
        let target = try box.write("file.txt", Data("hello".utf8))
        let queue = FileOperationQueue()
        let made = await run(queue, CreateLinkOperation(link: box.path("hard.txt"), target: target, kind: .hard, registry: registry))
        #expect(made.state == .finished)
        let a = try FileManager.default.attributesOfItem(atPath: target.path)
        let b = try FileManager.default.attributesOfItem(atPath: box.path("hard.txt").path)
        #expect(a[.systemFileNumber] as? Int == b[.systemFileNumber] as? Int)
        #expect(a[.referenceCount] as? Int == 2)

        try box.mkdir("folder")
        let folder = await run(queue, CreateLinkOperation(link: box.path("folderLink"), target: box.path("folder"),
                                                          kind: .hard, registry: registry))
        guard case .failed(let message) = folder.state else { Issue.record("a hard link to a folder should fail"); return }
        #expect(message.contains("Folders cannot have hard links"))
    }
}
