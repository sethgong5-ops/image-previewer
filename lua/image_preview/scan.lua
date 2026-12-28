-- Finds image references in text. Three layers:
--   1. user resolvers (project specific, e.g. getImg("uuid")), tried first
--   2. the built-in rule: a full http(s) URL that ends in an image extension
--   3. uuid literals, when the project said where its images live (uuid.urls)
-- Everything after this module only ever sees a URL (or the path of a local
-- file, which a resolver may return instead).
local config = require("image_preview.config")
local util = require("image_preview.util")

local M = {}

---@class image_preview.Match
---@field kind "definition"|"reference"  definition: the URL or uuid is written here (this module).
---                        reference: a constant defined elsewhere is used here (refs.lua)
---@field def { file: string, lnum: integer, col: integer }|nil  for a reference: where it is defined
---@field lnum integer     1-based line
---@field col integer      0-based byte column where the match starts
---@field end_col integer  0-based byte column just past the match
---@field text string      matched source text
---@field url string       what the image is loaded from
---@field resolver string  name of the rule that produced it
---@field label string     short name for lists
---@field candidates string[]  URLs to try in order; usually just { url }
---@field key string       identity of the image: the candidates joined
---@field optional boolean true for a uuid: it may not be an image at all, and then nothing is shown
---@field rows integer|nil      how many screen lines high the inline thumbnail may be; nil: inline.rows
---@field max_cols integer|nil  how many cells wide it may be; nil: inline.max_cols
---@field part integer|nil      when one match stands for several images: which of them this is

local MAX_LINE = 4000
-- the most a resolver may ask for as the size of its images, in cells
local MAX_ROWS, MAX_COLS = 100, 297

local function ext_set()
  local set = {}
  for _, e in ipairs(config.options.extensions) do
    set[e:lower()] = true
  end
  return set
end

--- Cut delimiters of the surrounding code off the end of a raw URL match.
local function trim_url(raw)
  local url = raw
  -- an unbalanced ")" or "]" ends the URL: url(https://x/a.png) or [alt](https://x/a.png)
  local depth_p, depth_b = 0, 0
  for i = 1, #url do
    local ch = url:sub(i, i)
    if ch == "(" then
      depth_p = depth_p + 1
    elseif ch == ")" then
      if depth_p == 0 then
        url = url:sub(1, i - 1)
        break
      end
      depth_p = depth_p - 1
    elseif ch == "[" then
      depth_b = depth_b + 1
    elseif ch == "]" then
      if depth_b == 0 then
        url = url:sub(1, i - 1)
        break
      end
      depth_b = depth_b - 1
    end
  end
  url = url:gsub("[%.,;:!%?}]+$", "")
  return url
end

--- Does this URL point at an image, judging by its path?
---@param url string
---@param exts table<string, boolean>
local function is_image_url(url, exts)
  local path = url:gsub("[?#].*$", "")
  local ext = path:match("%.([%a%d]+)$")
  return ext ~= nil and exts[ext:lower()] == true
end

local URL_PATTERN = "https?://[^%s\"'`<>\\]+"

local GENERIC = {
  src = true, href = true, url = true, uri = true, image = true, img = true,
  background = true, poster = true, content = true, default = true, source = true,
  icon = true, value = true, link = true, path = true, http = true, https = true,
  ["background-image"] = true,
}

--- The file name a URL or a path ends in, or nil.
local function file_name(url)
  local path = url:gsub("[?#].*$", "")
  local base = path:match("([^/]+)/*$")
  if base and base ~= "" and not base:match("^https?:$") then
    return base
  end
  return nil
end

--- A short name for an image: the constant or key it is assigned to, else the
--- file name in the URL.
---@param line string
---@param col integer 0-based start of the match
---@param url string
---@param text string
---@param fallback string|nil used instead of the file name in the URL
function M.label(line, col, url, text, fallback)
  local prefix = line:sub(1, col)
  local name
  for id in prefix:gmatch("([%a_$][%w_$%-]*)[\"']?%s*[:=]") do
    name = id
  end
  if name and not GENERIC[name:lower()] then
    return name
  end
  if fallback then
    return fallback
  end
  return file_name(url) or text
end

local function resolver_patterns(r)
  if type(r.pattern) == "table" then
    return r.pattern
  end
  return { r.pattern }
end

local UUID_PATTERN = "%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x"

--- The configured URL templates filled in for one uuid.
---@param id string
---@return string[]
function M.uuid_urls(id)
  local out = {}
  for _, tpl in ipairs((config.options.uuid or {}).urls or {}) do
    if type(tpl) == "string" and tpl:find("{id}", 1, true) then
      out[#out + 1] = (tpl:gsub("{id}", function()
        return id
      end))
    else
      util.warn_once(("uuid.urls: %q has no {id} in it, ignored"):format(tostring(tpl)))
    end
  end
  return out
end

local function overlaps(found, s, e)
  for _, m in ipairs(found) do
    if s < m.end_col and e > m.col then
      return true
    end
  end
  return false
end

--- One image as a resolver names it: a URL (or the path of a local file), or
--- a list of URLs of which the first that has the image is used.
---@return { url: string, candidates: string[]|nil }|nil
local function one_image(v)
  local candidates
  if type(v) == "table" then
    candidates = {}
    for _, u in ipairs(v) do
      if type(u) == "string" and u ~= "" then
        candidates[#candidates + 1] = u
      end
    end
    v = candidates[1]
  end
  if type(v) == "string" and v ~= "" then
    return { url = v, candidates = candidates }
  end
  return nil
end

--- A size in cells that a resolver asked for, or nil when it asked for none.
local function cells(r, name, value, most)
  if value == nil then
    return nil
  end
  if type(value) ~= "number" or value < 1 then
    util.warn_once(("resolver %q: %s must be a number of 1 or more, ignored"):format(tostring(r.name), name))
    return nil
  end
  return math.min(math.floor(value), most)
end

--- Ask a resolver what a match stands for. It may answer with
---   "url"                       one image
---   { "url1", "url2" }          one image: the first of these that has it
---   { images = { ..., ... } }   several images, shown side by side; each of
---                               them is given in one of the two ways above
--- and, in either table, with `rows` and `max_cols`: how big its images are
--- shown inline, in cells, instead of inline.rows and inline.max_cols.
---@return { url: string, candidates: string[]|nil }[] images  none: not an image
---@return integer|nil rows
---@return integer|nil max_cols
local function ask(r, capture, ctx)
  local ok, res = pcall(r.resolve, capture, ctx)
  if not ok then
    util.warn_once(("resolver %q failed: %s"):format(tostring(r.name), tostring(res)))
    return {}
  end
  if type(res) ~= "table" then
    return { one_image(res) }
  end
  local images = {}
  if res.images == nil then
    images[1] = one_image(res)
  elseif type(res.images) == "table" then
    for _, v in ipairs(res.images) do
      images[#images + 1] = one_image(v)
    end
  end
  return images, cells(r, "rows", res.rows, MAX_ROWS), cells(r, "max_cols", res.max_cols, MAX_COLS)
end

--- Layer 1: what the project's resolvers find in the line. Every place a
--- resolver's pattern matches is handed to its resolve().
local function find_resolved(found, line, lnum, file)
  for _, r in ipairs(config.options.resolvers) do
    for _, pat in ipairs(resolver_patterns(r)) do
      local init = 1
      while init <= #line do
        -- string.find gives: start, end, then the captures
        local res = { pcall(string.find, line, pat, init) }
        if not res[1] then
          util.warn_once(("resolver %q has a bad pattern: %s"):format(tostring(r.name), tostring(res[2])))
          break
        end
        local s, e = res[2], res[3]
        if not s then
          break
        end
        if e < s then
          -- empty match, move on
          init = s + 1
        else
          local captures = {}
          for i = 4, #res do
            if type(res[i]) == "string" then
              captures[#captures + 1] = res[i]
            end
          end
          local capture = captures[1] or line:sub(s, e)
          if not overlaps(found, s - 1, e) then
            local ctx = { file = file, line = line, lnum = lnum, captures = captures }
            local images, rows, max_cols = ask(r, capture, ctx)
            -- one record for each image: the views show as many as they get
            for i, image in ipairs(images) do
              found[#found + 1] = {
                lnum = lnum,
                col = s - 1,
                end_col = e,
                text = line:sub(s, e),
                url = image.url,
                candidates = image.candidates,
                resolver = r.name or "resolver",
                rows = rows,
                max_cols = max_cols,
                part = #images > 1 and i or nil,
              }
            end
          end
          init = e + 1
        end
      end
    end
  end
end

--- Layer 2, built in: a full http(s) URL that ends in an image extension.
local function find_urls(found, line, lnum)
  if not line:find("http", 1, true) then
    return
  end
  local exts = ext_set()
  local init = 1
  while true do
    local s, e = line:find(URL_PATTERN, init)
    if not s then
      break
    end
    local url = trim_url(line:sub(s, e))
    local ue = s + #url - 1
    if #url > 10 and is_image_url(url, exts) and not overlaps(found, s - 1, ue) then
      found[#found + 1] = { lnum = lnum, col = s - 1, end_col = ue, text = url, url = url, resolver = "url" }
    end
    init = e + 1
  end
end

--- Layer 3, built in: uuid literals, when the project configured where its
--- images live (uuid.urls). Whether a uuid really is an image is only known
--- once a server was asked, hence `optional`.
local function find_uuids(found, line, lnum)
  if #((config.options.uuid or {}).urls or {}) == 0 or not line:find("%x%-%x") then
    return
  end
  local init = 1
  while true do
    local s, e = line:find(UUID_PATTERN, init)
    if not s then
      break
    end
    local before, after = line:sub(s - 1, s - 1), line:sub(e + 1, e + 1)
    -- a whole token, not the middle of a longer id
    if not before:match("[%w%-]") and not after:match("[%w%-]") and not overlaps(found, s - 1, e) then
      local id = line:sub(s, e)
      local candidates = M.uuid_urls(id)
      if #candidates > 0 then
        found[#found + 1] = {
          lnum = lnum,
          col = s - 1,
          end_col = e,
          text = id,
          url = candidates[1],
          candidates = candidates,
          optional = true,
          resolver = "uuid",
        }
      end
    end
    init = e + 1
  end
end

--- Scan one line. The three layers run in this order, and a later one leaves
--- alone what an earlier one has already claimed.
---@param line string
---@param lnum integer
---@param file string|nil
---@return image_preview.Match[]
function M.scan_line(line, lnum, file)
  local found = {}
  if #line > MAX_LINE then
    return found
  end

  find_resolved(found, line, lnum, file)
  find_urls(found, line, lnum)
  find_uuids(found, line, lnum)

  -- from left to right; the images of one match in the order they were given
  table.sort(found, function(a, b)
    if a.col ~= b.col then
      return a.col < b.col
    end
    return (a.part or 0) < (b.part or 0)
  end)
  for _, m in ipairs(found) do
    m.kind = "definition"
    m.candidates = m.candidates or { m.url }
    m.key = table.concat(m.candidates, "\n")
    m.optional = m.optional == true
    if m.part then
      -- the images of one match share everything but their file: that tells them apart
      m.label = file_name(m.url) or m.text
    else
      m.label = M.label(line, m.col, m.url, m.text, m.resolver == "uuid" and m.text:sub(1, 8) or nil)
    end
  end
  return found
end

--- Scan a list of lines. Returns matches grouped by line, in order.
---@param lines string[]
---@param file string|nil
---@return { lnum: integer, matches: image_preview.Match[] }[]
function M.scan_lines(lines, file)
  local out = {}
  for i, line in ipairs(lines) do
    -- cheap pre-check is not possible with user patterns, so every line is tried
    local ms = M.scan_line(line, i, file)
    if #ms > 0 then
      out[#out + 1] = { lnum = i, matches = ms }
    end
  end
  return out
end

--- Scan the text of a whole file. Same result as scan_lines, but lines that
--- cannot hold a match are not looked at, which matters when thousands of
--- files are read. Also returns the lines, or nil when nothing was found.
---@param text string
---@param file string|nil
---@return { lnum: integer, matches: image_preview.Match[] }[] items, string[]|nil lines
function M.scan_text(text, file)
  local triggers = { "https?://" }
  if #((config.options.uuid or {}).urls or {}) > 0 then
    triggers[#triggers + 1] = UUID_PATTERN
  end
  local every_line = false
  for _, r in ipairs(config.options.resolvers) do
    for _, pat in ipairs(resolver_patterns(r)) do
      if type(pat) ~= "string" or pat:sub(1, 1) == "^" then
        every_line = true -- anchored to the start of a line: cannot be searched for in the whole text
      else
        triggers[#triggers + 1] = pat
      end
    end
  end

  local hits = {}
  if not every_line then
    for _, pat in ipairs(triggers) do
      local init = 1
      while init <= #text do
        local ok, s = pcall(string.find, text, pat, init)
        if not ok or not s then
          break
        end
        hits[#hits + 1] = s
        -- the rest of this line is scanned anyway
        init = (text:find("\n", s, true) or #text) + 1
      end
    end
    if #hits == 0 then
      return {}, nil
    end
    table.sort(hits)
  end

  local lines = vim.split(text, "\n", { plain = true })
  local out = {}
  if every_line then
    for i, l in ipairs(lines) do
      if l:sub(-1) == "\r" then
        lines[i] = l:sub(1, -2)
      end
    end
    return M.scan_lines(lines, file), lines
  end
  local h, pos = 1, 1
  for i, l in ipairs(lines) do
    local next_pos = pos + #l + 1
    if l:sub(-1) == "\r" then
      l = l:sub(1, -2)
      lines[i] = l
    end
    if hits[h] and hits[h] < next_pos then
      while hits[h] and hits[h] < next_pos do
        h = h + 1
      end
      local ms = M.scan_line(l, i, file)
      if #ms > 0 then
        out[#out + 1] = { lnum = i, matches = ms }
      end
    end
    pos = next_pos
  end
  return out, lines
end

--- Register a resolver, replacing one with the same name.
---@param r image_preview.Resolver
function M.add_resolver(r)
  assert(type(r) == "table", "resolver: expected a table")
  assert(type(r.name) == "string", "resolver.name: expected a string")
  assert(type(r.pattern) == "string" or type(r.pattern) == "table", "resolver.pattern: expected a Lua pattern or a list of them")
  assert(type(r.resolve) == "function", "resolver.resolve: expected a function")
  r._added = true
  config.revision = config.revision + 1
  local list = config.options.resolvers
  for i, old in ipairs(list) do
    if old.name == r.name then
      list[i] = r
      return
    end
  end
  list[#list + 1] = r
end

function M.remove_resolver(name)
  config.revision = config.revision + 1
  local list = config.options.resolvers
  for i = #list, 1, -1 do
    if list[i].name == name then
      table.remove(list, i)
    end
  end
end

return M
