-- Helpers the converters share: escaping, inline placeholders, emphasis, lists and tables.
local M = {}
local escape = basil.html.escape

-- Text for HTML content: escaped, apostrophes kept (they are safe in content, and "&#39;"
-- would put a # and ; where emphasis markers are looked for).
function M.text(s)
  return (escape(s):gsub("&#39;", "'"))
end

-- An address for href or src: only web, mail and relative addresses; others become "#".
function M.url(u)
  u = u:gsub("^%s+", ""):gsub("%s+$", "")
  local scheme = u:match("^([%a][%w+.%-]*):")
  if scheme and not ({ http = true, https = true, mailto = true, ftp = true })[scheme:lower()] then
    return "#"
  end
  return escape(u)
end

function M.link(url, html)
  return '<a href="' .. M.url(url) .. '">' .. html .. "</a>"
end

function M.image(src, alt)
  return '<img src="' .. M.url(src) .. '" alt="' .. escape(alt or "") .. '">'
end

-- Finished HTML (code, links) is kept aside as \1n\2 while the rest is escaped and its
-- emphasis marked, then put back.
function M.inline()
  local saved = {}
  local self = {}
  function self.keep(html)
    saved[#saved + 1] = html
    return "\1" .. #saved .. "\2"
  end
  function self.restore(s)
    local n
    repeat
      s, n = s:gsub("\1(%d+)\2", function(i) return saved[tonumber(i)] end)
    until n == 0
    return (s:gsub("\3", "<"):gsub("\5", "</"):gsub("\4", ">"))
  end
  return self
end

-- Removes the placeholder bytes from source text, so documents cannot forge them.
function M.clean(s)
  return (s:gsub("[\1-\5]", ""))
end

-- Text between two `marker`s where the opening one starts a word (after a space,
-- punctuation or the start) and the closing one ends it is replaced by `replace(body)`.
function M.spans(s, marker, replace)
  local m = marker:gsub("%p", "%%%0")
  local pattern = "([%s%p%c])" .. m .. "(%S.-)" .. m .. "([%s%p%c])"
  local function each(before, body, after)
    if body:sub(-1):match("%s") then return nil end
    return before .. replace(body) .. after
  end
  s = " " .. s .. " "
  -- Twice: a match takes the space after it, which the next one may start with.
  s = s:gsub(pattern, each):gsub(pattern, each)
  return s:sub(2, -2)
end

-- marker...marker becomes <tag>...</tag> (see spans). The tags are written as \3tag\4 and
-- \5tag\4 until `restore`, so their "<", "/" and ">" are never taken for markers.
function M.emphasis(s, marker, tag)
  return M.spans(s, marker, function(body) return "\3" .. tag .. "\4" .. body .. "\5" .. tag .. "\4" end)
end

-- Bare web addresses in raw text become links (kept aside).
function M.autolink(s, keep)
  return (s:gsub("(https?://[%w%-%._~:/%?#%[%]@!%$&'%(%)%*%+,;=%%]+)", function(url)
    local trail = url:match("[%.,;:!%?%)%]']+$") or ""
    url = url:sub(1, #url - #trail)
    return keep(M.link(url, M.text(url))) .. trail
  end))
end

-- Nested lists from items { depth = 1.., ordered = bool, html = "..." }.
function M.list(items)
  local out, stack = {}, {}
  for _, item in ipairs(items) do
    local tag = item.ordered and "ol" or "ul"
    local depth = math.max(1, math.min(item.depth, #stack + 1))
    while #stack > depth do out[#out + 1] = "</li></" .. table.remove(stack) .. ">" end
    if #stack == depth then
      if stack[depth] ~= tag then
        out[#out + 1] = "</li></" .. table.remove(stack) .. ">"
      else
        out[#out + 1] = "</li>"
      end
    end
    if #stack < depth then
      stack[#stack + 1] = tag
      out[#out + 1] = "<" .. tag .. ">"
    end
    out[#out + 1] = "<li>" .. item.html
  end
  while #stack > 0 do out[#out + 1] = "</li></" .. table.remove(stack) .. ">" end
  return table.concat(out, "\n")
end

-- A table from rows of finished cell HTML; the first `header` rows are column headers.
function M.table(rows, header, caption)
  local out = { "<table>" }
  if caption then out[#out + 1] = "<caption>" .. caption .. "</caption>" end
  for i, row in ipairs(rows) do
    local cells = {}
    for _, cell in ipairs(row) do
      if i <= (header or 0) then
        cells[#cells + 1] = '<th scope="col">' .. cell .. "</th>"
      else
        cells[#cells + 1] = "<td>" .. cell .. "</td>"
      end
    end
    out[#out + 1] = "<tr>" .. table.concat(cells) .. "</tr>"
  end
  out[#out + 1] = "</table>"
  return table.concat(out, "\n")
end

-- The text's lines, with Windows and old Mac line ends read as "\n" and tabs as 4 spaces.
function M.lines(text)
  text = M.clean(text):gsub("\r\n?", "\n"):gsub("\t", "    ")
  local lines = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
  return lines
end

function M.blank(line)
  return line == nil or line:match("^%s*$") ~= nil
end

function M.trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.indent(line)
  return #line:match("^( *)")
end

-- Removes `n` spaces of indentation from each line (fewer where a line has fewer).
function M.dedent(lines, n)
  local out = {}
  for i, line in ipairs(lines) do
    local spaces = math.min(n, M.indent(line))
    out[i] = line:sub(spaces + 1)
  end
  return out
end

function M.pre(lines, language)
  local class = language and language ~= "" and (' class="language-' .. escape(language) .. '"') or ""
  return "<pre><code" .. class .. ">" .. escape(table.concat(lines, "\n")) .. "</code></pre>"
end

function M.admonition(title, html)
  return '<div class="admonition" role="note"><p><strong>' .. M.text(title) .. "</strong></p>" .. html .. "</div>"
end

return M
