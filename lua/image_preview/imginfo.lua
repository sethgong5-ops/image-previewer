-- Tells what kind of image a file is, and its pixel size where the header
-- gives it away, without any external tool.
local M = {}

local function be16(s, i)
  local a, b = s:byte(i, i + 1)
  return a * 256 + b
end

local function be32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  return ((a * 256 + b) * 256 + c) * 256 + d
end

local function le16(s, i)
  local a, b = s:byte(i, i + 1)
  return a + b * 256
end

local function le24(s, i)
  local a, b, c = s:byte(i, i + 2)
  return a + b * 256 + c * 65536
end

local function le32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  return a + b * 256 + c * 65536 + d * 16777216
end

local function jpeg_size(s)
  local i = 3
  local n = #s
  while i + 9 <= n do
    if s:byte(i) ~= 0xFF then
      i = i + 1
    else
      local marker = s:byte(i + 1)
      if marker == 0xFF then
        i = i + 1
      elseif marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) then
        i = i + 2
      elseif (marker >= 0xC0 and marker <= 0xCF) and marker ~= 0xC4 and marker ~= 0xC8 and marker ~= 0xCC then
        return be16(s, i + 7), be16(s, i + 5)
      else
        i = i + 2 + be16(s, i + 2)
      end
    end
  end
end

local function webp_size(s)
  local kind = s:sub(13, 16)
  if kind == "VP8 " and #s >= 30 then
    return le16(s, 27) % 16384, le16(s, 29) % 16384
  elseif kind == "VP8L" and #s >= 25 then
    local b0, b1, b2, b3 = s:byte(22, 25)
    local w = 1 + b0 + (b1 % 64) * 256
    local h = 1 + math.floor(b1 / 64) + b2 * 4 + (b3 % 16) * 1024
    return w, h
  elseif kind == "VP8X" and #s >= 30 then
    return 1 + le24(s, 25), 1 + le24(s, 28)
  end
end

--- Look at the first bytes of an image.
---@param head string  the beginning of the file (64 KB is plenty)
---@return { format: string, width: integer|nil, height: integer|nil }|nil
function M.sniff(head)
  if #head < 12 then
    return nil
  end
  if head:sub(1, 8) == "\137PNG\r\n\26\n" then
    if #head >= 24 then
      return { format = "png", width = be32(head, 17), height = be32(head, 21) }
    end
    return { format = "png" }
  end
  if head:sub(1, 3) == "\255\216\255" then
    local w, h = jpeg_size(head)
    return { format = "jpeg", width = w, height = h }
  end
  if head:sub(1, 6) == "GIF87a" or head:sub(1, 6) == "GIF89a" then
    return { format = "gif", width = le16(head, 7), height = le16(head, 9) }
  end
  if head:sub(1, 4) == "RIFF" and head:sub(9, 12) == "WEBP" then
    local w, h = webp_size(head)
    return { format = "webp", width = w, height = h }
  end
  if head:sub(1, 2) == "BM" and #head >= 26 then
    local h = le32(head, 23)
    if h >= 2147483648 then
      h = 4294967296 - h
    end
    return { format = "bmp", width = le32(head, 19), height = h }
  end
  if head:sub(5, 8) == "ftyp" then
    local brand = head:sub(9, 12)
    if brand == "avif" or brand == "avis" then
      return { format = "avif" }
    end
    return nil
  end
  if head:sub(1, 4) == "\0\0\1\0" then
    local w, h = head:byte(7), head:byte(8)
    return { format = "ico", width = w == 0 and 256 or w, height = h == 0 and 256 or h }
  end
  local tag = head:sub(1, 4096):match("<svg[%s>][^>]*")
  if tag then
    -- size as far as the root element says it: width/height in px, else the viewBox
    local w = tonumber(tag:match("%swidth%s*=%s*[\"']([%d%.]+)p?x?[\"']"))
    local h = tonumber(tag:match("%sheight%s*=%s*[\"']([%d%.]+)p?x?[\"']"))
    if not (w and h) then
      local vw, vh = tag:match("viewBox%s*=%s*[\"'][%d%.%-]+[%s,]+[%d%.%-]+[%s,]+([%d%.]+)[%s,]+([%d%.]+)")
      w, h = tonumber(vw), tonumber(vh)
    end
    if w and h and w > 0 and h > 0 then
      return { format = "svg", width = math.floor(w + 0.5), height = math.floor(h + 0.5) }
    end
    return { format = "svg" }
  end
  return nil
end

---@param path string
function M.read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local head = f:read(65536) or ""
  f:close()
  return M.sniff(head)
end

return M
