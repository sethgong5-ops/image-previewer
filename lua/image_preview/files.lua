-- Which files of a project are worth reading, and reading them. Shared by
-- the directory tree and the name index.
local config = require("image_preview.config")
local util = require("image_preview.util")

local uv = util.uv
local M = {}

local function wanted_file(rel, exts)
  local ext = rel:match("%.([%w]+)$")
  return ext ~= nil and exts[ext:lower()] == true
end

local function walk(dir, ignore, exts)
  local out = {}
  local function visit(abs, rel)
    local handle = uv.fs_scandir(abs)
    if not handle then
      return
    end
    while true do
      local name, typ = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      local child_rel = rel == "" and name or (rel .. "/" .. name)
      if typ == "directory" then
        if not ignore[name] and name:sub(1, 1) ~= "." then
          visit(abs .. "/" .. name, child_rel)
        end
      elseif typ == "file" and wanted_file(name, exts) then
        out[#out + 1] = child_rel
      end
    end
  end
  visit(dir, "")
  return out
end

--- Relative paths of the files worth reading, via ripgrep (which knows
--- .gitignore) when there is one, else by walking the directory.
---@param dir string
---@param cb fun(files: string[])
---@param no_rg boolean|nil  do not use ripgrep (tests)
function M.list(dir, cb, no_rg)
  local opts = config.options.tree
  local ignore, exts = {}, {}
  for _, n in ipairs(opts.ignore) do
    ignore[n] = true
  end
  for _, e in ipairs(opts.files) do
    exts[e:lower()] = true
  end
  if vim.fn.executable("rg") == 1 and not no_rg then
    local cmd = { "rg", "--files", "--no-messages" }
    for _, n in ipairs(opts.ignore) do
      cmd[#cmd + 1] = "-g"
      cmd[#cmd + 1] = "!" .. n
    end
    local lines = {}
    local ok, job = pcall(vim.fn.jobstart, cmd, {
      cwd = dir,
      stdout_buffered = true,
      on_stdout = function(_, data)
        lines = data or {}
      end,
      on_exit = function(_, code)
        vim.schedule(function()
          if code > 1 then
            return cb(walk(dir, ignore, exts))
          end
          local out = {}
          for _, l in ipairs(lines) do
            l = l:gsub("^%./", ""):gsub("\\", "/")
            if l ~= "" and wanted_file(l, exts) then
              out[#out + 1] = l
            end
          end
          cb(out)
        end)
      end,
    })
    if ok and job > 0 then
      return
    end
  end
  cb(walk(dir, ignore, exts))
end

--- Is this path one of the files a listing would return? (Used for a single
--- file that was just saved.)
---@param path string
function M.wanted(path)
  local opts = config.options.tree
  local ext = path:match("%.([%w]+)$")
  if not ext then
    return false
  end
  local ok = false
  for _, e in ipairs(opts.files) do
    ok = ok or e:lower() == ext:lower()
  end
  for _, n in ipairs(opts.ignore) do
    if path:find("/" .. n .. "/", 1, true) then
      return false
    end
  end
  return ok
end

--- The text of a file worth scanning, or nil: too big, empty, binary, gone.
---@param path string
---@param max integer|nil  size limit in bytes, tree.max_file_size by default
---@return string|nil text, table|nil stat
function M.read_text(path, max)
  local st = uv.fs_stat(path)
  max = max or config.options.tree.max_file_size
  if not st or st.type ~= "file" or st.size > max or st.size == 0 then
    return nil, st
  end
  local data = util.read_file(path)
  if not data or data:find("\0", 1, true) then
    return nil, st
  end
  return data, st
end

---@param text string
---@return string[]
function M.split_lines(text)
  local lines = vim.split(text, "\n", { plain = true })
  for i, l in ipairs(lines) do
    if l:sub(-1) == "\r" then
      lines[i] = l:sub(1, -2)
    end
  end
  return lines
end

function M.read_lines(path, max)
  local text = M.read_text(path, max)
  return text and M.split_lines(text) or nil
end

--- Something that changes when the file changes.
---@param st table|nil  result of fs_stat
function M.stamp(st)
  return st and ("%d.%d.%d"):format(st.mtime.sec, st.mtime.nsec or 0, st.size) or "gone"
end

return M
