-- image_preview: see the images your code refers to, without leaving Neovim.
local config = require("image_preview.config")

local M = {}

local did_autocmds = false

local function autocmds()
  if did_autocmds then
    return
  end
  did_autocmds = true
  local group = vim.api.nvim_create_augroup("image_preview", { clear = true })
  -- a colour scheme clears our highlight groups, and those carry the image ids
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = function()
      require("image_preview.images").refresh(false)
    end,
  })
  -- after Ctrl-Z the terminal may have dropped the images
  vim.api.nvim_create_autocmd("VimResume", {
    group = group,
    callback = function()
      require("image_preview.images").refresh(true)
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      require("image_preview.images").clear()
      if package.loaded["image_preview.index"] then
        require("image_preview.index").flush()
      end
    end,
  })
  -- references (a constant defined elsewhere and used here): the inline
  -- view only sees the records that refs.lua hands it
  local refs = require("image_preview.refs")
  require("image_preview.inline").add_provider(refs.provide)
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function(ev)
      local path = vim.api.nvim_buf_get_name(ev.buf)
      if path ~= "" and config.options.references ~= false then
        require("image_preview.index").update_file(path)
      end
    end,
  })
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(ev)
      if config.options.lsp then
        refs.reset(ev.buf)
        require("image_preview.inline").redraw_soon(ev.buf)
      end
    end,
  })
  if vim.o.ambiwidth == "double" then
    -- the placeholder is a private use character; it must stay one cell wide
    pcall(vim.fn.setcellwidths, { { 0x10EEEE, 0x10EEEE, 1 } })
  end
end

M._autocmds = autocmds

--- Optional. Everything works with the defaults. May be called more than
--- once, for example by the plugin manager and by a project's .nvim.lua:
--- each call only changes the keys it names.
---@param opts table|nil see lua/image_preview/config.lua
function M.setup(opts)
  config.setup(opts)
  autocmds()
  -- options add up over several calls (see config.lua), and views that are
  -- already open follow
  if package.loaded["image_preview.inline"] then
    require("image_preview.inline").redraw_all()
  end
end

--- Teach the plugin a project specific way of writing image URLs.
---
---   require("image_preview").add_resolver({
---     name = "getImg",
---     pattern = [[getImg%(%s*["']([%w-]+)["']%s*%)]],
---     resolve = function(id) return "https://cdn.example.com/" .. id .. ".png" end,
---   })
---@param resolver image_preview.Resolver
function M.add_resolver(resolver)
  require("image_preview.scan").add_resolver(resolver)
  require("image_preview.inline").redraw_all()
end

---@param name string
function M.remove_resolver(name)
  require("image_preview.scan").remove_resolver(name)
  require("image_preview.inline").redraw_all()
end

--- Thumbnails under the lines that refer to an image. Without a buffer
--- this is one switch for all buffers: on, and every file a window shows
--- has them, also the files opened later; off, and none has. With a buffer
--- it only concerns that buffer.
---@param action "on"|"off"|"toggle"|"refresh"|nil
---@param buf integer|nil
---@return boolean on
function M.inline(action, buf)
  autocmds()
  local inline = require("image_preview.inline")
  action = action or "toggle"
  if action == "refresh" then
    inline.refresh(buf)
    return buf and inline.is_enabled(buf) or inline.is_everywhere()
  end
  if buf then
    if action == "on" then
      inline.enable(buf)
    elseif action == "off" then
      inline.disable(buf)
    else
      inline.toggle(buf)
    end
    return inline.is_enabled(buf)
  end
  if action == "toggle" then
    -- a buffer that was switched on by itself counts as on
    return inline.set_everywhere(not (inline.is_everywhere() or inline.is_enabled(0)))
  end
  return inline.set_everywhere(action == "on")
end

--- A tree of a directory: its files, and the images each file refers to.
---@param dir string|nil defaults to the current directory
function M.tree(dir)
  autocmds()
  return require("image_preview.tree").open(dir)
end

--- Open the tree on the images that the code on the cursor line can stand
--- for: all of IMAGES for `IMAGES[key]`, of which the inline view shows
--- only the first few.
---@param buf integer|nil
---@param lnum integer|nil
function M.group(buf, lnum)
  autocmds()
  buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  lnum = lnum or vim.api.nvim_win_get_cursor(0)[1]
  local uses = require("image_preview.refs").uses_at(buf, lnum)
  table.sort(uses, function(a, b)
    return #a.defs > #b.defs
  end)
  local use = uses[1]
  if not use then
    vim.notify("ImgGroup: no image constant is used on this line", vim.log.levels.INFO)
    return nil
  end
  local root = require("image_preview.index").root_for(use.defs[1].file)
  local title = ("%s · %d image%s"):format(use.expr, #use.defs, #use.defs == 1 and "" or "s")
  return require("image_preview.tree").open(root, { defs = use.defs, title = title })
end

--- All image references in a list of lines (no loading, no drawing).
---@param lines string[]
---@param file string|nil
function M.scan(lines, file)
  return require("image_preview.scan").scan_lines(lines, file)
end

--- Send all images to the terminal again and redraw.
function M.redraw()
  require("image_preview.term").reset()
  require("image_preview.images").refresh(true)
  require("image_preview.inline").redraw_all()
  vim.cmd("redraw!")
end

--- Delete downloaded and converted images from disk.
function M.clear_cache()
  require("image_preview.index").reset() -- its cache files are deleted with the rest
  require("image_preview.refs").reset()
  local n = require("image_preview.fetch").clear_cache()
  require("image_preview.loader").reset()
  require("image_preview.player").reset()
  require("image_preview.images").clear()
  require("image_preview.inline").redraw_all()
  return n
end

return M
