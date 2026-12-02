import BasilCore
import BasilOperations
import BasilVFS
import Foundation
import Testing
@testable import BasilPlugins

/// The bundled Wormhole plugin against the real wormhole.app (skipped unless BASIL_WORMHOLE_LIVE=1):
/// a folder is sent as one room, listed, downloaded back byte for byte, opened from its link as
/// someone else would, and deleted.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["BASIL_WORMHOLE_LIVE"] == "1"))
struct WormholeLiveTests {
    static let bundled = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../../../Plugins/Bundled/wormhole").standardizedFileURL

    func install(_ s: Setup) async throws {
        try FileManager.default.createDirectory(at: s.folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.bundled, to: s.folder.appendingPathComponent("wormhole"))
        s.host.answers = [.confirmed]
        await s.enable("basil.wormhole")
        #expect(s.entry("basil.wormhole")?.isLoaded == true, "\(s.entry("basil.wormhole")?.problem ?? "")")
    }

    func run(_ s: Setup, _ operation: any QueueOperation, seconds: Int = 300) async -> QueueItem {
        let item = s.host.queue.add(operation)
        for _ in 0..<(seconds * 10) where !item.state.isDone { try? await Task.sleep(for: .milliseconds(100)) }
        return item
    }

    func names(_ provider: any FileSystemProvider, _ path: VFSPath) async throws -> [String] {
        var names: [String] = []
        for try await batch in provider.list(path) { names += batch.map(\.name) }
        return names.sorted()
    }

    @Test func sendDownloadOpenAndDelete() async throws {
        let s = try Setup()
        try await install(s)
        let location = ProviderLocation(provider: ProviderID("plugin.basil.wormhole.rooms"))
        let root = VFSPath(location: location, path: "/")
        let provider = try s.registry.provider(for: location)

        // A folder with a file over one piece (5 MB), a small one, an empty one and Finder junk.
        let folder = s.root.appendingPathComponent("Basil test")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("inner"), withIntermediateDirectories: true)
        var big = Data(count: 7_340_033)
        big.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        try big.write(to: folder.appendingPathComponent("big.bin"))
        try Data("hello from Basil\n".utf8).write(to: folder.appendingPathComponent("inner/note.txt"))
        try Data().write(to: folder.appendingPathComponent("empty.txt"))
        try Data("junk".utf8).write(to: folder.appendingPathComponent(".DS_Store"))

        // 1 hour, 5 downloads, as chosen in the F5 dialog.
        let send = await run(s, TransferOperation(mode: .copy, sources: [.local(folder.path)], target: root,
                                                  registry: s.registry, options: SecureCopyOptions(),
                                                  choices: ["lifetime": "3600", "downloads": "5"]))
        #expect(send.state == .finished, "\(send.state) \(send.log)")
        #expect(try await names(provider, root) == ["Basil test"])
        let room = root.appending("Basil test")
        #expect(try await names(provider, room) == ["Basil test"])
        #expect(try await names(provider, room.appending("Basil test")) == ["big.bin", "empty.txt", "inner"])

        let links = try #require(provider as? any SharedLinkProvider)
        let link = try await links.sharedLink(for: room).absoluteString
        #expect(link.hasPrefix("https://wormhole.app/") && link.contains("#"))
        print("Wormhole link: \(link)")

        // Download the folder back.
        let out = s.root.appendingPathComponent("Downloaded")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let download = await run(s, TransferOperation(mode: .copy, sources: [room.appending("Basil test")], target: .local(out.path),
                                                      registry: s.registry, options: SecureCopyOptions()))
        #expect(download.state == .finished, "\(download.state) \(download.log)")
        let back = out.appendingPathComponent("Basil test")
        #expect(try Data(contentsOf: back.appendingPathComponent("big.bin")) == big)
        #expect(try String(contentsOf: back.appendingPathComponent("inner/note.txt"), encoding: .utf8) == "hello from Basil\n")
        #expect(try Data(contentsOf: back.appendingPathComponent("empty.txt")).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: back.appendingPathComponent(".DS_Store").path))

        // Someone else opens the link: a second Basil with its own store and Keychain.
        let other = try Setup()
        try await install(other)
        other.host.answers = [.text(link)]
        other.commands.perform(CommandID(rawValue: "plugin.basil.wormhole.openLink"), in: other.host)
        #expect(await other.wait { !other.host.navigated.isEmpty || !other.host.announced.isEmpty })
        #expect(other.host.announced.isEmpty, "\(other.host.announced)")
        let otherProvider = try other.registry.provider(for: location)
        #expect(try await names(otherProvider, root) == ["Basil test"])
        let readable = try #require(otherProvider as? any WritableProvider)
        let file = try await readable.openForReading(room.appending("Basil test/inner/note.txt"), bypassCache: false)
        #expect(try await file.read(at: 6, count: 100) == Data("from Basil\n".utf8))
        await file.close()

        // F8 on the receiver's side only forgets the room.
        let forget = await run(other, DeleteOperation(paths: [room], toTrash: false, registry: other.registry))
        #expect(forget.state == .finished, "\(forget.log)")
        #expect(try await names(otherProvider, root).isEmpty)

        // F8 on the sender's side deletes it on Wormhole.
        let delete = await run(s, DeleteOperation(paths: [room], toTrash: false, registry: s.registry))
        #expect(delete.state == .finished, "\(delete.log)")
        #expect(try await names(provider, root).isEmpty)
        other.host.announced = []
        other.host.answers = [.text(link)]
        other.commands.perform(CommandID(rawValue: "plugin.basil.wormhole.openLink"), in: other.host)
        #expect(await other.wait { !other.host.announced.isEmpty })
        #expect(other.host.announced.first?.contains("expired or was deleted") == true, "\(other.host.announced)")
    }

    /// Wormhole counts every request for download access as a download and deletes the room
    /// when none are left (410). Basil keeps the access, and asks before using a room's last one.
    @Test func readingUsesOneDownloadAndAsksBeforeTheLast() async throws {
        let s = try Setup()
        try await install(s)
        let location = ProviderLocation(provider: ProviderID("plugin.basil.wormhole.rooms"))
        let root = VFSPath(location: location, path: "/")
        let file = s.root.appendingPathComponent("probe.txt")
        try Data("probe\n".utf8).write(to: file)

        func send(downloads: Int) async throws -> (VFSPath, String) {
            let item = await run(s, TransferOperation(mode: .copy, sources: [.local(file.path)], target: root,
                                                      registry: s.registry, options: SecureCopyOptions(),
                                                      choices: ["lifetime": "3600", "downloads": String(downloads)]))
            #expect(item.state == .finished, "\(item.log)")
            let provider = try s.registry.provider(for: location)
            let room = root.appending(try await names(provider, root).last!)
            let link = try await (provider as! any SharedLinkProvider).sharedLink(for: room).absoluteString
            return (room, String(link.split(separator: "/").last!.split(separator: "#").first!))
        }
        func status(_ id: String) async throws -> Int {
            let (_, r) = try await URLSession.shared.data(from: URL(string: "https://wormhole.app/api/room/\(id)/salt")!)
            return (r as! HTTPURLResponse).statusCode
        }
        func read(_ room: VFSPath) async throws -> String {
            let provider = try s.registry.provider(for: location) as! any WritableProvider
            let f = try await provider.openForReading(room.appending("probe.txt"), bypassCache: false)
            defer { Task { await f.close() } }
            return String(decoding: try await f.read(at: 0, count: 100), as: UTF8.self)
        }

        // One download: refused unless confirmed, and the room stays.
        let (one, oneID) = try await send(downloads: 1)
        s.host.answers = [.cancelled]
        await #expect(throws: VFSError.self) { _ = try await read(one) }
        #expect(try await status(oneID) == 200)
        s.host.answers = [.confirmed]
        #expect(try await read(one) == "probe\n")
        try await Task.sleep(for: .seconds(2))
        #expect(try await status(oneID) == 410)

        // Five downloads: read, reload the plugin, read again: one download used.
        let (five, fiveID) = try await send(downloads: 5)
        #expect(try await read(five) == "probe\n")
        await s.manager.reload("basil.wormhole")
        #expect(try await read(five) == "probe\n")
        let secret = try #require(s.secrets.secret(for: "basil.wormhole/room/\(fiveID)"))
        let fields = try #require(try JSONSerialization.jsonObject(with: Data(secret.utf8)) as? [String: Any])
        let key = try #require(PluginBytes.base64(fields["key"] as! String))
        let salt = try #require(PluginBytes.base64(fields["salt"] as! String))
        let reader = PluginBytes.derive(key, salt: salt, info: Data("authentication".utf8), length: 16)
        var request = URLRequest(url: URL(string: "https://wormhole.app/api/room/\(fiveID)")!)
        request.setValue("Bearer sync-v1 " + reader.base64EncodedString(), forHTTPHeaderField: "Authorization")
        let (body, _) = try await URLSession.shared.data(for: request)
        let room = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(room["remainingDownloads"] as? Int == 4, "\(room)")
        let delete = await run(s, DeleteOperation(paths: [five], toTrash: false, registry: s.registry))
        #expect(delete.state == .finished, "\(delete.log)")
    }
}
