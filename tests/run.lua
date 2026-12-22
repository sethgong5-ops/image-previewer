-- Run all tests:   nvim --headless -u NONE -l tests/run.lua
-- Run some tests:  nvim --headless -u NONE -l tests/run.lua scan kitty
local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(here, ":p:h:h")

vim.opt.runtimepath:prepend(root)
package.path = root .. "/tests/?.lua;" .. package.path
vim.o.swapfile = false
vim.o.termguicolors = true
vim.cmd("runtime plugin/image_preview.lua")

-- Tests must not touch the real cache.
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
_G.TEST_TMP = tmp
_G.TEST_ROOT = root

local only = {}
for _, a in ipairs(_G.arg or {}) do
  only[#only + 1] = a
end

local files = vim.fn.sort(vim.fn.glob(root .. "/tests/*_spec.lua", false, true))
for _, f in ipairs(files) do
  local name = vim.fn.fnamemodify(f, ":t:r"):gsub("_spec$", "")
  local wanted = #only == 0
  for _, o in ipairs(only) do
    if name == o then
      wanted = true
    end
  end
  if wanted then
    dofile(f)
  end
end

local failed = require("harness").run()
pcall(function()
  require("helpers").stop_server()
end)
vim.fn.delete(tmp, "rf")
os.exit(failed == 0 and 0 or 1)
