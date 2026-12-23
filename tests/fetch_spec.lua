local H = require("harness")
local T = require("helpers")
local fetch = require("image_preview.fetch")
local imginfo = require("image_preview.imginfo")

local function get(url, w, h)
  local done, err, image
  fetch.get(url, w, h, function(e, i)
    done, err, image = true, e, i
  end)
  H.wait(function()
    return done
  end, "fetch of " .. url)
  return err, image
end

H.describe("image headers", function()
  H.it("recognises formats and sizes without external tools", function()
    H.eq({ format = "png", width = 1200, height = 630 }, imginfo.read(T.images .. "/hero.png"))
    H.eq({ format = "jpeg", width = 256, height = 256 }, imginfo.read(T.images .. "/avatar.jpg"))
    H.eq({ format = "gif", width = 400, height = 300 }, imginfo.read(T.images .. "/empty.gif"))
    H.eq({ format = "svg", width = 320, height = 96 }, imginfo.read(T.images .. "/logo.svg"))
    H.eq({ format = "svg", width = 24, height = 24 }, imginfo.sniff('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path d="M0 0"/></svg>'))
    H.eq({ format = "svg" }, imginfo.sniff('<svg xmlns="http://www.w3.org/2000/svg" width="100%"><path d="M0 0"/></svg>'))
    H.eq(nil, imginfo.read(T.images .. "/page.png"))
  end)

  H.it("reads WebP and BMP sizes", function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    vim.fn.system({ "convert", T.images .. "/empty.gif", "bmp:" .. dir .. "/a.bmp" })
    H.eq({ format = "bmp", width = 400, height = 300 }, imginfo.read(dir .. "/a.bmp"))
    for _, args in ipairs({ {}, { "-define", "webp:lossless=true" } }) do
      local cmd = { "convert", T.images .. "/empty.gif" }
      vim.list_extend(cmd, args)
      cmd[#cmd + 1] = "webp:" .. dir .. "/a.webp"
      vim.fn.system(cmd)
      if vim.v.shell_error == 0 then
        H.eq({ format = "webp", width = 400, height = 300 }, imginfo.read(dir .. "/a.webp"))
      else
        print("        (this ImageMagick cannot write WebP, skipped)")
      end
    end
  end)
end)

H.describe("download and cache", function()
  local base = T.serve()

  H.it("downloads, converts to a PNG that fits the box, reports the original", function()
    local dir = T.fresh()
    local err, image = get(base .. "/hero.png", 240, 60)
    H.eq(nil, err)
    H.match("^" .. vim.pesc(dir) .. "/%x+%-240x60%.png$", image.path)
    H.ok(image.width <= 240 and image.height <= 60, "fits the box")
    H.eq(60, image.height)
    H.eq({ format = "png", width = 1200, height = 630 }, { format = image.orig.format, width = image.orig.width, height = image.orig.height })
    H.eq(vim.fn.getfsize(T.images .. "/hero.png"), image.orig.bytes)
    H.eq("png", imginfo.read(image.path).format)
  end)

  H.it("turns JPEG, GIF and SVG into PNG", function()
    T.fresh()
    for _, name in ipairs({ "avatar.jpg", "empty.gif", "logo.svg" }) do
      local err, image = get(base .. "/" .. name, 240, 60)
      H.eq(nil, err, name)
      H.eq("png", imginfo.read(image.path).format, name)
      H.ok(image.width <= 240 and image.height <= 60, name .. " fits the box")
    end
  end)

  H.it("does not enlarge small images", function()
    T.fresh()
    local _, image = get(base .. "/avatar.jpg", 2000, 2000)
    H.eq({ 256, 256 }, { image.width, image.height })
  end)

  H.it("asks the server once, also for simultaneous and later requests", function()
    T.fresh()
    T.clear_log()
    local n = 0
    for _ = 1, 5 do
      fetch.get(base .. "/bg.png", 240, 60, function(err)
        assert(not err, err)
        n = n + 1
      end)
    end
    H.wait(function()
      return n == 5
    end, "five callbacks")
    H.eq(nil, (get(base .. "/bg.png", 240, 60)))
    H.eq(nil, (get(base .. "/bg.png", 800, 600)))
    H.eq(1, T.requests("/bg.png"))
    H.eq(1, fetch._stats.downloads)
    H.eq(2, fetch._stats.conversions)
  end)

  H.it("reports a missing image, a page that is not an image, and a bad scheme", function()
    T.fresh()
    H.eq("HTTP 404", (get(base .. "/missing.png", 240, 60)))
    H.eq("not an image", (get(base .. "/page.png", 240, 60)))
    H.eq("not an http(s) URL", (get("ftp://example.com/a.png", 240, 60)))
    local dir = require("image_preview.config").cache_dir()
    H.eq({}, vim.fn.glob(dir .. "/*", false, true), "nothing half-written stays in the cache")
  end)

  H.it("reads a local file given by absolute path", function()
    T.fresh()
    local err, image = get(T.images .. "/coupon.png", 240, 60)
    H.eq(nil, err)
    H.eq(T.images .. "/coupon.png", image.orig.path)
    H.eq(600, image.orig.width)
  end)

  H.it("makes a new picture from a local file that has changed, and keeps none of a download's", function()
    local dir = T.fresh()
    local file = vim.fn.tempname() .. ".png"
    local function put(name)
      local f = assert(io.open(file, "wb"))
      f:write(require("image_preview.util").read_file(T.images .. "/" .. name, 10 * 1024 * 1024))
      f:close()
    end
    put("coupon.png")
    local _, first = get(file, 240, 60)
    H.eq(600, first.orig.width)
    H.eq(file, first.orig.path, "read where it is")
    H.eq(1, #vim.fn.glob(dir .. "/*", false, true), "only the small picture is kept, not a copy of the file")
    -- asked again: the same small picture, nothing converted
    local conversions = fetch._stats.conversions
    local _, again = get(file, 240, 60)
    H.eq(first.path, again.path)
    H.eq(conversions, fetch._stats.conversions)
    -- another picture under the same name
    put("hero.png")
    local _, second = get(file, 240, 60)
    H.eq(1200, second.orig.width)
    H.ok(second.path ~= first.path, "a new small picture")
    H.ok(second.orig.stamp ~= first.orig.stamp)
    H.eq(conversions + 1, fetch._stats.conversions)
    -- a URL has no such mark: its name in the cache does not change
    H.eq("", fetch.stamp(base .. "/hero.png"))
    H.eq(vim.fn.sha256(base .. "/hero.png"), fetch.key(base .. "/hero.png"))
    os.remove(file)
    H.eq("", fetch.stamp(file))
  end)

  H.it("clears the cache", function()
    local dir = T.fresh()
    get(base .. "/hero.png", 240, 60)
    H.eq(2, #vim.fn.glob(dir .. "/*", false, true))
    H.eq(2, fetch.clear_cache())
    H.eq({}, vim.fn.glob(dir .. "/*", false, true))
  end)
end)
