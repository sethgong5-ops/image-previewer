-- What we know about the terminal Neovim runs in, and the one place that
-- writes escape sequences to it.
local config = require("image_preview.config")

local M = {}

local env = vim.env

local tty_fd ---@type integer|false|nil

--- A descriptor of our own for the terminal device, in blocking mode.
--- Neovim's stdout and stderr are non-blocking: a large write through them
--- stops halfway when the terminal is not reading fast enough, and the TUI
--- (a separate process) can write into the gap. One blocking write() is
--- complete and is not interleaved with other writers.
local function open_tty()
  if tty_fd ~= nil then
    return tty_fd
  end
  tty_fd = false
  local uv = vim.uv or vim.loop
  local ok, ffi = pcall(require, "ffi")
  if not ok or vim.fn.has("win32") == 1 then
    return tty_fd
  end
  pcall(ffi.cdef, "char *ttyname(int fd);")
  local ok2, name = pcall(function()
    for _, fd in ipairs({ 2, 1, 0 }) do
      local p = ffi.C.ttyname(fd)
      if p ~= nil then
        return ffi.string(p)
      end
    end
  end)
  if ok2 and name then
    local c = uv.constants or {}
    local flags = (c.O_WRONLY or 1) + (c.O_NOCTTY or 0)
    tty_fd = uv.fs_open(name, flags, 0) or false
  end
  return tty_fd
end

local function write_tty(data)
  local fd = open_tty()
  if not fd then
    return false
  end
  local uv = vim.uv or vim.loop
  local off, n = 0, #data
  while off < n do
    local written = uv.fs_write(fd, off == 0 and data or data:sub(off + 1), -1)
    if not written or written <= 0 then
      return off > 0 -- half written: do not send it a second time another way
    end
    off = off + written
  end
  return true
end

--- Write raw bytes to the terminal.
---@param data string
function M.write(data)
  if M._writer then
    return M._writer(data)
  end
  if vim.api.nvim_ui_send then
    -- newer Neovim: the UI itself writes it, in order with its own output
    if pcall(vim.api.nvim_ui_send, data) then
      return
    end
  end
  if write_tty(data) then
    return
  end
  if pcall(vim.api.nvim_chan_send, vim.v.stderr, data) then
    return
  end
  io.stdout:write(data)
  io.stdout:flush()
end

function M.in_tmux()
  return env.TMUX ~= nil and env.TMUX ~= ""
end

function M.over_ssh()
  return (env.SSH_CONNECTION or env.SSH_CLIENT or env.SSH_TTY) ~= nil
end

--- Name of a terminal known to draw kitty Unicode placeholders, or nil.
---@return string|nil
function M.detect()
  local term = (env.TERM or ""):lower()
  local program = (env.TERM_PROGRAM or ""):lower()
  if env.KITTY_WINDOW_ID or env.KITTY_PID or term:find("kitty", 1, true) then
    return "kitty"
  end
  if env.GHOSTTY_RESOURCES_DIR or env.GHOSTTY_BIN_DIR or term:find("ghostty", 1, true) or program == "ghostty" then
    return "ghostty"
  end
  -- Rex (built on libghostty). Its sessions run in a server that may be on
  -- another machine than the window, see transfer() below.
  if term:find("rex", 1, true) or env.REX_SERVER or program == "rex" then
    return "rex"
  end
  return nil
end

--- Should images be drawn?
function M.enabled()
  local backend = config.options.backend
  if backend == "kitty" then
    return true
  elseif backend == "none" then
    return false
  end
  if #vim.api.nvim_list_uis() == 0 and not M._writer then
    return false
  end
  return M.detect() ~= nil
end

--- "file": hand the terminal a path. "direct": send the bytes.
function M.transfer()
  local t = config.options.transfer
  if t == "file" or t == "direct" then
    return t
  end
  if M.over_ssh() or M.detect() == "rex" then
    return "direct"
  end
  return "file"
end

local cell ---@type { [1]: number, [2]: number }|nil

local function query_cell_size()
  local ok, ffi = pcall(require, "ffi")
  if not ok or vim.fn.has("win32") == 1 then
    return nil
  end
  pcall(ffi.cdef, [[
    typedef struct { unsigned short row, col, xpixel, ypixel; } image_preview_winsize;
    int ioctl(int, unsigned long, ...);
  ]])
  local TIOCGWINSZ = (ffi.os == "Linux") and 0x5413 or 0x40087468
  local ok2, res = pcall(function()
    local ws = ffi.new("image_preview_winsize")
    for _, fd in ipairs({ 1, 2, 0 }) do
      if ffi.C.ioctl(fd, TIOCGWINSZ, ws) == 0 and ws.xpixel > 0 and ws.ypixel > 0 and ws.col > 0 and ws.row > 0 then
        return { ws.xpixel / ws.col, ws.ypixel / ws.row }
      end
    end
    return nil
  end)
  return ok2 and res or nil
end

--- Pixel size of one cell: width, height. `known` is false when it is a guess.
---@return number, number, boolean
function M.cell_size()
  local user = config.options.cell_size
  if user then
    return user[1], user[2], true
  end
  if cell == nil then
    cell = query_cell_size() or false
  end
  if cell then
    return cell[1], cell[2], true
  end
  return 10, 20, false
end

function M.reset()
  cell = nil
end

return M
