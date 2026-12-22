-- Shared by the tests: a local web server for the sample images, a fake
-- terminal that records what is written to it, and a fresh configuration.
local H = require("harness")
local M = {}

M.root = _G.TEST_ROOT
M.images = M.root .. "/tests/fixtures/images"
M.project = M.root .. "/tests/fixtures/project"

local server

--- Serve tests/fixtures/images on a local port. Returns the base URL.
function M.serve()
  if server then
    return server.base
  end
  local port = 20000 + ((vim.uv or vim.loop).os_getpid() % 20000)
  local log = {}
  local job = vim.fn.jobstart({ "python3", M.root .. "/tests/fixtures/server.py", tostring(port), M.images }, {
    cwd = M.images,
    on_stderr = function(_, data)
      for _, l in ipairs(data) do
        if l ~= "" then
          log[#log + 1] = l
        end
      end
    end,
  })
  assert(job > 0, "could not start the test web server")
  server = { job = job, base = ("http://127.0.0.1:%d"):format(port), log = log, port = port }
  H.wait(function()
    vim.fn.system({ "curl", "-s", "-o", "/dev/null", server.base .. "/hero.png" })
    return vim.v.shell_error == 0
  end, "the test web server", 10000)
  M.clear_log()
  return server.base
end

function M.port()
  M.serve()
  return server.port
end

--- How many requests for a path the server saw.
function M.requests(path)
  vim.wait(50)
  local n = 0
  for _, l in ipairs(server.log) do
    if l:find('"GET ' .. path, 1, true) then
      n = n + 1
    end
  end
  return n
end

function M.clear_log()
  vim.wait(50)
  for i = #server.log, 1, -1 do
    server.log[i] = nil
  end
end

function M.stop_server()
  if server then
    vim.fn.jobstop(server.job)
    server = nil
  end
end

local written = {}

--- Start from scratch: default options plus `opts`, an empty cache, a fake
--- terminal that only records, nothing loaded.
function M.fresh(opts)
  local config = require("image_preview.config")
  local dir = vim.fn.tempname()
  opts = vim.tbl_deep_extend("force", { cache_dir = dir, backend = "kitty", cell_size = { 10, 20 } }, opts or {})
  config.reset()
  config.setup(opts)
  require("image_preview.loader").reset()
  -- an index left by an earlier test must not save itself into the new cache
  require("image_preview.index").reset()
  require("image_preview.player").reset()
  require("image_preview.inline").set_everywhere(false)
  require("image_preview.images")._reset(0x010000)
  local fetch = require("image_preview.fetch")
  fetch._stats.downloads, fetch._stats.conversions = 0, 0
  fetch._forget()
  written = {}
  if server then
    M.clear_log()
  end
  require("image_preview.term")._writer = function(data)
    written[#written + 1] = data
  end
  return dir
end

--- Everything written to the terminal since fresh().
function M.written()
  return table.concat(written)
end

M.uuid_project = M.root .. "/tests/fixtures/uuid-project"

--- uuid.urls for the two pretend CDNs of the test server.
function M.cdn_templates()
  local base = M.serve()
  return { base .. "/cdn-a/{id}.png", base .. "/cdn-b/{id}.png" }
end

M.UUID = {
  a = "11111111-1111-4111-8111-111111111111", -- on cdn-a
  b = "22222222-2222-4222-8222-222222222222", -- on cdn-b
  none = "33333333-3333-4333-8333-333333333333", -- on neither
  b2 = "44444444-4444-4444-8444-444444444444", -- on cdn-b
}

--- The project fixture copied to a temp dir, with PORT filled in.
---@param src string|nil another fixture directory
function M.project_copy(src)
  local dst = vim.fn.tempname()
  vim.fn.system({ "cp", "-r", src or M.project, dst })
  local port = tostring(M.port())
  for _, f in ipairs(vim.fn.glob(dst .. "/**/*", false, true)) do
    if vim.fn.isdirectory(f) == 0 then
      local lines = vim.fn.readfile(f)
      for i, l in ipairs(lines) do
        lines[i] = l:gsub("PORT", port)
      end
      vim.fn.writefile(lines, f)
    end
  end
  return (vim.uv or vim.loop).fs_realpath(dst)
end

function M.add_getimg()
  require("image_preview").add_resolver({
    name = "getImg",
    pattern = [[getImg%(%s*["']([%w%-]+)["']%s*%)]],
    resolve = function(id)
      return ("http://127.0.0.1:%d/%s.png"):format(M.port(), id == "c0ffee-01" and "coupon" or id)
    end,
  })
end

return M
