-- Times the tree and the inline view on a big project, from inside Neovim,
-- with a pretend terminal and a local web server for the images.
--
--   node tests/manual/scale/gen.js /tmp/scale
--   SCALE_DIR=/tmp/scale CACHE=/tmp/scale-cache nvim --headless -u NONE -l tests/manual/scale/views.lua
--
-- Every uuid gets its own URL on the local server, so every image is
-- downloaded and converted on its own, as it would be for real.
local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(here, ":p:h:h:h:h")
vim.opt.runtimepath:prepend(root)
vim.o.swapfile = false; vim.o.termguicolors = true
vim.o.columns, vim.o.lines = 160, 50
local uv = vim.uv or vim.loop
local port = 18766
local job = vim.fn.jobstart({ "python3", "-m", "http.server", tostring(port), "--bind", "127.0.0.1" }, { cwd = root .. "/tests/fixtures/images" })
vim.wait(1500)
local written = 0
require("image_preview.term")._writer = function(data) written = written + #data end
require("image_preview").setup({ backend = "kitty", cell_size = { 10, 20 }, cache_dir = os.getenv("CACHE") or vim.fn.tempname(),
  uuid = { urls = { ("http://127.0.0.1:%d/coupon.png?u={id}"):format(port) } } })
vim.cmd("cd " .. vim.fn.fnameescape((assert(os.getenv("SCALE_DIR"), "set SCALE_DIR to the directory gen.js wrote to"))))
local tree = require("image_preview.tree")
local fetch = require("image_preview.fetch")
local images = require("image_preview.images")
local inline = require("image_preview.inline")
local function ms(t) return (uv.hrtime() - t) / 1e6 end
local function timed(label, fn)
  local t = uv.hrtime(); fn(); print(("%-58s %7.1f ms"):format(label, ms(t)))
end
local function settle()
  vim.wait(20000, function()
    vim.wait(150)
    return true
  end, 200)
  vim.wait(600)
end

local t0 = uv.hrtime()
local st
timed("ImgTree: until the window is there", function() st = require("image_preview").tree(".") end)
vim.wait(60000, function() return not st.scanning end, 5)
print(("%-58s %7.1f ms   (%s)"):format("ImgTree: until the names are listed", ms(t0), st.status))
vim.wait(60000, function() return st.uses_ready end, 5)
print(("%-58s %7.1f ms   (%s)"):format("ImgTree: until the uses are known", ms(t0), st.status))
print("rows at the start: " .. #vim.api.nvim_buf_get_lines(st.tree_buf, 0, -1, false))
timed("open src/ (2,020 file rows)", function() tree._activate(st) end)
print("rows: " .. #vim.api.nvim_buf_get_lines(st.tree_buf, 0, -1, false))
for i, l in ipairs(vim.api.nvim_buf_get_lines(st.tree_buf, 0, -1, false)) do
  if l:find("c3.ts", 1, true) then vim.api.nvim_win_set_cursor(st.tree_win, { i, 0 }) end
end
timed("open c3.ts (500 definitions)", function() tree._activate(st) end)
timed("draw the tree again (nothing changed)", function() tree._render_tree(st) end)
settle()
print(("downloads after opening a file of 500 uuids: %d; images in the terminal: %d"):format(fetch._stats.downloads, images.count()))
timed("Tab: thumbnails inside the tree", function() tree._toggle_thumbs(st) end)
settle(); tree._render_tree(st)
print(("downloads with thumbnails on: %d; images in the terminal: %d"):format(fetch._stats.downloads, images.count()))
-- walk through the 500 rows
local worst = 0
for step = 1, 25 do
  vim.cmd("normal! 20j"); vim.cmd("redraw")
  local t = uv.hrtime(); tree._render_tree(st); worst = math.max(worst, ms(t))
  settle(); tree._render_tree(st)
end
print(("walked 500 rows: slowest redraw %.1f ms; downloads %d; images in the terminal: %d (limit %d + what is on screen)"):format(worst, fetch._stats.downloads, images.count(), images.max_small))
tree._close(st)

-- inline view of a constants file with 500 uuids
vim.cmd("edit src/c5.ts")
local buf = vim.api.nvim_get_current_buf()
timed("ImgInline on a file with 500 uuids", function() inline.enable(buf) end)
settle()
worst = 0
for step = 1, 30 do
  vim.cmd("normal! \6"); vim.cmd("redraw")
  local t = uv.hrtime(); inline._render(buf); worst = math.max(worst, ms(t))
  settle(); inline._render(buf)
end
local hl = 0
for name in pairs(vim.api.nvim_get_hl(0, {})) do if name:match("^ImagePreviewId") then hl = hl + 1 end end
print(("paged through it: slowest redraw %.1f ms; downloads in all %d; images in the terminal: %d; highlight groups ever made: %d; sent to the terminal: %.1f MB"):format(worst, fetch._stats.downloads, images.count(), hl, written / 1e6))
print(("Lua memory: %.0f MB"):format(collectgarbage("count") / 1024))
vim.fn.jobstop(job)
vim.cmd("qa!")
