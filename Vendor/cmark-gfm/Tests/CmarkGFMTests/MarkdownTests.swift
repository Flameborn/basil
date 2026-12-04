import CmarkGFM
import Testing

@Test func headingsListsAndEmphasis() {
    let html = Markdown.html("# Title\n\nSome *text* and **bold**.\n\n- one\n- two\n")
    #expect(html.contains("<h1>Title</h1>"))
    #expect(html.contains("<em>text</em>"))
    #expect(html.contains("<strong>bold</strong>"))
    #expect(html.contains("<li>one</li>"))
}

@Test func githubExtensions() {
    let html = Markdown.html("| a | b |\n|---|---|\n| 1 | 2 |\n\n~~gone~~ www.example.com\n\n- [x] done\n\nNote[^1]\n\n[^1]: The note.\n")
    #expect(html.contains("<table>"))
    #expect(html.contains("<th>a</th>"))
    #expect(html.contains("<del>gone</del>"))
    #expect(html.contains("<a href=\"http://www.example.com\">"))
    #expect(html.contains("type=\"checkbox\""))
    #expect(html.contains("footnote"))
}

@Test func rawHTMLAndScriptAddressesAreLeftOut() {
    let html = Markdown.html("<script>alert(1)</script>\n\n[x](javascript:alert(1)) <b>bold</b>\n")
    #expect(!html.contains("<script"))
    #expect(!html.contains("<b>"))
    #expect(!html.contains("javascript:"))
    #expect(Markdown.html("<b>bold</b>", allowHTML: true).contains("<b>bold</b>"))
}

@Test func codeBlocksKeepTheirLanguage() {
    let html = Markdown.html("```swift\nlet x = 1 < 2\n```\n")
    #expect(html.contains("<pre lang=\"swift\"><code>let x = 1 &lt; 2"))
}

@Test func emptyAndNonASCIIText() {
    #expect(Markdown.html("") == "")
    #expect(Markdown.html("Grüße, *Ünïcode*").contains("<em>Ünïcode</em>"))
}
