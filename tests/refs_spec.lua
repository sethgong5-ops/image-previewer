local H = require("harness")
local T = require("helpers")
local index = require("image_preview.index")
local inline = require("image_preview.inline")
local refs = require("image_preview.refs")

local api = vim.api
local P = "\244\142\187\174"
local usage_project = T.root .. "/tests/fixtures/usage-project"
local U = T.UUID

local function open(path)
  vim.cmd("silent! %bwipeout!")
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  return api.nvim_get_current_buf()
end

local function marks(buf)
  local out = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, inline.ns, 0, -1, { details = true })) do
    out[m[2] + 1] = m[4].virt_lines
  end
  return out
end

local function text_of(virt_line)
  local s = ""
  for _, chunk in ipairs(virt_line) do
    s = s .. chunk[1]
  end
  return s
end

-- ---------------------------------------------------------------------------
-- a language server that lives inside the test: it answers "where is this
-- defined" from a table, and records what it was asked
-- ---------------------------------------------------------------------------

local clients = {}

local function stop_servers()
  for _, id in ipairs(clients) do
    local c = vim.lsp.get_client_by_id(id)
    if c then
      if vim.fn.has("nvim-0.11") == 1 then
        c:stop(true)
      else
        c.stop(true)
      end
    end
  end
  clients = {}
end

---@param buf integer
---@param opts { encoding: string|nil, answer: fun(params: table, word: string|nil): any, definition: boolean|nil }
local function fake_server(buf, opts)
  local encoding = opts.encoding or "utf-16"
  local asked = {}
  local id = vim.lsp.start({
    name = "fake-ts",
    root_dir = vim.fn.fnamemodify(api.nvim_buf_get_name(buf), ":h"),
    offset_encoding = encoding,
    cmd = function()
      local closing, n = false, 0
      return {
        request = function(method, params, callback)
          n = n + 1
          if method == "initialize" then
            callback(nil, {
              capabilities = {
                definitionProvider = opts.definition ~= false,
                positionEncoding = encoding,
                offsetEncoding = encoding,
              },
            })
          elseif method == "textDocument/definition" then
            local line = api.nvim_buf_get_lines(buf, params.position.line, params.position.line + 1, false)[1] or ""
            local col = refs._to_byte(line, params.position.character, encoding)
            local s = col + 1
            while s > 1 and line:sub(s - 1, s - 1):match("[%w_$]") do
              s = s - 1
            end
            local word = line:match("^[%w_$]+", s)
            asked[#asked + 1] = { line = params.position.line + 1, character = params.position.character, word = word }
            local result = opts.answer(params, word)
            vim.schedule(function()
              callback(nil, result)
            end)
          else
            callback(nil, nil)
          end
          return true, n
        end,
        notify = function(method)
          if method == "exit" then
            closing = true
          end
          return true
        end,
        is_closing = function()
          return closing
        end,
        terminate = function()
          closing = true
        end,
      }
    end,
  }, { bufnr = buf })
  assert(id, "the fake language server did not start")
  clients[#clients + 1] = id
  H.wait(function()
    local c = vim.lsp.get_client_by_id(id)
    return c and c.server_capabilities ~= nil and vim.lsp.buf_is_attached(buf, id)
  end, "the fake language server")
  return asked
end

local function location(path, lnum, s, e)
  return {
    uri = vim.uri_from_fname(path),
    range = { start = { line = lnum - 1, character = s }, ["end"] = { line = lnum - 1, character = e } },
  }
end

--- What a TypeScript server answers for Banner.tsx, by the word asked about.
local function fixture_answers(dir, shape)
  local c = dir .. "/src/constants.ts"
  local where = {
    BANNER = location(c, 1, 13, 19),
    TOP_BANNER = location(c, 1, 13, 19),
    hero = location(c, 4, 2, 6),
    avatar = location(c, 5, 2, 8),
    logo = location(c, 6, 2, 6),
    ICON_ID = location(c, 10, 13, 20),
    PAGE_SIZE = location(c, 11, 13, 22),
    IMG = location(c, 3, 13, 19),
  }
  return function(_, word)
    local loc = where[word]
    if not loc then
      return {}
    end
    if shape == "link" then
      return { { targetUri = loc.uri, targetRange = loc.range, targetSelectionRange = loc.range } }
    elseif shape == "single" then
      return loc
    end
    return { loc }
  end
end

--- Records for the whole buffer, once the index is ready and no more news is coming.
local function provide(buf)
  local news = 0
  local out
  local function ask()
    out = refs.provide(buf, { { 1, api.nvim_buf_line_count(buf) } }, function()
      news = news + 1
    end)
  end
  ask()
  local file = api.nvim_buf_get_name(buf)
  if file ~= "" and require("image_preview.config").options.references ~= false then
    H.wait(function()
      return index.for_file(file).status == "ready"
    end, "the index")
  end
  local seen = -1
  while seen ~= news do
    seen = news
    ask()
    vim.wait(150, function()
      return news ~= seen
    end, 10)
  end
  ask()
  return out
end

local function urls(out)
  local res = {}
  for lnum, records in pairs(out) do
    res[lnum] = {}
    for _, r in ipairs(records) do
      table.insert(res[lnum], (r.url:gsub("^https?://[^/]+", "")))
    end
  end
  return res
end

local function setup(file, fresh_opts, server_opts)
  stop_servers()
  T.fresh(vim.tbl_deep_extend("force", { uuid = { urls = T.cdn_templates() } }, fresh_opts or {}))
  require("image_preview")._autocmds()
  refs.reset()
  index.reset()
  local dir = T.project_copy(usage_project)
  vim.cmd("cd " .. vim.fn.fnameescape(dir))
  local buf = open(dir .. "/src/" .. file)
  local asked
  if server_opts then
    server_opts.answer = server_opts.answer or fixture_answers(dir, server_opts.shape)
    asked = fake_server(buf, server_opts)
  end
  return buf, dir, asked
end

H.describe("references: reading a text", function()
  H.it("finds the names that come from elsewhere", function()
    local p = refs.parse(table.concat({
      'import React, { useState } from "react";',
      'import { BANNER, IMAGES as IMG } from "./constants";',
      'import * as C from "@/constants";',
      'import type { Props } from "./types";',
      'import "./side-effect.css";',
      "import {",
      "  ICONS,",
      "  type Size,",
      '} from "./icons";',
      'const cfg = require("./config");',
      'const { LOGO, mark: MARK } = require("./brand");',
      "const local = 1;",
    }, "\n"))
    local names = vim.tbl_keys(p.imports)
    table.sort(names)
    H.eq({ "BANNER", "C", "ICONS", "IMG", "LOGO", "MARK", "React", "cfg", "useState" }, names)
    H.eq({ name = "IMAGES", from = "./constants" }, p.imports.IMG)
    H.eq({ name = "*", from = "@/constants" }, p.imports.C)
    H.eq({ name = "default", from = "react" }, p.imports.React)
    H.eq({ name = "*", from = "./config", cjs = true }, p.imports.cfg)
    H.eq({ name = "mark", from = "./brand" }, p.imports.MARK)
    H.eq({ name = "ICONS", from = "./icons" }, p.imports.ICONS)
  end)

  H.it("follows names taken out of an object", function()
    local text = 'import { IMAGES } from "./constants";\nconst { hero, avatar: face, ...rest } = IMAGES;\nconst { cart } = IMAGES.icons;\nconst { other } = somethingElse;'
    local p = refs.parse(text)
    H.eq({ "hero" }, p.taken.hero.segs)
    H.eq("IMAGES", p.taken.hero.base)
    H.eq({ "avatar" }, p.taken.face.segs)
    H.eq("avatar", text:sub(p.taken.face.key_pos, p.taken.face.key_pos + 5)) -- where to ask about it
    H.eq({ "icons", "cart" }, p.taken.cart.segs)
    H.eq(nil, p.taken.rest)
    H.eq("somethingElse", p.taken.other.base)
  end)

  H.it("finds where those names are used, and with which keys", function()
    local head = 'import { BANNER, IMAGES as IMG, fmt, MAP } from "./constants";\nconst { hero } = IMG;\n'
    local function uses(line)
      local text = head .. line
      local p = refs.parse(text)
      local out = {}
      for _, u in ipairs(refs.uses(text, p, { BANNER = true, IMG = true, fmt = true, hero = true, MAP = true })) do
        out[#out + 1] = u.expr .. (#u.segs > 0 and (" → " .. table.concat(u.segs, "/")) or "")
      end
      return out
    end
    H.eq({ "BANNER" }, uses("  <img src={BANNER} />"))
    H.eq({ "IMG.icons.cart → icons/cart", "hero" }, uses("  f(IMG.icons.cart, hero)"))
    H.eq({ "IMG.hero → hero" }, uses("  const x = IMG?.hero ?? fallback"))
    H.eq({ 'IMG["hero-banner"] → hero-banner' }, uses('  const x = IMG["hero-banner"]'))
    H.eq({ "IMG" }, uses("  const y = IMG[key]"), "which one is only known at run time: the whole group")
    H.eq({ "IMG.icons → icons" }, uses("  const y = IMG.icons[key]"))
    H.eq({ "IMG" }, uses("  Object.values(IMG).map((src) => src)"))
    H.eq({ "IMG" }, uses("  IMG.map((src) => src)"))
    H.eq({ "IMG", "IMG" }, uses("  <Gallery images={IMG} {...IMG} />"))
    H.eq({ 'MAP.get("hero") → hero' }, uses('  MAP.get("hero")'))
    H.eq({ "MAP" }, uses("  MAP.get(key)"))
    H.eq({ "BANNER" }, uses("  const s = `url(${BANNER})`"))
    H.eq({ "BANNER" }, uses("  <p>Don't forget {BANNER}</p>"))
    H.eq({ "BANNER" }, uses("  x = cond ? BANNER : other"))
    H.eq({}, uses("  fmt(1)"), "a call is not a constant")
    H.eq({}, uses("  other.BANNER"), "a member of something else")
    H.eq({}, uses("  <BANNER />"), "a component")
    H.eq({}, uses('  const s = "BANNER"'), "inside a string")
    H.eq({}, uses("  // BANNER is the wide one"), "inside a comment")
    H.eq({}, uses("  const BANNER = 1"), "declared here, not used")
    H.eq({}, uses("  function f(a: typeof IMG) {}"), "a type")
    H.eq({}, uses("  const o = { BANNER: 1 }"), "an object key")
    H.eq({}, uses("  const hero2 = heroic + BANNERS"), "only whole words")

    local text = head .. "  a(IMG.icons.cart)"
    local u = refs.uses(text, refs.parse(text), { IMG = true })[1]
    H.eq({ 3, 4, 18 }, { u.lnum, u.col, u.end_col })
    H.eq("cart", text:sub(u.ask, u.ask + 3)) -- the last key is the thing to ask a language server about
  end)

  H.it("handles many names in one pass", function()
    local names, lines = {}, {}
    for i = 1, 60 do
      names["IMG_" .. i] = true
      lines[#lines + 1] = ("use(IMG_%d, IMG_%d0x);"):format(i, i)
    end
    local text = table.concat(lines, "\n")
    local uses = refs.uses(text, refs.parse(text), names)
    H.eq(60, #uses)
    H.eq({ "IMG_60", 60, 4 }, { uses[60].expr, uses[60].lnum, uses[60].col })
  end)

  H.it("counts columns the way a language server does", function()
    local line = 'const t = "图片😀"; use(BANNER)'
    local byte = line:find("BANNER", 1, true) - 1
    H.eq(byte, refs._to_character(line, byte, "utf-8"))
    H.eq(22, refs._to_character(line, byte, "utf-16")) -- 图片 = 2 units, 😀 = 2 units
    H.eq(21, refs._to_character(line, byte, "utf-32"))
    H.eq(byte, refs._to_byte(line, 22, "utf-16"))
    H.eq(byte, refs._to_byte(line, 21, "utf-32"))
    H.eq(byte, refs._to_byte(line, byte, "utf-8"))
  end)
end)

H.describe("references: from the text of the project", function()
  T.serve()

  local banner = {
    [7] = { "/hero.png", "/avatar.jpg", "/logo.svg" }, -- IMG[props.kind]: the group
    [9] = { "/wide.png" },
    [10] = { "/hero.png" },
    [11] = { "/logo.svg" },
    [12] = { "/hero.png" },
    [13] = { "/avatar.jpg" },
    [14] = { "/wide.png" },
    [15] = { "/cdn-a/" .. U.a .. ".png" },
  }

  H.it("gives a record for every use of an image constant, and for nothing else", function()
    local buf, dir = setup("Banner.tsx")
    local out = provide(buf)
    H.eq(banner, urls(out))

    local r = out[11][1]
    H.eq("reference", r.kind)
    H.eq("IMG.logo", r.label)
    H.eq({ file = dir .. "/src/constants.ts", lnum = 7, col = 5 }, r.def) -- the URL stands on the line after `logo:`
    H.eq({ 16, 24 }, { r.col, r.end_col })
    H.eq({ r.url }, r.candidates)
    local id = out[15][1]
    H.eq(true, id.optional, "a uuid may turn out not to be an image")
    H.eq(2, #id.candidates)
    H.eq({ 3, "hero" }, { out[7][1].group, out[7][1].label })
    H.eq(nil, out[9][1].group)

    local idx = index.for_file(api.nvim_buf_get_name(buf))
    H.eq("ready", idx.status)
    H.eq(dir, idx.root)
    H.ok(idx.stats.images >= 12, "the index has seen the project")
  end)

  H.it("keeps the size and the number of images a resolver gave, also when read from the cache file", function()
    stop_servers()
    local cache = vim.fn.tempname()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir .. "/src", "p")
    vim.fn.mkdir(dir .. "/.git", "p")
    vim.fn.writefile({ 'export const SHOT = preview("Button");', 'export const ONE = big("hero");' }, dir .. "/src/shots.ts")
    vim.fn.writefile({
      'import { SHOT, ONE } from "./shots";',
      "export const a = <img src={SHOT} />;",
      "export const b = <img src={ONE} />;",
    }, dir .. "/src/App.tsx")
    local function start()
      T.fresh({ cache_dir = cache })
      local ip = require("image_preview")
      ip.add_resolver({
        name = "preview",
        pattern = [[preview%("(%w+)"%)]],
        resolve = function(name)
          return { images = { "/shots/" .. name .. "/default.png", "/shots/" .. name .. "/disabled.png" }, rows = 8, max_cols = 40 }
        end,
      })
      ip.add_resolver({
        name = "big",
        pattern = [[big%("(%w+)"%)]],
        resolve = function(name)
          return { "/shots/" .. name .. ".png", rows = 12 }
        end,
      })
      ip._autocmds()
      refs.reset()
      index.reset()
      vim.cmd("cd " .. vim.fn.fnameescape(dir))
      return open(dir .. "/src/App.tsx")
    end
    local function check(out)
      -- the constant stands for two images: both are shown where it is used
      H.eq({ "/shots/Button/default.png", "/shots/Button/disabled.png" }, { out[2][1].url, out[2][2].url })
      H.eq({ 8, 40, 8, 40 }, { out[2][1].rows, out[2][1].max_cols, out[2][2].rows, out[2][2].max_cols })
      H.eq({ 1, "/shots/hero.png", 12, nil }, { #out[3], out[3][1].url, out[3][1].rows, out[3][1].max_cols })
    end
    check(provide(start()))
    index.flush()
    local buf = start()
    local out = provide(buf)
    H.eq(true, index.for_file(api.nvim_buf_get_name(buf)).stats.from_cache)
    check(out)
  end)

  H.it("follows default imports, arrays, maps, path aliases, require and the file's own constants", function()
    local buf = setup("Gallery.tsx")
    local out = provide(buf)
    local a, b, c = "/cdn-a/" .. U.a .. ".png", "/cdn-a/" .. U.b .. ".png", "/cdn-a/" .. U.b2 .. ".png"
    H.eq({
      [9] = { a, b, c }, -- Object.values(ICONS)
      [12] = { a, b, c }, -- ICONS[name]
      [13] = { a },
      [14] = { "/coupon.png" }, -- LIST[1]
      [15] = { "/bg.png", "/coupon.png" }, -- LIST.map(...)
      [16] = { "/avatar.jpg" }, -- BY_NAME.get("avatar")
      [17] = { "/wide.png" }, -- from "@/constants"
      [18] = { "/logo.svg" }, -- LOGO is defined in two files; "./brand/a" says which
      [19] = { "/coupon.png" }, -- a constant of this file, used further down
      [20] = { "/wide.png" }, -- require("./constants").BANNER
    }, urls(out))
    H.eq({ 5, 2 }, { out[9][3].group, out[9][3].more }, "a group shows its first three and counts the rest")
    H.eq(nil, out[9][1].more)
    H.eq(nil, out[15][2].more)
  end)

  H.it("shows both when two files define a name and the import does not say which", function()
    local buf = setup("Both.tsx")
    H.eq({ [3] = { "/logo.svg", "/coupon.png" } }, urls(provide(buf)))
  end)

  H.it("follows the buffer as it is edited, saved or not", function()
    local buf = setup("Banner.tsx")
    H.eq({ "/hero.png" }, urls(provide(buf))[10])
    api.nvim_buf_set_lines(buf, 9, 10, false, { "      <img src={IMG.avatar} />", "      <img src={BANNER} />" })
    local out = urls(provide(buf))
    H.eq({ "/avatar.jpg" }, out[10])
    H.eq({ "/wide.png" }, out[11])
    H.eq({ "/logo.svg" }, out[12])
    vim.bo[buf].modified = false
  end)

  H.it("looks again when the defining file is saved", function()
    local buf, dir = setup("Banner.tsx")
    H.eq({ "/hero.png" }, urls(provide(buf))[10])
    vim.cmd("split " .. vim.fn.fnameescape(dir .. "/src/constants.ts"))
    local cbuf = api.nvim_get_current_buf()
    local line = api.nvim_buf_get_lines(cbuf, 3, 4, false)[1]
    api.nvim_buf_set_lines(cbuf, 3, 4, false, { (line:gsub("hero%.png", "coupon.png")) })
    api.nvim_buf_set_lines(cbuf, -1, -1, false, { 'export const EXTRA = "' .. T.serve() .. '/bg.png";' })
    vim.cmd("silent write")
    vim.cmd("close")
    local out = urls(provide(buf))
    H.eq({ "/coupon.png" }, out[10])
    H.eq({ "/coupon.png" }, out[12])
    H.eq({ "/wide.png" }, out[9])
    -- a name that is new to the project is known from then on
    api.nvim_buf_set_lines(buf, 0, 0, false, { 'import { EXTRA } from "./constants";' })
    api.nvim_buf_set_lines(buf, -1, -1, false, { "export const e = EXTRA;" })
    H.eq({ "/bg.png" }, urls(provide(buf))[api.nvim_buf_line_count(buf)])
    vim.bo[buf].modified = false
  end)

  H.it("can be switched off", function()
    local buf = setup("Banner.tsx", { references = false })
    H.eq({}, provide(buf))
  end)

  H.it("shows the images in the file that uses them", function()
    local buf = setup("Banner.tsx")
    inline.enable(buf)
    H.wait(function()
      local m = marks(buf)
      for l in pairs(banner) do
        if not (m[l] and #m[l] == 3 and vim.startswith(vim.trim(text_of(m[l][1])), P)) then
          return false
        end
      end
      return true
    end, "thumbnails under the lines that use an image")
    local lnums = vim.tbl_keys(marks(buf))
    table.sort(lnums)
    H.eq({ 7, 9, 10, 11, 12, 13, 14, 15 }, lnums, "nothing under imports, destructuring or PAGE_SIZE")
    inline.disable(buf)
    H.eq({}, marks(buf))
  end)

  H.it("marks a group whose images are not all shown", function()
    local buf = setup("Gallery.tsx")
    inline.enable(buf)
    H.wait(function()
      local m = marks(buf)[12]
      return m and #m == 3 and text_of(m[1]):find("+2", 1, true) and vim.startswith(vim.trim(text_of(m[1])), P)
    end, "three thumbnails and a count under ICONS[name]")
    H.ok(not text_of(marks(buf)[15][1]):find("+", 1, true), "a group that fits has no count")
    -- the images of a group stand close together, without their sizes
    H.ok(not (text_of(marks(buf)[12][1]) .. text_of(marks(buf)[12][2])):find("KB", 1, true))
    inline.disable(buf)
  end)
end)

H.describe("references: checked with a language server", function()
  T.serve()

  local banner = {
    [7] = { "/hero.png", "/avatar.jpg", "/logo.svg" },
    [9] = { "/wide.png" },
    [10] = { "/hero.png" },
    [11] = { "/logo.svg" },
    [12] = { "/hero.png" },
    [13] = { "/avatar.jpg" },
    [14] = { "/wide.png" },
    [15] = { "/cdn-a/" .. U.a .. ".png" },
  }

  H.it("asks no language server anything unless switched on", function()
    H.eq(false, require("image_preview.config").defaults.lsp, "off by default")
    local buf, _, asked = setup("Banner.tsx", nil, {})
    H.eq(banner, urls(provide(buf)))
    inline.enable(buf)
    vim.wait(200)
    inline.disable(buf)
    H.eq({}, asked)
  end)

  H.it("asks about what is on the lines in question, at the right places, once each", function()
    local buf, _, asked = setup("Banner.tsx", { lsp = true }, {})
    H.eq(banner, urls(provide(buf)))
    local words = {}
    for _, a in ipairs(asked) do
      words[#words + 1] = ("%d:%s"):format(a.line, a.word)
    end
    table.sort(words)
    H.eq({ "10:hero", "11:logo", "14:TOP_BANNER", "15:ICON_ID", "17:PAGE_SIZE", "6:avatar", "6:hero", "7:IMG", "9:BANNER" }, words)
  end)

  H.it("understands every shape of answer", function()
    for _, shape in ipairs({ "single", "link" }) do
      local buf = setup("Banner.tsx", { lsp = true }, { shape = shape })
      H.eq(banner, urls(provide(buf)), shape)
    end
  end)

  H.it("believes the server over the text", function()
    local dir
    local buf, d = setup("Both.tsx", { lsp = true }, {
      answer = function(_, word)
        return word == "LOGO" and { location(dir .. "/src/brand/a.ts", 1, 13, 17) } or {}
      end,
    })
    dir = d
    H.eq({ [3] = { "/logo.svg" } }, urls(provide(buf)), "the text could not tell which LOGO; the server can")

    -- a local variable that has the name of an import
    local buf2
    buf2, dir = setup("Banner.tsx", { lsp = true }, {
      answer = function(params, word)
        if word == "BANNER" then
          return { location(vim.uri_to_fname(params.textDocument.uri), 5, 16, 22) }
        end
        return fixture_answers(dir)(params, word)
      end,
    })
    local out = urls(provide(buf2))
    H.eq(nil, out[9])
    H.eq({ "/hero.png" }, out[10])
  end)

  H.it("sends columns in the server's own encoding", function()
    for _, encoding in ipairs({ "utf-16", "utf-8" }) do
      local buf, _, asked = setup("Banner.tsx", { lsp = true }, { encoding = encoding })
      local line = '  const t = "图片😀"; use(BANNER);'
      api.nvim_buf_set_lines(buf, 7, 7, false, { line })
      local out = provide(buf)
      H.eq({ "/wide.png" }, urls(out)[8], encoding)
      local byte = line:find("BANNER", 1, true) - 1
      local sent
      for _, a in ipairs(asked) do
        if a.line == 8 then
          sent = a.character
        end
      end
      H.eq(encoding == "utf-8" and byte or byte - 6, sent, encoding)
      vim.bo[buf].modified = false
    end
  end)

  H.it("keeps what the text says while the server is not ready, and asks again", function()
    refs._retry_ms[1] = 60
    local calls = 0
    local real, dir
    local buf
    buf, dir = setup("Banner.tsx", { lsp = true }, {
      answer = function(params, word)
        calls = calls + 1
        if calls <= 9 then
          -- what TypeScript 5.9 says while it is still loading the project:
          -- the import line of the same file, or nothing
          if word == "BANNER" then
            return { location(vim.uri_to_fname(params.textDocument.uri), 1, 9, 15) }
          end
          return {}
        end
        return real(params, word)
      end,
    })
    real = fixture_answers(dir)
    local out = provide(buf)
    refs._retry_ms[1] = 1000
    H.eq(banner, urls(out))
    H.ok(calls >= 18, "everything was asked a second time")
  end)

  H.it("draws once a server attaches to a buffer that is already open", function()
    local buf, dir = setup("Both.tsx", { lsp = true })
    inline.enable(buf)
    H.wait(function()
      local m = marks(buf)[3]
      return m and #m == 3 and select(2, text_of(m[1]):gsub(P, "")) > 0
    end, "the text's answer")
    fake_server(buf, {
      answer = function(_, word)
        return word == "LOGO" and { location(dir .. "/src/brand/b.ts", 1, 13, 17) } or {}
      end,
    })
    H.wait(function()
      local records = refs.provide(buf, { { 1, 3 } }, function() end)[3]
      return records and #records == 1 and records[1].url:find("coupon", 1, true)
    end, "the server's answer")
    inline.disable(buf)
    stop_servers()
  end)
end)

H.describe("references: the whole group", function()
  T.serve()
  local tree = require("image_preview.tree")

  H.it("opens every image of a group in the tree's grid", function()
    local buf, dir = setup("Gallery.tsx")
    provide(buf)
    api.nvim_win_set_cursor(0, { 12, 0 }) -- <li>{ICONS[name]}</li>
    vim.o.columns, vim.o.lines = 160, 50
    local st = require("image_preview").group()
    H.ok(st, "a tree opened")
    H.eq(nil, st.reveal, "the group view keeps its own content")
    H.wait(function()
      tree._render_tree(st)
      return not st.scanning and st.pending == 0 and #api.nvim_buf_get_lines(st.tree_buf, 0, -1, false) > 3
    end, "the tree")
    local rows = {}
    for _, l in ipairs(api.nvim_buf_get_lines(st.tree_buf, 0, -1, false)) do
      rows[#rows + 1] = vim.trim(l)
    end
    H.eq({ "▾ src/", "▾ icons.ts", "▾ defined here", "cart", "bell", "gift", "hero", "page" }, rows)
    H.match("ICONS · 5 images", vim.wo[st.tree_win].winbar)
    H.match("5 images · 1 files", st.status)
    H.eq(dir, st.dir)
    tree._close(st)

    -- a line without an image constant
    api.nvim_set_current_buf(buf)
    api.nvim_win_set_cursor(0, { 10, 0 })
    H.eq(nil, require("image_preview").group())
  end)
end)
