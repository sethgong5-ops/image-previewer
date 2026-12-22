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

--- the first chunk of a virtual line that is not just room to its left
local function first(virt_line)
  for _, chunk in ipairs(virt_line or {}) do
    if vim.trim(chunk[1]) ~= "" then
      return chunk
    end
  end
  return { "" }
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
      H.eq(string.rep(" ", 9), hero[r][1][1], "under the URL: two cells of indent, then `hero: \"`")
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
    H.eq(string.rep(" ", 13) .. "✗ notFound: HTTP 404", text_of(m[9][1]))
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
    local row = marks(buf)[1][1]
    H.eq(4, #row)
    -- each under its own URL
    local line = api.nvim_buf_get_lines(buf, 0, 1, false)[1]
    local first_at = line:find("http", 1, true) - 1
    local second_at = line:find("http", first_at + 5, true) - 1
    H.eq(string.rep(" ", first_at), row[1][1])
    H.eq(12, vim.fn.strdisplaywidth(row[2][1]))
    H.eq(string.rep(" ", second_at - first_at - 12), row[3][1])
    H.eq(6, vim.fn.strdisplaywidth(row[4][1]), "avatar is square: 3 rows = 60px = 6 cells")
    H.ok(row[2][2] ~= row[4][2], "each image has its own id")
  end)

  H.it("works out where images go: under their constant, moved only as far as needed", function()
    local lay = inline._layout
    -- room enough: each where it wants to be
    H.eq({ 4, 30 }, lay({ { col = 4, width = 12 }, { col = 30, width = 6 } }, 80))
    -- the second would overlap the first: it moves right, one cell apart
    H.eq({ 4, 17 }, lay({ { col = 4, width = 12 }, { col = 10, width = 6 } }, 80))
    -- a group: all at the same column, in their order
    H.eq({ 10, 23, 36 }, lay({ { col = 10, width = 12 }, { col = 10, width = 12 }, { col = 10, width = 12 } }, 80))
    -- it would run past the window: moved left until it fits
    H.eq({ 68 }, lay({ { col = 75, width = 12 }, }, 80))
    -- several: the last one fits, the ones before it make room
    H.eq({ 49, 62, 75 }, lay({ { col = 60, width = 12 }, { col = 70, width = 12 }, { col = 78, width = 5 } }, 80))
    -- more than fits side by side: from the left edge, the rest runs off to the right
    H.eq({ 0, 13, 26 }, lay({ { col = 5, width = 12 }, { col = 6, width = 12 }, { col = 7, width = 12 } }, 30))
    -- no window known: only overlaps are resolved
    H.eq({ 100, 113 }, lay({ { col = 100, width = 12 }, { col = 100, width = 12 } }, nil))
  end)

  H.it("counts screen cells, not bytes, to find the column: tabs and wide characters", function()
    T.fresh()
    local base = T.serve()
    local buf = open(vim.fn.tempname() .. ".ts")
    vim.bo[buf].tabstop = 4
    vim.wo.wrap = false
    api.nvim_buf_set_lines(buf, 0, -1, false, {
      ('\tconst 图片 = "%s/hero.png";'):format(base),
      ('const a = 1;\tconst b = "%s/hero.png";'):format(base),
    })
    inline.enable(buf)
    H.wait(settled(buf), "images to load")
    local m = marks(buf)
    -- a tab of 4, "const " 6, two wide characters 4, " = " 3, the quote 1
    H.eq(string.rep(" ", 4 + 6 + 4 + 3 + 1), m[1][1][1][1])
    H.ok(vim.startswith(m[1][1][2][1], P))
    -- "const a = 1;" is 12 cells, the tab takes it to 16, then `const b = "` 11
    H.eq(string.rep(" ", 16 + 11), m[2][1][1][1])
    -- another tab width moves the image with the text
    vim.bo[buf].tabstop = 8
    inline._render(buf)
    m = marks(buf)
    H.eq(string.rep(" ", 8 + 6 + 4 + 3 + 1), m[1][1][1][1])
    vim.wo.wrap = true
  end)

  H.it("keeps the image in the window: moved left when its constant is near the right edge", function()
    T.fresh()
    local base = T.serve()
    local buf = open(vim.fn.tempname() .. ".ts")
    vim.wo.wrap = false
    local width = api.nvim_win_get_width(0) - vim.fn.getwininfo(api.nvim_get_current_win())[1].textoff
    local before = string.rep("x", width - 12)
    api.nvim_buf_set_lines(buf, 0, -1, false, { ('%s "%s/hero.png"'):format(before, base) })
    inline.enable(buf)
    H.wait(settled(buf), "images to load")
    local row = marks(buf)[1][1]
    -- the URL starts 10 cells before the edge, the image is 12 wide
    H.eq(string.rep(" ", width - 12), row[1][1])
    H.eq(12, vim.fn.strdisplaywidth(row[2][1]))
    -- a narrower window: laid out again, the same image, nothing sent again
    local hl, written = row[2][2], #T.written()
    vim.cmd("vsplit")
    local narrow = api.nvim_win_get_width(0) - vim.fn.getwininfo(api.nvim_get_current_win())[1].textoff
    H.ok(narrow < width - 12, "the window got narrower")
    inline._render(buf)
    row = marks(buf)[1][1]
    H.eq(string.rep(" ", narrow - 12), row[1][1])
    H.eq(hl, row[2][2])
    H.eq(written, #T.written(), "nothing was sent again")
    vim.cmd("only")
    vim.wo.wrap = true
  end)

  H.it("follows the text when the window is scrolled sideways, and the screen row of a wrapped line", function()
    T.fresh()
    local base = T.serve()
    local buf = open(vim.fn.tempname() .. ".ts")
    local width = api.nvim_win_get_width(0) - vim.fn.getwininfo(api.nvim_get_current_win())[1].textoff
    local before = string.rep("x", width + 20)
    api.nvim_buf_set_lines(buf, 0, -1, false, { ('%s "%s/hero.png"'):format(before, base) })
    -- wrapped: the URL is in the second screen row, 22 cells in
    vim.wo.wrap = true
    inline.enable(buf)
    H.wait(settled(buf), "images to load")
    H.eq(string.rep(" ", 22), marks(buf)[1][1][1][1])
    -- not wrapped and scrolled 40 cells to the right: the text is at width + 22 - 40
    vim.wo.wrap = false
    vim.fn.winrestview({ leftcol = 40 })
    inline._render(buf)
    H.eq(string.rep(" ", width + 22 - 40), marks(buf)[1][1][1][1])
    -- scrolled past it: at the left edge
    vim.fn.winrestview({ leftcol = width + 60 })
    inline._render(buf)
    H.ok(vim.startswith(marks(buf)[1][1][1][1], P), "no room to its left")
    vim.fn.winrestview({ leftcol = 0 })
    vim.wo.wrap = true
  end)

  H.it("asks Neovim where the text is: showbreak, breakindent and text other plugins put in the line", function()
    T.fresh()
    local base = T.serve()
    local buf = open(vim.fn.tempname() .. ".ts")
    local width = api.nvim_win_get_width(0) - vim.fn.getwininfo(api.nvim_get_current_win())[1].textoff
    local before = string.rep("x", width + 20)
    api.nvim_buf_set_lines(buf, 0, -1, false, {
      ('    %s "%s/hero.png"'):format(before, base),
      ('const a = "%s/hero.png"'):format(base),
    })
    vim.wo.wrap = true
    vim.wo.breakindent = true
    vim.o.showbreak = ">> "
    inline.enable(buf)
    H.wait(settled(buf), "images to load")
    -- second screen row: 3 of 'showbreak', 4 of the indent repeated, then 26 cells of text
    H.eq(string.rep(" ", 3 + 4 + 26), marks(buf)[1][1][1][1])
    vim.o.showbreak = ""
    vim.wo.breakindent = false
    inline._render(buf)
    H.eq(string.rep(" ", 26), marks(buf)[1][1][1][1])
    if vim.fn.has("nvim-0.10") == 1 then
      -- an inlay hint before the value pushes the text, and the image with it
      H.eq(string.rep(" ", 11), marks(buf)[2][1][1][1])
      local ns = api.nvim_create_namespace("test_hint")
      api.nvim_buf_set_extmark(buf, ns, 1, 7, { virt_text = { { ": string", "Comment" } }, virt_text_pos = "inline" })
      inline._render(buf)
      H.eq(string.rep(" ", 11 + 8), marks(buf)[2][1][1][1])
    end
  end)

  H.it("moves an image when text is typed before its constant, without loading anything again", function()
    T.fresh()
    local base = T.serve()
    local buf = open(vim.fn.tempname() .. ".ts")
    api.nvim_buf_set_lines(buf, 0, -1, false, { ('x = "%s/hero.png"'):format(base) })
    inline.enable(buf)
    H.wait(settled(buf), "images to load")
    local row = marks(buf)[1][1]
    H.eq(string.rep(" ", 5), row[1][1])
    local hl = row[2][2]
    local written = #T.written()
    api.nvim_buf_set_text(buf, 0, 0, 0, 0, { "const longer_" })
    inline._render(buf)
    row = marks(buf)[1][1]
    H.eq(string.rep(" ", 5 + 13), row[1][1])
    H.eq(hl, row[2][2], "the same image in the terminal")
    H.eq(written, #T.written(), "nothing was sent again")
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
      return vim.startswith(first(marks(buf)[302][1])[1], P)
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
      return m and #m == 3 and vim.startswith(first(m[1])[1], P)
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
