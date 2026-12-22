#!/usr/bin/env python3
"""Which way of writing a large blob from Neovim to its terminal arrives whole?

Starts Neovim in a pseudo terminal that reads slowly, has Neovim write 300 KB
between two markers, and reports what came out the other end.

    python3 tests/manual/pty_write.py            # all methods
    python3 tests/manual/pty_write.py ttyname    # one of: stdout stderr uisend uvtty ttyname

On Neovim 0.9.5 only "ttyname" (a blocking descriptor of our own, which is what
lua/image_preview/term.lua falls back to) delivers everything in one unbroken
run. "uisend" is nvim_ui_send(), which newer Neovim has and term.lua prefers.
"""
import fcntl, os, pty, re, select, struct, sys, tempfile, termios, time

METHODS = {
    "stdout": 'local ok, err = io.stdout:write(D); io.stdout:flush(); R = tostring(ok) .. " " .. tostring(err)',
    "stderr": 'local ok, err = pcall(vim.api.nvim_chan_send, vim.v.stderr, D); R = tostring(ok) .. " " .. tostring(err)',
    "uisend": 'local ok, err = pcall(vim.api.nvim_ui_send, D); R = tostring(ok) .. " " .. tostring(err)',
    "uvtty": "T = T or (vim.uv or vim.loop).new_tty(1, false); R = tostring(T:write(D))",
    "ttyname": """
        local ffi = require("ffi"); pcall(ffi.cdef, "char *ttyname(int fd);")
        local uv = vim.uv or vim.loop
        local name
        for _, fd in ipairs({ 2, 1, 0 }) do
          local p = ffi.C.ttyname(fd)
          if p ~= nil then name = ffi.string(p); break end
        end
        local c = uv.constants
        local fd, err = uv.fs_open(name, c.O_WRONLY + c.O_NOCTTY, 0)
        local off, n = 0, #D
        while off < n do
          local w, e = uv.fs_write(fd, off == 0 and D or D:sub(off + 1), -1)
          if not w then err = e; break end
          off = off + w
        end
        R = tostring(name) .. " written=" .. off .. " err=" .. tostring(err)
    """,
}


def run(method):
    tmp = tempfile.mkdtemp()
    init, result = os.path.join(tmp, "init.lua"), os.path.join(tmp, "result.txt")
    with open(init, "w") as f:
        f.write(
            """
vim.o.swapfile = false
function Go()
  local D = "<<<" .. string.rep("0123456789", 30000) .. ">>>"
  local R
  %s
  vim.defer_fn(function() vim.fn.writefile({ R or "nil" }, %r); vim.cmd("qa!") end, 3000)
end
"""
            % (METHODS[method], result)
        )
    pid, fd = pty.fork()
    if pid == 0:
        os.environ["TERM"] = "xterm-256color"
        os.execvp("nvim", ["nvim", "-u", init])
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 1200, 800))
    buf = b""

    def pump(seconds, slow=False):
        nonlocal buf
        end = time.time() + seconds
        while time.time() < end:
            ready, _, _ = select.select([fd], [], [], 0.05)
            if ready:
                try:
                    data = os.read(fd, 1024 if slow else 65536)
                except OSError:
                    return
                buf += data
                if slow:
                    time.sleep(0.002)

    pump(1.5)
    os.write(fd, b":lua Go()\r")
    time.sleep(1.0)  # read nothing for a while, so the terminal's buffer fills up
    pump(6, slow=True)
    i, j = buf.find(b"<<<"), buf.find(b">>>")
    body = buf[i + 3 : j if j >= 0 else len(buf)] if i >= 0 else b""
    run_len = re.match(rb"[0-9]*", body).end()
    print(f"{method:8} end marker: {j >= 0!s:5}  first unbroken run: {run_len:6} of 300000  bytes between markers: {len(body)}")
    try:
        print("         lua said:", open(result).read().strip())
    except OSError:
        print("         (no result written)")


if __name__ == "__main__":
    for m in sys.argv[1:] or list(METHODS):
        run(m)
