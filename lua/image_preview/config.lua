local M = {}

---@class image_preview.Resolver
---@field name string                 unique name; adding a resolver with the same name replaces it
---@field pattern string|string[]     Lua pattern(s). The first capture (or the whole match) is handed to `resolve`
---@field resolve fun(capture: string, ctx: image_preview.ResolveCtx): string|nil  returns a URL (or an absolute file path), or nil to skip

---@class image_preview.ResolveCtx
---@field file string|nil   absolute path of the file being scanned, if any
---@field line string       the whole line
---@field lnum integer      1-based line number
---@field captures string[] every capture of the pattern

M.defaults = {
  -- "auto": draw images when the terminal is known to understand kitty's
  -- Unicode placeholders (kitty, Ghostty, ...). "kitty": always draw.
  -- "none": never draw, show a text line instead.
  backend = "auto",
  -- "auto" sends the path of the cached file to the terminal, or the file's
  -- bytes when Neovim runs over SSH. Force one with "file" or "direct".
  transfer = "auto",
  -- Size of one terminal cell in pixels, { width, height }. Asked from the
  -- terminal when nil; set it if images come out stretched.
  cell_size = nil,

  -- Projects that refer to images by uuid: URL templates with {id} in them.
  -- Every uuid literal in the code is tried against them in order; the next
  -- one only when the server says the image is not there. A uuid that no
  -- template knows is shown nowhere. Empty: uuids are not looked at.
  uuid = {
    urls = {},
  },

  -- Also show an image where a constant is used, e.g. <img src={IMAGES.hero} />
  -- in a .tsx file while the URL or uuid is written in constants.ts. This is
  -- worked out from the text of the project: the names of constants that
  -- hold images, and the import statements of the file on screen.
  references = true,
  -- Check those uses with the language server attached to the buffer
  -- ("go to definition"), for what text cannot tell: a local variable with
  -- the same name as an import, path aliases. Off by default; while it is
  -- off the plugin sends no request to any language server.
  lsp = false,
  -- Keep the name index of each project in a file in the cache directory,
  -- so that the next start only reads the files that changed.
  index_cache = true,

  -- Animated GIF, WebP and PNG (APNG). Every animation that is on screen
  -- plays, without end, whatever the file says about how often to repeat.
  -- The terminal plays the frames itself (kitty's animation commands); in a
  -- terminal that does not know them the first frame stays.
  animation = {
    enabled = true,
    -- An animation with more frames than this is thinned out evenly
    -- (every second frame, every third, ...), keeping its length.
    max_frames = 120,
    -- The same for thumbnails, of which there can be many on one screen.
    thumb_frames = 60,
    -- Upper limit for the pixels of all frames of one animation together,
    -- in bytes (4 per pixel). A long animation is sent smaller to stay
    -- under it; the terminal scales it back up.
    max_bytes = 64 * 1024 * 1024,
    -- Upper limit for all animations in the terminal together, counted the
    -- same way. To make room, the ones that are off screen are taken out
    -- first; one that still does not fit shows its first frame.
    total_bytes = 160 * 1024 * 1024,
  },

  -- Project specific rules, see README. Each entry is an image_preview.Resolver.
  resolvers = {},
  -- The built-in rule: a full http(s) URL whose path ends in one of these.
  extensions = { "png", "jpg", "jpeg", "gif", "webp", "svg", "avif", "bmp", "ico" },

  inline = {
    rows = 3,        -- height of a thumbnail in screen lines
    max_cols = 24,   -- widest a thumbnail may get, in cells
    margin = 20,     -- also load images this many lines outside the window
    max_lines = 20000, -- do not scan buffers longer than this
    -- Beside a thumbnail: the size of the original, in pixels and in bytes.
    info = true,
  },

  tree = {
    width = 0.42,    -- width of the tree window: fraction of the screen, or columns when > 1
    thumb_cols = 12, -- thumbnail box used by the grid and by thumbnails inside the tree
    thumb_rows = 3,
    -- Open on the file the tree was called from: the way to it and the file
    -- itself open, the cursor on it (or on the image of the cursor's line).
    reveal = true,
    -- Directories that are never entered.
    ignore = { ".git", "node_modules", "dist", "build", "out", ".next", ".nuxt", "coverage", "vendor", "target" },
    -- Only files with these extensions are read.
    files = {
      "ts", "tsx", "js", "jsx", "mjs", "cjs", "vue", "svelte", "astro",
      "css", "scss", "sass", "less", "styl", "html", "htm", "json", "json5",
      "md", "mdx", "yaml", "yml", "toml", "lua", "py", "rb", "go", "rs",
      "java", "kt", "swift", "dart", "php",
    },
    max_file_size = 512 * 1024,
  },

  download = {
    timeout = 20,                 -- seconds, per image
    max_size = 20 * 1024 * 1024,  -- bytes
    concurrency = 6,
    curl_args = {},               -- extra arguments, e.g. { "-H", "Authorization: Bearer ..." }
  },

  -- Where downloaded and converted images are kept. Defaults to stdpath("cache")/image_preview
  cache_dir = nil,
  -- Largest size, in pixels, an image is converted to for the big preview.
  preview_max_px = { 1600, 1200 },
}

M.options = vim.deepcopy(M.defaults)
-- bumped whenever the set of resolvers changes, so views know to scan again
M.revision = 0

--- Change options. Calls add up: what an earlier call set stays unless this
--- one sets the same key. So a project's .nvim.lua and the plugin manager's
--- setup(opts) can each call it, in either order, without undoing the other.
---@param opts table|nil
function M.setup(opts)
  opts = opts or {}
  local rest = {}
  for k, v in pairs(opts) do
    if k ~= "resolvers" then
      rest[k] = v
    end
  end
  local resolvers = M.options.resolvers
  M.options.resolvers = nil
  M.options = vim.tbl_deep_extend("force", M.options, rest)
  -- resolvers are a list keyed by name: add or replace, never drop
  M.options.resolvers = resolvers or {}
  for _, r in ipairs(opts.resolvers or {}) do
    local replaced = false
    for i, old in ipairs(M.options.resolvers) do
      if old.name ~= nil and old.name == r.name then
        M.options.resolvers[i] = r
        replaced = true
      end
    end
    if not replaced then
      table.insert(M.options.resolvers, r)
    end
  end
  M.revision = M.revision + 1
  return M.options
end

--- Back to the defaults (used by the tests).
function M.reset()
  M.options = vim.deepcopy(M.defaults)
  M.revision = M.revision + 1
end

function M.cache_dir()
  return M.options.cache_dir or (vim.fn.stdpath("cache") .. "/image_preview")
end

return M
