import BasilCore
import Foundation
import Synchronization

/// basil.store: values a plugin keeps between launches, as one JSON object in
/// "Plugin Data/<plugin id>.json" next to the Plugins folder. Written through a partial file
/// after every change.
final class PluginStore: Sendable {
    let file: URL
    private let values: Mutex<[String: LuaValue]>

    init(file: URL) {
        self.file = file
        var loaded: [String: LuaValue] = [:]
        if let data = try? Data(contentsOf: file), let value = try? PluginJSON.decode(data) {
            loaded = value.fields
        }
        values = Mutex(loaded)
    }

    func get(_ key: String) -> LuaValue { values.withLock { $0[key] ?? .nil } }

    func set(_ key: String, _ value: LuaValue) throws {
        if !value.isNil { _ = try PluginJSON.encode(value) }
        let snapshot = values.withLock { v in
            if value.isNil { v.removeValue(forKey: key) } else { v[key] = value }
            return v
        }
        let text = try PluginJSON.encode(snapshot.isEmpty ? .record([:]) : .record(snapshot))
        let folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let partial = folder.appendingPathComponent(".basil-partial-\(UUID().uuidString)-\(file.lastPathComponent)")
        try Data(text.utf8).write(to: partial)
        if rename(partial.path, file.path) != 0 {
            try? FileManager.default.removeItem(at: partial)
            throw PluginBytes.Problem("the plugin's data could not be saved: \(String(cString: strerror(errno)))")
        }
    }
}

/// basil.secrets: text kept in the Keychain (passwords, keys), under "<plugin id>/<name>".
struct PluginSecrets: Sendable {
    let store: any SecretStore
    let prefix: String

    func get(_ name: String) -> String? { store.secret(for: prefix + name) }

    func set(_ name: String, _ value: String?) {
        if let value { store.save(value, for: prefix + name) } else { store.remove(for: prefix + name) }
    }
}
