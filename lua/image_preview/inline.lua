-- Inline thumbnails: under every line that references an image, a few virtual
-- lines hold the picture. Space is reserved for every such line at once, so
-- the text does not jump while images arrive; only images near a window are
-- actually loaded.
local config = require("image_preview.config")
local loader = require("image_preview.loader")
local player = require("image_preview.player")
local scan = require("image_preview.scan")
local term = require("image_preview.term")
local util = require("image_preview.util")

local api = vim.api
local M = {}

local ns = api.nvim_create_namespace("image_preview_inline")
M.ns = ns

---@class image_preview.InlineState
---@field tick integer|nil
---@field items { lnum: integer, matches: image_preview.Match[], indent: integer }[]
---@field urls table<string, boolean>
---@field soon table      debounced render after scrolling or loading
---@field edited table    debounced render after typing
---@field group integer

local state = {} ---@type table<integer, image_preview.InlineState>

-- Other sources of records besides the text of the buffer itself (refs.lua
-- registers one). A provider gets the buffer, the line ranges that matter and
-- a function to call when it has news, and returns records by line number.
local providers = {} ---@type (fun(buf: integer, ranges: table, notify: fun()): table<integer, image_preview.Match[]>)[]

function M.add_provider(fn)
  for _, p in ipairs(providers) do
    if p == fn then
      return
    end
  end
  providers[#providers + 1] = fn
end
local listener
local global_group

local function leading_width(line)
  local ws = line:match("^%s*") or ""
  return vim.fn.strdisplaywidth(ws)
end

--- Lines of `buf` that are on screen in some window, widened by the margin.
local function wanted_ranges(buf, margin)
  margin = margin or config.options.inline.margin
  local ranges = {}
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if api.nvim_win_is_valid(win) then
      local top = vim.fn.line("w0", win)
      local bot = vim.fn.line("w$", win)
      if bot < top then
        -- not drawn yet since it changed: at most a window full of lines
        bot = top + api.nvim_win_get_height(win) - 1
      end
      ranges[#ranges + 1] = { top - margin, bot + margin }
    end
  end
  return ranges
end

local function in_ranges(ranges, lnum)
  for _, r in ipairs(ranges) do
    if lnum >= r[1] and lnum <= r[2] then
      return true
    end
  end
  return false
end

--- One image's share of the virtual lines: `rows` chunks of equal width.
--- nil when nothing is to be shown for it: a uuid that is not an image, or
--- one we do not know about yet.
---@return table[]|nil chunks, boolean|nil drawn
local function block(match, entry, rows, max_cols, want, held, anim_hl)
  if entry and entry.status == "missing" then
    return nil
  end
  if match.optional and not (entry and entry.status ~= "loading") and not loader.expected(match) then
    return nil
  end
  local out = {}
  if entry and entry.status == "ready" then
    if not want then
      -- far from every window: keep the room, so the text does not jump,
      -- but do not make the terminal hold the image
      local cols = loader.fit(entry.image, max_cols, rows)
      for r = 1, rows do
        out[r] = { string.rep(" ", cols) }
      end
      return out, true
    end
    local p = loader.place(entry.image, max_cols, rows)
    held[p.key] = true
    -- an animation that is playing is another image in the terminal, of
    -- the same size in cells: only the highlight group differs
    local hl = anim_hl or p.hl
    local blank = { string.rep(" ", p.cols) }
    for r = 1, rows do
      out[r] = p.lines[r] and { p.lines[r], hl } or blank
    end
    return out, true
  end
  local text, hl
  if entry and entry.status == "error" then
    text, hl = ("✗ %s: %s"):format(match.label, entry.err), "DiagnosticError"
  else
    text, hl = "⋯ " .. match.label, "Comment"
  end
  text = util.truncate(text, 60)
  local blank = { string.rep(" ", util.width(text)) }
  for r = 1, rows do
    out[r] = r == 1 and { text, hl } or blank
  end
  return out, not (entry and entry.status == "error")
end

--- Where the images of one line go. Each unit (an image with what belongs
--- to it) would like its left edge at a column, under the constant it
--- stands for. Units that would overlap move right; if the row then runs
--- past the window they all move left as far as needed; what does not fit
--- even from the left edge runs off to the right.
---@param units { col: integer, width: integer }[]  in the order of their columns
---@param room integer|nil  width of the window's text area
---@return integer[] starts
local function layout(units, room)
  local starts = {}
  local edge = 0
  for i, u in ipairs(units) do
    starts[i] = math.max(u.col, edge)
    edge = starts[i] + u.width + 1
  end
  if room and room > 0 then
    local limit = room
    for i = #units, 1, -1 do
      starts[i] = math.max(0, math.min(starts[i], limit - units[i].width))
      limit = starts[i] - 1
    end
    edge = 0
    for i, u in ipairs(units) do
      starts[i] = math.max(starts[i], edge)
      edge = starts[i] + u.width + 1
    end
  end
  return starts
end

M._layout = layout

--- The window a buffer's images are laid out for: the current one if it
--- shows the buffer, else the first that does. With what is needed to turn
--- a place in a line into a column of the window.
local function window_of(buf)
  local win = api.nvim_get_current_win()
  if api.nvim_win_get_buf(win) ~= buf then
    win = vim.fn.win_findbuf(buf)[1]
  end
  if not win or not api.nvim_win_is_valid(win) then
    return nil
  end
  local info = vim.fn.getwininfo(win)[1] or {}
  local leftcol = api.nvim_win_call(win, function()
    return vim.fn.winsaveview().leftcol
  end)
  return {
    win = win,
    room = api.nvim_win_get_width(win) - (info.textoff or 0),
    first = (info.wincol or 1) + (info.textoff or 0),
    wrap = vim.wo[win].wrap,
    leftcol = leftcol or 0,
    tabstop = vim.bo[buf].tabstop,
  }
end

--- The window column under which a match stands: where its text starts in
--- the line, counted in screen cells (a tab is as wide as it is shown, a
--- Chinese character two cells), then as the window shows the line.
local function column_of(line, m, w, lnum)
  if w and lnum then
    -- Neovim knows best where it drew the text: it counts tabs, wide
    -- characters, wrapping with 'showbreak' and 'breakindent', and text
    -- other plugins put into the line (inlay hints). It only answers for
    -- text that is on screen now.
    local ok, at = pcall(vim.fn.screenpos, w.win, lnum, (m.col or 0) + 1)
    if ok and type(at) == "table" and (at.row or 0) > 0 and (at.col or 0) >= w.first then
      return at.col - w.first
    end
  end
  local before = line:sub(1, m.col or 0)
  local col
  if before:find("\t", 1, true) then
    -- a tab is as wide as the buffer's 'tabstop' makes it at its place
    -- (strdisplaywidth would take the current window's, which may show
    -- another buffer)
    local ts = w and w.tabstop or 8
    col = 0
    local from = 1
    while true do
      local tab = before:find("\t", from, true)
      col = col + vim.fn.strdisplaywidth(before:sub(from, (tab or 0) - 1))
      if not tab then
        break
      end
      col = col + ts - col % ts
      from = tab + 1
    end
  else
    col = vim.fn.strdisplaywidth(before)
  end
  if not w then
    return col
  end
  if w.wrap then
    -- on a wrapped line the image goes under the constant in the screen
    -- row it is in ('showbreak' and 'breakindent' are only counted by the
    -- lookup above, so a line off screen can be a few cells off until it
    -- scrolls in)
    return w.room > 0 and col % w.room or col
  end
  -- scrolled sideways: the virtual lines stay where they are, the text moves
  return math.max(0, col - w.leftcol)
end

local function render(buf)
  local st = state[buf]
  if not st or not api.nvim_buf_is_valid(buf) then
    return
  end
  local opts = config.options.inline

  local tick = api.nvim_buf_get_changedtick(buf)
  if st.tick ~= tick or st.rev ~= config.revision then
    st.items = {}
    st.urls = {}
    if api.nvim_buf_line_count(buf) <= opts.max_lines then
      local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
      local name = api.nvim_buf_get_name(buf)
      for _, item in ipairs(scan.scan_lines(lines, name ~= "" and name or nil)) do
        item.indent = leading_width(lines[item.lnum])
        st.items[#st.items + 1] = item
        for _, m in ipairs(item.matches) do
          st.urls[m.key] = true
        end
      end
    else
      util.warn_once(("buffer has more than %d lines, not scanned"):format(opts.max_lines))
    end
    st.tick = tick
    st.rev = config.revision
  end

  local draw = term.enabled()
  local ranges = wanted_ranges(buf)

  -- records from elsewhere (references), merged with the buffer's own
  local items = st.items
  local extra = {}
  for _, provider in ipairs(providers) do
    local ok, res = pcall(provider, buf, ranges, function()
      if state[buf] then
        state[buf].soon.call()
      end
    end)
    if ok and type(res) == "table" then
      for lnum, records in pairs(res) do
        extra[lnum] = extra[lnum] or {}
        vim.list_extend(extra[lnum], records)
      end
    elseif not ok then
      util.warn_once(tostring(res))
    end
  end
  if next(extra) then
    items = {}
    local by_line = {}
    for _, item in ipairs(st.items) do
      local copy = { lnum = item.lnum, indent = item.indent, matches = vim.list_extend({}, item.matches) }
      items[#items + 1] = copy
      by_line[item.lnum] = copy
    end
    for lnum, records in pairs(extra) do
      local item = by_line[lnum]
      if not item then
        local line = api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""
        item = { lnum = lnum, indent = leading_width(line), matches = {} }
        items[#items + 1] = item
      end
      for _, r in ipairs(records) do
        local dup = false
        for _, m in ipairs(item.matches) do
          dup = dup or m.key == r.key
        end
        if not dup then
          item.matches[#item.matches + 1] = r
          st.urls[r.key] = true
        end
      end
    end
  end

  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  table.sort(items, function(a, b)
    return a.lnum < b.lnum
  end)
  local held, nth = {}, {}
  st.held = held -- the images this buffer has on screen (see images.add_holder)
  st.fired = st.fired or {}
  -- Animations play while their line is in a window (the margin around it
  -- does not count: what is not seen need not move).
  local seen = wanted_ranges(buf, 0)
  local moving = {}
  st.moving = moving -- the animations this buffer has on screen (see player.add_holder)
  local file = api.nvim_buf_get_name(buf)
  local where = draw and window_of(buf) or nil
  for _, item in ipairs(items) do
    local virt_lines = {}
    local indent = item.indent > 0 and { string.rep(" ", item.indent) } or nil
    if not draw then
      local names = {}
      for _, m in ipairs(item.matches) do
        -- without pictures we do not go and ask whether a uuid is an image
        if not m.optional or loader.expected(m) then
          names[#names + 1] = "▨ " .. m.label .. (m.more and (" +%d"):format(m.more) or "")
        end
      end
      if #names > 0 then
        virt_lines[1] = { indent or { "" }, { table.concat(names, "  "), "Comment" } }
      end
    else
      local want = in_ranges(ranges, item.lnum)
      local blocks = {}
      local any_drawn = false
      for _, m in ipairs(item.matches) do
        local entry
        if want then
          entry = loader.get(m, "thumb")
        else
          entry = loader.peek(m, "thumb")
        end
        nth[m.key] = (nth[m.key] or 0) + 1
        if want and entry and entry.status == "ready" then
          -- once for each place the image stands in, however often it is redrawn
          loader.announce(st.fired, m.key .. "\n" .. nth[m.key], entry.image, { buf = buf, file = file ~= "" and file or nil, lnum = item.lnum })
        end
        local moves = entry and entry.status == "ready" and entry.image.anim or nil
        local anim_hl, anim_status
        if moves and want and in_ranges(seen, item.lnum) and player.playable(entry.image) then
          local cols, rows = loader.fit(entry.image, opts.max_cols, opts.rows)
          moving[player.key(entry.image, "thumb", cols, rows)] = true
          anim_hl, anim_status = player.want(entry.image, "thumb", cols, rows, st.on_anim)
        end
        local b, drawn = block(m, entry, opts.rows, opts.max_cols, want, held, anim_hl)
        local unit
        if b then
          -- an image and what belongs to it stay together
          unit = { m = m, blocks = { b } }
          blocks[#blocks + 1] = unit
          any_drawn = any_drawn or drawn
        end
        if moves and b then
          -- says that this one is an animation and how many frames it has;
          -- the other sign when it cannot play (turned off, no room, frames
          -- could not be made)
          local stays = not player.playable(entry.image) or anim_status == "full" or anim_status == "failed"
          local text = ("%s %d"):format(stays and "⏸" or "▶", moves.frames)
          local mark = {}
          for r = 1, opts.rows do
            mark[r] = r == 1 and { text, "Comment" } or { string.rep(" ", util.width(text)) }
          end
          unit.blocks[#unit.blocks + 1] = mark
        end
        if m.more then
          -- a group of images of which only the first few are shown
          local text = ("+%d"):format(m.more)
          local rest = {}
          for r = 1, opts.rows do
            rest[r] = r == 1 and { text, "Comment" } or { string.rep(" ", #text) }
          end
          if unit then
            unit.blocks[#unit.blocks + 1] = rest
          else
            blocks[#blocks + 1] = { m = m, blocks = { rest } }
          end
        end
      end
      -- a line whose images all failed only needs one row for the message,
      -- and a line with nothing to show needs none
      local rows = (#blocks == 0 and 0) or (any_drawn and opts.rows or 1)
      if rows > 0 then
        -- each image under its constant; off screen the place does not matter
        local line = want and (api.nvim_buf_get_lines(buf, item.lnum - 1, item.lnum, false)[1] or "") or nil
        for _, unit in ipairs(blocks) do
          unit.width = #unit.blocks - 1
          for _, b in ipairs(unit.blocks) do
            unit.width = unit.width + util.width(b[1][1])
          end
          unit.col = line and column_of(line, unit.m, where, item.lnum) or item.indent
        end
        if line then
          -- stable: units with the same column (a group) keep their order
          for i, unit in ipairs(blocks) do
            unit.order = i
          end
          table.sort(blocks, function(a, b)
            if a.col ~= b.col then
              return a.col < b.col
            end
            return a.order < b.order
          end)
        end
        local starts = layout(blocks, where and where.room or nil)
        for r = 1, rows do
          local chunks = {}
          local at = 0
          for i, unit in ipairs(blocks) do
            if starts[i] > at then
              chunks[#chunks + 1] = { string.rep(" ", starts[i] - at) }
            end
            for k, b in ipairs(unit.blocks) do
              if k > 1 then
                chunks[#chunks + 1] = { " " }
              end
              chunks[#chunks + 1] = b[r]
            end
            at = starts[i] + unit.width
          end
          virt_lines[r] = chunks
        end
      end
    end
    if #virt_lines > 0 then
      api.nvim_buf_set_extmark(buf, ns, item.lnum - 1, 0, { virt_lines = virt_lines })
    end
  end

  if not draw then
    util.warn_once("this terminal is not known to draw images; see :checkhealth image_preview")
  end
end

M._render = render

local function visible_buffers()
  local out = {}
  for buf in pairs(state) do
    if #vim.fn.win_findbuf(buf) > 0 then
      out[#out + 1] = buf
    end
  end
  return out
end

-- the animations that are on screen keep playing
player.add_holder(function()
  local moving = {}
  for _, buf in ipairs(visible_buffers()) do
    for key in pairs(state[buf].moving or {}) do
      moving[key] = true
    end
  end
  return moving
end)

-- what is on screen must stay in the terminal
require("image_preview.images").add_holder(function()
  local held = {}
  for _, buf in ipairs(visible_buffers()) do
    for key in pairs(state[buf].held or {}) do
      held[key] = true
    end
  end
  return held
end)

local function setup_global()
  if global_group then
    return
  end
  global_group = api.nvim_create_augroup("image_preview_inline", { clear = true })
  api.nvim_create_autocmd({ "WinScrolled", "BufWinEnter", "VimResized" }, {
    group = global_group,
    callback = function(ev)
      if ev.event == "VimResized" then
        term.reset()
      end
      for _, buf in ipairs(visible_buffers()) do
        state[buf].soon.call()
      end
    end,
  })
  -- what changes the column a constant stands in on screen
  api.nvim_create_autocmd("OptionSet", {
    group = global_group,
    pattern = {
      "wrap", "tabstop", "number", "relativenumber", "numberwidth", "signcolumn", "foldcolumn",
      "breakindent", "breakindentopt", "showbreak", "linebreak",
    },
    callback = function()
      for _, buf in ipairs(visible_buffers()) do
        state[buf].soon.call()
      end
    end,
  })
  listener = loader.listen(function(key, kind)
    if kind ~= "thumb" then
      return
    end
    for _, st in pairs(state) do
      if st.urls[key] then
        st.soon.call()
      end
    end
  end)
end

---@param buf integer|nil
function M.enable(buf)
  buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
  if state[buf] then
    return
  end
  setup_global()
  local group = api.nvim_create_augroup("image_preview_inline_" .. buf, { clear = true })
  local st = {
    items = {},
    urls = {},
    group = group,
    soon = util.debounce(40, function()
      render(buf)
    end),
    edited = util.debounce(200, function()
      render(buf)
    end),
  }
  st.on_anim = function()
    if state[buf] == st then
      st.soon.call()
    end
  end
  state[buf] = st
  api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "InsertLeave" }, {
    group = group,
    buffer = buf,
    callback = function()
      st.edited.call()
    end,
  })
  api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
    group = group,
    buffer = buf,
    callback = function()
      M.disable(buf)
    end,
  })
  render(buf)
end

---@param buf integer|nil
function M.disable(buf)
  buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
  local st = state[buf]
  if not st then
    return
  end
  state[buf] = nil
  st.soon.close()
  st.edited.close()
  pcall(api.nvim_del_augroup_by_id, st.group)
  if api.nvim_buf_is_valid(buf) then
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  end
end

---@param buf integer|nil
function M.is_enabled(buf)
  buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
  return state[buf] ~= nil
end

---@param buf integer|nil
function M.toggle(buf)
  if M.is_enabled(buf) then
    M.disable(buf)
  else
    M.enable(buf)
  end
  return M.is_enabled(buf)
end

--- Scan again and retry what failed.
---@param buf integer|nil
function M.refresh(buf)
  buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
  loader.retry_errors()
  player.retry_errors()
  if package.loaded["image_preview.refs"] then
    require("image_preview.refs").reset(buf)
    require("image_preview.index").refresh()
  end
  if state[buf] then
    state[buf].tick = nil
    render(buf)
  end
end

--- Redraw every buffer that has thumbnails on.
function M.redraw_all()
  for buf in pairs(state) do
    render(buf)
  end
end

--- Redraw one buffer soon, if it has thumbnails on.
function M.redraw_soon(buf)
  if state[buf] then
    state[buf].soon.call()
  end
end

function M._state(buf)
  return state[buf]
end

return M
