import BasilCore
import BasilOperations
import BasilVFS
import Foundation

/// A plugin's column: the pane asks it for each folder it shows (off the main thread), Lua's
/// fill(folder, items) answers a table of text by item name, or nil where the column does not apply.
struct PluginColumnAnnotator: ColumnAnnotator {
    let column: ColumnID
    weak var plugin: Plugin?
    let fill: Int32

    func annotations(for directory: VFSPath, registry: ProviderRegistry) async -> ColumnAnnotation? {
        guard let plugin, let provider = try? registry.provider(for: directory.location) else { return nil }
        var items: [FileItem] = []
        do { for try await batch in provider.list(directory) { items += batch } } catch { return nil }
        do {
            let answer = try await plugin.runtime.call(fill, [plugin.value(directory), .array(items.map(plugin.value))])
            guard let table = answer.first, case .table = table else { return nil }
            return ColumnAnnotation(byName: table.fields.compactMapValues(\.string))
        } catch {
            plugin.report(error, while: "filling a column")
            return nil
        }
    }
}

/// A folder tree a plugin's Lua code lists (basil.provider): browsed like any folder, read with
/// F3 and copied out with F5 when the plugin gives a read function. With `receive`, F5 and F6
/// into it hand the plugin everything copied at once; with `remove`, F8 deletes files and whole
/// folders through it; with `link`, Copy Link asks it.
final class LuaProvider: ReceivingProvider, SharedLinkProvider, @unchecked Sendable {
    let location: ProviderLocation
    let title: String
    weak var plugin: Plugin?
    let listFunction: Int32
    let readFunction: Int32?
    let itemFunction: Int32?
    let receiveFunction: Int32?
    let removeFunction: Int32?
    let linkFunction: Int32?
    let caveats: [String]
    /// `options`: the controls of the F5 / F6 dialog, a list or a function(target) giving one.
    let optionsSpec: LuaValue

    init(location: ProviderLocation, title: String, plugin: Plugin, list: Int32, read: Int32?, item: Int32?,
         receive: Int32? = nil, remove: Int32? = nil, link: Int32? = nil, caveats: [String] = [],
         options: LuaValue = .nil) {
        self.location = location
        self.title = title
        self.plugin = plugin
        listFunction = list
        readFunction = read
        itemFunction = item
        receiveFunction = receive
        removeFunction = remove
        linkFunction = link
        self.caveats = caveats
        optionsSpec = options
    }

    var capabilities: ProviderCapabilities {
        var c: ProviderCapabilities = []
        if readFunction != nil { c.insert(.read) }
        if receiveFunction != nil || removeFunction != nil { c.insert(.write) }
        return c
    }

    private func live() throws -> Plugin {
        guard let plugin else { throw VFSError.failed("The plugin of \(title) is turned off") }
        return plugin
    }

    /// Calls one of the provider's Lua functions. A Lua error becomes a VFS error with the
    /// error's first line, which the queue and the pane show.
    private func call(_ function: Int32, _ args: [LuaValue]) async throws -> [LuaValue] {
        let plugin = try live()
        do {
            return try await plugin.runtime.call(function, args)
        } catch let error as PluginError {
            plugin.onLog("Error in \(title): \(error.message)")
            throw VFSError.failed(Self.firstLine(error.message))
        }
    }

    static func firstLine(_ message: String) -> String {
        message.split(separator: "\n").first.map(String.init) ?? message
    }

    /// One entry of a listing from Lua: { name =, kind = "file" | "folder" | "link", size =, modified =, created =, hidden = }.
    static func item(_ value: LuaValue, at path: VFSPath) -> FileItem {
        let kind: FileItem.Kind = switch value["kind"].string ?? "file" {
        case "folder", "directory": .directory
        case "link": .symlink(target: .unknown)
        case "folderlink": .symlink(target: .directory)
        case "other": .other
        default: .file
        }
        return FileItem(path: path, kind: kind, size: value["size"].number.map { Int64($0) },
                        modified: value["modified"].number.map { Date(timeIntervalSince1970: $0) },
                        created: value["created"].number.map { Date(timeIntervalSince1970: $0) },
                        isHidden: value["hidden"].bool ?? path.name.hasPrefix("."))
    }

    func entries(_ directory: VFSPath) async throws -> [FileItem] {
        let plugin = try live()
        let answer = try await call(listFunction, [plugin.value(directory)])
        guard let list = answer.first else { return [] }
        if case .nil = list { throw VFSError.notFound(directory) }
        return list.list.compactMap { entry -> FileItem? in
            guard let name = entry["name"].string, !name.isEmpty, !name.contains("/") else { return nil }
            return Self.item(entry, at: directory.appending(name))
        }
    }

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[FileItem], Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(try await self.entries(directory))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func item(at path: VFSPath) async throws -> FileItem {
        if path.isRoot { return FileItem(path: path, kind: .directory) }
        let plugin = try live()
        if let itemFunction {
            let answer = try await call(itemFunction, [plugin.value(path)])
            guard let value = answer.first, case .table = value else { throw VFSError.notFound(path) }
            return Self.item(value, at: path)
        }
        guard let parent = path.parent, let found = try await entries(parent).first(where: { $0.name == path.name }) else {
            throw VFSError.notFound(path)
        }
        return found
    }

    func watch(_ directory: VFSPath) -> AsyncStream<VFSChange>? { nil }

    // MARK: Reading

    func fingerprint(of path: VFSPath) async throws -> FileFingerprint {
        let item = try await item(at: path)
        let kind: FileFingerprint.Kind = switch item.kind {
        case .file: .file
        case .directory: .directory
        case .symlink: .symlink
        case .other: .other
        }
        return FileFingerprint(kind: kind, size: item.size ?? 0,
                               modifiedNanos: item.modified.map { Int64($0.timeIntervalSince1970 * 1_000_000_000) })
    }

    func metadata(of path: VFSPath) async throws -> FileMetadata {
        let item = try await item(at: path)
        var metadata = FileMetadata()
        if let date = item.modified {
            metadata.modified = timespec(tv_sec: Int(date.timeIntervalSince1970), tv_nsec: 0)
        }
        return metadata
    }

    func openForReading(_ path: VFSPath, bypassCache: Bool) async throws -> any ReadableFile {
        guard let readFunction else { throw VFSError.unsupported("reading files of \(title)") }
        return LuaReadFile(provider: self, path: path, read: readFunction)
    }

    /// read(path, offset, length): the bytes there, or the whole file (kept for the next reads).
    fileprivate func read(_ function: Int32, _ path: VFSPath, at offset: Int64, count: Int) async throws -> Data {
        let plugin = try live()
        let answer = try await call(function, [plugin.value(path), .number(Double(offset)), .number(Double(count))])
        guard let data = answer.first?.data else { throw VFSError.notFound(path) }
        return data
    }

    func volumeIdentifier(of path: VFSPath) async throws -> String? { location.provider.rawValue }
    func readSymlink(_ path: VFSPath) async throws -> String { throw VFSError.unsupported("links of \(title)") }

    // MARK: Receiving, removing, links

    func receives(into folder: VFSPath) -> Bool { receiveFunction != nil }
    var receiverTitle: String { title }

    func transferOptions(into folder: VFSPath, mode: TransferMode) async throws -> [RemoteOption] {
        try await luaOptions(into: folder).map(\.option)
    }

    /// The dialog controls the plugin gives for copies into `folder`, with each choice's Lua
    /// value (a number stays a number in `receive`).
    private func luaOptions(into folder: VFSPath) async throws -> [LuaTransferOption] {
        guard receiveFunction != nil else { return [] }
        var list = optionsSpec
        if let function = optionsSpec.function {
            let plugin = try live()
            list = try await call(function, [plugin.value(folder)]).first ?? .nil
        }
        return list.list.compactMap(LuaTransferOption.init)
    }

    func receive(_ items: [VFSPath], into folder: VFSPath, choices: [String: String], context: OperationContext,
                 monitor: any TransferMonitor) async throws {
        guard let receiveFunction else { throw readOnly }
        let plugin = try live()
        var chosen: [String: LuaValue] = [:]
        for option in try await luaOptions(into: folder) {
            chosen[option.option.key] = option.value(choices[option.option.key])
        }
        var values: [LuaValue] = []
        for item in items {
            let provider = try plugin.registry.provider(for: item.location)
            values.append(plugin.value(try await provider.item(at: item)))
        }
        let tracker = ReceiveMonitor(monitor: monitor, target: folder)
        let id = plugin.add(context)
        plugin.state.withLock { $0.monitors[id] = tracker }
        defer {
            tracker.finish()
            plugin.removeContext(id)
            _ = plugin.state.withLock { $0.monitors.removeValue(forKey: id) }
        }
        context.log("Plugin \(plugin.manifest.name)")
        do {
            _ = try await call(plugin.runtime.operationRunner,
                               [.function(receiveFunction), .number(Double(id)), .array([.record(chosen)]),
                                plugin.value(folder), .array(values)])
        } catch {
            if context.isCancelled { throw CancellationError() }
            throw error
        }
    }

    var removesFolderTrees: Bool { removeFunction != nil }

    func remove(_ path: VFSPath) async throws {
        guard let removeFunction else { throw readOnly }
        _ = try await call(removeFunction, [try live().value(path)])
    }

    var canShareLinks: Bool { linkFunction != nil }

    func sharedLink(for path: VFSPath, lifetime: LinkLifetime?) async throws -> URL {
        guard let linkFunction else { throw VFSError.unsupported("links to items of \(title)") }
        let answer = try await call(linkFunction, [try live().value(path)])
        guard let text = answer.first?.string, let url = URL(string: text), url.scheme != nil else {
            throw VFSError.failed("\(title) has no link for \(path.name)")
        }
        return url
    }

    var destinationCaveats: [String] { caveats }

    // MARK: Changes the plugin does not make

    private var readOnly: VFSError { .unsupported("changing \(title)") }
    func applyMetadata(_ metadata: FileMetadata, to path: VFSPath) async throws -> [String] { throw readOnly }
    func createFile(_ path: VFSPath) async throws -> any WritableFile { throw readOnly }
    func rename(_ from: VFSPath, to: VFSPath, replacing: Bool) async throws { throw readOnly }
    func clone(_ from: VFSPath, to: VFSPath) async throws { throw readOnly }
    func makeDirectory(_ path: VFSPath) async throws { throw readOnly }
    func synchronize(_ path: VFSPath) async throws {}
    func createSymlink(_ path: VFSPath, target: String) async throws { throw readOnly }
}

/// One control of a plugin's `options`: { id =, title =, choices = { {value, title}, ... }, default =,
/// help = } is a pop-up (a choice may also be a plain value, its own title, or { value =, title = });
/// { id =, title =, kind = "toggle", default = true } is a checkbox.
struct LuaTransferOption {
    let option: RemoteOption
    /// The Lua value of each choice, by its text.
    let values: [String: LuaValue]

    init?(_ spec: LuaValue) {
        guard let key = spec["id"].string, !key.isEmpty, let title = spec["title"].string, !title.isEmpty else { return nil }
        let help = spec["help"].string
        let choices = spec["choices"].list
        if spec["kind"].string == "toggle" || choices.isEmpty {
            option = RemoteOption(key: key, title: title, kind: .toggle(default: spec["default"].bool ?? false), help: help)
            values = [:]
            return
        }
        var list: [RemoteOption.Choice] = []
        var values: [String: LuaValue] = [:]
        for choice in choices {
            let value: LuaValue
            let text: String?
            if case .table = choice {
                value = choice["value"].isNil ? choice.list.first ?? .nil : choice["value"]
                text = choice["title"].string ?? (choice.list.count > 1 ? choice.list[1].string : value.string)
            } else {
                value = choice
                text = choice.string
            }
            guard let string = value.string, let text, values[string] == nil else { continue }
            list.append(.init(value: string, title: text))
            values[string] = value
        }
        guard let first = list.first else { return nil }
        let wanted = spec["default"].string
        let initial = list.first { $0.value == wanted }?.value ?? first.value
        option = RemoteOption(key: key, title: title, kind: .choice(list, default: initial), help: help)
        self.values = values
    }

    /// What `receive` gets for `chosen` (the default when nothing or something unknown was chosen).
    func value(_ chosen: String?) -> LuaValue {
        let text = chosen ?? option.defaultValue
        switch option.kind {
        case .toggle(let on): return .bool(chosen.map { $0 == "true" } ?? on)
        case .choice(_, let initial): return values[text] ?? values[initial] ?? .nil
        }
    }
}

/// A file of a plugin's provider being read: each read asks the plugin for that range. When the
/// plugin answers with more than was asked for, that is the whole file, kept for the next reads.
actor LuaReadFile: ReadableFile {
    let provider: LuaProvider
    let path: VFSPath
    let function: Int32
    private var whole: Data?

    init(provider: LuaProvider, path: VFSPath, read: Int32) {
        self.provider = provider
        self.path = path
        function = read
    }

    func read(at offset: Int64, count: Int) async throws -> Data {
        if let whole { return BytesFile(data: whole).slice(at: offset, count: count) }
        let data = try await provider.read(function, path, at: offset, count: count)
        if data.count > count {
            whole = data
            return BytesFile(data: data).slice(at: offset, count: count)
        }
        return data
    }

    func close() async { whole = nil }
}

/// File contents a plugin handed over.
struct BytesFile: ReadableFile {
    let data: Data
    func slice(at offset: Int64, count: Int) -> Data {
        let start = Int(min(offset, Int64(data.count)))
        return data.subdata(in: start..<min(data.count, start + count))
    }
    func read(at offset: Int64, count: Int) async throws -> Data { slice(at: offset, count: count) }
    func close() async {}
}

/// What a plugin's receive reports about the file it is sending (op:file, op:sent), turned
/// into the copy engine's progress calls, so the progress window shows the file, speed and time left.
final class ReceiveMonitor: @unchecked Sendable {
    let monitor: any TransferMonitor
    let target: VFSPath
    private let lock = NSLock()
    private var open = false
    private var sentSoFar: Int64 = 0

    init(monitor: any TransferMonitor, target: VFSPath) {
        self.monitor = monitor
        self.target = target
    }

    func start(_ source: VFSPath, size: Int64) {
        lock.lock()
        defer { lock.unlock() }
        if open { monitor.fileFinished(skipped: false) }
        open = true
        sentSoFar = 0
        monitor.fileStarted(source, to: target.appending(source.name), size: size)
    }

    func sent(_ bytes: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard open else { return }
        if bytes > sentSoFar { monitor.transferred(bytes: bytes - sentSoFar) }
        sentSoFar = max(sentSoFar, bytes)
        monitor.fileProgress(bytes: bytes)
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        if open { monitor.fileFinished(skipped: false) }
        open = false
    }
}

/// A queue item written in Lua (basil.operation): run(op) runs off the main actor in the
/// plugin's state and reports through op.progress, op.log, op.items and op.checkpoint.
struct PluginOperation: QueueOperation {
    let title: String
    let kind: OperationKind
    let plugin: Plugin
    let run: Int32

    func run(_ context: OperationContext) async throws {
        let id = plugin.add(context)
        defer { plugin.removeContext(id) }
        context.log("Plugin \(plugin.manifest.name)")
        do {
            _ = try await plugin.runtime.call(plugin.runtime.operationRunner, [.function(run), .number(Double(id)), .nil])
        } catch {
            if context.isCancelled { throw CancellationError() }
            throw error
        }
    }
}

/// A plugin's previewer (basil.previewer): files matching its patterns open in Basil's viewer
/// (F3), and Lua's render(item, text) answers the page's HTML body (nil: the text as it is).
struct PluginPreviewer: FilePreviewer {
    let id: String
    let title: String
    let maxSize: Int64
    let filter: NameFilter
    weak var plugin: Plugin?
    let renderFunction: Int32

    func claims(_ item: FileItem) -> Bool { plugin != nil && filter.matches(item.name) }

    func render(_ item: FileItem, text: String) async throws -> String? {
        guard let plugin else { throw PluginError(message: "the plugin was turned off") }
        do {
            let answer = try await plugin.runtime.call(renderFunction, [plugin.value(item), .string(text)])
            return answer.first?.string
        } catch {
            plugin.report(error, while: "showing \(item.name)")
            throw error
        }
    }
}
