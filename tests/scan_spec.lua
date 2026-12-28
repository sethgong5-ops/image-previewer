local H = require("harness")
local config = require("image_preview.config")
local scan = require("image_preview.scan")

local function urls(line)
  local out = {}
  for _, m in ipairs(scan.scan_line(line, 1)) do
    out[#out + 1] = m.url
  end
  return out
end

H.describe("scan: built-in URL rule", function()
  config.reset()

  H.it("finds a quoted URL and its exact position", function()
    local line = [[  hero: "https://example.com/img/hero.png",]]
    local ms = scan.scan_line(line, 7)
    H.eq(1, #ms)
    H.eq("https://example.com/img/hero.png", ms[1].url)
    H.eq(7, ms[1].lnum)
    H.eq("https://example.com/img/hero.png", line:sub(ms[1].col + 1, ms[1].end_col))
    H.eq("url", ms[1].resolver)
  end)

  H.it("accepts every quote style and no quotes", function()
    H.eq({ "https://a.io/x.jpg" }, urls([[const a = 'https://a.io/x.jpg';]]))
    H.eq({ "https://a.io/x.jpg" }, urls("const a = `https://a.io/x.jpg`;"))
    H.eq({ "http://a.io/x.gif" }, urls("see http://a.io/x.gif for details"))
  end)

  H.it("keeps the query string and ignores case of the extension", function()
    H.eq({ "https://a.io/p/x.PNG?w=200&h=100#frag" }, urls([[src="https://a.io/p/x.PNG?w=200&h=100#frag"]]))
  end)

  H.it("drops delimiters of the surrounding code", function()
    H.eq({ "https://a.io/bg.webp" }, urls("background: url(https://a.io/bg.webp);"))
    H.eq({ "https://a.io/a.png" }, urls("![alt](https://a.io/a.png)."))
    H.eq({ "https://a.io/a.png" }, urls("list = [https://a.io/a.png]"))
    H.eq({ "https://a.io/a.svg" }, urls("// icon: https://a.io/a.svg, used in header"))
    H.eq({ "https://a.io/a(1).png" }, urls("x = (https://a.io/a(1).png)"))
  end)

  H.it("ignores URLs that are not images", function()
    H.eq({}, urls([[api: "https://example.com/api/v2",]]))
    H.eq({}, urls([[doc: "https://example.com/readme.html"]]))
    H.eq({}, urls([[font: "https://example.com/font.woff2?x=a.png"]]))
  end)

  H.it("finds several images on one line, in order", function()
    H.eq(
      { "https://a.io/1.png", "https://a.io/2.jpeg" },
      urls([[pair: ["https://a.io/1.png", "https://a.io/2.jpeg"],]])
    )
  end)

  H.it("honours the list of extensions", function()
    config.setup({ extensions = { "png" } })
    H.eq({}, urls([["https://a.io/1.jpg"]]))
    H.eq({ "https://a.io/1.png" }, urls([["https://a.io/1.png"]]))
    config.reset()
  end)

  H.it("skips absurdly long lines", function()
    H.eq({}, urls(string.rep("x", 5000) .. [["https://a.io/1.png"]]))
  end)
end)

H.describe("scan: resolvers", function()
  H.it("turns getImg(\"uuid\") into a URL", function()
    config.reset()
    scan.add_resolver({
      name = "getImg",
      pattern = [[getImg%(%s*["']([%w%-]+)["']%s*%)]],
      resolve = function(id)
        return "https://cdn.example.com/i/" .. id .. ".png"
      end,
    })
    local line = [[  banner: getImg("3f2a-77c1"),]]
    local ms = scan.scan_line(line, 3, "/p/src/constants.ts")
    H.eq(1, #ms)
    H.eq("https://cdn.example.com/i/3f2a-77c1.png", ms[1].url)
    H.eq("getImg", ms[1].resolver)
    H.eq([[getImg("3f2a-77c1")]], line:sub(ms[1].col + 1, ms[1].end_col))
    H.eq("banner", ms[1].label)
  end)

  H.it("mixes with plain URLs on the same line", function()
    H.eq(
      { "https://cdn.example.com/i/aa.png", "https://a.io/b.png" },
      urls([[x = [getImg('aa'), "https://a.io/b.png"] ]])
    )
  end)

  H.it("wins over the built-in rule where both match", function()
    scan.add_resolver({
      name = "cdn",
      pattern = [[cdn%(["'](https?://[^"']+)["']%)]],
      resolve = function(u)
        return u .. "?thumb=1"
      end,
    })
    H.eq({ "https://a.io/b.png?thumb=1" }, urls([[x = cdn("https://a.io/b.png")]]))
    scan.remove_resolver("cdn")
  end)

  H.it("replaces a resolver registered under the same name", function()
    local before = #config.options.resolvers
    scan.add_resolver({
      name = "getImg",
      pattern = [[getImg%(%s*["']([%w%-]+)["']%s*%)]],
      resolve = function(id)
        return "https://other.example.com/" .. id .. ".webp"
      end,
    })
    H.eq(before, #config.options.resolvers)
    H.eq({ "https://other.example.com/aa.webp" }, urls([[getImg("aa")]]))
  end)

  H.it("passes context and all captures", function()
    local seen
    scan.add_resolver({
      name = "asset",
      pattern = [[asset%((%w+),%s*(%d+)%)]],
      resolve = function(first, ctx)
        seen = { first = first, ctx = ctx }
        return ("https://a.io/%s@%sx.png"):format(ctx.captures[1], ctx.captures[2])
      end,
    })
    H.eq({ "https://a.io/logo@2x.png" }, urls("icon = asset(logo, 2)"))
    H.eq("logo", seen.first)
    H.eq({ "logo", "2" }, seen.ctx.captures)
    H.eq(1, seen.ctx.lnum)
    scan.remove_resolver("asset")
  end)

  H.it("accepts a list of patterns, and nil means no image", function()
    scan.add_resolver({
      name = "multi",
      pattern = { [[img`(%w+)`]], [[IMG%.(%u+)]] },
      resolve = function(id)
        if id == "skip" then
          return nil
        end
        return "https://a.io/" .. id:lower() .. ".png"
      end,
    })
    H.eq({ "https://a.io/one.png", "https://a.io/two.png" }, urls("a = img`one`; b = IMG.TWO; c = img`skip`"))
    scan.remove_resolver("multi")
  end)

  H.it("survives a resolver that throws or has a bad pattern", function()
    scan.add_resolver({
      name = "boom",
      pattern = "boom%((%w+)%)",
      resolve = function()
        error("nope")
      end,
    })
    scan.add_resolver({ name = "bad", pattern = "bad(%", resolve = function() end })
    H.eq({ "https://a.io/ok.png" }, urls([[boom(x) bad( "https://a.io/ok.png"]]))
    scan.remove_resolver("boom")
    scan.remove_resolver("bad")
  end)

  H.it("gives a record for each of several images, and the size a resolver asks for", function()
    config.reset()
    scan.add_resolver({
      name = "preview",
      pattern = "@preview%s+(%w+)",
      resolve = function(name)
        return {
          images = {
            "/shots/" .. name .. "/default.png",
            { "https://a.io/" .. name .. ".png", "https://b.io/" .. name .. ".png" },
          },
          rows = 10,
          max_cols = 60,
        }
      end,
    })
    local line = [[const logo = "https://e.io/logo.png"; // @preview Button]]
    local ms = scan.scan_line(line, 3)
    H.eq({ "https://e.io/logo.png", "/shots/Button/default.png", "https://a.io/Button.png" }, {
      ms[1].url,
      ms[2].url,
      ms[3].url,
    })
    -- the image written in the line is as it always was
    H.eq({ nil, nil, nil }, { ms[1].rows, ms[1].max_cols, ms[1].part })
    -- the two of the resolver: the same place in the text, one after the other
    H.eq({ 1, 2 }, { ms[2].part, ms[3].part })
    H.eq({ ms[2].col, ms[2].end_col, ms[2].text }, { ms[3].col, ms[3].end_col, ms[3].text })
    H.eq("@preview Button", ms[2].text)
    H.eq({ 10, 60, 10, 60 }, { ms[2].rows, ms[2].max_cols, ms[3].rows, ms[3].max_cols })
    -- each is given like a single image: a path or URL, or a list to try in order
    H.eq({ "/shots/Button/default.png" }, ms[2].candidates)
    H.eq({ "https://a.io/Button.png", "https://b.io/Button.png" }, ms[3].candidates)
    H.ok(ms[2].key ~= ms[3].key)
    -- their file names tell them apart
    H.eq({ "logo", "default.png", "Button.png" }, { ms[1].label, ms[2].label, ms[3].label })
    scan.remove_resolver("preview")
  end)

  H.it("keeps a plain list as one image, and takes a size with it", function()
    config.reset()
    local answer
    scan.add_resolver({
      name = "any",
      pattern = "img%((%w+)%)",
      resolve = function()
        return answer
      end,
    })
    local function one()
      return scan.scan_line("x = img(a)", 1)
    end
    answer = { "https://a.io/x.png", "https://b.io/x.png" }
    H.eq(1, #one())
    H.eq({ answer, nil, nil }, { one()[1].candidates, one()[1].rows, one()[1].part })
    -- a size for one image
    answer = { "https://a.io/x.png", "https://b.io/x.png", rows = 8 }
    H.eq({ 1, 8, nil, 2 }, { #one(), one()[1].rows, one()[1].max_cols, #one()[1].candidates })
    answer = { images = { "/abs/x.png" }, max_cols = 50.9 }
    H.eq({ 1, nil, 50, nil }, { #one(), one()[1].rows, one()[1].max_cols, one()[1].part })
    H.eq("x", one()[1].label, "a single image is named as ever")
    -- nothing to show
    answer = { images = {} }
    H.eq(0, #one())
    answer = { images = "nope" }
    H.eq(0, #one())
    answer = { images = { "", 7, "/abs/y.png" } }
    H.eq({ "/abs/y.png" }, { one()[1].url })
    -- sizes that make no sense are left out, very large ones are cut
    answer = { images = { "/abs/x.png" }, rows = 0, max_cols = "wide" }
    H.eq({ nil, nil }, { one()[1].rows, one()[1].max_cols })
    answer = { images = { "/abs/x.png" }, rows = 5000, max_cols = 5000 }
    H.eq({ 100, 297 }, { one()[1].rows, one()[1].max_cols })
    scan.remove_resolver("any")
  end)

  H.it("keeps resolvers added before setup() is called", function()
    scan.add_resolver({
      name = "early",
      pattern = "early%((%w+)%)",
      resolve = function(id)
        return "https://a.io/" .. id .. ".png"
      end,
    })
    config.setup({ inline = { rows = 4 } })
    H.eq({ "https://a.io/z.png" }, urls("early(z)"))
    H.eq(4, config.options.inline.rows)
    config.reset()
    scan.remove_resolver("early")
    scan.remove_resolver("getImg")
  end)
end)

H.describe("scan: labels", function()
  H.it("uses the key or constant name", function()
    config.reset()
    local function label(line)
      return scan.scan_line(line, 1)[1].label
    end
    H.eq("hero", label([[  hero: "https://a.io/x/1.png",]]))
    H.eq("LOGO_URL", label([[export const LOGO_URL = "https://a.io/x/logo.svg";]]))
    H.eq("emptyState", label([[  'emptyState': 'https://a.io/e.png']]))
  end)

  H.it("falls back to the file name for generic attributes", function()
    local function label(line)
      return scan.scan_line(line, 1)[1].label
    end
    H.eq("banner.png", label([[<img src="https://a.io/x/banner.png?v=3" />]]))
    H.eq("bg.webp", label([[  background: url(https://a.io/bg.webp);]]))
    H.eq("a.png", label([[![shot](https://a.io/a.png)]]))
  end)
end)

H.describe("scan: whole files", function()
  H.it("groups matches by line", function()
    config.reset()
    scan.add_resolver({
      name = "getImg",
      pattern = [[getImg%(%s*["']([%w%-]+)["']%s*%)]],
      resolve = function(id)
        return "https://cdn.example.com/i/" .. id .. ".png"
      end,
    })
    local lines = vim.fn.readfile(_G.TEST_ROOT .. "/tests/fixtures/project/src/constants.ts")
    local items = scan.scan_lines(lines, "constants.ts")
    local got = {}
    for _, item in ipairs(items) do
      got[#got + 1] = item.lnum .. ":" .. item.matches[1].label
    end
    H.eq({ "5:hero", "6:avatar", "7:logo", "8:empty", "9:notFound", "10:coupon" }, got)
    scan.remove_resolver("getImg")
  end)
end)
