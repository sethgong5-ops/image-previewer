local M = {}

M.uv = vim.uv or vim.loop

local bit = require("bit")

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

--- Base64 without line breaks. vim.base64 exists from Neovim 0.10 on.
---@param s string
---@return string
function M.base64(s)
  if vim.base64 and vim.base64.encode then
    return vim.base64.encode(s)
  end
  return M._base64_lua(s)
end

function M._base64_lua(s)
  local out = {}
  local n = #s
  for i = 1, n - 2, 3 do
    local a, b, c = s:byte(i, i + 2)
    local v = a * 65536 + b * 256 + c
    local i1 = bit.rshift(v, 18) + 1
    local i2 = bit.band(bit.rshift(v, 12), 63) + 1
    local i3 = bit.band(bit.rshift(v, 6), 63) + 1
    local i4 = bit.band(v, 63) + 1
    out[#out + 1] = B64:sub(i1, i1) .. B64:sub(i2, i2) .. B64:sub(i3, i3) .. B64:sub(i4, i4)
  end
  local rest = n % 3
  if rest == 1 then
    local v = s:byte(n) * 65536
    local i1 = bit.rshift(v, 18) + 1
    local i2 = bit.band(bit.rshift(v, 12), 63) + 1
    out[#out + 1] = B64:sub(i1, i1) .. B64:sub(i2, i2) .. "=="
  elseif rest == 2 then
    local a, b = s:byte(n - 1, n)
    local v = a * 65536 + b * 256
    local i1 = bit.rshift(v, 18) + 1
    local i2 = bit.band(bit.rshift(v, 12), 63) + 1
    local i3 = bit.band(bit.rshift(v, 6), 63) + 1
    out[#out + 1] = B64:sub(i1, i1) .. B64:sub(i2, i2) .. B64:sub(i3, i3) .. "="
  end
  return table.concat(out)
end

--- Encode one Unicode code point as UTF-8.
---@param cp integer
---@return string
function M.utf8(cp)
  if cp < 0x80 then
    return string.char(cp)
  elseif cp < 0x800 then
    return string.char(0xC0 + bit.rshift(cp, 6), 0x80 + bit.band(cp, 0x3F))
  elseif cp < 0x10000 then
    return string.char(0xE0 + bit.rshift(cp, 12), 0x80 + bit.band(bit.rshift(cp, 6), 0x3F), 0x80 + bit.band(cp, 0x3F))
  end
  return string.char(
    0xF0 + bit.rshift(cp, 18),
    0x80 + bit.band(bit.rshift(cp, 12), 0x3F),
    0x80 + bit.band(bit.rshift(cp, 6), 0x3F),
    0x80 + bit.band(cp, 0x3F)
  )
end

--- Run `fn` once, `ms` after the last call.
---@param ms integer
---@param fn fun(...)
function M.debounce(ms, fn)
  local timer = M.uv.new_timer()
  local wrapped = {}
  function wrapped.call(...)
    local args = { n = select("#", ...), ... }
    timer:stop()
    timer:start(ms, 0, function()
      vim.schedule(function()
        fn(unpack(args, 1, args.n))
      end)
    end)
  end
  function wrapped.stop()
    timer:stop()
  end
  function wrapped.close()
    timer:stop()
    if not timer:is_closing() then
      timer:close()
    end
  end
  return wrapped
end

local turns, turn_timer, turn_busy = {}, nil, false

--- Run `fn` soon, but never two such functions in the same turn of the
--- event loop. When several things finish at the same moment (six
--- conversions, say), handling them back to back would hold up typing and
--- redrawing for as long as all of them take together.
---@param fn fun()
function M.one_per_turn(fn)
  turns[#turns + 1] = fn
  if turn_timer then
    return
  end
  turn_timer = M.uv.new_timer()
  turn_timer:start(0, 1, function()
    if turn_busy then
      return
    end
    local f = table.remove(turns, 1)
    if not f then
      turn_timer:stop()
      turn_timer:close()
      turn_timer = nil
      return
    end
    turn_busy = true
    vim.schedule(function()
      local ok, err = pcall(f)
      turn_busy = false
      if not ok then
        vim.notify("image_preview: " .. tostring(err), vim.log.levels.ERROR)
      end
    end)
  end)
end

---@param path string
---@return string|nil
function M.read_file(path, max)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read(max or "*a")
  f:close()
  return data
end

---@param n integer|nil bytes
function M.human_size(n)
  if not n then
    return "?"
  end
  if n < 1024 then
    return n .. " B"
  elseif n < 1024 * 1024 then
    return string.format("%d KB", math.floor(n / 1024 + 0.5))
  end
  return string.format("%.1f MB", n / 1024 / 1024)
end

--- Display width of a string in cells.
function M.width(s)
  return vim.fn.strdisplaywidth(s)
end

--- Cut `s` to at most `w` cells, ending in an ellipsis when cut.
function M.truncate(s, w)
  if w <= 0 then
    return ""
  end
  if M.width(s) <= w then
    return s
  end
  local out = ""
  local n = vim.fn.strchars(s)
  for i = 0, n - 1 do
    local ch = vim.fn.strcharpart(s, i, 1)
    if M.width(out .. ch) > w - 1 then
      break
    end
    out = out .. ch
  end
  return out .. "…"
end

function M.pad(s, w)
  local d = w - M.width(s)
  if d > 0 then
    return s .. string.rep(" ", d)
  end
  return s
end

function M.warn_once(msg)
  M._warned = M._warned or {}
  if M._warned[msg] then
    return
  end
  M._warned[msg] = true
  vim.schedule(function()
    vim.notify("image_preview: " .. msg, vim.log.levels.WARN)
  end)
end

return M
