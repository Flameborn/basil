import BasilCore
import BasilOperations
import BasilVFS
import Foundation
import Testing
@testable import BasilPlugins

/// The plugin API added for upload services: bytes helpers, the store and secrets, ranged
/// reads, walking, and providers that receive copies, delete whole folders and give links.
@MainActor
@Suite struct PluginAPITests {
    @Test func bytesHelpersMatchPublishedExamples() async throws {
        let s = try Setup()
        try s.write("bytes", #"""
        local b64 = basil.base64
        -- RFC 8188, 3.1: "I am the walrus" with one 4096-byte record.
        local key = b64.decode("yqdlZ-tYemfogSmv7Ws5PQ")
        local salt = b64.decode("I1BsxtFttlv3u_Oo94xnmw")
        local body = basil.crypto.ece.encrypt{ key = key, salt = salt, recordSize = 4096, data = "I am the walrus", final = true }
        local whole = basil.crypto.ece.header{ salt = salt, recordSize = 4096 } .. body
        print("ece", b64.encode(whole, { url = true }))
        print("ece back", basil.crypto.ece.decrypt{ key = key, salt = salt, recordSize = 4096, data = body, final = true })
        -- Records encrypted in two calls decrypt in any range.
        local text = string.rep("0123456789", 100)
        local a = basil.crypto.ece.encrypt{ key = key, salt = salt, recordSize = 117, data = text:sub(1, 300) }
        local b = basil.crypto.ece.encrypt{ key = key, salt = salt, recordSize = 117, record = 3, data = text:sub(301), final = true }
        local all = a .. b
        print("ece split", basil.crypto.ece.decrypt{ key = key, salt = salt, recordSize = 117, data = all, final = true } == text)
        print("ece middle", basil.crypto.ece.decrypt{ key = key, salt = salt, recordSize = 117, record = 2,
              data = all:sub(2 * 117 + 1, 5 * 117) } == text:sub(201, 500))
        print("ece wrong", pcall(basil.crypto.ece.decrypt, { key = salt, salt = salt, recordSize = 117, data = a }))
        print("ece short", pcall(basil.crypto.ece.encrypt, { key = key, salt = salt, recordSize = 117, data = "abc" }))
        -- RFC 5869, test case 1.
        local okm = basil.crypto.hkdf{ key = basil.hex.decode(string.rep("0b", 22)), salt = basil.hex.decode("000102030405060708090a0b0c"),
                                       info = basil.hex.decode("f0f1f2f3f4f5f6f7f8f9"), length = 42 }
        print("hkdf", basil.hex.encode(okm))
        print("sha1", basil.hash("sha1", "abc"))
        print("sha256 binary", #basil.hash("sha256", "abc", { binary = true }))
        print("hmac", basil.hmac("sha256", "key", "The quick brown fox jumps over the lazy dog"))
        local nonce = basil.crypto.random(16)
        local sealed = basil.crypto.encrypt{ key = key, nonce = nonce, data = "secret", aad = "x" }
        print("gcm", #sealed, basil.crypto.decrypt{ key = key, nonce = nonce, data = sealed, aad = "x" })
        print("gcm wrong", pcall(basil.crypto.decrypt, { key = key, nonce = nonce, data = sealed }))
        print("base64", b64.encode("\255\254"), b64.encode("\255\254", { url = true }), b64.decode("__4") == "\255\254")
        local json = basil.json.encode{ a = 1, list = { 1, 2.5, "x" }, yes = true }
        local back = basil.json.decode(json)
        print("json", back.a, back.list[2], back.list[3], back.yes, basil.json.decode("null"), basil.json.encode({}))
        local t = os.clock()
        basil.command{ id = "nap", title = "Nap", run = function()
          local start = os.time()
          basil.sleep(0.05)
          basil.announce("slept")
        end }
        """#)
        await s.enable("bytes")
        let log = try #require(s.entry("bytes")).log
        #expect(log.contains("ece\tI1BsxtFttlv3u_Oo94xnmwAAEAAA-NAVub2qFgBEuQKRapoZu-IxkIva3MEB1PD-ly8Thjg"), "\(log)")
        #expect(log.contains("ece back\tI am the walrus"))
        #expect(log.contains("ece split\ttrue"))
        #expect(log.contains("ece middle\ttrue"))
        #expect(log.contains { $0.hasPrefix("ece wrong\tfalse\t") && $0.contains("record 0 could not be decrypted") })
        #expect(log.contains { $0.hasPrefix("ece short\tfalse\t") && $0.contains("only the final record") })
        #expect(log.contains("hkdf\t3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"))
        #expect(log.contains("sha1\ta9993e364706816aba3e25717850c26c9cd0d89d"))
        #expect(log.contains("sha256 binary\t32"))
        #expect(log.contains("hmac\tf7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8"))
        #expect(log.contains("gcm\t22\tsecret"))
        #expect(log.contains { $0.hasPrefix("gcm wrong\tfalse\t") && $0.contains("the data could not be decrypted") })
        #expect(log.contains("base64\t//4=\t__4\ttrue"))
        #expect(log.contains("json\t1\t2.5\tx\ttrue\tnil\t{}"))
        s.commands.perform(CommandID(rawValue: "plugin.bytes.nap"), in: s.host)
        #expect(await s.wait { s.host.announced == ["slept"] })
    }

    @Test func storeAndSecretsLastAcrossReloads() async throws {
        let s = try Setup()
        try s.write("keeper", """
        local runs = (basil.store.get("runs") or 0) + 1
        basil.store.set("runs", runs)
        basil.store.set("list", { "a", { b = 2 } })
        if runs == 1 then basil.secrets.set("token", "s3cret") end
        local list = basil.store.get("list")
        print("run", runs, list[1], list[2].b, basil.secrets.get("token"), basil.secrets.get("other"))
        basil.store.set("gone", 1)
        basil.store.set("gone", nil)
        print("gone", basil.store.get("gone"))
        if runs == 2 then basil.secrets.set("token", nil) end
        """)
        await s.enable("keeper")
        await s.manager.reload("keeper")
        let log = try #require(s.entry("keeper")).log
        #expect(log.contains("run\t1\ta\t2\ts3cret\tnil"), "\(log)")
        #expect(log.contains("run\t2\ta\t2\ts3cret\tnil"))
        #expect(log.contains("gone\tnil"))
        #expect(s.secrets.secret(for: "keeper/token") == nil)
        let file = s.manager.dataFolder.appendingPathComponent("keeper.json")
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        #expect(saved?["runs"] as? Int == 2)
    }

    /// A plugin of a place that keeps what is sent to it in its store, reads in ranges, removes
    /// whole folders and gives links.
    static let receiver = """
    local place
    local function stored() return basil.store.get("sent") or {} end
    place = basil.provider{
      id = "box", title = "Box",
      caveats = { "Box reads each file once." },
      list = function(path)
        if path.path ~= "/" then return {} end
        local items = {}
        for name, entry in pairs(stored()) do items[#items + 1] = { name = name, kind = "folder" } end
        return items
      end,
      read = function(path, offset, length)
        return string.sub(string.rep("abcdefghij", 50), offset + 1, offset + length)
      end,
      receive = function(target, items, op)
        local sent = stored()
        local name = items[1].name
        local files = {}
        for _, item in ipairs(basil.fs.walk(items[1])) do
          if item.kind == "file" then
            op:file(item)
            local text = basil.fs.read(item, { offset = 1, length = 3 })
            op:sent(item.size)
            files[#files + 1] = item.relative .. "=" .. text
          end
        end
        table.sort(files)
        if basil.store.get("slow") then basil.sleep(0.6) end
        sent[name] = table.concat(files, ",")
        basil.store.set("sent", sent)
        basil.store.set("target", target.path)
      end,
      remove = function(path)
        local sent = stored()
        basil.store.set("removed", (basil.store.get("removed") or "") .. path.path .. ";")
        sent[path.path:sub(2)] = nil
        basil.store.set("sent", sent)
      end,
      link = function(path) return "https://example.com/share" .. path.path end,
    }
    """

    func folderToSend(in s: Setup) throws -> URL {
        let folder = s.root.appendingPathComponent("Photos")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("2024"), withIntermediateDirectories: true)
        try "0123456789".write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "abcdef".write(to: folder.appendingPathComponent("2024/b.txt"), atomically: true, encoding: .utf8)
        return folder
    }

    func run(_ s: Setup, _ operation: any QueueOperation) async -> QueueItem {
        let item = s.host.queue.add(operation)
        _ = await s.wait { item.state.isDone }
        return item
    }

    @Test func providersReceiveCopiesWholeAndMovesDeleteSources() async throws {
        let s = try Setup()
        try s.write("box", Self.receiver)
        await s.enable("box")
        let location = ProviderLocation(provider: ProviderID("plugin.box.box"))
        let root = VFSPath(location: location, path: "/")
        let photos = try folderToSend(in: s)
        let provider = try #require(try s.registry.provider(for: location) as? any WritableProvider)
        #expect(provider.capabilities.contains(.write) && provider.capabilities.contains(.read))
        #expect(provider.destinationCaveats == ["Box reads each file once."])

        let copy = await run(s, TransferOperation(mode: .copy, sources: [.local(photos.path)], target: root,
                                                  registry: s.registry, options: SecureCopyOptions()))
        #expect(copy.state == .finished, "\(copy.log)")
        #expect(copy.log.contains("Not guaranteed: Box reads each file once."))
        #expect(copy.transfer?.bytesDone == 16)
        let plugin = try #require(s.manager.plugin("box"))
        #expect(plugin.store.get("sent")["Photos"].string == "Photos/2024/b.txt=bcd,Photos/a.txt=123")
        #expect(plugin.store.get("target").string == "/")

        // Read in ranges by the copy engine.
        let out = s.root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let file = try await provider.openForReading(root.appending("x"), bypassCache: false)
        #expect(try await file.read(at: 12, count: 5) == Data("cdefg".utf8))
        await file.close()

        // Delete hands the plugin the whole folder; Copy Link asks it.
        let delete = await run(s, DeleteOperation(paths: [root.appending("Photos")], toTrash: false, registry: s.registry))
        #expect(delete.state == .finished, "\(delete.log)")
        #expect(plugin.store.get("removed").string == "/Photos;")
        let links = try #require(provider as? any SharedLinkProvider)
        #expect(links.canShareLinks)
        #expect(try await links.sharedLink(for: root.appending("Photos")).absoluteString == "https://example.com/share/Photos")

        // A move deletes the sources once the plugin took them.
        let move = await run(s, TransferOperation(mode: .move, sources: [.local(photos.path)], target: root,
                                                  registry: s.registry, options: SecureCopyOptions()))
        #expect(move.state == .finished, "\(move.log)")
        #expect(!FileManager.default.fileExists(atPath: photos.path))
        #expect(plugin.store.get("sent")["Photos"].string == "Photos/2024/b.txt=bcd,Photos/a.txt=123")
    }

    @Test func providersAddControlsToTheCopyDialog() async throws {
        let s = try Setup()
        try s.write("send", """
        basil.provider{
          id = "send", title = "Send",
          list = function(path) return {} end,
          options = function(target)
            if target.path ~= "/" then return nil end
            return {
              { id = "hours", title = "Link works for", choices = { { 1, "1 hour" }, { 24, "24 hours" } }, default = 24,
                help = "After that the link stops working." },
              { id = "color", title = "Colour", choices = { "red", "green" } },
              { id = "notify", title = "Tell me when it is downloaded", kind = "toggle", default = true },
            }
          end,
          receive = function(target, items, op, options)
            basil.store.set("got", type(options.hours) .. ":" .. tostring(options.hours) .. "," .. options.color
              .. "," .. tostring(options.notify))
          end,
        }
        """)
        await s.enable("send")
        let root = VFSPath(location: ProviderLocation(provider: ProviderID("plugin.send.send")), path: "/")
        let receiver = try #require(try s.registry.provider(for: root.location) as? any ReceivingProvider)
        let options = try await receiver.transferOptions(into: root, mode: .copy)
        #expect(options == [
            RemoteOption(key: "hours", title: "Link works for",
                         kind: .choice([.init(value: "1", title: "1 hour"), .init(value: "24", title: "24 hours")], default: "24"),
                         help: "After that the link stops working."),
            RemoteOption(key: "color", title: "Colour",
                         kind: .choice([.init(value: "red", title: "red"), .init(value: "green", title: "green")], default: "red")),
            RemoteOption(key: "notify", title: "Tell me when it is downloaded", kind: .toggle(default: true)),
        ])
        #expect(try await receiver.transferOptions(into: root.appending("x"), mode: .copy).isEmpty)

        let plugin = try #require(s.manager.plugin("send"))
        let file = s.root.appendingPathComponent("f.txt")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        // Chosen in the dialog: numbers stay numbers.
        let chosen = await run(s, TransferOperation(mode: .copy, sources: [.local(file.path)], target: root, registry: s.registry,
                                                    options: SecureCopyOptions(),
                                                    choices: ["hours": "1", "color": "green", "notify": "false"]))
        #expect(chosen.state == .finished, "\(chosen.log)")
        #expect(plugin.store.get("got").string == "number:1,green,false")
        // Without the dialog (a plugin's basil.copy): the defaults.
        let plain = await run(s, TransferOperation(mode: .copy, sources: [.local(file.path)], target: root, registry: s.registry,
                                                   options: SecureCopyOptions()))
        #expect(plain.state == .finished, "\(plain.log)")
        #expect(plugin.store.get("got").string == "number:24,red,true")
    }

    @Test func aSourceChangedWhileSentFailsTheMoveAndKeepsIt() async throws {
        let s = try Setup()
        try s.write("box", Self.receiver)
        await s.enable("box")
        let plugin = try #require(s.manager.plugin("box"))
        try plugin.store.set("slow", .bool(true))
        let root = VFSPath(location: ProviderLocation(provider: ProviderID("plugin.box.box")), path: "/")
        let photos = try folderToSend(in: s)
        let item = s.host.queue.add(TransferOperation(mode: .move, sources: [.local(photos.path)], target: root,
                                                      registry: s.registry, options: SecureCopyOptions()))
        try await Task.sleep(for: .milliseconds(300))
        let handle = try FileHandle(forWritingTo: photos.appendingPathComponent("a.txt"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("more".utf8))
        try handle.close()
        _ = await s.wait { item.state.isDone }
        guard case .failed(let reason) = item.state else { Issue.record("\(item.state)"); return }
        #expect(reason.contains("a.txt changed while it was sent"), "\(reason)")
        #expect(item.log.contains { $0.hasPrefix("Changed while it was sent: ") && $0.hasSuffix("/Photos/a.txt") })
        #expect(FileManager.default.fileExists(atPath: photos.appendingPathComponent("a.txt").path))
    }

    @Test func dialogsOfQueueItemsWaitForADecision() async throws {
        let s = try Setup()
        try s.write("asker", """
        basil.provider{
          id = "p", title = "Asker",
          list = function(path) return {} end,
          receive = function(target, items, op)
            local n = basil.choose("How long?", { "1 hour", "1 day" })
            op:log("chose " .. tostring(n))
          end,
        }
        basil.command{ id = "plain", title = "Plain", run = function() basil.confirm("Sure?") end }
        """)
        await s.enable("asker")
        let root = VFSPath(location: ProviderLocation(provider: ProviderID("plugin.asker.p")), path: "/")
        let file = s.root.appendingPathComponent("one.txt")
        try "1".write(to: file, atomically: true, encoding: .utf8)
        s.host.answers = [.chosen(1)]
        let item = await run(s, TransferOperation(mode: .copy, sources: [.local(file.path)], target: root,
                                                  registry: s.registry, options: SecureCopyOptions()))
        #expect(item.state == .finished, "\(item.log)")
        #expect(item.log.contains("Waiting for a decision: How long?"))
        #expect(item.log.contains { $0.contains("chose 2") })
        #expect(!item.isWaitingForDecision)
        s.commands.perform(CommandID(rawValue: "plugin.asker.plain"), in: s.host)
        #expect(await s.wait { s.host.asked.count == 2 })
        #expect(s.host.waitingWhenAsked == [true, false])
    }

    @Test func pluginErrorsInProvidersReadAsSentences() async throws {
        let s = try Setup()
        try s.write("picky", """
        basil.provider{
          id = "p", title = "Picky",
          list = function(path) return {} end,
          receive = function(target, items, op) error("Copy into the top folder only.", 0) end,
        }
        """)
        await s.enable("picky")
        let root = VFSPath(location: ProviderLocation(provider: ProviderID("plugin.picky.p")), path: "/Inner")
        let file = s.root.appendingPathComponent("one.txt")
        try "1".write(to: file, atomically: true, encoding: .utf8)
        let item = await run(s, TransferOperation(mode: .copy, sources: [.local(file.path)], target: root,
                                                  registry: s.registry, options: SecureCopyOptions()))
        guard case .failed(let reason) = item.state else { Issue.record("\(item.state)"); return }
        #expect(reason.contains("Copy into the top folder only."), "\(reason)")
        #expect(!reason.contains("stack traceback"))
    }
}
