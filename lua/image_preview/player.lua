-- Plays an animation in place of its still thumbnail. A view asks for it
-- when the image should move (the cursor is on its line, or it is the large
-- preview) and gets a handle. Once the frames are made and sent, the handle
-- carries the highlight group to draw the placeholder cells with, and the
-- terminal changes the frames by itself.
local config = require("image_preview.config")
local fetch = require("image_preview.fetch")
local images = require("image_preview.images")
local loader = require("image_preview.loader")
local term = require("image_preview.term")

local M = {}

---@class image_preview.Playing
---@field hl string|nil    set once the animation is in the terminal: draw with this instead of the still's group
---@field key string
---@field stopped boolean|nil
---@field placement image_preview.Placement|nil

local failed = {} ---@type table<string, string>  what could not be played, and why; not tried again
local live = {} ---@type table<image_preview.Playing, boolean>

--- Is this image an animation that can be played here?
---@param image image_preview.Image|nil
function M.playable(image)
  return image ~= nil and image.anim ~= nil and config.options.animation.enabled ~= false and term.enabled()
end

-- When the terminal cannot read our files (over SSH, in Rex), every frame's
-- bytes travel through the terminal connection. More than this for one
-- animation and every second frame is left out, until it fits.
M.max_direct_bytes = 6 * 1024 * 1024

function M._fit_direct(paths, delays)
  local uv = vim.uv or vim.loop
  local sizes = {}
  for i, path in ipairs(paths) do
    local st = uv.fs_stat(path)
    sizes[i] = st and st.size or 0
  end
  while #paths > 2 do
    local total = 0
    for _, n in ipairs(sizes) do
      total = total + n
    end
    if total <= M.max_direct_bytes then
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

--- Start playing. `on_ready` is called when there is something new to draw.
---@param image image_preview.Image
---@param kind "thumb"|"preview"  which size to make the frames for
---@param cols integer  cells the still takes; the animation takes the same
---@param rows integer
---@param on_ready fun()
---@return image_preview.Playing|nil
function M.play(image, kind, cols, rows, on_ready)
  if not M.playable(image) then
    return nil
  end
  local key = ("%s|%s|%dx%d"):format(image.orig.path, kind, cols, rows)
  if failed[key] then
    return nil
  end
  local h = { key = key }
  live[h] = true
  local w, ph = loader.px_box(kind)
  fetch.frames(image, w, ph, function(err, frames)
    if h.stopped then
      return
    end
    if err then
      failed[key] = err
      live[h] = nil
      h.stopped = true
      return
    end
    local paths, delays = frames.paths, frames.delays
    if term.transfer() ~= "file" then
      paths, delays = M._fit_direct(paths, delays)
    end
    h.placement = images.acquire_animation(paths, delays, cols, rows)
    h.hl = h.placement.hl
    vim.schedule(function()
      if not h.stopped then
        pcall(on_ready)
      end
    end)
  end)
  return h
end

--- Stop playing and let the terminal forget the frames.
---@param h image_preview.Playing|nil
function M.stop(h)
  if not h or h.stopped then
    return
  end
  h.stopped = true
  live[h] = nil
  if h.placement then
    images.release(h.placement)
    h.placement, h.hl = nil, nil
  end
end

--- Why an image does not play, if playing it failed.
function M.error(image, kind, cols, rows)
  return failed[("%s|%s|%dx%d"):format(image.orig.path, kind, cols, rows)]
end

--- Everything stops (the terminal's images were cleared, or the cache was).
function M.reset()
  for h in pairs(live) do
    h.stopped = true
    if h.placement then
      images.release(h.placement)
    end
    h.placement, h.hl = nil, nil
  end
  live = {}
  failed = {}
end

function M._count()
  return vim.tbl_count(live)
end

return M
