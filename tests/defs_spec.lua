local H = require("harness")
local T = require("helpers")
local defs = require("image_preview.defs")

H.describe("names of definitions", function()
  local text = [[
import x from "y";
export const BANNER = "https://a.b/wide.png";
// a comment with { a brace
export const IMAGES = {
  hero: "https://a.b/hero.png",
  "top-logo":
    "https://a.b/logo.svg",
  icons: {
    cart: "11111111-1111-4111-8111-111111111111", /* { */
    bell: cdn("22222222-2222-4222-8222-222222222222"),
  },
  list: ["https://a.b/1.png", "https://a.b/2.png"],
} as const;
export const ONE = { a: "https://a.b/a.png", b: "https://a.b/b.png" };
export const M2 = new Map([
  ["hero", "https://a.b/m-hero.png"],
  ["logo", "https://a.b/m-logo.png"],
]);
export enum Icon { Cart = "https://a.b/e-cart.png", Bell = "https://a.b/e-bell.png" }
const LOCAL =
  "https://a.b/local.png";
export const Banner = (props) => {
  return <img src="https://a.b/in-component.png" />;
};
export function f() {
  return <img src="https://a.b/jsx.png" />;
}
export default {
  cover: "https://a.b/cover.png",
};
foo("https://a.b/loose.png");
export const T = cond ? "https://a.b/t1.png" : "https://a.b/t2.png";
export const FROZEN = Object.freeze({
  deep: { x: "https://a.b/x.png" },
});
]]

  local function names(items)
    local out = {}
    for _, item in ipairs(items) do
      for _, m in ipairs(item.matches) do
        local file = m.url:match("[^/]+$")
        out[file] = m.root and (m.root .. (m.path ~= "" and ("." .. m.path) or "")) or false
      end
    end
    return out
  end

  H.it("gives every image the constant and keys it belongs to", function()
    T.fresh({ uuid = { urls = { "https://cdn/{id}.png" } } })
    local items, roots, anchors = defs.of_text(text, "/x/constants.ts")
    H.eq({
      ["wide.png"] = "BANNER",
      ["hero.png"] = "IMAGES.hero",
      ["logo.svg"] = "IMAGES.top-logo", -- the value stands on the line after its key
      ["11111111-1111-4111-8111-111111111111.png"] = "IMAGES.icons.cart",
      ["22222222-2222-4222-8222-222222222222.png"] = "IMAGES.icons.bell",
      ["1.png"] = "IMAGES.list.0",
      ["2.png"] = "IMAGES.list.1",
      ["a.png"] = "ONE.a",
      ["b.png"] = "ONE.b",
      ["m-hero.png"] = "M2.hero",
      ["m-logo.png"] = "M2.logo",
      ["e-cart.png"] = "Icon.Cart",
      ["e-bell.png"] = "Icon.Bell",
      ["local.png"] = "LOCAL",
      ["in-component.png"] = false, -- inside a function: not the value of a constant
      ["jsx.png"] = false,
      ["cover.png"] = "default.cover",
      ["loose.png"] = false,
      ["t1.png"] = "T",
      ["t2.png"] = "T",
      ["x.png"] = "FROZEN.deep.x",
    }, names(items))
    H.eq(true, roots.IMAGES.exported)
    H.eq(false, roots.LOCAL.exported)
    H.eq(4, roots.IMAGES.lnum)
    H.eq(6, #roots.IMAGES.defs)
    -- where each name is written, for "go to definition" answers
    H.eq(1, #anchors[5].hero)
    H.eq(1, #anchors[6]["top-logo"])
    H.eq(2, #anchors[8].icons)
    H.eq(6, #anchors[4].IMAGES)
  end)

  H.it("follows keys down a constant", function()
    T.fresh({ uuid = { urls = { "https://cdn/{id}.png" } } })
    local _, roots = defs.of_text(text, "/x/constants.ts")
    H.eq(6, #defs.walk(roots.IMAGES, {}))
    H.eq(2, #defs.walk(roots.IMAGES, { "icons" }))
    H.eq(1, #defs.walk(roots.IMAGES, { "icons", "cart" }))
    H.eq(1, #defs.walk(roots.IMAGES, { "icons", "cart", "length" }), "what follows an image is ignored")
    H.eq(6, #defs.walk(roots.IMAGES, { "map" }), "an unknown key means the whole group")
    H.eq(2, #defs.walk(roots.T, {}))
  end)

  H.it("finds the same images as a line by line scan", function()
    T.fresh({ uuid = { urls = { "https://cdn/{id}.png" } } })
    T.add_getimg()
    local scan = require("image_preview.scan")
    local src = text .. 'const g = getImg("c0ffee-01");\n\nconst n = 1;\n'
    local by_text, lines = scan.scan_text(src, "/x/a.ts")
    local by_line = scan.scan_lines(vim.split(src, "\n", { plain = true }), "/x/a.ts")
    H.eq(#by_line, #by_text)
    for i, item in ipairs(by_line) do
      H.eq(item.lnum, by_text[i].lnum)
      H.eq(#item.matches, #by_text[i].matches)
      H.eq(item.matches[1].url, by_text[i].matches[1].url)
    end
    H.ok(#lines > 30)
    H.eq({}, (scan.scan_text("const a = 1;\nconst b = 2;\n", "/x/b.ts")))
  end)
end)
