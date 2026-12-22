-- Check `lsp = true` against a real TypeScript language server.
--
--   LSP_CMD="typescript-language-server --stdio" \
--     nvim --headless -u NONE -l tests/manual/lsp_real.lua
--
-- Copies tests/fixtures/usage-project to a temp dir, opens its .tsx files,
-- and prints for every line what the text alone says and what is shown once
-- the server has answered. Nothing is downloaded.
local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(here, ":p:h:h:h")
vim.opt.runtimepath:prepend(root)
vim.o.swapfile = false

local cmd = vim.split(os.getenv("LSP_CMD") or "typescript-language-server --stdio", " ", { trimempty = true })
local dir = vim.fn.tempname()
vim.fn.system({ "cp", "-r", root .. "/tests/fixtures/usage-project", dir })
dir = (vim.uv or vim.loop).fs_realpath(dir)
vim.cmd("cd " .. vim.fn.fnameescape(dir))

local refs = require("image_preview.refs")
local index = require("image_preview.index")
local config = require("image_preview.config")
config.setup({ backend = "none", uuid = { urls = { "https://cdn.example.com/{id}.png" } }, cache_dir = vim.fn.tempname() })

local function records(buf)
  local out = refs.provide(buf, { { 1, vim.api.nvim_buf_line_count(buf) } }, function() end)
  local lines = {}
  for lnum, list in pairs(out) do
    local names = {}
    for _, r in ipairs(list) do
      names[#names + 1] = r.url:match("[^/]+$") .. (r.more and (" +" .. r.more) or "")
    end
    lines[lnum] = table.concat(names, ", ")
  end
  return lines
end

local failed = false
for _, file in ipairs({ "Banner.tsx", "Gallery.tsx", "Both.tsx" }) do
  vim.cmd("edit " .. dir .. "/src/" .. file)
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].filetype = "typescriptreact"
  config.setup({ lsp = false })
  refs.provide(buf, { { 1, 1 } }, function() end)
  vim.wait(10000, function()
    return index.for_file(vim.api.nvim_buf_get_name(buf)).status == "ready"
  end)
  local by_text = records(buf)

  config.setup({ lsp = true })
  local id = vim.lsp.start({ name = "ts", cmd = cmd, root_dir = dir }, { bufnr = buf })
  assert(id, "could not start: " .. table.concat(cmd, " "))
  vim.wait(10000, function()
    local c = vim.lsp.get_client_by_id(id)
    return c and c.server_capabilities ~= nil
  end)
  local started = (vim.uv or vim.loop).hrtime()
  local with_lsp, checks
  -- ask until every use on screen has a settled answer (a server that is
  -- still loading the project is asked again after 1, 3 and 8 seconds)
  vim.wait(20000, function()
    with_lsp = records(buf)
    checks = refs._checks(buf)
    local n, settled = 0, 0
    for _, c in pairs(checks) do
      n = n + 1
      settled = settled + (c.settled and 1 or 0)
    end
    return n > 0 and n == settled
  end, 200)
  local n, settled = 0, 0
  for _, c in pairs(checks) do
    n, settled = n + 1, settled + (c.settled and 1 or 0)
  end
  print(("\n== %s   (%s, %d of %d uses confirmed after %.1f s)"):format(file, table.concat(cmd, " "):match("[^/]+$"), settled, n, ((vim.uv or vim.loop).hrtime() - started) / 1e9))
  for lnum, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if by_text[lnum] or with_lsp[lnum] then
      local same = by_text[lnum] == with_lsp[lnum]
      print(("%3d  %-48s text: %-40s lsp: %s"):format(lnum, vim.trim(line):sub(1, 48), by_text[lnum] or "-", same and "same" or (with_lsp[lnum] or "-")))
    end
  end
  failed = failed or settled == 0
end
vim.cmd(failed and "cq!" or "qa!")
