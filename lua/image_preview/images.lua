-- Keeps track of what has been sent to the terminal. One entry per
-- (PNG file, cols, rows): it has an id, a highlight group whose foreground
-- colour is that id, and the placeholder text that draws it.
local kitty = require("image_preview.kitty")
local term = require("image_preview.term")
local util = require("image_preview.util")

local M = {}

---@class image_preview.Placement
---@field id integer
---@field hl string       highlight group to put on the placeholder text
---@field cols integer
---@field rows integer
---@field lines string[]  placeholder text, one string per row
---@field path string
---@field key string      identity: file and size in cells
---@field big boolean
---@field anim { paths: string[], delays: integer[] }|nil  an animation: every frame, and how long each is shown
---@field refs integer|nil  for an animation: how many players use it

local next_id
local free_ids = {} ---@type integer[]  ids of images that were dropped, to be used again

-- An id is also the name of a highlight group, and Neovim cannot delete
-- highlight groups. Using ids again keeps their number at "most images in
-- the terminal at one time" instead of "every image ever shown".
local function new_id()
  if #free_ids > 0 then
    return table.remove(free_ids)
  end
  if not next_id then
    -- ids share one namespace per terminal window; start somewhere random so
    -- two Neovims (say, in two tmux panes) do not step on each other
    math.randomseed(os.time() + util.uv.os_getpid())
    next_id = math.random(0x010000, 0xEFFFFF)
  end
  next_id = next_id + 1
  if next_id > 0xFFFFFF then
    next_id = 0x010000
  end
  return next_id
end

local function set_hl(p)
  vim.api.nvim_set_hl(0, p.hl, { fg = p.id, ctermfg = p.id % 256 })
end

local by_key = {} ---@type table<string, image_preview.Placement>

local function write(seqs)
  local tmux = term.in_tmux()
  -- one write per escape sequence, so that each arrives in one piece
  for _, s in ipairs(seqs) do
    term.write(tmux and kitty.wrap_tmux(s) or s)
  end
end

--- The further frames of an animation, then the order to play. Frames can
--- add up to megabytes when their bytes are sent (over SSH), so this is
--- done a few milliseconds at a time.
local function send_frames(p, from)
  local file = term.transfer() == "file"
  local uv = util.uv
  local start = uv.hrtime()
  local a = p.anim
  local i = from
  while i <= #a.paths do
    if file then
      write(kitty.frame_file(p.id, a.paths[i], a.delays[i]))
    else
      local data = util.read_file(a.paths[i])
      if data then
        write(kitty.frame_data(p.id, data, a.delays[i]))
      end
    end
    i = i + 1
    if i <= #a.paths and (uv.hrtime() - start) / 1e6 > 8 then
      local sent = p.sent
      vim.defer_fn(function()
        -- still the same image, and not sent afresh meanwhile?
        if by_key[p.key] == p and p.sent == sent then
          send_frames(p, i)
        end
      end, 1)
      return
    end
  end
  write(kitty.animate(p.id, a.delays[1]))
  local done = p.on_sent
  p.on_sent = nil
  if done then
    vim.schedule(done)
  end
end

local function send(p)
  local seqs
  if term.transfer() == "file" then
    seqs = kitty.transmit_file(p.id, p.path, p.cols, p.rows)
  else
    local data = util.read_file(p.path)
    if not data then
      return
    end
    seqs = kitty.transmit_data(p.id, data, p.cols, p.rows)
  end
  write(seqs)
  if p.anim then
    p.sent = (p.sent or 0) + 1
    send_frames(p, 2)
  end
end

local function drop(p)
  by_key[p.key] = nil
  if p.on_sent then
    -- an animation dropped while its frames were still being sent
    vim.schedule(p.on_sent)
    p.on_sent = nil
  end
  free_ids[#free_ids + 1] = p.id
  local s = kitty.delete(p.id)
  term.write(term.in_tmux() and kitty.wrap_tmux(s) or s)
end

local recent_big = {} ---@type string[] keys of large images, oldest first
local MAX_BIG = 8

-- Thumbnails are small, but a project can have thousands. The terminal keeps
-- every image it was sent until told otherwise, so beyond this number the
-- ones used longest ago are dropped. One that is needed again later is sent
-- again from the disk cache. Views say which images they are showing right
-- now (add_holder); those are never dropped.
M.max_small = 256
local small = 0
local clock, frame, frame_pending = 0, 0, false
local holders = {} ---@type (fun(): table<string, boolean>)[]

--- Register a function that returns the keys (placement.key) of the images
--- a view has on screen.
function M.add_holder(fn)
  holders[#holders + 1] = fn
end

local function touch(p)
  clock = clock + 1
  p.used, p.frame = clock, frame
  if not frame_pending then
    -- everything acquired before Neovim next comes up for air belongs to
    -- one redraw, and is not dropped to make room for its own neighbours
    frame_pending = true
    vim.schedule(function()
      frame, frame_pending = frame + 1, false
    end)
  end
end

local function evict_small()
  local held = {}
  for _, fn in ipairs(holders) do
    local ok, set = pcall(fn)
    if ok and type(set) == "table" then
      for key in pairs(set) do
        held[key] = true
      end
    end
  end
  local old = {}
  for key, p in pairs(by_key) do
    if not p.big and not p.anim and not held[key] and p.frame ~= frame then
      old[#old + 1] = p
    end
  end
  table.sort(old, function(a, b)
    return a.used < b.used
  end)
  local target = math.floor(M.max_small * 0.75)
  for _, p in ipairs(old) do
    if small <= target then
      break
    end
    drop(p)
    small = small - 1
  end
end

--- Large images take megabytes of the terminal's image memory each, and only
--- one is on screen at a time: keep the last few, drop the rest.
local function remember_big(key)
  for i, k in ipairs(recent_big) do
    if k == key then
      table.remove(recent_big, i)
      break
    end
  end
  recent_big[#recent_big + 1] = key
  while #recent_big > MAX_BIG do
    local old = by_key[table.remove(recent_big, 1)]
    if old then
      drop(old)
    end
  end
end

--- Make sure the terminal has this PNG at this size, and say how to draw it.
---@param path string
---@param cols integer
---@param rows integer
---@param big boolean|nil  a large image that need not be kept for long
---@return image_preview.Placement
function M.acquire(path, cols, rows, big)
  cols = math.max(1, math.min(cols, kitty.max_cells))
  rows = math.max(1, math.min(rows, kitty.max_cells))
  local key = ("%s|%dx%d"):format(path, cols, rows)
  if big then
    remember_big(key)
  end
  local p = by_key[key]
  if p then
    touch(p)
    return p
  end
  if not vim.o.termguicolors then
    util.warn_once("'termguicolors' is off, images cannot be drawn (the image id travels in a 24-bit colour)")
  end
  local id = new_id()
  p = {
    id = id,
    hl = "ImagePreviewId" .. id,
    cols = cols,
    rows = rows,
    lines = kitty.placeholder_rows(cols, rows),
    path = path,
    key = key,
    big = big == true,
  }
  by_key[key] = p
  touch(p)
  set_hl(p)
  send(p)
  if not p.big then
    small = small + 1
    if small > M.max_small then
      evict_small()
    end
  end
  return p
end

--- An animation: the terminal gets every frame and plays them in a loop
--- from then on. It is drawn like any other image, through the highlight
--- group and the placeholder text of what is returned. It stays in the
--- terminal until release() is called as often as this was.
---@param paths string[]   PNG files, each a whole frame
---@param delays integer[] milliseconds each frame is shown
---@param cols integer
---@param rows integer
---@param on_sent fun()|nil  called once everything was written to the terminal
---@return image_preview.Placement
function M.acquire_animation(paths, delays, cols, rows, on_sent)
  cols = math.max(1, math.min(cols, kitty.max_cells))
  rows = math.max(1, math.min(rows, kitty.max_cells))
  local key = ("anim|%s|%d|%dx%d"):format(paths[1], #paths, cols, rows)
  local p = by_key[key]
  if p then
    p.refs = p.refs + 1
    if on_sent then
      vim.schedule(on_sent)
    end
    return p
  end
  local id = new_id()
  p = {
    id = id,
    hl = "ImagePreviewId" .. id,
    cols = cols,
    rows = rows,
    lines = kitty.placeholder_rows(cols, rows),
    path = paths[1],
    key = key,
    big = false,
    anim = { paths = paths, delays = delays },
    refs = 1,
    on_sent = on_sent,
  }
  by_key[key] = p
  set_hl(p)
  send(p)
  return p
end

--- Done with an animation: the terminal forgets all its frames.
---@param p image_preview.Placement
function M.release(p)
  if by_key[p.key] ~= p then
    return
  end
  p.refs = p.refs - 1
  if p.refs <= 0 then
    drop(p)
  end
end

--- Send everything again: after a colour scheme change wiped the highlight
--- groups, or after the terminal lost its images (resume, tmux re-attach).
---@param resend boolean|nil also transmit the image data again
function M.refresh(resend)
  for _, p in pairs(by_key) do
    set_hl(p)
    if resend then
      send(p)
    end
  end
end

--- Drop all images from the terminal.
function M.clear()
  local out = {}
  local tmux = term.in_tmux()
  for _, p in pairs(by_key) do
    local s = kitty.delete(p.id)
    out[#out + 1] = tmux and kitty.wrap_tmux(s) or s
  end
  for _, p in pairs(by_key) do
    free_ids[#free_ids + 1] = p.id
  end
  by_key = {}
  recent_big = {}
  small = 0
  for _, s in ipairs(out) do
    term.write(s)
  end
end

function M.count()
  return vim.tbl_count(by_key)
end

function M._reset(start)
  by_key = {}
  recent_big = {}
  free_ids = {}
  small = 0
  next_id = start
end

return M
