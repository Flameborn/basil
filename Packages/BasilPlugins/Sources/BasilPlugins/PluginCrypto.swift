import CryptoKit
import Foundation

/// The plugin API's bytes helpers (basil.crypto, basil.hash, basil.hmac, basil.base64, basil.hex,
/// basil.json): the work runs in Swift, so a plugin needs no Lua code for ciphers, hashes or
/// encodings. All of them answer at once.
enum PluginBytes {
    static func handle(_ name: String, _ a: [LuaValue]) -> APIResult? {
        let first = a.first ?? .nil
        let second = a.count > 1 ? a[1] : .nil
        do {
            switch name {
            case "random":
                guard let count = first.number.map(Int.init), (0...(1 << 20)).contains(count) else {
                    return .failure("basil.crypto.random needs a number of bytes (at most 1 MB)")
                }
                var bytes = [UInt8](repeating: 0, count: count)
                guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
                    return .failure("no random bytes were available")
                }
                return .values([.bytes(Data(bytes))])
            case "hkdf": return try hkdf(first)
            case "encrypt", "decrypt": return try cipher(first, encrypt: name == "encrypt")
            case "eceHeader": return try eceHeader(first)
            case "eceEncrypt", "eceDecrypt": return try ece(first, encrypt: name == "eceEncrypt")
            case "hash":
                guard let algorithm = first.string?.lowercased(), let data = second.data else {
                    return .failure("basil.hash needs an algorithm and data")
                }
                let digest = try hash(algorithm, data)
                return .values([output(digest, a.count > 2 ? a[2] : .nil)])
            case "hmac":
                guard let algorithm = first.string?.lowercased(), let key = second.data, let data = (a.count > 2 ? a[2] : .nil).data else {
                    return .failure("basil.hmac needs an algorithm, a key and data")
                }
                return .values([output(try hmac(algorithm, key, data), a.count > 3 ? a[3] : .nil)])
            case "base64Encode":
                guard let data = first.data else { return .failure("basil.base64.encode needs data") }
                var text = data.base64EncodedString()
                if second["url"].bool == true {
                    text = text.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                }
                if second["padding"].bool == false || (second["url"].bool == true && second["padding"].bool != true) {
                    while text.hasSuffix("=") { text.removeLast() }
                }
                return .values([.string(text)])
            case "base64Decode":
                guard let data = first.string.flatMap(base64) else { return .failure("basil.base64.decode: not Base64 text") }
                return .values([.bytes(data)])
            case "hexEncode":
                guard let data = first.data else { return .failure("basil.hex.encode needs data") }
                return .values([.string(hex(data))])
            case "hexDecode":
                guard let data = first.string.flatMap(unhex) else { return .failure("basil.hex.decode: not hexadecimal text") }
                return .values([.bytes(data)])
            case "jsonEncode":
                return .values([.string(try PluginJSON.encode(first))])
            case "jsonDecode":
                guard let text = first.data else { return .failure("basil.json.decode needs text") }
                return .values([try PluginJSON.decode(text)])
            default:
                return nil
            }
        } catch let error as Problem {
            return .failure(error.message)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    struct Problem: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// Hex text, or the raw bytes with { binary = true }.
    private static func output(_ digest: Data, _ options: LuaValue) -> LuaValue {
        options["binary"].bool == true ? .bytes(digest) : .string(hex(digest))
    }

    static func hex(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(data.count * 2)
        for byte in data {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 15)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func unhex(_ text: String) -> Data? {
        let chars = Array(text.utf8)
        guard chars.count % 2 == 0 else { return nil }
        func value(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: c - 48
            case 65...70: c - 55
            case 97...102: c - 87
            default: nil
            }
        }
        var data = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let high = value(chars[i]), let low = value(chars[i + 1]) else { return nil }
            data.append(high << 4 | low)
            i += 2
        }
        return data
    }

    /// Standard or URL-safe Base64, with or without padding.
    static func base64(_ text: String) -> Data? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }

    static func hash(_ algorithm: String, _ data: Data) throws -> Data {
        switch algorithm {
        case "md5": Data(Insecure.MD5.hash(data: data))
        case "sha1", "sha-1": Data(Insecure.SHA1.hash(data: data))
        case "sha256", "sha-256": Data(SHA256.hash(data: data))
        case "sha384", "sha-384": Data(SHA384.hash(data: data))
        case "sha512", "sha-512": Data(SHA512.hash(data: data))
        default: throw Problem("unknown hash \(algorithm): use md5, sha1, sha256, sha384 or sha512")
        }
    }

    static func hmac(_ algorithm: String, _ key: Data, _ data: Data) throws -> Data {
        let key = SymmetricKey(data: key)
        switch algorithm {
        case "md5": return Data(HMAC<Insecure.MD5>.authenticationCode(for: data, using: key))
        case "sha1", "sha-1": return Data(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: key))
        case "sha256", "sha-256": return Data(HMAC<SHA256>.authenticationCode(for: data, using: key))
        case "sha384", "sha-384": return Data(HMAC<SHA384>.authenticationCode(for: data, using: key))
        case "sha512", "sha-512": return Data(HMAC<SHA512>.authenticationCode(for: data, using: key))
        default: throw Problem("unknown hash \(algorithm): use md5, sha1, sha256, sha384 or sha512")
        }
    }

    // MARK: HKDF and AES-GCM

    /// { key =, salt =, info =, length = 32, hash = "sha256" }
    static func hkdf(_ spec: LuaValue) throws -> APIResult {
        guard let key = spec["key"].data else { throw Problem("basil.crypto.hkdf needs key") }
        let salt = spec["salt"].data ?? Data()
        let info = spec["info"].data ?? Data()
        let length = Int(spec["length"].number ?? 32)
        guard (1...255 * 32).contains(length) else { throw Problem("basil.crypto.hkdf: length is out of range") }
        return .values([.bytes(derive(key, salt: salt, info: info, length: length, hash: spec["hash"].string ?? "sha256"))])
    }

    static func derive(_ key: Data, salt: Data, info: Data, length: Int, hash: String = "sha256") -> Data {
        let ikm = SymmetricKey(data: key)
        let out: SymmetricKey = switch hash.lowercased() {
        case "sha1", "sha-1": HKDF<Insecure.SHA1>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: info, outputByteCount: length)
        case "sha384", "sha-384": HKDF<SHA384>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: info, outputByteCount: length)
        case "sha512", "sha-512": HKDF<SHA512>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: info, outputByteCount: length)
        default: HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: info, outputByteCount: length)
        }
        return out.withUnsafeBytes { Data($0) }
    }

    /// { cipher = "aes-gcm", key =, nonce =, data =, aad = }: ciphertext followed by the 16-byte tag.
    static func cipher(_ spec: LuaValue, encrypt: Bool) throws -> APIResult {
        let which = (spec["cipher"].string ?? "aes-gcm").lowercased()
        guard which == "aes-gcm" else { throw Problem("unknown cipher \(which): use aes-gcm") }
        guard let key = spec["key"].data, [16, 24, 32].contains(key.count) else {
            throw Problem("aes-gcm needs a key of 16, 24 or 32 bytes")
        }
        guard let nonceData = spec["nonce"].data, nonceData.count >= 12 else { throw Problem("aes-gcm needs a nonce of at least 12 bytes") }
        guard let data = spec["data"].data else { throw Problem("aes-gcm needs data") }
        let aad = spec["aad"].data ?? Data()
        let symmetric = SymmetricKey(data: key)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        if encrypt {
            let box = try AES.GCM.seal(data, using: symmetric, nonce: nonce, authenticating: aad)
            return .values([.bytes(box.ciphertext + box.tag)])
        }
        guard data.count >= 16 else { throw Problem("the data is too short to hold a tag") }
        do {
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: data.prefix(data.count - 16), tag: data.suffix(16))
            return .values([.bytes(try AES.GCM.open(box, using: symmetric, authenticating: aad))])
        } catch {
            throw Problem("the data could not be decrypted (wrong key, or damaged)")
        }
    }

    // MARK: Encrypted Content-Encoding (RFC 8188, aes128gcm)

    /// The 21-byte header: salt, record size, an empty key id. { salt =, recordSize = 4096 }
    static func eceHeader(_ spec: LuaValue) throws -> APIResult {
        guard let salt = spec["salt"].data, salt.count == 16 else { throw Problem("the salt must be 16 bytes") }
        let rs = try recordSize(spec)
        var header = salt
        withUnsafeBytes(of: UInt32(rs).bigEndian) { header.append(contentsOf: $0) }
        header.append(0)
        return .values([.bytes(header)])
    }

    static func recordSize(_ spec: LuaValue) throws -> Int {
        let rs = Int(spec["recordSize"].number ?? 4096)
        guard rs >= 18, rs <= Int(UInt32.max) else { throw Problem("recordSize must be at least 18") }
        return rs
    }

    /// Records `record`, `record + 1`, ... of one stream. Encrypting takes plaintext in pieces of
    /// recordSize - 17 bytes (the last may be shorter when `final`); decrypting takes whole
    /// records (the last may be shorter when `final`). { key =, salt =, recordSize =, record = 0, data =, final = false }
    static func ece(_ spec: LuaValue, encrypt: Bool) throws -> APIResult {
        guard let key = spec["key"].data, let salt = spec["salt"].data, salt.count == 16 else {
            throw Problem("basil.crypto.ece needs key and a 16-byte salt")
        }
        guard let data = spec["data"].data else { throw Problem("basil.crypto.ece needs data") }
        let rs = try recordSize(spec)
        let first = UInt64(max(0, spec["record"].number ?? 0))
        let final = spec["final"].bool ?? false
        let cek = SymmetricKey(data: derive(key, salt: salt, info: Data("Content-Encoding: aes128gcm\0".utf8), length: 16))
        let base = [UInt8](derive(key, salt: salt, info: Data("Content-Encoding: nonce\0".utf8), length: 12))
        func nonce(_ seq: UInt64) throws -> AES.GCM.Nonce {
            var n = base
            for i in 0..<8 { n[11 - i] ^= UInt8(truncatingIfNeeded: seq >> (8 * UInt64(i))) }
            return try AES.GCM.Nonce(data: n)
        }
        var out = Data()
        if encrypt {
            let piece = rs - 17
            func seal(_ plain: Data, _ seq: UInt64) throws {
                let box = try AES.GCM.seal(plain, using: cek, nonce: nonce(seq))
                out += box.ciphertext + box.tag
            }
            if data.isEmpty {
                // RFC 8188: an empty stream still ends with one record holding the end mark.
                if final { try seal(Data([2]), first) }
                return .values([.bytes(out)])
            }
            var offset = 0
            var seq = first
            while offset < data.count {
                let end = min(data.count, offset + piece)
                let last = end == data.count
                if last && !final && end - offset != piece {
                    throw Problem("only the final record may be shorter than recordSize - 17 bytes")
                }
                var plain = data.subdata(in: offset..<end)
                plain.append(last && final ? 2 : 1)
                try seal(plain, seq)
                seq += 1
                offset = end
            }
            return .values([.bytes(out)])
        }
        var offset = 0
        var seq = first
        while offset < data.count {
            let end = min(data.count, offset + rs)
            let last = end == data.count
            if end - offset != rs && !(last && final) { throw Problem("only the final record may be shorter than recordSize") }
            guard end - offset > 16 else { throw Problem("a record is too short") }
            let record = data.subdata(in: offset..<end)
            let plain: Data
            do {
                let box = try AES.GCM.SealedBox(nonce: nonce(seq), ciphertext: record.prefix(record.count - 16), tag: record.suffix(16))
                plain = try AES.GCM.open(box, using: cek)
            } catch {
                throw Problem("record \(seq) could not be decrypted (wrong key, or damaged)")
            }
            guard let mark = plain.lastIndex(where: { $0 != 0 }) else { throw Problem("record \(seq) has no end mark") }
            let expected: UInt8 = last && final ? 2 : 1
            guard plain[mark] == expected else {
                throw Problem(expected == 2 ? "the data ends before its last record" : "record \(seq) is marked as the last one")
            }
            out += plain.subdata(in: plain.startIndex..<mark)
            seq += 1
            offset = end
        }
        return .values([.bytes(out)])
    }
}

/// basil.json: Lua values to JSON text and back. A table with only the keys 1...n is an array,
/// other tables are objects (an empty table is an empty object); JSON null becomes nil.
enum PluginJSON {
    static func encode(_ value: LuaValue) throws -> String {
        let object = try foundation(value)
        let data = try JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private static func foundation(_ value: LuaValue) throws -> Any {
        switch value {
        case .nil: return NSNull()
        case .bool(let b): return b
        case .number(let n):
            guard n.isFinite else { throw PluginBytes.Problem("JSON has no infinite numbers") }
            if n == n.rounded(), abs(n) < 9e15 { return Int64(n) }
            return n
        case .string(let s): return s
        case .bytes: throw PluginBytes.Problem("JSON strings must be UTF-8 text (encode bytes with basil.base64 first)")
        case .function: throw PluginBytes.Problem("functions cannot be written as JSON")
        case .table(let t):
            if t.isEmpty { return [String: Any]() }
            let list = value.list
            if list.count == t.count { return try list.map(foundation) }
            var object: [String: Any] = [:]
            for (key, v) in t {
                switch key {
                case .string(let k): object[k] = try foundation(v)
                case .index(let i): object[String(i)] = try foundation(v)
                }
            }
            return object
        }
    }

    static func decode(_ data: Data) throws -> LuaValue {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw PluginBytes.Problem("not JSON: \(error.localizedDescription)")
        }
        return lua(object)
    }

    private static func lua(_ object: Any) -> LuaValue {
        switch object {
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            return .number(n.doubleValue)
        case let s as String: return .string(s)
        case let a as [Any]: return .array(a.map(lua))
        case let d as [String: Any]: return .record(d.mapValues(lua).filter { !$0.value.isNil })
        default: return .nil
        }
    }
}
