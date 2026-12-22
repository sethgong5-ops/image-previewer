-- Times the name index on a big project, from inside Neovim.
--
--   node tests/manual/scale/gen.js /tmp/scale
--   SCALE_DIR=/tmp/scale CACHE=/tmp/scale-cache nvim --headless -u NONE -l tests/manual/scale/index.lua
--
-- Run it twice with the same CACHE: the first run builds the index from
-- nothing, the second reads the cache file. Nothing is downloaded.
local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(here, ":p:h:h:h:h")
vim.opt.runtimepath:prepend(root)
vim.o.swapfile = false
local uv = vim.uv or vim.loop
local dir = assert(os.getenv("SCALE_DIR"), "set SCALE_DIR to the directory gen.js wrote to")
dir = uv.fs_realpath(dir)

require("image_preview").setup({
  backend = "none",
  uuid = { urls = { "http://127.0.0.1:9/{id}.png" } },
  cache_dir = os.getenv("CACHE") or vim.fn.tempname(),
})
vim.cmd("cd " .. vim.fn.fnameescape(dir))
local index = require("image_preview.index")
local refs = require("image_preview.refs")

local t0 = uv.hrtime()
local idx = index.get(dir)
index.want_uses(idx)
vim.wait(120000, function()
  return idx.status == "ready" and idx.uses_ready
end, 5)
local s = idx.stats
print(("index ready after %.0f ms: %d files, %d names, %d images, %d uses"):format((uv.hrtime() - t0) / 1e6, s.files, s.names, s.images, s.uses))
print(("  from the cache file: %s (read in %.0f ms) · files read again: %d · names %.0f ms · uses %.0f ms"):format(tostring(s.from_cache), s.load_ms or 0, s.read, s.names_ms, s.uses_ms or 0))

local t1 = uv.hrtime()
index.summary(idx)
print(("who uses what, for the whole project: %.0f ms"):format((uv.hrtime() - t1) / 1e6))

vim.cmd("edit src/t7.tsx")
local buf = vim.api.nvim_get_current_buf()
t1 = uv.hrtime()
local out = refs.provide(buf, { { 1, 60 } }, function() end)
print(("references of a .tsx buffer: %.1f ms (%d lines with images)"):format((uv.hrtime() - t1) / 1e6, vim.tbl_count(out)))

t1 = uv.hrtime()
index.update_file(dir .. "/src/c3.ts")
print(("after saving one constants file: %.0f ms"):format((uv.hrtime() - t1) / 1e6))

index.flush()
vim.wait(3000, function()
  return idx.stats.save_ms ~= nil
end, 20)
collectgarbage()
print(("cache file: %.1f MB, written in %.0f ms · Lua memory %.0f MB"):format((s.cache_bytes or 0) / 1e6, s.save_ms or 0, collectgarbage("count") / 1024))
vim.cmd("qa!")
