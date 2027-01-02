"""The look "Lush Green": dark leaves, clear flowers, calm edges.

Measured from one photo that Devansh likes: the same picture as normal photo, as log and as finished edit.
Everything happens in OKLab. Hues are in 12 steps of 30 degrees, from pink-red over orange, yellow (90) and green (150) to blue (270).
`python3 tools/green_look.py` puts it at the end of App/Resources/looks.bin. Run it after make_luts.py.
"""
import json, os
import numpy as np
import make_luts as ml

CURVE = np.array([0.055, 0.1292, 0.2034, 0.2874, 0.3837, 0.4737, 0.5763, 0.68, 0.95])            # new lightness for lightness 0, 1/8 ... 1
TURN = np.radians([2.0047, 2.1682, 3.2054, -7.6251, 11.8321, 8.9747, 1.363, 0.8236, 0.5152, 0.3706, 0.4062, 0.4853])           # change of hue, degrees
SATURATION = np.array([0.5, 0.5, 0.5, 0.454, -0.0667, -0.1, 0.3685, 0.3763, 0.3817, 0.3868, 0.3932, 0.5])       # logarithm of the factor, by hue
LIGHT = np.array([0.04, 0.02, -0.02, 0.0456, -0.0245, -0.07, -0.0142, -0.005, 0.0014, 0.0038, 0.0097, 0.03])            # more or less lightness, by hue
SATURATION_BY_LIGHT = np.array([-0.1522, -0.45, -0.45, -0.45, -0.45, -0.4403, -0.3681, -0.3073, -0.2734])
TINT = np.array([0.004, -0.004, 0.004, 0.004])

M1 = np.array([[.4122214708, .5363325363, .0514459929], [.2119034982, .6806995451, .1073969566], [.0883024619, .2817188376, .6299787005]])
M2 = np.array([[.2104542553, .7936177850, -.0040720468], [1.9779984951, -2.4285922050, .4505937099], [.0259040371, .7827717662, -.8086757660]])

def to_light(v): return np.where(v <= .04045, v / 12.92, ((np.maximum(v, 0) + .055) / 1.055) ** 2.4)

def to_shown(x):
    x = np.clip(x, 0, 1)
    return np.where(x <= .0031308, 12.92 * x, 1.055 * np.maximum(x, 1e-9) ** (1 / 2.4) - .055)

def by_hue(h, values):
    x = (h / (2 * np.pi) * 12) % 12
    i, f = x.astype(int) % 12, x - np.floor(x)
    f = f * f * (3 - 2 * f)
    return values[i] * (1 - f) + values[(i + 1) % 12] * f

def look(normal):
    """A normal picture (sRGB, 0...1) in, the finished one out."""
    o = np.cbrt(np.maximum(to_light(normal) @ M1.T, 0)) @ M2.T
    L, c, h = o[..., 0], np.hypot(o[..., 1], o[..., 2]), np.arctan2(o[..., 2], o[..., 1]) % (2 * np.pi)
    steps, w = np.linspace(0, 1, 9), c / (c + .03)
    light = np.interp(L, steps, CURVE) + w * by_hue(h, LIGHT) * 4 * L * (1 - L)
    c = c * np.exp(w * by_hue(h, SATURATION) + np.interp(L, steps, SATURATION_BY_LIGHT))
    h = h + w * by_hue(h, TURN)
    o = np.stack([light, c * np.cos(h) + TINT[0] + TINT[2] * (L - .5), c * np.sin(h) + TINT[1] + TINT[3] * (L - .5)], -1)
    return to_shown((o @ np.linalg.inv(M2).T) ** 3 @ np.linalg.inv(M1).T)

def normal_from_log(log):
    """Undoes normalToLog of the app."""
    a, b = 3.2179972, .3488713
    x = np.maximum(ml.log_decode(log) @ ml.M2020_709.T, 0) ** (1 / 1.1363636)
    return np.clip(x * (a + b) / (a * (b + x)), 0, 1)

if __name__ == "__main__":
    data, index = os.path.join(ml.RES, "looks.bin"), os.path.join(ml.RES, "looks.json")
    blob, info = bytearray(open(data, "rb").read()), json.load(open(index))
    old = next((l for l in info["looks"] if l["id"] == "akaar.lush-green"), None)
    at = old["offset"] if old else len(blob)
    new = ml.pack(look(normal_from_log(ml.grid())))
    blob[at:at + len(new)] = new
    if not old: info["looks"].append(dict(id="akaar.lush-green", name="Lush Green", category="Akaar", offset=at))
    open(data, "wb").write(blob)
    json.dump(info, open(index, "w"), indent=0)
    print("Lush Green at", at)
