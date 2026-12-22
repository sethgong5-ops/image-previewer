-- The kitty graphics protocol, Unicode placeholder flavour.
--
-- An image is sent to the terminal once, under a numeric id, together with a
-- "virtual placement" of cols x rows cells. After that it is drawn wherever
-- the text contains U+10EEEE cells whose foreground colour is that id. Each
-- cell carries two combining characters that say which row and column of the
-- image it shows. Because the cells are plain text, Neovim scrolls, splits and
-- redraws them like any other text and the picture follows.
--
-- Reference: "Unicode placeholders" in kitty's graphics protocol documentation.
local util = require("image_preview.util")
local diacritics = require("image_preview.diacritics")

local M = {}

local ESC = "\27"
local PLACEHOLDER = util.utf8(0x10EEEE)
local CHUNK = 4096

M.max_cells = #diacritics -- 297 rows or columns at most

local dia = {}
for i, cp in ipairs(diacritics) do
  dia[i] = util.utf8(cp)
end

local row_cache = {}

--- The text that shows an image of `cols` x `rows` cells: one string per row.
---@param cols integer
---@param rows integer
---@return string[]
function M.placeholder_rows(cols, rows)
  cols = math.min(cols, M.max_cells)
  rows = math.min(rows, M.max_cells)
  local key = cols .. "x" .. rows
  if row_cache[key] then
    return row_cache[key]
  end
  local out = {}
  for r = 1, rows do
    local cells = {}
    for c = 1, cols do
      cells[c] = PLACEHOLDER .. dia[r] .. dia[c]
    end
    out[r] = table.concat(cells)
  end
  row_cache[key] = out
  return out
end

local function apc(control, payload)
  return ESC .. "_G" .. control .. ";" .. (payload or "") .. ESC .. "\\"
end

--- Send a PNG by path. The terminal must be able to read the file.
---@return string[] escape sequences
function M.transmit_file(id, path, cols, rows)
  return {
    apc(("a=T,U=1,q=2,f=100,t=f,i=%d,c=%d,r=%d"):format(id, cols, rows), util.base64(path)),
  }
end

--- Send a PNG's bytes, in chunks.
---@return string[] escape sequences
function M.transmit_data(id, bytes, cols, rows)
  local b64 = util.base64(bytes)
  local out = {}
  local n = #b64
  local pos = 1
  local first = true
  repeat
    local chunk = b64:sub(pos, pos + CHUNK - 1)
    pos = pos + CHUNK
    local more = pos <= n and 1 or 0
    if first then
      out[#out + 1] = apc(("a=T,U=1,q=2,f=100,t=d,i=%d,c=%d,r=%d,m=%d"):format(id, cols, rows, more), chunk)
      first = false
    else
      out[#out + 1] = apc(("m=%d"):format(more), chunk)
    end
  until pos > n
  return out
end

-- Animation: further frames are added to an image that is already there,
-- each with the time it stays up, and then the terminal is told to play
-- them. From there on the terminal changes the frames by itself; nothing
-- more is sent and Neovim does nothing per frame.
--
-- Reference: "Animation" in kitty's graphics protocol documentation.

--- Add a frame (a whole picture, as PNG) by path.
---@param gap integer milliseconds this frame is shown
function M.frame_file(id, path, gap)
  return { apc(("a=f,q=2,f=100,t=f,i=%d,z=%d"):format(id, gap), util.base64(path)) }
end

--- Add a frame from a PNG's bytes, in chunks.
function M.frame_data(id, bytes, gap)
  local b64 = util.base64(bytes)
  local out = {}
  local n = #b64
  local pos = 1
  local first = true
  repeat
    local chunk = b64:sub(pos, pos + CHUNK - 1)
    pos = pos + CHUNK
    local more = pos <= n and 1 or 0
    if first then
      out[#out + 1] = apc(("a=f,q=2,f=100,t=d,i=%d,z=%d,m=%d"):format(id, gap, more), chunk)
      first = false
    else
      out[#out + 1] = apc(("a=f,m=%d"):format(more), chunk)
    end
  until pos > n
  return out
end

--- Play the frames of an image over and over. The picture an image was
--- created with is its first frame; `first_gap` is how long that one stays.
---@return string[] escape sequences
function M.animate(id, first_gap)
  return {
    apc(("a=a,q=2,i=%d,r=1,z=%d"):format(id, first_gap)),
    -- s=3: run, v=1: without end
    apc(("a=a,q=2,i=%d,s=3,v=1"):format(id)),
  }
end

--- Forget an image and free its data.
function M.delete(id)
  return ESC .. "_G" .. ("a=d,d=I,i=%d,q=2"):format(id) .. ESC .. "\\"
end

--- tmux swallows unknown sequences unless they are wrapped like this
--- (and `allow-passthrough` is on).
function M.wrap_tmux(seq)
  return ESC .. "Ptmux;" .. seq:gsub(ESC, ESC .. ESC) .. ESC .. "\\"
end

M.PLACEHOLDER = PLACEHOLDER

return M
