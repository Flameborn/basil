import Foundation

/// Reads a path out of clipboard text for Go to Path on Clipboard (Cmd+G): an absolute path,
/// "~/...", a file:// address, or one of those in quotes or with backslash-escaped spaces (as
/// Terminal copies them). Only the first non-empty line counts. nil when it is not a path.
public enum ClipboardPath {
    public static func parse(_ text: String, home: String = NSHomeDirectory()) -> String? {
        guard let line = text.split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { !$0.isEmpty }) else { return nil }
        var candidate = line
        // Quotes around the whole path ("..." or '...').
        if candidate.count >= 2, let first = candidate.first, first == "\"" || first == "'", candidate.last == first {
            candidate = String(candidate.dropFirst().dropLast())
        }
        if candidate.lowercased().hasPrefix("file://") {
            guard let url = URL(string: candidate), url.isFileURL else { return nil }
            return normalized(url.path)
        }
        if candidate.hasPrefix("~") {
            let rest = candidate.dropFirst()
            guard rest.isEmpty || rest.hasPrefix("/") else { return nil }
            candidate = home + rest
        }
        guard candidate.hasPrefix("/") else { return nil }
        // Terminal's escapes: "\ " for a space, "\(" and the like; a backslash never starts a
        // real name part here, so each escaped character is taken as it is.
        if candidate.contains("\\"), !FileManager.default.fileExists(atPath: candidate) {
            var unescaped = ""
            var escape = false
            for ch in candidate {
                if escape { unescaped.append(ch); escape = false } else if ch == "\\" { escape = true } else { unescaped.append(ch) }
            }
            candidate = unescaped
        }
        return normalized(candidate)
    }

    /// Without a slash at the end (except "/") and without "." and ".." parts.
    private static func normalized(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            switch part {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }
}
