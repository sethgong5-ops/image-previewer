#!/bin/sh
# A screen full of animated images, and fast scrolling through 120 of them,
# in a real kitty window on a virtual display. Prints what it cost: the
# longest time Neovim could not react, how much was written to the terminal,
# how many animations the terminal held.
#
#   tests/manual/animation/bench.sh              the terminal reads the files
#   IMG_TRANSFER=direct tests/manual/animation/bench.sh    their bytes are sent
#   IMG_TMUX=1 ...                               inside tmux
#
# Needs: kitty, Xvfb, python3, nvim, ImageMagick, and ffmpeg to make the
# sample animations (60 frames of 480x270 each, as GIF, WebP and APNG).
set -eu

root=$(cd "$(dirname "$0")/../../.." && pwd)
work=$(mktemp -d)
port=18766
display=:98
sock=unix:$work/kitty.sock
transfer=${IMG_TRANSFER:-file}
count=${COUNT:-120}

mkdir -p "$work/www" "$work/proj"
ffmpeg -v error -y -f lavfi -i testsrc2=size=480x270:rate=20 -t 3 "$work/a.gif"
ffmpeg -v error -y -f lavfi -i testsrc2=size=480x270:rate=20 -t 3 -loop 0 "$work/a.webp"
ffmpeg -v error -y -f lavfi -i testsrc2=size=480x270:rate=20 -t 3 -plays 0 -f apng "$work/a.png"
: > "$work/proj/anims.ts"
i=1
while [ "$i" -le "$count" ]; do
  case $((i % 3)) in 0) ext=gif ;; 1) ext=webp ;; *) ext=png ;; esac
  # the same pictures under different names: to the plugin they are different images
  ln "$work/a.$ext" "$work/www/anim$i.$ext"
  echo "export const anim$i = \"http://127.0.0.1:$port/anim$i.$ext\";" >> "$work/proj/anims.ts"
  i=$((i + 1))
done

cat > "$work/init.lua" <<LUA
vim.opt.runtimepath:prepend("$root")
vim.o.termguicolors = true
vim.o.swapfile = false
require("image_preview").setup({ cache_dir = "$work/cache", transfer = "$transfer" })
local uv = vim.uv or vim.loop
local term = require("image_preview.term")
local player = require("image_preview.player")
local fetch = require("image_preview.fetch")
-- count what goes to the terminal, without changing how it is written
local real = term.write
local bytes, writes = 0, 0
term.write = function(data)
  bytes, writes = bytes + #data, writes + 1
  return real(data)
end
-- the longest gap between two turns of the main loop
local worst, last = 0, uv.hrtime()
local timer = uv.new_timer()
timer:start(0, 1, function()
  local now = uv.hrtime()
  worst = math.max(worst, (now - last) / 1e6)
  last = now
end)
local most = 0
local watch = uv.new_timer()
watch:start(0, 50, vim.schedule_wrap(function()
  most = math.max(most, player.stats().playing)
end))
local t0 = uv.hrtime()
function _G.Mark(name)
  local s = player.stats()
  local line = ("%-34s %6.1f s  playing %3d (most at once %3d, %5.1f MB of pixels)  written %6.2f MB in %5d writes  longest stall %4.0f ms  animations taken apart %3d")
    :format(name, (uv.hrtime() - t0) / 1e9, s.playing, most, s.bytes / 1048576, bytes / 1048576, writes, worst, fetch._stats.animations)
  local f = io.open("$work/result.txt", "a")
  f:write(line, "\n")
  f:close()
  bytes, writes, worst, last = 0, 0, 0, uv.hrtime()
end
LUA
cat > "$work/tmux.conf" <<CONF
set -g allow-passthrough on
set -g default-terminal "tmux-256color"
set -as terminal-features ",xterm-kitty:RGB"
set -g status off
# Ctrl-B pages up in Neovim here, so it cannot be the prefix of tmux
set -g prefix C-q
unbind C-b
CONF

(cd "$work/www" && exec python3 -m http.server "$port" --bind 127.0.0.1 >/dev/null 2>&1) &
server=$!
Xvfb "$display" -screen 0 1040x1000x24 >/dev/null 2>&1 &
xvfb=$!
trap 'kill $server $xvfb ${kitty:-} 2>/dev/null || true; tmux -L imgbench kill-server 2>/dev/null || true; rm -rf "$work"' EXIT
sleep 1

nvim_cmd="nvim -u $work/init.lua anims.ts"
if [ -n "${IMG_TMUX:-}" ]; then
  nvim_cmd="tmux -L imgbench -f $work/tmux.conf new-session \"$nvim_cmd\""
fi
DISPLAY=$display LIBGL_ALWAYS_SOFTWARE=1 kitty --config NONE \
  -o font_size=12 -o remember_window_size=no -o initial_window_width=1040 -o initial_window_height=1000 \
  -o confirm_os_window_close=0 -o allow_remote_control=yes --listen-on "$sock" \
  --directory "$work/proj" sh -c "$nvim_cmd" >/dev/null 2>&1 &
kitty=$!
sleep 5

keys() { DISPLAY=$display kitty @ --to "$sock" send-text "$1"; sleep "${2:-1}"; }

keys ':ImgInline\r' 12
keys ':lua Mark("first screen, frames made")\r' 1
# page down ten times, five pages a second, then let it settle
n=0; while [ $n -lt 10 ]; do keys '\x06' 0.2; n=$((n + 1)); done
keys ':lua Mark("while paging down fast")\r' 1
sleep 12
keys ':lua Mark("settled at the end")\r' 1
# and back up the same way: the frames are on disk now
n=0; while [ $n -lt 10 ]; do keys '\x02' 0.2; n=$((n + 1)); done
keys ':lua Mark("while paging back up fast")\r' 1
sleep 6
keys ':lua Mark("settled at the top again")\r' 1
# line by line for a while, as when reading
n=0; while [ $n -lt 40 ]; do keys '\x05' 0.1; n=$((n + 1)); done
sleep 4
keys ':lua Mark("after 40 lines, one at a time")\r' 1
if [ -n "${SHOTS:-}" ]; then
  DISPLAY=$display import -window root "$SHOTS/bench-1.png"; sleep 0.3
  DISPLAY=$display import -window root "$SHOTS/bench-2.png"
  echo "pixels changed between two screenshots: $(compare -metric AE "$SHOTS/bench-1.png" "$SHOTS/bench-2.png" null: 2>&1)"
fi
keys ':qa!\r' 1
echo "transfer: $transfer${IMG_TMUX:+, in tmux}; $count animated images of 60 frames, 480x270"
cat "$work/result.txt"
