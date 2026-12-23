import Foundation

/// What a shell command printed, for speaking its result: a few lines are read whole
/// ("3 files changed"); of longer output the number of lines and the last one ("200 lines, the
/// last: done"). A failure is said first ("Failed, exit code 1: no such file").
struct SpokenOutput {
    static let wholeLines = 10
    static let wholeCharacters = 600

    /// The first lines that are not empty, as many as may be read whole and one more.
    private var first: [String] = []
    private var last = ""
    /// Every line, also the empty ones.
    private(set) var lineCount = 0
    private var characters = 0

    var isEmpty: Bool { last.isEmpty }

    /// Adds whole lines, as `ShellCommand` hands them out.
    mutating func append(_ text: String) {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if lines.last?.isEmpty == true { lines.removeLast() }
        lineCount += lines.count
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            last = trimmed
            characters += trimmed.count
            if first.count <= Self.wholeLines, characters <= Self.wholeCharacters { first.append(trimmed) }
        }
    }

    /// For a command that worked: only the output, or `status` ("Finished") when it printed nothing.
    func result(orIfEmpty status: String) -> String { isEmpty ? status : text }

    /// For a command that failed: `status` ("Failed, exit code 1"), then the output.
    func failure(_ status: String) -> String { isEmpty ? status : "\(status): \(text)" }

    private var text: String {
        if first.count <= Self.wholeLines, characters <= Self.wholeCharacters {
            return first.joined(separator: "\n")
        }
        let end = last.count > Self.wholeCharacters ? String(last.prefix(Self.wholeCharacters)) + "..." : last
        return "\(lineCount == 1 ? "1 line" : "\(lineCount) lines, the last"): \(end)"
    }
}
