local H = require("harness")
local T = require("helpers")
local tree = require("image_preview.tree")
local loader = require("image_preview.loader")

local api = vim.api
local P = "\244\142\187\174"

local function hero_meta()
  local size = require("image_preview.util").human_size(vim.fn.getfsize(T.images .. "/hero.png"))
  return "1200×630 · PNG · " .. size
end

local function reset()
  for _, st in pairs(tree._states) do
    tree._close(st)
  end
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! %bwipeout!")
end

local function open(dir, opts)
  reset()
  T.fresh(opts)
  T.add_getimg()
  vim.o.columns, vim.o.lines = 120, 40
  local st = require("image_preview").tree(dir)
  H.wait(function()
    return not st.scanning and st.uses_ready
  end, "the scan")
  return st
end

local function lines(buf)
  return api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function goto_line(st, text)
  for i, l in ipairs(lines(st.tree_buf)) do
    if l:find(text, 1, true) then
      api.nvim_win_set_cursor(st.tree_win, { i, 0 })
      return i
    end
  end
  error("no tree line with " .. text)
end

local function right_text(buf, lnum)
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, tree.ns, { lnum - 1, 0 }, { lnum - 1, -1 }, { details = true })) do
    if m[4].virt_text then
      return vim.trim(m[4].virt_text[1][1])
    end
  end
end

local function preview_settled(st)
  return function()
    tree._render_preview(st)
    local text = table.concat(lines(st.prev_buf), "\n")
    return not text:find("⋯", 1, true)
  end
end

H.describe("directory tree", function()
  T.serve()

  H.it("lists directories, then files with images, then the images", function()
    local dir = T.project_copy()
    local st = open(dir .. "/src")
    H.eq({
      "▸ constants.ts",
      "▾ components/",
      "  ▸ Banner.tsx",
      "▾ pages/",
      "  ▸ Home.tsx",
    }, lines(st.tree_buf))
    H.eq("6", right_text(st.tree_buf, 1))
    H.eq("2 · 2 used", right_text(st.tree_buf, 2), "Banner.tsx uses its own two constants further down")
    H.eq("2 · 2 used", right_text(st.tree_buf, 3))
    H.eq("2", right_text(st.tree_buf, 5))
    H.eq("10 images · 3 files · 2 uses", st.status)
    H.match("src/", vim.wo[st.tree_win].winbar)
  end)

  H.it("leaves out files without images, unknown file types and ignored directories", function()
    local dir = T.project_copy()
    for _, no_rg in ipairs({ false, true }) do
      tree._no_rg = no_rg
      local st = open(dir)
      local text = table.concat(lines(st.tree_buf), "\n")
      H.ok(not text:find("Button.tsx", 1, true), "file without images")
      H.ok(not text:find("notes.bin", 1, true), "unknown file type")
      H.ok(not text:find("node_modules", 1, true), "ignored directory")
      H.eq({ "▾ src/", "  ▸ constants.ts", "  ▾ components/", "    ▸ Banner.tsx", "  ▾ pages/", "    ▸ Home.tsx" }, lines(st.tree_buf), no_rg and "walking the directory" or "with ripgrep")
    end
    tree._no_rg = nil
  end)

  H.it("opens a file with Enter and shows its images with line numbers", function()
    local dir = T.project_copy()
    local st = open(dir .. "/src")
    goto_line(st, "Banner.tsx")
    tree._activate(st)
    H.eq({
      "▸ constants.ts",
      "▾ components/",
      "  ▾ Banner.tsx",
      "    ▾ defined here",
      "        bannerBg",
      "        promo",
      "    ▾ used here",
      "        bannerBg",
      "        promo",
      "▾ pages/",
      "  ▸ Home.tsx",
    }, lines(st.tree_buf))
    H.eq("2", right_text(st.tree_buf, 4))
    H.eq("1 use  :4", right_text(st.tree_buf, 5))
    H.eq("1 use  :5", right_text(st.tree_buf, 6))
    H.eq(":6 → Banner.tsx:4", right_text(st.tree_buf, 8))
    H.eq(3, api.nvim_win_get_cursor(st.tree_win)[1], "cursor stays on the file")
    tree._activate(st)
    H.eq(5, #lines(st.tree_buf))
  end)

  H.it("shows the image under the cursor large, with size, place and URL", function()
    local dir = T.project_copy()
    local st = open(dir .. "/src")
    goto_line(st, "constants.ts")
    tree._activate(st)
    goto_line(st, "hero")
    H.wait(preview_settled(st), "the preview")
    local pl = lines(st.prev_buf)
    local W, Hh = api.nvim_win_get_width(st.prev_win), api.nvim_win_get_height(st.prev_win)
    local image_rows = 0
    for _, l in ipairs(pl) do
      if l:find(P, 1, true) then
        image_rows = image_rows + 1
        H.ok(vim.fn.strdisplaywidth(l) <= W, "fits the pane")
      end
    end
    H.ok(image_rows >= 8 and image_rows <= Hh - 6, "a large image: " .. image_rows .. " rows")
    local text = table.concat(pl, "\n")
    H.match("\n hero\n", text)
    H.ok(text:find("\n " .. hero_meta() .. "\n", 1, true), "size, format and weight of the original")
    H.match("constants.ts:5", text)
    H.match("http://127.0.0.1:%d+/hero.png", text)
    -- the big version was converted separately from the thumbnail
    H.eq("ready", loader.peek(("http://127.0.0.1:%d/hero.png"):format(T.port()), "preview").status)
  end)

  H.it("shows a grid of everything below a file or directory", function()
    local dir = T.project_copy()
    local st = open(dir .. "/src")
    goto_line(st, "constants.ts")
    H.wait(preview_settled(st), "the grid")
    local pl = lines(st.prev_buf)
    local text = table.concat(pl, "\n")
    for _, name in ipairs({ "hero", "avatar", "logo", "empty", "notFound", "coupon" }) do
      H.match(name, text)
    end
    H.match("✗", text, "the missing image is marked")
    -- first grid row: three rows of thumbnails side by side, then their names
    H.ok(select(2, pl[2]:gsub(P, "")) > 12, "several thumbnails in one row")
    H.match("^ hero%s+avatar%s+logo", pl[5])
    goto_line(st, "pages/")
    H.wait(preview_settled(st), "the grid")
    text = table.concat(lines(st.prev_buf), "\n")
    H.match("hero.png%s+wide.png", text)
  end)

  H.it("jumps to the line of an image with Enter", function()
    local dir = T.project_copy()
    reset()
    vim.cmd("edit " .. dir .. "/src/constants.ts")
    local origin = api.nvim_get_current_win()
    local st = open(dir .. "/src")
    st.origin_win = origin
    if not api.nvim_win_is_valid(origin) then
      st.origin_win = nil
    end
    goto_line(st, "Home.tsx")
    tree._activate(st)
    goto_line(st, "wide.png")
    tree._activate(st)
    H.eq(dir .. "/src/pages/Home.tsx", (vim.uv or vim.loop).fs_realpath(api.nvim_buf_get_name(0)))
    H.eq(5, api.nvim_win_get_cursor(0)[1])
    H.eq("http", api.nvim_get_current_line():sub(api.nvim_win_get_cursor(0)[2] + 1, api.nvim_win_get_cursor(0)[2] + 4))
    H.ok(api.nvim_buf_is_valid(st.tree_buf), "the tree stays open in its tab")
  end)

  H.it("switches to thumbnails inside the tree with Tab, and back", function()
    local dir = T.project_copy()
    local st = open(dir .. "/src")
    goto_line(st, "constants.ts")
    tree._activate(st)
    tree._toggle_thumbs(st)
    H.ok(st.prev_win == nil, "preview pane closed")
    H.eq(1, #api.nvim_tabpage_list_wins(st.tab))
    local url = ("http://127.0.0.1:%d/coupon.png"):format(T.port())
    local missing = ("http://127.0.0.1:%d/missing.png"):format(T.port())
    H.wait(function()
      -- the last image to arrive, and the answer for the one that is not there
      local e, m = loader.peek(url, "thumb"), loader.peek(missing, "thumb")
      return e and e.status == "ready" and m and m.status == "error"
    end, "thumbnails")
    tree._render_tree(st)
    local l = lines(st.tree_buf)
    local i = goto_line(st, " hero")
    H.match("^      " .. P, l[i], "first image row sits in the line itself")
    H.eq(12, select(2, l[i]:gsub(P, "")), "hero is 12 cells wide in a 12x3 box")
    local virt
    for _, m in ipairs(api.nvim_buf_get_extmarks(st.tree_buf, tree.ns, { i - 1, 0 }, { i - 1, -1 }, { details = true })) do
      virt = m[4].virt_lines or virt
    end
    H.eq(2, #virt, "two more rows below")
    H.ok(vim.startswith(virt[1][2][1], P))
    H.eq(" L5 · " .. hero_meta(), virt[1][#virt[1]][1])
    -- the failing one says why
    local j = goto_line(st, "notFound")
    for _, m in ipairs(api.nvim_buf_get_extmarks(st.tree_buf, tree.ns, { j - 1, 0 }, { j - 1, -1 }, { details = true })) do
      virt = m[4].virt_lines or virt
    end
    H.eq(" L9 · HTTP 404", virt[1][#virt[1]][1])
    H.eq(j, api.nvim_win_get_cursor(st.tree_win)[1])

    tree._toggle_thumbs(st)
    H.ok(st.prev_win and api.nvim_win_is_valid(st.prev_win), "preview pane back")
    H.eq("      notFound", lines(st.tree_buf)[j])
  end)

  H.it("keeps only the last few large images in the terminal", function()
    T.fresh()
    local images = require("image_preview.images")
    local first = images.acquire("/tmp/a.png", 40, 20, true)
    for i = 1, 8 do
      images.acquire(("/tmp/b%d.png"):format(i), 40, 20, true)
    end
    H.match(("\27_Ga=d,d=I,i=%d,q=2\27\\"):format(first.id), T.written())
    H.eq(8, images.count())
    local again = images.acquire("/tmp/a.png", 40, 20, true)
    H.ok(again.id ~= first.id, "sent again under a new id when it is needed again")
  end)

  H.it("closes with q and leaves nothing behind", function()
    local dir = T.project_copy()
    local st = open(dir .. "/src")
    local tabs = #api.nvim_list_tabpages()
    api.nvim_set_current_win(st.tree_win)
    api.nvim_feedkeys("q", "x", false)
    H.eq(tabs - 1, #api.nvim_list_tabpages())
    H.ok(not api.nvim_buf_is_valid(st.tree_buf))
    H.eq(nil, next(tree._states))
  end)

  H.it("says so when a directory has no images or does not exist", function()
    local empty = vim.fn.tempname()
    vim.fn.mkdir(empty, "p")
    vim.fn.writefile({ "const a = 1;" }, empty .. "/a.ts")
    local st = open(empty)
    H.eq({ "  no images found" }, lines(st.tree_buf))
    reset()
    local tabs = #api.nvim_list_tabpages()
    H.eq(nil, require("image_preview").tree(empty .. "/nope"))
    H.eq(tabs, #api.nvim_list_tabpages())
  end)

  H.it("works without image support: names and notes only", function()
    local dir = T.project_copy()
    local st = open(dir .. "/src", { backend = "none" })
    goto_line(st, "constants.ts")
    tree._render_preview(st)
    local text = table.concat(lines(st.prev_buf), "\n")
    H.ok(not text:find(P, 1, true))
    H.match("▨", text)
    H.eq("", T.written())
  end)
end)

H.describe("directory tree: definitions and uses", function()
  T.serve()

  H.it("announces an image shown in the tree, without a buffer", function()
    local dir = T.project_copy()
    local seen = {}
    local group = api.nvim_create_augroup("image_preview_test", { clear = true })
    api.nvim_create_autocmd("User", {
      group = group,
      pattern = "ImagePreviewLoaded",
      callback = function(ev)
        seen[#seen + 1] = ev.data
      end,
    })
    local st = open(dir .. "/src")
    goto_line(st, "constants.ts")
    tree._activate(st)
    goto_line(st, "avatar")
    H.wait(preview_settled(st), "the preview")
    H.wait(function()
      return #seen > 0
    end, "the event")
    local ev
    for _, d in ipairs(seen) do
      if d.url:find("avatar", 1, true) then
        ev = d
      end
    end
    H.ok(ev, "an event for the image under the cursor")
    H.eq({ dir .. "/src/constants.ts", 6, "jpeg" }, { ev.file, ev.lnum, ev.format })
    H.eq(nil, ev.buf)
    local n = #seen
    for _ = 1, 3 do
      tree._render_preview(st)
    end
    vim.wait(80)
    H.eq(n, #seen, "not again on a redraw")
    api.nvim_del_augroup_by_id(group)
  end)

  local usage_project = T.root .. "/tests/fixtures/usage-project"

  local function open_usage(sub, with_marker)
    reset()
    T.fresh({ uuid = { urls = T.cdn_templates() } })
    require("image_preview.index").reset()
    local dir = T.project_copy(usage_project)
    if with_marker then
      vim.fn.writefile({ "{}" }, dir .. "/package.json")
    end
    vim.o.columns, vim.o.lines = 160, 50
    local st = require("image_preview").tree(dir .. (sub or ""))
    H.wait(function()
      tree._render_tree(st)
      return not st.scanning and st.uses_ready and st.pending == 0
    end, "the index")
    return st, dir
  end

  local function rows(st)
    local out = {}
    for i, l in ipairs(lines(st.tree_buf)) do
      out[i] = vim.trim(l) .. " | " .. (right_text(st.tree_buf, i) or "")
    end
    return out
  end

  H.it("lists files that only use images, and counts both kinds", function()
    local st = open_usage()
    H.eq({
      "▾ src/ | 17 · 19 used",
      "▸ Banner.tsx | 8 used",
      "▸ Both.tsx | 1 used",
      "▸ constants.ts | 5",
      "▸ Gallery.tsx | 1 · 10 used",
      "▸ icons.ts | 9",
      "▾ brand/ | 2",
      "▸ a.ts | 1",
      "▸ b.ts | 1",
    }, rows(st))
    H.eq("17 images · 7 files · 19 uses", st.status)
  end)

  H.it("shows what a file uses, and where that is defined", function()
    local st, dir = open_usage()
    goto_line(st, "Banner.tsx")
    tree._activate(st)
    H.eq({
      "▾ Banner.tsx | 8 used",
      "▾ used here | 8",
      "IMG · 3 images | :7 → constants.ts:4",
      "BANNER | :9 → constants.ts:1",
      "IMG.hero | :10 → constants.ts:4",
      "IMG.logo | :11 → constants.ts:7",
      "hero | :12 → constants.ts:4",
      "face | :13 → constants.ts:5",
      "TOP_BANNER | :14 → constants.ts:1",
      "C.ICON_ID | :15 → constants.ts:10",
    }, vim.list_slice(rows(st), 2, 11))

    -- Enter goes to the line that uses the image, gd to the line that defines it
    goto_line(st, "IMG.logo")
    tree._activate(st)
    H.eq(dir .. "/src/Banner.tsx", api.nvim_buf_get_name(0))
    H.eq({ 11, 16 }, api.nvim_win_get_cursor(0))
    api.nvim_set_current_win(st.tree_win)
    tree._jump_to_definition(st)
    H.eq(dir .. "/src/constants.ts", api.nvim_buf_get_name(0))
    H.eq({ 7, 5 }, api.nvim_win_get_cursor(0))
    api.nvim_set_current_win(st.tree_win)

    -- a use that stands for several images shows them all in the preview
    goto_line(st, "IMG · 3 images")
    H.wait(preview_settled(st), "the preview")
    local text = table.concat(lines(st.prev_buf), "\n")
    H.ok(text:find("hero", 1, true) and text:find("avatar", 1, true) and text:find("logo", 1, true), "the whole group")
    H.ok(text:find("used at src/Banner.tsx:7", 1, true))
    H.eq(3, select(2, text:gsub(P .. "[^\n]-\n", "", 1)) > 0 and 3 or 0)
  end)

  H.it("says for each definition how often it is used", function()
    local st = open_usage()
    goto_line(st, "constants.ts")
    tree._activate(st)
    goto_line(st, "icons.ts")
    tree._activate(st)
    local all = rows(st)
    for _, want in ipairs({
      "BANNER | 4 uses  :1",
      "hero | 2 uses  :4", -- IMAGES.hero: as IMG.hero and as hero
      "avatar | 1 use  :5",
      "cart | 1 use  :2",
      "hero | may be used  :5", -- ICONS.hero: only through ICONS[name]
      "page | may be used  :6",
      "wide | 0 uses  :17", -- BY_NAME.get("avatar") is the other one
      "avatar | 1 use  :18",
    }) do
      H.ok(vim.tbl_contains(all, want), "missing row: " .. want .. "\n" .. table.concat(all, "\n"))
    end

    goto_line(st, "BANNER")
    tree._list_uses(st)
    local qf = vim.fn.getqflist()
    H.eq(4, #qf)
    H.eq({ 9, 14 }, { qf[1].lnum, qf[2].lnum })
    vim.cmd("cclose")
  end)

  H.it("knows about uses outside the directory it shows", function()
    local st, dir = open_usage("/src/brand", true)
    H.eq(dir, st.idx.root, "the whole project is indexed")
    for _ = 1, 2 do
      tree._activate(st)
      api.nvim_win_set_cursor(st.tree_win, { #lines(st.tree_buf), 0 })
    end
    H.eq({
      "▾ a.ts | 1",
      "▾ defined here | 1",
      "LOGO | 1 use  :1",
      "▾ b.ts | 1",
      "▾ defined here | 1",
      "LOGO | may be used  :1",
    }, rows(st))
  end)

  H.it("starts with directories closed when there are very many files", function()
    reset()
    T.fresh()
    require("image_preview.index").reset()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir .. "/many/deep", "p")
    for i = 1, 205 do
      vim.fn.writefile({ ('export const P%d = "%s/hero.png";'):format(i, T.serve()) }, ("%s/many/%sf%d.ts"):format(dir, i % 2 == 0 and "deep/" or "", i))
    end
    local st = require("image_preview").tree(dir)
    H.wait(function()
      return not st.scanning and st.uses_ready
    end, "the index")
    H.eq({ "▸ many/ | 205" }, rows(st))
    H.eq("205 images · 205 files", st.status)
    tree._activate(st)
    H.eq(105, #lines(st.tree_buf), "103 files, one closed directory")
  end)
end)
