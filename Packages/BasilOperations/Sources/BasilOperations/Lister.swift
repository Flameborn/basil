import BasilVFS
import Foundation

// The engine of the text and hex viewer (Shift+F3, Total Commander's Lister): encodings, the row
// index of a text file read in chunks (files of any size), row texts for the Text, Binary and Hex
// modes, and searching the bytes.

/// The encodings the viewer offers. UTF-16 rows are split on whole code units; the others on bytes.
public enum ListerEncoding: String, CaseIterable, Sendable {
    case utf8, utf16LE, utf16BE, windowsLatin1, windowsLatin2, isoLatin1, isoLatin2, macRoman, windowsCyrillic

    public var title: String {
        switch self {
        case .utf8: "UTF-8"
        case .utf16LE: "UTF-16 little-endian"
        case .utf16BE: "UTF-16 big-endian"
        case .windowsLatin1: "Western (Windows 1252)"
        case .windowsLatin2: "Central European (Windows 1250)"
        case .isoLatin1: "Western (ISO 8859-1)"
        case .isoLatin2: "Central European (ISO 8859-2)"
        case .macRoman: "Western (Mac OS Roman)"
        case .windowsCyrillic: "Cyrillic (Windows 1251)"
        }
    }

    public var stringEncoding: String.Encoding {
        switch self {
        case .utf8: .utf8
        case .utf16LE: .utf16LittleEndian
        case .utf16BE: .utf16BigEndian
        case .windowsLatin1: .windowsCP1252
        case .windowsLatin2: .windowsCP1250
        case .isoLatin1: .isoLatin1
        case .isoLatin2: .isoLatin2
        case .macRoman: .macOSRoman
        case .windowsCyrillic: .windowsCP1251
        }
    }

    /// Bytes per code unit.
    public var unit: Int { self == .utf16LE || self == .utf16BE ? 2 : 1 }

    /// From the first bytes of a file: a byte order mark, UTF-16 by its zero bytes, UTF-8 when the
    /// bytes are valid UTF-8 (a character cut at the end is allowed), else Windows 1252.
    public static func detect(_ head: Data) -> ListerEncoding {
        let b = [UInt8](head.prefix(65_536))
        if b.starts(with: [0xEF, 0xBB, 0xBF]) { return .utf8 }
        if b.starts(with: [0xFF, 0xFE]) { return .utf16LE }
        if b.starts(with: [0xFE, 0xFF]) { return .utf16BE }
        if b.count >= 4 {
            let pairs = b.count / 2
            var evenZeros = 0, oddZeros = 0
            for i in 0..<pairs {
                if b[2 * i] == 0 { evenZeros += 1 }
                if b[2 * i + 1] == 0 { oddZeros += 1 }
            }
            if oddZeros > pairs * 4 / 10, evenZeros <= pairs / 20 { return .utf16LE }
            if evenZeros > pairs * 4 / 10, oddZeros <= pairs / 20 { return .utf16BE }
        }
        // Valid UTF-8, allowing a character cut off by the end of the sample.
        var trimmed = b[...]
        var continuation = 0
        while continuation < 3, continuation < trimmed.count, trimmed[trimmed.endIndex - 1 - continuation] & 0xC0 == 0x80 {
            continuation += 1
        }
        if continuation < trimmed.count, trimmed[trimmed.endIndex - 1 - continuation] >= 0xC0 {
            trimmed = trimmed.dropLast(continuation + 1)
        }
        return String(validating: trimmed, as: UTF8.self) != nil ? .utf8 : .windowsLatin1
    }

    /// True when the first bytes look like binary data: zero bytes in an encoding without them.
    public static func looksBinary(_ head: Data) -> Bool {
        let sample = head.prefix(8192)
        guard sample.contains(0) else { return false }
        let e = detect(head)
        return e != .utf16LE && e != .utf16BE
    }
}

/// Where each text row starts. A row is a line, or a part of a line longer than `maxRowBytes`
/// (split on a character boundary); parts of one line share its line number.
public struct ListerTextIndex: Sendable, Equatable {
    public var starts: [Int64] = []
    /// 1-based line number of each row.
    public var lines: [UInt32] = []
    public var size: Int64 = 0

    public init() {}

    public var count: Int { starts.count }
    public var lineCount: Int { Int(lines.last ?? 0) }

    public func range(ofRow row: Int) -> Range<Int64> {
        starts[row]..<(row + 1 < starts.count ? starts[row + 1] : size)
    }

    /// True when the row continues the line of the row before it.
    public func continues(_ row: Int) -> Bool { row > 0 && lines[row] == lines[row - 1] }

    /// The row holding byte `offset`.
    public func row(containing offset: Int64) -> Int {
        var low = 0, high = starts.count - 1
        guard high >= 0 else { return 0 }
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }
}

/// Builds a `ListerTextIndex` while reading a file in chunks, so rows can be shown as they come.
public struct ListerIndexer: Sendable {
    public static let maxRowBytes = 16_384

    public let encoding: ListerEncoding
    public private(set) var index = ListerTextIndex()
    private var offset: Int64 = 0
    private var rowStart: Int64 = 0
    private var line: UInt32 = 1
    /// The first byte of a UTF-16 unit cut by the end of a chunk.
    private var pending: UInt8?

    public init(encoding: ListerEncoding) {
        self.encoding = encoding
        index.starts = [0]
        index.lines = [1]
    }

    private mutating func startRow(at position: Int64, newLine: Bool) {
        if newLine { line += 1 }
        rowStart = position
        index.starts.append(position)
        index.lines.append(line)
    }

    /// Feeds the next bytes of the file.
    public mutating func feed(_ data: Data) {
        let max = Int64(Self.maxRowBytes)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let n = raw.count
            if encoding.unit == 1 {
                let utf8 = encoding == .utf8
                var i = 0
                while i < n {
                    let position = offset + Int64(i)
                    let byte = base[i]
                    if position - rowStart >= max, !(utf8 && byte & 0xC0 == 0x80), byte != 0x0A {
                        startRow(at: position, newLine: false)
                    }
                    if byte == 0x0A { startRow(at: position + 1, newLine: true) }
                    i += 1
                }
            } else {
                var i = 0
                let little = encoding == .utf16LE
                if let first = pending, n > 0 {
                    unitFound(first, base[0], at: offset - 1, little: little, max: max)
                    pending = nil
                    i = 1
                }
                while i + 1 < n {
                    unitFound(base[i], base[i + 1], at: offset + Int64(i), little: little, max: max)
                    i += 2
                }
                if i < n { pending = base[i] }
            }
        }
        offset += Int64(data.count)
    }

    private mutating func unitFound(_ a: UInt8, _ b: UInt8, at position: Int64, little: Bool, max: Int64) {
        let unit = little ? UInt16(a) | UInt16(b) << 8 : UInt16(a) << 8 | UInt16(b)
        if position - rowStart >= max, unit != 0x0A, !(0xDC00...0xDFFF).contains(unit) {
            startRow(at: position, newLine: false)
        }
        if unit == 0x0A { startRow(at: position + 2, newLine: true) }
    }

    /// Ends the index at the file's size: a row starting at the very end (after a final line
    /// break) is dropped, unless the file is empty.
    public mutating func finish() -> ListerTextIndex {
        index.size = offset
        if index.starts.count > 1, index.starts.last == offset {
            index.starts.removeLast()
            index.lines.removeLast()
        }
        return index
    }

    /// The whole index of a file, reading 1 MB at a time. `progress` gets the bytes read and
    /// the index so far.
    public static func index(_ file: any ReadableFile, size: Int64, encoding: ListerEncoding,
                             progress: @Sendable (Int64, ListerTextIndex) async -> Void = { _, _ in }) async throws -> ListerTextIndex {
        var indexer = ListerIndexer(encoding: encoding)
        var position: Int64 = 0
        var lastReport = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            let chunk = try await file.read(at: position, count: 1 << 20)
            if chunk.isEmpty { break }
            indexer.feed(chunk)
            position += Int64(chunk.count)
            if ContinuousClock.now - lastReport > .milliseconds(250) {
                lastReport = ContinuousClock.now
                await progress(position, indexer.index)
            }
            if chunk.count < 1 << 20, position >= size { break }
        }
        return indexer.finish()
    }
}

/// The text of rows in each mode, shown and spoken.
public enum ListerRows {
    public static let hexWidth = 16
    public static let binaryWidth = 80

    /// A text row's characters: its line break dropped, tabs as four spaces, other control
    /// characters as spaces; invalid bytes as the replacement character.
    public static func text(_ data: Data, encoding: ListerEncoding) -> String {
        var bytes = data
        if encoding.unit == 1 {
            if bytes.last == 0x0A { bytes.removeLast() }
            if bytes.last == 0x0D { bytes.removeLast() }
        } else {
            let little = encoding == .utf16LE
            func lastUnit() -> UInt16? {
                guard bytes.count >= 2 else { return nil }
                let a = bytes[bytes.endIndex - 2], b = bytes[bytes.endIndex - 1]
                return little ? UInt16(a) | UInt16(b) << 8 : UInt16(a) << 8 | UInt16(b)
            }
            if lastUnit() == 0x0A { bytes.removeLast(2) }
            if lastUnit() == 0x0D { bytes.removeLast(2) }
        }
        var text: String
        if encoding == .utf8 {
            text = String(decoding: bytes, as: UTF8.self)
            if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        } else {
            text = String(data: bytes, encoding: encoding.stringEncoding)
                ?? String(data: bytes, encoding: .windowsCP1252) ?? ""
            if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        }
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            if scalar == "\t" { out += "    " } else if scalar.value < 0x20 || scalar.value == 0x7F { out += " " } else { out.unicodeScalars.append(scalar) }
        }
        return out
    }

    /// "line 12: text", "line 12 continued: text", "line 13: empty".
    public static func spokenText(line: UInt32, continued: Bool, text: String) -> String {
        let body = text.trimmingCharacters(in: .whitespaces).isEmpty ? "empty" : text
        return "line \(line)\(continued ? " continued" : ""): \(body)"
    }

    /// Printable ASCII as itself, everything else as a period.
    private static func plain(_ byte: UInt8) -> Character {
        (0x20...0x7E).contains(byte) ? Character(UnicodeScalar(byte)) : "."
    }

    /// A Hex row: offset, the bytes in hex (a gap after eight) and as characters, and the sentence
    /// VoiceOver reads ("offset 16: 48 65 6C ..., characters Hel...").
    public static func hex(_ data: Data, offset: Int64) -> (offset: String, bytes: String, characters: String, spoken: String) {
        let bytes = [UInt8](data)
        let pairs = bytes.map { String(format: "%02X", $0) }
        var shown = ""
        for (i, pair) in pairs.enumerated() {
            if i > 0 { shown += i == 8 ? "  " : " " }
            shown += pair
        }
        let characters = String(bytes.map(plain))
        let spoken = "offset \(offset): \(pairs.joined(separator: " ")), characters \(characters)"
        return (String(format: "%08llX", offset), shown, characters, spoken)
    }

    /// A Binary row: the bytes as characters of a one-byte encoding, control characters as periods.
    public static func binary(_ data: Data, offset: Int64, encoding: ListerEncoding) -> (text: String, spoken: String) {
        let oneByte = encoding.unit == 1 && encoding != .utf8 ? encoding.stringEncoding : .windowsCP1252
        let cleaned = Data(data.map { $0 < 0x20 || $0 == 0x7F ? 0x2E : $0 })
        let text = String(data: cleaned, encoding: oneByte) ?? String(cleaned.map { plain($0) })
        return (text, "offset \(offset): \(text)")
    }
}

/// Finds text in a file's bytes: the query in the file's encoding, letters A to Z without case.
public enum ListerSearch {
    public static func needle(_ query: String, encoding: ListerEncoding) -> Data? {
        guard !query.isEmpty else { return nil }
        return query.data(using: encoding.stringEncoding, allowLossyConversion: false)
    }

    private static func fold(_ b: UInt8) -> UInt8 { (0x41...0x5A).contains(b) ? b | 0x20 : b }

    /// The offset of the first match at or after `start` (forward) or the last one before
    /// `start` (backward), or nil. Reads 1 MB at a time.
    public static func find(_ needle: Data, in file: any ReadableFile, size: Int64, from start: Int64,
                            backward: Bool) async throws -> Int64? {
        let pattern = needle.map(fold)
        let n = pattern.count
        guard n > 0, Int64(n) <= size else { return nil }
        let chunk = 1 << 20
        func match(in data: [UInt8]) -> [Int] {
            guard data.count >= n else { return [] }
            var found: [Int] = []
            for i in 0...(data.count - n) {
                var j = 0
                while j < n, fold(data[i + j]) == pattern[j] { j += 1 }
                if j == n { found.append(i) }
            }
            return found
        }
        if !backward {
            var position = max(0, start)
            while position + Int64(n) <= size {
                try Task.checkCancellation()
                let data = [UInt8](try await file.read(at: position, count: chunk + n - 1))
                if let first = match(in: data).first { return position + Int64(first) }
                if data.count < chunk { break }
                position += Int64(chunk)
            }
        } else {
            var end = min(start, size) // matches must start before `start`
            while end > 0 {
                try Task.checkCancellation()
                let from = max(0, end - Int64(chunk))
                let data = [UInt8](try await file.read(at: from, count: Int(end - from) + n - 1))
                if let last = match(in: data).last(where: { from + Int64($0) < end }) { return from + Int64(last) }
                end = from
            }
        }
        return nil
    }
}
