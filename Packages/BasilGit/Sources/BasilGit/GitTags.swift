import Foundation

public struct GitTag: Sendable, Equatable, Identifiable {
    public var name: String
    /// The commit it names.
    public var commit: String
    /// The tag's own message; empty for a plain tag.
    public var message: String
    /// The commit's subject.
    public var subject: String
    public var date: Date?
    public var id: String { name }
}

extension GitService {
    /// The tags, newest first.
    public func tags(root: String) async throws -> [GitTag] {
        let format = ["%(refname:lstrip=2)", "%(objecttype)", "%(objectname:short)", "%(*objectname:short)", "%(creatordate:unix)",
                      "%(contents:subject)", "%(*contents:subject)"].joined(separator: "%00")
        let data = try await run(["for-each-ref", "--sort=-creatordate", "--format=" + format, "refs/tags"], in: root)
        return Self.parseTags(String(decoding: data, as: UTF8.self))
    }

    static func parseTags(_ text: String) -> [GitTag] {
        text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 7 else { return nil }
            let annotated = f[1] == "tag"
            return GitTag(name: f[0], commit: annotated ? f[3] : f[2], message: annotated ? f[5] : "",
                          subject: annotated ? f[6] : f[5], date: Double(f[4]).map { Date(timeIntervalSince1970: $0) })
        }
    }

    public func isValidTagName(_ name: String, root: String) async -> Bool {
        guard !name.isEmpty, !name.hasPrefix("-") else { return false }
        return (try? await output(["check-ref-format", "refs/tags/" + name], in: root))?.succeeded ?? false
    }

    /// Tags the current commit; with a message as an annotated tag (the message goes in on stdin).
    public func createTag(_ name: String, message: String, root: String) async throws {
        if message.isEmpty {
            try await run(["tag", "--", name], in: root)
        } else {
            try await run(["tag", "-a", "--cleanup=strip", "-F", "-", "--", name], in: root, input: Data(message.utf8))
        }
    }

    /// Deletes the tag here; one pushed to a remote stays there.
    public func deleteTag(_ name: String, root: String) async throws {
        try await run(["tag", "-d", "--", name], in: root)
    }
}
