local H = require("harness")
local T = require("helpers")
local index = require("image_preview.index")

local usage_project = T.root .. "/tests/fixtures/usage-project"

--- A fresh copy of the fixture and a fresh Neovim-side state, sharing `cache`.
local function start(dir, cache, opts)
  T.fresh(vim.tbl_deep_extend("force", { uuid = { urls = T.cdn_templates() }, cache_dir = cache }, opts or {}))
  index.reset()
  local idx = index.get(dir)
  index.want_uses(idx)
  H.wait(function()
    return idx.status == "ready" and idx.uses_ready
  end, "the index")
  return idx
end

local function new_project()
  return T.project_copy(usage_project), vim.fn.tempname()
end

local function tail(path)
  return path:match("[^/]+$")
end

H.describe("the name index", function()
  T.serve()

  H.it("knows where import paths lead", function()
    local m = index.path_matches
    H.ok(m("/p/src/constants.ts", "./constants", "/p/src/Banner.tsx"))
    H.ok(m("/p/src/constants.ts", "../constants", "/p/src/assets/index.ts"))
    H.ok(m("/p/src/constants.ts", "./constants.js", "/p/src/Banner.tsx"))
    H.ok(m("/p/src/brand/index.ts", "./brand", "/p/src/Banner.tsx"))
    H.ok(m("/p/src/constants/images.ts", "@/constants/images", "/p/src/pages/Home.tsx"))
    H.ok(m("/p/src/constants/images.ts", "src/constants/images", "/p/src/pages/Home.tsx"))
    H.ok(not m("/p/src/constants.ts", "./other", "/p/src/Banner.tsx"))
    H.ok(not m("/p/src/brand/a.ts", "@/brand", "/p/src/Banner.tsx"))
  end)

  H.it("finds the names of a project and who uses them", function()
    local dir, cache = new_project()
    local idx = start(dir, cache)
    H.eq(false, idx.stats.from_cache)
    H.ok(idx.roots.IMAGES[dir .. "/src/constants.ts"], "IMAGES is defined in constants.ts")
    H.eq(2, vim.tbl_count(idx.roots.LOGO), "LOGO is defined in two files")
    H.eq("BANNER", idx.aliases.TOP_BANNER[1].name)
    H.eq("ICONS", idx.defaults[dir .. "/src/icons.ts"].name)

    local sum = index.summary(idx)
    local uses, maybe = {}, {}
    for d, n in pairs(sum.uses) do
      uses[tail(d.file) .. ":" .. d.lnum] = n
    end
    for d, n in pairs(sum.maybe) do
      maybe[tail(d.file) .. ":" .. d.lnum] = n
    end
    H.eq(4, uses["constants.ts:1"], "BANNER: Banner.tsx twice (one as TOP_BANNER), Gallery.tsx twice")
    H.eq(2, uses["constants.ts:4"], "IMAGES.hero: as IMG.hero and as hero")
    H.eq(1, uses["icons.ts:2"], "ICONS.cart")
    H.eq(nil, uses["icons.ts:6"], "ICONS.page is never used by name...")
    H.eq(2, maybe["icons.ts:6"], "...but may be, through ICONS[name] and Object.values(ICONS)")
    H.eq(1, maybe["constants.ts:4"], "IMG[props.kind]")
    H.eq(1, maybe["a.ts:1"], "Both.tsx cannot tell which LOGO")

    local in_banner = {}
    for _, r in ipairs(sum.refs[dir .. "/src/Banner.tsx"]) do
      in_banner[#in_banner + 1] = ("%d %s %d"):format(r.use.lnum, r.use.expr, #r.defs)
    end
    H.eq({ "7 IMG 3", "9 BANNER 1", "10 IMG.hero 1", "11 IMG.logo 1", "12 hero 1", "13 face 1", "14 TOP_BANNER 1", "15 C.ICON_ID 1" }, in_banner)
    H.eq(nil, sum.refs[dir .. "/src/constants.ts"])
  end)

  H.it("keeps the index in a cache file and reads only what changed", function()
    local dir, cache = new_project()
    local first = start(dir, cache)
    local files = first.stats.files
    index.flush()
    H.ok(vim.fn.filereadable(index.cache_path(dir)) == 1, "a cache file was written")

    local second = start(dir, cache)
    H.eq(true, second.stats.from_cache)
    H.eq(0, second.stats.read, "nothing was read again")
    H.eq(first.stats.images, second.stats.images)
    H.eq(first.stats.uses, second.stats.uses)
    H.eq(4, (function()
      for d, n in pairs(index.summary(second).uses) do
        if tail(d.file) == "constants.ts" and d.lnum == 1 then
          return n
        end
      end
    end)())
    index.flush()

    -- one file changes, one disappears, one is new
    local c = dir .. "/src/constants.ts"
    local lines = vim.fn.readfile(c)
    lines[#lines + 1] = 'export const EXTRA = "' .. T.serve() .. '/bg.png";'
    vim.fn.writefile(lines, c)
    vim.fn.delete(dir .. "/src/Both.tsx")
    vim.fn.writefile({ 'import { EXTRA } from "./constants";', "export const x = EXTRA;" }, dir .. "/src/New.tsx")
    local third = start(dir, cache)
    H.eq(true, third.stats.from_cache)
    H.eq(3, third.stats.read, "the changed file, the new one and the one that is gone")
    H.eq(files, third.stats.files)
    H.ok(third.roots.EXTRA)
    H.eq(nil, third.files[dir .. "/src/Both.tsx"])
    H.eq(1, #third.files[dir .. "/src/New.tsx"].uses)
  end)

  H.it("finds uses of a new name in files that did not change", function()
    local dir, cache = new_project()
    vim.fn.writefile({ 'import { LATER } from "./constants";', "export const x = LATER;" }, dir .. "/src/Early.tsx")
    local idx = start(dir, cache)
    H.eq({}, idx.files[dir .. "/src/Early.tsx"].uses, "LATER is not an image yet")
    local c = dir .. "/src/constants.ts"
    local lines = vim.fn.readfile(c)
    lines[#lines + 1] = 'export const LATER = "' .. T.serve() .. '/bg.png";'
    vim.fn.writefile(lines, c)
    index.update_file(c)
    H.wait(function()
      return #idx.files[dir .. "/src/Early.tsx"].uses == 1
    end, "the use in the unchanged file")
    -- and the same when the change is found on the next start
    index.flush()
    lines[#lines + 1] = 'export const LATER2 = "' .. T.serve() .. '/page.png";'
    vim.fn.writefile(lines, c)
    vim.fn.writefile({ 'import { LATER, LATER2 } from "./constants";', "export const x = [LATER, LATER2];" }, dir .. "/src/Early.tsx")
    local again = start(dir, cache)
    H.eq(2, #again.files[dir .. "/src/Early.tsx"].uses)
  end)

  H.it("throws a cache away that is damaged or was made with other rules", function()
    local dir, cache = new_project()
    local first = start(dir, cache)
    index.flush()
    local path = index.cache_path(dir)
    local data = require("image_preview.util").read_file(path)

    -- cut in the middle of a record
    local fh = io.open(path, "wb")
    fh:write(data:sub(1, math.floor(#data / 2)))
    fh:close()
    local cut = start(dir, cache)
    H.eq(false, cut.stats.from_cache)
    H.eq(first.stats.images, cut.stats.images)
    H.eq(first.stats.uses, cut.stats.uses)
    index.flush()

    -- not our file at all
    vim.fn.writefile({ "hello" }, path)
    H.eq(false, start(dir, cache).stats.from_cache)
    index.flush()

    -- other URL templates: the uuids stand for other images now
    local other = start(dir, cache, { uuid = { urls = { T.serve() .. "/elsewhere/{id}.png" } } })
    H.eq(false, other.stats.from_cache)
    H.match("/elsewhere/", other.roots.ICON_ID[dir .. "/src/constants.ts"].defs[1].url)
    index.flush()
    H.eq(true, start(dir, cache, { uuid = { urls = { T.serve() .. "/elsewhere/{id}.png" } } }).stats.from_cache)

    -- switched off: nothing is read or written
    local cache2 = vim.fn.tempname()
    start(dir, cache2, { index_cache = false })
    index.flush()
    H.eq(0, vim.fn.filereadable(cache2 .. "/" .. tail(path)))
  end)
end)
