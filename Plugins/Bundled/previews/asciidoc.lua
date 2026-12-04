-- AsciiDoc to HTML, the parts documents use most: titles (= to ======), paragraphs, block
-- titles (.Title), lists (* and . nested, - , numbers, checklists), description lists
-- (term:: definition), admonitions (NOTE: and [NOTE] blocks), delimited blocks (---- listing,
-- .... literal, ____ quote, **** sidebar, ==== example, -- open, ++++ passthrough shown as
-- text), tables (|=== with an implicit or [%header] header row), images, breaks, comments and
-- attribute lines. Inline: *strong*, _emphasis_, `monospace`, #highlight#, ^super^, ~sub~,
-- links (https://...[text], link:...[text]), inline images, cross references and kbd:[...].
local markup = require("markup")

local admonitions = { NOTE = "Note", TIP = "Tip", IMPORTANT = "Important", WARNING = "Warning", CAUTION = "Caution" }
local delimiters = { ["----"] = "listing", ["...."] = "literal", ["____"] = "quote", ["****"] = "sidebar",
                     ["===="] = "example", ["++++"] = "pass", ["--"] = "open", ["////"] = "comment" }

local function inline(s)
  local k = markup.inline()
  s = s:gsub("\\(%p)", function(c) return k.keep(markup.text(c)) end)
  s = s:gsub("`%+(.-)%+`", function(code) return k.keep("<code>" .. markup.text(code) .. "</code>") end)
  s = s:gsub("``(.-)``", function(code) return k.keep("<code>" .. markup.text(code) .. "</code>") end)
  s = s:gsub("`([^`\n]+)`", function(code) return k.keep("<code>" .. markup.text(code) .. "</code>") end)
  s = s:gsub("%+%+%+(.-)%+%+%+", function(text) return k.keep(markup.text(text)) end)
  s = s:gsub("kbd:%[([^%]]*)%]", function(keys) return k.keep("<kbd>" .. markup.text(keys) .. "</kbd>") end)
  s = s:gsub("btn:%[([^%]]*)%]", function(text) return k.keep("<strong>" .. markup.text(text) .. "</strong>") end)
  s = s:gsub("image:([^%s%[:][^%s%[]*)%[([^%]]*)%]", function(src, alt)
    return k.keep(markup.image(src, alt:match("^[^,]*")))
  end)
  s = s:gsub("link:([^%s%[]+)%[([^%]]*)%]", function(url, text)
    return k.keep(markup.link(url, text ~= "" and inline(text:match("^[^,]*")) or markup.text(url)))
  end)
  s = s:gsub("(%a[%w+.%-]*:[^%s%[]+)%[([^%]]*)%]", function(url, text)
    if not url:match("^https?:") and not url:match("^mailto:") and not url:match("^ftp:") then return nil end
    return k.keep(markup.link(url, text ~= "" and inline(text:match("^[^,]*")) or markup.text(url)))
  end)
  s = s:gsub("<<([^,>]+),?%s*([^>]*)>>", function(id, text)
    return k.keep(markup.link("#" .. id, markup.text(text ~= "" and text or id)))
  end)
  s = markup.autolink(s, k.keep)
  s = markup.text(s)
  s = s:gsub("%*%*(.-)%*%*", "<strong>%1</strong>"):gsub("__(.-)__", "<em>%1</em>"):gsub("##(.-)##", "<mark>%1</mark>")
  s = markup.emphasis(s, "*", "strong")
  s = markup.emphasis(s, "_", "em")
  s = markup.emphasis(s, "#", "mark")
  s = s:gsub("%^([^%s%^]+)%^", "<sup>%1</sup>"):gsub("~([^%s~]+)~", "<sub>%1</sub>")
  s = s:gsub(" %+\n", "<br>\n"):gsub(" %+$", "<br>")
  return k.restore(s)
end

local render

-- The cells of a |=== table: every "|" starts a cell; a line with several cells gives the
-- number of columns.
local function asciidoc_table(body, attributes)
  local cells, columns = {}, nil
  local header = attributes and (attributes:find("header", 1, true) ~= nil) or false
  local first_line_cells
  for n, line in ipairs(body) do
    if line:match("^%s*|") then
      local count = 0
      for cell in (line:gsub("^%s*|", "") .. "|"):gmatch("([^|]*)|") do
        cells[#cells + 1] = markup.trim(cell)
        count = count + 1
      end
      if n == 1 then first_line_cells = count end
      if not columns and count > 1 then columns = count end
      -- The header row: a first line of cells followed by a blank line.
      if n == 1 and markup.blank(body[2]) and count > 1 then header = true end
    elseif not markup.blank(line) and #cells > 0 then
      cells[#cells] = cells[#cells] .. " " .. markup.trim(line)
    end
  end
  local cols = attributes and attributes:match('cols="?(%d+)') or nil
  columns = tonumber(cols) or columns or first_line_cells or 1
  local rows = {}
  for n, cell in ipairs(cells) do
    local row = math.floor((n - 1) / columns) + 1
    rows[row] = rows[row] or {}
    rows[row][#rows[row] + 1] = inline(cell)
  end
  return markup.table(rows, header and 1 or 0)
end

local function list_marker(line)
  local marks, rest = line:match("^%s*([%*%-]+) +(.*)$")
  if marks and (marks == "-" or not marks:find("-", 1, true)) then
    return #marks, false, rest
  end
  marks, rest = line:match("^%s*(%.+) +(.*)$")
  if marks then return #marks, true, rest end
  rest = line:match("^%s*%d+%. +(.*)$")
  if rest then return 1, true, rest end
  return nil
end

function render(lines)
  local out, i = {}, 1
  local attributes, title
  local function take_title()
    local t = title
    title = nil
    return t and ("<p><strong>" .. inline(t) .. "</strong></p>") or ""
  end
  while i <= #lines do
    local line = lines[i]
    local delimiter = delimiters[line:match("^(%S+)%s*$") or ""]
      or (line:match("^%-%-%-%-+%s*$") and "listing") or (line:match("^%.%.%.%.+%s*$") and "literal")
      or (line:match("^____+%s*$") and "quote") or (line:match("^%*%*%*%*+%s*$") and "sidebar")
      or (line:match("^====+%s*$") and "example") or (line:match("^////+%s*$") and "comment")
    if markup.blank(line) then
      i = i + 1
    elseif delimiter then
      local fence = markup.trim(line)
      local body = {}
      i = i + 1
      while i <= #lines and markup.trim(lines[i]) ~= fence do
        body[#body + 1] = lines[i]
        i = i + 1
      end
      i = i + 1
      local style = attributes and attributes:match("^%[([%w]+)") or nil
      local heading = take_title()
      if delimiter == "comment" then
        -- nothing
      elseif delimiter == "listing" or delimiter == "literal" or delimiter == "pass" then
        local language = attributes and attributes:match("^%[source,%s*([%w%+%-#]+)") or nil
        out[#out + 1] = heading .. markup.pre(body, language)
      elseif style and admonitions[style] then
        out[#out + 1] = markup.admonition(admonitions[style], render(body))
      elseif delimiter == "quote" then
        local by = attributes and attributes:match("^%[quote,%s*([^,%]]+)") or nil
        local cite = by and ("<p>" .. markup.text(by) .. "</p>") or ""
        out[#out + 1] = heading .. "<blockquote>" .. render(body) .. cite .. "</blockquote>"
      elseif delimiter == "sidebar" then
        out[#out + 1] = '<aside class="note">' .. heading .. render(body) .. "</aside>"
      else
        out[#out + 1] = '<div class="note">' .. heading .. render(body) .. "</div>"
      end
      attributes = nil
    elseif line:match("^|===") then
      local body = {}
      i = i + 1
      while i <= #lines and not lines[i]:match("^|===") do
        body[#body + 1] = lines[i]
        i = i + 1
      end
      i = i + 1
      out[#out + 1] = take_title() .. asciidoc_table(body, attributes)
      attributes = nil
    elseif line:match("^//") then
      i = i + 1
    elseif line:match("^:[%w_!%-]+!?:") then
      i = i + 1
    elseif line:match("^%[.*%]%s*$") then
      attributes = markup.trim(line)
      i = i + 1
    elseif line:match("^%.[^%s%.]") then
      title = line:sub(2)
      i = i + 1
    elseif line:match("^=+ ") then
      local marks, text = line:match("^(=+) +(.-)%s*=*%s*$")
      local level = math.min(#marks, 6)
      out[#out + 1] = "<h" .. level .. ">" .. inline(text) .. "</h" .. level .. ">"
      i = i + 1
    elseif line:match("^'''+%s*$") or line:match("^%-%-%-%s*$") or line:match("^%*%*%*%s*$") then
      out[#out + 1] = "<hr>"
      i = i + 1
    elseif line:match("^<<<+%s*$") then
      i = i + 1
    elseif line:match("^image::") then
      local src, alt = line:match("^image::([^%[]+)%[([^%]]*)%]")
      if src then out[#out + 1] = take_title() .. "<p>" .. markup.image(src, alt:match("^[^,]*")) .. "</p>" end
      i = i + 1
    elseif list_marker(line) then
      local items = {}
      while i <= #lines and not markup.blank(lines[i]) do
        local depth, ordered, rest = list_marker(lines[i])
        if depth then
          local box, after = rest:match("^%[([ xX%*])%] +(.*)$")
          local html
          if box then
            html = (box == " " and "[ ] " or "[x] ") .. after
          else
            html = rest
          end
          items[#items + 1] = { depth = depth, ordered = ordered, text = html }
        elseif lines[i]:match("^%+%s*$") then
          -- A list continuation: the next lines belong to the item.
          items[#items].text = items[#items].text .. "\n"
        elseif #items > 0 then
          items[#items].text = items[#items].text .. "\n" .. markup.trim(lines[i])
        end
        i = i + 1
      end
      for _, item in ipairs(items) do item.html = inline(item.text) end
      out[#out + 1] = take_title() .. markup.list(items)
    elseif line:match("^.-:::?%s") or line:match("^.-:::?$") then
      local entries = {}
      while i <= #lines and (lines[i]:match("^.-:::?%s") or lines[i]:match("^.-:::?$")) do
        local term, definition = lines[i]:match("^(.-):::?%s*(.*)$")
        i = i + 1
        while i <= #lines and not markup.blank(lines[i]) and not lines[i]:match("^.-:::?%s")
            and not lines[i]:match("^.-:::?$") do
          definition = definition .. " " .. markup.trim(lines[i])
          i = i + 1
        end
        entries[#entries + 1] = "<dt>" .. inline(term) .. "</dt><dd>" .. inline(markup.trim(definition)) .. "</dd>"
        while i <= #lines and markup.blank(lines[i]) and lines[i + 1] and lines[i + 1]:match("^.-:::?") do i = i + 1 end
      end
      out[#out + 1] = take_title() .. "<dl>" .. table.concat(entries, "\n") .. "</dl>"
    elseif line:match("^ ") then
      local block = {}
      while i <= #lines and not markup.blank(lines[i]) do
        block[#block + 1] = lines[i]
        i = i + 1
      end
      out[#out + 1] = take_title() .. markup.pre(markup.dedent(block, markup.indent(block[1])))
    else
      local block = {}
      while i <= #lines and not markup.blank(lines[i]) and not lines[i]:match("^%[.*%]%s*$")
          and not delimiters[markup.trim(lines[i])] and not lines[i]:match("^|===") do
        block[#block + 1] = lines[i]
        i = i + 1
      end
      local text = table.concat(block, "\n")
      local label, rest = text:match("^(%u+): (.*)$")
      local style = attributes and attributes:match("^%[(%u+)%]") or nil
      if label and admonitions[label] then
        out[#out + 1] = markup.admonition(admonitions[label], "<p>" .. inline(rest) .. "</p>")
      elseif style and admonitions[style] then
        out[#out + 1] = markup.admonition(admonitions[style], "<p>" .. inline(text) .. "</p>")
      else
        out[#out + 1] = take_title() .. "<p>" .. inline(text) .. "</p>"
      end
      attributes = nil
    end
  end
  return table.concat(out, "\n")
end

return function(text)
  return render(markup.lines(text))
end
