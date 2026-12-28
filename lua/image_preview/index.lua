-- The name index of a project: which constants hold images, in which file,
-- and which files use them.
--
-- It is built from text alone, by reading the files of the project in small
-- slices so Neovim stays responsive. Two passes:
--
--   1. names: for every file its definitions (scan.lua + defs.lua), the
--      other names it exports them under, and what it imports. This is all
--      the inline view needs.
--   2. uses: for every file that imports one of those names, where it uses
--      it. Only the directory tree needs this, so it runs when asked for.
--
-- The result is kept in one cache file per project. On the next start only
-- files whose modification time or size changed are read again.
local config = require("image_preview.config")
local defs = require("image_preview.defs")
local files = require("image_preview.files")
local usage = require("image_preview.usage")
local util = require("image_preview.util")

local uv = util.uv
local M = {}

local IDENT = "[%a_$][%w_$]*"
local FORMAT = 2 -- of the cache file; raise it when the layout changes
local SLICE_NS = 10e6
local NO_PARSE = { imports = {}, taken = {}, spans = {} }

---@class image_preview.IndexFile
---@field stamp string
---@field defs image_preview.Match[]                 definitions, in file order (each has .file, .root, .path)
---@field roots table<string, image_preview.Root>    the constants that hold them
---@field aliases table<string, { name: string, from: string|nil }>
---@field default string|nil
---@field parsed image_preview.Parsed|nil            what the file imports
---@field uses table[]|nil                           where it uses images defined elsewhere; nil = not looked at yet

---@class image_preview.Index
---@field root string
---@field status "building"|"ready"   ready: the names are known
---@field uses_ready boolean          the uses are known too
---@field rev integer                 goes up whenever the contents change
---@field files table<string, image_preview.IndexFile>
---@field roots table<string, table<string, image_preview.Root>>   name → file → the constant
---@field aliases table<string, { file: string, name: string, from: string|nil }[]>
---@field defaults table<string, image_preview.Root>   file → what it exports as default
---@field stats table

local indexes = {} ---@type table<string, image_preview.Index>
local listeners = {}

function M.listen(fn)
  listeners[#listeners + 1] = fn
end

local function notify(idx)
  for _, fn in ipairs(listeners) do
    pcall(fn, idx)
  end
end

-- ---------------------------------------------------------------------------
-- one file
-- ---------------------------------------------------------------------------

local KEYWORD = { ["function"] = true, class = true, async = true, new = true, await = true, abstract = true, enum = true, interface = true, type = true }

--- Other names a file gives to things: `export { A as B } from "./x"`,
--- `export { A as B }`, `export default A`.
---@param text string
---@return table<string, { name: string, from: string|nil }> aliases, string|nil default
function M.exports(text)
  local aliases, default = {}, nil
  if not text:find("export", 1, true) then
    return aliases, default
  end
  for inner, e in text:gmatch("%f[%w_$]export%s*{([%w_$%s,]-)}()") do
    local from = text:match("^%s*from%s*[\"']([^\"'\n]+)[\"']", e)
    for part in (inner .. ","):gmatch("(.-),") do
      local name, alias = part:match("^%s*(" .. IDENT .. ")%s+as%s+(" .. IDENT .. ")%s*$")
      if name then
        if alias == "default" and not from then
          default = name
        elseif alias ~= name then
          aliases[alias] = { name = name, from = from }
        end
      end
    end
  end
  for name, e in text:gmatch("%f[%w_$]export%s+default%s+(" .. IDENT .. ")()") do
    local tail = text:match("^[ \t]*(.?)", e)
    if not KEYWORD[name] and (tail == ";" or tail == "\n" or tail == "\r" or tail == "") then
      default = name
    end
  end
  return aliases, default
end

local function read_entry(path, st)
  local text = files.read_text(path)
  if not text then
    return nil
  end
  local items, roots = defs.of_text(text, path)
  local aliases, default = M.exports(text)
  local list = {}
  for _, item in ipairs(items) do
    for _, m in ipairs(item.matches) do
      m.file = path
      list[#list + 1] = m
    end
  end
  for _, r in pairs(roots) do
    r.file = path
  end
  local parsed = usage.parse(text)
  if not next(parsed.imports) and not next(parsed.taken) then
    parsed = nil
  end
  return { stamp = files.stamp(st), defs = list, roots = roots, aliases = aliases, default = default, parsed = parsed }
end

local function remove(idx, path)
  local old = idx.files[path]
  if not old then
    return
  end
  for name in pairs(old.roots) do
    local by_file = idx.roots[name]
    if by_file then
      by_file[path] = nil
      if not next(by_file) then
        idx.roots[name] = nil
      end
    end
  end
  for alias in pairs(old.aliases) do
    local list = idx.aliases[alias]
    if list then
      for i = #list, 1, -1 do
        if list[i].file == path then
          table.remove(list, i)
        end
      end
      if #list == 0 then
        idx.aliases[alias] = nil
      end
    end
  end
  idx.defaults[path] = nil
  idx.files[path] = nil
end

local function add(idx, path, entry)
  idx.files[path] = entry
  for name, r in pairs(entry.roots) do
    idx.roots[name] = idx.roots[name] or {}
    idx.roots[name][path] = r
  end
  for alias, a in pairs(entry.aliases) do
    idx.aliases[alias] = idx.aliases[alias] or {}
    table.insert(idx.aliases[alias], { file = path, name = a.name, from = a.from })
  end
  local d = entry.roots.default or (entry.default and entry.roots[entry.default])
  if d then
    idx.defaults[path] = d
  end
end

--- The names a file gives to the project: its constants and aliases.
local function names_of(entry, into)
  for name in pairs(entry.roots) do
    into[name] = true
  end
  for name in pairs(entry.aliases) do
    into[name] = true
  end
  if entry.default or entry.roots.default then
    into["default"] = true
  end
  return into
end

--- The local names of a file that can stand for an image.
---@param idx image_preview.Index
---@param parsed image_preview.Parsed
---@param own table<string, image_preview.Root>  constants the file defines itself
---@param every boolean|nil  every imported name (a language server will be asked)
---@return table<string, boolean>
function M.wanted_names(idx, parsed, own, every)
  local names = {}
  local any_default = next(idx.defaults) ~= nil
  for name, imp in pairs(parsed.imports) do
    if every or imp.name == "*" then
      names[name] = true
    elseif imp.name == "default" then
      if any_default then
        names[name] = true
      end
    elseif idx.roots[imp.name] or idx.aliases[imp.name] then
      names[name] = true
    end
  end
  for name in pairs(own) do
    names[name] = true
  end
  for name, t in pairs(parsed.taken) do
    if names[t.base] then
      names[name] = true
    end
  end
  return names
end

local function compute_uses(idx, path, entry)
  local parsed = entry.parsed or NO_PARSE
  local names = M.wanted_names(idx, parsed, entry.roots)
  local list = {}
  if next(names) then
    local text = files.read_text(path)
    if text then
      for _, u in ipairs(usage.uses(text, parsed, names)) do
        if #M.resolve(idx, path, parsed, entry.roots, u) > 0 then
          list[#list + 1] = { lnum = u.lnum, col = u.col, end_col = u.end_col, expr = u.expr, name = u.name, segs = u.segs }
        end
      end
    end
  end
  entry.uses = list
  entry.packed = nil
end

--- Could new names change what this file's uses are?
local function touches(entry, new_names)
  if not entry.parsed then
    return false
  end
  for _, imp in pairs(entry.parsed.imports) do
    if imp.name == "*" or new_names[imp.name] then
      return true
    end
  end
  return false
end

-- ---------------------------------------------------------------------------
-- the cache file
-- ---------------------------------------------------------------------------

--- Everything in the configuration that changes what a scan finds.
local function signature()
  local o = config.options
  local parts = { "format " .. FORMAT, table.concat((o.uuid or {}).urls or {}, "|"), table.concat(o.extensions or {}, ",") }
  for _, r in ipairs(o.resolvers or {}) do
    local pats = type(r.pattern) == "table" and table.concat(r.pattern, "|") or tostring(r.pattern)
    local ok, code = pcall(string.dump, r.resolve, true)
    -- bytecode holds NUL bytes, which sha256() of older Neovims refuses: write it as hex
    code = ok and code:gsub(".", function(c)
      return ("%02x"):format(c:byte())
    end) or "?"
    parts[#parts + 1] = ("%s %s %s"):format(tostring(r.name), pats, code)
  end
  return vim.fn.sha256(table.concat(parts, "\n"))
end

local function cache_path(root)
  return ("%s/%s.index"):format(config.cache_dir(), vim.fn.sha256(root))
end

M.cache_path = cache_path

local DEF_FIELDS = {
  "lnum", "col", "end_col", "text", "url", "candidates", "optional", "resolver", "label", "root", "path",
  "rows", "max_cols", "part",
}
local MAGIC = "image_preview index\n"

-- The cache file is a row of records, each a length, a newline and that many
-- bytes of msgpack: first a header, then one record per file. A file's
-- record is kept beside its entry (entry.packed) and reused as long as the
-- entry does not change, so writing the cache again after one file was
-- saved costs almost nothing, and reading it can be done in slices.

local function pack_entry(idx, path, e)
  local f = { p = path:sub(#idx.root + 2), s = e.stamp }
  if #e.defs > 0 then
    f.d, f.r = {}, {}
    for i, m in ipairs(e.defs) do
      local d = {}
      for _, k in ipairs(DEF_FIELDS) do
        d[k] = m[k]
      end
      f.d[i] = d
    end
    for name, r in pairs(e.roots) do
      f.r[name] = { lnum = r.lnum, exported = r.exported }
    end
  end
  if next(e.aliases) then
    f.a = e.aliases
  end
  f.df = e.default
  f.i = e.parsed
  if e.uses then
    f.k = true -- its uses are known...
    if #e.uses > 0 then
      f.u = e.uses -- ...and these are they
    end
  end
  return vim.mpack.encode(f)
end

local function unpack_entry(idx, packed)
  local f = vim.mpack.decode(packed)
  assert(type(f) == "table" and type(f.p) == "string" and type(f.s) == "string")
  local path = idx.root .. "/" .. f.p
  local entry = { stamp = f.s, defs = {}, roots = {}, aliases = f.a or {}, default = f.df, parsed = f.i, packed = packed }
  if entry.parsed then
    entry.parsed.imports = entry.parsed.imports or {}
    entry.parsed.taken = entry.parsed.taken or {}
    entry.parsed.spans = entry.parsed.spans or {}
  end
  for name, r in pairs(f.r or {}) do
    entry.roots[name] = { name = name, lnum = r.lnum, exported = r.exported, file = path, defs = {} }
  end
  for i, m in ipairs(f.d or {}) do
    m.kind, m.file = "definition", path
    m.candidates = m.candidates or { m.url }
    m.key = table.concat(m.candidates, "\n")
    m.optional = m.optional == true
    entry.defs[i] = m
    local r = m.root and entry.roots[m.root]
    if r then
      r.defs[#r.defs + 1] = m
    end
  end
  if f.k then
    entry.uses = f.u or {}
  end
  return path, entry
end

local function caching()
  return not M._no_cache and config.options.index_cache ~= false
end

--- Write the cache file. In slices, unless `now` (Neovim is quitting).
local function save(idx, now)
  idx.dirty = false
  if not caching() then
    return
  end
  idx.save_gen = (idx.save_gen or 0) + 1
  local gen = idx.save_gen
  local started = uv.hrtime()
  local header = vim.mpack.encode({ format = FORMAT, root = idx.root, signature = idx.signature })
  local chunks = { MAGIC, #header .. "\n", header }
  local paths = vim.tbl_keys(idx.files)
  local i, packed = 0, 0
  local function step()
    if idx.save_gen ~= gen then
      return
    end
    local t0 = uv.hrtime()
    while i < #paths do
      i = i + 1
      local e = idx.files[paths[i]]
      if e then
        if not e.packed then
          local ok, data = pcall(pack_entry, idx, paths[i], e)
          if not ok then
            return util.warn_once("could not write the index cache: " .. tostring(data))
          end
          e.packed = data
          packed = packed + 1
        end
        chunks[#chunks + 1] = #e.packed .. "\n"
        chunks[#chunks + 1] = e.packed
      end
      if not now and uv.hrtime() - t0 > SLICE_NS then
        return vim.schedule(step)
      end
    end
    -- write beside the target, then rename: another Neovim reading the
    -- cache sees the old file or the new one, never half of one
    local data = table.concat(chunks)
    local path = cache_path(idx.root)
    vim.fn.mkdir(config.cache_dir(), "p")
    local tmp = ("%s.%d.tmp"):format(path, uv.os_getpid())
    local fh = io.open(tmp, "wb")
    if not fh then
      return
    end
    fh:write(data)
    fh:close()
    if not uv.fs_rename(tmp, path) then
      os.remove(tmp)
    end
    idx.stats.cache_bytes, idx.stats.cache_packed = #data, packed
    idx.stats.save_ms = (uv.hrtime() - started) / 1e6
  end
  step()
end

local function save_soon(idx)
  idx.dirty = true
  if not idx.saver then
    idx.saver = util.debounce(1500, function()
      if idx.dirty and indexes[idx.root] == idx then
        save(idx)
      end
    end)
  end
  idx.saver.call()
end

--- Write what has not been written yet (when Neovim quits).
function M.flush()
  for _, idx in pairs(indexes) do
    if idx.dirty and idx.status == "ready" then
      save(idx, true)
    end
  end
end

--- Read the cache file into an empty index, in slices. `done(true)` when
--- it could be used. A damaged file, one from another version or one made
--- with other rules is ignored: the index is then built afresh.
local function load(idx, gen, done)
  local data = caching() and util.read_file(cache_path(idx.root))
  if not data or data:sub(1, #MAGIC) ~= MAGIC then
    return done(false)
  end
  local pos = #MAGIC + 1
  local function record()
    local nl = data:find("\n", pos, true)
    local len = nl and tonumber(data:sub(pos, nl - 1))
    if not len or nl + len > #data then
      return nil
    end
    pos = nl + len + 1
    return data:sub(nl + 1, nl + len)
  end
  local ok, header = pcall(vim.mpack.decode, record() or "")
  if not ok or type(header) ~= "table" or header.format ~= FORMAT or header.root ~= idx.root or header.signature ~= idx.signature then
    return done(false)
  end
  local n = 0
  local function step()
    if idx.gen ~= gen then
      return
    end
    local t0 = uv.hrtime()
    while pos <= #data do
      local packed = record()
      local good, path, entry = pcall(unpack_entry, idx, packed or "")
      if not good then
        idx.files, idx.roots, idx.aliases, idx.defaults = {}, {}, {}, {}
        return done(false)
      end
      add(idx, path, entry)
      n = n + 1
      if uv.hrtime() - t0 > SLICE_NS then
        return vim.schedule(step)
      end
    end
    idx.stats.cached_files = n
    done(true)
  end
  step()
end

-- ---------------------------------------------------------------------------
-- the whole project
-- ---------------------------------------------------------------------------

local function count(idx)
  local names, images, uses = 0, 0, 0
  for _, by_file in pairs(idx.roots) do
    for _ in pairs(by_file) do
      names = names + 1
    end
  end
  for _, e in pairs(idx.files) do
    images = images + #e.defs
    uses = uses + (e.uses and #e.uses or 0)
  end
  idx.stats.names, idx.stats.images, idx.stats.uses = names, images, uses
end

--- Pass 2, for the files that need it: all whose uses are not known, and
--- those that import one of `new_names`.
local function find_uses(idx, gen, new_names, done)
  local queue = {}
  for path, entry in pairs(idx.files) do
    if entry.uses == nil or (new_names and touches(entry, new_names)) then
      queue[#queue + 1] = path
    end
  end
  local started = uv.hrtime()
  local i = 0
  local function slice()
    if idx.gen ~= gen then
      return
    end
    local t0 = uv.hrtime()
    while i < #queue do
      i = i + 1
      local entry = idx.files[queue[i]]
      if entry then
        compute_uses(idx, queue[i], entry)
      end
      if uv.hrtime() - t0 > SLICE_NS then
        return vim.schedule(slice)
      end
    end
    idx.stats.uses_ms = (uv.hrtime() - started) / 1e6
    idx.stats.uses_files = #queue
    done(#queue > 0)
  end
  slice()
end

local function build(idx)
  idx.gen = idx.gen + 1
  local gen = idx.gen
  idx.status = "building"
  idx.crev = config.revision
  local started = uv.hrtime()
  local sig = signature()
  local function prepare(go)
    if idx.signature == sig then
      return go()
    end
    -- first build, or the rules for finding images changed (URL templates,
    -- resolvers): nothing found before can be trusted
    idx.signature = sig
    idx.files, idx.roots, idx.aliases, idx.defaults = {}, {}, {}, {}
    idx.stats = {}
    load(idx, gen, function(from_cache)
      idx.stats.from_cache = from_cache
      idx.stats.load_ms = (uv.hrtime() - started) / 1e6
      go()
    end)
  end
  local rels
  local pending = 2 -- the cache and the list of files arrive in either order
  local run
  local function arrived()
    pending = pending - 1
    if pending == 0 and idx.gen == gen then
      run()
    end
  end
  files.list(idx.root, function(list)
    rels = list
    arrived()
  end, M._no_rg)
  prepare(arrived)
  run = function()
    local seen, new_names = {}, {}
    local i, slices, read = 0, 0, 0
    local function finish(changed)
      count(idx)
      idx.stats.files = #rels
      idx.stats.ms = (uv.hrtime() - started) / 1e6
      if changed then
        idx.rev = idx.rev + 1
        save_soon(idx)
      end
      notify(idx)
    end
    local function slice()
      if idx.gen ~= gen then
        return
      end
      slices = slices + 1
      local t0 = uv.hrtime()
      while i < #rels do
        i = i + 1
        local path = idx.root .. "/" .. rels[i]
        seen[path] = true
        local old = idx.files[path]
        local st = uv.fs_stat(path)
        if not (old and st and old.stamp == files.stamp(st)) then
          local before = old and names_of(old, {}) or {}
          remove(idx, path)
          local entry = st and read_entry(path, st)
          if entry then
            add(idx, path, entry)
            for name in pairs(names_of(entry, {})) do
              if not before[name] then
                new_names[name] = true
              end
            end
          end
          read = read + 1
        end
        if uv.hrtime() - t0 > SLICE_NS then
          return vim.schedule(slice)
        end
      end
      for path in pairs(idx.files) do
        if not seen[path] then
          remove(idx, path)
          read = read + 1
        end
      end
      idx.stats.read, idx.stats.slices = read, slices
      idx.stats.names_ms = (uv.hrtime() - started) / 1e6
      idx.status = "ready"
      local first = idx.rev == 0
      if idx.with_uses then
        -- tell the views that the names are there, then go on to the uses
        if read > 0 or first then
          idx.rev = idx.rev + 1
          notify(idx)
        end
        idx.uses_ready = false
        find_uses(idx, gen, next(new_names) and new_names or nil, function(any)
          idx.uses_ready = true
          finish(any or read > 0 or first)
        end)
      else
        finish(read > 0 or first)
      end
    end
    slice()
  end
end

--- The directory whose files belong together with `file`: Neovim's working
--- directory when the file is inside it, else the nearest directory above
--- the file that looks like a project.
---@param file string
---@return string
function M.root_for(file)
  local cwd = vim.fn.getcwd():gsub("/+$", "")
  if file == cwd or file:sub(1, #cwd + 1) == cwd .. "/" then
    return cwd
  end
  local dir = vim.fn.isdirectory(file) == 1 and file or vim.fn.fnamemodify(file, ":h")
  local found = vim.fs.find({ ".git", "package.json" }, { path = dir, upward = true })[1]
  return found and vim.fn.fnamemodify(found, ":h") or dir
end

--- The index of a directory. The first call starts building it; listen() to
--- hear when it is ready or has changed.
---@param root string
---@return image_preview.Index
function M.get(root)
  local idx = indexes[root]
  if not idx then
    idx = { root = root, status = "building", uses_ready = false, rev = 0, gen = 0, files = {}, roots = {}, aliases = {}, defaults = {}, stats = {} }
    indexes[root] = idx
    build(idx)
  elseif idx.crev ~= config.revision and idx.status == "ready" then
    build(idx) -- the configuration changed; build() finds out whether that matters
  end
  return idx
end

function M.for_file(file)
  return M.get(M.root_for(file))
end

--- Also find the uses (pass 2). Until this is called only names are indexed.
---@param idx image_preview.Index
function M.want_uses(idx)
  if idx.with_uses then
    return
  end
  idx.with_uses = true
  if idx.status == "ready" then
    find_uses(idx, idx.gen, nil, function(any)
      idx.uses_ready = true
      count(idx)
      idx.rev = idx.rev + 1
      if any then
        save_soon(idx)
      end
      notify(idx)
    end)
  end
end

--- Read the project again, for all indexes or the one of `root`. Files that
--- did not change are not read.
function M.refresh(root)
  for r, idx in pairs(indexes) do
    if (not root or r == root) and idx.status == "ready" then
      build(idx)
    end
  end
end

--- A file was saved: read it again.
---@param path string
function M.update_file(path)
  for root, idx in pairs(indexes) do
    if path:sub(1, #root + 1) == root .. "/" and idx.status == "ready" and (idx.files[path] or files.wanted(path)) then
      local old = idx.files[path]
      local before = old and names_of(old, {}) or {}
      remove(idx, path)
      local st = uv.fs_stat(path)
      local entry = st and read_entry(path, st)
      local new_names = {}
      if entry then
        add(idx, path, entry)
        for name in pairs(names_of(entry, {})) do
          if not before[name] then
            new_names[name] = true
          end
        end
        if idx.with_uses then
          compute_uses(idx, path, entry)
        end
      end
      count(idx)
      idx.rev = idx.rev + 1
      save_soon(idx)
      notify(idx)
      if idx.with_uses and next(new_names) then
        -- files that did not change may already use a name that is new
        find_uses(idx, idx.gen, new_names, function(any)
          if any then
            count(idx)
            idx.rev = idx.rev + 1
            save_soon(idx)
            notify(idx)
          end
        end)
      end
    end
  end
end

--- Forget everything that is in memory (the cache files stay).
function M.reset()
  for _, idx in pairs(indexes) do
    idx.gen = idx.gen + 1
    if idx.saver then
      idx.saver.close()
    end
  end
  indexes = {}
end

-- ---------------------------------------------------------------------------
-- questions
-- ---------------------------------------------------------------------------

local function normalize(path)
  local parts = {}
  for part in path:gmatch("[^/]+") do
    if part == ".." then
      parts[#parts] = nil
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return "/" .. table.concat(parts, "/")
end

--- Could `from` (the string of an import, written in `importer`) mean `path`?
---@param path string
---@param from string
---@param importer string
function M.path_matches(path, from, importer)
  local p = path:gsub("%.[%w]+$", "")
  local p2 = p:gsub("/index$", "")
  local f = from:gsub("%.[cm]?[jt]sx?$", ""):gsub("/+$", "")
  if f:sub(1, 1) == "." then
    local target = normalize(vim.fn.fnamemodify(importer, ":h") .. "/" .. f)
    return p == target or p2 == target
  end
  -- "@/constants/images", "src/constants/images": compare the end of the path
  local tail = f
  while tail do
    local want = "/" .. tail
    if p:sub(-#want) == want or p2:sub(-#want) == want then
      return true
    end
    tail = tail:match("^[^/]+/(.+)$")
  end
  return false
end

local function by_file(a, b)
  return a.file < b.file
end

--- The constants that the name `name`, imported from `from` in `importer`,
--- can stand for. Usually one. When two files define the same name and the
--- import path does not tell which one is meant, both.
---@return image_preview.Root[]
function M.lookup(idx, name, from, importer, depth)
  depth = depth or 0
  local out, seen = {}, {}
  local function take(list)
    for _, r in ipairs(list) do
      if not seen[r] then
        seen[r] = true
        out[#out + 1] = r
      end
    end
  end
  local cands = idx.roots[name]
  if cands then
    local all, matched = {}, {}
    for path, r in pairs(cands) do
      all[#all + 1] = r
      if from and M.path_matches(path, from, importer) then
        matched[#matched + 1] = r
      end
    end
    if #all > 1 and #matched > 0 then
      all = matched
    end
    table.sort(all, by_file)
    take(all)
  end
  local al = idx.aliases[name]
  if al and depth < 3 then
    local routes, matched = {}, {}
    for _, a in ipairs(al) do
      routes[#routes + 1] = a
      if from and M.path_matches(a.file, from, importer) then
        matched[#matched + 1] = a
      end
    end
    if #matched > 0 then
      routes = matched
    end
    for _, a in ipairs(routes) do
      if a.from then
        take(M.lookup(idx, a.name, a.from, a.file, depth + 1))
      else
        local r = idx.roots[a.name] and idx.roots[a.name][a.file]
        if r then
          take({ r })
        end
      end
    end
  end
  return out
end

--- What `import X from "..."` stands for.
---@return image_preview.Root[]
function M.lookup_default(idx, from, importer, local_name)
  local out = {}
  for path, r in pairs(idx.defaults) do
    if M.path_matches(path, from, importer) then
      out[#out + 1] = r
    end
  end
  table.sort(out, by_file)
  if #out == 0 and local_name then
    -- `export default IMAGES` in a file the path does not lead us to,
    -- imported under the same name
    local cands = idx.roots[local_name]
    if cands then
      for path, r in pairs(cands) do
        if idx.defaults[path] == r then
          out[#out + 1] = r
        end
      end
    end
  end
  return out
end

--- The images a use stands for.
---@param idx image_preview.Index
---@param file string       the file the use is in
---@param parsed image_preview.Parsed  what that file imports
---@param own table<string, image_preview.Root>|nil  constants the file defines itself
---@param use { name: string, segs: string[] }
---@return image_preview.Match[]
function M.resolve(idx, file, parsed, own, use)
  local name, segs = use.name, use.segs
  for _ = 1, 4 do
    local t = parsed.taken[name] -- const { hero } = IMG
    if not t or t.base == name then
      break
    end
    local all = vim.list_extend({}, t.segs)
    vim.list_extend(all, segs)
    name, segs = t.base, all
  end
  local roots = {}
  local imp = parsed.imports[name]
  if imp then
    if imp.name == "*" then
      if #segs == 0 then
        return {}
      end
      roots = M.lookup(idx, segs[1], imp.from, file)
      if #roots > 0 then
        segs = { unpack(segs, 2) }
      elseif imp.cjs then
        roots = M.lookup_default(idx, imp.from, file) -- module.exports = { ... }
      end
    elseif imp.name == "default" then
      roots = M.lookup_default(idx, imp.from, file, name)
    else
      roots = M.lookup(idx, imp.name, imp.from, file)
    end
  elseif own and own[name] then
    roots = { own[name] }
  end
  local out, seen = {}, {}
  for _, r in ipairs(roots) do
    for _, d in ipairs(defs.walk(r, segs)) do
      if not seen[d] then
        seen[d] = true
        out[#out + 1] = d
      end
    end
  end
  return out
end

---@class image_preview.Summary
---@field rev integer
---@field uses table<image_preview.Match, integer>    definition → places that use exactly it
---@field maybe table<image_preview.Match, integer>   definition → places that use a group it is part of (IMAGES[key])
---@field refs table<string, { use: table, defs: image_preview.Match[] }[]>  file → its uses, resolved

--- Who uses what, for the whole project. Worked out once per state of the index.
---@param idx image_preview.Index
---@return image_preview.Summary
function M.summary(idx)
  local sum = idx.sum
  if sum and sum.rev == idx.rev then
    return sum
  end
  sum = { rev = idx.rev, uses = {}, maybe = {}, refs = {} }
  for path, entry in pairs(idx.files) do
    if entry.uses and #entry.uses > 0 then
      local list = {}
      for _, u in ipairs(entry.uses) do
        local found = M.resolve(idx, path, entry.parsed or NO_PARSE, entry.roots, u)
        if #found == 1 then
          sum.uses[found[1]] = (sum.uses[found[1]] or 0) + 1
        else
          for _, d in ipairs(found) do
            sum.maybe[d] = (sum.maybe[d] or 0) + 1
          end
        end
        if #found > 0 then
          list[#list + 1] = { use = u, defs = found }
        end
      end
      if #list > 0 then
        sum.refs[path] = list
      end
    end
  end
  idx.sum = sum
  return sum
end

return M
