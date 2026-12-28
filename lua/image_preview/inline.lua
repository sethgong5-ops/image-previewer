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

-- ---------------------------------------------------------------------------
-- Drawing. render() goes through four steps:
--   1. rescan            find the images in the buffer's text, if it changed
--   2. with_references   add what other sources know about this buffer
--   3. picture_rows      for each line, the virtual lines to put under it
--      (text_row when the terminal cannot draw pictures)
--   4. one extmark per line holds those virtual lines
-- ---------------------------------------------------------------------------

--- Step 1. Find the images in the buffer's text. Nothing to do while neither
--- the text nor the configuration has changed since the last time.
local function rescan(buf, st)
  local tick = api.nvim_buf_get_changedtick(buf)
  if st.tick == tick and st.rev == config.revision then
    return
  end
  st.items = {}
  st.urls = {}
  local max_lines = config.options.inline.max_lines
  if api.nvim_buf_line_count(buf) <= max_lines then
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
    util.warn_once(("buffer has more than %d lines, not scanned"):format(max_lines))
  end
  st.tick = tick
  st.rev = config.revision
end

--- What the providers know about this buffer: records by line number.
---@return table<integer, image_preview.Match[]>
local function ask_providers(buf, ranges)
  local function news()
    if state[buf] then
      state[buf].soon.call()
    end
  end
  local extra = {}
  for _, provider in ipairs(providers) do
    local ok, res = pcall(provider, buf, ranges, news)
    if ok and type(res) == "table" then
      for lnum, records in pairs(res) do
        extra[lnum] = extra[lnum] or {}
        vim.list_extend(extra[lnum], records)
      end
    elseif not ok then
      util.warn_once(tostring(res))
    end
  end
  return extra
end

--- Step 2. The buffer's own items together with the providers' records
--- (references). The buffer's own list is copied, not changed: it stays
--- until the text changes, while references come and go.
local function with_references(buf, st, ranges)
  local extra = ask_providers(buf, ranges)
  if not next(extra) then
    return st.items
  end
  local items = {}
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
  return items
end

--- A short note beside an image, as a block: the text in the first row.
local function note_block(text, rows)
  local blank = { string.rep(" ", util.width(text)) }
  local out = {}
  for r = 1, rows do
    out[r] = r == 1 and { text, "Comment" } or blank
  end
  return out
end

--- What stands beside a picture: the size of the original, in pixels and in
--- bytes, one under the other (in one row when there is only one).
local function info_block(image, rows)
  local o = image.orig
  local texts = {}
  if o.width and o.height then
    texts[#texts + 1] = ("%d×%d"):format(o.width, o.height)
  end
  texts[#texts + 1] = util.human_size(o.bytes)
  if #texts > rows then
    texts = { table.concat(texts, " · ") }
  end
  local width = 0
  for _, t in ipairs(texts) do
    width = math.max(width, util.width(t))
  end
  local out = {}
  for r = 1, rows do
    out[r] = texts[r] and { util.pad(texts[r], width), "Comment" } or { string.rep(" ", width) }
  end
  return out
end

--- Step 3, without pictures (the terminal cannot draw them): one line that
--- names the images.
local function text_row(item, indent)
  local names = {}
  for _, m in ipairs(item.matches) do
    -- without pictures we do not go and ask whether a uuid is an image
    if not m.optional or loader.expected(m) then
      names[#names + 1] = "▨ " .. m.label .. (m.more and (" +%d"):format(m.more) or "")
    end
  end
  if #names == 0 then
    return {}
  end
  return { { indent or { "" }, { table.concat(names, "  "), "Comment" } } }
end

--- The blocks of one image, added to `blocks`: the picture, the size of the
--- original, then a note when it is an animation, then "+N" when it stands
--- for a group. `pass` holds what one render() shares between all lines.
---@return boolean|nil drawn  a picture, or the room for one, is among them
local function add_blocks(pass, item, m, blocks)
  local st, opts = pass.st, pass.opts
  -- How big this image may get: what its resolver said, else the usual
  -- size. Only an image with a size of its own is loaded for that size.
  local rows, max_cols = m.rows or opts.rows, m.max_cols or opts.max_cols
  local size = (m.rows or m.max_cols) and { cols = max_cols, rows = rows } or nil
  -- near a window: load it. Elsewhere: only use what happens to be there
  local want = in_ranges(pass.ranges, item.lnum)
  local entry = want and loader.get(m, "thumb", size) or loader.peek(m, "thumb", size)
  local ready = entry ~= nil and entry.status == "ready"

  pass.nth[m.key] = (pass.nth[m.key] or 0) + 1
  if want and ready then
    -- once for each place the image stands in, however often it is redrawn
    local where = { buf = pass.buf, file = pass.file ~= "" and pass.file or nil, lnum = item.lnum }
    loader.announce(st.fired, m.key .. "\n" .. pass.nth[m.key], entry.image, where)
  end

  -- Animations play while their line is in a window (the margin around it
  -- does not count: what is not seen need not move).
  local moves = ready and entry.image.anim or nil
  local anim_hl, anim_status
  if moves and want and in_ranges(pass.seen, item.lnum) and player.playable(entry.image) then
    local c, r = loader.fit(entry.image, max_cols, rows)
    pass.moving[player.key(entry.image, "thumb", c, r)] = true
    anim_hl, anim_status = player.want(entry.image, "thumb", c, r, st.on_anim)
  end

  local b, drawn = block(m, entry, rows, max_cols, want, pass.held, anim_hl)
  if b then
    blocks[#blocks + 1] = b
  end
  if ready and b and opts.info ~= false and not m.group then
    -- not for the images of a group: several of those stand in one row
    blocks[#blocks + 1] = info_block(entry.image, rows)
  end
  if moves and b then
    -- says that this one is an animation and how many frames it has;
    -- the other sign when it cannot play (turned off, no room, frames
    -- could not be made)
    local stays = not player.playable(entry.image) or anim_status == "full" or anim_status == "failed"
    blocks[#blocks + 1] = note_block(("%s %d"):format(stays and "⏸" or "▶", moves.frames), rows)
  end
  if m.more then
    -- a group of images of which only the first few are shown
    blocks[#blocks + 1] = note_block(("+%d"):format(m.more), rows)
  end
  return b and drawn
end

--- Step 3, with pictures: the blocks of all images of the line side by side,
--- cut into rows.
local function picture_rows(pass, item, indent)
  local blocks = {}
  local any_drawn = false
  for _, m in ipairs(item.matches) do
    any_drawn = add_blocks(pass, item, m, blocks) or any_drawn
  end
  -- The tallest block decides how many rows the line gets: images may come
  -- in different sizes. A line whose images all failed only needs one row
  -- for the message, and a line with nothing to show needs none.
  local rows = 0
  for _, b in ipairs(blocks) do
    rows = math.max(rows, any_drawn and #b or 1)
  end
  local virt_lines = {}
  for r = 1, rows do
    local chunks = {}
    if indent then
      chunks[1] = indent
    end
    for i, b in ipairs(blocks) do
      if i > 1 then
        chunks[#chunks + 1] = { " " }
      end
      -- below a block that is shorter than the line: room as wide as it is
      chunks[#chunks + 1] = b[r] or { string.rep(" ", util.width(b[1][1])) }
    end
    virt_lines[r] = chunks
  end
  return virt_lines
end

local function render(buf)
  local st = state[buf]
  if not st or not api.nvim_buf_is_valid(buf) then
    return
  end

  rescan(buf, st)
  local ranges = wanted_ranges(buf)
  local items = with_references(buf, st, ranges)
  table.sort(items, function(a, b)
    return a.lnum < b.lnum
  end)

  -- The old marks go before the window is asked for its lines once more
  -- (`seen` below). The order matters: asking makes Neovim work out the
  -- window's layout again, and where the window ends up after scrolling
  -- depends on whether the marks were still there at that moment.
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)

  local pass = {
    buf = buf,
    st = st,
    opts = config.options.inline,
    file = api.nvim_buf_get_name(buf),
    ranges = ranges, -- lines near a window: their images are loaded
    seen = wanted_ranges(buf, 0), -- lines in a window: their animations play
    held = {}, -- the images this buffer has on screen (see images.add_holder)
    moving = {}, -- the animations this buffer has on screen (see player.add_holder)
    nth = {}, -- how often each image has come up so far
  }
  st.held = pass.held
  st.moving = pass.moving
  st.fired = st.fired or {}

  local draw = term.enabled()
  for _, item in ipairs(items) do
    local indent = item.indent > 0 and { string.rep(" ", item.indent) } or nil
    local virt_lines = draw and picture_rows(pass, item, indent) or text_row(item, indent)
    -- Step 4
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

-- One switch for all buffers: while it is on, every buffer that holds a
-- file gets thumbnails as soon as a window shows it.
local everywhere = false

--- Does the switch apply to this buffer? Only to ordinary buffers: not to
--- the tree, a terminal, help, the quickfix list and the like.
local function ordinary(buf)
  return api.nvim_buf_is_valid(buf) and api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == ""
end

local function setup_global()
  if global_group then
    return
  end
  global_group = api.nvim_create_augroup("image_preview_inline", { clear = true })
  -- FocusGained: back from another program, which may have changed an image file
  api.nvim_create_autocmd({ "WinScrolled", "BufWinEnter", "VimResized", "FocusGained" }, {
    group = global_group,
    callback = function(ev)
      if ev.event == "VimResized" then
        term.reset()
      end
      if ev.event == "BufWinEnter" and everywhere and not state[ev.buf] then
        -- a moment later: a plugin that opens a window of its own (the tree
        -- does) has said by then what kind of buffer it is
        local buf = ev.buf
        vim.schedule(function()
          if everywhere and not state[buf] and ordinary(buf) and #vim.fn.win_findbuf(buf) > 0 then
            M.enable(buf)
          end
        end)
      end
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

--- The switch for all buffers. On: every file buffer a window shows now
--- gets thumbnails, and so does every one shown later. Off: none has.
---@param on boolean
function M.set_everywhere(on)
  everywhere = on and true or false
  if everywhere then
    setup_global()
    for _, win in ipairs(api.nvim_list_wins()) do
      local buf = api.nvim_win_get_buf(win)
      if not state[buf] and ordinary(buf) then
        M.enable(buf)
      end
    end
  else
    for _, buf in ipairs(vim.tbl_keys(state)) do
      M.disable(buf)
    end
  end
  return everywhere
end

function M.is_everywhere()
  return everywhere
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
