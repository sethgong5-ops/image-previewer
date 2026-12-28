-- Plays animations. Every animated image that is on screen moves: a view
-- asks for each one while it draws (want), and says which ones it has on
-- screen (add_holder). The first time an animation is wanted its frames are
-- made and sent to the terminal; from then on want() answers with the
-- highlight group to draw the placeholder cells with, and the terminal
-- changes the frames by itself.
--
-- Two things keep this in bounds when there are many:
--   * all animations in the terminal together stay under a limit
--     (animation.total_bytes); to make room, the ones that have been off
--     screen longest go first, and one that still finds no room keeps
--     showing its first frame;
--   * an animation that has been off screen for a while is dropped anyway.
--     One that comes back sooner is still there and need not be sent again.
local config = require("image_preview.config")
local fetch = require("image_preview.fetch")
local images = require("image_preview.images")
local imginfo = require("image_preview.imginfo")
local loader = require("image_preview.loader")
local term = require("image_preview.term")

local M = {}

local uv = vim.uv or vim.loop

---@class image_preview.Animation
---@field key string
---@field status "waiting"|"framing"|"queued"|"playing"|"full"|"failed"
---@field placement image_preview.Placement|nil
---@field bytes integer        its pixels in the terminal, all frames together
---@field used integer         when it was last wanted (a counter, not a time)
---@field seen number          when it was last wanted, in milliseconds
---@field notify table<function, boolean>
---@field err string|nil

local entries = {} ---@type table<string, image_preview.Animation>
local holders = {} ---@type (fun(): table<string, boolean>)[]
local queue = {} ---@type image_preview.Animation[]  made, waiting to be sent
local sending = false
local total = 0
local clock = 0
local sweeper

-- An image has to stay on screen this long before any work is done for it:
-- what only passes by while scrolling costs nothing.
M.dwell_ms = 120
-- An animation off screen this long is taken out of the terminal.
M.idle_ms = 20000
-- When the terminal cannot read our files (over SSH, in Rex), every frame's
-- bytes travel through the terminal connection. More than this for one
-- animation and every second frame is left out, until it fits.
M.max_direct_bytes = 6 * 1024 * 1024

function M._fit_direct(paths, delays)
  local sizes = {}
  for i, path in ipairs(paths) do
    local st = uv.fs_stat(path)
    sizes[i] = st and st.size or 0
  end
  while #paths > 2 do
    local sum = 0
    for _, n in ipairs(sizes) do
      sum = sum + n
    end
    if sum <= M.max_direct_bytes then
      break
    end
    local p2, d2, s2 = {}, {}, {}
    for i = 1, #paths, 2 do
      p2[#p2 + 1] = paths[i]
      d2[#d2 + 1] = delays[i] + (delays[i + 1] or 0)
      s2[#s2 + 1] = sizes[i]
    end
    paths, delays, sizes = p2, d2, s2
  end
  return paths, delays
end

--- Register a function that returns the keys (see key()) of the animations
--- a view has on screen right now.
function M.add_holder(fn)
  holders[#holders + 1] = fn
end

local function on_screen()
  local held = {}
  for _, fn in ipairs(holders) do
    local ok, set = pcall(fn)
    if ok and type(set) == "table" then
      for key in pairs(set) do
        held[key] = true
      end
    end
  end
  return held
end

--- Is this image an animation that can be played here?
---@param image image_preview.Image|nil
function M.playable(image)
  return image ~= nil and image.anim ~= nil and config.options.animation.enabled ~= false and term.enabled()
end

--- The name of one animation at one size.
---@param kind "thumb"|"preview"
function M.key(image, kind, cols, rows)
  return ("%s|%s|%s|%dx%d"):format(image.orig.path, image.orig.stamp or "", kind, cols, rows)
end

local function tell(e)
  for fn in pairs(e.notify) do
    vim.schedule(function()
      pcall(fn)
    end)
  end
end

local function forget(e)
  if entries[e.key] == e then
    entries[e.key] = nil
  end
  if e.placement then
    images.release(e.placement)
    e.placement = nil
    total = total - e.bytes
  end
end

--- Take animations that are not on screen out of the terminal, longest
--- unseen first, until `need` more bytes fit. False when they do not.
local function make_room(need, held)
  local limit = config.options.animation.total_bytes
  if total + need <= limit then
    return true
  end
  local idle = {}
  for _, e in pairs(entries) do
    if e.placement and not held[e.key] then
      idle[#idle + 1] = e
    end
  end
  table.sort(idle, function(a, b)
    return a.used < b.used
  end)
  for _, e in ipairs(idle) do
    if total + need <= limit then
      break
    end
    forget(e)
  end
  return total + need <= limit
end

local function start_sweeper()
  if sweeper then
    return
  end
  sweeper = uv.new_timer()
  sweeper:start(5000, 5000, vim.schedule_wrap(function()
    M._sweep()
  end))
  if sweeper.unref then
    sweeper:unref()
  end
end

--- Drop what has been off screen too long.
function M._sweep(now)
  now = now or uv.now()
  local held = on_screen()
  local any, freed = false, false
  for _, e in pairs(entries) do
    if held[e.key] then
      e.seen = now
    elseif (e.placement or e.status == "full") and now - e.seen >= M.idle_ms then
      freed = freed or e.placement ~= nil
      forget(e)
    end
    any = true
  end
  if freed then
    -- there is room again: the ones that found none may try once more
    for key, e in pairs(entries) do
      if e.status == "full" then
        entries[key] = nil
        tell(e)
      end
    end
  end
  if not any and sweeper then
    sweeper:stop()
    sweeper:close()
    sweeper = nil
  end
end

-- Animations go to the terminal one after the other: their frames can be
-- megabytes when the bytes themselves are sent, and several at once would
-- hold up everything else that is written to the terminal.
local function send_next()
  if sending then
    return
  end
  local e = table.remove(queue, 1)
  if not e then
    return
  end
  if entries[e.key] ~= e then
    return send_next()
  end
  local held = on_screen()
  if not held[e.key] then
    -- left the screen while its frames were made: they are on disk for next time
    entries[e.key] = nil
    return send_next()
  end
  if not make_room(e.bytes, held) then
    e.status = "full"
    tell(e)
    return send_next()
  end
  sending = true
  e.status = "playing"
  total = total + e.bytes
  e.placement = images.acquire_animation(e.paths, e.delays, e.cols, e.rows, function()
    sending = false
    send_next()
  end)
  e.paths, e.delays = nil, nil
  start_sweeper()
  tell(e)
end

local function make_frames(e, image, kind)
  e.status = "framing"
  -- an image shown larger than thumbnails usually are gets larger frames
  local w, h = loader.px_box(kind, { cols = e.cols, rows = e.rows })
  local o = config.options.animation
  local max_frames = kind == "thumb" and math.min(o.max_frames, o.thumb_frames) or o.max_frames
  fetch.frames(image, w, h, function(err, frames)
    if entries[e.key] ~= e then
      return
    end
    if err then
      e.status, e.err = "failed", err
      return tell(e)
    end
    local paths, delays = frames.paths, frames.delays
    if term.transfer() ~= "file" then
      paths, delays = M._fit_direct(paths, delays)
    end
    local info = imginfo.read(paths[1]) or {}
    e.bytes = #paths * (info.width or w) * (info.height or h) * 4
    e.paths, e.delays = paths, delays
    e.status = "queued"
    queue[#queue + 1] = e
    send_next()
  end, max_frames)
end

--- A view is drawing this animated image and would like it to move.
--- Returns the highlight group to draw it with once it plays; until then
--- nil, and the view draws the still. `on_change` is called when asking
--- again would give another answer; pass the same function every time (it
--- is remembered per animation).
---@param image image_preview.Image
---@param kind "thumb"|"preview"  which size to make the frames for
---@param cols integer  cells the still takes; the animation takes the same
---@param rows integer
---@param on_change fun()
---@return string|nil hl, string|nil status
function M.want(image, kind, cols, rows, on_change)
  if not M.playable(image) then
    return nil, nil
  end
  local key = M.key(image, kind, cols, rows)
  local e = entries[key]
  clock = clock + 1
  if e then
    e.used, e.seen = clock, uv.now()
    e.notify[on_change] = true
    return e.placement and e.placement.hl or nil, e.status
  end
  e = { key = key, status = "waiting", bytes = 0, used = clock, seen = uv.now(), notify = { [on_change] = true }, cols = cols, rows = rows }
  entries[key] = e
  vim.defer_fn(function()
    if entries[key] ~= e then
      return
    end
    if not on_screen()[key] then
      entries[key] = nil -- it only passed by
      return
    end
    make_frames(e, image, kind)
  end, M.dwell_ms)
  return nil, e.status
end

--- Why an animation does not play, if making its frames failed.
function M.error(key)
  local e = entries[key]
  return e and e.err or nil
end

--- Try again what could not be played.
function M.retry_errors()
  for key, e in pairs(entries) do
    if e.status == "failed" or e.status == "full" then
      entries[key] = nil
    end
  end
end

--- Everything stops (the terminal's images were cleared, or the cache was).
function M.reset()
  for _, e in pairs(entries) do
    if e.placement then
      images.release(e.placement)
    end
  end
  entries, queue, sending, total = {}, {}, false, 0
end

--- How many animations are in the terminal, and how many bytes of pixels
--- they are together.
function M.stats()
  local n = 0
  for _, e in pairs(entries) do
    if e.placement then
      n = n + 1
    end
  end
  return { playing = n, bytes = total, known = vim.tbl_count(entries) }
end

function M._count()
  return M.stats().playing
end

return M
