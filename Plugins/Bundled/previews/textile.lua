-- Textile to HTML: headings (h1. to h6.), paragraphs (p.), quotes (bq.), code (bc., bc..),
-- preformatted text (pre.), footnotes (fn1.), lists (* and #, nested), definition lists
-- (- term := definition), tables (|_. header|cell|), and the inline marks *strong*,
-- **bold**, _emphasis_, __italic__, -deleted-, +inserted+, ^superscript^, ~subscript~,
-- @code@, ??citation??, "links":address, !images! and footnote references[1]. Class, id,
-- style and language modifiers are left out.
local markup = require("markup")

local signatures = { p = true, bq = true, bc = true, pre = true, notextile = true,
                     h1 = true, h2 = true, h3 = true, h4 = true, h5 = true, h6 = true }

local function inline(s)
  local k = markup.inline()
  s = s:gsub("@([^@\n]+)@", function(code) return k.keep("<code>" .. markup.text(code) .. "</code>") end)
  -- !image(alt)!:link
  s = s:gsub("!([^!%s%(]+)%(?([^%)!]*)%)?!(:?)(%S*)", function(src, alt, colon, link)
    local html = markup.image(src, alt)
    if colon == ":" and link ~= "" then return k.keep(markup.link(link, html)) end
    return k.keep(html) .. colon .. link
  end)
  -- "text(title)":address
  s = s:gsub('"([^"\n]+)":(%S+)', function(text, url)
    local trail = url:match("[%.,;:!%?%)]+$") or ""
    url = url:sub(1, #url - #trail)
    text = text:gsub("%s*%(([^%)]*)%)$", "")
    return k.keep(markup.link(url, inline(text))) .. trail
  end)
  s = s:gsub("(%S)%[(%d+)%]", function(before, n)
    return before .. k.keep('<sup><a href="#fn' .. n .. '">' .. n .. "</a></sup>")
  end)
  s = markup.autolink(s, k.keep)
  s = markup.text(s)
  for _, mark in ipairs({ { "**", "b" }, { "__", "i" }, { "??", "cite" }, { "*", "strong" }, { "_", "em" },
                          { "-", "del" }, { "+", "ins" }, { "^", "sup" }, { "~", "sub" }, { "%", "span" } }) do
    s = markup.emphasis(s, mark[1], mark[2])
  end
  s = s:gsub("\n", "<br>\n")
  return k.restore(s)
end

-- "h1(#id). Title" -> "h1", ".", "Title"; nil for lines that do not start a block.
local function signature(line)
  local name, extended, rest = line:match("^(%a+%d*)[^%s%.]*%.(%.?) (.*)$")
  if not name then return nil end
  if signatures[name] or name:match("^fn%d+$") then return name, extended == ".", rest end
  return nil
end

local function table_cells(line)
  local cells, header = {}, true
  line = line:gsub("^%s*|", ""):gsub("|%s*$", "")
  for cell in (line .. "|"):gmatch("([^|]*)|") do
    local mods, rest = cell:match("^([_\\/%d<>=%^~]+)%. (.*)$")
    local is_header = mods ~= nil and mods:find("_", 1, true) ~= nil
    if not is_header then header = false end
    cells[#cells + 1] = inline(markup.trim(rest or cell))
  end
  return cells, header
end

return function(text)
  local lines = markup.lines(text)
  local out, i = {}, 1
  local function paragraph_lines()
    local block = {}
    while i <= #lines and not markup.blank(lines[i]) do
      block[#block + 1] = lines[i]
      i = i + 1
    end
    return block
  end
  while i <= #lines do
    local line = lines[i]
    local name, extended, rest = signature(line)
    if markup.blank(line) then
      i = i + 1
    elseif name then
      lines[i] = rest
      local block = paragraph_lines()
      if extended then
        -- bc.. and friends go on over blank lines until the next block signature.
        while i <= #lines and not signature(lines[i]) do
          block[#block + 1] = lines[i]
          i = i + 1
        end
        while #block > 0 and markup.blank(block[#block]) do block[#block] = nil end
      end
      local body = table.concat(block, "\n")
      if name:match("^h%d$") then
        out[#out + 1] = "<" .. name .. ">" .. inline(body) .. "</" .. name .. ">"
      elseif name == "bq" then
        out[#out + 1] = "<blockquote><p>" .. inline(body) .. "</p></blockquote>"
      elseif name == "bc" or name == "pre" then
        out[#out + 1] = markup.pre(block)
      elseif name == "notextile" then
        out[#out + 1] = "<p>" .. markup.text(body) .. "</p>"
      elseif name:match("^fn") then
        local n = name:sub(3)
        out[#out + 1] = '<p class="note" id="fn' .. n .. '"><sup>' .. n .. "</sup> " .. inline(body) .. "</p>"
      else
        out[#out + 1] = "<p>" .. inline(body) .. "</p>"
      end
    elseif line:match("^[%*#]+ ") then
      local items = {}
      while i <= #lines and not markup.blank(lines[i]) do
        local marks, item = lines[i]:match("^([%*#]+) (.*)$")
        if marks then
          items[#items + 1] = { depth = #marks, ordered = marks:sub(-1) == "#", text = item }
        elseif #items > 0 then
          items[#items].text = items[#items].text .. "\n" .. lines[i]
        end
        i = i + 1
      end
      for _, item in ipairs(items) do item.html = inline(item.text) end
      out[#out + 1] = markup.list(items)
    elseif line:match("^%s*|") or line:match("^table[^%s]*%.%s*$") then
      if line:match("^table") then i = i + 1 end
      local rows, header = {}, 0
      while i <= #lines and lines[i]:match("^%s*|") do
        local cells, is_header = table_cells(lines[i])
        if is_header and #rows == header then header = header + 1 end
        rows[#rows + 1] = cells
        i = i + 1
      end
      out[#out + 1] = markup.table(rows, header)
    elseif line:match("^%- .-:=") then
      local entries = {}
      while i <= #lines and not markup.blank(lines[i]) do
        local term, definition = lines[i]:match("^%- (.-)%s*:=%s*(.*)$")
        if term then
          entries[#entries + 1] = "<dt>" .. inline(term) .. "</dt><dd>" .. inline(definition) .. "</dd>"
        elseif #entries > 0 then
          local more = inline(markup.trim(lines[i]))
          entries[#entries] = entries[#entries]:gsub("</dd>$", function() return " " .. more .. "</dd>" end)
        end
        i = i + 1
      end
      out[#out + 1] = "<dl>" .. table.concat(entries, "\n") .. "</dl>"
    else
      out[#out + 1] = "<p>" .. inline(table.concat(paragraph_lines(), "\n")) .. "</p>"
    end
  end
  return table.concat(out, "\n")
end
