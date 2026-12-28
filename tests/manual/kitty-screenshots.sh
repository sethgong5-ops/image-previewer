#!/bin/sh
# Opens every view in a real kitty window on a virtual display and saves
# screenshots, so a human (or a model) can look at what the terminal drew.
#
#   tests/manual/kitty-screenshots.sh [output-dir]     default: ./shots
#   IMG_TMUX=1 IMG_TRANSFER=direct tests/manual/kitty-screenshots.sh
#
# Needs: kitty, Xvfb, ImageMagick (import), python3, nvim; tmux for IMG_TMUX=1.
set -eu

root=$(cd "$(dirname "$0")/../.." && pwd)
out=${1:-$PWD/shots}
work=$(mktemp -d)
port=18765
display=:97
sock=unix:$work/kitty.sock
mkdir -p "$out"

cp -r "$root/tests/fixtures/project" "$work/proj"
grep -rl PORT "$work/proj" | xargs sed -i "s/PORT/$port/g"
cat > "$work/proj/.nvim.lua" <<LUA
require("image_preview").add_resolver({
  name = "getImg",
  pattern = [[getImg%(%s*["']([%w%-]+)["']%s*%)]],
  resolve = function() return "http://127.0.0.1:$port/coupon.png" end,
})
LUA
cp -r "$root/tests/fixtures/uuid-project" "$work/uuidproj"
cat > "$work/uuidproj/.nvim.lua" <<LUA
require("image_preview").setup({
  uuid = {
    urls = {
      "http://127.0.0.1:$port/cdn-a/{id}.png",
      "http://127.0.0.1:$port/cdn-b/{id}.png",
    },
  },
})
LUA
# a project whose .tsx files use image constants defined in other files
cp -r "$root/tests/fixtures/usage-project" "$work/usageproj"
grep -rl PORT "$work/usageproj" | xargs sed -i "s/PORT/$port/g"
cp "$work/uuidproj/.nvim.lua" "$work/usageproj/.nvim.lua"
# animated images: GIF, WebP and APNG
cp -r "$root/tests/fixtures/anim-project" "$work/animproj"
grep -rl PORT "$work/animproj" | xargs sed -i "s/PORT/$port/g"
# images kept in the project itself, written as paths relative to the file
mkdir -p "$work/localproj/src/assets"
cp "$root/tests/fixtures/images/coupon.png" "$work/localproj/src/assets/logo.png"
cat > "$work/localproj/src/App.tsx" <<'TSX'
import logo from "./assets/logo.png";
import "./styles.css";

export function App() {
  return <Header logo={logo} />;
}
TSX
cat > "$work/localproj/.nvim.lua" <<'LUA'
require("image_preview").add_resolver({
  name = "relative",
  pattern = [=[["'](%.%.?/[^"']+%.%a+)["']]=],
  resolve = function(rel, ctx)
    local images = { png = true, jpg = true, jpeg = true, gif = true, webp = true, svg = true }
    if not ctx.file or not images[rel:match("%.(%a+)$"):lower()] then
      return nil
    end
    return vim.fn.simplify(vim.fs.dirname(ctx.file) .. "/" .. rel)
  end,
})
LUA
# a resolver that gives several images for one place, at a size of its own:
# screenshots of a component's variants
mkdir -p "$work/compproj/src/__previews__/Button" "$work/compproj/src/__previews__/Card"
cp "$root/tests/fixtures/images/coupon.png" "$work/compproj/src/__previews__/Button/default.png"
cp "$root/tests/fixtures/images/hero.png" "$work/compproj/src/__previews__/Button/disabled.png"
cp "$root/tests/fixtures/images/wide.png" "$work/compproj/src/__previews__/Card/default.png"
cat > "$work/compproj/src/Button.tsx" <<TSX
/** @preview Button */
export function Button(props: Props) {
  return <button disabled={props.disabled}>{props.label}</button>;
}

/** @preview Card */
export function Card(props: Props) {
  return <section className="card">{props.children}</section>;
}

const avatar = "http://127.0.0.1:$port/avatar.jpg"; // @preview Card
TSX
cat > "$work/compproj/.nvim.lua" <<'LUA'
require("image_preview").add_resolver({
  name = "preview",
  pattern = "@preview%s+(%w+)",
  resolve = function(name, ctx)
    local dir = vim.fs.dirname(ctx.file) .. "/__previews__/" .. name
    if name == "Card" then
      return { dir .. "/default.png", rows = 5, max_cols = 60 }
    end
    return { images = { dir .. "/default.png", dir .. "/disabled.png" }, rows = 8, max_cols = 40 }
  end,
})
LUA
cat > "$work/init.lua" <<LUA
vim.opt.runtimepath:prepend("$root")
vim.o.termguicolors = true
vim.o.number = true
vim.o.swapfile = false
require("image_preview").setup({ cache_dir = "$work/cache", transfer = vim.env.IMG_TRANSFER or "auto" })
LUA
cat > "$work/tmux.conf" <<CONF
set -g allow-passthrough on
set -g default-terminal "tmux-256color"
set -as terminal-features ",xterm-kitty:RGB"
set -g status off
CONF

(cd "$root/tests/fixtures/images" && exec python3 -m http.server "$port" --bind 127.0.0.1 >/dev/null 2>&1) &
server=$!
Xvfb "$display" -screen 0 1040x720x24 >/dev/null 2>&1 &
xvfb=$!
trap 'kill $server $xvfb ${kitty:-} 2>/dev/null || true; tmux -L imgshots kill-server 2>/dev/null || true; rm -rf "$work"' EXIT
sleep 1

nvim_cmd="nvim -u $work/init.lua src/constants.ts"
if [ -n "${IMG_TMUX:-}" ]; then
  nvim_cmd="tmux -L imgshots -f $work/tmux.conf new-session \"$nvim_cmd\""
fi
DISPLAY=$display LIBGL_ALWAYS_SOFTWARE=1 kitty --config NONE \
  -o font_size=12 -o remember_window_size=no -o initial_window_width=1040 -o initial_window_height=720 \
  -o confirm_os_window_close=0 -o allow_remote_control=yes --listen-on "$sock" \
  --directory "$work/proj" sh -c "$nvim_cmd" >/dev/null 2>&1 &
kitty=$!
sleep 6

keys() { DISPLAY=$display kitty @ --to "$sock" send-text "$1"; sleep "${2:-3}"; }
shot() { DISPLAY=$display import -window root "$out/$1.png"; echo "saved $out/$1.png"; }

keys ':source .nvim.lua\r:ImgInline on\r' 4; keys ':echo ""\r' 1; shot inline
keys '7\x05' 2;                                                 shot inline-scrolled
# one switch for all buffers: the next file has thumbnails without asking again
keys ':edit src/components/Banner.tsx\r' 3; keys ':echo ""\r' 1; shot inline-next
keys ':edit src/constants.ts\r' 2
keys ':ImgInline off\r' 2; keys ':echo ""\r' 1;                  shot inline-off
# the tree opens on the file it is called from, on the image of the cursor's line
keys ':5\r:ImgTree src\r' 4; keys ':echo ""\r' 1;               shot tree
keys 'k' 2;                                                     shot tree-grid
keys '\tE' 3;                                                   shot tree-thumbs
keys 'q' 1
# from a file without images: the tree goes to the directory the file is in
keys ':edit src/components/Button.tsx\r:ImgTree src\r' 4; keys ':echo ""\r' 1; shot tree-dir
keys 'q' 1
# a project that refers to images by uuid, with two CDNs configured in its .nvim.lua
keys ":cd $work/uuidproj\r:source .nvim.lua\r:edit src/icons.ts\r:ImgInline on\r" 5; keys ':echo ""\r' 1; shot uuid-inline
keys ':ImgTree .\r' 4; keys 'E' 3;                              shot uuid-tree
keys 'q' 1
keys ":cd $work/usageproj\r:source .nvim.lua\r:edit src/Banner.tsx\r:ImgInline on\r" 5; keys ':echo ""\r' 1; shot refs-inline
keys ":edit src/Gallery.tsx\r:ImgInline on\r" 4; keys '8\x05' 2; keys ':echo ""\r' 1;                          shot refs-groups
keys ':12\r:ImgGroup\r' 4; keys ':echo ""\r' 1;                                                           shot refs-group
keys 'q' 1
keys ':edit src/Banner.tsx\r:11\r:ImgTree .\r' 5; keys ':echo ""\r' 1;                                   shot refs-tree
keys 'gg/constants.ts\r' 1; keys '\r' 2; keys '\t' 3; keys ':echo ""\r' 1;                                shot refs-tree-thumbs
keys 'q' 1
# from a file outside the current directory, with no directory given: its project
keys ":cd $work/uuidproj\r:ImgTree\r" 5; keys ':echo ""\r' 1; shot tree-outside
keys 'q' 1
# A local image through a resolver. Then the file is replaced by another
# picture: coming back to Neovim (FocusGained) must show the new one.
keys ":cd $work/localproj\r:source .nvim.lua\r:edit src/App.tsx\r:ImgInline on\r" 5; keys ':echo ""\r' 1; shot local
cp "$root/tests/fixtures/images/hero.png" "$work/localproj/src/assets/logo.png"
keys ':doautocmd FocusGained\r' 4; keys ':echo ""\r' 1; shot local-changed
keys ':ImgTree .\r' 4; keys ':echo ""\r' 1; shot local-tree
keys 'q' 1
# Several images from one match, larger than usual; then the same file in the tree.
keys ":cd $work/compproj\r:source .nvim.lua\r:edit src/Button.tsx\r:ImgInline on\r" 5; keys ':echo ""\r' 1; shot comp
keys ':ImgTree .\r' 4; keys ':echo ""\r' 1; shot comp-tree
keys 'k' 2; shot comp-tree-grid
keys 'q' 1
# Animations. Two screenshots a moment apart: every animated image on screen
# must differ between them, wherever the cursor is; with animation turned
# off nothing may differ.
moved() { echo "$1: $(compare -metric AE "$out/$1-1.png" "$out/$1-2.png" null: 2>&1) pixels changed between the two screenshots"; }
keys ":cd $work/animproj\r:edit src/anims.ts\r:ImgInline on\r" 6; keys ':echo ""\r' 1; shot anim-inline-1; sleep 0.3; shot anim-inline-2; moved anim-inline
keys ':lua require("image_preview").setup({ animation = { enabled = false } })\r:ImgInline refresh\r' 3; keys ':echo ""\r' 1; shot anim-off-1; sleep 0.5; shot anim-off-2; moved anim-off
keys ':lua require("image_preview").setup({ animation = { enabled = true } })\r:ImgInline refresh\r' 3
keys ':ImgTree .\r' 4; keys 'E' 2; keys '/sticker\r' 3; keys ':echo ""\r' 1; shot anim-tree-1; sleep 0.3; shot anim-tree-2; moved anim-tree
keys '/still\r' 3; keys ':echo ""\r' 1; shot anim-tree-still-1; sleep 0.5; shot anim-tree-still-2; moved anim-tree-still
keys '/anims.ts\r' 4; keys ':echo ""\r' 1; shot anim-grid-1; sleep 0.3; shot anim-grid-2; moved anim-grid
keys '\t' 4; keys ':echo ""\r' 1; shot anim-rows-1; sleep 0.3; shot anim-rows-2; moved anim-rows
keys 'q' 1
keys ':qa!\r' 1
