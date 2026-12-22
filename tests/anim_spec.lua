local H = require("harness")
local T = require("helpers")
local anim = require("image_preview.anim")
local fetch = require("image_preview.fetch")
local imginfo = require("image_preview.imginfo")
local inline = require("image_preview.inline")
local player = require("image_preview.player")
local tree = require("image_preview.tree")

local api = vim.api

local function open(path)
  vim.cmd("silent! %bwipeout!")
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  return api.nvim_get_current_buf()
end

local function marks(buf)
  local out = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, inline.ns, 0, -1, { details = true })) do
    out[m[2] + 1] = m[4].virt_lines
  end
  return out
end

local function text_of(virt_line)
  local s = ""
  for _, chunk in ipairs(virt_line) do
    s = s .. chunk[1]
  end
  return s
end

--- the highlight groups of the image chunks in one virtual line
local function image_hls(virt_line)
  local out = {}
  for _, chunk in ipairs(virt_line) do
    if type(chunk[2]) == "string" and chunk[2]:match("^ImagePreviewId") then
      out[#out + 1] = chunk[2]
    end
  end
  return out
end

local function get(url, w, h)
  local res
  fetch.get(url, w or 64, h or 64, function(err, image)
    res = { err = err, image = image }
  end)
  H.wait(function()
    return res
  end, "the image")
  assert(not res.err, res.err)
  return res.image
end

local function frames(image, w, h)
  local res
  fetch.frames(image, w or 64, h or 64, function(err, fr)
    res = { err = err, frames = fr }
  end)
  H.wait(function()
    return res
  end, "the frames")
  return res.frames, res.err
end

--- every graphics command written to the fake terminal, as its control part
local function commands()
  local out = {}
  for control in T.written():gmatch("\27_G([^;\27]*)") do
    out[#out + 1] = control
  end
  return out
end

local function count(list, pattern)
  local n = 0
  for _, c in ipairs(list) do
    if c:match(pattern) then
      n = n + 1
    end
  end
  return n
end

H.describe("animated images", function()
  T.serve()

  H.it("tells from the file whether it moves, and how long each frame stays", function()
    local gif = anim.probe(T.images .. "/spin.gif", "gif")
    H.eq({ format = "gif", frames = 4, delays = { 200, 400, 200, 600 }, duration = 1400 }, gif)
    local webp = anim.probe(T.images .. "/spin.webp", "webp")
    H.eq({ format = "webp", frames = 4, delays = { 200, 400, 200, 600 }, duration = 1400 }, webp)
    local apng = anim.probe(T.images .. "/spin-apng.png", "png")
    H.eq({ format = "apng", frames = 4, delays = { 200, 400, 200, 600 }, duration = 1400 }, apng)
    H.eq(13, anim.probe(T.images .. "/ops-apng.png", "png").frames)
    -- these do not move
    H.eq(nil, anim.probe(T.images .. "/hero.png", "png"))
    H.eq(nil, anim.probe(T.images .. "/empty.gif", "gif"))
    H.eq(nil, anim.probe(T.images .. "/avatar.jpg", "jpeg"))
  end)

  H.it("gives a frame that asks for no time a tenth of a second, as browsers do", function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    -- a GIF with two frames, delays 0 and 1 hundredths
    local frame = "\44\0\0\0\0\1\0\1\0\0\2\2\68\1\0"
    local function gce(cs)
      return "\33\249\4\0" .. string.char(cs % 256, math.floor(cs / 256)) .. "\0\0"
    end
    local gif = "GIF89a\1\0\1\0\128\0\0\0\0\0\255\255\255" .. gce(0) .. frame .. gce(1) .. frame .. gce(7) .. frame .. "\59"
    local path = dir .. "/fast.gif"
    local f = assert(io.open(path, "wb"))
    f:write(gif)
    f:close()
    H.eq({ 100, 100, 70 }, anim.probe(path, "gif").delays)
  end)

  H.it("computes PNG's checksum", function()
    H.eq(0xCBF43926, anim._crc32("123456789"))
    H.eq(0, anim._crc32(""))
    H.eq(0xAE426082, anim._crc32("IEND"))
  end)

  H.it("cuts an animated PNG into PNG files, one per frame", function()
    local bytes = require("image_preview.util").read_file(T.images .. "/ops-apng.png")
    local info = anim.apng(bytes)
    H.eq({ 64, 40, 13 }, { info.width, info.height, #info.frames })
    local second = info.frames[2]
    H.eq({ 20, 16, 4, 2, 0, 0 }, { second.w, second.h, second.x, second.y, second.dispose, second.blend })
    local first = imginfo.sniff(anim.apng_frame(bytes, info, 1))
    H.eq({ "png", 64, 40 }, { first.format, first.width, first.height })
    local part = imginfo.sniff(anim.apng_frame(bytes, info, 2))
    H.eq({ "png", 20, 16 }, { part.format, part.width, part.height })
  end)

  H.it("makes every frame a whole picture of the same size", function()
    T.fresh()
    for _, name in ipairs({ "spin.gif", "spin.webp", "spin-apng.png", "ops-apng.png" }) do
      local image = get(T.images .. "/" .. name)
      H.ok(image.anim, name .. " is an animation")
      local fr, err = frames(image)
      H.eq(nil, err, name)
      H.eq(image.anim.frames, #fr.paths, name)
      H.eq(image.anim.delays, fr.delays, name)
      for i, path in ipairs(fr.paths) do
        local info = imginfo.read(path)
        H.eq({ "png", image.width, image.height }, { info.format, info.width, info.height }, name .. " frame " .. i)
      end
    end
  end)

  H.it("keeps the frames on disk and makes them only once", function()
    local dir = T.fresh()
    local image = get(T.images .. "/spin.gif")
    local before = fetch._stats.conversions
    local a = frames(image)
    H.eq(before + 1, fetch._stats.conversions)
    local b = frames(image)
    H.eq(before + 1, fetch._stats.conversions)
    H.eq(a.paths, b.paths)
    -- nothing half-made is left behind
    H.eq({}, vim.fn.glob(dir .. "/*.part*", false, true))
    -- and :ImgCacheClear takes them away
    require("image_preview").clear_cache()
    H.eq({}, vim.fn.glob(dir .. "/*", false, true))
  end)

  H.it("thins out an animation with too many frames, keeping its length", function()
    T.fresh({ animation = { max_frames = 5 } })
    local image = get(T.images .. "/ops-apng.png")
    local fr = frames(image)
    H.eq(5, #fr.paths) -- 13 frames, every third
    H.eq({ 300, 300, 300, 300, 100 }, fr.delays)
    local gif = frames(get(T.images .. "/spin.gif"))
    H.eq(4, #gif.paths)
    T.fresh({ animation = { max_frames = 2 } })
    gif = frames(get(T.images .. "/spin.gif"))
    H.eq({ 2, { 600, 800 } }, { #gif.paths, gif.delays })
  end)

  H.it("sends a long animation smaller rather than over the limit", function()
    T.fresh({ animation = { max_bytes = 4 * 4 * 48 * 24 } }) -- room for four frames of 48x24
    local image = get(T.images .. "/spin.gif", 96, 48)
    local step, w, h, delays = fetch.frame_plan(image, 96, 48)
    H.eq({ 1, 48, 24, 4 }, { step, w, h, #delays })
    local fr = frames(image, 96, 48)
    local info = imginfo.read(fr.paths[1])
    H.eq({ 48, 24 }, { info.width, info.height })
  end)

  -- A view of our own for the player: what it "has on screen", and a way
  -- to wait until an animation plays.
  local screen = {}
  player.add_holder(function()
    return screen
  end)
  local function changed() end
  local function play(image, kind, cols, rows)
    local key = player.key(image, kind, cols, rows)
    screen[key] = true
    local hl, status
    H.wait(function()
      hl, status = player.want(image, kind, cols, rows, changed)
      return hl or status == "full" or status == "failed"
    end, "the animation")
    return hl, status, key
  end
  local function fresh(opts)
    screen = {}
    player.dwell_ms = 5
    return T.fresh(opts)
  end

  H.it("has the terminal play it: every frame once, then the order to loop without end", function()
    fresh({ transfer = "file" })
    local image = get(T.images .. "/spin.gif")
    local hl = play(image, "thumb", 6, 3)
    local id = tonumber(hl:match("%d+$"))
    local cmds = commands()
    H.eq(("a=T,U=1,q=2,f=100,t=f,i=%d,c=6,r=3"):format(id), cmds[1])
    H.eq(("a=f,q=2,f=100,t=f,i=%d,z=400"):format(id), cmds[2])
    H.eq(("a=f,q=2,f=100,t=f,i=%d,z=200"):format(id), cmds[3])
    H.eq(("a=f,q=2,f=100,t=f,i=%d,z=600"):format(id), cmds[4])
    H.eq(("a=a,q=2,i=%d,r=1,z=200"):format(id), cmds[5])
    -- v=1 is "loop forever": what the file says about repeating is never read
    H.eq(("a=a,q=2,i=%d,s=3,v=1"):format(id), cmds[6])
    H.eq(6, #cmds)
    H.eq({ playing = 1, bytes = 4 * 96 * 48 * 4, known = 1 }, player.stats()) -- four frames of 96x48
    -- asking again sends nothing again
    H.eq(hl, (player.want(image, "thumb", 6, 3, changed)))
    H.eq(6, #commands())
  end)

  H.it("sends the frames' bytes when the terminal cannot read our files", function()
    fresh({ transfer = "direct" })
    local image = get(T.images .. "/ops-apng.png")
    play(image, "thumb", 6, 3)
    H.wait(function()
      return count(commands(), "^a=a,.*s=3") == 1
    end, "the order to play")
    local cmds = commands()
    H.eq(1, count(cmds, "^a=T,U=1,q=2,f=100,t=d,"))
    H.eq(12, count(cmds, "^a=f,q=2,f=100,t=d,i=%d+,z=100,m=[01]$"))
  end)

  H.it("leaves out frames rather than send too many bytes through the terminal", function()
    fresh({ transfer = "direct" })
    local fr = frames(get(T.images .. "/ops-apng.png"))
    local size = 0
    for _, path in ipairs(fr.paths) do
      size = size + vim.fn.getfsize(path)
    end
    local max = player.max_direct_bytes
    player.max_direct_bytes = math.floor(size / 3)
    local paths, delays = player._fit_direct(fr.paths, fr.delays)
    player.max_direct_bytes = max
    H.eq(4, #paths) -- 13 -> 7 -> 4
    H.eq({ fr.paths[1], fr.paths[5], fr.paths[9], fr.paths[13] }, paths)
    H.eq({ 400, 400, 400, 100 }, delays)
    -- under the limit nothing is left out
    paths = player._fit_direct(fr.paths, fr.delays)
    H.eq(13, #paths)
  end)

  H.it("gives thumbnails fewer frames than the large preview", function()
    fresh({ animation = { thumb_frames = 5 } })
    local image = get(T.images .. "/ops-apng.png")
    play(image, "thumb", 6, 3)
    H.eq(4, count(commands(), "^a=f")) -- 13 frames, every third: 5
    play(image, "preview", 12, 6)
    H.eq(4 + 12, count(commands(), "^a=f"))
  end)

  H.it("sends several animations one after the other, never mixed", function()
    fresh({ transfer = "direct" })
    local names = { "spin.gif", "spin.webp", "spin-apng.png", "ops-apng.png" }
    local list = {}
    for i, name in ipairs(names) do
      list[i] = get(T.images .. "/" .. name)
      screen[player.key(list[i], "thumb", 6, 3)] = true
      player.want(list[i], "thumb", 6, 3, changed)
    end
    H.wait(function()
      return count(commands(), "^a=a,.*s=3") == 4
    end, "all four to play")
    -- each animation's commands stand together: T, then its frames, then a, a
    local order, last = {}, nil
    for _, c in ipairs(commands()) do
      local id = c:match("i=(%d+)")
      if id and id ~= last then
        order[#order + 1] = id
        last = id
      end
    end
    H.eq(4, #order)
    H.eq(4, player.stats().playing)
  end)

  H.it("does nothing for an image that only passes by", function()
    fresh()
    player.dwell_ms = 40
    local image = get(T.images .. "/spin.gif")
    local before = fetch._stats.conversions
    local key = player.key(image, "thumb", 6, 3)
    screen[key] = true
    player.want(image, "thumb", 6, 3, changed)
    screen[key] = nil -- scrolled away again before the moment passed
    vim.wait(150)
    H.eq(before, fetch._stats.conversions)
    H.eq({ playing = 0, bytes = 0, known = 0 }, player.stats())
    H.eq(0, #commands())
  end)

  H.it("keeps an animation that is off screen for a while, then takes it out", function()
    fresh()
    local image = get(T.images .. "/spin.gif")
    local hl, _, key = play(image, "thumb", 6, 3)
    local sent = #commands()
    local now = (vim.uv or vim.loop).now()
    -- off screen for a moment and back: still there, nothing is sent again
    screen[key] = nil
    player._sweep(now + 1000)
    screen[key] = true
    H.eq(hl, (player.want(image, "thumb", 6, 3, changed)))
    H.eq(sent, #commands())
    -- off screen for long: the terminal is told to forget it
    screen[key] = nil
    player._sweep((vim.uv or vim.loop).now() + player.idle_ms + 1)
    H.eq(0, player.stats().playing)
    H.eq(0, player.stats().bytes)
    H.match("^a=d,d=I,i=%d+", commands()[sent + 1])
    -- and when it comes back it is sent again, from the frames on disk
    local before = fetch._stats.conversions
    play(image, "thumb", 6, 3)
    H.eq(before, fetch._stats.conversions)
    H.eq(1, player.stats().playing)
  end)

  H.it("keeps all animations together under a limit: those off screen make room, the rest stay still", function()
    local one = 4 * 96 * 48 * 4 -- four frames of 96x48
    fresh({ animation = { total_bytes = 2 * one } })
    local gif, webp, apng = get(T.images .. "/spin.gif"), get(T.images .. "/spin.webp"), get(T.images .. "/spin-apng.png")
    local _, _, k1 = play(gif, "thumb", 6, 3)
    play(webp, "thumb", 6, 3)
    H.eq({ 2, 2 * one }, { player.stats().playing, player.stats().bytes })
    -- a third one while the first two are on screen: it has to stay still
    local hl, status, k3 = play(apng, "thumb", 6, 3)
    H.eq({ nil, "full" }, { hl, status })
    H.eq(2, player.stats().playing)
    H.eq(0, count(commands(), "^a=d"))
    -- the first one leaves the screen; the next time the third is wanted anew, it takes its place
    screen[k1], screen[k3] = nil, nil
    player.retry_errors()
    hl, status = play(apng, "thumb", 6, 3)
    H.ok(hl, "the third one plays")
    H.eq("playing", status)
    H.eq(2, player.stats().playing)
    H.eq(1, count(commands(), "^a=d"))
    H.eq(nil, (player.want(gif, "thumb", 6, 3, changed)), "the first one is gone from the terminal")
  end)

  H.it("plays every animation on screen in the inline view, wherever the cursor is", function()
    fresh()
    vim.o.columns, vim.o.lines = 120, 60 -- room for all of the file with its thumbnails
    local dir = T.project_copy(T.root .. "/tests/fixtures/anim-project")
    local buf = open(dir .. "/src/anims.ts")
    api.nvim_win_set_cursor(0, { 1, 0 })
    require("image_preview").inline("on")
    H.wait(function()
      return player.stats().playing == 4 and count(commands(), "^a=a,.*s=3,v=1$") == 4
    end, "the four animations")
    -- the images the terminal was told to play
    local playing = {}
    for _, c in ipairs(commands()) do
      local id = c:match("^a=a,q=2,i=(%d+),s=3")
      if id then
        playing["ImagePreviewId" .. id] = true
      end
    end
    H.wait(function()
      local m = marks(buf)
      local on_nine = image_hls(m[9][1])
      return playing[image_hls(m[3][1])[1]] and playing[image_hls(m[4][1])[1]] and playing[image_hls(m[5][1])[1]] and playing[on_nine[1]] and playing[on_nine[2]]
    end, "the animations to be drawn")
    local m = marks(buf)
    -- every animation says that it is one; the still does not
    H.match("▶ 4$", text_of(m[3][1]))
    H.match("▶ 4$", text_of(m[4][1]))
    H.match("▶ 4$", text_of(m[5][1]))
    H.match("▶ 4 .*▶ 13$", text_of(m[9][1]))
    H.ok(not text_of(m[6][1]):find("▶", 1, true))
    -- the same GIF twice on screen is one animation in the terminal
    H.eq(image_hls(m[3][1])[1], image_hls(m[9][1])[1])
    -- 3 + 3 + 3 + 12 further frames
    H.eq(21, count(commands(), "^a=f"))

    -- moving the cursor changes nothing
    local before = #commands()
    api.nvim_win_set_cursor(0, { 2, 0 })
    vim.cmd("doautocmd CursorMoved")
    vim.wait(150)
    H.eq(before, #commands())
    H.eq(image_hls(m[3][1]), image_hls(marks(buf)[3][1]))

    -- the buffer leaves its window: the animations stay for a while, then go
    vim.cmd("enew")
    player._sweep((vim.uv or vim.loop).now() + 1000)
    H.eq(4, player.stats().playing)
    player._sweep((vim.uv or vim.loop).now() + player.idle_ms + 1)
    H.eq(0, player.stats().playing)
    H.eq(4, count(commands(), "^a=d,"))
    -- and come back with the buffer
    vim.cmd("buffer " .. buf)
    H.wait(function()
      return player.stats().playing == 4
    end, "the animations to come back with the buffer")
    require("image_preview").inline("off")
  end)

  H.it("plays only what is in the window, not what is scrolled away", function()
    fresh()
    local dir = T.project_copy(T.root .. "/tests/fixtures/anim-project")
    -- the animations far down, below a screen of other lines
    local path = dir .. "/src/far.ts"
    local lines = {}
    for i = 1, 200 do
      lines[i] = ("const n%d = %d;"):format(i, i)
    end
    lines[150] = ('const far = "http://127.0.0.1:%d/spin.gif";'):format(T.port())
    vim.fn.writefile(lines, path)
    vim.o.lines = 30
    local buf = open(path)
    require("image_preview").setup({ inline = { margin = 200 } }) -- loaded, though not on screen
    require("image_preview").inline("on")
    H.wait(function()
      local m = marks(buf)
      return m[150] and #image_hls(m[150][1]) == 1
    end, "the thumbnail far down")
    vim.wait(100)
    H.eq(0, player.stats().known)
    H.eq(0, count(commands(), "^a=f"))
    -- scroll to it
    api.nvim_win_set_cursor(0, { 150, 0 })
    vim.cmd("normal! zz")
    vim.cmd("doautocmd WinScrolled")
    H.wait(function()
      return player.stats().playing == 1
    end, "the animation once it is in the window")
    require("image_preview").inline("off")
  end)

  H.it("does not play when animation is turned off, and marks the image so", function()
    fresh({ animation = { enabled = false } })
    local dir = T.project_copy(T.root .. "/tests/fixtures/anim-project")
    local buf = open(dir .. "/src/anims.ts")
    require("image_preview").inline("on")
    H.wait(function()
      local m = marks(buf)
      return m[3] and #image_hls(m[3][1]) == 1
    end, "the thumbnail")
    vim.wait(200)
    H.eq(0, count(commands(), "^a=f"))
    H.match("⏸ 4$", text_of(marks(buf)[3][1]))
    require("image_preview").inline("off")
  end)

  H.it("shows the first frame, marked, when the frames cannot be made", function()
    fresh()
    -- as on a machine without ImageMagick; these PNGs are shown as they are
    local magick = fetch._magick
    fetch._magick = false
    local dir = T.project_copy(T.root .. "/tests/fixtures/anim-project")
    local path = dir .. "/src/only-apng.ts"
    vim.fn.writefile({ ('const a = "http://127.0.0.1:%d/spin-apng.png";'):format(T.port()) }, path)
    local buf = open(path)
    require("image_preview").inline("on")
    H.wait(function()
      local m = marks(buf)
      return m[1] and #image_hls(m[1][1]) == 1 and text_of(m[1][1]):find("⏸ 4", 1, true)
    end, "the still, marked as not playing")
    fetch._magick = magick
    H.eq(0, count(commands(), "^a=f"))
    H.eq(0, player.stats().playing)
    -- :ImgInline refresh tries again
    require("image_preview").inline("refresh")
    H.wait(function()
      return player.stats().playing == 1
    end, "the animation after a refresh")
    H.wait(function()
      return text_of(marks(buf)[1][1]):find("▶ 4", 1, true)
    end, "the mark to change")
    require("image_preview").inline("off")
  end)

  H.it("plays in the tree: the large preview, the grid, and the thumbnails in the rows", function()
    for _, st in pairs(tree._states) do
      tree._close(st)
    end
    vim.cmd("silent! %bwipeout!")
    fresh()
    vim.o.columns, vim.o.lines = 120, 40
    local dir = T.project_copy(T.root .. "/tests/fixtures/anim-project")
    local st = tree.open(dir)
    H.wait(function()
      return st.nodes and #st.nodes > 0 and not st.scanning
    end, "the tree")
    api.nvim_set_current_win(st.tree_win)
    vim.cmd("normal E")
    local function row_of(text)
      local row
      H.wait(function()
        for i, l in ipairs(api.nvim_buf_get_lines(st.tree_buf, 0, -1, false)) do
          if l:find(text, 1, true) then
            row = i
            return true
          end
        end
      end, "the row of " .. text)
      return row
    end
    local function preview_hls()
      local used = {}
      for _, m in ipairs(api.nvim_buf_get_extmarks(st.prev_buf, tree.preview_ns, 0, -1, { details = true })) do
        if (m[4].hl_group or ""):match("^ImagePreviewId") then
          used[m[4].hl_group] = true
        end
      end
      return used
    end

    -- the large preview of the animated PNG
    api.nvim_win_set_cursor(st.tree_win, { row_of("sticker"), 0 })
    tree._render_preview(st)
    H.wait(function()
      tree._render_preview(st)
      return player.stats().playing == 1
    end, "the preview to play")
    tree._render_preview(st)
    local text = table.concat(api.nvim_buf_get_lines(st.prev_buf, 0, -1, false), "\n")
    H.match("APNG · 4 frames", text)
    local used = vim.tbl_keys(preview_hls())
    H.eq(1, #used)
    local id = used[1]:match("%d+$")
    H.eq(1, count(commands(), "^a=a,q=2,i=" .. id .. ",s=3,v=1$"))

    -- a still image: nothing new plays
    api.nvim_win_set_cursor(st.tree_win, { row_of("still"), 0 })
    tree._render_preview(st)
    H.eq(1, player.stats().known)

    -- the grid of a file: every animation in it plays
    api.nvim_win_set_cursor(st.tree_win, { row_of("anims.ts"), 0 })
    H.wait(function()
      tree._render_preview(st)
      return player.stats().playing == 1 + 4
    end, "the grid to play")

    -- thumbnails in the rows of the tree
    tree._toggle_thumbs(st)
    H.wait(function()
      tree._render_tree(st)
      return count(commands(), "^a=a,.*s=3,v=1$") == 1 + 4 and st.moving_tree and vim.tbl_count(st.moving_tree) == 4
    end, "the rows to play")
    tree._render_tree(st)
    local playing = {}
    for _, c in ipairs(commands()) do
      local i = c:match("^a=a,q=2,i=(%d+),s=3")
      if i then
        playing["ImagePreviewId" .. i] = true
      end
    end
    local seen = 0
    for _, m in ipairs(api.nvim_buf_get_extmarks(st.tree_buf, tree.ns, 0, -1, { details = true })) do
      if playing[m[4].hl_group or ""] then
        seen = seen + 1
      end
    end
    H.eq(5, seen, "five rows (the GIF twice) are drawn with an animation")
    tree._close(st)
  end)

  H.it("tells listeners of the load event how many frames an image has", function()
    T.fresh()
    local got = {}
    local id = api.nvim_create_autocmd("User", {
      pattern = "ImagePreviewLoaded",
      callback = function(ev)
        got[#got + 1] = ev.data
      end,
    })
    local dir = T.project_copy(T.root .. "/tests/fixtures/anim-project")
    open(dir .. "/src/anims.ts")
    require("image_preview").inline("on")
    H.wait(function()
      return #got >= 6
    end, "the events")
    api.nvim_del_autocmd(id)
    local by_line = {}
    for _, d in ipairs(got) do
      by_line[d.lnum] = by_line[d.lnum] or d
    end
    H.eq({ "gif", 4 }, { by_line[3].format, by_line[3].frames })
    H.eq({ "png", 4 }, { by_line[5].format, by_line[5].frames })
    H.eq(nil, by_line[6].frames)
    require("image_preview").inline("off")
  end)
end)
