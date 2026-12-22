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

-- at most this many animations on one line play at the same time
local MAX_PLAYING = 4

local function leading_width(line)
  local ws = line:match("^%s*") or ""
  return vim.fn.strdisplaywidth(ws)
end

--- Lines of `buf` that are on screen in some window, widened by the margin.
local function wanted_ranges(buf)
  local margin = config.options.inline.margin
  local ranges = {}
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if api.nvim_win_is_valid(win) then
      local top = vim.fn.line("w0", win)
      local bot = vim.fn.line("w$", win)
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
local function block(match, entry, rows, max_cols, want, held, playing)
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
    local hl = playing and playing.hl or p.hl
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
  -- Animations play on the cursor's line, in the window the cursor is in.
  local play_lnum = draw and config.options.animation.enabled ~= false and api.nvim_get_current_buf() == buf and api.nvim_win_get_cursor(0)[1] or nil
  local was_playing = st.playing or {}
  local playing, playing_n = {}, 0
  st.anim_lines = {}
  local file = api.nvim_buf_get_name(buf)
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
        local handle
        if moves then
          st.anim_lines[item.lnum] = true
          if want and item.lnum == play_lnum and playing_n < MAX_PLAYING and player.playable(entry.image) then
            local place = m.key .. "\n" .. nth[m.key]
            handle = was_playing[place]
            if not handle or handle.stopped then
              local cols, rows = loader.fit(entry.image, opts.max_cols, opts.rows)
              handle = player.play(entry.image, "thumb", cols, rows, function()
                if state[buf] then
                  state[buf].soon.call()
                end
              end)
            end
            if handle then
              playing[place] = handle
              playing_n = playing_n + 1
            end
          end
        end
        local b, drawn = block(m, entry, opts.rows, opts.max_cols, want, held, handle)
        if b then
          blocks[#blocks + 1] = b
          any_drawn = any_drawn or drawn
        end
        if moves and b then
          -- says that this one moves, and how many frames it has
          local text = ("▶ %d"):format(moves.frames)
          local mark = {}
          for r = 1, opts.rows do
            mark[r] = r == 1 and { text, "Comment" } or { string.rep(" ", util.width(text)) }
          end
          blocks[#blocks + 1] = mark
        end
        if m.more then
          -- a group of images of which only the first few are shown
          local text = ("+%d"):format(m.more)
          local rest = {}
          for r = 1, opts.rows do
            rest[r] = r == 1 and { text, "Comment" } or { string.rep(" ", #text) }
          end
          blocks[#blocks + 1] = rest
        end
      end
      -- a line whose images all failed only needs one row for the message,
      -- and a line with nothing to show needs none
      local rows = (#blocks == 0 and 0) or (any_drawn and opts.rows or 1)
      for r = 1, rows do
        local chunks = {}
        if indent then
          chunks[1] = indent
        end
        for i, b in ipairs(blocks) do
          if i > 1 then
            chunks[#chunks + 1] = { " " }
          end
          chunks[#chunks + 1] = b[r]
        end
        virt_lines[r] = chunks
      end
    end
    if #virt_lines > 0 then
      api.nvim_buf_set_extmark(buf, ns, item.lnum - 1, 0, { virt_lines = virt_lines })
    end
  end

  -- what played before and should not any more (the cursor left its line)
  for place, handle in pairs(was_playing) do
    if playing[place] ~= handle then
      player.stop(handle)
    end
  end
  st.playing = playing
  st.seen_lnum = play_lnum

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
  -- an animation plays while the cursor is on its line
  api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "WinEnter", "BufEnter" }, {
    group = global_group,
    callback = function()
      local cur = api.nvim_get_current_buf()
      for buf, st in pairs(state) do
        if #vim.fn.win_findbuf(buf) == 0 then
          -- not in any window any more: nothing of it is drawn again, so stop here
          for _, handle in pairs(st.playing or {}) do
            player.stop(handle)
          end
          st.playing, st.seen_lnum = {}, nil
        else
          local lnum = buf == cur and api.nvim_win_get_cursor(0)[1] or nil
          if st.seen_lnum ~= lnum then
            st.seen_lnum = lnum
            if next(st.playing or {}) or (lnum and st.anim_lines and st.anim_lines[lnum]) then
              st.soon.call()
            end
          end
        end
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
  for _, handle in pairs(st.playing or {}) do
    player.stop(handle)
  end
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
