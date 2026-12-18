"""Rough software render of InkMesher output, to eyeball the 3D ink outside Studio.
Not what Roblox will draw exactly: a simple Blinn-Phong with a sky-colored
reflection term, from two camera angles side by side, so you can see the
highlights move with the view.
Usage: INK_MESH_DUMP=1 tests/run.sh path/to/luau | python3 tests/preview_mesh.py out.png
Needs numpy and Pillow.
"""
import sys, json
import numpy as np
from PIL import Image

line = next(l for l in sys.stdin.read().splitlines() if l.startswith("MESHDUMP "))
data = json.loads(line[len("MESHDUMP "):])
SU, SV = data["size"]
COLORS = {1: (236, 38, 143), 2: (0, 196, 170)}
FLOOR = np.array([163, 162, 165]) / 255
W, H = 640, 420
LIGHT = np.array([-0.25, 0.55, 0.8]); LIGHT /= np.linalg.norm(LIGHT)
SKY = np.array([0.62, 0.78, 1.0])

def look_at(eye, target):
    f = target - eye; f /= np.linalg.norm(f)
    r = np.cross(f, [0, 1, 0]); r /= np.linalg.norm(r)
    u = np.cross(r, f)
    return eye, r, u, f

def render(eye):
    eye, r, u, f = look_at(np.array(eye, float), np.array([SU / 2, 0, SV / 2 + 1]))
    focal = 1.25 * W
    img = np.zeros((H, W, 3)); depth = np.full((H, W), np.inf)

    def project(p):
        d = p - eye
        z = d @ f
        return np.stack([W / 2 + focal * (d @ r) / z, H / 2 - focal * (d @ u) / z, z], -1)

    def shade(n, base, gloss):
        view = eye - pos_world
        return n

    # floor: two big triangles at y = 0, slightly below ink
    tris = []
    fl = np.array([[0, -0.001, 0], [SU, -0.001, 0], [SU, -0.001, SV], [0, -0.001, SV]], float)
    tris.append((fl[[0, 1, 2]], np.tile([0, 1, 0], (3, 1)).astype(float), FLOOR, 0.0))
    tris.append((fl[[0, 2, 3]], np.tile([0, 1, 0], (3, 1)).astype(float), FLOOR, 0.0))
    for m in data["meshes"]:
        P = np.array(m["p"], float).reshape(-1, 3) + [0, 0.02, 0]
        N = np.array(m["n"], float).reshape(-1, 3)
        T = np.array(m["t"], int).reshape(-1, 3) - 1
        col = np.array(COLORS[m["team"]]) / 255
        for t in T:
            tris.append((P[t], N[t], col, 1.0))

    for P, N, col, gloss in tris:
        s = project(P)
        x0, x1 = int(max(0, np.floor(s[:, 0].min()))), int(min(W - 1, np.ceil(s[:, 0].max())))
        y0, y1 = int(max(0, np.floor(s[:, 1].min()))), int(min(H - 1, np.ceil(s[:, 1].max())))
        if x1 < x0 or y1 < y0:
            continue
        xs, ys = np.meshgrid(np.arange(x0, x1 + 1) + 0.5, np.arange(y0, y1 + 1) + 0.5)
        (ax, ay, az), (bx, by, bz), (cx, cy, cz) = s
        den = (by - cy) * (ax - cx) + (cx - bx) * (ay - cy)
        if abs(den) < 1e-12:
            continue
        w0 = ((by - cy) * (xs - cx) + (cx - bx) * (ys - cy)) / den
        w1 = ((cy - ay) * (xs - cx) + (ax - cx) * (ys - cy)) / den
        w2 = 1 - w0 - w1
        inside = (w0 >= 0) & (w1 >= 0) & (w2 >= 0)
        if not inside.any():
            continue
        # perspective-correct interpolation
        iz = w0 / az + w1 / bz + w2 / cz
        z = 1 / iz
        sub = depth[y0:y1 + 1, x0:x1 + 1]
        m = inside & (z < sub)
        if not m.any():
            continue
        b0, b1, b2 = (w0 / az) * z, (w1 / bz) * z, (w2 / cz) * z
        pos = b0[..., None] * P[0] + b1[..., None] * P[1] + b2[..., None] * P[2]
        n = b0[..., None] * N[0] + b1[..., None] * N[1] + b2[..., None] * N[2]
        n /= np.linalg.norm(n, axis=-1, keepdims=True)
        v = eye - pos; v /= np.linalg.norm(v, axis=-1, keepdims=True)
        ndl = np.clip(n @ LIGHT, 0, 1)[..., None]
        hv = v + LIGHT; hv /= np.linalg.norm(hv, axis=-1, keepdims=True)
        spec = np.clip((n * hv).sum(-1), 0, 1)[..., None] ** 60 * 1.1 * gloss
        fres = (0.04 + 0.96 * (1 - np.clip((n * v).sum(-1), 0, 1)) ** 5)[..., None] * gloss
        c = col * (0.45 + 0.6 * ndl)
        c = c * (1 - fres * 0.6) + SKY * fres * 0.6 + spec
        sub[m] = z[m]
        img[y0:y1 + 1, x0:x1 + 1][m] = np.clip(c, 0, 1)[m]
    return img

a = render([SU / 2 - 9, 9, -5])
b = render([SU / 2 + 9, 7, -4])
out = np.concatenate([a, np.ones((H, 8, 3)), b], 1)
Image.fromarray((out * 255).astype(np.uint8)).save(sys.argv[1])
print("wrote", sys.argv[1])
