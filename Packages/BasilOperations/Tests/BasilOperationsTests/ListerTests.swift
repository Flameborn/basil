import Foundation
import Testing
import BasilVFS
@testable import BasilOperations

/// An in-memory file for the viewer's engine.
struct MemoryFile: ReadableFile {
    let data: Data
    func read(at offset: Int64, count: Int) async throws -> Data {
        let start = Int(min(max(0, offset), Int64(data.count)))
        return data.subdata(in: start..<min(data.count, start + count))
    }
    func close() async {}
}

@Suite struct ListerTests {
    func index(_ data: Data, _ encoding: ListerEncoding, chunk: Int = 3) -> ListerTextIndex {
        var indexer = ListerIndexer(encoding: encoding)
        var i = 0
        while i < data.count {
            indexer.feed(data.subdata(in: i..<min(data.count, i + chunk)))
            i += chunk
        }
        return indexer.finish()
    }

    @Test func detection() {
        #expect(ListerEncoding.detect(Data("plain text".utf8)) == .utf8)
        #expect(ListerEncoding.detect(Data("árvíztűrő".utf8).dropLast()) == .utf8)
        #expect(ListerEncoding.detect(Data([0x61, 0xE9, 0x62])) == .windowsLatin1)
        #expect(ListerEncoding.detect("hello there".data(using: .utf16LittleEndian)!) == .utf16LE)
        #expect(ListerEncoding.detect("hello there".data(using: .utf16BigEndian)!) == .utf16BE)
        #expect(ListerEncoding.detect(Data([0xFF, 0xFE, 0x61, 0x00])) == .utf16LE)
        #expect(ListerEncoding.looksBinary(Data([0x7F, 0x45, 0x4C, 0x46, 0, 0, 1, 2])))
        #expect(!ListerEncoding.looksBinary("hi".data(using: .utf16LittleEndian)!))
    }

    @Test func linesInChunks() {
        let idx = index(Data("one\r\ntwo\n\nlast".utf8), .utf8)
        #expect(idx.starts == [0, 5, 9, 10])
        #expect(idx.lines == [1, 2, 3, 4])
        #expect(ListerRows.text(Data("one\r\n".utf8), encoding: .utf8) == "one")
        #expect(idx.range(ofRow: 3) == 10..<14)
        #expect(idx.row(containing: 6) == 1)
        // A final line break adds no empty row; an empty file has one.
        #expect(index(Data("a\nb\n".utf8), .utf8).count == 2)
        #expect(index(Data(), .utf8).count == 1)
    }

    @Test func longLinesAreSplitOnCharacters() {
        var text = String(repeating: "x", count: ListerIndexer.maxRowBytes - 1) + "é" + "yz\nnext"
        var idx = index(Data(text.utf8), .utf8, chunk: 1000)
        // The split does not cut "é" (two bytes) in half.
        #expect(idx.count == 3)
        #expect(idx.lines == [1, 1, 2])
        #expect(idx.continues(1) && !idx.continues(2))
        #expect(idx.starts[1] == Int64(ListerIndexer.maxRowBytes + 1))
        text = String(repeating: "ab", count: ListerIndexer.maxRowBytes) + "\nc"
        idx = index(text.data(using: .utf16LittleEndian)!, .utf16LE, chunk: 999)
        #expect(idx.lines.last == 2)
        #expect(idx.starts.allSatisfy { $0 % 2 == 0 })
        let rowTexts = (0..<idx.count).map { row -> String in
            let r = idx.range(ofRow: row)
            return ListerRows.text(text.data(using: .utf16LittleEndian)!.subdata(in: Int(r.lowerBound)..<Int(r.upperBound)), encoding: .utf16LE)
        }
        #expect(rowTexts.dropLast().joined() == String(repeating: "ab", count: ListerIndexer.maxRowBytes))
        #expect(rowTexts.last == "c")
    }

    @Test func rows() {
        #expect(ListerRows.text(Data("a\tb\u{1}".utf8), encoding: .utf8) == "a    b ")
        #expect(ListerRows.spokenText(line: 3, continued: false, text: "  ") == "line 3: empty")
        #expect(ListerRows.spokenText(line: 3, continued: true, text: "go") == "line 3 continued: go")
        let hex = ListerRows.hex(Data("Hello, world!\n\u{0}AB".utf8), offset: 16)
        #expect(hex.offset == "00000010")
        #expect(hex.bytes == "48 65 6C 6C 6F 2C 20 77  6F 72 6C 64 21 0A 00 41 42".prefix(hex.bytes.count).description)
        #expect(hex.characters == "Hello, world!..AB")
        #expect(hex.spoken.hasPrefix("offset 16: 48 65 6C"))
        #expect(ListerRows.binary(Data([0x41, 0x0A, 0xE9]), offset: 0, encoding: .utf8).text == "A.é")
    }

    @Test func search() async throws {
        let data = Data("Alpha beta GAMMA beta".utf8)
        let file = MemoryFile(data: data)
        let needle = try #require(ListerSearch.needle("Beta", encoding: .utf8))
        #expect(try await ListerSearch.find(needle, in: file, size: Int64(data.count), from: 0, backward: false) == 6)
        #expect(try await ListerSearch.find(needle, in: file, size: Int64(data.count), from: 7, backward: false) == 17)
        #expect(try await ListerSearch.find(needle, in: file, size: Int64(data.count), from: 17, backward: true) == 6)
        #expect(try await ListerSearch.find(needle, in: file, size: Int64(data.count), from: 6, backward: true) == nil)
        let gamma = try #require(ListerSearch.needle("gamma", encoding: .utf8))
        #expect(try await ListerSearch.find(gamma, in: file, size: Int64(data.count), from: 0, backward: false) == 11)
        // Across a chunk boundary of the reader.
        var big = Data(repeating: 0x2E, count: (1 << 20) - 2)
        big.append(Data("needle".utf8))
        let found = try await ListerSearch.find(Data("needle".utf8), in: MemoryFile(data: big), size: Int64(big.count), from: 0, backward: false)
        #expect(found == Int64((1 << 20) - 2))
        let whole = try await ListerIndexer.index(MemoryFile(data: Data("a\nb\nc".utf8)), size: 5, encoding: .utf8)
        #expect(whole.count == 3)
    }
}
