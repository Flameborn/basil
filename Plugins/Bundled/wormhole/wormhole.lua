-- wormhole.app's protocol, as its website uses it.
--
-- A room has a random 16-byte key (in the link after "#", never sent to the server) and a salt.
-- HKDF-SHA256 of the key gives the reader's token ("authentication") and the key of the file
-- list ("metadata"). Each file is encrypted with RFC 8188 (aes128gcm, 64 KiB records) under the
-- key itself. The encrypted files, one after another, are cut into pieces of a torrent; the
-- pieces are uploaded to Backblaze B2 as "<room>/<piece>", and the torrent (names, sizes, piece
-- hashes) goes to the server encrypted with the metadata key.

local bencode = require("bencode")

local M = {}

M.origin = "https://wormhole.app"
local BUCKET = "socket-dev-prod"
local TRACKER = "wss://wormhole.app/websocket"
local RS = 65536                  -- record size of the file encryption
local CHUNK = RS - 17             -- plaintext bytes per record
local MAX_ROOM = 10e9             -- the website refuses more
local PING = 30                   -- seconds between "uploader online" calls while sending

M.lifetimes = { { 3600, "1 hour" }, { 7200, "2 hours" }, { 21600, "6 hours" }, { 43200, "12 hours" }, { 86400, "24 hours" } }
M.downloads = { 1, 5, 10, 20, 50, 100 }

-- Files the website leaves out of rooms.
local junk = { [".DS_Store"] = true, ["Thumbs.db"] = true, ["desktop.ini"] = true, ["ehthumbs.db"] = true }
function M.isJunk(name)
  return junk[name] or name:sub(1, 2) == "._"
end

function M.encryptedSize(n) return 21 + n + 17 * math.ceil(n / CHUNK) end
function M.plainSize(e)
  local r = e - 21
  return r - 17 * math.ceil(r / RS)
end

-- The torrent's piece length for `total` encrypted bytes, as the website picks it.
function M.pieceLength(total)
  local n = total < 1024 and 1 or total / 1024
  local byLength = math.max(16384, 2 ^ math.floor(math.log(n) / math.log(2) + 0.5))
  local small = 16384 * math.ceil(math.min(5e6, total) / 16384)
  return math.max(byLength, small)
end

-- The size the website reports: megabytes with at most three significant digits.
local function sizeMb(bytes)
  local mb = bytes / 1e6
  local scale, rounded = 1, math.floor(mb + 0.5)
  while rounded > 100 do
    scale = scale * 10
    rounded = math.floor(mb / scale + 0.5)
  end
  return rounded * scale
end

-- Keys of a room from its raw key and salt.
function M.keychain(key, salt)
  return {
    key = key,
    salt = salt,
    reader = basil.crypto.hkdf{ key = key, salt = salt, info = "authentication", length = 16 },
    meta = basil.crypto.hkdf{ key = key, salt = salt, info = "metadata", length = 16 },
  }
end

local function bearer(token) return "Bearer sync-v1 " .. basil.base64.encode(token) end

-- A call to Wormhole's API: the decoded JSON answer. Network errors, 429 and 5xx are tried
-- again; other failures raise a sentence.
local function api(method, path, body, token)
  local headers = { Accept = "application/json" }
  if body ~= nil then headers["Content-Type"] = "application/json" end
  if token then headers.Authorization = bearer(token) end
  local last
  for attempt = 1, 4 do
    local ok, res = pcall(basil.http, { url = M.origin .. path, method = method, headers = headers,
                                        body = body ~= nil and basil.json.encode(body) or nil, timeout = 60 })
    if ok and res.status >= 200 and res.status < 300 then
      if res.body == nil or res.body == "" then return {} end
      local parsed, value = pcall(basil.json.decode, res.body)
      return parsed and value or {}
    end
    if ok and res.status == 403 then error("Wormhole refused the key of this room. The link may be incomplete.", 0) end
    if ok and (res.status == 404 or res.status == 410) then error("This Wormhole room has expired or was deleted.", 0) end
    last = ok and ("Wormhole answered " .. res.status) or tostring(res)
    if ok and res.status < 500 and res.status ~= 429 then break end
    basil.sleep(attempt * 2)
  end
  error(last, 0)
end

-- The parts of a link: "https://wormhole.app/ABC123#key".
function M.parseLink(text)
  text = (text or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local id, key = text:match("wormhole%.app/([%w]+)#([%w_%-]+)")
  if not id then id, key = text:match("^([%w]+)#([%w_%-]+)$") end
  return id, key
end

function M.link(id, key) return M.origin .. "/" .. id .. "#" .. basil.base64.encode(key, { url = true }) end

-- Room data the server keeps: expiry, downloads left, and the decrypted torrent.
function M.fetch(id, keys)
  local room = api("GET", "/api/room/" .. id, nil, keys.reader)
  if room.cloudState ~= "uploaded" then
    error("This room is only shared peer to peer while its sender's browser page is open, which Basil cannot download.", 0)
  end
  local sealed = basil.base64.decode(room.encryptedTorrentFile or "")
  local plain = basil.crypto.decrypt{ key = keys.meta, nonce = sealed:sub(1, 16), data = sealed:sub(17) }
  local torrent, spans = bencode.decode(plain)
  local info = torrent.info or error("The room's file list is damaged.", 0)
  local files, offset = {}, 0
  if info.files then
    for _, f in ipairs(info.files) do
      local parts = f["path.utf-8"] or f.path
      files[#files + 1] = { path = table.concat(parts, "/"), offset = offset, length = f.length,
                            size = M.plainSize(f.length) }
      offset = offset + f.length
    end
  else
    files[1] = { path = info.name, offset = 0, length = info.length, size = M.plainSize(info.length) }
  end
  return {
    id = id,
    expires = (room.expiresAtTimestampMs or 0) / 1000,
    remaining = room.remainingDownloads,
    created = torrent["creation date"],
    pieceLength = info["piece length"],
    total = offset,
    files = files,
    infoHash = spans.info and basil.hash("sha1", plain:sub(spans.info[1], spans.info[2])),
  }
end

-- The salt of a room someone else made (to read it from its link).
function M.salt(id)
  return basil.base64.decode(api("GET", "/api/room/" .. id .. "/salt").salt)
end

function M.delete(id, writer)
  api("DELETE", "/api/room/" .. id, nil, writer)
end

-- Reading: pieces of the encrypted stream from B2, the last few kept, decrypted by records.
local Reader = {}
Reader.__index = Reader

function M.reader(room, keys)
  return setmetatable({ room = room, keys = keys, pieces = {}, order = {}, salts = {} }, Reader)
end

-- Access to the room's pieces. Wormhole counts every request for it as one download (the room
-- is deleted when none are left), so it is asked for only when there is none yet or it expired:
-- `beforeDownload` may refuse, `onDownload` keeps the new one.
function Reader:auth(renew)
  if renew or not self.download then
    if self.beforeDownload then self.beforeDownload() end
    self.download = api("POST", "/api/room/" .. self.room.id .. "/b2/auth-download", nil, self.keys.reader)
    if self.onDownload then self.onDownload(self.download) end
  end
  return self.download
end

function Reader:piece(index)
  local cached = self.pieces[index]
  if cached then return cached end
  local last
  for attempt = 1, 4 do
    local auth = self:auth(attempt > 1 and last == 401)
    local url = auth.downloadUrl .. "/file/" .. BUCKET .. "/" .. self.room.id .. "/" .. index
              .. "?Authorization=" .. auth.authorizationToken
    local ok, res = pcall(basil.http, { url = url, timeout = 120 })
    if ok and res.status == 200 then
      self.pieces[index] = res.body
      self.order[#self.order + 1] = index
      if #self.order > 3 then self.pieces[table.remove(self.order, 1)] = nil end
      return res.body
    end
    last = ok and res.status or 0
    if ok and last ~= 401 and last < 500 and last ~= 408 and last ~= 429 then break end
    basil.sleep(attempt)
  end
  error("Wormhole's storage answered " .. tostring(last) .. " for a piece of this room.", 0)
end

-- Encrypted bytes [first, last] (0-based, inclusive) of the room's stream.
function Reader:bytes(first, last)
  local size = self.room.pieceLength
  local parts = {}
  local index = math.floor(first / size)
  while index * size <= last do
    local data = self:piece(index)
    local base = index * size
    local from = math.max(first, base) - base + 1
    local to = math.min(last, base + #data - 1) - base + 1
    parts[#parts + 1] = data:sub(from, to)
    index = index + 1
  end
  return table.concat(parts)
end

-- `length` bytes of `file` (an entry of room.files) from `offset`.
function Reader:read(file, offset, length)
  if offset >= file.size or length <= 0 then return "" end
  local salt = self.salts[file.path]
  if not salt then
    local header = self:bytes(file.offset, file.offset + 20)
    salt = header:sub(1, 16)
    self.salts[file.path] = salt
  end
  local stop = math.min(file.size, offset + length)
  local first = math.floor(offset / CHUNK)
  local records = math.ceil(file.size / CHUNK)
  local after = math.ceil(stop / CHUNK)
  local from = file.offset + 21 + first * RS
  local to = math.min(file.offset + 21 + after * RS, file.offset + file.length) - 1
  local plain = basil.crypto.ece.decrypt{ key = self.keys.key, salt = salt, recordSize = RS, record = first,
                                          data = self:bytes(from, to), final = after == records }
  local skip = offset - first * CHUNK
  return plain:sub(skip + 1, skip + (stop - offset))
end

-- Sending: one room for `files` ({ item =, path = "Photos/a.jpg" }, in order), uploaded while
-- they are read once. `choice` has lifetime (seconds) and downloads. Reports through `op`.
-- Answers the room's id, key, salt, writer token and expiry.
function M.send(files, choice, op)
  local total, encrypted = 0, 0
  for _, f in ipairs(files) do
    f.size = f.item.size or 0
    f.length = M.encryptedSize(f.size)
    total = total + f.size
    encrypted = encrypted + f.length
  end
  if total > MAX_ROOM then
    error(string.format("These files are %.1f GB; a Wormhole room holds at most 10 GB.", total / 1e9), 0)
  end
  local pieceLength = M.pieceLength(encrypted)
  local key, salt = basil.crypto.random(16), basil.crypto.random(16)
  local keys = M.keychain(key, salt)
  local room = api("POST", "/api/room", { readerToken = basil.base64.encode(keys.reader), salt = basil.base64.encode(salt) })
  local id = room.id or error("Wormhole did not make a room.", 0)
  local writer = basil.base64.decode(room.writerToken)
  op:log("Room " .. id)

  local ok, result = pcall(function()
    local pieces = math.ceil(encrypted / pieceLength)
    if room.maxCloudSize and pieces * pieceLength > room.maxCloudSize then
      error(string.format("These files are too large for Wormhole's storage (at most %.1f GB). Larger rooms are only "
        .. "shared peer to peer while a browser page stays open, which Basil cannot do.", room.maxCloudSize / 1e9), 0)
    end
    if choice.lifetime ~= room.lifetime then
      api("PATCH", "/api/room/" .. id .. "/expiration", { lifetime = choice.lifetime }, writer)
    end
    if choice.downloads ~= room.maxDownloads then
      api("PATCH", "/api/room/" .. id .. "/expiration", { maxDownloads = choice.downloads }, writer)
    end

    local lastPing = 0
    local function ping()
      if os.time() - lastPing >= PING then
        api("PATCH", "/api/room/" .. id .. "/uploader-online", nil, writer)
        lastPing = os.time()
      end
    end

    local upload
    local function put(index, data, sha1)
      local last
      for attempt = 1, 5 do
        if not upload then
          upload = api("POST", "/api/room/" .. id .. "/b2/auth-upload", { numTokens = 1 }, writer)[1]
            or error("Wormhole gave no upload address.", 0)
        end
        local ok, res = pcall(basil.http, { url = upload.uploadUrl, method = "POST", timeout = 600, body = data, headers = {
          Authorization = upload.authorizationToken, ["X-Bz-Content-Sha1"] = sha1,
          ["X-Bz-File-Name"] = id .. "/" .. index, ["Content-Type"] = "application/octet-stream" } })
        if ok and res.status == 200 then return end
        last = ok and res.status or tostring(res)
        -- B2: 408 and 429 keep the address; anything else needs a new one.
        if not (ok and (res.status == 408 or res.status == 429)) then upload = nil end
        basil.sleep(attempt)
      end
      error("Wormhole's storage refused a piece (" .. tostring(last) .. ").", 0)
    end

    local hashes, buffer, buffered, index = {}, {}, 0, 0
    local function flush(final)
      while buffered >= pieceLength or (final and buffered > 0) do
        local data = table.concat(buffer)
        local piece = data:sub(1, pieceLength)
        local rest = data:sub(pieceLength + 1)
        buffer, buffered = { rest }, #rest
        ping()
        op:checkpoint()
        local sha1 = basil.hash("sha1", piece)
        put(index, piece, sha1)
        hashes[#hashes + 1] = basil.hex.decode(sha1)
        index = index + 1
      end
    end
    local function add(data)
      buffer[#buffer + 1] = data
      buffered = buffered + #data
      flush(false)
    end

    local step = 16 * CHUNK
    for n, f in ipairs(files) do
      op:file(f.item)
      op:items(n - 1, #files)
      local fileSalt = basil.crypto.random(16)
      add(basil.crypto.ece.header{ salt = fileSalt, recordSize = RS })
      local offset, record = 0, 0
      while offset < f.size do
        op:checkpoint()
        local count = math.min(step, f.size - offset)
        local plain = basil.fs.read(f.item, { offset = offset, length = count })
        if #plain ~= count then error(f.path .. " changed while it was sent: it is shorter than when the copy started.", 0) end
        offset = offset + count
        add(basil.crypto.ece.encrypt{ key = key, salt = fileSalt, recordSize = RS, record = record, data = plain,
                                      final = offset >= f.size })
        record = record + math.ceil(count / CHUNK)
        op:sent(offset)
      end
    end
    flush(true)
    op:items(#files, #files)

    local info = { name = "torrent", ["piece length"] = pieceLength, pieces = table.concat(hashes), private = 1,
                   nonce = basil.hex.encode(basil.crypto.random(16)) }
    if #files == 1 then
      info.name = files[1].path:match("([^/]+)$")
      info.length = files[1].length
    else
      info.files = {}
      for _, f in ipairs(files) do
        local parts = {}
        for part in f.path:gmatch("[^/]+") do parts[#parts + 1] = part end
        info.files[#info.files + 1] = { length = f.length, path = parts }
      end
    end
    local torrent = bencode.encode{ announce = TRACKER, ["announce-list"] = { { TRACKER } },
                                    ["creation date"] = os.time(), encoding = "UTF-8", info = info }
    local iv = basil.crypto.random(16)
    local sealed = iv .. basil.crypto.encrypt{ key = keys.meta, nonce = iv, data = torrent }
    api("PATCH", "/api/room/" .. id, { infoHash = basil.hash("sha1", bencode.encode(info)),
                                       encryptedTorrentFile = basil.base64.encode(sealed),
                                       multiFile = #files > 1, sizeMb = sizeMb(total) }, writer)
    api("POST", "/api/room/" .. id .. "/b2/finish-upload", { success = true }, writer)
  end)
  if not ok then
    pcall(M.delete, id, writer)
    error(result, 0)
  end
  local expires = (room.expiresAtTimestampMs or 0) / 1000
  local ok2, fresh = pcall(api, "GET", "/api/room/" .. id, nil, keys.reader)
  if ok2 and fresh.expiresAtTimestampMs then expires = fresh.expiresAtTimestampMs / 1000 end
  return { id = id, key = key, salt = salt, writer = writer, expires = expires }
end

return M
