import BasilCore
import BasilVFS
import Foundation
import Testing
@testable import BasilPlugins

/// basil.previewer, the text helpers, and the Document Previews plugin Basil comes with.
@MainActor
@Suite struct PreviewTests {
    /// Copies the bundled Document Previews plugin into the test's Plugins folder and turns it on.
    func previews() async throws -> Setup {
        let s = try Setup()
        let bundled = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../Plugins/Bundled/previews").standardizedFileURL
        try FileManager.default.createDirectory(at: s.folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: bundled, to: s.folder.appendingPathComponent("previews"))
        s.manager.bundled = ["previews"]
        await s.manager.startEnabled()
        #expect(s.entry("basil.previews")?.isLoaded == true, "\(s.entry("basil.previews")?.problem ?? "")")
        return s
    }

    func render(_ s: Setup, _ name: String, _ text: String) async throws -> String? {
        let item = FileItem(path: .local(s.root.appendingPathComponent(name).path), kind: .file, size: Int64(text.utf8.count))
        let previewer = try #require(s.registry.previewer(for: item), "no previewer for \(name)")
        return try await previewer.render(item, text: text)
    }

    @Test func theBundledPluginIsOnByDefaultAndClaimsItsFormats() async throws {
        let s = try await previews()
        func claimed(_ name: String) -> String? {
            s.registry.previewer(for: FileItem(path: .local("/x/" + name), kind: .file))?.title
        }
        #expect(claimed("README.md") == "Markdown")
        #expect(claimed("notes.TEXTILE") == "Textile")
        #expect(claimed("index.rst") == "reStructuredText")
        #expect(claimed("guide.adoc") == "AsciiDoc")
        #expect(claimed("todo.org") == "Org")
        #expect(claimed("data.csv") == "CSV")
        #expect(claimed("data.tsv") == "TSV")
        #expect(claimed("package.json") == "JSON")
        #expect(claimed("Info.plist") == "XML")
        #expect(claimed("photo.jpg") == nil)
        #expect(s.registry.previewer(for: FileItem(path: .local("/x/docs.md"), kind: .directory)) == nil)
        // Turned off, its previewers go.
        await s.manager.setEnabled("basil.previews", false)
        #expect(claimed("README.md") == nil)
    }

    @Test func onlyBundledPluginsWithoutPermissionsStartOnByThemselves() async throws {
        let s = try Setup()
        for (id, permissions) in [("mine", [String]()), ("asks", ["network"])] {
            let dir = s.folder.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let manifest: [String: Any] = ["id": id, "name": id, "version": "1", "onByDefault": true, "permissions": permissions]
            try JSONSerialization.data(withJSONObject: manifest).write(to: dir.appendingPathComponent("plugin.json"))
            try "".write(to: dir.appendingPathComponent("main.lua"), atomically: true, encoding: .utf8)
        }
        s.manager.scan()
        #expect(s.entry("mine")?.isEnabled == false)
        s.manager.bundled = ["mine", "asks"]
        s.manager.scan()
        #expect(s.entry("mine")?.isEnabled == true)
        #expect(s.entry("asks")?.isEnabled == false)
        await s.manager.setEnabled("mine", false)
        s.manager.scan()
        #expect(s.entry("mine")?.isEnabled == false)
    }

    @Test func markdownIsRenderedWithoutRawHTML() async throws {
        let s = try await previews()
        let html = try #require(try await render(s, "a.md", "# Title\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n<script>x()</script>\n"))
        #expect(html.contains("<h1>Title</h1>"))
        #expect(html.contains("<th>a</th>"))
        #expect(!html.contains("<script"))
    }

    @Test func textile() async throws {
        let s = try await previews()
        let html = try #require(try await render(s, "a.textile", """
        h1. Main title

        Some *strong* and _emphasised_ text with @code < here@ and a "link":https://example.com.
        Next line.

        * one
        ** nested
        * two
        # first

        |_. Name |_. Size |
        | a.txt | 3 |

        bc. let x = 1 < 2

        bq. A quote.
        """))
        #expect(html.contains("<h1>Main title</h1>"))
        #expect(html.contains("<strong>strong</strong>"))
        #expect(html.contains("<em>emphasised</em>"))
        #expect(html.contains("<code>code &lt; here</code>"))
        #expect(html.contains("<a href=\"https://example.com\">link</a>."))
        #expect(html.contains("<br>"))
        #expect(html.contains("<ul>\n<li>one\n<ul>\n<li>nested"))
        #expect(html.contains("<ol>"))
        #expect(html.contains("<th scope=\"col\">Name</th>"))
        #expect(html.contains("<td>a.txt</td>"))
        #expect(html.contains("<pre><code>let x = 1 &lt; 2</code></pre>"))
        #expect(html.contains("<blockquote><p>A quote.</p></blockquote>"))
    }

    @Test func reStructuredText() async throws {
        let s = try await previews()
        let html = try #require(try await render(s, "a.rst", """
        =====
        Title
        =====

        Section
        -------

        Some **strong**, *emphasis* and ``code`` with a `link <https://example.com>`_ and Python_.

        .. _Python: https://www.python.org

        - one
        - two

          - nested

        1. first
        2. second

        Example::

            print("hi")

        .. note:: Mind this.

        =====  =====
        A      B
        =====  =====
        1      2
        =====  =====

        Term
            Its definition.
        """))
        #expect(html.contains("<h1>Title</h1>"))
        #expect(html.contains("<h2>Section</h2>"))
        #expect(html.contains("<strong>strong</strong>"))
        #expect(html.contains("<em>emphasis</em>"))
        #expect(html.contains("<code>code</code>"))
        #expect(html.contains("<a href=\"https://example.com\">link</a>"))
        #expect(html.contains("<a href=\"https://www.python.org\">Python</a>"))
        #expect(html.contains("<li>one</li>"))
        #expect(html.contains("<ul><li>nested</li></ul>"))
        #expect(html.contains("<ol>"))
        #expect(html.contains("<p>Example:</p>"))
        #expect(html.contains("<pre><code>print(&quot;hi&quot;)</code></pre>"))
        #expect(html.contains("<strong>Note</strong>"))
        #expect(html.contains("<th scope=\"col\">A</th>"))
        #expect(html.contains("<td>1</td>"))
        #expect(html.contains("<dt>Term</dt><dd><p>Its definition.</p></dd>"))
    }

    @Test func asciiDoc() async throws {
        let s = try await previews()
        let html = try #require(try await render(s, "a.adoc", """
        = Document Title
        :toc:

        == Section

        Some *strong*, _emphasis_ and `code` with https://example.com[a link].

        * one
        ** nested
        . first

        NOTE: Mind this.

        [source,swift]
        ----
        let x = 1 < 2
        ----

        |===
        |Name |Size

        |a.txt |3
        |===

        CPU:: The brain.
        """))
        #expect(html.contains("<h1>Document Title</h1>"))
        #expect(!html.contains("toc"))
        #expect(html.contains("<h2>Section</h2>"))
        #expect(html.contains("<strong>strong</strong>"))
        #expect(html.contains("<em>emphasis</em>"))
        #expect(html.contains("<code>code</code>"))
        #expect(html.contains("<a href=\"https://example.com\">a link</a>"))
        #expect(html.contains("<li>one\n<ul>\n<li>nested"))
        #expect(html.contains("<strong>Note</strong>"))
        #expect(html.contains("<pre><code class=\"language-swift\">let x = 1 &lt; 2</code></pre>"))
        #expect(html.contains("<th scope=\"col\">Name</th>"))
        #expect(html.contains("<td>a.txt</td>"))
        #expect(html.contains("<dt>CPU</dt><dd>The brain.</dd>"))
    }

    @Test func org() async throws {
        let s = try await previews()
        let html = try #require(try await render(s, "a.org", """
        #+TITLE: Notes
        * Heading :work:
        :PROPERTIES:
        :ID: 1
        :END:
        Some *bold*, /italic/ and =verbatim <x>= with [[https://example.com][a link]].
        - [X] done
        - [ ] open
          - nested
        | Name | Size |
        |------+------|
        | a    | 3    |
        #+BEGIN_SRC python
        print(1)
        #+END_SRC
        """))
        #expect(html.contains("<h1>Notes</h1>"))
        #expect(html.contains("<h1>Heading</h1>"))
        #expect(!html.contains("PROPERTIES"))
        #expect(html.contains("<strong>bold</strong>"))
        #expect(html.contains("<em>italic</em>"))
        #expect(html.contains("<code>verbatim &lt;x&gt;</code>"))
        #expect(html.contains("<a href=\"https://example.com\">a link</a>"))
        #expect(html.contains("<li>[x] done"))
        #expect(html.contains("<ul>\n<li>nested"))
        #expect(html.contains("<th scope=\"col\">Name</th>"))
        #expect(html.contains("<td>a</td>"))
        #expect(html.contains("<pre><code class=\"language-python\">print(1)</code></pre>"))
    }

    @Test func tablesJSONAndXML() async throws {
        let s = try await previews()
        let csv = try #require(try await render(s, "a.csv", "name;note\n\"a;b\";\"say \"\"hi\"\"\"\r\nc;<d>\n"))
        #expect(csv.contains("<th scope=\"col\">name</th>"))
        #expect(csv.contains("<td>a;b</td><td>say &quot;hi&quot;</td>"))
        #expect(csv.contains("<td>&lt;d&gt;</td>"))
        #expect(csv.contains("2 rows"))
        let tsv = try #require(try await render(s, "a.tsv", "a\tb\n1\t2\n"))
        #expect(tsv.contains("<td>1</td><td>2</td>"))
        let json = try #require(try await render(s, "a.json", #"{"b":[1,2],"a":{"x":"<y>"}}"#))
        #expect(json.contains("{\n  &quot;b&quot;: [\n    1,\n    2\n  ],\n  &quot;a&quot;: {\n    &quot;x&quot;: &quot;&lt;y&gt;&quot;\n  }\n}"))
        await #expect(throws: (any Error).self) { try await render(s, "bad.json", "{oops") }
        let xml = try #require(try await render(s, "a.xml", "<a><b>1</b></a>"))
        #expect(xml.contains("&lt;a&gt;\n    &lt;b&gt;1&lt;/b&gt;\n&lt;/a&gt;"))
    }

    @Test func csvParsing() {
        #expect(PluginText.guessSeparator("a;b;c\n1,2") == ";")
        #expect(PluginText.guessSeparator("a,b") == ",")
        let parsed = PluginText.csv("a,\"b\nc\",d\n1,2,3\n4,5,6\n", separator: ",", limit: 2)
        #expect(parsed.rows == [["a", "b\nc", "d"], ["1", "2", "3"]])
        #expect(parsed.truncated)
        #expect(PluginText.csv("x,\"\"\n", separator: ",", limit: 10).rows == [["x", ""]])
    }

    @Test func pluginsRegisterTheirOwnPreviewers() async throws {
        let s = try Setup()
        let id = try s.write("pre", """
        basil.previewer{ id = "shout", title = "Shout", patterns = "*.shout|secret.shout", maxSize = 1,
          render = function(item, text) return "<p>" .. basil.html.escape(text:upper()) .. " " .. item.name .. "</p>" end }
        """)
        await s.enable(id)
        let item = FileItem(path: .local("/x/a.shout"), kind: .file)
        let previewer = try #require(s.registry.previewer(for: item))
        #expect(previewer.maxSize == 1_048_576)
        #expect(try await previewer.render(item, text: "a<b") == "<p>A&lt;B a.shout</p>")
        #expect(s.registry.previewer(for: FileItem(path: .local("/x/secret.shout"), kind: .file)) == nil)
        try s.write("bad", "basil.previewer{ id = \"x\", title = \"X\", render = function() end }")
        await s.enable("bad")
        #expect(s.entry("bad")?.problem?.contains("patterns") == true)
    }
}
