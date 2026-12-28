local H = require("harness")
local T = require("helpers")
local inline = require("image_preview.inline")
local loader = require("image_preview.loader")

local api = vim.api
local P = "\244\142\187\174"

local function open(path)
  vim.cmd("silent! %bwipeout!")
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  return api.nvim_get_current_buf()
end

--- extmarks of the inline namespace: { [lnum] = virt_lines }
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

local function settled(buf)
  return function()
    for _, vl in pairs(marks(buf)) do
      if text_of(vl[1]):find("⋯", 1, true) then
        return false
      end
    end
    return true
  end
end

H.describe("inline thumbnails", function()
  T.serve()

  H.it("reserves three rows under every image line at once, then fills them", function()
    T.fresh()
    T.add_getimg()
    local dir = T.project_copy()
    local buf = open(dir .. "/src/constants.ts")
    require("image_preview").inline("on")

    local m = marks(buf)
    local lnums = vim.tbl_keys(m)
    table.sort(lnums)
    H.eq({ 5, 6, 7, 8, 9, 10 }, lnums)
    for _, l in ipairs(lnums) do
      H.eq(3, #m[l], "rows reserved under line " .. l)
    end
    H.match("⋯ hero", text_of(m[5][1]))

    H.wait(settled(buf), "images to load")
    m = marks(buf)
    -- hero is 1200x630; with 10x20 cells and 3 rows that is 60px high, 114px wide -> 12 cells
    local hero = m[5]
    for r = 1, 3 do
      H.eq("  ", hero[r][1][1], "indent like the code")
      local chunk = hero[r][2]
      H.eq(12, vim.fn.strdisplaywidth(chunk[1]))
      H.ok(vim.startswith(chunk[1], P), "placeholder text")
      H.match("^ImagePreviewId%d+$", chunk[2])
    end
    -- the highlight group's foreground colour is the image id sent to the terminal
    local hl = hero[1][2][2]
    local id = tonumber(hl:match("%d+$"))
    H.eq(id, api.nvim_get_hl(0, { name = hl }).fg)
    H.match(("\27_Ga=T,U=1,q=2,f=100,t=f,i=%d,c=12,r=3;"):format(id), T.written())
  end)

  H.it("sizes thumbnails by aspect ratio and caps the width", function()
    T.fresh()
    T.add_getimg()
    local dir = T.project_copy()
    local buf = open(dir .. "/src/pages/Home.tsx")
    inline.enable(buf)
    H.wait(settled(buf), "images to load")
    local m = marks(buf)
    H.eq(12, vim.fn.strdisplaywidth(m[4][1][2][1]), "hero 1200x630")
    -- wide.png is 1600x200: capped at 24 cells, which makes it 2 rows high (1 would be 30px, it needs 30/20)
    H.eq(24, vim.fn.strdisplaywidth(m[5][1][2][1]), "wide 1600x200")
    H.ok(vim.startswith(m[5][2][2][1], P), "second row drawn")
    H.eq(string.rep(" ", 24), m[5][3][2][1], "third row blank")
  end)

  H.it("shows what failed in one row, without an image", function()
    T.fresh()
    T.add_getimg()
    local dir = T.project_copy()
    local buf = open(dir .. "/src/constants.ts")
    inline.enable(buf)
    H.wait(settled(buf), "images to load")
    local m = marks(buf)
    H.eq(1, #m[9])
    H.eq("  ✗ notFound: HTTP 404", text_of(m[9][1]))
    H.eq("DiagnosticError", m[9][1][2][2])
  end)

  H.it("uses the resolver for getImg(\"uuid\") lines", function()
    T.fresh()
    T.add_getimg()
    local dir = T.project_copy()
    local buf = open(dir .. "/src/constants.ts")
    inline.enable(buf)
    H.wait(settled(buf), "images to load")
    local m = marks(buf)
    -- coupon.png is 600x240 -> 60px high is 150px wide -> 15 cells
    H.eq(15, vim.fn.strdisplaywidth(m[10][1][2][1]))
    H.eq(1, T.requests("/coupon.png"))
  end)

  H.it("puts several images of one line side by side", function()
    T.fresh()
    local base = T.serve()
    local buf = open(vim.fn.tempname() .. ".ts")
    api.nvim_buf_set_lines(buf, 0, -1, false, {
      ("const pair = [\"%s/hero.png\", \"%s/avatar.jpg\"];"):format(base, base),
    })
    inline.enable(buf)
    H.wait(settled(buf), "images to load")
    -- each image is followed by the size of its original
    local row = marks(buf)[1][1]
    H.eq(7, #row)
    H.eq(12, vim.fn.strdisplaywidth(row[1][1]))
    H.eq(" ", row[2][1])
    H.eq(6, vim.fn.strdisplaywidth(row[5][1]), "avatar is square: 3 rows = 60px = 6 cells")
    H.ok(row[1][2] ~= row[5][2], "each image has its own id")
    -- without them, the images stand next to each other
    require("image_preview").setup({ inline = { info = false } })
    inline._render(buf)
    row = marks(buf)[1][1]
    H.eq(3, #row)
    H.eq(" ", row[2][1])
    H.eq(6, vim.fn.strdisplaywidth(row[3][1]))
  end)

  H.it("says beside a thumbnail how big the original is, in two rows", function()
    T.fresh()
    local base = T.serve()
    local buf = open(vim.fn.tempname() .. ".ts")
    api.nvim_buf_set_lines(buf, 0, -1, false, {
      ("  const hero = \"%s/hero.png\";"):format(base),
      ("const gone = \"%s/missing.png\";"):format(base),
      ("const logo = \"%s/logo.svg\";"):format(base),
    })
    inline.enable(buf)
    H.wait(settled(buf), "images to load")
    local m = marks(buf)
    -- indent, picture, space, note: pixels in the first row, bytes in the second
    H.eq(4, #m[1][1])
    H.eq({ "1200×630", "Comment" }, m[1][1][4])
    H.eq({ "28 KB   ", "Comment" }, m[1][2][4])
    H.eq({ "        " }, m[1][3][4], "the third row is as wide as the others")
    -- an image that failed has nothing to say
    H.eq(1, #m[2])
    H.eq(1, #m[2][1])
    -- an SVG says its size too
    H.eq("320×96", vim.trim(m[3][1][3][1]))
    H.eq("8 KB", vim.trim(m[3][2][3][1]))
    -- the note is about the original, whatever size the thumbnail has
    local e = loader.peek(base .. "/hero.png", "thumb")
    H.ok(e.image.width < 1200)
    -- one row only: both in it
    require("image_preview").setup({ inline = { rows = 1 } })
    inline._render(buf)
    H.wait(settled(buf), "images at the new height")
    H.wait(function()
      local row = marks(buf)[1]
      return row and #row == 1 and #row[1] == 4
    end, "one row")
    H.eq("1200×630 · 28 KB", marks(buf)[1][1][4][1])
  end)

  H.it("starts at the line's indent, wherever the constant is and whatever else is shown in the line", function()
    T.fresh()
    local base = T.serve()
    local buf = open(vim.fn.tempname() .. ".ts")
    api.nvim_buf_set_lines(buf, 0, -1, false, {
      ('  const first = 1; const far_to_the_right = "%s/hero.png";'):format(base),
      ('const top = "%s/hero.png";'):format(base),
    })
    inline.enable(buf)
    H.wait(settled(buf), "images to load")
    local m = marks(buf)
    H.eq("  ", m[1][1][1][1], "the two cells of the line's own indent")
    H.ok(vim.startswith(m[1][1][2][1], P), "then the image")
    H.ok(vim.startswith(m[2][1][1][1], P), "no indent, no padding")
    if vim.fn.has("nvim-0.10") == 1 then
      -- text another plugin shows inside the line (an inlay hint) pushes
      -- the code to the right on screen; the image stays where it was
      local ns = api.nvim_create_namespace("test_hint")
      api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_text = { { "hint: ", "Comment" } }, virt_text_pos = "inline" })
      api.nvim_buf_set_extmark(buf, ns, 0, 13, { virt_text = { { ": number", "Comment" } }, virt_text_pos = "inline" })
      api.nvim_buf_set_extmark(buf, ns, 1, 9, { virt_text = { { ": string", "Comment" } }, virt_text_pos = "inline" })
      vim.cmd("redraw")
      inline._render(buf)
      local again = marks(buf)
      H.eq(m[1], again[1])
      H.eq(m[2], again[2])
    end
    -- nor does it follow the window: scrolled sideways or made narrow
    vim.wo.wrap = false
    vim.fn.winrestview({ leftcol = 10 })
    inline._render(buf)
    H.eq(m[1], marks(buf)[1])
    vim.fn.winrestview({ leftcol = 0 })
    vim.wo.wrap = true
  end)

  H.it("shows every image a resolver gives for one place, at the size it asks for", function()
    T.fresh()
    local base = T.serve()
    require("image_preview").add_resolver({
      name = "preview",
      pattern = "@preview%s+(%w+)",
      resolve = function(name)
        if name == "Gone" then
          return { images = { base .. "/missing.png" }, rows = 6 }
        end
        return { images = { base .. "/hero.png", base .. "/coupon.png" }, rows = 6, max_cols = 40 }
      end,
    })
    local buf = open(vim.fn.tempname() .. ".tsx")
    api.nvim_buf_set_lines(buf, 0, -1, false, {
      "// @preview Button",
      ("const small = \"%s/hero.png\";"):format(base),
      ("const pic = \"%s/avatar.jpg\"; // @preview Button"):format(base),
      "// @preview Gone",
    })
    inline.enable(buf)
    -- room for the size that was asked for, before anything has arrived
    local m = marks(buf)
    H.eq({ 6, 3, 6, 6 }, { #m[1], #m[2], #m[3], #m[4] })
    H.wait(settled(buf), "images to load")
    m = marks(buf)

    -- line 1: two pictures, each followed by its note
    local row = m[1][1]
    H.eq(7, #row)
    H.eq(6, #m[1])
    -- 6 rows are 120px: hero (1200x630) is 229px wide then, coupon (600x240) 300px
    H.eq(23, vim.fn.strdisplaywidth(row[1][1]), "hero")
    H.eq(30, vim.fn.strdisplaywidth(row[5][1]), "coupon")
    H.ok(vim.startswith(m[1][6][1][1], P), "all six rows hold the picture")
    H.eq("1200×630", vim.trim(row[3][1]))

    -- line 2: the same image written as a URL keeps the usual size
    H.eq(3, #m[2])
    H.eq(12, vim.fn.strdisplaywidth(m[2][1][1][1]))
    -- and they are two PNGs: the large one is made for its size, not blown up
    local usual = loader.peek(base .. "/hero.png", "thumb").image
    local large = loader.peek(base .. "/hero.png", "thumb", { cols = 40, rows = 6 }).image
    H.ok(usual.path ~= large.path)
    H.ok(usual.height <= 64 and large.height > 100, ("%d and %d pixels high"):format(usual.height, large.height))
    H.ok(row[1][2] ~= m[2][1][1][2], "and two images in the terminal")

    -- line 3: images of different heights; the tallest decides, the short one has room below it
    H.eq(6, #m[3])
    H.eq(6, vim.fn.strdisplaywidth(m[3][1][1][1]), "avatar at the usual size")
    H.ok(vim.startswith(m[3][3][1][1], P))
    H.eq({ string.rep(" ", 6) }, m[3][4][1], "below the avatar")
    H.eq({ string.rep(" ", 6) }, m[3][6][1])
    H.eq(23, vim.fn.strdisplaywidth(m[3][6][5][1]), "the hero's last row, in line with the others")
    for r = 2, 6 do
      H.eq(vim.fn.strdisplaywidth(text_of(m[3][1])), vim.fn.strdisplaywidth(text_of(m[3][r])), "row " .. r .. " is as wide as the first")
    end

    -- line 4: what failed needs one row, whatever size was asked for
    H.eq(1, #m[4])
    H.match("HTTP 404", text_of(m[4][1]))
    require("image_preview").remove_resolver("preview")
  end)

  H.it("only loads images near the window", function()
    T.fresh()
    local base = T.serve()
    T.clear_log()
    local lines = { ('a = "%s/hero.png"'):format(base) }
    for _ = 1, 300 do
      lines[#lines + 1] = "// filler"
    end
    lines[#lines + 1] = ('z = "%s/bg.png"'):format(base)
    local buf = open(vim.fn.tempname() .. ".ts")
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    api.nvim_win_set_cursor(0, { 1, 0 })
    inline.enable(buf)
    H.wait(function()
      local e = loader.peek(base .. "/hero.png", "thumb")
      return e and e.status == "ready"
    end, "first image")
    vim.wait(200)
    H.eq(nil, loader.peek(base .. "/bg.png", "thumb"), "far away image not requested")
    H.eq(0, T.requests("/bg.png"))
    H.eq(3, #marks(buf)[302], "but its rows are reserved")

    -- scrolling there loads it
    api.nvim_win_set_cursor(0, { 302, 0 })
    vim.cmd("normal! zz")
    api.nvim_exec_autocmds("WinScrolled", {})
    H.wait(function()
      local e = loader.peek(base .. "/bg.png", "thumb")
      return e and e.status == "ready"
    end, "image after scrolling")
    H.wait(function()
      return vim.startswith(marks(buf)[302][1][1][1], P)
    end, "thumbnail after scrolling")
  end)

  H.it("follows edits", function()
    T.fresh()
    local base = T.serve()
    local buf = open(vim.fn.tempname() .. ".ts")
    api.nvim_buf_set_lines(buf, 0, -1, false, { "// nothing yet" })
    inline.enable(buf)
    H.eq({}, marks(buf))
    api.nvim_buf_set_lines(buf, 1, 1, false, { ('logo = "%s/logo.svg"'):format(base) })
    api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    H.wait(function()
      return marks(buf)[2] ~= nil
    end, "mark after typing")
    api.nvim_buf_set_lines(buf, 1, 2, false, {})
    api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    H.wait(function()
      return next(marks(buf)) == nil
    end, "mark gone after deleting the line")
  end)

  H.it("picks up a resolver added later (as a project's .nvim.lua would)", function()
    T.fresh()
    local dir = T.project_copy()
    local buf = open(dir .. "/src/constants.ts")
    inline.enable(buf)
    H.eq(nil, marks(buf)[10])
    vim.fn.writefile({
      'require("image_preview").add_resolver({',
      '  name = "getImg",',
      [[  pattern = "getImg%(%s*[\"']([%w%-]+)[\"']%s*%)",]],
      '  resolve = function(id) return "http://127.0.0.1:' .. T.port() .. '/coupon.png" end,',
      "})",
    }, dir .. "/.nvim.lua")
    vim.cmd("source " .. vim.fn.fnameescape(dir .. "/.nvim.lua"))
    H.ok(marks(buf)[10] ~= nil, "line with getImg() now has a thumbnail")
  end)

  H.it("toggles off and on with :ImgInline", function()
    T.fresh()
    local dir = T.project_copy()
    local buf = open(dir .. "/src/constants.ts")
    vim.cmd("ImgInline")
    H.ok(inline.is_enabled(buf))
    H.ok(next(marks(buf)) ~= nil)
    vim.cmd("ImgInline")
    H.ok(not inline.is_enabled(buf))
    H.eq({}, marks(buf))
    vim.cmd("ImgInline on")
    vim.cmd("ImgInline off")
    H.eq({}, marks(buf))
  end)

  H.it("is one switch for all buffers: files shown later get thumbnails without asking again", function()
    T.fresh()
    T.add_getimg()
    local dir = T.project_copy()
    local first = open(dir .. "/src/constants.ts")
    vim.cmd("ImgInline")
    H.ok(next(marks(first)) ~= nil, "the file the command was given in")
    -- another file in the same window
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/components/Banner.tsx"))
    local second = api.nvim_get_current_buf()
    H.wait(function()
      return next(marks(second)) ~= nil
    end, "thumbnails in the second file")
    H.ok(inline.is_enabled(second))
    -- a third in a split; the first two keep theirs
    vim.cmd("split " .. vim.fn.fnameescape(dir .. "/src/pages/Home.tsx"))
    local third = api.nvim_get_current_buf()
    H.wait(function()
      return next(marks(third)) ~= nil
    end, "thumbnails in the third file")
    vim.cmd("buffer " .. first)
    H.ok(next(marks(first)) ~= nil)
    H.ok(next(marks(second)) ~= nil)
    -- a buffer that is not a file is left alone
    local scratch = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(scratch, 0, -1, false, { ('x = "%s/hero.png"'):format(T.serve()) })
    vim.cmd("sbuffer " .. scratch)
    vim.wait(100)
    H.ok(not inline.is_enabled(scratch))
    H.eq({}, marks(scratch))
    vim.cmd("close")
    -- off: everywhere at once, and files opened afterwards stay without
    vim.cmd("ImgInline")
    H.ok(not inline.is_everywhere())
    for _, buf in ipairs({ first, second, third }) do
      H.eq({}, marks(buf))
      H.ok(not inline.is_enabled(buf))
    end
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/components/Button.tsx"))
    vim.cmd("buffer " .. second)
    vim.wait(100)
    H.eq({}, marks(second))
    vim.cmd("only")
  end)

  H.it("switches on from a buffer without images, and off from anywhere", function()
    T.fresh()
    local dir = T.project_copy()
    open(dir .. "/src/components/Button.tsx")
    H.eq(true, require("image_preview").inline())
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/constants.ts"))
    local buf = api.nvim_get_current_buf()
    H.wait(function()
      return next(marks(buf)) ~= nil
    end, "thumbnails in the next file")
    -- from the tree, which is not a file: the switch still goes off
    local st = require("image_preview").tree(dir .. "/src")
    vim.wait(100)
    H.ok(not inline.is_enabled(st.tree_buf), "the tree itself gets no thumbnail rows")
    H.eq(false, require("image_preview").inline())
    H.eq({}, marks(buf))
    require("image_preview.tree")._close(st)
    -- one buffer by itself, as before, when a buffer is named
    H.eq(true, require("image_preview").inline("on", buf))
    H.ok(next(marks(buf)) ~= nil)
    H.ok(not inline.is_everywhere())
    H.eq(false, require("image_preview").inline("off", buf))
    vim.cmd("silent! tabonly!")
  end)

  H.it("shows local files through a resolver for relative paths, and follows a file that changes", function()
    T.fresh()
    -- the resolver from the README: the project says how its paths are meant
    require("image_preview").add_resolver({
      name = "relative",
      pattern = [=[["'](%.%.?/[^"']+%.%a+)["']]=],
      resolve = function(rel, ctx)
        local images = { png = true, jpg = true, jpeg = true, gif = true, webp = true, svg = true }
        if not ctx.file or not images[rel:match("%.(%a+)$"):lower()] then
          return nil
        end
        return vim.fn.simplify(vim.fs.dirname(ctx.file) .. "/" .. rel)
      end,
    })
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir .. "/src/assets", "p")
    local function put(name)
      local f = assert(io.open(dir .. "/src/assets/logo.png", "wb"))
      f:write(require("image_preview.util").read_file(T.images .. "/" .. name, 10 * 1024 * 1024))
      f:close()
    end
    put("coupon.png")
    vim.fn.writefile({
      'import logo from "./assets/logo.png";',
      'import "./styles.css";',
      'import gone from "./assets/missing.png";',
    }, dir .. "/src/App.tsx")
    local buf = open(dir .. "/src/App.tsx")
    inline.enable(buf)
    H.wait(settled(buf), "the local image")
    local m = marks(buf)
    H.ok(vim.startswith(m[1][1][1][1], P), "the image under the import")
    H.eq(nil, m[2], "a file that is not an image is left alone")
    H.match("no such file", text_of(m[3][1]))
    local path = dir .. "/src/assets/logo.png"
    local before = loader.peek(path, "thumb")
    H.eq(600, before.image.orig.width)
    local first_hl = m[1][1][1][2]
    -- the file is replaced by another picture: the next drawing loads it again
    put("hero.png")
    H.eq(nil, loader.peek(path, "thumb"), "what was loaded is forgotten")
    inline._render(buf)
    H.wait(function()
      local e = loader.peek(path, "thumb")
      return e and e.status == "ready"
    end, "the changed image")
    H.eq(1200, loader.peek(path, "thumb").image.orig.width)
    inline._render(buf)
    H.ok(marks(buf)[1][1][1][2] ~= first_hl, "another image in the terminal")
    -- a missing file that turns up is found as well
    local f = assert(io.open(dir .. "/src/assets/missing.png", "wb"))
    f:write(require("image_preview.util").read_file(T.images .. "/hero.png", 10 * 1024 * 1024))
    f:close()
    inline._render(buf)
    H.wait(function()
      local row = marks(buf)[3]
      return row and vim.startswith(row[1][1][1], P)
    end, "the image that was missing")
    require("image_preview").remove_resolver("relative")
  end)

  H.it("retries failures on :ImgInline refresh", function()
    T.fresh()
    local base = T.serve()
    local buf = open(vim.fn.tempname() .. ".ts")
    api.nvim_buf_set_lines(buf, 0, -1, false, { ('x = "%s/late.png"'):format(base) })
    inline.enable(buf)
    H.wait(settled(buf), "the failure")
    H.match("HTTP 404", text_of(marks(buf)[1][1]))
    vim.fn.system({ "cp", T.images .. "/bg.png", T.images .. "/late.png" })
    vim.cmd("ImgInline refresh")
    H.wait(function()
      local m = marks(buf)[1]
      return m and #m == 3 and vim.startswith(m[1][1][1], P)
    end, "image after refresh")
    os.remove(T.images .. "/late.png")
  end)

  H.it("falls back to a text line when the terminal cannot draw", function()
    T.fresh({ backend = "none" })
    local dir = T.project_copy()
    local buf = open(dir .. "/src/constants.ts")
    inline.enable(buf)
    local m = marks(buf)
    H.eq(1, #m[5])
    H.eq("  ▨ hero", text_of(m[5][1]))
    H.eq("", T.written())
  end)

  H.it("sends bytes instead of a path over SSH, and wraps for tmux", function()
    T.fresh({ transfer = "direct" })
    local old = vim.env.TMUX
    vim.env.TMUX = "/tmp/tmux-0/default,1,0"
    local base = T.serve()
    local buf = open(vim.fn.tempname() .. ".ts")
    api.nvim_buf_set_lines(buf, 0, -1, false, { ('x = "%s/bg.png"'):format(base) })
    inline.enable(buf)
    H.wait(settled(buf), "image")
    vim.env.TMUX = old
    H.match("^\27Ptmux;\27\27_Ga=T,U=1,q=2,f=100,t=d,i=%d+,c=6,r=3,m=[01];", T.written())
  end)
  H.it("announces each image once, when its file is there", function()
    T.fresh()
    T.add_getimg()
    local dir = T.project_copy()
    local seen = {}
    local group = api.nvim_create_augroup("image_preview_test", { clear = true })
    api.nvim_create_autocmd("User", {
      group = group,
      pattern = "ImagePreviewLoaded",
      callback = function(ev)
        seen[#seen + 1] = ev.data
        error("a listener that fails") -- must not disturb anything
      end,
    })
    local buf = open(dir .. "/src/constants.ts")
    inline.enable(buf)
    H.wait(function()
      return #seen >= 5
    end, "the events")
    vim.wait(100)
    for _ = 1, 3 do
      inline._render(buf)
    end
    vim.wait(100)
    H.eq(5, #seen, "hero, avatar, logo, the empty gif and the coupon: once each, the 404 not at all")
    table.sort(seen, function(a, b)
      return a.lnum < b.lnum
    end)
    local first = seen[1]
    H.eq({ 5, buf, "png" }, { first.lnum, first.buf, first.format })
    H.match("/hero%.png$", first.url)
    H.eq(dir .. "/src/constants.ts", first.file)
    H.eq(vim.fn.getfsize(T.images .. "/hero.png"), vim.fn.getfsize(first.path), "the file as downloaded, not the thumbnail")
    H.eq("jpeg", seen[2].format)
    H.eq("svg", seen[3].format)
    -- drawing went on although the listener failed
    H.eq(3, #marks(buf)[5])
    H.ok(vim.startswith(vim.trim(text_of(marks(buf)[5][1])), P))
    -- again after the view was switched off and on, since that is a new showing
    inline.disable(buf)
    inline.enable(buf)
    H.wait(function()
      return #seen >= 10
    end, "the events of the second showing")
    api.nvim_del_augroup_by_id(group)
  end)
end)
