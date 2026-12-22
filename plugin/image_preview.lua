if vim.g.loaded_image_preview then
  return
end
vim.g.loaded_image_preview = true

local command = vim.api.nvim_create_user_command

command("ImgInline", function(args)
  local action = args.args ~= "" and args.args or "toggle"
  if not ({ on = true, off = true, toggle = true, refresh = true })[action] then
    vim.notify("ImgInline: expected on, off, toggle or refresh", vim.log.levels.ERROR)
    return
  end
  local on = require("image_preview").inline(action)
  if action ~= "refresh" then
    -- one switch for all buffers; say so, the current file may have no image
    vim.api.nvim_echo({ { on and "ImgInline: on" or "ImgInline: off" } }, false, {})
  end
end, {
  nargs = "?",
  complete = function()
    return { "on", "off", "toggle", "refresh" }
  end,
  desc = "Thumbnails under the lines that refer to an image, in all buffers",
})

command("ImgTree", function(args)
  require("image_preview").tree(args.args ~= "" and args.args or nil)
end, {
  nargs = "?",
  complete = "dir",
  desc = "Tree of a directory: files and the images they refer to",
})

command("ImgGroup", function()
  require("image_preview").group()
end, { desc = "All images that the constant used on this line can stand for (IMAGES[key])" })

command("ImgRedraw", function()
  require("image_preview").redraw()
end, { desc = "Send all images to the terminal again" })

command("ImgCacheClear", function()
  local n = require("image_preview").clear_cache()
  vim.notify(("image_preview: removed %d cached file(s)"):format(n))
end, { desc = "Delete downloaded images" })
