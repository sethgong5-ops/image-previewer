-- Animated images, as far as their files tell without any external tool:
-- whether a GIF, WebP or PNG (APNG) moves, how many frames it has and how
-- long each is shown. And for APNG, the frames themselves as separate PNG
-- files, because ImageMagick cannot read those without ffmpeg.
--
-- How often the file says the animation should repeat is not read at all:
-- what is played here loops until it is stopped.
local M = {}

local byte, sub = string.byte, string.sub

local function be16(s, i)
  local a, b = byte(s, i, i + 1)
  return a * 256 + b
end

local function be32(s, i)
  local a, b, c, d = byte(s, i, i + 3)
  return ((a * 256 + b) * 256 + c) * 256 + d
end

local function le16(s, i)
  local a, b = byte(s, i, i + 1)
  return a + b * 256
end

local function le24(s, i)
  local a, b, c = byte(s, i, i + 2)
  return a + b * 256 + c * 65536
end

local function le32(s, i)
  local a, b, c, d = byte(s, i, i + 3)
  return a + b * 256 + c * 65536 + d * 16777216
end

--- What browsers do: a frame that asks for (next to) no time gets a tenth
--- of a second.
local function ms(delay)
  if delay <= 10 then
    return 100
  end
  return math.floor(delay + 0.5)
end

-- ---------------------------------------------------------------------------
-- GIF
-- ---------------------------------------------------------------------------

local function gif(s)
  local n = #s
  if n < 13 then
    return nil
  end
  local flags = byte(s, 11)
  local i = 14
  if flags >= 128 then
    i = i + 3 * 2 ^ (flags % 8 + 1)
  end
  local delays = {}
  local delay = 0
  local function skip_blocks()
    while i <= n do
      local len = byte(s, i)
      i = i + 1 + len
      if len == 0 then
        return
      end
    end
  end
  while i <= n do
    local b = byte(s, i)
    if b == 0x21 then
      if byte(s, i + 1) == 0xF9 and i + 5 <= n then
        delay = le16(s, i + 4) * 10
      end
      i = i + 2
      skip_blocks()
    elseif b == 0x2C then
      if i + 9 > n then
        break
      end
      local f = byte(s, i + 9)
      i = i + 10
      if f >= 128 then
        i = i + 3 * 2 ^ (f % 8 + 1)
      end
      i = i + 1 -- LZW code size
      skip_blocks()
      delays[#delays + 1] = ms(delay)
      delay = 0
    else
      break -- the trailer, or something that is not GIF
    end
  end
  return delays
end

-- ---------------------------------------------------------------------------
-- WebP
-- ---------------------------------------------------------------------------

local function webp(s)
  local n = #s
  if sub(s, 13, 16) ~= "VP8X" or n < 30 then
    return nil
  end
  if math.floor(byte(s, 21) / 2) % 2 == 0 then
    return nil -- the animation flag is off
  end
  local delays = {}
  local i = 13
  n = math.min(n, 8 + le32(s, 5)) -- what the file says its length is; anything after that is not WebP
  while i + 8 <= n do
    local size = le32(s, i + 4)
    if sub(s, i, i + 3) == "ANMF" and i + 8 + 15 <= n then
      delays[#delays + 1] = ms(le24(s, i + 8 + 12))
    end
    i = i + 8 + size + size % 2
  end
  return delays
end

-- ---------------------------------------------------------------------------
-- APNG
-- ---------------------------------------------------------------------------

local PNG_SIG = "\137PNG\r\n\26\n"

---@class image_preview.ApngFrame
---@field w integer
---@field h integer
---@field x integer
---@field y integer
---@field delay integer        milliseconds
---@field dispose integer      0 leave, 1 clear its area, 2 back to what was there
---@field blend integer        0 replace its area, 1 draw over
---@field data { [1]: integer, [2]: integer }[]  where its compressed pixels are in the file: first byte, length

--- The structure of an animated PNG; nil for a PNG that does not move.
---@param s string the whole file
---@return { width: integer, height: integer, ihdr: string, shared: string, frames: image_preview.ApngFrame[] }|nil
function M.apng(s)
  if sub(s, 1, 8) ~= PNG_SIG then
    return nil
  end
  local n = #s
  local i = 9
  local out = { frames = {} }
  local shared = {}
  local animated, seen_idat = false, false
  local cur
  while i + 12 <= n + 1 do
    local len = be32(s, i)
    local typ = sub(s, i + 4, i + 7)
    local d = i + 8
    if d + len + 4 > n + 1 then
      break
    end
    if typ == "IHDR" then
      out.width, out.height = be32(s, d), be32(s, d + 4)
      out.ihdr = sub(s, d, d + len - 1)
    elseif typ == "acTL" then
      if seen_idat then
        return nil -- too late: this is a plain PNG
      end
      animated = true
    elseif typ == "fcTL" and len >= 26 then
      local num, den = be16(s, d + 20), be16(s, d + 22)
      if den == 0 then
        den = 100
      end
      cur = {
        w = be32(s, d + 4),
        h = be32(s, d + 8),
        x = be32(s, d + 12),
        y = be32(s, d + 16),
        delay = ms(num * 1000 / den),
        dispose = byte(s, d + 24),
        blend = byte(s, d + 25),
        data = {},
      }
      out.frames[#out.frames + 1] = cur
    elseif typ == "IDAT" then
      if not animated then
        return nil
      end
      seen_idat = true
      -- without a frame header before it, the still picture is not part of the animation
      if cur then
        cur.data[#cur.data + 1] = { d, len }
      end
    elseif typ == "fdAT" then
      if cur and len > 4 then
        cur.data[#cur.data + 1] = { d + 4, len - 4 }
      end
    elseif typ == "IEND" then
      break
    elseif not seen_idat then
      -- palette, transparency, colour space: every frame needs them
      shared[#shared + 1] = sub(s, i, d + len + 3)
    end
    i = d + len + 4
  end
  if not animated or not out.ihdr or #out.frames == 0 then
    return nil
  end
  for k = #out.frames, 1, -1 do
    if #out.frames[k].data == 0 then
      table.remove(out.frames, k)
    end
  end
  out.shared = table.concat(shared)
  return #out.frames > 0 and out or nil
end

-- CRC-32 as PNG wants it
local bit = bit or require("bit")
local bxor, band, rshift = bit.bxor, bit.band, bit.rshift
local crc_table

local has_ffi, ffi = pcall(require, "ffi")

local function crc32(s)
  if not crc_table then
    crc_table = {}
    for k = 0, 255 do
      local c = k
      for _ = 1, 8 do
        if band(c, 1) == 1 then
          c = bxor(rshift(c, 1), 0xEDB88320)
        else
          c = rshift(c, 1)
        end
      end
      crc_table[k] = c
    end
  end
  local c = -1 -- 0xFFFFFFFF
  local t = crc_table
  local n = #s
  if has_ffi then
    -- LuaJIT: read the bytes in place, many times faster
    local p = ffi.cast("const uint8_t *", s)
    for i = 0, n - 1 do
      c = bxor(t[band(bxor(c, p[i]), 255)], rshift(c, 8))
    end
  else
    local i = 1
    while i <= n do
      local j = math.min(i + 255, n)
      local bytes = { byte(s, i, j) }
      for k = 1, #bytes do
        c = bxor(t[band(bxor(c, bytes[k]), 255)], rshift(c, 8))
      end
      i = j + 1
    end
  end
  c = bxor(c, -1)
  if c < 0 then
    c = c + 4294967296
  end
  return c
end

M._crc32 = crc32

local function u32(v)
  return string.char(math.floor(v / 16777216) % 256, math.floor(v / 65536) % 256, math.floor(v / 256) % 256, v % 256)
end

local function chunk(typ, data)
  return u32(#data) .. typ .. data .. u32(crc32(typ .. data))
end

--- One frame of an animated PNG as a PNG file of its own: just the area the
--- frame covers, as stored. Putting it in its place is left to the caller.
---@param s string the whole file
---@param info table what apng() returned
---@param k integer frame number
---@return string
function M.apng_frame(s, info, k)
  local f = info.frames[k]
  local parts = { PNG_SIG, chunk("IHDR", u32(f.w) .. u32(f.h) .. sub(info.ihdr, 9)), info.shared }
  for _, r in ipairs(f.data) do
    parts[#parts + 1] = chunk("IDAT", sub(s, r[1], r[1] + r[2] - 1))
  end
  parts[#parts + 1] = chunk("IEND", "")
  return table.concat(parts)
end

-- ---------------------------------------------------------------------------

local MAX_READ = 64 * 1024 * 1024
local cache = {} ---@type table<string, table|false>

--- Does this file move?
---@param path string
---@param format string  as imginfo names it: "gif", "webp", "png"
---@return { format: string, frames: integer, delays: integer[], duration: integer }|nil
function M.probe(path, format)
  if format ~= "gif" and format ~= "webp" and format ~= "png" then
    return nil
  end
  local uv = vim.uv or vim.loop
  local st = uv.fs_stat(path)
  if not st or st.size > MAX_READ then
    return nil
  end
  local key = ("%s|%d|%d"):format(path, st.size, st.mtime.sec)
  if cache[key] ~= nil then
    return cache[key] or nil
  end
  local res
  local f = io.open(path, "rb")
  if f then
    local delays, kind
    if format == "png" then
      -- the mark of an animated PNG stands before the pixels; most PNGs are
      -- told apart after a few hundred bytes
      local head = f:read(4096) or ""
      if head:find("acTL", 1, true) or not head:find("IDAT", 1, true) then
        local info = M.apng(head .. (f:read("*a") or ""))
        if info then
          delays, kind = {}, "apng"
          for k, fr in ipairs(info.frames) do
            delays[k] = fr.delay
          end
        end
      end
    else
      local s = f:read("*a") or ""
      local ok, d
      if format == "gif" then
        ok, d = pcall(gif, s)
      else
        ok, d = pcall(webp, s)
      end
      if ok then
        delays, kind = d, format
      end
    end
    f:close()
    if delays and #delays > 1 then
      local total = 0
      for _, d in ipairs(delays) do
        total = total + d
      end
      res = { format = kind, frames = #delays, delays = delays, duration = total }
    end
  end
  cache[key] = res or false
  return res
end

return M
