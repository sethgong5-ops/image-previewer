-- References: places where a file *uses* an image that is defined somewhere
-- else, such as <img src={IMAGES.hero} /> in a .tsx file while the URL (or
-- uuid) is written in constants.ts.
--
-- scan.lua finds definitions by reading text; defs.lua gives them names;
-- index.lua knows the names of the whole project. This module reads one
-- file's text for the names it imports (or defines itself) and where it uses
-- them, and asks the index which images those are. It produces the same kind
-- of record as scan.lua, marked kind = "reference" and carrying where the
-- definition is. Views only read records.
--
-- All of this works on text. With the option `lsp = true`, what is on screen
-- is also checked with the language server attached to the buffer
-- (textDocument/definition), which knows things text cannot: a local variable
-- that hides an import, path aliases, and so on. Without that option no
-- language server is asked anything.
local config = require("image_preview.config")
local defs = require("image_preview.defs")
local index = require("image_preview.index")
local usage = require("image_preview.usage")
local util = require("image_preview.util")

local api = vim.api
local uv = util.uv
local M = {}

local IDENT = "[%a_$][%w_$]*"

-- reading the text is usage.lua's job; kept here under the old names too
M.parse, M.uses = usage.parse, usage.uses

--- Line and 0-based byte column of a byte position.
local function line_col(text, pos)
  local lnum, ls = 1, 1
  while true do
    local nl = text:find("\n", ls, true)
    if not nl or nl >= pos then
      break
    end
    ls, lnum = nl + 1, lnum + 1
  end
  return lnum, pos - ls
end

-- ---------------------------------------------------------------------------
-- optional: checking with the language server
-- ---------------------------------------------------------------------------

--- Column as the server counts it, from a byte column.
local function to_character(line, byte_col, encoding)
  if encoding == "utf-8" then
    return byte_col
  end
  local n = 0
  for i = 1, math.min(byte_col, #line) do
    local b = line:byte(i)
    if b < 0x80 or b >= 0xC0 then
      n = n + ((encoding ~= "utf-32" and b >= 0xF0) and 2 or 1)
    end
  end
  return n
end

--- Byte column from a column as the server counts it.
local function to_byte(line, character, encoding)
  if encoding == "utf-8" then
    return math.min(character, #line)
  end
  local n, i = 0, 1
  while i <= #line and n < character do
    local b = line:byte(i)
    local len = (b < 0x80 and 1) or (b < 0xE0 and 2) or (b < 0xF0 and 3) or 4
    n = n + ((encoding ~= "utf-32" and len == 4) and 2 or 1)
    i = i + len
  end
  return i - 1
end

M._to_character, M._to_byte = to_character, to_byte

--- A client attached to the buffer that can answer "where is this defined".
local function client_for(buf)
  local get = vim.lsp.get_clients or vim.lsp.get_active_clients
  for _, client in ipairs(get({ bufnr = buf })) do
    local caps = client.server_capabilities
    if caps and caps.definitionProvider then
      return client
    end
  end
  return nil
end

local colon_calls = vim.fn.has("nvim-0.11") == 1

local function definition(client, buf, lnum, col, cb)
  local line = api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""
  local encoding = client.offset_encoding or "utf-16"
  local params = {
    textDocument = { uri = vim.uri_from_bufnr(buf) },
    position = { line = lnum - 1, character = to_character(line, col, encoding) },
  }
  local function handler(err, result)
    vim.schedule(function()
      cb(err, result, encoding)
    end)
  end
  local ok
  if colon_calls then
    ok = pcall(client.request, client, "textDocument/definition", params, handler, buf)
  else
    ok = pcall(client.request, "textDocument/definition", params, handler, buf)
  end
  if not ok then
    cb("request failed")
  end
end

local function file_text(path)
  local b = vim.fn.bufnr(path)
  if b > 0 and api.nvim_buf_is_loaded(b) then
    return table.concat(api.nvim_buf_get_lines(b, 0, -1, false), "\n")
  end
  return util.read_file(path)
end

--- Something that changes when the file's text changes.
local function stamp(path)
  local b = vim.fn.bufnr(path)
  if b > 0 and api.nvim_buf_is_loaded(b) then
    return "b" .. api.nvim_buf_get_changedtick(b)
  end
  local st = uv.fs_stat(path)
  return st and ("%d.%d.%d"):format(st.mtime.sec, st.mtime.nsec or 0, st.size) or "gone"
end

--- The images that the name written at this place of a file stands for.
---@return image_preview.Match[]
local function images_at(path, lnum, start_char, encoding)
  local text = file_text(path)
  if not text then
    return {}
  end
  local items, _, anchors = defs.of_text(text, path)
  for _, item in ipairs(items) do
    for _, m in ipairs(item.matches) do
      m.file = path
    end
  end
  local at = anchors[lnum]
  if not at then
    return {}
  end
  local only, n = nil, 0
  for _, list in pairs(at) do
    only, n = list, n + 1
  end
  if n == 1 then
    return only
  end
  -- several names on one line: read which one was meant
  local line = vim.split(text, "\n", { plain = true })[lnum] or ""
  local name = line:match("^[\"']?([%w_$%-]+)", to_byte(line, start_char, encoding) + 1)
  return (name and at[name]) or (line:match("^%s*export%s+default") and at.default) or {}
end

local RETRY_MS = { 1000, 3000, 8000 }
M._retry_ms = RETRY_MS

local buffers = {} ---@type table<integer, table>

---@class image_preview.Check   the server's word on one use
---@field status "pending"|"done"
---@field settled boolean        an answer that can be relied on has arrived
---@field defs image_preview.Match[]|nil
---@field file string|nil
---@field stamp string|nil

local function check(buf, client, st, key, lnum, col, notify)
  local entry = st.checks[key]
  if entry and entry.settled and entry.stamp ~= stamp(entry.file) then
    entry = nil -- the defining file changed: ask again
  end
  if entry then
    return entry
  end
  entry = { status = "pending", settled = false }
  st.checks[key] = entry
  definition(client, buf, lnum, col, function(err, result, encoding)
    local now = buffers[buf]
    if not now or now.checks[key] ~= entry then
      return -- the buffer went away, or was reset meanwhile
    end
    local loc
    if not err and type(result) == "table" then
      loc = (result.uri or result.targetUri) and result or result[1]
    end
    local uri = loc and (loc.targetUri or loc.uri)
    local range = loc and (loc.targetSelectionRange or loc.range)
    entry.status = "done"
    if uri and range then
      local path = vim.uri_to_fname(uri)
      local here = uv.fs_realpath(path) == uv.fs_realpath(api.nvim_buf_get_name(buf))
      -- While a TypeScript server is still loading the project it answers
      -- with the import line of the same file. That is "not known yet".
      if not (here and now.skip_lines[range.start.line + 1]) then
        entry.settled = true
        entry.file = path
        entry.stamp = stamp(path)
        entry.defs = images_at(path, range.start.line + 1, range.start.character, encoding)
        return notify()
      end
    end
    local tries = (now.tries[key] or 0) + 1
    now.tries[key] = tries
    local delay = RETRY_MS[tries]
    if delay then
      vim.defer_fn(function()
        local s = buffers[buf]
        if s and s.checks[key] == entry then
          s.checks[key] = nil
          notify()
        end
      end, delay)
    end
  end)
  return entry
end

-- ---------------------------------------------------------------------------
-- records for a buffer
-- ---------------------------------------------------------------------------

-- IMAGES[key], Object.values(IMAGES): which image is meant is not known, so
-- the first few of the group are shown and the rest counted
local GROUP_SHOWN = 3

index.listen(function(idx)
  for _, st in pairs(buffers) do
    if st.idx == idx and st.notify then
      st.notify()
    end
  end
end)

local function read(buf, st, idx, file, with_lsp)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local text = table.concat(lines, "\n")
  local parsed = M.parse(text)
  local items, own = defs.of_text(text, file)
  for _, item in ipairs(items) do
    for _, m in ipairs(item.matches) do
      m.file = file
    end
  end
  local names = index.wanted_names(idx, parsed, own, with_lsp)
  local by_line = {}
  for _, use in ipairs(M.uses(text, parsed, names)) do
    use.defs = index.resolve(idx, file, parsed, own, use)
    if with_lsp or #use.defs > 0 then
      local t = parsed.taken[use.name]
      if t then
        use.ask_lnum, use.ask_col = line_col(text, t.key_pos) -- ask where it was taken out of the object
        use.check_key = ("%s@%d"):format(use.expr, t.key_pos)
      else
        use.ask_lnum, use.ask_col = line_col(text, use.ask)
        use.check_key = use.expr
      end
      by_line[use.lnum] = by_line[use.lnum] or {}
      table.insert(by_line[use.lnum], use)
    end
  end
  local skip_lines = {}
  for _, span in ipairs(parsed.spans) do
    local first = line_col(text, span[1])
    local last = line_col(text, span[2])
    for l = first, last do
      skip_lines[l] = true
    end
  end
  st.by_line, st.skip_lines = by_line, skip_lines
end

--- Records for the uses of images defined elsewhere, on the lines of `ranges`.
--- `notify` is called when something that changes the picture has arrived
--- (the index is ready, a file was saved, the language server answered).
---@param buf integer
---@param ranges { [1]: integer, [2]: integer }[]
---@param notify fun()
---@return table<integer, image_preview.Match[]>  by line number
function M.provide(buf, ranges, notify)
  if config.options.references == false or #ranges == 0 then
    return {}
  end
  local file = api.nvim_buf_get_name(buf)
  if file == "" or vim.bo[buf].buftype ~= "" then
    return {}
  end
  if api.nvim_buf_line_count(buf) > config.options.inline.max_lines then
    return {}
  end
  local with_lsp = config.options.lsp == true
  local client = with_lsp and client_for(buf) or nil
  local idx = index.for_file(file)

  local st = buffers[buf]
  if not st then
    st = { checks = {}, tries = {} }
    buffers[buf] = st
  end
  st.notify, st.idx = notify, idx
  local tick = api.nvim_buf_get_changedtick(buf)
  if st.tick ~= tick or st.rev ~= idx.rev or st.crev ~= config.revision or st.with_lsp ~= with_lsp then
    read(buf, st, idx, file, with_lsp)
    st.tick, st.rev, st.crev, st.with_lsp = tick, idx.rev, config.revision, with_lsp
  end

  local out = {}
  local seen_line = {}
  for _, r in ipairs(ranges) do
    for lnum = math.max(1, r[1]), r[2] do
      local uses = not seen_line[lnum] and st.by_line[lnum]
      seen_line[lnum] = true
      for _, use in ipairs(uses or {}) do
        local found = use.defs
        if client then
          local c = check(buf, client, st, use.check_key, use.ask_lnum, use.ask_col, notify)
          if c.settled then
            -- The server knows better than the text which constant is
            -- meant. But it was asked about a name, and the text may go on
            -- from there (LIST[1], MAP.get("hero")): when the text's
            -- answer lies within the server's, the text's is the finer one.
            local known = {}
            for _, m in ipairs(c.defs) do
              known[("%s:%d:%d"):format(m.file, m.lnum, m.col)] = true
            end
            local within = #found > 0
            for _, m in ipairs(found) do
              within = within and known[("%s:%d:%d"):format(m.file, m.lnum, m.col)] == true
            end
            if not within then
              found = c.defs
            end
          end
        end
        local list = out[lnum] or {}
        local shown = math.min(#found, GROUP_SHOWN)
        for i = 1, shown do
          local m = found[i]
          local dup = m.file == file and m.lnum == lnum -- the definition itself is on this line
          for _, other in ipairs(list) do
            dup = dup or other.key == m.key
          end
          if not dup then
            list[#list + 1] = {
              kind = "reference",
              lnum = lnum,
              col = use.col,
              end_col = use.end_col,
              text = use.expr,
              label = #found > 1 and (m.path ~= "" and m.path or m.label) or use.expr,
              url = m.url,
              candidates = m.candidates,
              key = m.key,
              optional = m.optional,
              resolver = m.resolver,
              rows = m.rows, -- the size its resolver gave it, if any
              max_cols = m.max_cols,
              def = { file = m.file, lnum = m.lnum, col = m.col },
              group = #found > 1 and #found or nil,
              more = (i == shown and #found > shown) and (#found - shown) or nil,
            }
          end
        end
        if #list > 0 then
          out[lnum] = list
        end
      end
    end
  end
  return out
end

--- The uses on a line of a buffer, each with the images it stands for.
---@param buf integer
---@param lnum integer
---@return { expr: string, defs: image_preview.Match[] }[]
function M.uses_at(buf, lnum)
  M.provide(buf, { { lnum, lnum } }, function() end)
  local st = buffers[buf]
  local out = {}
  for _, use in ipairs(st and st.by_line and st.by_line[lnum] or {}) do
    local found = use.defs
    local c = st.checks[use.check_key]
    if c and c.settled and #c.defs > 0 then
      found = c.defs
    end
    if #found > 0 then
      out[#out + 1] = { expr = use.expr, defs = found }
    end
  end
  return out
end

--- What the language server said about the uses in a buffer (for tests).
function M._checks(buf)
  return buffers[buf] and buffers[buf].checks or {}
end

--- Forget what was found for a buffer (all buffers when nil), so it is
--- worked out and asked again.
function M.reset(buf)
  if buf then
    buffers[buf] = nil
  else
    for b in pairs(buffers) do
      buffers[b] = nil
    end
  end
end

return M
