-- Bencoding, the format of .torrent files: integers, byte strings, lists and dictionaries.
-- Tables with only the keys 1...n are lists; other tables are dictionaries (keys sorted).

local M = {}

local function isList(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  if n == 0 then return false end
  for i = 1, n do
    if t[i] == nil then return false end
  end
  return true
end

local function encode(value, out)
  local kind = type(value)
  if kind == "number" then
    out[#out + 1] = string.format("i%.0fe", value)
  elseif kind == "string" then
    out[#out + 1] = #value .. ":" .. value
  elseif kind == "boolean" then
    out[#out + 1] = value and "i1e" or "i0e"
  elseif kind == "table" then
    if isList(value) then
      out[#out + 1] = "l"
      for _, item in ipairs(value) do encode(item, out) end
    else
      out[#out + 1] = "d"
      local keys = {}
      for k in pairs(value) do keys[#keys + 1] = tostring(k) end
      table.sort(keys)
      for _, k in ipairs(keys) do
        encode(k, out)
        encode(value[k], out)
      end
    end
    out[#out + 1] = "e"
  else
    error("bencode cannot hold a " .. kind, 0)
  end
end

function M.encode(value)
  local out = {}
  encode(value, out)
  return table.concat(out)
end

-- Decodes `text`; also answers where each top-level dictionary value starts and ends, so the
-- exact bytes of "info" can be hashed.
function M.decode(text)
  local pos = 1
  local spans = {}
  local function fail(what) error("not a torrent file (" .. what .. " at byte " .. pos .. ")", 0) end
  local function value(depth)
    local c = text:sub(pos, pos)
    if c == "i" then
      local stop = text:find("e", pos, true) or fail("unfinished number")
      local n = tonumber(text:sub(pos + 1, stop - 1)) or fail("bad number")
      pos = stop + 1
      return n
    elseif c == "l" then
      pos = pos + 1
      local list = {}
      while text:sub(pos, pos) ~= "e" do
        if pos > #text then fail("unfinished list") end
        list[#list + 1] = value(depth + 1)
      end
      pos = pos + 1
      return list
    elseif c == "d" then
      pos = pos + 1
      local dict = {}
      while text:sub(pos, pos) ~= "e" do
        if pos > #text then fail("unfinished dictionary") end
        local key = value(depth + 1)
        if type(key) ~= "string" then fail("a key that is not a string") end
        local start = pos
        dict[key] = value(depth + 1)
        if depth == 0 then spans[key] = { start, pos - 1 } end
      end
      pos = pos + 1
      return dict
    elseif c:match("%d") then
      local colon = text:find(":", pos, true) or fail("unfinished string")
      local length = tonumber(text:sub(pos, colon - 1)) or fail("bad string length")
      local s = text:sub(colon + 1, colon + length)
      if #s ~= length then fail("short string") end
      pos = colon + length + 1
      return s
    end
    fail("unexpected byte")
  end
  local result = value(0)
  return result, spans
end

return M
