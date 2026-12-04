import CCmarkGFM
import Darwin

/// Markdown to HTML through cmark-gfm: CommonMark with GitHub's extensions (tables,
/// strikethrough, autolinks, task lists, footnotes). Raw HTML in the text is left out unless
/// `allowHTML` (cmark's safe default: it becomes a comment, and links with javascript:,
/// vbscript:, file: or data: addresses other than images lose their address).
public enum Markdown {
    private static let registered: Bool = {
        cmark_gfm_core_extensions_ensure_registered()
        return true
    }()

    static let extensions = ["table", "strikethrough", "autolink", "tagfilter", "tasklist"]

    /// The HTML body for `text`. `hardBreaks` makes every line break in a paragraph a <br>.
    public static func html(_ text: String, allowHTML: Bool = false, hardBreaks: Bool = false) -> String {
        _ = registered
        var options = CMARK_OPT_FOOTNOTES | CMARK_OPT_GITHUB_PRE_LANG | CMARK_OPT_VALIDATE_UTF8
        if allowHTML { options |= CMARK_OPT_UNSAFE }
        if hardBreaks { options |= CMARK_OPT_HARDBREAKS }
        guard let parser = cmark_parser_new(options) else { return "" }
        defer { cmark_parser_free(parser) }
        for name in extensions {
            if let ext = cmark_find_syntax_extension(name) { cmark_parser_attach_syntax_extension(parser, ext) }
        }
        var utf8 = Array(text.utf8)
        utf8.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress!.withMemoryRebound(to: CChar.self, capacity: max(buffer.count, 1)) {
                cmark_parser_feed(parser, $0, buffer.count)
            }
        }
        guard let document = cmark_parser_finish(parser) else { return "" }
        defer { cmark_node_free(document) }
        guard let rendered = cmark_render_html(document, options, cmark_parser_get_syntax_extensions(parser)) else { return "" }
        defer { free(rendered) }
        return String(cString: rendered)
    }
}
