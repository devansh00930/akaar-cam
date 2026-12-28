"""Adds downloaded LUT packs to the app.

These packs expect normal Rec.709/sRGB video, so each one is baked together with the
"log -> natural colour" step. The result works directly on Akaar Log / Apple Log clips.

  python3 tools/import_packs.py DOWNLOAD_DIR [--cube OUT_DIR]
"""
import json, os, re, sys
import numpy as np
import make_luts as m

GM, MM, SL, VM = "TrondW_glassmeter-film-looks/repo/luts/cube-srgb-33", "monoproxy_m-mode-luts/repo/luts", "slaycamera_luts/repo/luts", "hossam-naruto3443_video-montage-collection/repo/luts"
BASE = dict(con=.84, mid=.44)          # a little softer than Natural: film LUTs add their own contrast

FILM = """kodak-portra-160=Portra 160|kodak-portra-400=Portra 400|kodak-portra-800=Portra 800|kodak-ektar-100=Ektar 100|kodak-gold-200=Gold 200|kodak-ultramax-400=UltraMax 400|kodak-colorplus-200=ColorPlus 200|kodak-ektachrome-e100=Ektachrome E100|fuji-pro-400h=Pro 400H|fuji-superia-xtra-400=Superia 400|fuji-industrial-100=Industrial 100|fuji-provia-100f=Provia 100F|fuji-velvia-50=Velvia 50|fuji-velvia-100=Velvia 100|cinestill-800t=CineStill 800T|cinestill-400d=CineStill 400D|cinestill-50d=CineStill 50D"""
MONO = """kodak-trix-400-v2=Tri-X 400|kodak-tmax-100-v2=T-Max 100|kodak-tmax-400-v2=T-Max 400|kodak-tmax-p3200=T-Max P3200|kodak-double-x-v2=Double-X|ilford-hp5-400-v2=HP5 Plus|ilford-fp4-125-v2=FP4 Plus|ilford-delta-100-v2=Delta 100|ilford-delta-400=Delta 400|ilford-delta-3200-v2=Delta 3200|ilford-panf-50=Pan F Plus|ilford-xp2-super-400=XP2 Super|fuji-acros-100-ii=Acros 100 II"""
MMODE = "BLEACH-B=Cinematic:M Bleach|BLUE-S=Cool:M Blue|CHROME-C=Cinematic:M Chrome|CINE-G=Cinematic:M Cine|FADE-M=Vintage:M Fade|GOLD-H=Warm:M Gold|MONO-W=B&W:M Mono|MOSS-G=Moody:M Moss|NOIR-K=B&W:M Noir|ROSE-P=Vintage:M Rose|TEAL-O=Teal Orange:M Teal|WARM-Y=Warm:M Warm"
SLAY = "slay-01-amber=Warm:Slay Amber|slay-02-fade=Vintage:Slay Fade|slay-03-neon=Cinematic:Slay Neon|slay-04-film=Cinematic:Slay Film|slay-05-portrait=Clean:Slay Portrait"
CLIPA = "Warm-Film=Warm:Warm Film|Teal-and-Orange=Teal Orange:Teal and Orange|Cool-Morning=Cool:Cool Morning|Golden-Hour=Warm:Golden Hour|Faded-Matte=Vintage:Faded Matte|Forest-Moody=Moody:Forest Moody|Classic-BW=B&W:Classic BW|Noir-BW=B&W:Noir BW|Vintage-70s=Vintage:Vintage 70s|Bleach-Bypass=Cinematic:Bleach Bypass|Clean-Punch=Clean:Clean Punch|Night-Blue=Cool:Night Blue|Neon-Night=Cinematic:Neon Night|Soft-Pastel=Clean:Soft Pastel|Rich-Slide=Film:Rich Slide|Sepia=Vintage:Sepia"
MOTION = "1-look.teal-orange=Teal Orange:Motion Teal|2-look.bleach-bypass=Cinematic:Motion Bleach|3-look.blue-hour=Cool:Blue Hour|4-look.golden-hour=Warm:Motion Gold|5-look.film-noir=B&W:Film Noir|6-look.faded-film=Vintage:Faded Film|7-look.neon-night=Cinematic:Motion Neon|8-look.cross-process=Vintage:Cross Film|9-look.cyanotype=B&W:Blueprint|10-look.sepia=Vintage:Dark Sepia|11-look.security-cam=Moody:Security Cam|12-look.vivid-pop=Clean:Vivid Pop"
LIGHT = "coastal-mist=Cool:Coastal Mist|ember-portrait=Warm:Ember Portrait|golden-hour-glow=Warm:Golden Glow|ink-stone=Moody:Ink Stone|midnight-city=Cool:Midnight City|rose-fade=Vintage:Rose Fade|sage-garden=Clean:Sage Garden|silver-rain=Cool:Silver Rain"

def entries():
    for s, cat in ((FILM, "Film"), (MONO, "B&W")):
        for e in s.split("|"):
            f, n = e.split("="); yield f"{GM}/{f}.cube", cat, n
    yield from pick(MMODE, lambda f: f"{MM}/original/{f}-SRGB.cube")
    yield from pick(SLAY, lambda f: f"{SL}/{f}.cube")
    yield from pick(CLIPA, lambda f: f"{VM}/clipabay/{f}.cube")
    yield from pick(MOTION, lambda f: f"{VM}/motion-pack-looks/{f}.cube")
    yield from pick(LIGHT, lambda f: f"{VM}/lightframes/{f}.cube")
    yield f"{MM}/t3mujinpack/TRI-X-400-SRGB.cube", "B&W", "Tri-X Classic"

def pick(s, path):
    for e in s.split("|"):
        f, rest = e.split("="); cat, n = rest.split(":"); yield path(f), cat, n

def read_cube(path):
    size, rows = 0, []
    for line in open(path, encoding="utf-8", errors="replace"):
        line = line.strip()
        if line.startswith("LUT_3D_SIZE"): size = int(line.split()[1])
        elif re.match(r"^[-+.\d]", line): rows.append([float(x) for x in line.split()[:3]])
    a = np.array(rows)
    assert len(a) == size ** 3, path
    return a.reshape(size, size, size, 3)           # [b][g][r]

def sample(cube, rgb):
    """Trilinear lookup."""
    n = cube.shape[0]
    p = np.clip(rgb, 0, 1) * (n - 1)
    i = np.minimum(p.astype(int), n - 2); f = p - i
    out = 0
    for c in range(8):
        r, g, b = c & 1, c >> 1 & 1, c >> 2
        w = (f[..., 0] if r else 1 - f[..., 0]) * (f[..., 1] if g else 1 - f[..., 1]) * (f[..., 2] if b else 1 - f[..., 2])
        out = out + w[..., None] * cube[i[..., 2] + b, i[..., 1] + g, i[..., 0] + r]
    return np.clip(out, 0, 1)

def looks(root):
    for path, cat, name in entries():
        cube = read_cube(os.path.join(root, path))
        yield cat, name, (lambda x, cube=cube: sample(cube, m.render(BASE, x)))

if __name__ == "__main__":
    root = sys.argv[1]
    cube_dir = sys.argv[sys.argv.index("--cube") + 1] if "--cube" in sys.argv else None
    g, blob, index = m.grid(), bytearray(), []
    keep = m.kept("packs")
    for cat, name, fn in looks(root):
        if keep is not None and name not in keep: continue
        out = fn(g)
        index.append(dict(id="pack." + m.slug(cat) + "." + m.slug(name), name=name, category=cat, offset=len(blob)))
        blob += m.pack(out)
        if cube_dir: m.write_cube(cube_dir, cat, name, out)
    assert len({i["id"] for i in index}) == len(index)
    open(os.path.join(m.RES, "packs.bin"), "wb").write(blob)
    json.dump(dict(size=m.N, looks=index), open(os.path.join(m.RES, "packs.json"), "w"), indent=0)
    print(len(index), "looks from packs,", round(len(blob) / 1e6, 1), "MB")
