#!/usr/bin/env python3
"""Writes animated PNGs that use every way a frame can be placed: part of the
picture or all of it, drawn over or replacing, and each of the three things
that can happen to a frame's area afterwards. Beside each file it writes what
every frame must look like in full (NAME.ref/0000.png ...), worked out from
the APNG rules, for checking the plugin's APNG reading (see compare.sh).

    make_apng.py OUTDIR
"""
import os, random, struct, sys, zlib


def chunk(typ, data):
    return struct.pack(">I", len(data)) + typ + data + struct.pack(">I", zlib.crc32(typ + data) & 0xFFFFFFFF)


def pixels(w, h, fn):
    raw = bytearray()
    for y in range(h):
        raw.append(0)
        for x in range(w):
            raw.extend(fn(x, y))
    return zlib.compress(bytes(raw), 9)


def png(path, width, height, canvas):
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        for x in range(width):
            raw.extend(canvas[y * width + x])
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + chunk(b"IEND", b""))


def over(src, dst):
    sa, da = src[3] / 255.0, dst[3] / 255.0
    a = sa + da * (1 - sa)
    if a == 0:
        return (0, 0, 0, 0)
    return tuple(int(round((src[i] * sa + dst[i] * da * (1 - sa)) / a)) for i in range(3)) + (int(round(a * 255)),)


def reference(outdir, width, height, frames):
    """What each frame looks like in full, worked out from the APNG rules."""
    os.makedirs(outdir, exist_ok=True)
    canvas = [(0, 0, 0, 0)] * (width * height)
    for i, (w, h, x, y, num, den, dispose, blend, fn) in enumerate(frames):
        before = list(canvas)
        for yy in range(h):
            for xx in range(w):
                k = (y + yy) * width + x + xx
                px = tuple(fn(xx, yy))
                canvas[k] = px if blend == 0 else over(px, canvas[k])
        png(os.path.join(outdir, "%04d.png" % i), width, height, canvas)
        if dispose == 1 or (dispose == 2 and i == 0):
            for yy in range(h):
                for xx in range(w):
                    canvas[(y + yy) * width + x + xx] = (0, 0, 0, 0)
        elif dispose == 2:
            canvas = before


def apng(path, width, height, frames, plays=1, hidden_still=False):
    """frames: (w, h, x, y, delay_num, delay_den, dispose, blend, pixel function)"""
    reference(path[:-4] + ".ref", width, height, frames)
    out = [b"\x89PNG\r\n\x1a\n", chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))]
    out.append(chunk(b"acTL", struct.pack(">II", len(frames), plays)))
    seq = 0
    if hidden_still:
        # a picture for viewers that do not animate; not one of the frames
        out.append(chunk(b"IDAT", pixels(width, height, lambda x, y: (255, 0, 255, 255))))
    for i, (w, h, x, y, num, den, dispose, blend, fn) in enumerate(frames):
        out.append(chunk(b"fcTL", struct.pack(">IIIIIHHBB", seq, w, h, x, y, num, den, dispose, blend)))
        seq += 1
        data = pixels(w, h, fn)
        if i == 0 and not hidden_still:
            # split in two, as encoders do with large frames
            out.append(chunk(b"IDAT", data[: len(data) // 2]))
            out.append(chunk(b"IDAT", data[len(data) // 2 :]))
        else:
            out.append(chunk(b"fdAT", struct.pack(">I", seq) + data))
            seq += 1
    out.append(chunk(b"IEND", b""))
    with open(path, "wb") as f:
        f.write(b"".join(out))


def solid(r, g, b, a=255):
    return lambda x, y: (r, g, b, a)


def ring(r, g, b, w, h):
    # opaque border, see-through middle
    return lambda x, y: (r, g, b, 255) if x < 3 or y < 3 or x >= w - 3 or y >= h - 3 else (0, 0, 0, 0)


def half(r, g, b):
    return lambda x, y: (r, g, b, 128 if (x // 4 + y // 4) % 2 else 255)


def main(outdir):
    os.makedirs(outdir, exist_ok=True)
    W, H = 64, 40
    bg = lambda x, y: (30 + x * 3, 40 + y * 4, 90, 255)
    # every combination of dispose (0, 1, 2) and blend (0, 1), on part of the picture
    frames = [(W, H, 0, 0, 1, 10, 0, 0, bg)]
    i = 0
    for dispose in (0, 1, 2):
        for blend in (0, 1):
            x, y = 4 + i * 5, 2 + i * 3
            frames.append((20, 16, x, y, 1, 10, dispose, blend, ring(250, 40 * i, 60, 20, 16)))
            frames.append((16, 12, x + 10, y + 6, 1, 10, 0, 1, half(40, 250, 40 * i)))
            i += 1
    apng(os.path.join(outdir, "ops.png"), W, H, frames)

    # the first frame clears itself; delays of every kind; plays "once"
    frames = [
        (W, H, 0, 0, 1, 2, 1, 0, half(200, 60, 60)),
        (30, 20, 10, 10, 0, 0, 2, 1, solid(60, 200, 60, 180)),
        (30, 20, 30, 15, 3, 0, 0, 0, ring(60, 60, 220, 30, 20)),
        (W, H, 0, 0, 250, 1000, 1, 1, ring(250, 250, 0, W, H)),
        (8, 8, 50, 30, 1, 25, 0, 0, solid(0, 0, 0, 0)),
    ]
    apng(os.path.join(outdir, "first.png"), W, H, frames, plays=1)

    # a still picture that is not part of the animation
    frames = [
        (W, H, 0, 0, 1, 5, 0, 0, solid(20, 20, 20)),
        (24, 24, 20, 8, 1, 5, 0, 1, half(255, 160, 0)),
        (24, 24, 30, 12, 1, 5, 2, 0, ring(0, 200, 255, 24, 24)),
    ]
    apng(os.path.join(outdir, "hidden.png"), W, H, frames, plays=3, hidden_still=True)

    # tests/fixtures/images/spin-apng.png: a square moving over a background
    # that stays; each later frame holds only the strip that changes
    W2, H2 = 96, 48
    sq = lambda left: (lambda x, y: (255, 204, 0, 255) if left <= x <= left + 20 and 12 <= y <= 36 else (32, 48, 80, 255))
    frames = [(W2, H2, 0, 0, 20, 100, 0, 0, sq(4))]
    for i, delay in ((1, 40), (2, 20), (3, 60)):
        left = 4 + (i - 1) * 22  # from the square's old place to its new one
        frames.append((43, 25, left, 12, delay, 100, 0, 0, (lambda l: lambda x, y: sq(22)(x, y + 12))(left)))
    apng(os.path.join(outdir, "spin.png"), W2, H2, frames, plays=2)

    # many frames at random
    rnd = random.Random(7)
    frames = [(W, H, 0, 0, 1, 20, 0, 0, bg)]
    for _ in range(40):
        w, h = rnd.randint(4, W), rnd.randint(4, H)
        x, y = rnd.randint(0, W - w), rnd.randint(0, H - h)
        kind = rnd.choice([solid(rnd.randint(0, 255), rnd.randint(0, 255), rnd.randint(0, 255), rnd.choice([0, 90, 255])),
                           ring(rnd.randint(0, 255), 80, 200, w, h), half(rnd.randint(0, 255), 200, 80)])
        frames.append((w, h, x, y, rnd.randint(0, 30), rnd.choice([0, 10, 100, 1000]), rnd.randint(0, 2), rnd.randint(0, 1), kind))
    apng(os.path.join(outdir, "random.png"), W, H, frames)


if __name__ == "__main__":
    main(sys.argv[1])
