-- :checkhealth image_preview
local M = {}

local h = vim.health
local start = h.start or h.report_start
local ok = h.ok or h.report_ok
local warn = h.warn or h.report_warn
local err = h.error or h.report_error
local info = h.info or h.report_info

function M.check()
  local config = require("image_preview.config")
  local term = require("image_preview.term")
  local fetch = require("image_preview.fetch")

  start("image_preview: terminal")
  local backend = config.options.backend
  local detected = term.detect()
  if backend == "none" then
    warn('backend = "none": images are not drawn')
  elseif detected then
    ok(("terminal looks like %s, which draws kitty Unicode placeholders"):format(detected))
  elseif backend == "kitty" then
    ok('backend = "kitty": drawing is forced on')
  else
    warn("terminal not recognised, images are not drawn", {
      'If it supports the kitty graphics protocol with Unicode placeholders (kitty, Ghostty and terminals built on libghostty), set backend = "kitty" in setup().',
      "TERM=" .. tostring(vim.env.TERM) .. "  TERM_PROGRAM=" .. tostring(vim.env.TERM_PROGRAM),
    })
  end
  if vim.o.termguicolors then
    ok("'termguicolors' is on")
  else
    err("'termguicolors' is off: the image id travels in a 24-bit foreground colour", { "set termguicolors" })
  end
  if vim.o.ambiwidth == "double" then
    warn("'ambiwidth' is double; the placeholder character was told to be one cell wide with setcellwidths()")
  end
  if term.in_tmux() then
    local out = vim.fn.system({ "tmux", "show", "-gv", "allow-passthrough" })
    if vim.v.shell_error == 0 and vim.trim(out) ~= "off" and vim.trim(out) ~= "" then
      ok("tmux: allow-passthrough is " .. vim.trim(out))
    else
      err("tmux: allow-passthrough is off, tmux drops the image data", { "set -g allow-passthrough on   (tmux 3.3 or newer)" })
    end
    info("tmux must also pass 24-bit colours through, e.g.  set -as terminal-features ',*:RGB'")
  end
  local cw, ch, known = term.cell_size()
  if known then
    ok(("cell size %.1f x %.1f px"):format(cw, ch))
  else
    warn(("cell size unknown, assuming %d x %d px"):format(cw, ch), { "If images look stretched set cell_size = { width, height } in setup()." })
  end
  info(("images are sent as %s"):format(term.transfer() == "file" and "a file path (terminal and Neovim share a file system)" or "bytes (SSH, or transfer = \"direct\")"))

  start("image_preview: tools")
  if vim.fn.executable("curl") == 1 then
    ok("curl found")
  else
    err("curl not found: nothing can be downloaded")
  end
  local magick = fetch.magick()
  if magick then
    ok(("ImageMagick found (%s)"):format(magick))
  else
    warn("ImageMagick not found: only PNG images can be shown, and they are not scaled down", { "Install ImageMagick (magick or convert)." })
  end
  if vim.fn.executable("rsvg-convert") == 1 then
    ok("rsvg-convert found (SVG)")
  else
    info("rsvg-convert not found: SVG goes through ImageMagick, which may or may not support it")
  end
  if vim.fn.executable("rg") == 1 then
    ok("ripgrep found (:ImgTree honours .gitignore)")
  else
    info("ripgrep not found: :ImgTree walks the directory itself and only skips tree.ignore")
  end

  start("image_preview: configuration")
  info("cache: " .. config.cache_dir())
  local names = {}
  for _, r in ipairs(config.options.resolvers) do
    names[#names + 1] = tostring(r.name)
  end
  info("resolvers: " .. (#names > 0 and table.concat(names, ", ") or "none"))
  local templates = (config.options.uuid or {}).urls or {}
  if #templates == 0 then
    info("uuid.urls: none (uuids in the code are not looked at)")
  else
    for i, tpl in ipairs(templates) do
      if type(tpl) == "string" and tpl:find("{id}", 1, true) then
        info(("uuid.urls[%d]: %s"):format(i, tpl))
      else
        warn(("uuid.urls[%d] has no {id} in it and is ignored: %s"):format(i, tostring(tpl)))
      end
    end
  end
  local a = config.options.animation or {}
  if a.enabled == false then
    info("animation: off (an animated image shows its first frame)")
  elseif not fetch.magick() then
    warn("animation: on, but ImageMagick is needed to take an animation apart; animated images show their first frame")
  else
    local stats = require("image_preview.player").stats()
    info(("animation: on (every animated image on screen plays; now in the terminal: %d, %.1f of at most %.0f MB)"):format(stats.playing, stats.bytes / 1048576, (a.total_bytes or 0) / 1048576))
  end
  if config.options.references == false then
    info("references: off (images are only shown where they are written)")
  else
    info("references: on, from the text of the project (name index " .. (config.options.index_cache == false and "kept in memory only" or "cached on disk") .. ")")
    info("lsp: " .. (config.options.lsp and "on: uses on screen are checked with the language server" or "off: no language server is asked anything"))
  end
end

return M
