"""Renders InkShader's preview scene to a PNG over the gray test floor.
Usage: INK_PREVIEW=1 tests/run.sh path/to/luau | python3 tests/preview.py out.png
"""
import sys, zlib, struct

lines = sys.stdin.read().splitlines()
i = next(n for n, l in enumerate(lines) if l.startswith("PREVIEW "))
w, h = map(int, lines[i].split()[1:3])
data = bytes.fromhex(lines[i + 1])
floor = (163, 162, 165)
scale = 2  # nearest-neighbor upscale so details are visible

rows = []
for y in range(h):
    row = bytearray()
    for x in range(w):
        r, g, b, a = data[(y * w + x) * 4:(y * w + x) * 4 + 4]
        t = a / 255
        px = bytes(round(c * t + f * (1 - t)) for c, f in zip((r, g, b), floor))
        row += px * scale
    rows += [bytes(row)] * scale

def chunk(tag, body):
    c = tag + body
    return struct.pack(">I", len(body)) + c + struct.pack(">I", zlib.crc32(c) & 0xffffffff)

raw = b"".join(b"\x00" + r for r in rows)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w * scale, h * scale, 8, 2, 0, 0, 0)) \
    + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
open(sys.argv[1], "wb").write(png)
print(f"wrote {sys.argv[1]} ({w * scale}x{h * scale})")
