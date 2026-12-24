"""Flicker and error of the AO images saved by compare/foliage_flicker.gd.

    python3 compare/foliage_flicker.py <out_dir>        (needs numpy, pillow, embreex)

Primary rays find the surface point behind every pixel, so points can be followed exactly.
  flicker  mean change of the AO of a surface point from one frame to the next, x 1000
  jumps    share of surface points that change by more than 0.1 between two frames
  error    RMS difference from ray-traced AO (frame 0, radius 0.85), x 1000
  mean     mean AO of frame 0 (ray traced: see the first line)
"inner" counts pixels whose 3x3 neighbourhood lies on one triangle, "all" every tracked pixel.
"""
import glob, json, os, sys
import numpy as np
from PIL import Image
from embreex import rtcore_scene
from embreex.mesh_construction import TriangleMesh

W, H, RADIUS, POWER_RAYS = 960, 540, 0.85, 128
d = sys.argv[1]
tris = np.fromfile(f"{d}/tris.bin", np.float32).reshape(-1, 3, 3)
scene = rtcore_scene.EmbreeScene()
TriangleMesh(scene, tris)
cams = [np.array(json.load(open(f))) for f in sorted(glob.glob(f"{d}/cam_*.json"))]


def primary(c):
    x, y = np.meshgrid((np.arange(W) + .5) / W * 2 - 1, 1 - (np.arange(H) + .5) / H * 2)
    v = np.stack([x / c[0], y / c[1], -np.ones_like(x)], -1).reshape(-1, 3)
    r = (v @ c[7:16].reshape(3, 3)).astype(np.float32)
    o = np.broadcast_to(c[4:7].astype(np.float32), r.shape).copy()
    h = scene.run(o, r, output=True)
    ok = h["primID"] >= 0
    return (o + r * h["tfar"][:, None]).reshape(H, W, 3), np.where(ok, h["primID"], -1).reshape(H, W), r


def inner(t):
    ok = t >= 0
    for dy in (-1, 0, 1):
        for dx in (-1, 0, 1):
            ok &= np.roll(t, (dy, dx), (0, 1)) == t
    ok[[0, -1]] = False; ok[:, [0, -1]] = False
    return ok


cache = f"{d}/trace_{len(cams)}.npz"
if os.path.exists(cache):
    z = np.load(cache); pos, tid, truth = z["pos"], z["tid"], z["truth"]
else:
    P = [primary(c) for c in cams]
    pos, tid = np.stack([p[0] for p in P]), np.stack([p[1] for p in P])
    truth = np.full((H, W), np.nan, np.float32)
    ys, xs = np.nonzero(tid[0] >= 0)
    keep = (ys % 3 == 1) & (xs % 3 == 1); ys, xs = ys[keep], xs[keep]
    t = tris[tid[0][ys, xs]]
    n = np.cross(t[:, 1] - t[:, 0], t[:, 2] - t[:, 0]); n /= np.linalg.norm(n, axis=1, keepdims=True)
    n *= -np.sign((n * P[0][2].reshape(H, W, 3)[ys, xs]).sum(1, keepdims=True))
    a = np.where(np.abs(n[:, :1]) > .9, [[0, 1., 0]], [[1., 0, 0]])
    u = np.cross(n, a); u /= np.linalg.norm(u, axis=1, keepdims=True); v = np.cross(n, u)
    rng, open_ = np.random.default_rng(1), np.zeros(len(n))
    o = (pos[0][ys, xs] + n * 1e-3).astype(np.float32)
    for i in range(POWER_RAYS):
        r = np.sqrt((i + rng.random(len(n))) / POWER_RAYS); p = rng.random(len(n)) * 2 * np.pi
        w = u * (r * np.cos(p))[:, None] + v * (r * np.sin(p))[:, None] + n * np.sqrt(1 - r * r)[:, None]
        open_ += scene.run(o, w.astype(np.float32), output=True)["tfar"] > RADIUS
    truth[ys, xs] = open_ / POWER_RAYS
    np.savez(cache, pos=pos, tid=tid, truth=truth)

pairs = []  # for frame f -> f + 1: source pixels, where they went, and which are inside a triangle
for f in range(len(cams) - 1):
    c = cams[f + 1]
    v = (pos[f] - c[4:7]) @ c[7:16].reshape(3, 3).T
    zz = np.maximum(-v[..., 2], 1e-6)
    x = (v[..., 0] / zz * c[0] * .5 + .5) * W - .5
    y = (.5 - v[..., 1] / zz * c[1] * .5) * H - .5
    x0, y0 = np.floor(x), np.floor(y)
    ok = (tid[f] >= 0) & (x0 >= 0) & (y0 >= 0) & (x0 < W - 1) & (y0 < H - 1)
    s = np.nonzero(ok); xi, yi = x0[s].astype(int), y0[s].astype(int)
    same = np.ones(len(xi), bool)
    for j in range(4):
        same &= tid[f + 1][yi + (j >> 1), xi + (j & 1)] == tid[f][s]
    s = (s[0][same], s[1][same]); xi, yi = xi[same], yi[same]
    inn = inner(tid[f])[s] & inner(tid[f + 1])[yi, xi]
    pairs.append((s, xi, yi, x[s] - xi, y[s] - yi, inn))

g = np.isfinite(truth)
print(f"ray traced mean {truth[g].mean():.3f}, tracked {sum(len(p[1]) for p in pairs) / len(pairs) / (tid[0] >= 0).sum():.0%} of surface pixels")
print(f"{'mode':<58}{'flicker inner':>14}{'all':>7}{'jumps':>8}{'error':>8}{'mean':>7}")
for m in sorted({f[:-7] for f in glob.glob(f"{d}/*_[0-9][0-9].png")}):
    im = np.stack([np.asarray(Image.open(f"{m}_{f:02d}.png"), np.float32) / 255 for f in range(len(cams))])
    if not os.path.basename(m).split("+")[0].endswith("disc"):  # drawn as a colour: undo the sRGB curve
        im = np.where(im <= .04045, im / 12.92, ((im + .055) / 1.055) ** 2.4)
    fl, fa, ju = [], [], []
    for f, (s, xi, yi, fx, fy, inn) in enumerate(pairs):
        b = im[f + 1]
        to = (b[yi, xi] * (1 - fx) + b[yi, xi + 1] * fx) * (1 - fy) + (b[yi + 1, xi] * (1 - fx) + b[yi + 1, xi + 1] * fx) * fy
        e = np.abs(to - im[f][s])
        fl.append(e[inn].mean()); fa.append(e.mean()); ju.append((e > .1).mean())
    print(f"{os.path.basename(m):<58}{np.mean(fl) * 1e3:14.1f}{np.mean(fa) * 1e3:7.1f}{np.mean(ju):8.2%}"
          f"{np.sqrt(((im[0] - truth)[g] ** 2).mean()) * 1e3:8.1f}{im[0][g].mean():7.3f}")
