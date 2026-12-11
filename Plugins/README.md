# Writing Basil plugins

Basil plugins are written in Lua and run in LuaJIT 2.1. Write them against Lua 5.1: LuaJIT's extensions (`bit`, `jit`, and `ffi` with permission) are there too.

## Where plugins live

Each plugin is a folder in `~/Library/Application Support/Basil/Plugins`. Basil keeps this guide there as `README.md`, the example plugins in its `Examples` folder (never loaded as plugins), and the plugins Basil comes with (such as `wormhole` and `previews`) in their own folders; all of them are replaced with Basil's own copies at launch, so make changes in a copy with another folder name and id. Settings > Plugins has Open Plugins Folder, lists every plugin found there, and turns each one on or off. A new plugin is off until you turn it on; only a plugin Basil comes with that asks for no permissions may start on (`"onByDefault": true` in its plugin.json), and it stays off once you turn it off. Changes to a plugin's files take effect with Reload Plugin.

A plugin folder holds:

- `plugin.json`, the manifest, read before any of the plugin's code runs.
- `main.lua`, run when the plugin is turned on (another file can be named in the manifest).
- Any other `.lua` files, loaded with `require`.

```json
{
  "id": "com.example.wordcount",
  "name": "Word Count",
  "version": "1.0",
  "description": "A Words column for text files.",
  "author": "Your name",
  "main": "main.lua",
  "permissions": []
}
```

`id`, `name` and `version` are required. The id may use letters, digits, dots, dashes and underscores and must be unique among installed plugins.

## What a plugin can reach

Without permissions a plugin works only through Basil: it reads files through Basil's providers (local disks, servers, archives), changes them only through Basil's queue, and talks to the user through Basil's dialogs. Its Lua has the base library, `string`, `table`, `math`, `coroutine`, `bit`, `jit`, and from `os` only `time`, `clock`, `date` and `difftime`. There is no `io`, no `debug`, no `dofile` or `loadfile`, and no loading of compiled (binary) chunks.

Three permissions can be asked for in `permissions`. Basil asks the user once, when the plugin is turned on:

| Permission | Gives |
|---|---|
| `network` | `basil.http` |
| `shell` | `basil.shell` |
| `ffi` | `require("ffi")`: LuaJIT's FFI, which can call any C function, so everything the user's account can do |

## Paths and items

A path is a table `{ place = "local", path = "/Users/me/Music" }`. `place` is `"local"` for this Mac; other places (servers, archives, a plugin's own provider) get a token that Basil hands out. An absolute string such as `"/tmp"` also works where a path is expected and means this Mac.

An item is a path with more fields: `name`, `kind` (`"file"`, `"folder"`, `"link"`, `"folderlink"`, `"other"`), `size` (bytes, files only), `modified` and `created` (seconds since 1970), `hidden`.

Helpers: `basil.path(place, path)` (or `basil.path("/abs/local/path")`), `basil.name(p)`, `basil.parent(p)`, `basil.join(p, name)`.

## Functions

Functions that wait (dialogs, files, the shell, the network, `basil.sleep`, Basil's operations) can be called from commands, columns, providers and operations; the plugin's code waits for the answer without holding up Basil. They cannot be used inside coroutines the plugin makes itself, or in Multi-Rename placeholders. A function that fails raises a Lua error; use `pcall` to handle it.

### Commands

```lua
basil.command{
  id = "greet",                 -- the command's id, unique in the plugin
  title = "Greet",              -- in menus and Settings > Keys
  keys = { "Ctrl+Shift+G" },    -- optional default keys, written like Settings > Keys writes them
  menu = "Commands/Plugins",    -- the menu, and submenus after slashes (this is the default)
  submenu = "Greetings",        -- optional: a submenu of that menu (false: never grouped, see below)
  context = true,               -- also in the pane's context menu, in its Plugins submenu
  when = "files",               -- in the context menu only for "items", "files" or "folders" ("always" by default)
  run = function(ctx)
    -- ctx.pane.folder, ctx.pane.cursor (an item or nil), ctx.pane.items (selected, or the cursor item)
    -- ctx.other.folder: the other pane's folder
  end,
}
```

Users can change or remove the keys in Settings > Keys.

To keep menus short, when two or more commands of a plugin go to the same menu (the same `menu`, and no `submenu` given), Basil puts them in a submenu named after the plugin there: a plugin "Wormhole" with two commands in `menu = "Net"` shows Net > Wormhole > its commands, and one command alone stays in the menu itself. Commands in the context menu are grouped the same way inside its Plugins submenu. `submenu = "Name"` chooses the submenu yourself (also nested, "Name/Inner"); `submenu = false` keeps a command where `menu` says even when others are there.

### Talking to the user

- `basil.announce(text)`: said by VoiceOver (or the system voice).
- `basil.ask(message, default)`: a text field; the text, or nil when cancelled.
- `basil.confirm(message, button)`: true or false.
- `basil.choose(message, { "One", "Two" })`: the number chosen, or nil.
- `basil.pane("active")`, `basil.pane("other")`: the pane as in `ctx.pane` and `ctx.other`.
- `basil.navigate(path)`: the active pane goes to a folder.
- `basil.clipboard()`: the text on the clipboard, or nil (to prefill a field with a link the user copied).
- `print(...)`, `basil.log(...)`: the plugin's log in Settings > Plugins (Show Log).

### Files

- `basil.fs.list(path)`: the items of a folder.
- `basil.fs.stat(path)`: one item, or nil when there is nothing there.
- `basil.fs.read(path, max)`: a file's contents as a string (at most `max` bytes, 16 MB by default).
- `basil.fs.read(path, { offset = 1048576, length = 65536 })`: part of a file (at most 256 MB at once). The answer is shorter only at the end of the file.
- `basil.fs.walk(path)`: the item and everything below it, folders before what they hold, links not followed. Each item also has `relative`, its path from the item's folder: walking `/Users/me/Photos` gives `Photos`, `Photos/a.jpg`, `Photos/2024`, `Photos/2024/b.jpg`.
- `basil.sleep(seconds)`: waits (for retrying, or for polling a server).

### Changing files

These go to Basil's queue like the keys do, with the user's copy settings:

- `basil.copy(items, target)`, `basil.move(items, target)`: `items` is one path or a list, `target` a folder. With a third argument `{ ask = true }`, the controls the target's place adds to the F5 / F6 dialog (its `options`, see Places) are asked for in a sheet first, and nothing is copied when it is cancelled; without it their defaults apply.
- `basil.delete(items, { trash = true })`: asks the user first, like F8; `trash = false` deletes permanently, like Shift+F8.
- `basil.mkdir(path)`, `basil.rename(path, newName)`.

Your own queue items, with progress, a log and Cancel:

```lua
basil.operation{
  title = "Counting words",
  kind = "Word count",          -- optional: its own entry in Settings > Sounds and Speech
  run = function(op)
    for i = 1, 10 do
      op:checkpoint()           -- waits while paused, raises an error once cancelled
      op:progress(i / 10, "step " .. i)
      op:items(i, 10)
    end
    op:log("done")
  end,
}
```

### Columns

```lua
basil.column{
  id = "words", title = "Words", width = 70, align = "right",
  fill = function(folder, items)
    return { ["notes.md"] = "120" }   -- text by item name; nil: the column is not shown here
  end,
}
```

Plugin columns appear in Settings > Views and Columns, where they are added to a view. A pane fills them after each folder loads or changes.

### Providers

A folder tree of the plugin's own, browsed like any folder:

```lua
local place = basil.provider{
  id = "notes", title = "My notes",
  list = function(path)                      -- the items of a folder, nil when there is none
    return { { name = "a.txt", size = 3 }, { name = "Sub", kind = "folder" } }
  end,
  read = function(path) return "abc" end,    -- optional: F3 and F5 then work
  item = function(path) end,                 -- optional: one item (otherwise the parent is listed)
}
basil.command{ id = "open", title = "Open My Notes", run = function() basil.navigate(basil.path(place, "/")) end }
```

`read` is called with the path, an offset and a length, and answers those bytes (fewer only at the end of the file). It may also answer the whole file every time: Basil then keeps it and serves the other ranges from it.

A provider that takes files in, like an upload service, adds these functions:

```lua
basil.provider{
  id = "uploads", title = "My uploads",
  list = function(path) ... end,
  read = function(path, offset, length) ... end,
  options = {                                  -- optional: controls in the F5 / F6 dialog
    { id = "days", title = "Keep for", choices = { { 1, "1 day" }, { 7, "7 days" } }, default = 7,
      help = "The upload is deleted after that." },
    { id = "public", title = "Anyone with the link can download", kind = "toggle", default = false },
  },
  receive = function(target, items, op, options)   -- F5 / F6 into the provider; options.days, options.public
    for _, top in ipairs(items) do
      for _, item in ipairs(basil.fs.walk(top)) do
        if item.kind == "file" then
          op:file(item)                         -- the progress window shows this file
          local offset = 0
          while offset < item.size do
            local data = basil.fs.read(item, { offset = offset, length = 1048576 })
            -- send data
            offset = offset + #data
            op:sent(offset)                     -- bytes of this file sent so far
            op:checkpoint()
          end
        end
      end
    end
  end,
  remove = function(path) end,                 -- F8: a file, or a folder with everything in it
  link = function(path) return "https://..." end,   -- Copy Link
  caveats = { "Uploads are read once; changes made while sending are not seen." },
}
```

- `receive(target, items, op)` gets everything one F5 or F6 copies into the folder `target`, at once, as a queue item: `items` are the selected files and folders, wherever they are (read them with `basil.fs`). `op` has the operation functions (`progress`, `log`, `items`, `checkpoint`) and `op:file(item)` and `op:sent(bytes)`, which drive the progress window's file, total, speed and time left. Raise an error to fail the copy. Questions asked here (or in a `basil.operation`) with `basil.ask`, `basil.confirm` or `basil.choose` show the queue item as waiting for a decision, like Basil's own questions. In secure copy mode Basil compares the items before and after: when one changed while it was sent, the copy fails with its name, and a move keeps its sources. A move deletes the sources after `receive` returns.
- `options` adds controls to the F5 / F6 dialog for copies into the provider, below the target field and under "Choices for <title>:". Each is a pop-up (`choices`: pairs `{ value, title }`, `{ value = , title = }` tables, or plain values that are their own titles) or, with `kind = "toggle"`, a checkbox. `default` is the value chosen at first (the first choice, or off, when left out); `help` is a sentence under the control. Instead of a list, `options` can be a function(target) that returns one, or nil where there are no controls (for example only in the top folder). `receive` gets what was chosen as its fourth argument, by id: a choice's value as written (numbers stay numbers), a checkbox as true or false. Copies started without the dialog (`basil.copy`) get the defaults, unless they pass `{ ask = true }`, which asks for these controls alone in a sheet. When the user types another place than the one the dialog started with, Basil asks for that place's choices in a second sheet. The controls are not remembered; each copy starts at the defaults.
- `remove(path)` deletes a file or a whole folder in one call (F8 and Shift+F8; there is no Trash). Without it, nothing can be deleted.
- `link(path)` answers an address for Files > Copy Link. Items with the same link are copied once.
- `caveats` are sentences the queue log shows as "Not guaranteed: ..." on copies into the provider in secure mode.

Other changes (new folders, renames) are not possible in a plugin's provider yet. Errors raised with `error("Sentence.", 0)` are shown as they are; others get the file and line in front.

### Multi-Rename placeholders

```lua
basil.placeholder{ name = "Upper", title = "Name in capitals", value = function(item, number) return item.name:upper() end }
```

`[=Upper]` in a Multi-Rename mask uses it. The function must answer at once and cannot use functions that wait.

### Previewers

F3 shows a file in Basil's viewer when a previewer claims it, and in Quick Look otherwise. A previewer turns the file's text into HTML:

```lua
basil.previewer{
  id = "shout", title = "Shout",          -- title: the format's name in the viewer's status line
  patterns = "*.shout;*.yell",            -- quick-filter syntax: wildcards, ";" between patterns, exclusions after "|"
  maxSize = 16,                           -- optional, in megabytes (1 to 256, 16 by default); larger files go to Quick Look
  render = function(item, text)
    return "<p>" .. basil.html.escape(text:upper()) .. "</p>"
  end,
}
```

`render(item, text)` gets the item and the file's text (read as UTF-8, or Windows-1252 when it is not UTF-8; files with NUL bytes are binary and go to Quick Look). It answers the page's body as HTML, or nil to show the text as it is. A Lua error shows the text with the error's first line. Basil puts the body in a page of its own with the theme's colours for light and dark mode and styles for headings, lists, tables, code (`pre`, `code`), quotes and `class="note"` / `class="admonition"` boxes. The page runs no scripts and loads nothing from the network; images load only from the file's own folder on this Mac or a mounted share, or from `data:` addresses. Previewers registered first are asked first, so a plugin turned on earlier wins for a pattern two plugins claim.

In the viewer: Show Source (Cmd+U) switches to the text, N and P (or Cmd+Down and Cmd+Up) show the pane's next and previous file a previewer claims, Cmd+F finds in the page, Cmd+Plus, Cmd+Minus and Cmd+0 zoom, Cmd+P prints, Escape, F3 or Cmd+W close it. Write HTML VoiceOver can move through: real headings (`h1` to `h6`), lists, and tables with `th scope="col"` headers.

Helpers for previewers (they run in Swift, so large files render fast):

- `basil.markdown(text)`: Markdown to HTML (GitHub's cmark-gfm: tables, task lists, strikethrough, autolinks, footnotes). Raw HTML in the text is left out. `basil.markdown(text, { hardBreaks = true })` makes every line break a `<br>`.
- `basil.html.escape(text)`: `&`, `<`, `>`, `"` and `'` as entities, for text put into HTML.
- `basil.html.table(rows, { header = true, caption = "..." })`: an HTML table from a list of rows (lists of strings, escaped by Basil); with `header` (the default) the first row is the column headers.
- `basil.csv.parse(text, { separator = ",", limit = 10000 })`: the rows of CSV text (quoted fields may hold separators, quotes and line breaks), and true as a second answer when it stopped at `limit` rows. Without `separator`, the one used most in the first line is taken: comma, semicolon, tab or bar.
- `basil.json.format(text)`: JSON indented by two spaces, keys in their own order; an error when it is not JSON.
- `basil.xml.format(text)`: XML indented; an error when it is not XML. External entities are never loaded.

### Keeping data

- `basil.store.get(key)`, `basil.store.set(key, value)`: values that last between launches (numbers, strings, booleans and tables of them), kept as JSON in `~/Library/Application Support/Basil/Plugin Data/<plugin id>.json`. `nil` removes a key.
- `basil.secrets.get(name)`, `basil.secrets.set(name, text)`: text kept in the Keychain, for passwords, tokens and keys. `nil` removes it.

### Bytes, ciphers and encodings

Lua strings hold any bytes. These run in Swift, so they are fast on large data:

- `basil.hash(algorithm, data)`: `"md5"`, `"sha1"`, `"sha256"`, `"sha384"` or `"sha512"`, as lowercase hex; `basil.hash(algorithm, data, { binary = true })` gives the raw bytes.
- `basil.hmac(algorithm, key, data)`, the same way.
- `basil.base64.encode(data)`, `basil.base64.encode(data, { url = true })` (URL-safe, without `=`; `padding = true` keeps them), `basil.base64.decode(text)` (either alphabet, with or without `=`).
- `basil.hex.encode(data)`, `basil.hex.decode(text)`.
- `basil.json.encode(value)`, `basil.json.decode(text)`. A table with only the keys 1 to n is an array, other tables are objects, an empty table is `{}`. JSON `null` reads as nil.
- `basil.crypto.random(count)`: random bytes from the system.
- `basil.crypto.hkdf{ key =, salt =, info =, length = 32, hash = "sha256" }`: HKDF (RFC 5869).
- `basil.crypto.encrypt{ cipher = "aes-gcm", key =, nonce =, data =, aad = }`: AES-GCM with a 16, 24 or 32-byte key and a nonce of 12 bytes or more; the answer is the ciphertext followed by the 16-byte tag. `basil.crypto.decrypt{ ... }` takes the same fields and raises an error when the key is wrong or the data was changed.
- `basil.crypto.ece`: Encrypted Content-Encoding (RFC 8188, `aes128gcm`), the record format of Web Push and of several file sharing services. `header{ salt =, recordSize = 4096 }` gives the 21-byte header. `encrypt{ key =, salt =, recordSize =, record = 0, data =, final = false }` encrypts records `record`, `record + 1`, and so on: `data` is a multiple of `recordSize - 17` bytes, except with `final = true`, where the last record may be shorter and gets the end mark. `decrypt{ ... }` takes whole records the same way (the last one may be shorter with `final = true`), so any range of records can be decrypted on its own.

### Shell and network (with permission)

- `basil.shell(command, { cwd = path, input = text })`: runs `/bin/sh -c command`; answers `{ status = 0, output = "..." }` (standard output and errors together). `cwd` must be on this Mac or a mounted share.
- `basil.http{ url = "https://...", method = "POST", headers = { ... }, body = "...", timeout = 60 }`: answers `{ status = 200, headers = { ... }, body = "..." }` (header names in lowercase). Bodies may be any bytes. A plugin's requests share one connection pool, so calls to the same server reuse their connection.

### Modules

`require("util")` loads `util.lua` from the plugin's folder, `require("lib.text")` loads `lib/text.lua`. `basil.plugin` has the plugin's `id`, `name`, `version` and `folder`.

## Plugins Basil comes with

- **Wormhole** (`wormhole`, network permission): a place for wormhole.app, in Net > Wormhole. Its top folder lists your Wormhole rooms, with an Expires column. Copying files or folders into it (F5) sends them as one new end-to-end encrypted room; the F5 dialog has "Link works for" (24 hours at first) and "Downloads allowed" (100 at first). Copy Link on a room gives its link. Send with Wormhole... (in the context menu's Plugins submenu and in Net > Wormhole) sends the selected items, or the cursor item, the same way without going to Wormhole first: it asks the same two choices, then queues the copy. Its other commands are in Net > Wormhole: Wormhole Rooms opens the place, and Open Wormhole Link... (filled in when a Wormhole link is on the clipboard; a pasted link works too) adds a room someone shared and opens it, whatever the panes showed; nothing is downloaded until you copy out of it (F5), with Basil's usual questions about names that already exist. F8 deletes a room you sent, and only removes one opened from a link from your list. Wormhole counts reading a room's files as one of its downloads and deletes the room when none are left: Basil uses one download per room (it keeps the access, also across restarts) and asks before reading a room you sent that has only one left. Rooms up to 5.5 GB are sent (Wormhole keeps larger ones only peer to peer, while the sender's browser page is open). Wormhole has no public API: the plugin uses the requests of their website, which may change. It is a good example of `options`, grouped menu items, `receive`, ranged `read`, `remove`, `link`, `basil.store`, `basil.secrets` and `basil.crypto`.

- **Document Previews** (`previews`, no permissions, on until you turn it off): F3 on Markdown (`.md`, `.markdown`, ...), Textile (`.textile`), reStructuredText (`.rst`, `.rest`), AsciiDoc (`.adoc`, `.asciidoc`) and Org (`.org`) documents shows them rendered, CSV (`.csv`, separator found by itself) and TSV (`.tsv`, `.tab`) files as tables (the first 5,000 rows), and JSON and XML files (`.json`, `.xml`, `.plist`, ...) indented. Markdown, tables, JSON and XML are done by Basil's helpers; Textile, reStructuredText, AsciiDoc and Org are converted by the plugin's own Lua modules, which cover what documents use most (headings, paragraphs, lists, tables, code blocks, quotes, admonitions, links, images and inline marks), not every feature of each format. It is a good example of `basil.previewer` and of a plugin split into modules loaded when first needed.

## Examples

The `Examples` folder next to this guide in the Plugins folder (`Plugins/Examples` in Basil's repository) has a template (Hello World), a column (Word Count) and a command that uses the shell permission (Open on GitHub). Copy an example's folder up into the Plugins folder itself, give it your own id, and turn it on in Settings > Plugins.
