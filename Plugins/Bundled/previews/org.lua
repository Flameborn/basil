-- Org to HTML, the parts documents use most: headings (* to ******, tags left out), the
-- #+TITLE, paragraphs, lists (- + and numbers, nested by indentation, checkboxes, "term ::
-- description"), tables (rows before the first |---| line are headers), #+BEGIN_SRC,
-- EXAMPLE, QUOTE, VERSE and other blocks, fixed-width lines (": text"), rules (-----),
-- comments, keywords and drawers (:PROPERTIES: ... :END:). Inline: *bold*, /italic/,
-- _underline_, +strike-through+, =verbatim=, ~code~, [[address][description]] links and bare
-- addresses.
local markup = require("markup")

local function inline(s)
  local k = markup.inline()
  s = s:gsub("%[%[([^%]]+)%]%[([^%]]+)%]%]", function(url, text)
    local file = url:gsub("^file:", "")
    if file:match("%.png$") or file:match("%.jpe?g$") or file:match("%.gif$") or file:match("%.svg$") then
      if text:match("^file:") then return k.keep(markup.image(file, "")) end
    end
    return k.keep(markup.link(url, inline(text)))
  end)
  s = s:gsub("%[%[([^%]]+)%]%]", function(url)
    local file = url:gsub("^file:", "")
    if file:match("%.png$") or file:match("%.jpe?g$") or file:match("%.gif$") then return k.keep(markup.image(file, "")) end
    return k.keep(markup.link(url, markup.text(url)))
  end)
  for _, mark in ipairs({ "=", "~" }) do
    s = markup.spans(s, mark, function(body) return k.keep("<code>" .. markup.text(body) .. "</code>") end)
  end
  s = markup.autolink(s, k.keep)
  s = markup.text(s)
  s = markup.emphasis(s, "*", "strong")
  s = markup.emphasis(s, "/", "em")
  s = markup.emphasis(s, "_", "u")
  s = markup.emphasis(s, "+", "del")
  s = s:gsub("\\\\%s*\n", "<br>\n")
  return k.restore(s)
end

local render

local function list_marker(line)
  local spaces, marker, rest = line:match("^( *)([%-%+]) +(.*)$")
  if not marker then
    spaces, marker, rest = line:match("^( +)(%*) +(.*)$")
  end
  if marker then return #spaces, false, rest end
  spaces, rest = line:match("^( *)%d+[%.%)] +(.*)$")
  if spaces then return #spaces, true, rest end
  return nil
end

local function item_html(text)
  local box, rest = text:match("^%[([ xX%-])%] +(.*)$")
  local prefix = ""
  if box then
    prefix = box == " " and "[ ] " or (box == "-" and "[-] " or "[x] ")
    text = rest
  end
  local term, description = text:match("^(.-) :: (.*)$")
  if term then
    return prefix .. "<strong>" .. inline(term) .. "</strong>: " .. inline(description)
  end
  return markup.text(prefix) .. inline(text)
end

function render(lines)
  local out, i = {}, 1
  while i <= #lines do
    local line = lines[i]
    local upper = line:upper()
    if markup.blank(line) then
      i = i + 1
    elseif upper:match("^%s*#%+BEGIN_") then
      local kind, argument = line:match("^%s*#%+[Bb][Ee][Gg][Ii][Nn]_(%S+)%s*(.*)$")
      kind = kind:upper()
      local body = {}
      i = i + 1
      while i <= #lines and not lines[i]:upper():match("^%s*#%+END_" .. kind:gsub("%p", "%%%0")) do
        body[#body + 1] = lines[i]
        i = i + 1
      end
      i = i + 1
      if kind == "SRC" then
        out[#out + 1] = markup.pre(body, argument:match("^(%S+)"))
      elseif kind == "EXAMPLE" or kind == "VERSE" or kind == "EXPORT" then
        out[#out + 1] = markup.pre(body)
      elseif kind == "QUOTE" then
        out[#out + 1] = "<blockquote>" .. render(body) .. "</blockquote>"
      elseif kind == "COMMENT" then
        -- nothing
      else
        out[#out + 1] = '<div class="note">' .. render(body) .. "</div>"
      end
    elseif upper:match("^%s*#%+TITLE:") then
      out[#out + 1] = "<h1>" .. inline(markup.trim(line:match(":(.*)$"))) .. "</h1>"
      i = i + 1
    elseif line:match("^%s*#%+") or line:match("^%s*# ") or line:match("^%s*#$") then
      i = i + 1
    elseif line:match("^%s*:[%w_]+:%s*$") and not line:match("^%s*:END:") then
      -- A drawer: up to :END:.
      i = i + 1
      while i <= #lines and not lines[i]:match("^%s*:END:%s*$") do i = i + 1 end
      i = i + 1
    elseif line:match("^%*+ ") then
      local stars, text = line:match("^(%*+) +(.*)$")
      text = text:gsub("%s+:[%w_@#%%:]+:%s*$", "")
      local level = math.min(#stars, 6)
      out[#out + 1] = "<h" .. level .. ">" .. inline(text) .. "</h" .. level .. ">"
      i = i + 1
    elseif line:match("^%s*%-%-%-%-%-+%s*$") then
      out[#out + 1] = "<hr>"
      i = i + 1
    elseif line:match("^%s*:%s") or line:match("^%s*:$") then
      local block = {}
      while i <= #lines and (lines[i]:match("^%s*:%s") or lines[i]:match("^%s*:$")) do
        block[#block + 1] = lines[i]:gsub("^%s*: ?", "")
        i = i + 1
      end
      out[#out + 1] = markup.pre(block)
    elseif line:match("^%s*|") then
      local rows, header = {}, 0
      while i <= #lines and lines[i]:match("^%s*|") do
        local row = lines[i]
        if row:match("^%s*|%-") then
          if header == 0 then header = #rows end
        else
          local cells = {}
          for cell in (row:gsub("^%s*|", ""):gsub("|%s*$", "") .. "|"):gmatch("([^|]*)|") do
            cells[#cells + 1] = inline(markup.trim(cell))
          end
          rows[#rows + 1] = cells
        end
        i = i + 1
      end
      if header == #rows then header = 0 end
      out[#out + 1] = markup.table(rows, header)
    elseif list_marker(line) then
      local items, indents = {}, {}
      local base = markup.indent(line)
      while i <= #lines do
        local current = lines[i]
        if markup.blank(current) then
          -- One blank line inside a list keeps it going; two end it.
          if markup.blank(lines[i + 1]) or not lines[i + 1] or markup.indent(lines[i + 1]) < base
              or (markup.indent(lines[i + 1]) == base and not list_marker(lines[i + 1])) then break end
          i = i + 1
        else
          local spaces, ordered, rest = list_marker(current)
          if spaces and spaces >= base then
            while #indents > 0 and indents[#indents] > spaces do indents[#indents] = nil end
            if #indents == 0 or indents[#indents] < spaces then indents[#indents + 1] = spaces end
            items[#items + 1] = { depth = #indents, ordered = ordered, text = rest }
          elseif markup.indent(current) > base and #items > 0 then
            items[#items].text = items[#items].text .. " " .. markup.trim(current)
          else
            break
          end
          i = i + 1
        end
      end
      for _, item in ipairs(items) do item.html = item_html(item.text) end
      out[#out + 1] = markup.list(items)
    else
      local block = {}
      while i <= #lines and not markup.blank(lines[i]) and not lines[i]:match("^%*+ ")
          and not lines[i]:match("^%s*#%+") and not lines[i]:match("^%s*|") and not list_marker(lines[i]) do
        block[#block + 1] = lines[i]
        i = i + 1
      end
      if #block == 0 then
        -- A line no other rule takes.
        block[1] = lines[i]
        i = i + 1
      end
      out[#out + 1] = "<p>" .. inline(table.concat(block, "\n")) .. "</p>"
    end
  end
  return table.concat(out, "\n")
end

return function(text)
  return render(markup.lines(text))
end
