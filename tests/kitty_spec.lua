local H = require("harness")
local kitty = require("image_preview.kitty")
local util = require("image_preview.util")

local P = "\244\142\187\174" -- U+10EEEE in UTF-8

H.describe("kitty protocol", function()
  H.it("has the 297 row/column marks, starting as the documentation says", function()
    local d = require("image_preview.diacritics")
    H.eq(297, #d)
    H.eq({ 0x0305, 0x030D, 0x030E, 0x0310 }, { d[1], d[2], d[3], d[4] })
    H.eq(0x1D244, d[297])
  end)

  H.it("encodes UTF-8", function()
    H.eq(P, util.utf8(0x10EEEE))
    H.eq("\204\133", util.utf8(0x0305))
    H.eq("A", util.utf8(65))
    H.eq("\226\130\172", util.utf8(0x20AC))
  end)

  H.it("builds the 2x2 placeholder from kitty's documentation", function()
    -- printf "\U10EEEE\U0305\U0305\U10EEEE\U0305\U030D"
    -- printf "\U10EEEE\U030D\U0305\U10EEEE\U030D\U030D"
    local d0, d1 = util.utf8(0x0305), util.utf8(0x030D)
    H.eq({ P .. d0 .. d0 .. P .. d0 .. d1, P .. d1 .. d0 .. P .. d1 .. d1 }, kitty.placeholder_rows(2, 2))
  end)

  H.it("makes every row as wide as the image", function()
    local rows = kitty.placeholder_rows(24, 3)
    H.eq(3, #rows)
    for _, r in ipairs(rows) do
      H.eq(24, vim.fn.strdisplaywidth(r))
      H.eq(24 * 3, vim.fn.strchars(r))
    end
  end)

  H.it("base64 fallback matches the RFC test vectors", function()
    local cases = { [""] = "", f = "Zg==", fo = "Zm8=", foo = "Zm9v", foob = "Zm9vYg==", fooba = "Zm9vYmE=", foobar = "Zm9vYmFy" }
    for input, expected in pairs(cases) do
      H.eq(expected, util._base64_lua(input))
    end
    H.eq("AP/+gA==", util._base64_lua("\0\255\254\128"))
  end)

  H.it("transmits a file by path with a virtual placement", function()
    local seqs = kitty.transmit_file(42, "/tmp/a.png", 10, 3)
    H.eq({ "\27_Ga=T,U=1,q=2,f=100,t=f,i=42,c=10,r=3;L3RtcC9hLnBuZw==\27\\" }, seqs)
  end)

  H.it("transmits bytes in chunks of at most 4096", function()
    local data = string.rep("\1\2\3", 2000) -- 6000 bytes -> 8000 base64 chars
    local seqs = kitty.transmit_data(7, data, 4, 2)
    H.eq(2, #seqs)
    H.match("^\27_Ga=T,U=1,q=2,f=100,t=d,i=7,c=4,r=2,m=1;", seqs[1])
    H.match("^\27_Gm=0;", seqs[2])
    local body = ""
    for _, s in ipairs(seqs) do
      local payload = s:match(";(.*)\27\\$")
      H.ok(#payload <= 4096)
      body = body .. payload
    end
    H.eq(util.base64(data), body)
    H.eq(1, #kitty.transmit_data(7, "tiny", 1, 1))
    H.match(",m=0;", kitty.transmit_data(7, "tiny", 1, 1)[1])
  end)

  H.it("wraps for tmux and deletes by id", function()
    H.eq("\27Ptmux;\27\27_Ga=d,d=I,i=9,q=2\27\27\\\27\\", kitty.wrap_tmux(kitty.delete(9)))
  end)
end)

H.describe("images kept in the terminal", function()
  local images = require("image_preview.images")
  local T = require("helpers")

  H.it("drops thumbnails used longest ago, never one that is on screen, and uses ids again", function()
    T.fresh({ transfer = "file" })
    local old_max = images.max_small
    images.max_small = 10
    local on_screen = {}
    images.add_holder(function()
      return on_screen
    end)

    local ids = {}
    local function show(i)
      local p = images.acquire(("/tmp/thumb-%d.png"):format(i), 4, 2)
      ids[p.id] = true
      return p
    end
    local kept = { show(1), show(2), show(3) }
    for _, p in ipairs(kept) do
      on_screen[p.key] = true
    end
    for i = 4, 60 do
      show(i)
      if i % 4 == 0 then
        vim.wait(2) -- a new redraw
      end
    end
    H.ok(images.count() <= 14, "about ten are kept, not sixty: " .. images.count())
    local written = T.written()
    H.ok(select(2, written:gsub("a=d,d=I", "")) >= 45, "the rest was deleted from the terminal")
    for _, p in ipairs(kept) do
      H.ok(not written:find(("a=d,d=I,i=%d"):format(p.id), 1, true), "what is on screen stays")
      H.eq(p.id, images.acquire(p.path, 4, 2).id)
    end
    H.ok(vim.tbl_count(ids) <= 20, "ids, and with them highlight groups, are used again: " .. vim.tbl_count(ids))

    -- one that was dropped is sent again when it is needed again
    local before = #T.written()
    local again = images.acquire("/tmp/thumb-5.png", 4, 2)
    H.ok(#T.written() > before, "sent again")
    H.ok(again.id ~= nil)

    for k in pairs(on_screen) do
      on_screen[k] = nil
    end
    images.max_small = old_max
  end)
end)
