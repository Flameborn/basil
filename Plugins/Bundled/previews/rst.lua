-- reStructuredText to HTML, the parts documents use most: section titles (underlined, or
-- over- and underlined; levels in the order they appear), paragraphs, bullet and enumerated
-- lists (nested by indentation), definition and field lists, literal blocks (after "::"),
-- block quotes, simple and grid tables (without spanning cells), transitions, footnotes, and
-- the directives code-block, code, image, figure, note, warning, tip and the other
-- admonitions, topic and sidebar. Inline: **strong**, *emphasis*, ``literals``, `text
-- <address>`_, named references to targets, :roles:, footnote references and bare addresses.
local markup = require("markup")

local adornment = "[=%-`:'\"~%^_%*%+#<>]"
local admonitions = { note = "Note", warning = "Warning", tip = "Tip", important = "Important", caution = "Caution",
                      danger = "Danger", attention = "Attention", hint = "Hint", error = "Error", seealso = "See also" }

local function is_adornment(line)
  if not line or #line < 2 then return false end
  local c = line:sub(1, 1)
  return c:match(adornment) ~= nil and line:match("^" .. c:gsub("%p", "%%%0") .. "+%s*$") ~= nil
end

local render

local function make_inline(targets)
  local function inline(s)
    local k = markup.inline()
    s = s:gsub("\\(%p)", function(c) return k.keep(markup.text(c)) end)
    s = s:gsub("``(.-)``", function(code) return k.keep("<code>" .. markup.text(code) .. "</code>") end)
    s = s:gsub(":(%a[%w%-]*):`([^`]+)`", function(role, body)
      if role == "code" or role == "literal" or role == "file" or role == "command" then
        return k.keep("<code>" .. markup.text(body) .. "</code>")
      end
      body = body:gsub("%s*<[^>]*>$", "")
      return k.keep(markup.text(body))
    end)
    s = s:gsub("`([^`<]-)%s*<([^>]+)>`__?", function(text, url)
      if text == "" then text = url end
      return k.keep(markup.link(url, markup.text(text)))
    end)
    s = s:gsub("`([^`]+)`__?", function(name)
      local url = targets[name:lower()]
      if url then return k.keep(markup.link(url, markup.text(name))) end
      return k.keep(markup.text(name))
    end)
    s = s:gsub("%[([%w#%*]+)%]_", function(label)
      return k.keep('<sup><a href="#fn-' .. markup.text(label) .. '">' .. markup.text(label) .. "</a></sup>")
    end)
    s = markup.autolink(s, k.keep)
    s = (s .. " "):gsub("(%w[%w%-%.]-)__?([^%w_])", function(name, after)
      local url = targets[name:lower()]
      if url then return k.keep(markup.link(url, markup.text(name))) .. after end
      return nil
    end):sub(1, -2)
    s = markup.text(s)
    s = markup.emphasis(s, "**", "strong")
    s = markup.emphasis(s, "*", "em")
    s = markup.emphasis(s, "`", "em")
    return k.restore(s)
  end
  return inline
end

-- The lines of an indented block starting at i: lines indented more than `base`, and blank
-- lines inside it. Returns them dedented and the index after the block.
local function indented_block(lines, i, base)
  local block, minimum = {}, nil
  while i <= #lines and (markup.blank(lines[i]) or markup.indent(lines[i]) > base) do
    block[#block + 1] = lines[i]
    if not markup.blank(lines[i]) then
      local n = markup.indent(lines[i])
      minimum = minimum and math.min(minimum, n) or n
    end
    i = i + 1
  end
  while #block > 0 and markup.blank(block[#block]) do block[#block] = nil end
  return markup.dedent(block, minimum or 0), i
end

local function simple_table(lines, i, inline)
  local columns = {}
  for from, run in lines[i]:gmatch("()(=+)") do columns[#columns + 1] = { from, from + #run - 1 } end
  -- Rows between the borders; a border followed by a blank line ends the table.
  local segments = { {} }
  i = i + 1
  while i <= #lines do
    local line = lines[i]
    if line:match("^=+[ =]*$") then
      i = i + 1
      if i > #lines or markup.blank(lines[i]) then break end
      segments[#segments + 1] = {}
    elseif markup.blank(line) then
      i = i + 1
    else
      local rows = segments[#segments]
      local cells = {}
      for c, range in ipairs(columns) do
        cells[c] = markup.trim(line:sub(range[1], c == #columns and #line or range[2]))
      end
      if cells[1] == "" and #rows > 0 then
        for c = 2, #cells do
          if cells[c] ~= "" then rows[#rows][c] = markup.trim(rows[#rows][c] .. " " .. cells[c]) end
        end
      else
        rows[#rows + 1] = cells
      end
      i = i + 1
    end
  end
  local rows, header = {}, #segments > 1 and #segments[1] or 0
  for _, segment in ipairs(segments) do
    for _, row in ipairs(segment) do
      for c, cell in ipairs(row) do row[c] = inline(cell) end
      rows[#rows + 1] = row
    end
  end
  return markup.table(rows, header), i
end

local function grid_table(lines, i, inline)
  local edges = {}
  for at in lines[i]:gmatch("()%+") do edges[#edges + 1] = at end
  local rows, header, current = {}, 0, nil
  i = i + 1
  while i <= #lines and (lines[i]:match("^%+") or lines[i]:match("^|")) do
    local line = lines[i]
    if line:match("^%+") then
      if current then rows[#rows + 1] = current end
      current = nil
      if line:match("^%+=") then header = #rows end
    else
      current = current or {}
      for c = 1, #edges - 1 do
        local part = markup.trim(line:sub(edges[c] + 1, edges[c + 1] - 1))
        current[c] = markup.trim((current[c] or "") .. " " .. part)
      end
    end
    i = i + 1
  end
  for _, row in ipairs(rows) do
    for c, cell in ipairs(row) do row[c] = inline(cell) end
  end
  return markup.table(rows, header), i
end

local function list_marker(line)
  local spaces, marker, rest = line:match("^( *)([%-%*%+]) +(.*)$")
  if marker then return #spaces, false, #spaces + 2, rest end
  local spaces2, number, rest2 = line:match("^( *)(%d+)[%.%)] +(.*)$")
  if not number then spaces2, number, rest2 = line:match("^( *)(#)%. +(.*)$") end
  if not number then spaces2, number, rest2 = line:match("^( *)%(?(%a)%) +(.*)$") end
  if number then
    local width = #line - #rest2
    return #spaces2, true, width, rest2
  end
  return nil
end

function render(lines, state)
  local inline = state.inline
  local out, i = {}, 1
  while i <= #lines do
    local line = lines[i]
    local nextline = lines[i + 1]
    if markup.blank(line) then
      i = i + 1
    elseif is_adornment(line) and lines[i + 2] and is_adornment(lines[i + 2]) and not markup.blank(nextline)
        and line:sub(1, 1) == lines[i + 2]:sub(1, 1) then
      local style = "o" .. line:sub(1, 1)
      if not state.levels[style] then
        state.order[#state.order + 1] = style
        state.levels[style] = #state.order
      end
      local level = math.min(state.levels[style], 6)
      out[#out + 1] = "<h" .. level .. ">" .. inline(markup.trim(nextline)) .. "</h" .. level .. ">"
      i = i + 3
    elseif nextline and is_adornment(nextline) and #markup.trim(nextline) >= #markup.trim(line) and markup.indent(line) == 0
        and not is_adornment(line) then
      local style = "u" .. nextline:sub(1, 1)
      if not state.levels[style] then
        state.order[#state.order + 1] = style
        state.levels[style] = #state.order
      end
      local level = math.min(state.levels[style], 6)
      out[#out + 1] = "<h" .. level .. ">" .. inline(markup.trim(line)) .. "</h" .. level .. ">"
      i = i + 2
    elseif is_adornment(line) and #markup.trim(line) >= 4 and markup.blank(nextline) then
      out[#out + 1] = "<hr>"
      i = i + 1
    elseif line:match("^=+ +=[= ]*$") then
      local html
      html, i = simple_table(lines, i, inline)
      out[#out + 1] = html
    elseif line:match("^%+%-[%-+]*%+%s*$") then
      local html
      html, i = grid_table(lines, i, inline)
      out[#out + 1] = html
    elseif line:match("^%.%. ") or line == ".." then
      local name, argument = line:match("^%.%. ([%w%-]+)::%s*(.*)$")
      local body
      body, i = indented_block(lines, i + 1, 0)
      -- Directive options (":linenos:") come first in the body.
      local options, content = {}, {}
      for _, l in ipairs(body) do
        local key, value = l:match("^:([%w%-]+):%s*(.*)$")
        if key and #content == 0 then
          options[key] = value
        elseif #content > 0 or not markup.blank(l) then
          content[#content + 1] = l
        end
      end
      name = name and name:lower()
      if name == "code-block" or name == "code" or name == "sourcecode" then
        out[#out + 1] = markup.pre(content, argument)
      elseif name == "image" then
        out[#out + 1] = "<p>" .. markup.image(argument, options.alt or "") .. "</p>"
      elseif name == "figure" then
        out[#out + 1] = "<figure>" .. markup.image(argument, options.alt or "") .. "<figcaption>"
          .. render(content, state) .. "</figcaption></figure>"
      elseif name and admonitions[name] then
        if argument ~= "" then table.insert(content, 1, argument) end
        out[#out + 1] = markup.admonition(admonitions[name], render(content, state))
      elseif name == "admonition" or name == "topic" or name == "sidebar" or name == "rubric" then
        out[#out + 1] = markup.admonition(argument ~= "" and argument or name, render(content, state))
      elseif not name then
        local label, note = line:match("^%.%. %[([%w#%*]+)%]%s*(.*)$")
        if label then
          table.insert(body, 1, note)
          out[#out + 1] = '<div class="note" id="fn-' .. markup.text(label) .. '"><p><sup>' .. markup.text(label)
            .. "</sup></p>" .. render(body, state) .. "</div>"
        end
        -- Link targets were read before; other ".." blocks are comments.
      end
    elseif list_marker(line) and markup.indent(line) == 0 then
      local _, ordered = list_marker(line)
      local items = {}
      while i <= #lines do
        local spaces, item_ordered, width, rest = list_marker(lines[i])
        if not spaces or spaces ~= 0 or item_ordered ~= ordered then break end
        local body
        body, i = indented_block(lines, i + 1, width - 1)
        table.insert(body, 1, rest)
        local html = render(body, state)
        -- A one-paragraph item reads without the paragraph around it.
        local only = html:match("^<p>(.*)</p>$")
        if only and not only:find("<p>", 1, true) then html = only end
        items[#items + 1] = "<li>" .. html .. "</li>"
        while i <= #lines and markup.blank(lines[i]) do i = i + 1 end
      end
      local tag = ordered and "ol" or "ul"
      out[#out + 1] = "<" .. tag .. ">" .. table.concat(items, "\n") .. "</" .. tag .. ">"
    elseif line:match("^:[^:]+:") then
      local entries = {}
      while i <= #lines do
        local field, value = lines[i]:match("^:([^:]+):%s*(.*)$")
        if not field then break end
        local body
        body, i = indented_block(lines, i + 1, 0)
        table.insert(body, 1, value)
        entries[#entries + 1] = "<dt>" .. inline(field) .. "</dt><dd>" .. render(body, state) .. "</dd>"
      end
      out[#out + 1] = "<dl>" .. table.concat(entries, "\n") .. "</dl>"
    elseif markup.indent(line) > 0 then
      local body
      body, i = indented_block(lines, i, 0)
      out[#out + 1] = "<blockquote>" .. render(body, state) .. "</blockquote>"
    elseif nextline and not markup.blank(nextline) and markup.indent(nextline) > 0 then
      -- A definition list: a term with its definition indented below.
      local entries = {}
      while i <= #lines and not markup.blank(lines[i]) and markup.indent(lines[i]) == 0
          and lines[i + 1] and not markup.blank(lines[i + 1]) and markup.indent(lines[i + 1]) > 0 do
        local term = lines[i]
        local body
        body, i = indented_block(lines, i + 1, 0)
        entries[#entries + 1] = "<dt>" .. inline(term) .. "</dt><dd>" .. render(body, state) .. "</dd>"
        while i <= #lines and markup.blank(lines[i]) do i = i + 1 end
      end
      out[#out + 1] = "<dl>" .. table.concat(entries, "\n") .. "</dl>"
    else
      local block = {}
      while i <= #lines and not markup.blank(lines[i]) and markup.indent(lines[i]) == 0 do
        block[#block + 1] = lines[i]
        i = i + 1
      end
      local text = table.concat(block, "\n")
      local literal = text:match("::%s*$")
      if literal then text = text:gsub("%s*::%s*$", function(m) return m:match("^%s") and "" or ":" end) end
      if text ~= "" then out[#out + 1] = "<p>" .. inline(text) .. "</p>" end
      if literal then
        while i <= #lines and markup.blank(lines[i]) do i = i + 1 end
        local body
        body, i = indented_block(lines, i, 0)
        out[#out + 1] = markup.pre(body)
      end
    end
  end
  return table.concat(out, "\n")
end

return function(text)
  local lines = markup.lines(text)
  -- Link targets: ".. _name: address" and "__ address".
  local targets = {}
  for _, line in ipairs(lines) do
    local name, url = line:match("^%.%. _([^:]+):%s*(%S+)%s*$")
    if name then targets[name:lower():gsub("^`", ""):gsub("`$", "")] = url end
  end
  local state = { inline = make_inline(targets), levels = {}, order = {} }
  return render(lines, state)
end
