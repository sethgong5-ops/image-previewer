-- :ImgTree — a directory as a tree: directories, the files in them, and for
-- each file the images it defines ("defined here") and the images it uses
-- that are defined elsewhere ("used here"). Files with neither are left out.
-- Beside the tree, a pane shows the image under the cursor, or a grid of
-- everything below the file or directory under the cursor. <Tab> switches to
-- thumbnails inside the tree itself.
--
-- The tree draws what the name index (index.lua) knows; it does not read
-- files itself. Rows exist only for what is open, so a project with
-- thousands of images costs little until a file is opened.
local config = require("image_preview.config")
local index = require("image_preview.index")
local loader = require("image_preview.loader")
local player = require("image_preview.player")
local term = require("image_preview.term")
local util = require("image_preview.util")

local api = vim.api
local uv = util.uv
local M = {}

local ns = api.nvim_create_namespace("image_preview_tree")
local pns = api.nvim_create_namespace("image_preview_tree_preview")
M.ns, M.preview_ns = ns, pns

---@class image_preview.Node
---@field kind "dir"|"file"|"group"|"image"
---@field name string
---@field path string            absolute path (for a group or an image: of its file)
---@field depth integer
---@field open boolean
---@field parent image_preview.Node|nil
---@field children image_preview.Node[]
---@field count integer          definitions below that are listed
---@field used integer           references below that are listed
---@field match image_preview.Match|nil   image: the record (kind "definition" or "reference")
---@field group "defs"|"refs"|nil         group: which of the two
---@field group_defs image_preview.Match[]|nil  image: a reference that stands for several images (IMAGES[key])
---@field defs image_preview.Match[]|nil  file: its definitions
---@field refs table[]|nil                file: its references, { use, defs }

local states = {} ---@type table<integer, table>  by tree buffer

-- ---------------------------------------------------------------------------
-- the model
-- ---------------------------------------------------------------------------

local function new_node(kind, name, path, parent)
  return { kind = kind, name = name, path = path, parent = parent, children = {}, open = kind == "dir" or kind == "group", count = 0, used = 0, depth = 0 }
end

-- A uuid may not be an image at all. In a small project every uuid is asked
-- about right after the scan, and one is only listed once it turned out to be
-- an image. With thousands of uuids that would mean thousands of requests
-- each time the tree opens, so above this number a uuid is checked when its
-- row comes on screen, and until then it counts as an image.
local EAGER_UUIDS = 200
M._eager_uuids = EAGER_UUIDS

-- Above this many files the directories start closed.
local MANY_FILES = 200

--- Is this image listed?
local function listed(m, eager)
  if not m.optional then
    return true
  end
  local e = loader.peek(m, "thumb")
  if eager then
    return e ~= nil and (e.status == "ready" or e.status == "error")
  end
  return not (e and e.status == "missing")
end

local function waiting(m, eager)
  if not (eager and m.optional) then
    return 0
  end
  local e = loader.peek(m, "thumb")
  return (e == nil or e.status == "loading") and 1 or 0
end

--- Recompute how many listed definitions (count) and references (used) are
--- below each node. Returns how many uuids are still being asked about.
local function recount(node, eager)
  local pending = 0
  if node.kind == "image" then
    local n = listed(node.match, eager) and 1 or 0
    if node.match.kind == "reference" then
      node.count, node.used = 0, n
    else
      node.count, node.used = n, 0
      pending = waiting(node.match, eager)
    end
  elseif node.kind == "file" then
    if node.has_optional then
      local count, used = 0, 0
      for _, m in ipairs(node.defs) do
        count = count + (listed(m, eager) and 1 or 0)
        pending = pending + waiting(m, eager)
      end
      for _, r in ipairs(node.refs) do
        used = used + (listed(r.defs[1], eager) and 1 or 0)
      end
      node.count, node.used = count, used
    else
      node.count, node.used = #node.defs, #node.refs
    end
    for _, c in ipairs(node.children) do
      recount(c, eager) -- the rows of an open file
    end
  else
    local count, used = 0, 0
    for _, c in ipairs(node.children) do
      pending = pending + recount(c, eager)
      count, used = count + c.count, used + c.used
    end
    node.count, node.used = count, used
  end
  return pending
end

--- The rows below a file are made when it is opened for the first time.
local function ensure_children(file, eager)
  if file.built then
    return
  end
  file.built = true
  if #file.defs > 0 then
    local g = new_node("group", "defined here", file.path, file)
    g.group, g.depth = "defs", file.depth + 1
    for _, m in ipairs(file.defs) do
      local img = new_node("image", m.label, file.path, g)
      img.match, img.depth = m, file.depth + 2
      g.children[#g.children + 1] = img
    end
    file.children[#file.children + 1] = g
  end
  if #file.refs > 0 then
    local g = new_node("group", "used here", file.path, file)
    g.group, g.depth = "refs", file.depth + 1
    for _, r in ipairs(file.refs) do
      local d, u = r.defs[1], r.use
      local img = new_node("image", u.expr, file.path, g)
      img.depth = file.depth + 2
      img.match = {
        kind = "reference", lnum = u.lnum, col = u.col, end_col = u.end_col, text = u.expr, label = u.expr,
        url = d.url, candidates = d.candidates, key = d.key, optional = d.optional, resolver = d.resolver,
        def = { file = d.file, lnum = d.lnum, col = d.col },
      }
      if #r.defs > 1 then
        img.group_defs = r.defs -- IMAGES[key]: one row for the whole group
      end
      g.children[#g.children + 1] = img
    end
    file.children[#file.children + 1] = g
  end
  recount(file, eager)
end

local function finish(node, depth)
  node.depth = depth
  if node.kind == "dir" then
    table.sort(node.children, function(a, b)
      if a.kind ~= b.kind then
        return a.kind == "file" -- files first, then directories
      end
      return a.name:lower() < b.name:lower()
    end)
    for _, c in ipairs(node.children) do
      finish(c, depth + 1)
    end
  end
end

--- Build the tree of `dir` from what the index knows.
---@param dir string
---@param idx image_preview.Index
---@param sum image_preview.Summary|nil  nil while the uses are not known
---@param only { defs: image_preview.Match[] }|nil  show just these images
---@return image_preview.Node root
function M.build(dir, idx, sum, only)
  local root = new_node("dir", dir, dir, nil)
  local dirs = { [""] = root }
  local function dir_node(rel)
    if dirs[rel] then
      return dirs[rel]
    end
    local parent_rel, name = rel:match("^(.*)/([^/]+)$")
    if not parent_rel then
      parent_rel, name = "", rel
    end
    local parent = dir_node(parent_rel)
    local node = new_node("dir", name, dir .. "/" .. rel, parent)
    table.insert(parent.children, node)
    dirs[rel] = node
    return node
  end
  local function file_node(path, defs, refs)
    local rel = path:sub(#dir + 2)
    local parent_rel, name = rel:match("^(.*)/([^/]+)$")
    if not parent_rel then
      parent_rel, name = "", rel
    end
    local file = new_node("file", name, path, dir_node(parent_rel))
    file.rel, file.defs, file.refs = rel, defs, refs
    for _, m in ipairs(defs) do
      file.has_optional = file.has_optional or m.optional
    end
    for _, r in ipairs(refs) do
      file.has_optional = file.has_optional or r.defs[1].optional
    end
    table.insert(file.parent.children, file)
  end
  if only then
    local by_file, order = {}, {}
    for _, m in ipairs(only.defs) do
      if not by_file[m.file] then
        by_file[m.file] = {}
        order[#order + 1] = m.file
      end
      table.insert(by_file[m.file], m)
    end
    for _, path in ipairs(order) do
      if path:sub(1, #dir + 1) == dir .. "/" then
        file_node(path, by_file[path], {})
      end
    end
  else
    for path, entry in pairs(idx.files) do
      if path:sub(1, #dir + 1) == dir .. "/" then
        local refs = sum and sum.refs[path] or {}
        if #entry.defs > 0 or #refs > 0 then
          file_node(path, entry.defs, refs)
        end
      end
    end
  end
  finish(root, -1)
  return root
end

local function node_id(node)
  if node.kind == "image" then
    return ("%s:%d:%d:%s"):format(node.path, node.match.lnum, node.match.col, node.match.kind)
  elseif node.kind == "group" then
    return node.path .. "#" .. node.group
  end
  return node.path
end

local function file_of(node)
  while node and node.kind ~= "file" do
    node = node.parent
  end
  return node
end

local function flatten(root, eager)
  local out = {}
  local function visit(node)
    for _, c in ipairs(node.children) do
      if c.count + c.used > 0 then
        out[#out + 1] = c
        if c.kind ~= "image" and c.open then
          if c.kind == "file" then
            ensure_children(c, eager)
          end
          visit(c)
        end
      end
    end
  end
  visit(root)
  return out
end

--- Up to `limit` images below a node, as { match, name } pairs, for the grid.
local function leaves(node, eager, limit, out)
  out = out or {}
  if #out >= limit then
    return out
  end
  if node.kind == "image" then
    if node.group_defs then
      for _, d in ipairs(node.group_defs) do
        if #out < limit and listed(d, eager) then
          out[#out + 1] = { match = d, name = d.path ~= "" and d.path or d.label }
        end
      end
    elseif node.count + node.used > 0 then
      out[#out + 1] = node
    end
  elseif node.kind == "file" and not node.built then
    for _, m in ipairs(node.defs) do
      if #out < limit and listed(m, eager) then
        out[#out + 1] = { match = m, name = m.label }
      end
    end
    for _, r in ipairs(node.refs) do
      if #out < limit and listed(r.defs[1], eager) then
        out[#out + 1] = { match = r.defs[1], name = r.use.expr }
      end
    end
  else
    for _, c in ipairs(node.children) do
      leaves(c, eager, limit, out)
    end
  end
  return out
end

local function count_files(node)
  if node.kind == "file" then
    return (node.count + node.used) > 0 and 1 or 0
  end
  local n = 0
  for _, c in ipairs(node.children) do
    if c.kind == "dir" or c.kind == "file" then
      n = n + count_files(c)
    end
  end
  return n
end

local function each_file(node, fn)
  for _, c in ipairs(node.children) do
    if c.kind == "file" then
      fn(c)
    elseif c.kind == "dir" then
      each_file(c, fn)
    end
  end
end

--- The node of a file, by its path, and the deepest directory on the way
--- to it that is in the tree (nil when that is the root itself).
local function find_path(root, path)
  if path:sub(1, #root.path + 1) ~= root.path .. "/" then
    return nil, nil
  end
  local node, dir = root, nil
  for part in path:sub(#root.path + 2):gmatch("[^/]+") do
    local found
    for _, c in ipairs(node.children) do
      if c.name == part and (c.kind == "dir" or c.kind == "file") then
        found = c
        break
      end
    end
    if not found then
      return nil, dir
    end
    node = found
    if node.kind == "dir" and node.count + node.used > 0 then
      dir = node
    end
  end
  return node.kind == "file" and node or nil, dir
end

--- The tree opens on the file it was called from: the way to the file is
--- opened, and the file itself, and the cursor goes to the file, or to the
--- image on the line the cursor was on there. A file that has no images is
--- not in the tree; then the cursor goes to the directory it is in, or the
--- nearest one above that has images. Nothing else is opened.
--- The file may only become known later (the index is still being built,
--- uses are found after names, a uuid has to be asked about), so this runs
--- before each drawing until everything is known; it stops for good as soon
--- as the user does something in the tree.
---@return string|nil id  of the row the cursor should go to
local function reveal(st, pending)
  local r = st.reveal
  local file, near
  for _, path in ipairs(r.paths) do
    local f, d = find_path(st.root, path)
    file, near = file or f, near or d
  end
  local function open_way(node)
    while node and node ~= st.root do
      node.open = true
      st.touched[node_id(node)] = true -- stays open when the rows are built again
      node = node.parent
    end
  end
  local target
  if file and file.count + file.used > 0 then
    open_way(file.parent)
    file.open = true
    ensure_children(file, st.eager)
    target = file
    local on_line
    for _, group in ipairs(file.children) do
      for _, img in ipairs(group.children) do
        local m = img.match
        if m.lnum == r.lnum and img.count + img.used > 0 then
          on_line = on_line or img
          if r.col >= m.col and r.col < (m.end_col or m.col + 1) then
            on_line = img
            break
          end
        end
      end
    end
    if on_line then
      on_line.parent.open = true
      target = on_line
    end
  elseif near then
    -- the file has no images: the directory it is in, with what is in it
    open_way(near)
    target = near
  end
  if not st.scanning and st.uses_ready and pending == 0 then
    st.reveal = nil -- nothing more will turn up
  end
  return target and node_id(target) or nil
end

-- ---------------------------------------------------------------------------
-- drawing
-- ---------------------------------------------------------------------------

local function set_opt(win, name, value)
  pcall(api.nvim_set_option_value, name, value, { win = win })
end

local function setup_window(win, cursorline)
  for name, value in pairs({
    number = false,
    relativenumber = false,
    signcolumn = "no",
    foldcolumn = "0",
    wrap = false,
    list = false,
    spell = false,
    cursorline = cursorline,
    winfixwidth = true,
  }) do
    set_opt(win, name, value)
  end
end

local function setup_buffer(buf, ft)
  for name, value in pairs({ buftype = "nofile", bufhidden = "wipe", swapfile = false, modifiable = false, filetype = ft }) do
    pcall(api.nvim_set_option_value, name, value, { buf = buf })
  end
end

local function set_lines(buf, lines)
  pcall(api.nvim_set_option_value, "modifiable", true, { buf = buf })
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  pcall(api.nvim_set_option_value, "modifiable", false, { buf = buf })
end

--- Collects text and highlights for one buffer line.
local function line_builder()
  local b = { parts = {}, hls = {}, bytes = 0 }
  function b.add(text, hl)
    if text == "" then
      return b
    end
    if hl then
      b.hls[#b.hls + 1] = { b.bytes, b.bytes + #text, hl }
    end
    b.parts[#b.parts + 1] = text
    b.bytes = b.bytes + #text
    return b
  end
  function b.text()
    return table.concat(b.parts)
  end
  return b
end

local function apply(buf, namespace, builders)
  local lines = {}
  for i, b in ipairs(builders) do
    lines[i] = b.text()
  end
  set_lines(buf, lines)
  api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  for i, b in ipairs(builders) do
    for _, h in ipairs(b.hls) do
      api.nvim_buf_set_extmark(buf, namespace, i - 1, h[1], { end_col = h[2], hl_group = h[3] })
    end
  end
end

local function display_dir(dir)
  local rel = vim.fn.fnamemodify(dir, ":.")
  if rel == dir then
    rel = vim.fn.fnamemodify(dir, ":~")
  end
  if rel == "" or rel == "." then
    rel = vim.fn.fnamemodify(dir, ":t")
  end
  return (rel:gsub("/+$", "")) .. "/"
end

local function winbar(st)
  if not (st.tree_win and api.nvim_win_is_valid(st.tree_win)) then
    return
  end
  local right
  if st.scanning then
    right = "scanning…"
  else
    right = ("%d images · %d files"):format(st.root.count, count_files(st.root))
    if st.root.used > 0 then
      right = ("%s · %d uses"):format(right, st.root.used)
    end
    if not st.uses_ready and not st.only then
      right = right .. " · finding uses…"
    end
    if (st.pending or 0) > 0 then
      right = ("checking %d ids · %s"):format(st.pending, right)
    end
  end
  st.status = right
  local name = (st.only and st.only.title or display_dir(st.dir)):gsub("%%", "%%%%")
  set_opt(st.tree_win, "winbar", ("%%#Directory# %s%%*%%=%%#Comment#%s "):format(name, right:gsub("%%", "%%%%")))
end

local function tree_range(st)
  if st.tree_win and api.nvim_win_is_valid(st.tree_win) then
    return vim.fn.line("w0", st.tree_win) - 10, vim.fn.line("w$", st.tree_win) + 10
  end
  return 1, 0
end

--- Thumbnail of an image for use inside a cell box; nil while it is not there.
--- `held` collects what is drawn, so the terminal keeps those images.
--- `moving`, when the thumbnail is really on screen: collects the animations
--- drawn, and has the function to call when one of them is ready to play.
--- The third value is the highlight group to draw with: the still's, or the
--- animation's once it plays.
local function thumb(match, load, held, moving)
  local entry = load and loader.get(match, "thumb") or loader.peek(match, "thumb")
  if load and entry and entry.status == "ready" and term.enabled() then
    local o = config.options.tree
    local p = loader.place(entry.image, o.thumb_cols, o.thumb_rows)
    held[p.key] = true
    local hl = p.hl
    if moving and player.playable(entry.image) then
      moving.set[player.key(entry.image, "thumb", p.cols, p.rows)] = true
      hl = player.want(entry.image, "thumb", p.cols, p.rows, moving.changed) or hl
    end
    return p, entry, hl
  end
  return nil, entry
end

local function announce(st, file, m, entry)
  if entry and entry.status == "ready" then
    loader.announce(st.fired, ("%s:%d:%s"):format(file, m.lnum, m.key), entry.image, { file = file, lnum = m.lnum })
  end
end

local function entry_note(entry)
  if not term.enabled() then
    return "no image support"
  elseif not entry or entry.status == "loading" then
    return "loading…"
  elseif entry.status == "error" then
    return entry.err
  end
  return loader.describe(entry.image)
end

local function tail(path)
  return path:match("[^/]+$") or path
end

--- "3 uses", "may be used", "0 uses"; nil while the uses are not known.
local function uses_note(st, m)
  if not st.sum or not m.root then
    return nil -- not known yet, or an image without a name: nothing can refer to it
  end
  local n = st.sum.uses[m] or 0
  if n > 0 then
    return n == 1 and "1 use" or (n .. " uses")
  end
  if (st.sum.maybe[m] or 0) > 0 then
    return "may be used" -- only through IMAGES[key] and the like
  end
  return "0 uses"
end

--- What stands at the right of an image's row.
local function where_note(st, node)
  local m = node.match
  if m.kind == "reference" then
    return (":%d → %s:%d"):format(m.lnum, tail(m.def.file), m.def.lnum)
  end
  local note = uses_note(st, m)
  return (note and (note .. "  ") or "") .. ":" .. m.lnum
end

local function row_name(node)
  if node.group_defs then
    return ("%s · %d images"):format(node.name, #node.group_defs)
  end
  return node.name
end

local function render_tree(st)
  local buf = st.tree_buf
  if not api.nvim_buf_is_valid(buf) then
    return
  end
  local o = config.options.tree
  local keep = st.nodes and st.tree_win and api.nvim_win_is_valid(st.tree_win) and st.nodes[api.nvim_win_get_cursor(st.tree_win)[1]]
  local keep_id = st.want_id or (keep and node_id(keep))
  st.want_id = nil

  local pending = recount(st.root, st.eager)
  st.pending = pending
  local revealed = st.reveal and reveal(st, pending) or nil
  keep_id = revealed or keep_id
  st.nodes = flatten(st.root, st.eager)
  local top, bot = tree_range(st)
  local builders, virt, right = {}, {}, {}
  local held = {}
  st.held_tree = held
  -- animations play in the rows that are in the window, not in the margin
  local moving = { set = {}, changed = st.on_anim_tree }
  st.moving_tree = moving.set
  for i, node in ipairs(st.nodes) do
    local b = line_builder()
    b.add(string.rep("  ", node.depth))
    if node.kind == "image" then
      if st.thumbs then
        local p, entry, hl = thumb(node.match, i >= top and i <= bot, held, i >= top + 10 and i <= bot - 10 and moving or nil)
        if p then
          announce(st, node.path, node.match, entry)
        end
        local blank = string.rep(" ", o.thumb_cols)
        local pad = string.rep(" ", node.depth * 2 + 2)
        b.add("  ")
        if p then
          b.add(p.lines[1], hl).add(string.rep(" ", o.thumb_cols - p.cols))
        else
          b.add(blank)
        end
        b.add(" " .. row_name(node))
        local rows = {}
        for r = 2, o.thumb_rows do
          local chunks = { { pad } }
          if p and p.lines[r] then
            chunks[#chunks + 1] = { p.lines[r], hl }
            chunks[#chunks + 1] = { string.rep(" ", o.thumb_cols - p.cols) }
          else
            chunks[#chunks + 1] = { blank }
          end
          if r == 2 then
            local note = ("L%d · %s"):format(node.match.lnum, entry_note(entry))
            chunks[#chunks + 1] = { " " .. note, entry and entry.status == "error" and "DiagnosticError" or "Comment" }
          elseif r == 3 then
            local m = node.match
            local note = m.kind == "reference" and ("→ %s:%d"):format(tail(m.def.file), m.def.lnum) or uses_note(st, m)
            if note then
              chunks[#chunks + 1] = { " " .. note, "Comment" }
            end
          end
          rows[#rows + 1] = chunks
        end
        virt[i] = rows
      else
        if node.match.optional and i >= top and i <= bot then
          -- a uuid on screen: find out whether it is an image (the row goes away if not)
          loader.get(node.match, "thumb")
        end
        b.add("  " .. row_name(node))
        right[i] = where_note(st, node)
      end
    else
      b.add(node.open and "▾ " or "▸ ", "Comment")
      if node.kind == "dir" then
        b.add(node.name .. "/", "Directory")
      elseif node.kind == "group" then
        b.add(node.name, "Comment")
      else
        b.add(node.name)
      end
      if node.kind == "group" then
        right[i] = tostring(node.count + node.used)
      elseif node.used == 0 then
        right[i] = tostring(node.count)
      elseif node.count == 0 then
        right[i] = ("%d used"):format(node.used)
      else
        right[i] = ("%d · %d used"):format(node.count, node.used)
      end
    end
    builders[i] = b
  end
  if #st.nodes == 0 then
    local note = st.scanning and "  scanning…" or (pending > 0 and "  checking ids…" or "  no images found")
    builders[1] = line_builder().add(note, "Comment")
  end
  apply(buf, ns, builders)
  for i, text in pairs(right) do
    api.nvim_buf_set_extmark(buf, ns, i - 1, 0, { virt_text = { { text .. " ", "Comment" } }, virt_text_pos = "right_align" })
  end
  for i, rows in pairs(virt) do
    api.nvim_buf_set_extmark(buf, ns, i - 1, 0, { virt_lines = rows })
  end

  if st.tree_win and api.nvim_win_is_valid(st.tree_win) and #st.nodes > 0 then
    local line = math.min(api.nvim_win_get_cursor(st.tree_win)[1], #st.nodes)
    if keep_id then
      for i, node in ipairs(st.nodes) do
        if node_id(node) == keep_id then
          line = i
          break
        end
      end
    end
    api.nvim_win_set_cursor(st.tree_win, { line, 0 })
    st.placed = line
    if revealed then
      -- in view, with what is around it
      api.nvim_win_call(st.tree_win, function()
        vim.cmd("normal! zz")
      end)
    end
  end
  winbar(st)
end

local function current_node(st)
  if not (st.nodes and st.tree_win and api.nvim_win_is_valid(st.tree_win)) then
    return nil
  end
  return st.nodes[api.nvim_win_get_cursor(st.tree_win)[1]]
end

local function render_preview(st)
  local win, buf = st.prev_win, st.prev_buf
  if not (win and api.nvim_win_is_valid(win) and buf and api.nvim_buf_is_valid(buf)) then
    return
  end
  local node = current_node(st)
  local W, H = api.nvim_win_get_width(win), api.nvim_win_get_height(win)
  local out = {}
  local function line()
    local b = line_builder()
    out[#out + 1] = b
    return b
  end
  local draw = term.enabled()
  local held = {}
  st.held_prev = held
  local play_error
  local moving = { set = {}, changed = st.on_anim_prev }
  st.moving_prev = moving.set
  local function rel(path)
    return path:sub(1, #st.dir + 1) == st.dir .. "/" and path:sub(#st.dir + 2) or vim.fn.fnamemodify(path, ":~:.")
  end

  if not node then
    line()
  elseif node.kind == "image" and not node.group_defs then
    local m = node.match
    local entry = loader.get(m, draw and "preview" or "thumb")
    -- for a uuid: the template that had the image
    local url = entry.image and entry.image.url or m.url
    line()
    announce(st, node.path, m, entry)
    if entry.status == "ready" then
      if draw then
        -- as large as the pane allows, but a small image is not blown up beyond 2x
        local cw, ch = term.cell_size()
        local o = config.options.tree
        local max_cols = math.max(o.thumb_cols, math.ceil(entry.image.width * 2 / cw))
        local max_rows = math.max(o.thumb_rows, math.ceil(entry.image.height * 2 / ch))
        local p = loader.place(entry.image, math.max(4, math.min(W - 2, max_cols)), math.max(2, math.min(H - 7, max_rows)), true)
        local hl = p.hl
        if player.playable(entry.image) then
          -- the large picture of an animation plays too
          local key = player.key(entry.image, "preview", p.cols, p.rows)
          moving.set[key] = true
          local anim_hl, status = player.want(entry.image, "preview", p.cols, p.rows, moving.changed)
          hl = anim_hl or hl
          if status == "failed" then
            play_error = "✗ not playing: " .. tostring(player.error(key))
          elseif status == "full" then
            play_error = "⏸ first frame only: the limit for animations in the terminal is reached"
          end
        end
        for r = 1, p.rows do
          line().add(" ").add(p.lines[r], hl)
        end
        line()
      end
      line().add(" " .. node.name, "Title")
      line().add(" " .. loader.describe(entry.image))
      if play_error then
        line().add(" " .. play_error, "DiagnosticWarn")
      end
    elseif entry.status == "error" then
      line().add(" " .. node.name, "Title")
      line().add(" ✗ " .. entry.err, "DiagnosticError")
    else
      line().add(" " .. node.name, "Title")
      line().add(" ⋯ loading", "Comment")
    end
    if m.kind == "reference" then
      line().add((" used at %s:%d"):format(rel(node.path), m.lnum), "Comment")
      line().add((" defined at %s:%d"):format(rel(m.def.file), m.def.lnum), "Comment")
    else
      local note = uses_note(st, m)
      line().add((" %s:%d%s"):format(rel(node.path), m.lnum, note and (" · " .. note) or ""), "Comment")
    end
    line().add(" " .. util.truncate(url, W - 2), "Comment")
  else
    local o = config.options.tree
    local cell_w = o.thumb_cols
    local per_row = math.max(1, math.floor((W - 1) / (cell_w + 1)))
    local grid_rows = math.max(1, math.floor((H - 2) / (o.thumb_rows + 2)))
    local all = leaves(node, st.eager, per_row * grid_rows)
    local total = node.group_defs and #node.group_defs or (node.count + node.used)
    local shown = #all
    line()
    for first = 1, shown, per_row do
      local last = math.min(first + per_row - 1, shown)
      local thumbs = {}
      for i = first, last do
        thumbs[i] = { thumb(all[i].match, true, held, moving) }
        announce(st, all[i].match.file or (all[i].path or node.path), all[i].match, thumbs[i][2])
      end
      for r = 1, o.thumb_rows do
        local b = line()
        for i = first, last do
          local p, entry = thumbs[i][1], thumbs[i][2]
          b.add(" ")
          if p and p.lines[r] then
            b.add(p.lines[r], thumbs[i][3]).add(string.rep(" ", cell_w - p.cols))
          elseif not p and r == 1 then
            local note = (entry and entry.status == "error") and "✗" or (draw and "⋯" or "▨")
            b.add(util.pad(note, cell_w), entry and entry.status == "error" and "DiagnosticError" or "Comment")
          else
            b.add(string.rep(" ", cell_w))
          end
        end
      end
      local labels = line()
      for i = first, last do
        labels.add(" ").add(util.pad(util.truncate(all[i].name, cell_w), cell_w))
      end
      line()
    end
    if total > shown then
      line().add((" +%d more"):format(total - shown), "Comment")
    end
    if node.group_defs then
      line().add((" %s · used at %s:%d"):format(node.name, rel(node.path), node.match.lnum), "Comment")
    end
  end
  apply(buf, pns, out)
end

-- ---------------------------------------------------------------------------
-- actions
-- ---------------------------------------------------------------------------

local function open_preview(st)
  if st.prev_win and api.nvim_win_is_valid(st.prev_win) then
    return
  end
  local cur = api.nvim_get_current_win()
  api.nvim_set_current_win(st.tree_win)
  vim.cmd("rightbelow vsplit")
  st.prev_win = api.nvim_get_current_win()
  st.prev_buf = api.nvim_create_buf(false, true)
  api.nvim_win_set_buf(st.prev_win, st.prev_buf)
  setup_buffer(st.prev_buf, "image_preview")
  setup_window(st.prev_win, false)
  set_opt(st.prev_win, "winbar", "")
  local width = config.options.tree.width
  local cols = width > 1 and width or math.floor(vim.o.columns * width)
  cols = math.max(24, math.min(cols, vim.o.columns - 20))
  pcall(api.nvim_win_set_width, st.tree_win, cols)
  api.nvim_set_current_win(api.nvim_win_is_valid(cur) and cur or st.tree_win)
end

local function close_preview(st)
  st.moving_prev = nil
  if st.prev_win and api.nvim_win_is_valid(st.prev_win) then
    pcall(api.nvim_win_close, st.prev_win, true)
  end
  st.prev_win, st.prev_buf = nil, nil
end

--- Go to a place in a file, in the window the tree was opened from.
local function go(st, file, lnum, col)
  local target = st.origin_win
  if target and api.nvim_win_is_valid(target) then
    api.nvim_set_current_win(target)
  else
    vim.cmd("tabnew")
    st.origin_win = api.nvim_get_current_win()
  end
  if uv.fs_realpath(api.nvim_buf_get_name(0)) ~= uv.fs_realpath(file) then
    local ok = pcall(vim.cmd, "edit " .. vim.fn.fnameescape(file))
    if not ok then
      -- the window holds unsaved changes
      vim.cmd("split " .. vim.fn.fnameescape(file))
    end
  end
  local last = api.nvim_buf_line_count(0)
  api.nvim_win_set_cursor(0, { math.min(lnum, last), col })
  vim.cmd("normal! zz")
end

--- To the line of the image: where it is written, or for a reference where it is used.
local function jump(st, node)
  go(st, node.path, node.match.lnum, node.match.col)
end

--- To where the image is defined.
local function jump_to_definition(st)
  local node = st.nodes and st.tree_win and st.nodes[api.nvim_win_get_cursor(st.tree_win)[1]]
  if not (node and node.kind == "image") then
    return
  end
  local m = node.match
  if m.kind == "reference" then
    go(st, m.def.file, m.def.lnum, m.def.col)
  else
    go(st, node.path, m.lnum, m.col)
  end
end

--- The places that use the definition under the cursor, in the quickfix list.
local function list_uses(st)
  local node = st.nodes and st.tree_win and st.nodes[api.nvim_win_get_cursor(st.tree_win)[1]]
  if not (node and node.kind == "image" and st.sum) then
    return
  end
  local m = node.match
  local target = m.kind == "reference" and m.def or { file = node.path, lnum = m.lnum, col = m.col }
  local items = {}
  for path, refs in pairs(st.sum.refs) do
    for _, r in ipairs(refs) do
      for _, d in ipairs(r.defs) do
        if d.file == target.file and d.lnum == target.lnum and d.col == target.col then
          items[#items + 1] = { filename = path, lnum = r.use.lnum, col = r.use.col + 1, text = r.use.expr .. (#r.defs > 1 and "  (one of a group)" or "") }
        end
      end
    end
  end
  table.sort(items, function(a, b)
    return a.filename == b.filename and a.lnum < b.lnum or a.filename < b.filename
  end)
  if #items == 0 then
    return vim.notify("ImgTree: no uses found for " .. node.name, vim.log.levels.INFO)
  end
  vim.fn.setqflist({}, " ", { title = "Uses of " .. node.name, items = items })
  if st.origin_win and api.nvim_win_is_valid(st.origin_win) then
    api.nvim_set_current_win(st.origin_win)
  end
  vim.cmd("botright copen")
end

local function activate(st)
  local node = current_node(st)
  if not node then
    return
  end
  st.reveal = nil
  if node.kind == "image" then
    return jump(st, node)
  end
  node.open = not node.open
  st.touched[node_id(node)] = true
  render_tree(st)
  st.preview_soon.call()
end

local function set_open(st, open)
  local node = current_node(st)
  if not node then
    return
  end
  st.reveal = nil
  if node.kind ~= "image" and node.open ~= open then
    node.open = open
    st.touched[node_id(node)] = true
    render_tree(st)
  elseif not open and node.parent and node.parent ~= st.root then
    st.want_id = node_id(node.parent)
    render_tree(st)
  end
  st.preview_soon.call()
end

local function set_all(st, open)
  st.reveal = nil
  local function visit(node)
    for _, c in ipairs(node.children) do
      if c.kind == "file" then
        c.open = open
      elseif c.kind == "dir" then
        c.open = true
        st.touched[node_id(c)] = true
        visit(c)
      end
    end
  end
  visit(st.root)
  render_tree(st)
  st.preview_soon.call()
end

local function toggle_thumbs(st)
  st.thumbs = not st.thumbs
  if st.thumbs then
    close_preview(st)
  else
    open_preview(st)
  end
  render_tree(st)
  -- the visible range is only right once the new layout is on screen
  st.tree_soon.call()
  st.preview_soon.call()
end

--- Build the rows again from what the index knows now, keeping what was open.
local function rebuild(st)
  if st.closed then
    return
  end
  local idx = st.idx
  st.scanning = idx.status ~= "ready"
  if st.scanning then
    return winbar(st)
  end
  st.uses_ready = idx.uses_ready
  st.sum = idx.uses_ready and index.summary(idx) or nil
  local was_open, first = {}, st.built ~= true
  local function remember(node)
    for _, c in ipairs(node.children) do
      if c.kind ~= "image" then
        was_open[node_id(c)] = c.open
        remember(c)
      end
    end
  end
  remember(st.root)
  st.root = M.build(st.dir, idx, st.sum, st.only)
  st.built = true

  local file_nodes, optional = {}, {}
  each_file(st.root, function(f)
    file_nodes[#file_nodes + 1] = f
    if f.has_optional then
      for _, m in ipairs(f.defs) do
        if m.optional then
          optional[#optional + 1] = m
        end
      end
    end
  end)
  local many = #file_nodes > MANY_FILES
  local function restore(node)
    for _, c in ipairs(node.children) do
      if c.kind ~= "image" then
        local id = node_id(c)
        if c.kind == "dir" and many and not st.touched[id] then
          c.open = false -- a big project starts with its directories closed
        elseif was_open[id] ~= nil then
          c.open = was_open[id]
        end
        if c.kind == "file" and c.open then
          ensure_children(c, st.eager)
        end
        restore(c)
      end
    end
  end
  st.has_optional = #optional > 0
  st.eager = #optional <= EAGER_UUIDS
  restore(st.root)
  if (#file_nodes == 1 or st.only) and first then
    for _, f in ipairs(file_nodes) do
      f.open = true
      ensure_children(f, st.eager)
    end
  end
  if st.eager then
    for _, m in ipairs(optional) do
      loader.get(m, "thumb")
    end
  end
  render_tree(st)
  render_preview(st)
end

player.add_holder(function()
  local moving = {}
  for _, st in pairs(states) do
    for _, set in ipairs({ st.moving_tree or {}, st.moving_prev or {} }) do
      for key in pairs(set) do
        moving[key] = true
      end
    end
  end
  return moving
end)

require("image_preview.images").add_holder(function()
  local held = {}
  for _, st in pairs(states) do
    for _, set in ipairs({ st.held_tree or {}, st.held_prev or {} }) do
      for key in pairs(set) do
        held[key] = true
      end
    end
  end
  return held
end)

index.listen(function(idx)
  for _, st in pairs(states) do
    if st.idx == idx then
      rebuild(st)
    end
  end
end)

--- Read the project again (only files that changed are read).
local function rescan(st, retry)
  if retry then
    loader.retry_errors()
  end
  if st.idx.status == "ready" then
    st.scanning = true
    winbar(st)
    index.refresh(st.idx.root)
  end
end

local function close(st)
  if st.closed then
    return
  end
  st.closed = true
  loader.unlisten(st.listener)
  st.preview_soon.close()
  st.tree_soon.close()
  pcall(api.nvim_del_augroup_by_id, st.group)
  states[st.tree_buf] = nil
  local tab = st.tab
  if api.nvim_tabpage_is_valid(tab) and #api.nvim_list_tabpages() > 1 then
    pcall(vim.cmd, "tabclose " .. api.nvim_tabpage_get_number(tab))
  end
  for _, b in ipairs({ st.prev_buf, st.tree_buf }) do
    if b and api.nvim_buf_is_valid(b) then
      pcall(api.nvim_buf_delete, b, { force = true })
    end
  end
  if st.origin_win and api.nvim_win_is_valid(st.origin_win) then
    pcall(api.nvim_set_current_win, st.origin_win)
  end
end

--- With no directory given the tree shows the current directory. A file
--- that is being edited somewhere else is not in there, so for such a file
--- the tree shows the project the file belongs to instead (see
--- index.root_for), or its directory when it belongs to none.
function M._project_of_buffer()
  local buf = api.nvim_get_current_buf()
  local name = api.nvim_buf_get_name(buf)
  if name == "" or vim.bo[buf].buftype ~= "" then
    return nil
  end
  local file = uv.fs_realpath(vim.fn.fnamemodify(name, ":p"))
  local cwd = uv.fs_realpath(vim.fn.getcwd())
  if not file or not cwd or file:sub(1, #cwd + 1) == cwd .. "/" then
    return nil
  end
  local abs = vim.fn.fnamemodify(name, ":p")
  local shown = vim.fn.getcwd():gsub("/+$", "")
  if abs:sub(1, #shown + 1) == shown .. "/" then
    return nil -- inside the current directory, reached through a link
  end
  return index.root_for(file)
end

--- The file in the current window and the cursor's place in it, when the
--- file is inside the directory. Its path as the tree may know it: with
--- symbolic links followed, as it is written, and under the directory as it
--- was given (the directory itself may be reached through a link).
function M._came_from(dir, real)
  local buf = api.nvim_get_current_buf()
  local name = api.nvim_buf_get_name(buf)
  if name == "" or vim.bo[buf].buftype ~= "" then
    return nil
  end
  local abs = vim.fn.fnamemodify(name, ":p")
  local given = vim.fn.fnamemodify(dir, ":p"):gsub("/+$", "")
  local paths, seen = {}, {}
  local function add(path)
    if path and not seen[path] and path:sub(1, #real + 1) == real .. "/" then
      seen[path] = true
      paths[#paths + 1] = path
    end
  end
  add(uv.fs_realpath(abs))
  add(abs)
  if abs:sub(1, #given + 1) == given .. "/" then
    add(real .. abs:sub(#given + 1))
  end
  if #paths == 0 then
    return nil
  end
  local cursor = api.nvim_win_get_cursor(0)
  return { paths = paths, lnum = cursor[1], col = cursor[2] }
end

--- Open the tree for a directory in a new tab page.
---@param dir string|nil
---@param only { defs: image_preview.Match[], title: string }|nil  show just these images
---@return table|nil state
function M.open(dir, only)
  if not dir and not only then
    dir = M._project_of_buffer()
  end
  dir = vim.fn.expand(dir or vim.fn.getcwd())
  local real = uv.fs_realpath(dir)
  if not real or vim.fn.isdirectory(real) == 0 then
    vim.notify("ImgTree: not a directory: " .. tostring(dir), vim.log.levels.ERROR)
    return nil
  end
  local origin = api.nvim_get_current_win()
  local came_from = (not only and config.options.tree.reveal ~= false) and M._came_from(dir, real) or nil
  vim.cmd("tabnew")
  local st = {
    dir = real,
    only = only,
    reveal = came_from,
    root = new_node("dir", real, real, nil),
    origin_win = origin,
    tab = api.nvim_get_current_tabpage(),
    tree_win = api.nvim_get_current_win(),
    tree_buf = api.nvim_get_current_buf(),
    thumbs = false,
    scanning = true,
    fired = {},
    touched = {}, -- directories the user opened or closed themselves
  }
  states[st.tree_buf] = st
  setup_buffer(st.tree_buf, "image_preview_tree")
  setup_window(st.tree_win, true)
  pcall(api.nvim_buf_set_name, st.tree_buf, "ImgTree " .. (only and only.title or display_dir(real)))

  st.preview_soon = util.debounce(30, function()
    if not st.closed then
      render_preview(st)
    end
  end)
  st.tree_soon = util.debounce(40, function()
    if not st.closed then
      render_tree(st)
    end
  end)
  -- called when an animation on screen is ready to play (always the same
  -- two functions: the player remembers them per animation)
  st.on_anim_tree = function()
    if not st.closed and st.thumbs then
      st.tree_soon.call()
    end
  end
  st.on_anim_prev = function()
    if not st.closed then
      st.preview_soon.call()
    end
  end
  st.listener = loader.listen(function(_, kind)
    if kind == "thumb" and (st.thumbs or st.has_optional) then
      st.tree_soon.call()
    end
    st.preview_soon.call()
  end)

  st.group = api.nvim_create_augroup("image_preview_tree_" .. st.tree_buf, { clear = true })
  api.nvim_create_autocmd("CursorMoved", {
    group = st.group,
    buffer = st.tree_buf,
    callback = function()
      if st.reveal and st.placed and api.nvim_win_is_valid(st.tree_win) and api.nvim_win_get_cursor(st.tree_win)[1] ~= st.placed then
        st.reveal = nil -- the user went somewhere else: stay there
      end
      st.preview_soon.call()
    end,
  })
  -- FocusGained: back from another program, which may have changed an image file
  api.nvim_create_autocmd({ "WinScrolled", "VimResized", "FocusGained" }, {
    group = st.group,
    callback = function()
      if st.thumbs or st.has_optional then
        st.tree_soon.call()
      end
      st.preview_soon.call()
    end,
  })
  api.nvim_create_autocmd("BufWipeout", {
    group = st.group,
    buffer = st.tree_buf,
    callback = function()
      vim.schedule(function()
        close(st)
      end)
    end,
  })

  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = st.tree_buf, nowait = true, silent = true, desc = desc })
  end
  map("<CR>", function() activate(st) end, "Open or close, or jump to the image's line")
  map("o", function() activate(st) end, "Open or close, or jump to the image's line")
  map("<2-LeftMouse>", function() activate(st) end, "Open or close, or jump to the image's line")
  map("gd", function() jump_to_definition(st) end, "Jump to where the image is defined")
  map("gr", function() list_uses(st) end, "List the places that use the image")
  map("l", function() set_open(st, true) end, "Open")
  map("h", function() set_open(st, false) end, "Close, or go to the parent")
  map("<Tab>", function() toggle_thumbs(st) end, "Thumbnails inside the tree, or the preview pane")
  map("E", function() set_all(st, true) end, "Open every file")
  map("W", function() set_all(st, false) end, "Close every file")
  map("R", function() rescan(st, true) end, "Read the project again, retry what failed")
  map("q", function() close(st) end, "Close")

  open_preview(st)
  api.nvim_set_current_win(st.tree_win)
  render_tree(st)
  st.idx = index.get(index.root_for(real))
  index.want_uses(st.idx)
  rebuild(st)
  return st
end

M._activate = activate
M._toggle_thumbs = toggle_thumbs
M._render_preview = render_preview
M._render_tree = render_tree
M._jump_to_definition = jump_to_definition
M._list_uses = list_uses
M._close = close
M._states = states

return M
