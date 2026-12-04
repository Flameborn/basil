import BasilCore
import Foundation

/// Renders files of a format (Markdown, CSV, ...) as HTML for Basil's viewer (F3). The viewer
/// reads the file through its provider and hands over its text; the previewer answers the
/// page's body. Files no previewer claims go to Quick Look. Plugins register theirs the same way
/// (basil.previewer).
public protocol FilePreviewer: Sendable {
    /// Unique among previewers ("plugin.<plugin id>.<id>" for plugins).
    var id: String { get }
    /// The format's name, for the viewer's status line ("Markdown").
    var title: String { get }
    /// Larger files go to Quick Look instead.
    var maxSize: Int64 { get }
    func claims(_ item: FileItem) -> Bool
    /// The HTML body for `text` (the file decoded as UTF-8, or Windows-1252 when it is not).
    /// nil: show the text as it is.
    func render(_ item: FileItem, text: String) async throws -> String?
}

extension ProviderRegistry {
    /// Adds a previewer. Previewers registered earlier are asked first.
    public func register(previewer: any FilePreviewer) {
        previewers.withLock { list in
            list.removeAll { $0.id == previewer.id }
            list.append(previewer)
        }
    }

    public func unregisterPreviewer(_ id: String) {
        previewers.withLock { $0.removeAll { $0.id == id } }
    }

    /// The first previewer that claims `item`, for files (and links to files) only.
    public func previewer(for item: FileItem) -> (any FilePreviewer)? {
        switch item.kind {
        case .file, .symlink(target: .file): break
        default: return nil
        }
        return previewers.withLock { $0 }.first { $0.claims(item) }
    }
}
