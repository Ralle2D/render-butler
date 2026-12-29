# Erzeugt kleine Vorschaubilder und Helligkeitswerte für alle HDRIs eines Ordners.
# blender -b -P thumbs.py -- <hdri-ordner> <cache-ordner>
import bpy, sys, os, json
import numpy as np
folder, cache = sys.argv[sys.argv.index("--") + 1:][:2]
os.makedirs(cache, exist_ok=True)
sj = os.path.join(cache, "hdri_stats.json")
stats = json.load(open(sj)) if os.path.exists(sj) else {}
for f in sorted(os.listdir(folder)):
    if os.path.splitext(f)[1].lower() not in (".exr", ".hdr"):
        continue
    out = os.path.join(cache, os.path.splitext(f)[0] + ".png")
    if os.path.exists(out) and f in stats:
        continue
    try:
        img = bpy.data.images.load(os.path.join(folder, f))
        w, h = img.size
        px = np.array(img.pixels[:], dtype=np.float32).reshape(h, w, 4)
        lum = px[..., :3] @ np.array([0.2126, 0.7152, 0.0722], dtype=np.float32)
        stats[f] = float(lum.mean())
        ex = 0.5 / max(stats[f], 1e-4)
        sm = px[::8, ::8, :3] * ex
        sm = sm / (1 + sm)
        sm = np.power(np.clip(sm, 0, 1), 1 / 2.2)
        hh, ww = sm.shape[:2]
        t = bpy.data.images.new("t", ww, hh, alpha=False)
        t.pixels = np.dstack([sm, np.ones((hh, ww, 1), dtype=np.float32)]).ravel().tolist()
        t.filepath_raw = out
        t.file_format = "PNG"
        t.save()
        bpy.data.images.remove(t)
        bpy.data.images.remove(img)
        print("@@THUMB", f, flush=True)
    except Exception as e:
        print("@@ERR", f, e, flush=True)
json.dump(stats, open(sj, "w"))
print("@@DONE", flush=True)
