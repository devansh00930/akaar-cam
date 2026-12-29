"""Builds the Akaar Cam LUT pack.

Input  : Akaar Log (Apple Log curve, BT.2020 primaries)
Output : Rec.709 display values

  python3 tools/make_luts.py                 -> App/Resources/looks.bin + looks.json
  python3 tools/make_luts.py --cube OUT_DIR  -> also writes .cube files for desktop editors
"""
import json, os, re, sys
import numpy as np

N = 33
HERE = os.path.dirname(os.path.abspath(__file__))
RES = os.path.join(HERE, "..", "App", "Resources")

# ---------- log curve (same constants as Shaders.txt) ----------
R0, RT, C = -0.05641088, 0.01, 47.28711236
B, G, D = 0.00964052, 0.08550479, 0.69336945
PT = C * (RT - R0) ** 2

def log_encode(r):
    r = np.asarray(r, float)
    return np.where(r >= RT, G * np.log2(np.maximum(r, RT) + B) + D,
                    np.where(r >= R0, C * (r - R0) ** 2, 0.0))

def log_decode(p):
    p = np.asarray(p, float)
    return np.where(p >= PT, 2 ** ((p - D) / G) - B, np.sqrt(np.maximum(p, 0) / C) + R0)

M2020_709 = np.array([[1.660491, -0.587641, -0.072850],
                      [-0.124550, 1.132900, -0.008349],
                      [-0.018151, -0.100579, 1.118730]])
LUMA = np.array([0.2126, 0.7152, 0.0722])
WHITE = 3.774                       # brightest value the phone can deliver

def smooth(x, a, b):
    t = np.clip((x - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)

def tone(x, a, mid):
    """Filmic curve: 0.18 -> mid, WHITE -> 1."""
    m, w = 0.18 ** a, WHITE ** a
    s = m * w * (1 - mid) / (mid * w - m)
    y = np.maximum(x, 0) ** a
    return y * (w + s) / (w * (y + s))

def hue_of(rgb):
    r, g, b = rgb[..., 0], rgb[..., 1], rgb[..., 2]
    mx, mn = rgb.max(-1), rgb.min(-1)
    d = np.maximum(mx - mn, 1e-6)
    h = np.where(mx == r, ((g - b) / d) % 6, np.where(mx == g, (b - r) / d + 2, (r - g) / d + 4))
    return h * 60

def band(h, centre, width):
    d = np.abs((h - centre + 180) % 360 - 180)
    return smooth(width - d, 0, width)

def rotate_hue(rgb, deg):
    """Rotate around the grey axis by a per-pixel angle."""
    y = (rgb * LUMA).sum(-1, keepdims=True)
    v = rgb - y
    a = np.radians(deg)[..., None]
    k = np.ones(3) / np.sqrt(3)
    out = v * np.cos(a) + np.cross(np.broadcast_to(k, v.shape), v) * np.sin(a) + k * (v @ k)[..., None] * (1 - np.cos(a))
    out -= (out * LUMA).sum(-1, keepdims=True)
    return y + out

def render(p, logrgb):
    g = p.get
    x = log_decode(logrgb) @ M2020_709.T
    # gentle gamut compression so strong colours do not clip to flat patches
    ach = np.maximum(x.max(-1, keepdims=True), 1e-6)
    d = (ach - x) / ach
    t = g("guard", 0.80)                                        # Natural keeps strong colours true
    dc = np.where(d > t, t + (d - t) / (1 + (np.maximum(d - t, 0) / (1.0 - t)) ** 1.2) ** (1 / 1.2), d)
    x = np.maximum(ach - dc * ach, 0)
    x = x * 2 ** g("exp", 0.0)
    temp, tint = g("temp", 0.0), g("tint", 0.0)
    gain = np.array([1 + 0.30 * temp, 1 - 0.18 * tint, 1 - 0.38 * temp])
    x = x * gain / (gain * LUMA).sum()

    if "mix" in p:                                              # swap or blend the colour channels
        x = np.maximum(x @ np.array(p["mix"], float).reshape(3, 3).T, 0)
    a, mid = g("con", 0.88), g("mid", 0.43)
    if "duo" in p:                                              # colours by brightness: list of display RGB stops
        y = tone(np.maximum((x * LUMA).sum(-1), 0), a, mid)
        stops = np.array(p["duo"], float) / 255
        c = np.stack([np.interp(y, np.linspace(0, 1, len(stops)), stops[:, i]) for i in range(3)], -1)
        if g("keep", 0):
            c = c * (1 - g("keep")) + tone(x, a, mid) * g("keep")
    elif "bw" in p:
        w = np.array(p["bw"], float)
        y = np.maximum((x * w).sum(-1) / w.sum(), 0)
        c = np.repeat(tone(y, a, mid)[..., None], 3, -1)
    else:
        per = tone(x, a, mid)                                   # film-like, per channel
        yl = np.maximum((x * LUMA).sum(-1, keepdims=True), 1e-6)
        keep = per.mean(-1, keepdims=True) + (per - per.mean(-1, keepdims=True))
        c = keep
        y = (c * LUMA).sum(-1, keepdims=True)
        chroma = c.max(-1, keepdims=True) - c.min(-1, keepdims=True)
        sat = g("sat", 1.0) + g("vib", 0.0) * (1 - np.clip(chroma * 2, 0, 1))
        c = y + (c - y) * sat
        h = hue_of(np.clip(c, 0, 1))
        skin = band(h, 25, 38)
        # hue moves: name -> (centre, width)
        bands = dict(red=(355, 40), orange=(28, 34), yellow=(55, 34), green=(115, 60), cyan=(185, 45), blue=(225, 50), magenta=(305, 45))
        rot = np.zeros(h.shape); hs = np.ones(h.shape); hl = np.zeros(h.shape)
        for n, (cen, wid) in bands.items():
            if n in p:
                dr, ds, dl = (list(p[n]) + [0, 0, 0])[:3]
                m = band(h, cen, wid)
                rot += m * dr; hs += m * ds; hl += m * dl
        c = rotate_hue(c, rot)
        y = (c * LUMA).sum(-1, keepdims=True)
        c = y + (c - y) * np.maximum(hs, 0)[..., None]
        c = c * (1 + hl[..., None] * np.clip(chroma * 2, 0, 1))
        if g("dens", 0):                                        # richer colours get darker, like film
            c = c * (1 - g("dens") * np.clip(chroma, 0, 1) * (1 - 0.6 * skin[..., None]))
    y = np.clip((c * LUMA).sum(-1, keepdims=True), 0, 1)
    sh, hi = (1 - smooth(y, 0.0, 0.55)), smooth(y, 0.45, 1.0)
    md = 1 - np.clip(sh + hi, 0, 1)
    for key, mask in (("sh", sh), ("md", md), ("hi", hi)):
        if key in p:
            v = np.array(p[key], float)
            v = v - (v * LUMA).sum()
            fade_in = smooth(y, 0.0, 0.10) if key == "sh" and not g("tintblack", 0) else 1.0
            c = c + v * mask * fade_in
    lo, top = g("lift", 0.0), g("top", 1.0)
    c = np.clip(c, 0, 1)
    c = lo + c * (top - lo)
    if "lt" in p:                                               # coloured blacks
        c = c + np.array(p["lt"], float) * (1 - smooth(y, 0, 0.45))
    if "cross" in p:                                            # per-channel S curve
        k = np.array(p["cross"], float)
        c = c + k * np.sin(2 * np.pi * np.clip(c, 0, 1)) * -0.08
    return np.clip(c, 0, 1)

# ---------- the looks ----------
TEAL, ORNG = [-.05, .02, .045], [.05, .008, -.05]
WARMH, COOLH = [.03, .008, -.04], [-.02, .0, .03]
L = []
def add(cat, name, **p): L.append((cat, name, p))

c = "Clean"
add(c, "Natural", guard=.94)
add(c, "Natural Bright", exp=.35, mid=.46)
add(c, "Natural Punch", con=1.05, sat=1.12)
add(c, "Natural Soft", con=.74, sat=.95, lift=.02)
add(c, "Vivid", con=1.0, sat=1.32, vib=.15)
add(c, "Neutral Matte", con=.80, sat=.88, lift=.05, top=.95)
add(c, "High Key", exp=.7, con=.86, mid=.50, sat=.95)
add(c, "Low Key", exp=-.45, con=1.02, mid=.37)
add(c, "Skin Soft", con=.80, orange=(2, -.10, .05), red=(6, -.12), sat=1.0)
add(c, "Skin Glow", con=.86, orange=(-2, .10, .07), hi=[.02, .008, -.02], exp=.15)
add(c, "Crisp White", con=1.0, temp=-.10, top=1.0, sat=.96, mid=.46)
add(c, "True Contrast", con=1.25, sat=1.0, mid=.42)

c = "Cinematic"
add(c, "Blockbuster", con=1.12, sat=1.02, sh=[-.05, .01, .05], hi=[.05, .012, -.045], dens=.15)
add(c, "Night Drive", con=1.05, exp=-.3, sat=.95, sh=[-.045, .0, .075], hi=[.03, .0, -.01], blue=(-12, .2))
add(c, "Desert Epic", con=1.02, temp=.28, sat=.94, green=(-28, -.3), hi=[.03, .012, -.04], blue=(-18, -.15))
add(c, "Steel City", con=1.1, temp=-.16, sat=.68, sh=[-.02, .005, .03])
add(c, "Golden Frame", con=.98, temp=.18, hi=[.05, .02, -.07], sh=[.0, -.004, .015], dens=.18)
add(c, "Drama", con=1.28, sat=.82, mid=.39, dens=.2)
add(c, "Soft Epic", con=.78, sat=.86, lift=.03, sh=[-.03, .008, .035], hi=[.03, .01, -.03])
add(c, "Thriller", con=1.15, mid=.38, sat=.72, tint=-.18, sh=[-.03, .025, .01])
add(c, "Space Blue", con=1.05, temp=-.30, sat=.82, hi=[-.01, .004, .02], sh=[-.03, -.005, .06])
add(c, "War Film", con=1.2, sat=.48, sh=[.005, .008, -.015], hi=[.02, .01, -.025])
add(c, "Romance", con=.80, sat=.95, tint=.12, hi=[.045, .0, -.01], lift=.03, red=(4, .1))
add(c, "Western", con=1.08, temp=.35, sat=.76, sh=[.025, .004, -.03], dens=.2)

c = "Film"
add(c, "Portrait 160", con=.80, sat=.92, lift=.025, top=.975, orange=(2, -.04, .04), green=(-14, -.18), hi=[.018, .008, -.015])
add(c, "Portrait 400", con=.86, sat=1.0, lift=.03, top=.97, orange=(-2, .06, .03), green=(-18, -.15), hi=[.03, .012, -.03], sh=[-.01, .006, .008])
add(c, "Portrait 800", con=.95, sat=1.06, lift=.035, top=.965, hi=[.035, .01, -.025], sh=[-.015, .012, .006], dens=.15)
add(c, "Sunny 200", con=1.0, sat=1.12, temp=.14, yellow=(-8, .2, .04), hi=[.035, .02, -.05], lift=.02)
add(c, "Daylight 100", con=1.1, sat=1.24, blue=(-6, .2, -.08), red=(0, .12), dens=.2)
add(c, "Tungsten 500", con=.92, temp=-.20, sat=.94, sh=[-.03, .01, .05], hi=[.035, .006, -.02], lift=.02)
add(c, "Motion 250", con=.90, sat=.95, sh=[-.012, .012, .012], hi=[.018, .01, -.025], green=(-10, -.1), dens=.18, lift=.012)
add(c, "Motion 50", con=1.0, sat=1.06, green=(-6, -.05), blue=(-8, .08), dens=.25, hi=[.012, .006, -.012])
add(c, "Green Shadow", con=.96, sat=.95, sh=[-.02, .035, -.004], hi=[.022, .004, -.015], lift=.025)
add(c, "Slide Chrome", con=1.24, sat=1.18, mid=.40, dens=.35, blue=(-4, .15, -.1))
add(c, "Soft Print", con=.88, lift=.05, top=.95, sat=.96, lt=[.022, .002, .020], hi=[.035, .014, -.04], green=(-16, -.2), dens=.15)
add(c, "Bleach", con=1.35, sat=.42, mid=.43)

c = "Teal Orange"
add(c, "TO Classic", con=1.05, sh=TEAL, hi=ORNG, sat=1.02)
add(c, "TO Light", con=.90, sh=[-.025, .01, .022], hi=[.025, .004, -.025])
add(c, "TO Heavy", con=1.12, sh=[-.09, .03, .075], hi=[.075, .012, -.08], sat=1.08, blue=(-28, .1))
add(c, "TO Matte", con=.80, sh=TEAL, hi=ORNG, lift=.055, top=.95, sat=.90)
add(c, "TO Skin", con=.95, sh=[-.05, .015, .04], orange=(-3, .16, .05), green=(35, -.35), blue=(-24, .0))
add(c, "TO Night", con=1.05, exp=-.35, sh=[-.07, .012, .09], hi=[.07, .02, -.06])
add(c, "TO Sunset", con=1.0, temp=.2, sh=[-.05, .004, .07], hi=[.08, .01, -.09], sat=1.1)
add(c, "TO Ocean", con=.98, blue=(-32, .28), cyan=(-6, .25), green=(40, -.1), sh=[-.045, .025, .03])
add(c, "TO Street", con=1.18, sat=.80, sh=[-.045, .018, .04], hi=[.04, .01, -.035])
add(c, "TO Pastel", con=.72, exp=.25, sat=.82, lift=.05, sh=[-.035, .02, .04], hi=[.035, .008, -.025])
add(c, "TO Action", con=1.32, sat=1.16, sh=[-.06, .01, .06], hi=[.055, .012, -.055], dens=.15)
add(c, "TO Film", con=.92, sh=[-.035, .022, .025], hi=[.045, .016, -.05], lift=.03, top=.965, dens=.2, green=(18, -.25))

c = "Podcast"
add(c, "Studio Clean", con=.92, sat=1.02, exp=.12, orange=(0, -.03, .03))
add(c, "Studio Warm", con=.92, temp=.14, hi=[.02, .008, -.025], orange=(-1, .04, .04))
add(c, "Studio Dark", con=1.1, exp=-.22, mid=.39, sat=.96, orange=(0, .06, .10), sh=[-.01, .0, .015])
add(c, "Mic Talk", con=1.05, sat=.93, sh=[-.02, .004, .025], orange=(-1, .10, .06))
add(c, "Interview", con=.88, sat=.93, lift=.018, orange=(2, -.06, .04))
add(c, "Interview Cool", con=.95, temp=-.12, sat=.90, orange=(0, .10, .05), sh=[-.015, .004, .022])
add(c, "Red Room", con=1.1, exp=-.12, sh=[.05, -.018, -.004], red=(0, .22), sat=.98)
add(c, "Blue Room", con=1.05, exp=-.10, sh=[-.035, -.008, .085], blue=(0, .22), orange=(0, .05, .06))
add(c, "Purple Room", con=1.02, exp=-.05, sh=[.02, -.03, .075], magenta=(-6, .22), blue=(14, .1))
add(c, "Wood Lounge", con=1.0, temp=.22, sat=.92, sh=[.02, .004, -.022], green=(-22, -.35), dens=.15)
add(c, "Reels Pop", con=1.16, sat=1.18, exp=.15, vib=.12, orange=(0, -.06, .05))
add(c, "Story Matte", con=.86, sat=.86, lift=.065, top=.95, orange=(0, .08, .04), sh=[-.01, .003, .014])

c = "Warm"
add(c, "Honey", con=.94, temp=.26, yellow=(-6, .15), hi=[.045, .024, -.065])
add(c, "Sunset", con=.98, temp=.30, tint=.10, hi=[.07, .004, -.05], sat=1.08)
add(c, "Chai", con=.92, temp=.22, sat=.76, sh=[.022, .006, -.022], lift=.03)
add(c, "Autumn", con=1.0, temp=.14, green=(-48, .05), yellow=(-16, .16), dens=.18)
add(c, "Candle", con=1.02, exp=-.2, temp=.42, sat=.90, sh=[.02, -.002, -.02])
add(c, "Summer", con=.94, exp=.28, temp=.14, sat=1.16, cyan=(-8, .15), hi=[.025, .014, -.03])
add(c, "Terracotta", con=.95, temp=.16, red=(12, -.05), orange=(-8, .18), green=(-30, -.45), blue=(0, -.4))
add(c, "Peach", con=.78, exp=.2, temp=.10, tint=.14, hi=[.035, .004, .0], sat=.90, lift=.03)
add(c, "Amber Night", con=1.12, exp=-.32, temp=.30, sh=[-.02, .0, .04], hi=[.07, .025, -.09])
add(c, "Marigold", con=1.02, yellow=(-12, .38, .06), orange=(4, .20), sat=1.06, temp=.08)
add(c, "Dusty Road", con=.82, temp=.24, sat=.62, lift=.045, top=.96)
add(c, "Fireplace", con=1.15, temp=.34, sat=1.06, sh=[.045, -.008, -.03], mid=.40)

c = "Cool"
add(c, "Ice", con=.92, temp=-.26, exp=.15, sat=.86)
add(c, "Moonlight", con=1.02, exp=-.4, temp=-.40, sat=.70, sh=[-.02, .0, .04])
add(c, "Monsoon", con=.86, temp=-.14, sat=.74, green=(14, .1), sh=[-.018, .014, .012], lift=.025)
add(c, "Deep Sea", con=1.02, temp=-.28, blue=(-22, .25), cyan=(0, .3), sh=[-.05, .018, .04])
add(c, "Nordic", con=.80, temp=-.16, sat=.66, exp=.12, lift=.03)
add(c, "Neon Blue", con=1.18, temp=-.18, sat=1.22, sh=[-.02, -.022, .10], blue=(6, .3))
add(c, "Cyan Mist", con=.76, temp=-.12, sh=[-.045, .025, .03], hi=[-.018, .010, .012], sat=.85, lift=.05)
add(c, "Winter Sun", con=.94, sh=[-.028, .0, .05], hi=[.035, .014, -.03], temp=-.08, sat=.90)
add(c, "Tech", con=1.1, temp=-.18, sat=.82, exp=.08, orange=(0, .10, .04))
add(c, "Midnight", con=1.2, exp=-.55, temp=-.24, sh=[-.028, -.006, .065], sat=.86)
add(c, "Glacier", con=.96, temp=-.20, cyan=(-6, .3, .06), blue=(-16, .16, .05), exp=.2, sat=.96)
add(c, "Rain Street", con=1.08, temp=-.10, tint=-.12, sat=.80, sh=[-.035, .022, .022], mid=.40)

c = "Vintage"
add(c, "Seventies", con=.84, temp=.20, sat=.84, lift=.06, top=.94, sh=[.022, .008, -.03], green=(-24, -.1))
add(c, "Eighties", con=.98, tint=.16, sat=1.10, sh=[.02, -.025, .05], hi=[.03, .004, -.01], lift=.03)
add(c, "Nineties Tape", con=.90, sat=.90, lift=.055, top=.93, tint=-.10, sh=[-.02, .012, .025], cross=[.2, .1, -.3])
add(c, "Old Album", con=.76, sat=.62, temp=.24, lift=.09, top=.91)
add(c, "Faded Blue", con=.80, sat=.78, lift=.07, top=.94, lt=[-.018, .0, .045], hi=[.02, .01, -.02])
add(c, "Faded Rose", con=.80, sat=.82, lift=.065, top=.95, lt=[.04, -.008, .018])
add(c, "Faded Green", con=.80, sat=.78, lift=.065, top=.94, lt=[-.012, .032, .0])
add(c, "Cross Process", con=1.08, sat=1.12, cross=[.9, .5, -1.1], sh=[-.02, .02, .03], hi=[.02, .03, -.05])
add(c, "Instant Photo", con=.94, lift=.07, top=.93, sat=.88, hi=[.03, .024, -.035], lt=[-.01, .012, .03])
add(c, "Retro Cinema", con=1.02, sat=1.16, red=(4, .24), green=(16, .0), blue=(-20, .05), dens=.28, lift=.02)
add(c, "Sepia Colour", con=.92, sat=.38, sh=[.03, .006, -.03], md=[.045, .012, -.055], hi=[.03, .012, -.04])
add(c, "Expired Roll", con=.82, sat=.80, lift=.075, top=.93, tint=.16, lt=[.02, -.004, .03], hi=[.018, .022, -.035])

c = "Moody"
add(c, "Dark Forest", con=1.05, exp=-.35, green=(10, -.35, -.15), sat=.78, sh=[-.018, .010, .008])
add(c, "Moody Brown", con=1.0, exp=-.2, temp=.14, sat=.70, green=(-40, -.45), blue=(0, -.4), lift=.025)
add(c, "Moody Teal", con=1.0, exp=-.25, sat=.76, sh=[-.045, .018, .03], green=(38, -.3), lift=.02)
add(c, "Fog", con=.66, sat=.60, lift=.08, top=.92, temp=-.06)
add(c, "Shadow Play", con=1.45, exp=-.2, sat=.80, mid=.37)
add(c, "Smoke", con=.88, sat=.50, lift=.055, top=.93, sh=[-.008, .0, .014])
add(c, "Coffee House", con=1.02, exp=-.12, temp=.20, sat=.78, sh=[.018, .0, -.012], lift=.035, dens=.15)
add(c, "Grey Day", con=.90, sat=.44, temp=-.08)
add(c, "Velvet", con=1.1, exp=-.22, red=(-6, .20), tint=.10, sh=[.018, -.014, .022], dens=.28)
add(c, "Olive", con=.92, green=(-34, -.25), yellow=(8, -.2), sat=.78, sh=[.002, .014, -.02], lift=.03)
add(c, "Storm", con=1.22, temp=-.14, sat=.60, mid=.38, sh=[-.018, .004, .026])
add(c, "Ink", con=1.12, exp=-.28, sat=.84, lt=[-.004, .0, .035], lift=.02, sh=[-.02, -.004, .035])

c = "B&W"
N_, R_, G_, B_ = [.30, .59, .11], [.75, .22, .03], [.15, .75, .10], [.15, .25, .60]
add(c, "Mono", bw=N_)
add(c, "Mono Contrast", bw=N_, con=1.28)
add(c, "Mono Soft", bw=N_, con=.68, lift=.01, exp=.2)
add(c, "Mono Matte", bw=N_, con=1.0, lift=.11, top=.90)
add(c, "Red Filter", bw=R_, con=1.05)
add(c, "Green Filter", bw=G_, con=1.02, mid=.41)
add(c, "Blue Filter", bw=B_, con=1.0, mid=.40)
add(c, "Noir", bw=[.5, .45, .05], con=1.55, exp=-.3, mid=.37)
add(c, "Silver", bw=N_, con=1.0, exp=.2, sh=[-.010, .0, .016], hi=[.006, .002, -.008], lift=.02)
add(c, "Warm Tone", bw=N_, con=.95, sh=[.022, .004, -.024], md=[.024, .006, -.03], hi=[.014, .006, -.02])
add(c, "Selenium", bw=N_, con=1.1, sh=[.018, -.012, .024], md=[.008, -.004, .012])
add(c, "Cyanotype", bw=N_, con=.98, sh=[-.06, -.008, .13], md=[-.055, .0, .085], hi=[-.02, .004, .015], tintblack=1)

c = "Creative"
add(c, "Infrared", mix=[.1, 1.2, -.3, .5, .1, .4, .1, .1, .8], con=1.05, sat=1.1, exp=.2)
add(c, "Pink Leaves", mix=[.2, .9, -.1, .75, .1, .15, .1, .55, .35], con=1.0, sat=1.35)
add(c, "Blue Swap", mix=[0, .2, .8, .1, .9, 0, .9, .1, 0], con=1.0, sat=1.1)
add(c, "Two Strip", mix=[1.1, -.1, 0, .05, .6, .35, .05, .6, .35], con=1.05, sat=1.35)
add(c, "Night Vision", duo=[[0, 8, 2], [10, 90, 30], [70, 210, 90], [215, 255, 215]], con=1.15, exp=.3)
add(c, "Red Alert", duo=[[6, 0, 0], [130, 8, 8], [235, 60, 40], [255, 215, 195]], con=1.1)
add(c, "Deep Blue", duo=[[2, 6, 40], [15, 50, 140], [90, 150, 225], [240, 248, 255]], con=1.0)
add(c, "Gold Plate", duo=[[14, 6, 0], [110, 64, 14], [215, 160, 60], [255, 246, 214]], con=1.05)
add(c, "Purple Haze", duo=[[18, 4, 40], [88, 32, 120], [205, 110, 175], [255, 226, 220]], con=.95, keep=.3)
add(c, "Cyber Pink", duo=[[5, 8, 45], [60, 25, 150], [240, 60, 170], [255, 225, 240]], con=1.1, keep=.25)
add(c, "Cyber Teal", duo=[[4, 10, 30], [8, 80, 105], [30, 210, 200], [240, 255, 235]], con=1.1, keep=.3)
add(c, "Miami", duo=[[20, 10, 70], [190, 45, 130], [255, 150, 95], [255, 240, 190]], con=1.0, keep=.35)
add(c, "Lava", duo=[[5, 2, 12], [110, 12, 40], [250, 100, 20], [255, 240, 150]], con=1.15, keep=.2)
add(c, "Mint", duo=[[12, 32, 34], [55, 120, 112], [160, 220, 195], [250, 255, 246]], con=.85, keep=.3)
add(c, "Coffee Print", duo=[[24, 14, 10], [98, 66, 48], [196, 164, 132], [250, 240, 224]], con=.95, keep=.1)
add(c, "Moon Silver", duo=[[4, 8, 20], [52, 64, 88], [150, 166, 190], [244, 248, 255]], con=1.15, keep=.15)
add(c, "Acid", con=1.15, sat=1.7, green=(35, .4), yellow=(25, .3), blue=(-40, .4))
add(c, "Toxic", con=1.1, sat=.7, tint=-.45, sh=[-.03, .05, -.03], hi=[.02, .03, -.05])
add(c, "Day for Night", con=1.05, exp=-1.3, temp=-.75, sat=.55, sh=[-.03, 0, .06])
add(c, "Mars", con=1.05, temp=.75, sat=.8, blue=(150, -.3), cyan=(150, -.4), green=(-70, -.2))
add(c, "Rose Tint", con=.9, tint=.5, sat=.9, hi=[.05, -.01, .02], lift=.03)
add(c, "Only Red", con=1.1, green=(0, -1), cyan=(0, -1), blue=(0, -1), yellow=(0, -.9), magenta=(0, -.5), red=(0, .5))
add(c, "Only Blue", con=1.1, green=(0, -1), red=(0, -1), orange=(0, -1), yellow=(0, -1), magenta=(0, -.8), blue=(0, .6), cyan=(0, .4))
add(c, "Overcooked", con=1.7, sat=1.7, mid=.45)

def slug(s): return re.sub(r"[^a-z0-9]+", "-", s.lower().replace("&", "n")).strip("-")

def grid():
    v = np.linspace(0, 1, N)
    b, g, r = np.meshgrid(v, v, v, indexing="ij")      # red changes fastest, like .cube
    return np.stack([r, g, b], -1).reshape(-1, 3)

def linear709_to_log(rgb):
    return log_encode(np.asarray(rgb, float) @ np.linalg.inv(M2020_709).T)

def strong(cat, name, p, x):
    """The look as it ships: pushed further away from Natural, so looks are easy to tell apart."""
    out = render(p, x)
    if cat in ("B&W", "Creative", "Clean"): return out
    base = render({}, x)
    return np.clip(base + (out - base) * 1.55, 0, 1)

KEEP = os.path.join(HERE, "keep.json")         # looks that survived the "too similar" check

def kept(source):
    if not os.path.exists(KEEP): return None
    return set(json.load(open(KEEP))[source])

def pack(out):
    q = np.rint(out * 1023).astype(np.uint32)
    return (q[:, 0] | (q[:, 1] << 10) | (q[:, 2] << 20) | (3 << 30)).astype("<u4").tobytes()

def write_cube(root, cat, name, out):
    d = os.path.join(root, cat.replace("&", "n")); os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, name + ".cube"), "w") as f:
        f.write('TITLE "%s"\nLUT_3D_SIZE %d\n' % (name, N))
        f.write("\n".join("%.4f %.4f %.4f" % tuple(r) for r in out) + "\n")

if __name__ == "__main__":
    os.makedirs(RES, exist_ok=True)
    g, blob, index = grid(), bytearray(), []
    cube_dir = sys.argv[sys.argv.index("--cube") + 1] if "--cube" in sys.argv else None
    keep = kept("akaar")
    for cat, name, p in L:
        if keep is not None and name not in keep: continue
        out = strong(cat, name, p, g)
        index.append(dict(id=slug(cat) + "." + slug(name), name=name, category=cat, offset=len(blob)))
        blob += pack(out)
        if cube_dir: write_cube(cube_dir, cat, name, out)
    open(os.path.join(RES, "looks.bin"), "wb").write(blob)
    json.dump(dict(size=N, looks=index), open(os.path.join(RES, "looks.json"), "w"), indent=0)
    print(len(index), "looks,", round(len(blob) / 1e6, 1), "MB")
