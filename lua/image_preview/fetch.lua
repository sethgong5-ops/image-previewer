-- Download (curl), cache on disk, and convert to PNG (ImageMagick).
-- Nothing here knows where a URL came from or how it will be drawn.
local anim = require("image_preview.anim")
local config = require("image_preview.config")
local imginfo = require("image_preview.imginfo")
local util = require("image_preview.util")

local uv = util.uv
local M = {}

-- ---------------------------------------------------------------------------
-- a small process queue
-- ---------------------------------------------------------------------------

local running = 0
local queue = {}

local function pump()
  while running < config.options.download.concurrency and #queue > 0 do
    local job = table.remove(queue, 1)
    running = running + 1
    local stderr, stdout = {}, {}
    local ok, id = pcall(vim.fn.jobstart, job.cmd, {
      stderr_buffered = true,
      stdout_buffered = true,
      on_stderr = function(_, data)
        stderr = data or {}
      end,
      on_stdout = function(_, data)
        stdout = data or {}
      end,
      on_exit = function(_, code)
        running = running - 1
        local msg = vim.trim(table.concat(stderr, "\n"))
        local out = vim.trim(table.concat(stdout, "\n"))
        util.one_per_turn(function()
          job.cb(code, msg, out)
          pump()
        end)
      end,
    })
    if not ok or id <= 0 then
      running = running - 1
      vim.schedule(function()
        job.cb(-1, "could not start " .. tostring(job.cmd[1]))
        pump()
      end)
    end
  end
end

---@param cmd string[]
---@param cb fun(code: integer, stderr: string, stdout: string)
local function run(cmd, cb)
  queue[#queue + 1] = { cmd = cmd, cb = cb }
  pump()
end

-- ---------------------------------------------------------------------------
-- cache layout:  <dir>/<sha256(url)>            the download, untouched
--                <dir>/<sha256(url)>-WxH.png    converted to fit W x H pixels
--
-- A local file is not copied: it is read where it is. What is made from it
-- (the PNG that fits the box, the frames of an animation) is kept like that
-- of a download, under a name that also holds when the file was last changed
-- and how big it is. So a file that was changed gets new ones.
-- ---------------------------------------------------------------------------

local function ensure_dir()
  local dir = config.cache_dir()
  if vim.fn.isdirectory(dir) == 0 then
    vim.fn.mkdir(dir, "p")
  end
  return dir
end

local function is_local(url)
  return url:sub(1, 1) == "/" or url:match("^file://") ~= nil
end

local function local_path(url)
  return (url:gsub("^file://", ""))
end

M.is_local = is_local

--- What tells one state of a local file from another: when it was last
--- changed, and its size. "" for a URL, and for a file that is not there.
---@param url string
---@return string
function M.stamp(url)
  if not is_local(url) then
    return ""
  end
  local st = uv.fs_stat(local_path(url))
  if not st or st.type ~= "file" then
    return ""
  end
  return ("%d.%d.%d"):format(st.mtime.sec, st.mtime.nsec or 0, st.size)
end

function M.key(url)
  local stamp = M.stamp(url)
  return vim.fn.sha256(stamp == "" and url or (url .. "\n" .. stamp))
end

function M.original_path(url)
  if is_local(url) then
    return local_path(url)
  end
  return config.cache_dir() .. "/" .. M.key(url)
end

function M.variant_path(url, w, h)
  return ("%s/%s-%dx%d.png"):format(config.cache_dir(), M.key(url), w, h)
end

local function exists(path)
  local st = uv.fs_stat(path)
  return st ~= nil and st.type == "file" and st.size > 0, st
end

--- The ImageMagick command, or nil.
function M.magick()
  if M._magick == nil then
    if vim.fn.executable("magick") == 1 then
      M._magick = "magick"
    elseif vim.fn.executable("convert") == 1 and vim.fn.has("win32") == 0 then
      M._magick = "convert"
    else
      M._magick = false
    end
  end
  return M._magick or nil
end

local function short_error(msg, code)
  msg = (msg or ""):gsub("^curl: %(%d+%) ", "")
  local http = msg:match("error: (%d%d%d)")
  if http then
    return "HTTP " .. http
  end
  msg = msg:match("[^\n]*$") or msg
  if msg == "" then
    msg = "exit code " .. tostring(code)
  end
  if #msg > 80 then
    msg = msg:sub(1, 77) .. "..."
  end
  return msg
end

-- ---------------------------------------------------------------------------
-- step 1: the original file
-- ---------------------------------------------------------------------------

local downloading = {} ---@type table<string, fun(err: string|nil)[]>

-- Answers that mean "there is no such image here", as opposed to "could not
-- find out". Some storage services say 403 for a missing object.
local NOT_THERE = { [403] = true, [404] = true, [410] = true }

---@param url string
---@param cb fun(err: string|nil, path: string|nil, miss: boolean|nil)  miss: the server said it is not there
local function ensure_original(url, cb)
  local path = M.original_path(url)
  if is_local(url) then
    if exists(path) then
      return cb(nil, path)
    end
    return cb("no such file", nil, true)
  end
  if not url:match("^https?://") then
    return cb("not an http(s) URL")
  end
  if exists(path) then
    return cb(nil, path)
  end
  if downloading[url] then
    table.insert(downloading[url], cb)
    return
  end
  downloading[url] = { cb }
  local function finish(err, miss)
    local waiting = downloading[url]
    downloading[url] = nil
    for _, f in ipairs(waiting) do
      f(err, not err and path or nil, err ~= nil and miss == true)
    end
  end
  if vim.fn.executable("curl") ~= 1 then
    return finish("curl is not installed")
  end
  ensure_dir()
  local tmp = ("%s.part%d"):format(path, uv.os_getpid())
  local opts = config.options.download
  local cmd = {
    "curl", "-fsSL",
    "--proto", "=http,https", "--proto-redir", "=http,https",
    "--max-time", tostring(opts.timeout),
    "--max-filesize", tostring(opts.max_size),
  }
  vim.list_extend(cmd, opts.curl_args or {})
  vim.list_extend(cmd, { "-w", "%{http_code}", "-o", tmp, "--", url })
  M._stats.downloads = M._stats.downloads + 1
  run(cmd, function(code, stderr, stdout)
    if code ~= 0 then
      os.remove(tmp)
      local http = tonumber((stdout or ""):match("(%d%d%d)%s*$"))
      if http and http >= 400 then
        return finish("HTTP " .. http, NOT_THERE[http] == true)
      end
      -- timeout, no network, ...: we do not know whether the image exists
      return finish(short_error(stderr, code), false)
    end
    if not exists(tmp) then
      os.remove(tmp)
      return finish("empty response", true)
    end
    local info = imginfo.read(tmp)
    if not info then
      os.remove(tmp)
      return finish("not an image", true)
    end
    local ok, err = os.rename(tmp, path)
    if not ok then
      os.remove(tmp)
      return finish("cache: " .. tostring(err))
    end
    finish(nil)
  end)
end

-- ---------------------------------------------------------------------------
-- step 2: a PNG no larger than a pixel box
-- ---------------------------------------------------------------------------

local converting = {} ---@type table<string, fun(err: string|nil)[]>

--- The call that draws an SVG as a PNG of w x h pixels at most. Vector
--- graphics are drawn at the size they are shown, small icons included.
---@return string[]
local function rsvg_command(orig, w, h, to)
  return { "rsvg-convert", "--keep-aspect-ratio", "-w", tostring(w), "-h", tostring(h), "-o", to, orig }
end

--- The ImageMagick call that makes a PNG of w x h pixels at most from the
--- first frame of `orig`. A picture that is smaller already stays as it is.
---@return string[]
local function magick_command(magick, orig, format, w, h, to)
  local cmd = { magick }
  if format == "svg" then
    vim.list_extend(cmd, { "-density", "300" })
  end
  vim.list_extend(cmd, {
    "-background", "none",
    -- an explicit coder: the file's content, not its name, decided the format
    ("%s:%s[0]"):format(format, orig),
    "-thumbnail", ("%dx%d>"):format(w, h),
    "png:" .. to,
  })
  return cmd
end

---@param url string
---@param orig string
---@param info table
---@param w integer
---@param h integer
---@param cb fun(err: string|nil, path: string|nil)
local function ensure_variant(url, orig, info, w, h, cb)
  local out = M.variant_path(url, w, h)
  if exists(out) then
    return cb(nil, out)
  end
  local magick = M.magick()
  local rsvg = info.format == "svg" and vim.fn.executable("rsvg-convert") == 1
  if not magick and not rsvg then
    if info.format == "png" then
      -- the terminal scales it; only costs more bytes
      return cb(nil, orig)
    end
    if info.format == "svg" then
      return cb("rsvg-convert or ImageMagick is needed for SVG")
    end
    return cb(("ImageMagick is needed for %s"):format(info.format:upper()))
  end
  if converting[out] then
    table.insert(converting[out], cb)
    return
  end
  converting[out] = { cb }
  local function finish(err)
    local waiting = converting[out]
    converting[out] = nil
    for _, f in ipairs(waiting) do
      f(err, not err and out or nil)
    end
  end
  ensure_dir()
  local tmp = ("%s.part%d.png"):format(out, uv.os_getpid())
  local cmd = rsvg and rsvg_command(orig, w, h, tmp) or magick_command(magick, orig, info.format, w, h, tmp)
  M._stats.conversions = M._stats.conversions + 1
  run(cmd, function(code, stderr)
    if code ~= 0 or not exists(tmp) then
      os.remove(tmp)
      return finish("convert: " .. short_error(stderr, code))
    end
    local ok, err = os.rename(tmp, out)
    if not ok then
      os.remove(tmp)
      return finish("cache: " .. tostring(err))
    end
    finish(nil)
  end)
end

-- ---------------------------------------------------------------------------
-- public
-- ---------------------------------------------------------------------------

---@class image_preview.Image
---@field path string     a PNG the terminal can show
---@field width integer   pixel size of that PNG
---@field height integer
---@field orig { path: string, format: string, width: integer|nil, height: integer|nil, bytes: integer }
---@field url string      where it was loaded from
---@field anim { format: string, frames: integer, delays: integer[], duration: integer }|nil  set when the file is an animation

--- Get an image as a PNG that fits into `w` x `h` pixels.
---@param url string
---@param w integer
---@param h integer
---@param cb fun(err: string|nil, image: image_preview.Image|nil, miss: boolean|nil)
function M.get(url, w, h, cb)
  w, h = math.max(1, math.floor(w)), math.max(1, math.floor(h))
  ensure_original(url, function(err, orig, miss)
    if err then
      return cb(err, nil, miss)
    end
    local info = imginfo.read(orig)
    if not info then
      return cb("not an image")
    end
    local _, st = exists(orig)
    ensure_variant(url, orig, info, w, h, function(err2, path)
      if err2 then
        return cb(err2)
      end
      local pinfo = imginfo.read(path)
      if not pinfo or pinfo.format ~= "png" or not pinfo.width then
        return cb("convert: bad output")
      end
      cb(nil, {
        url = url,
        path = path,
        width = pinfo.width,
        height = pinfo.height,
        anim = anim.probe(orig, info.format),
        orig = {
          path = orig,
          stamp = M.stamp(url), -- of a local file: tells it from the file before a change
          format = info.format,
          width = info.width,
          height = info.height,
          bytes = st and st.size or 0,
        },
      })
    end)
  end)
end

-- ---------------------------------------------------------------------------
-- step 3, only for an animation that is played: every frame as a PNG
--
--   <dir>/<sha256(url)>-WxH-aS-0000.png ...   frame by frame, each a whole picture
--   <dir>/<sha256(url)>-WxH-aS.ok             written last: the number of frames
--
-- S is the step: 1 keeps every frame, 2 every second one, and so on.
-- ---------------------------------------------------------------------------

local framing = {} ---@type table<string, function[]>

-- animated PNGs waiting to be taken apart, one at a time
local splitting = {} ---@type (fun(next_file: fun()))[]
local split_busy = false

local function split_next()
  if split_busy then
    return
  end
  local job = table.remove(splitting, 1)
  if not job then
    return
  end
  split_busy = true
  job(function()
    split_busy = false
    vim.defer_fn(split_next, 1)
  end)
end

--- How an animation is cut down to what the limits allow.
---@param image image_preview.Image
---@param w integer pixel box
---@param h integer
---@param max_frames integer|nil  default: animation.max_frames
---@return integer step, integer w, integer h, integer[] delays
function M.frame_plan(image, w, h, max_frames)
  local o = config.options.animation
  local a = image.anim
  local step = math.max(1, math.ceil(a.frames / math.max(1, max_frames or o.max_frames)))
  local delays = {}
  for i = 1, a.frames, step do
    local d = 0
    for k = i, math.min(i + step - 1, a.frames) do
      d = d + a.delays[k]
    end
    delays[#delays + 1] = d
  end
  -- the size a frame comes out at: fitted into the box, never enlarged
  local ow, oh = image.orig.width or w, image.orig.height or h
  local scale = math.min(1, w / ow, h / oh)
  local fw, fh = math.max(1, ow * scale), math.max(1, oh * scale)
  local total = #delays * fw * fh * 4
  if total > o.max_bytes then
    local shrink = math.sqrt(o.max_bytes / total)
    w = math.max(16, math.floor(fw * shrink / 8) * 8)
    h = math.max(16, math.floor(fh * shrink / 8) * 8)
  end
  return step, w, h, delays
end

local function frame_prefix(url, w, h, step)
  return ("%s/%s-%dx%d-a%d"):format(config.cache_dir(), M.key(url), w, h, step)
end

local function frame_paths(prefix, n)
  local paths = {}
  for i = 1, n do
    paths[i] = ("%s-%04d.png"):format(prefix, i - 1)
    if not exists(paths[i]) then
      return nil
    end
  end
  return paths
end

--- ImageMagick arguments that put the frames of a GIF or WebP together.
local function coalesce_cmd(magick, format, orig, frames, step, w, h, prefix)
  local cmd = { magick, "-background", "none", ("%s:%s"):format(format, orig), "-coalesce" }
  if step > 1 then
    local drop = {}
    for i = 0, frames - 1, step do
      if step > 1 and i + 1 <= frames - 1 then
        drop[#drop + 1] = ("%d-%d"):format(i + 1, math.min(i + step - 1, frames - 1))
      end
    end
    vim.list_extend(cmd, { "-delete", table.concat(drop, ",") })
  end
  -- the files are numbered as the frames were in the original, gaps and all
  vim.list_extend(cmd, { "-thumbnail", ("%dx%d>"):format(w, h), "+repage", ("png:%s-%%04d.png"):format(prefix) })
  return cmd
end

--- ImageMagick arguments that build every frame of an animated PNG from
--- the pieces anim.apng_frame() wrote: each piece is put in its place on
--- the picture so far, drawn over it or replacing it, and afterwards its
--- area stays, is cleared, or goes back to what it was, as the file says.
local function apng_cmd(magick, info, subs, step, w, h, prefix)
  local cmd = { magick, "-size", ("%dx%d"):format(info.width, info.height), "xc:none", "-write", "mpr:c", "+delete" }
  local function add(...)
    vim.list_extend(cmd, { ... })
  end
  local out = 0
  for k, f in ipairs(info.frames) do
    local at = ("+%d+%d"):format(f.x, f.y)
    add("(", "mpr:c", "(", "png:" .. subs[k], ")", "-geometry", at, "-compose", f.blend == 0 and "Copy" or "Over", "-composite", "-write", "mpr:o")
    if (k - 1) % step == 0 then
      add("-thumbnail", ("%dx%d>"):format(w, h), "-write", ("png:%s-%04d.png"):format(prefix, out))
      out = out + 1
    end
    add("+delete", ")")
    local dispose = f.dispose
    if dispose == 2 and k == 1 then
      dispose = 1
    end
    if dispose == 0 then
      add("(", "mpr:o", "-write", "mpr:c", "+delete", ")")
    elseif dispose == 1 then
      add("(", "mpr:o", "(", "-size", ("%dx%d"):format(f.w, f.h), "xc:none", ")", "-geometry", at, "-compose", "Copy", "-composite", "-write", "mpr:c", "+delete", ")")
    end
  end
  add("mpr:c", "null:")
  return cmd
end

M._apng_cmd = apng_cmd

--- The frames of an animated image as PNG files that fit into `w` x `h`
--- pixels, each a whole picture, with the time each one is shown.
---@param image image_preview.Image  with image.anim set
---@param w integer
---@param h integer
---@param cb fun(err: string|nil, frames: { paths: string[], delays: integer[] }|nil)
---@param max_frames integer|nil  thin out to at most this many; default: animation.max_frames
function M.frames(image, w, h, cb, max_frames)
  local a = image.anim
  if not a then
    return cb("not an animation")
  end
  local step, delays
  step, w, h, delays = M.frame_plan(image, w, h, max_frames)
  local n = #delays
  local prefix = frame_prefix(image.url, w, h, step)
  local function result()
    if tonumber(util.read_file(prefix .. ".ok", 64) or "") ~= n then
      return nil
    end
    local paths = frame_paths(prefix, n)
    return paths and { paths = paths, delays = delays } or nil
  end
  local have = result()
  if have then
    return cb(nil, have)
  end
  local magick = M.magick()
  if not magick then
    return cb("ImageMagick is needed to play animations")
  end
  if framing[prefix] then
    table.insert(framing[prefix], cb)
    return
  end
  framing[prefix] = { cb }
  local temp, rename = {}, false
  local function finish(err)
    for _, path in ipairs(temp) do
      os.remove(path)
    end
    local waiting = framing[prefix]
    framing[prefix] = nil
    local res = not err and result() or nil
    for _, f in ipairs(waiting) do
      f(err or (not res and "convert: frames are missing") or nil, res)
    end
  end
  ensure_dir()
  local function convert(cmd)
    M._stats.conversions = M._stats.conversions + 1
    M._stats.animations = M._stats.animations + 1
    run(cmd, function(code, stderr)
      M._frames_done(code, stderr, prefix, n, temp, rename, finish)
    end)
  end
  if a.format == "apng" then
    -- Taking the file apart happens here, in Neovim: a few frames at a
    -- time, and one file after the other, so that nothing stalls.
    table.insert(splitting, function(next_file)
      local bytes = util.read_file(image.orig.path)
      local info = bytes and anim.apng(bytes)
      if not info or #info.frames ~= a.frames then
        finish("could not read the animation")
        return next_file()
      end
      local k = 1
      local function some()
        local start = uv.hrtime()
        while k <= #info.frames do
          temp[k] = ("%s.part%d-%04d.png"):format(prefix, uv.os_getpid(), k)
          local f = io.open(temp[k], "wb")
          if not f then
            finish("cache: cannot write")
            return next_file()
          end
          f:write(anim.apng_frame(bytes, info, k))
          f:close()
          k = k + 1
          if k <= #info.frames and (uv.hrtime() - start) / 1e6 > 5 then
            return vim.defer_fn(some, 1)
          end
        end
        convert(apng_cmd(magick, info, temp, step, w, h, prefix))
        next_file()
      end
      some()
    end)
    return split_next()
  end
  local part = ("%s.part%d"):format(prefix, uv.os_getpid())
  for i = 1, n do
    temp[i] = ("%s-%04d.png"):format(part, (i - 1) * step)
  end
  rename = true
  convert(coalesce_cmd(magick, a.format, image.orig.path, a.frames, step, w, h, part))
end

--- After ImageMagick ran: put the frames under their names and say so.
function M._frames_done(code, stderr, prefix, n, temp, rename, finish)
  if code == 0 and rename then
    for i = 1, n do
      os.rename(temp[i], ("%s-%04d.png"):format(prefix, i - 1))
    end
  end
  if code ~= 0 or not frame_paths(prefix, n) then
    return finish("convert: " .. short_error(stderr, code))
  end
  local f = io.open(prefix .. ".ok", "w")
  if f then
    f:write(tostring(n))
    f:close()
  end
  finish(nil)
end

-- ---------------------------------------------------------------------------
-- several candidate URLs for one image (two CDNs, say)
-- ---------------------------------------------------------------------------

local winners = {} ---@type table<string, string>  candidates joined -> the URL that had the image

local function winner_file(key)
  return ("%s/%s.hit"):format(config.cache_dir(), vim.fn.sha256(key))
end

--- The candidate that had the image last time, if we remember one.
---@param candidates string[]
---@return string|nil
function M.remembered(candidates)
  local key = table.concat(candidates, "\n")
  local url = winners[key]
  if url == nil then
    url = vim.trim(util.read_file(winner_file(key), 8192) or "")
    winners[key] = url -- "" when there is nothing on disk either
  end
  if url ~= "" and vim.tbl_contains(candidates, url) then
    return url
  end
  return nil
end

local function remember(candidates, url)
  local key = table.concat(candidates, "\n")
  if winners[key] == url then
    return
  end
  winners[key] = url
  ensure_dir()
  local f = io.open(winner_file(key), "w")
  if f then
    f:write(url, "\n")
    f:close()
  end
end

--- Is this image already known to exist (so that views can make room for it
--- before it is loaded)?
---@param candidates string[]
function M.known(candidates)
  if #candidates == 1 then
    return (exists(M.original_path(candidates[1])))
  end
  return M.remembered(candidates) ~= nil
end

--- Like get(), for a list of URLs of which one should have the image. They
--- are tried in order; the next one only after the server said "not there".
--- Any other failure ends the search with that error, because then we do not
--- know. The URL that worked is remembered and tried first from then on.
---@param candidates string[]
---@param w integer
---@param h integer
---@param cb fun(err: string|nil, image: image_preview.Image|nil, miss: boolean|nil)  miss: none of them has it
function M.get_any(candidates, w, h, cb)
  if #candidates == 0 then
    return cb("no URL", nil, true)
  end
  if #candidates == 1 then
    return M.get(candidates[1], w, h, cb)
  end
  local order = {}
  local first = M.remembered(candidates)
  if first then
    order[1] = first
  end
  for _, url in ipairs(candidates) do
    if url ~= first then
      order[#order + 1] = url
    end
  end
  local function try(i, last_err)
    if i > #order then
      return cb(last_err or "not found", nil, true)
    end
    M.get(order[i], w, h, function(err, image, miss)
      if not err then
        remember(candidates, order[i])
        return cb(nil, image)
      end
      if miss then
        return try(i + 1, err)
      end
      cb(err, nil, false)
    end)
  end
  try(1)
end

--- Remove everything in the cache directory. Returns the number of files removed.
function M.clear_cache()
  winners = {}
  local dir = config.cache_dir()
  local n = 0
  local handle = uv.fs_scandir(dir)
  if not handle then
    return 0
  end
  while true do
    local name, typ = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if typ == "file" and name:match("^%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x") then
      if os.remove(dir .. "/" .. name) then
        n = n + 1
      end
    end
  end
  return n
end

M._stats = { downloads = 0, conversions = 0, animations = 0 }

--- Forget remembered winners in memory, as a new session would (for tests).
function M._forget()
  winners = {}
end

return M
