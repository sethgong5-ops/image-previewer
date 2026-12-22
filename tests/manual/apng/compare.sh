#!/bin/sh
# Checks the plugin's reading of animated PNGs: make_apng.py writes test
# files together with what every frame must look like (worked out from the
# APNG rules), the plugin makes its frames, and the two are compared.
#
#   tests/manual/apng/compare.sh        needs python3, nvim, ImageMagick
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
python3 "$here/make_apng.py" "$work/in"
cat > "$work/frames.lua" <<LUA
vim.opt.runtimepath:prepend("$root")
require("image_preview.config").setup({ cache_dir = "$work/cache", animation = { max_frames = 1000 } })
local fetch = require("image_preview.fetch")
for _, name in ipairs({ "ops", "first", "hidden", "spin", "random" }) do
  local done
  fetch.get("$work/in/" .. name .. ".png", 4000, 4000, function(err, image)
    assert(not err, err)
    fetch.frames(image, 4000, 4000, function(err2, fr)
      assert(not err2, err2)
      local f = assert(io.open("$work/" .. name .. ".list", "w"))
      f:write(table.concat(fr.paths, "\n"), "\n")
      f:close()
      done = true
    end)
  end)
  assert(vim.wait(60000, function() return done end, 20), name .. ": no frames")
end
LUA
nvim --headless -u NONE -l "$work/frames.lua"
bad=0
for name in ops first hidden spin random; do
  i=0
  while read -r frame; do
    ref=$(printf '%s/in/%s.ref/%04d.png' "$work" "$name" "$i")
    d=$(compare -metric AE -fuzz 2% "$ref" "$frame" null: 2>&1 || true)
    if [ "$d" != 0 ]; then
      echo "$name frame $i: $d pixels differ"
      bad=$((bad + 1))
    fi
    i=$((i + 1))
  done < "$work/$name.list"
  echo "$name: $i frames compared"
done
[ "$bad" = 0 ] && echo "all frames match" || { echo "$bad frames differ"; exit 1; }
