local H = require("harness")
local T = require("helpers")
local config = require("image_preview.config")
local fetch = require("image_preview.fetch")
local inline = require("image_preview.inline")
local loader = require("image_preview.loader")
local scan = require("image_preview.scan")
local tree = require("image_preview.tree")

local api = vim.api
local P = "\244\142\187\174"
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

local function get_any(candidates, w, h)
  local done, err, image, miss
  fetch.get_any(candidates, w or 240, h or 60, function(e, i, m)
    done, err, image, miss = true, e, i, m
  end)
  H.wait(function()
    return done
  end, "fetch")
  return err, image, miss
end

--- Wait until nothing asked of the loader is still loading.
local function loaded(matches)
  return function()
    for _, m in ipairs(matches) do
      local e = loader.peek(m, "thumb")
      if not e or e.status == "loading" then
        return false
      end
    end
    return true
  end
end

H.describe("uuid: finding them", function()
  H.it("ignores uuids until URL templates are configured", function()
    config.reset()
    H.eq({}, scan.scan_line(('cart: "%s",'):format(U.a), 1))
  end)

  H.it("turns a uuid literal into one candidate per template, in order", function()
    config.reset()
    config.setup({ uuid = { urls = { "https://cdn-a.example.com/{id}.png", "https://cdn-b.example.com/images/{id}?w=200" } } })
    local line = ('  cart: "%s",'):format(U.a)
    local ms = scan.scan_line(line, 3)
    H.eq(1, #ms)
    local m = ms[1]
    H.eq(U.a, line:sub(m.col + 1, m.end_col))
    H.eq({
      "https://cdn-a.example.com/" .. U.a .. ".png",
      "https://cdn-b.example.com/images/" .. U.a .. "?w=200",
    }, m.candidates)
    H.eq(m.candidates[1], m.url)
    H.eq(true, m.optional)
    H.eq("uuid", m.resolver)
    H.eq("cart", m.label)
  end)

  H.it("accepts upper case and any quoting, and names an unnamed one by its first block", function()
    config.reset()
    config.setup({ uuid = { urls = { "https://c.io/{id}" } } })
    local upper = U.a:upper():gsub("1", "A")
    local ms = scan.scan_line(("show('%s', `%s`)"):format(upper, U.b), 1)
    H.eq({ "https://c.io/" .. upper, "https://c.io/" .. U.b }, { ms[1].url, ms[2].url })
    H.eq(upper:sub(1, 8), ms[1].label)
  end)

  H.it("does not take a piece of a longer id for a uuid", function()
    config.reset()
    config.setup({ uuid = { urls = { "https://c.io/{id}" } } })
    H.eq({}, scan.scan_line("x = '" .. U.a .. "a'", 1))
    H.eq({}, scan.scan_line("x = 'ab" .. U.a .. "'", 1))
    H.eq({}, scan.scan_line("x = '" .. U.a .. "-0001'", 1))
    H.eq({}, scan.scan_line("x = '11111111-1111-4111-8111-11111111111'", 1), "one digit short")
    H.eq({}, scan.scan_line("x = '1111111111114111811111111111111g'", 1))
  end)

  H.it("leaves a uuid alone that is part of a full image URL or of a resolver's match", function()
    config.reset()
    config.setup({ uuid = { urls = { "https://c.io/{id}" } } })
    local ms = scan.scan_line(('a = "https://other.io/%s.png"'):format(U.a), 1)
    H.eq(1, #ms)
    H.eq("url", ms[1].resolver)
    H.eq(false, ms[1].optional)
    scan.add_resolver({
      name = "getImg",
      pattern = [[getImg%(["']([%x%-]+)["']%)]],
      resolve = function(id)
        return "https://r.io/" .. id .. ".png"
      end,
    })
    ms = scan.scan_line(('a = getImg("%s")'):format(U.a), 1)
    H.eq(1, #ms)
    H.eq("getImg", ms[1].resolver)
  end)

  H.it("ignores a template without {id}", function()
    config.reset()
    config.setup({ uuid = { urls = { "https://c.io/static.png", "https://c.io/{id}" } } })
    H.eq({ "https://c.io/" .. U.a }, scan.scan_line("'" .. U.a .. "'", 1)[1].candidates)
  end)

  H.it("lets a resolver return several URLs to try", function()
    config.reset()
    scan.add_resolver({
      name = "icon",
      pattern = "icon%((%w+)%)",
      resolve = function(name)
        return { "https://a.io/" .. name .. ".svg", "https://b.io/" .. name .. ".svg" }
      end,
    })
    local m = scan.scan_line("x = icon(cart)", 1)[1]
    H.eq({ "https://a.io/cart.svg", "https://b.io/cart.svg" }, m.candidates)
    H.eq(false, m.optional)
  end)
end)

H.describe("uuid: settings from two places", function()
  H.it("keeps the project's templates when the plugin manager calls setup() afterwards", function()
    config.reset()
    require("image_preview").setup({ uuid = { urls = { "https://c.io/{id}" } } }) -- .nvim.lua
    require("image_preview").setup({ inline = { rows = 4 } }) -- lazy.nvim's opts
    H.eq({ "https://c.io/{id}" }, config.options.uuid.urls)
    H.eq(4, config.options.inline.rows)
    H.eq(24, config.options.inline.max_cols, "untouched keys keep their defaults")
  end)

  H.it("and the other way round", function()
    config.reset()
    require("image_preview").setup({ inline = { rows = 4 }, backend = "kitty" })
    require("image_preview").setup({ uuid = { urls = { "https://a.io/{id}", "https://b.io/{id}" } } })
    H.eq(4, config.options.inline.rows)
    H.eq("kitty", config.options.backend)
    H.eq(2, #config.options.uuid.urls)
    -- a later list replaces an earlier one, it is not appended to
    require("image_preview").setup({ uuid = { urls = { "https://only.io/{id}" } } })
    H.eq({ "https://only.io/{id}" }, config.options.uuid.urls)
  end)

  H.it("adds resolvers from several setup() calls by name", function()
    config.reset()
    local function r(name, host)
      return {
        name = name,
        pattern = name .. "%((%w+)%)",
        resolve = function(id)
          return "https://" .. host .. "/" .. id .. ".png"
        end,
      }
    end
    require("image_preview").setup({ resolvers = { r("one", "a.io") } })
    require("image_preview").setup({ resolvers = { r("two", "b.io") } })
    require("image_preview").setup({ resolvers = { r("one", "c.io") } })
    H.eq(2, #config.options.resolvers)
    H.eq("https://c.io/x.png", scan.scan_line("one(x)", 1)[1].url)
    H.eq("https://b.io/x.png", scan.scan_line("two(x)", 1)[1].url)
  end)
end)

H.describe("uuid: trying the templates", function()
  local base = T.serve()
  local function urls(id)
    return { base .. "/cdn-a/" .. id .. ".png", base .. "/cdn-b/" .. id .. ".png" }
  end

  H.it("takes the first template when it has the image, without asking the second", function()
    T.fresh()
    local err, image = get_any(urls(U.a))
    H.eq(nil, err)
    H.eq(base .. "/cdn-a/" .. U.a .. ".png", image.url)
    H.eq(0, T.requests("/cdn-b/"))
  end)

  H.it("moves on to the second template after a 404, and remembers which one worked", function()
    T.fresh()
    local err, image = get_any(urls(U.b))
    H.eq(nil, err)
    H.eq(base .. "/cdn-b/" .. U.b .. ".png", image.url)
    H.eq(1, T.requests("/cdn-a/" .. U.b))
    H.eq(1, T.requests("/cdn-b/" .. U.b))

    -- later, in a new session: straight to the right one, and from the cache
    T.clear_log()
    fetch._forget()
    H.eq(base .. "/cdn-b/" .. U.b .. ".png", fetch.remembered(urls(U.b)))
    err, image = get_any(urls(U.b), 800, 600)
    H.eq(nil, err)
    H.eq(base .. "/cdn-b/" .. U.b .. ".png", image.url)
    H.eq(0, T.requests("/cdn-a/"))
    H.eq(0, T.requests("/cdn-b/"))
    H.eq(true, fetch.known(urls(U.b)))
  end)

  H.it("reports 'not there' when every template says so", function()
    T.fresh()
    local err, image, miss = get_any(urls(U.none))
    H.eq("HTTP 404", err)
    H.eq(nil, image)
    H.eq(true, miss)
    H.eq(false, fetch.known(urls(U.none)))
    H.eq(nil, fetch.remembered(urls(U.none)))
  end)

  H.it("treats 403 and 410 like 404", function()
    T.fresh()
    local err, image = get_any({ base .. "/forbidden/" .. U.b .. ".png", base .. "/gone/" .. U.b .. ".png", base .. "/cdn-b/" .. U.b .. ".png" })
    H.eq(nil, err)
    H.eq(base .. "/cdn-b/" .. U.b .. ".png", image.url)
    local _, _, miss = get_any({ base .. "/forbidden/" .. U.none .. ".png" })
    H.eq(true, miss)
  end)

  H.it("treats an answer that is not an image as 'not there'", function()
    T.fresh()
    -- page.png is an HTML page with status 200, as some servers send for unknown paths
    local err, image = get_any({ base .. "/page.png", base .. "/cdn-b/" .. U.b .. ".png" })
    H.eq(nil, err)
    H.eq(base .. "/cdn-b/" .. U.b .. ".png", image.url)
  end)

  H.it("stops with an error on a timeout: no next template, nothing remembered", function()
    T.fresh({ download = { timeout = 1 } })
    local candidates = { base .. "/slow/" .. U.b .. ".png", base .. "/cdn-b/" .. U.b .. ".png" }
    local err, image, miss = get_any(candidates)
    H.ok(err ~= nil and image == nil, "an error")
    H.match("[Tt]ime", err)
    H.eq(false, miss)
    H.eq(0, T.requests("/cdn-b/"), "the second template was not tried")
    H.eq(nil, fetch.remembered(candidates))
    H.eq(false, fetch.known(candidates))
  end)

  H.it("stops with an error when the server cannot be reached", function()
    T.fresh()
    local err, _, miss = get_any({ "http://127.0.0.1:1/" .. U.b .. ".png", base .. "/cdn-b/" .. U.b .. ".png" })
    H.ok(err ~= nil)
    H.eq(false, miss)
    H.eq(0, T.requests("/cdn-b/"))
  end)
end)

H.describe("uuid: inline thumbnails", function()
  T.serve()

  H.it("shows a thumbnail under uuids that are images and nothing under the others", function()
    T.fresh({ uuid = { urls = T.cdn_templates() } })
    local dir = T.project_copy(T.uuid_project)
    local buf = open(dir .. "/src/icons.ts")
    inline.enable(buf)
    -- nothing is known yet, so no room is taken
    H.eq({}, marks(buf))
    local ms = {}
    for _, item in ipairs(scan.scan_lines(api.nvim_buf_get_lines(buf, 0, -1, false))) do
      ms[#ms + 1] = item.matches[1]
    end
    H.eq(3, #ms)
    H.wait(loaded(ms), "the uuids to be checked")
    inline._render(buf)
    local m = marks(buf)
    local lnums = vim.tbl_keys(m)
    table.sort(lnums)
    H.eq({ 3, 4 }, lnums, "cart and bell, not EXPERIMENT_ID")
    H.eq(3, #m[3])
    H.ok(vim.startswith(m[3][1][2][1], P), "cart drawn")
    H.ok(vim.startswith(m[4][1][2][1], P), "bell drawn, from the second CDN")
    H.eq("missing", loader.peek(ms[3], "thumb").status)
    H.eq(1, T.requests("/cdn-a/" .. U.none))
    H.eq(1, T.requests("/cdn-b/" .. U.none))
  end)

  H.it("makes room at once for uuids it already knows to be images", function()
    T.fresh({ uuid = { urls = T.cdn_templates() } })
    local dir = T.project_copy(T.uuid_project)
    local buf = open(dir .. "/src/icons.ts")
    inline.enable(buf)
    local ms = {}
    for _, item in ipairs(scan.scan_lines(api.nvim_buf_get_lines(buf, 0, -1, false))) do
      ms[#ms + 1] = item.matches[1]
    end
    H.wait(loaded(ms), "first load")
    inline.disable(buf)

    -- a new session: memory is empty, the disk cache is not
    loader.reset()
    fetch._forget()
    T.clear_log()
    inline.enable(buf)
    local m = marks(buf)
    H.eq(3, #m[3], "rows reserved for cart before it is loaded again")
    H.eq(3, #m[4])
    H.eq(nil, m[7])
    H.wait(loaded(ms), "second load")
    H.eq(0, T.requests("/cdn-a/" .. U.a), "served from the cache")
    H.eq(0, T.requests("/cdn-a/" .. U.b), "the wrong CDN is not asked again")
  end)

  H.it("shows an error, not silence, when it could not find out", function()
    local base = T.serve()
    T.fresh({ download = { timeout = 1 }, uuid = { urls = { base .. "/slow/{id}.png", base .. "/cdn-b/{id}.png" } } })
    local buf = open(vim.fn.tempname() .. ".ts")
    api.nvim_buf_set_lines(buf, 0, -1, false, { ('bell = "%s"'):format(U.b) })
    inline.enable(buf)
    local m = scan.scan_line(api.nvim_get_current_line(), 1)[1]
    H.wait(loaded({ m }), "the timeout", 6000)
    inline._render(buf)
    H.eq("error", loader.peek(m, "thumb").status)
    H.match("^%s*✗ bell: ", text_of(marks(buf)[1][1]))
    -- once the network is fine again, a refresh gets the image
    config.setup({ download = { timeout = 20 }, uuid = { urls = T.cdn_templates() } })
    vim.cmd("ImgInline refresh")
    H.wait(function()
      local mm = marks(buf)[1]
      return mm and #mm == 3 and vim.startswith(vim.trim(text_of(mm[1])), P)
    end, "the image after refresh")
  end)

  H.it("follows templates that are configured while the view is open", function()
    T.fresh()
    local dir = T.project_copy(T.uuid_project)
    local buf = open(dir .. "/src/avatar.ts")
    inline.enable(buf)
    H.eq({}, marks(buf))
    require("image_preview").setup({ uuid = { urls = T.cdn_templates() } }) -- as .nvim.lua would
    H.wait(function()
      local m = marks(buf)[1]
      return m and #m == 3 and vim.startswith(vim.trim(text_of(m[1])), P)
    end, "thumbnail after setup")
  end)
end)

H.describe("uuid: directory tree", function()
  T.serve()

  local function lines(buf)
    return api.nvim_buf_get_lines(buf, 0, -1, false)
  end

  local function open_tree(dir)
    for _, st in pairs(tree._states) do
      tree._close(st)
    end
    vim.cmd("silent! tabonly!")
    vim.cmd("silent! %bwipeout!")
    vim.o.columns, vim.o.lines = 200, 40
    local st = require("image_preview").tree(dir)
    H.wait(function()
      return not st.scanning and st.uses_ready
    end, "the scan")
    return st
  end

  H.it("lists only the uuids that are images, and only the files that have some", function()
    T.fresh({ uuid = { urls = T.cdn_templates() } })
    local dir = T.project_copy(T.uuid_project)
    local st = open_tree(dir)
    H.wait(function()
      tree._render_tree(st)
      return st.pending == 0
    end, "all uuids to be checked")
    H.eq({ "▾ src/", "  ▸ avatar.ts", "  ▸ icons.ts" }, lines(st.tree_buf))
    H.eq("3 images · 2 files", st.status)
    local text = table.concat(lines(st.tree_buf), "\n")
    H.ok(not text:find("mock.ts", 1, true), "a file whose uuids are not images is left out")

    api.nvim_win_set_cursor(st.tree_win, { 3, 0 })
    tree._activate(st)
    H.eq({ "▾ src/", "  ▸ avatar.ts", "  ▾ icons.ts", "    ▾ defined here", "        cart", "        bell" }, lines(st.tree_buf))
  end)

  H.it("shows which template had the image in the preview", function()
    T.fresh({ uuid = { urls = T.cdn_templates() } })
    local dir = T.project_copy(T.uuid_project)
    local st = open_tree(dir .. "/src")
    H.wait(function()
      tree._render_tree(st)
      return st.pending == 0
    end, "all uuids to be checked")
    api.nvim_win_set_cursor(st.tree_win, { 2, 0 })
    tree._activate(st)
    for i, l in ipairs(lines(st.tree_buf)) do
      if l:find("bell", 1, true) then
        api.nvim_win_set_cursor(st.tree_win, { i, 0 })
      end
    end
    H.wait(function()
      tree._render_preview(st)
      return not table.concat(lines(st.prev_buf), "\n"):find("⋯", 1, true)
    end, "the preview")
    local text = table.concat(lines(st.prev_buf), "\n")
    H.ok(text:find("/cdn-b/" .. U.b .. ".png", 1, true), "resolved URL shown")
    H.ok(text:find(P, 1, true), "image drawn")
  end)

  H.it("says so when no uuid in the directory is an image", function()
    T.fresh({ uuid = { urls = T.cdn_templates() } })
    local dir = T.project_copy(T.uuid_project)
    local st = open_tree(dir .. "/test")
    H.wait(function()
      tree._render_tree(st)
      return st.pending == 0
    end, "all uuids to be checked")
    H.eq({ "  no images found" }, lines(st.tree_buf))
    H.eq("0 images · 0 files", st.status)
  end)
end)
