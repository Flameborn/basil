-- Document Previews: what F3 shows in Basil's viewer. Markdown, CSV, JSON and XML are done by
-- Basil itself (basil.markdown, basil.csv, basil.json.format, basil.xml.format); Textile,
-- reStructuredText, AsciiDoc and Org are converted here, in their own modules, loaded when
-- first needed.

local function converter(module)
  return function(_, text) return require(module)(text) end
end

local function preformatted(text)
  return "<pre><code>" .. basil.html.escape(text) .. "</code></pre>"
end

local function table_of(separator)
  return function(item, text)
    local limit = 5000
    local rows, truncated = basil.csv.parse(text, { separator = separator, limit = limit })
    if #rows == 0 then return "<p>The file has no rows.</p>" end
    local caption
    if truncated then
      caption = "The first " .. limit .. " rows of " .. item.name
    else
      caption = item.name .. ", " .. (#rows - 1) .. (#rows == 2 and " row" or " rows")
    end
    return basil.html.table(rows, { header = true, caption = caption })
  end
end

basil.previewer{
  id = "markdown", title = "Markdown",
  patterns = "*.md;*.markdown;*.mdown;*.mkd;*.mkdn;*.mdwn",
  render = function(_, text) return basil.markdown(text) end,
}
basil.previewer{ id = "textile", title = "Textile", patterns = "*.textile", render = converter("textile") }
basil.previewer{ id = "rst", title = "reStructuredText", patterns = "*.rst;*.rest", render = converter("rst") }
basil.previewer{ id = "asciidoc", title = "AsciiDoc", patterns = "*.adoc;*.asciidoc", render = converter("asciidoc") }
basil.previewer{ id = "org", title = "Org", patterns = "*.org", render = converter("org") }
basil.previewer{ id = "csv", title = "CSV", patterns = "*.csv", render = table_of(nil) }
basil.previewer{ id = "tsv", title = "TSV", patterns = "*.tsv;*.tab", render = table_of("\t") }
basil.previewer{
  id = "json", title = "JSON", patterns = "*.json;*.geojson;*.webmanifest",
  render = function(_, text) return preformatted(basil.json.format(text)) end,
}
basil.previewer{
  id = "xml", title = "XML", patterns = "*.xml;*.plist;*.xsd;*.xsl;*.xslt;*.rss;*.atom;*.opml",
  render = function(_, text) return preformatted(basil.xml.format(text)) end,
}
