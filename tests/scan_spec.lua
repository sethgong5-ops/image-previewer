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
