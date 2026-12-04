import CmarkGFM
import Foundation

/// The plugin API's text helpers for previewers (basil.markdown, basil.html, basil.csv,
/// basil.json.format, basil.xml.format): the work runs in Swift, so large files render fast and
/// every previewer escapes the same way. All of them answer at once.
enum PluginText {
    static func handle(_ name: String, _ a: [LuaValue]) -> APIResult? {
        let first = a.first ?? .nil
        let second = a.count > 1 ? a[1] : .nil
        switch name {
        case "markdown":
            guard let text = first.string else { return .failure("basil.markdown needs text") }
            return .values([.string(Markdown.html(text, hardBreaks: second["hardBreaks"].bool ?? false))])
        case "htmlEscape":
            guard let text = first.string else { return .failure("basil.html.escape needs text") }
            return .values([.string(escape(text))])
        case "htmlTable":
            guard case .table = first else { return .failure("basil.html.table needs a list of rows") }
            let rows = first.list.map { $0.list.map { $0.string ?? "" } }
            return .values([.string(table(rows, header: second["header"].bool ?? true, caption: second["caption"].string))])
        case "csvParse":
            guard let text = first.string else { return .failure("basil.csv.parse needs text") }
            var separator: Character?
            if let given = second["separator"].string {
                guard given.count == 1, let character = given.first, character != "\"", !character.isNewline else {
                    return .failure("basil.csv.parse: the separator is one character other than a quote or a line break")
                }
                separator = character
            }
            let limit = Int(second["limit"].number ?? 10_000)
            guard limit > 0 else { return .failure("basil.csv.parse: limit is a number of rows above 0") }
            let parsed = csv(text, separator: separator ?? guessSeparator(text), limit: limit)
            return .values([.array(parsed.rows.map { .array($0.map(LuaValue.string)) }), .bool(parsed.truncated)])
        case "jsonFormat":
            guard let text = first.string else { return .failure("basil.json.format needs text") }
            do { return .values([.string(try formatJSON(text))]) } catch {
                return .failure("not valid JSON")
            }
        case "xmlFormat":
            guard let data = first.data else { return .failure("basil.xml.format needs text") }
            do { return .values([.string(try formatXML(data))]) } catch {
                return .failure("not valid XML: \(error.localizedDescription)")
            }
        default:
            return nil
        }
    }

    // MARK: HTML

    static func escape(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&#39;"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// An HTML table; with `header`, the first row is the column headers (th scope="col"), so
    /// VoiceOver reads each cell with its column's name.
    static func table(_ rows: [[String]], header: Bool, caption: String?) -> String {
        var html = "<table>\n"
        if let caption { html += "<caption>\(escape(caption))</caption>\n" }
        var body = rows[...]
        if header, let first = body.first {
            html += "<thead><tr>" + first.map { "<th scope=\"col\">\(escape($0))</th>" }.joined() + "</tr></thead>\n"
            body = body.dropFirst()
        }
        html += "<tbody>\n"
        for row in body {
            html += "<tr>" + row.map { "<td>\(escape($0))</td>" }.joined() + "</tr>\n"
        }
        return html + "</tbody>\n</table>\n"
    }

    // MARK: CSV

    /// The separator used most in the first line outside quotes: comma, semicolon, tab or bar.
    static func guessSeparator(_ text: String) -> Character {
        var counts: [Character: Int] = [:]
        var quoted = false
        for character in text {
            if character == "\"" { quoted.toggle() }
            if character.isNewline, !quoted { break }
            if !quoted, [",", ";", "\t", "|"].contains(character) { counts[character, default: 0] += 1 }
        }
        return counts.max { $0.value < $1.value || ($0.value == $1.value && $0.key != ",") }?.key ?? ","
    }

    /// RFC 4180: fields in double quotes may hold separators, line breaks and doubled quotes.
    /// Stops after `limit` rows.
    static func csv(_ text: String, separator: Character, limit: Int) -> (rows: [[String]], truncated: Bool) {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var afterQuote = false
        var iterator = text.makeIterator()
        func endRow() {
            row.append(field)
            field = ""
            if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
            row = []
        }
        while let character = iterator.next() {
            if quoted {
                if character == "\"" {
                    quoted = false
                    afterQuote = true
                } else {
                    field.append(character)
                }
                continue
            }
            if character == "\"" {
                if afterQuote {
                    // A doubled quote inside quotes: one quote, and still quoted.
                    field.append("\"")
                    quoted = true
                } else if field.isEmpty {
                    quoted = true
                } else {
                    field.append("\"")
                }
                afterQuote = false
                continue
            }
            afterQuote = false
            if character == separator {
                row.append(field)
                field = ""
            } else if character.isNewline {   // "\r\n" is one Character
                endRow()
                if rows.count >= limit { return (rows, iterator.next() != nil) }
            } else {
                field.append(character)
            }
        }
        if !field.isEmpty || !row.isEmpty { endRow() }
        return (rows, false)
    }

    // MARK: JSON and XML

    /// The JSON indented by two spaces, keys in their own order.
    static func formatJSON(_ text: String) throws -> String {
        _ = try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        var result = ""
        result.reserveCapacity(text.utf8.count * 2)
        var depth = 0
        var inString = false
        var escaped = false
        var pendingOpen = false
        func newline() { result += "\n" + String(repeating: "  ", count: depth) }
        for character in text {
            if inString {
                result.append(character)
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
                continue
            }
            if character.isWhitespace { continue }
            if pendingOpen {
                pendingOpen = false
                if character == "}" || character == "]" {
                    depth -= 1
                    result.append(character)
                    continue
                }
                newline()
            }
            switch character {
            case "\"":
                inString = true
                result.append(character)
            case "{", "[":
                result.append(character)
                depth += 1
                pendingOpen = true
            case "}", "]":
                depth -= 1
                newline()
                result.append(character)
            case ",":
                result.append(character)
                newline()
            case ":":
                result += ": "
            default:
                result.append(character)
            }
        }
        return result
    }

    /// The XML indented, external entities never loaded.
    static func formatXML(_ data: Data) throws -> String {
        let document = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever, .nodePreserveCDATA])
        return document.xmlString(options: XMLNode.Options([.nodePrettyPrint, .nodePreserveCDATA]))
    }
}
