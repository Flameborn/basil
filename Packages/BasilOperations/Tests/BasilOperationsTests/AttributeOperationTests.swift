import Darwin
import Foundation
import Testing
import BasilCore
import BasilVFS
@testable import BasilOperations

@MainActor
@Suite struct AttributeOperationTests {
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

    func stat(_ p: VFSPath) -> Darwin.stat {
        var st = Darwin.stat()
        _ = lstat(p.path, &st)
        return st
    }

    @Test func permissionBits() {
        let change = AttributeChange(permissionsOn: 0o011, permissionsOff: 0o022)
        #expect(change.permissions(from: 0o644) == 0o655)
        #expect(change.permissions(from: 0o100777) == 0o755)
        #expect(AttributeChange().isEmpty)
    }

    @Test func permissionsDatesAndFlags() async throws {
        let box = try Sandbox()
        let a = try box.write("a.txt", Data("a".utf8))
        let b = try box.write("b.txt", Data("b".utf8))
        chmod(a.path, 0o644)
        chmod(b.path, 0o600)
        let date = Date(timeIntervalSince1970: 1_000_000_000)
        let created = Date(timeIntervalSince1970: 900_000_000)
        // Owner execute on, group and others write off: both files keep their other bits.
        let change = AttributeChange(permissionsOn: 0o100, permissionsOff: 0o022, modified: date, created: created, hidden: true)
        let item = await run(FileOperationQueue(), ChangeAttributesOperation(items: [a, b], change: change, registry: registry))
        #expect(item.state == .finished)
        #expect(stat(a).st_mode & 0o7777 == 0o744)
        #expect(stat(b).st_mode & 0o7777 == 0o700)
        #expect(stat(a).st_mtimespec.tv_sec == 1_000_000_000)
        #expect(stat(a).st_birthtimespec.tv_sec == 900_000_000)
        #expect(stat(b).st_flags & UInt32(UF_HIDDEN) != 0)

        let shown = await run(FileOperationQueue(), ChangeAttributesOperation(items: [b], change: AttributeChange(hidden: false),
                                                                              registry: registry))
        #expect(shown.state == .finished)
        #expect(stat(b).st_flags & UInt32(UF_HIDDEN) == 0)
    }

    /// A locked item is unlocked for the change and locked again; unlocking works too.
    @Test func lockedItems() async throws {
        let box = try Sandbox()
        let a = try box.write("a.txt", Data("a".utf8))
        chmod(a.path, 0o644)
        let queue = FileOperationQueue()
        _ = await run(queue, ChangeAttributesOperation(items: [a], change: AttributeChange(locked: true), registry: registry))
        #expect(stat(a).st_flags & UInt32(UF_IMMUTABLE) != 0)
        let changed = await run(queue, ChangeAttributesOperation(items: [a], change: AttributeChange(permissionsOff: 0o044),
                                                                 registry: registry))
        #expect(changed.state == .finished)
        #expect(stat(a).st_mode & 0o7777 == 0o600)
        #expect(stat(a).st_flags & UInt32(UF_IMMUTABLE) != 0)
        _ = await run(queue, ChangeAttributesOperation(items: [a], change: AttributeChange(locked: false), registry: registry))
        #expect(stat(a).st_flags & UInt32(UF_IMMUTABLE) == 0)
    }

    /// Inside folders, "files only" leaves the folders' permissions alone; links are not followed.
    @Test func recursiveFilesOnly() async throws {
        let box = try Sandbox()
        try box.mkdir("top/sub")
        let inner = try box.write("top/sub/x.txt", Data("x".utf8))
        let outside = try box.write("outside.txt", Data("o".utf8))
        chmod(outside.path, 0o644)
        try FileManager.default.createSymbolicLink(atPath: box.path("top/link").path, withDestinationPath: outside.path)
        chmod(inner.path, 0o644)
        chmod(box.path("top/sub").path, 0o755)
        chmod(box.path("top").path, 0o755)
        let change = AttributeChange(permissionsOff: 0o004, modified: Date(timeIntervalSince1970: 1_000_000_000))
        let op = ChangeAttributesOperation(items: [box.path("top")], change: change, recursive: true,
                                           permissionsInside: .files, registry: registry)
        let item = await run(FileOperationQueue(), op)
        #expect(item.state == .finished)
        #expect(stat(box.path("top")).st_mode & 0o7777 == 0o751)
        #expect(stat(box.path("top/sub")).st_mode & 0o7777 == 0o755)
        #expect(stat(inner).st_mode & 0o7777 == 0o640)
        #expect(stat(inner).st_mtimespec.tv_sec == 1_000_000_000)
        #expect(stat(box.path("top/sub")).st_mtimespec.tv_sec == 1_000_000_000)
        #expect(stat(outside).st_mode & 0o7777 == 0o644, "the link's target is not changed")
    }

    @Test func notRecursiveByDefault() async throws {
        let box = try Sandbox()
        try box.mkdir("top")
        let inner = try box.write("top/x.txt", Data("x".utf8))
        chmod(inner.path, 0o644)
        let item = await run(FileOperationQueue(), ChangeAttributesOperation(items: [box.path("top")],
                                                                             change: AttributeChange(permissionsOff: 0o004),
                                                                             registry: registry))
        #expect(item.state == .finished)
        #expect(stat(inner).st_mode & 0o7777 == 0o644)
    }

    /// The administrator helper's provider carries the change over its wire intact.
    @Test func throughTheAdministratorHelper() async throws {
        let box = try Sandbox()
        let a = try box.write("a.txt", Data("a".utf8))
        chmod(a.path, 0o644)
        let provider = try await adminProvider()
        let change = AttributeChange(permissionsOn: 0o100, modified: Date(timeIntervalSince1970: 1_000_000_000),
                                     hidden: true, group: getgid())
        try await provider.changeAttributes(admin(a), change)
        #expect(stat(a).st_mode & 0o7777 == 0o744)
        #expect(stat(a).st_mtimespec.tv_sec == 1_000_000_000)
        #expect(stat(a).st_flags & UInt32(UF_HIDDEN) != 0)
        #expect(stat(a).st_gid == getgid())
    }
}
