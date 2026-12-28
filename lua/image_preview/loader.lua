-- The state of every image the views asked for, and one place to hear about
-- changes. Views call get() for what should be loaded and peek() for what
-- happens to be there already.
local config = require("image_preview.config")
local fetch = require("image_preview.fetch")
local images = require("image_preview.images")
local kitty = require("image_preview.kitty")
local term = require("image_preview.term")

local M = {}
local px_box

---@class image_preview.Entry
---@field status "loading"|"ready"|"error"|"missing"   missing: a uuid that turned out not to be an image
---@field image image_preview.Image|nil
---@field err string|nil
---@field file string|nil   a local file: its path
---@field stamp string|nil  and what it looked like when this entry was made (fetch.stamp)

local entries = {} ---@type table<string, image_preview.Entry>
local listeners = {} ---@type table<integer, fun(key: string, kind: string)>
local listener_id = 0

--- Pixel box an image of this kind is converted to. Thumbnails share one
--- box, whatever view shows them. `size` asks for room of its own, in cells
--- (a resolver's rows and max_cols): where that is more than the shared box
--- holds, the box grows, so that a thumbnail shown large is not a small one
--- blown up.
---@param kind "thumb"|"preview"
---@param size { cols: integer|nil, rows: integer|nil }|nil
---@return integer width, integer height, boolean own  own: not the shared box
function M.px_box(kind, size)
  local cw, ch = term.cell_size()
  if kind == "preview" then
    local max = config.options.preview_max_px
    return max[1], max[2], false
  end
  local o = config.options
  local cols = math.max(o.inline.max_cols, o.tree.thumb_cols)
  local rows = math.max(o.inline.rows, o.tree.thumb_rows)
  -- round up to a multiple of 16 so a slightly different font size reuses the cache
  local w = math.ceil(cols * cw / 16) * 16
  local h = math.ceil(rows * ch / 16) * 16
  if size then
    local sw = math.ceil((size.cols or cols) * cw / 16) * 16
    local sh = math.ceil((size.rows or rows) * ch / 16) * 16
    if sw > w or sh > h then
      return math.max(w, sw), math.max(h, sh), true
    end
  end
  return w, h, false
end

px_box = M.px_box

--- An image is named either by a URL or by a match from scan.lua (which may
--- carry several candidate URLs).
---@param x string|image_preview.Match
---@return string key, string[] candidates, boolean optional
local function source(x)
  if type(x) == "string" then
    return x, { x }, false
  end
  return x.key or x.url, x.candidates or { x.url }, x.optional == true
end

--- The name of an entry. An image in a box of its own is another entry than
--- the same image in the shared box: it is another, larger PNG.
local function key(id, kind, size)
  local w, h, own = px_box(kind, size)
  if own then
    return ("%s@%dx%d|%s"):format(kind, w, h, id)
  end
  return kind .. "|" .. id
end

--- The entry of an image, unless it is of a local file that has changed
--- since (or has appeared, or is gone): that one is forgotten, so that the
--- file is read again.
local function current(k)
  local e = entries[k]
  if e and e.file and fetch.stamp(e.file) ~= e.stamp then
    entries[k] = nil
    return nil
  end
  return e
end

local function notify(url, kind)
  for _, fn in pairs(listeners) do
    local ok, err = pcall(fn, url, kind)
    if not ok then
      vim.schedule(function()
        vim.notify("image_preview: " .. tostring(err), vim.log.levels.ERROR)
      end)
    end
  end
end

--- State of an image; starts loading it when nobody asked before.
---@param x string|image_preview.Match
---@param kind "thumb"|"preview"
---@param size { cols: integer|nil, rows: integer|nil }|nil  cells it will be shown in, when not the usual ones
---@return image_preview.Entry
function M.get(x, kind, size)
  local id, candidates, optional = source(x)
  local k = key(id, kind, size)
  local e = current(k)
  if e then
    return e
  end
  e = { status = "loading" }
  if #candidates == 1 and fetch.is_local(candidates[1]) then
    e.file, e.stamp = candidates[1], fetch.stamp(candidates[1])
  end
  entries[k] = e
  local w, h = px_box(kind, size)
  fetch.get_any(candidates, w, h, function(err, image, miss)
    if entries[k] ~= e then
      return -- reset() happened meanwhile
    end
    if not err then
      e.status, e.image = "ready", image
    elseif miss and optional then
      e.status = "missing"
    else
      e.status, e.err = "error", err
    end
    vim.schedule(function()
      notify(id, kind)
    end)
  end)
  return e
end

--- State of an image if it was asked for before, else nil. Never loads.
---@param x string|image_preview.Match
---@return image_preview.Entry|nil
function M.peek(x, kind, size)
  return current(key((source(x)), kind, size))
end

--- Should a view make room for this image before it is loaded? Yes for a
--- URL written in the code. For a uuid only once it is known to be an image.
---@param x string|image_preview.Match
function M.expected(x)
  local _, candidates, optional = source(x)
  if not optional then
    return true
  end
  return fetch.known(candidates)
end

--- How many cells an image takes when fitted into a box of cells.
---@param image image_preview.Image
---@param max_cols integer
---@param max_rows integer
---@return integer cols, integer rows
function M.fit(image, max_cols, max_rows)
  local cw, ch = term.cell_size()
  max_cols = math.max(1, math.min(max_cols, kitty.max_cells))
  max_rows = math.max(1, math.min(max_rows, kitty.max_cells))
  local scale = math.min(max_cols * cw / image.width, max_rows * ch / image.height)
  local cols = math.ceil(image.width * scale / cw - 0.01)
  local rows = math.ceil(image.height * scale / ch - 0.01)
  return math.max(1, math.min(cols, max_cols)), math.max(1, math.min(rows, max_rows))
end

--- What to draw for a loaded image inside a box of cells.
---@param big boolean|nil  see images.acquire
---@return image_preview.Placement
function M.place(image, max_cols, max_rows, big)
  local cols, rows = M.fit(image, max_cols, max_rows)
  return images.acquire(image.path, cols, rows, big)
end

--- Tell the world that an image is there, once per place it appears in:
--- the User autocommand ImagePreviewLoaded, for code outside this plugin
--- that wants to look at the file (a linter for images, say). `fired`
--- remembers what was announced; `id` names the place.
---@param fired table<string, boolean>
---@param id string
---@param image image_preview.Image
---@param where { buf: integer|nil, file: string|nil, lnum: integer }
function M.announce(fired, id, image, where)
  if fired[id] then
    return
  end
  fired[id] = true
  local data = {
    path = image.orig and image.orig.path or image.path, -- the file as downloaded, not the PNG made for the terminal
    url = image.url,
    format = image.orig and image.orig.format,
    frames = image.anim and image.anim.frames or nil, -- only for an animation
    buf = where.buf,
    file = where.file,
    lnum = where.lnum,
  }
  -- later, and guarded: a listener must not be able to disturb the drawing
  vim.schedule(function()
    pcall(vim.api.nvim_exec_autocmds, "User", { pattern = "ImagePreviewLoaded", modeline = false, data = data })
  end)
end

---@param fn fun(key: string, kind: string)
---@return integer handle
function M.listen(fn)
  listener_id = listener_id + 1
  listeners[listener_id] = fn
  return listener_id
end

function M.unlisten(handle)
  listeners[handle] = nil
end

--- Forget what failed or was not found, so it is tried again.
function M.retry_errors()
  for k, e in pairs(entries) do
    if e.status == "error" or e.status == "missing" then
      entries[k] = nil
    end
  end
end

--- Forget everything (the files on disk stay).
function M.reset()
  entries = {}
end

function M.describe(image)
  local o = image.orig
  local parts = {}
  if o.width and o.height then
    parts[#parts + 1] = ("%d×%d"):format(o.width, o.height)
  end
  local a = image.anim
  parts[#parts + 1] = (a and a.format or o.format):upper()
  if a then
    parts[#parts + 1] = ("%d frames"):format(a.frames)
  end
  parts[#parts + 1] = require("image_preview.util").human_size(o.bytes)
  return table.concat(parts, " · ")
end

return M
