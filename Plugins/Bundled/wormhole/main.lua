-- Wormhole: a place in Basil whose top folder lists Wormhole rooms, each a folder with the files
-- it shares. Copying (F5) into the top sends everything copied as one new room; copying out of a
-- room downloads; Copy Link gives the room's link; F8 deletes a room you sent (and forgets one
-- opened from someone's link). Rooms are kept in the plugin's store, their keys in the Keychain.

local wormhole = require("wormhole")

-- Rooms: { id, title, created, expires, mine } in the store; key, salt and writer token as a
-- secret "room/<id>".
local function rooms()
  local now = os.time()
  local list, kept = basil.store.get("rooms") or {}, {}
  for _, room in ipairs(list) do
    if (room.expires or 0) > now then kept[#kept + 1] = room else basil.secrets.set("room/" .. room.id, nil) end
  end
  if #kept ~= #list then basil.store.set("rooms", kept) end
  return kept
end

local function remember(room, secret)
  local list = rooms()
  for i = #list, 1, -1 do
    if list[i].id == room.id then table.remove(list, i) end
  end
  list[#list + 1] = room
  basil.store.set("rooms", list)
  basil.secrets.set("room/" .. room.id, basil.json.encode(secret))
end

local function forget(id)
  local list = rooms()
  for i = #list, 1, -1 do
    if list[i].id == id then table.remove(list, i) end
  end
  basil.store.set("rooms", list)
  basil.secrets.set("room/" .. id, nil)
end

-- Folder names of the rooms (titles, numbered when two are the same), newest last.
local function named()
  local result, used = {}, {}
  for _, room in ipairs(rooms()) do
    local name, n = room.title, 1
    while used[name:lower()] do
      n = n + 1
      name = room.title .. " (" .. n .. ")"
    end
    used[name:lower()] = true
    result[#result + 1] = { name = name, room = room }
  end
  return result
end

local function title(paths)
  local tops, order = {}, {}
  for _, p in ipairs(paths) do
    local top = p:match("^[^/]+")
    if not tops[top] then
      tops[top] = true
      order[#order + 1] = top
    end
  end
  if #order == 1 then return order[1] end
  return order[1] .. " and " .. (#order - 1) .. " more"
end

-- The room of a path ("/Room/folder/file") and the rest of the path ("folder/file").
local function locate(path)
  local first, rest = path.path:match("^/([^/]+)/?(.*)$")
  if not first then return nil end
  for _, entry in ipairs(named()) do
    if entry.name == first then return entry.room, rest end
  end
  return nil
end

local function secretOf(room)
  local text = basil.secrets.get("room/" .. room.id)
  if not text then error("The key of this room is missing from the Keychain.", 0) end
  local s = basil.json.decode(text)
  return { key = basil.base64.decode(s.key), salt = basil.base64.decode(s.salt),
           writer = s.writer and basil.base64.decode(s.writer), download = s.download }
end

-- Keeps the room's download access with its key, so reading it again later (also after Basil
-- restarts) does not use another of its downloads.
local function keepDownload(room, download)
  local text = basil.secrets.get("room/" .. room.id)
  if not text then return end
  local s = basil.json.decode(text)
  s.download = download
  basil.secrets.set("room/" .. room.id, basil.json.encode(s))
end

-- What is open: per room, its keys, file list and reader (with its piece cache).
local open = {}
local function opened(room)
  local o = open[room.id]
  if o and os.time() - o.fetched < 60 then return o end
  local secret = secretOf(room)
  local keys = wormhole.keychain(secret.key, secret.salt)
  local data = wormhole.fetch(room.id, keys)
  local reader = o and o.reader
  if not reader then
    reader = wormhole.reader(data, keys)
    reader.download = secret.download
    reader.onDownload = function(download) keepDownload(room, download) end
    -- Reading a room you sent uses one of the downloads meant for the people you sent it to.
    reader.beforeDownload = function()
      local left = reader.room.remaining
      if room.mine and left and left <= 1 and not basil.confirm(
          "Reading files of " .. room.title .. " here uses its last download: Wormhole then deletes the room "
          .. "and the link stops working. Read it anyway?", "Read Anyway") then
        error("Not read: " .. room.title .. " has one download left, kept for the people you sent the link to.", 0)
      end
    end
  end
  reader.room = data
  local tree = { [""] = {} }
  for _, f in ipairs(data.files) do
    local parent = ""
    local parts = {}
    for part in f.path:gmatch("[^/]+") do parts[#parts + 1] = part end
    for i, part in ipairs(parts) do
      local here = parent == "" and part or parent .. "/" .. part
      local list = tree[parent]
      if i == #parts then
        list[#list + 1] = { name = part, size = f.size, modified = data.created, file = f }
      elseif not tree[here] then
        tree[here] = {}
        list[#list + 1] = { name = part, kind = "folder", modified = data.created }
      end
      parent = here
    end
  end
  o = { keys = keys, data = data, reader = reader, tree = tree, fetched = os.time() }
  open[room.id] = o
  if math.abs((room.expires or 0) - data.expires) > 60 and data.expires > 0 then
    room.expires = data.expires
    local list = rooms()
    for _, r in ipairs(list) do if r.id == room.id then r.expires = data.expires end end
    basil.store.set("rooms", list)
  end
  return o
end

local place
place = basil.provider{
  id = "rooms",
  title = "Wormhole",
  caveats = { "Wormhole reads each file once while sending it; Basil compares the files before and after and fails the copy when one changed." },

  list = function(path)
    if path.path == "/" then
      local items = {}
      for _, entry in ipairs(named()) do
        items[#items + 1] = { name = entry.name, kind = "folder", modified = entry.room.created }
      end
      return items
    end
    local room, rest = locate(path)
    if not room then return nil end
    return opened(room).tree[rest]
  end,

  read = function(path, offset, length)
    local room, rest = locate(path)
    if not room then error("There is no such file in Wormhole.", 0) end
    local o = opened(room)
    for _, f in ipairs(o.data.files) do
      if f.path == rest then return o.reader:read(f, offset, length) end
    end
    error("There is no such file in this room.", 0)
  end,

  -- Controls of the F5 / F6 dialog when copying into the top folder.
  options = function(target)
    if target.path ~= "/" then return nil end
    local life, counts = {}, {}
    for i, l in ipairs(wormhole.lifetimes) do life[i] = { l[1], l[2] } end
    for i, n in ipairs(wormhole.downloads) do counts[i] = { n, n == 1 and "1 download" or n .. " downloads" } end
    return {
      { id = "lifetime", title = "Link works for", choices = life, default = 86400 },
      { id = "downloads", title = "Downloads allowed", choices = counts, default = 100,
        help = "Wormhole deletes the room when the time is up or the last download is used." },
    }
  end,

  receive = function(target, items, op, options)
    if target.path ~= "/" then
      error("Copy into the top folder of Wormhole: each copy makes a new room with its own link.", 0)
    end

    local files, paths = {}, {}
    for _, top in ipairs(items) do
      for _, item in ipairs(basil.fs.walk(top)) do
        local skip = false
        for part in item.relative:gmatch("[^/]+") do
          if wormhole.isJunk(part) then skip = true end
        end
        if item.kind == "file" and not skip then
          files[#files + 1] = { item = item, path = item.relative }
          paths[#paths + 1] = item.relative
        elseif item.kind == "link" or item.kind == "folderlink" then
          op:log("Left out (links are not sent): " .. item.relative)
        end
      end
    end
    if #files == 0 then error("There are no files to send: Wormhole rooms hold files, not empty folders.", 0) end

    local sent = wormhole.send(files, { lifetime = options.lifetime or 86400, downloads = options.downloads or 100 }, op)
    remember({ id = sent.id, title = title(paths), created = os.time(), expires = sent.expires, mine = true },
             { key = basil.base64.encode(sent.key), salt = basil.base64.encode(sent.salt),
               writer = basil.base64.encode(sent.writer) })
    op:log("Sent as " .. title(paths) .. "; Copy Link on its folder gives the link.")
  end,

  remove = function(path)
    local room, rest = locate(path)
    if not room then error("There is no such room in Wormhole.", 0) end
    if rest ~= "" then error("Files in a Wormhole room cannot be deleted one by one. Delete the room instead.", 0) end
    if room.mine then
      local secret = secretOf(room)
      if secret.writer then
        local ok, err = pcall(wormhole.delete, room.id, secret.writer)
        if not ok and not tostring(err):find("expired or was deleted", 1, true) then error(err, 0) end
      end
    end
    forget(room.id)
    open[room.id] = nil
  end,

  link = function(path)
    local room = locate(path)
    if not room then error("There is no such room in Wormhole.", 0) end
    return wormhole.link(room.id, secretOf(room).key)
  end,
}

-- Time left on each room, in the top folder.
basil.column{
  id = "expires", title = "Expires", width = 110,
  fill = function(folder, items)
    if folder.place ~= place or folder.path ~= "/" then return nil end
    local now, result = os.time(), {}
    for _, entry in ipairs(named()) do
      local left = (entry.room.expires or 0) - now
      local text
      if left < 3600 then
        local minutes = math.max(1, math.floor(left / 60))
        text = minutes == 1 and "in 1 minute" or "in " .. minutes .. " minutes"
      else
        local hours = math.floor(left / 3600)
        text = hours == 1 and "in 1 hour" or "in " .. hours .. " hours"
      end
      result[entry.name] = text
    end
    return result
  end,
}

basil.command{
  id = "open", title = "Wormhole Rooms", menu = "Net",
  run = function() basil.navigate(basil.path(place, "/")) end,
}

-- The selected items (or the cursor item) as a new room, from the context menu or Net > Wormhole:
-- the same as F5 into Wormhole's top folder, with its choices asked first.
basil.command{
  id = "send", title = "Send with Wormhole...", menu = "Net", context = true, when = "items",
  run = function(ctx)
    if ctx.pane.folder.place == place then
      basil.announce("These are already in Wormhole. Copy Link on a room gives its link.")
      return
    end
    basil.copy(ctx.pane.items, basil.path(place, "/"), { ask = true })
  end,
}

basil.command{
  id = "openLink", title = "Open Wormhole Link...", menu = "Net",
  run = function()
    -- A Wormhole link on the clipboard fills the field in.
    local copied = basil.clipboard()
    local initial = (copied and wormhole.parseLink(copied)) and copied:gsub("^%s+", ""):gsub("%s+$", "") or ""
    local text = basil.ask("Wormhole link to open:", initial)
    if not text then return end
    local id, key64 = wormhole.parseLink(text)
    if not id then
      basil.announce("That is not a Wormhole link. It looks like https://wormhole.app/ABC123#key.")
      return
    end
    local ok, err = pcall(function()
      for _, room in ipairs(rooms()) do
        if room.id == id then return end      -- already listed (sent from here, or opened before)
      end
      local key = basil.base64.decode(key64)
      local salt = wormhole.salt(id)
      local data = wormhole.fetch(id, wormhole.keychain(key, salt))
      local paths = {}
      for _, f in ipairs(data.files) do paths[#paths + 1] = f.path end
      remember({ id = id, title = title(paths), created = data.created or os.time(), expires = data.expires, mine = false },
               { key = basil.base64.encode(key), salt = basil.base64.encode(salt) })
    end)
    if not ok then
      basil.announce(tostring(err))
      return
    end
    for _, entry in ipairs(named()) do
      if entry.room.id == id then
        basil.navigate(basil.join(basil.path(place, "/"), entry.name))
        return
      end
    end
  end,
}
