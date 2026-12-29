#!/usr/bin/env python3
# Online-Materialsuche für Render Butler. Nur Standardbibliothek von Python.
#   online_materials.py catalog <Zielordner>          schreibt <Zielordner>/online_catalog.json
#   online_materials.py get <quelle> <id> <Zielordner> lädt ein Material (2K) und gibt JSON mit den Texturpfaden aus
# Quellen: polyhaven, ambientcg (beide CC0)
import sys, os, json, time, urllib.request, shutil, zipfile
from concurrent.futures import ThreadPoolExecutor

UA = "Render-Butler/1.0 (+https://github.com/Ralle2D/render-butler)"

GROUPS = [
    ("Holz", ["wood", "bark", "plank", "timber", "parquet", "laminate", "bamboo", "cork"]),
    ("Metall", ["metal", "steel", "iron", "rust", "chrome", "copper", "brass", "aluminium", "aluminum", "bronze", "corrugated", "gold"]),
    ("Ziegel & Mauerwerk", ["brick", "masonry"]),
    ("Beton & Putz", ["concrete", "plaster", "cement", "stucco", "wallpaper", "paint"]),
    ("Fliesen & Keramik", ["tile", "ceramic", "porcelain", "mosaic"]),
    ("Stein & Fels", ["rock", "stone", "marble", "granite", "slate", "sandstone", "cobble", "paving", "terrazzo", "clay"]),
    ("Stoff & Textil", ["fabric", "cloth", "carpet", "wool", "cotton", "denim", "fleece", "textile", "canvas", "velvet", "rug", "fur", "lace"]),
    ("Leder", ["leather"]),
    ("Kunststoff & Gummi", ["plastic", "rubber", "foam", "latex"]),
    ("Papier & Karton", ["paper", "cardboard", "paperbag"]),
    ("Glas", ["glass"]),
    ("Asphalt & Straße", ["asphalt", "road", "tarmac", "pavement"]),
    ("Dach", ["roof", "shingle"]),
    ("Boden & Gelände", ["ground", "soil", "sand", "grass", "dirt", "mud", "snow", "terrain", "gravel", "moss", "ice", "lava", "leaves", "floor"]),
]

def i18n(de, en):
    return de if os.environ.get("RB_LANG", "de") == "de" else en

def categorize(*fields):
    for f in fields:
        if not f:
            continue
        t = f.lower() if isinstance(f, str) else " ".join(f).lower()
        for name, keys in GROUPS:
            if any(k in t for k in keys):
                return name
    return "Sonstiges"

def fetch(url, tries=4):
    for i in range(tries):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA})
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.loads(r.read())
        except Exception:
            if i == tries - 1:
                raise
            time.sleep(1.5 * (i + 1))

def download(url, dest, tries=4):
    if os.path.exists(dest) and os.path.getsize(dest) > 0:
        return True
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    tmp = dest + ".part"
    for i in range(tries):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA})
            with urllib.request.urlopen(req, timeout=120) as r, open(tmp, "wb") as f:
                shutil.copyfileobj(r, f, 1 << 20)
            os.replace(tmp, dest)
            return True
        except Exception:
            if i == tries - 1:
                return False
            time.sleep(2 * (i + 1))

def open_perms(path):
    try:
        os.chmod(path, 0o777)
    except Exception:
        pass

def catalog(root):
    os.makedirs(root, exist_ok=True)
    open_perms(root)
    entries = []
    # Poly Haven
    try:
        assets = fetch("https://api.polyhaven.com/assets?t=textures")
        for aid, m in assets.items():
            entries.append({"id": "ph_" + aid, "source": "polyhaven", "sid": aid, "name": m.get("name", aid),
                            "category": categorize(m.get("categories"), m.get("tags"), m.get("name")),
                            "thumb": "https://cdn.polyhaven.com/asset_img/thumbs/%s.png?width=256&height=256" % aid,
                            "size_m": (m.get("dimensions") or [1000, 1000])[0] / 1000.0})
    except Exception as e:
        print("WARN Poly Haven: %s" % e, file=sys.stderr)
    # ambientCG (ohne Downloaddaten, das hält die Antworten klein)
    off = 0
    try:
        while True:
            d = fetch("https://ambientcg.com/api/v2/full_json?type=Material&include=imageData&limit=100&offset=%d" % off)
            batch = d.get("foundAssets", [])
            for a in batch:
                aid = a["assetId"]
                pv = (a.get("previewImage") or {})
                entries.append({"id": "acg_" + aid, "source": "ambientcg", "sid": aid, "name": a.get("displayName") or aid,
                                "category": categorize(a.get("displayCategory"), a.get("category"), a.get("tags"), aid),
                                "thumb": pv.get("256-PNG") or pv.get("256-JPG-FFFFFF"),
                                "size_m": (a.get("dimensionX") or 100) / 100.0})
            if len(batch) < 100:
                break
            off += 100
    except Exception as e:
        print("WARN ambientCG: %s" % e, file=sys.stderr)
    if not entries:
        print(i18n("FEHLER: keine Daten (kein Internet?)", "ERROR: no data (no internet?)"), file=sys.stderr)
        sys.exit(2)
    tmp = os.path.join(root, "online_catalog.json.part")
    with open(tmp, "w") as f:
        json.dump({"time": time.time(), "entries": entries}, f, ensure_ascii=False)
    os.replace(tmp, os.path.join(root, "online_catalog.json"))
    open_perms(os.path.join(root, "online_catalog.json"))
    print(json.dumps({"count": len(entries)}))

def get_polyhaven(sid, root):
    files = fetch("https://api.polyhaven.com/files/" + sid)
    d = os.path.join(root, "polyhaven", sid)
    maps = {}
    for key, name in [("Diffuse", "color"), ("nor_gl", "normal"), ("Rough", "rough"), ("Metal", "metal"), ("AO", "ao"), ("Displacement", "disp")]:
        node = files.get(key, {}).get("2k")
        if not node:
            continue
        ext = "jpg" if "jpg" in node else "png"
        f = node.get(ext)
        if not f:
            continue
        dest = os.path.join(d, name + "." + ext)
        if download(f["url"], dest):
            maps[name] = dest
    return maps

def get_ambientcg(sid, root):
    d = os.path.join(root, "ambientcg", sid)
    keep = {"color": "_color.", "normal": "_normalgl.", "rough": "_roughness.", "metal": "_metalness.", "ao": "_ambientocclusion.", "disp": "_displacement."}
    if not os.path.exists(os.path.join(d, ".fertig2")):
        info = fetch("https://ambientcg.com/api/v2/full_json?id=%s&include=downloadData" % sid)
        a = info["foundAssets"][0]
        dls = a["downloadFolders"]["default"]["downloadFiletypeCategories"]["zip"]["downloads"]
        link = next((x["downloadLink"] for x in dls if x["attribute"] == "2K-JPG"), None)
        if not link:
            raise RuntimeError(i18n("Keine 2K-Version", "No 2K version"))
        os.makedirs(d, exist_ok=True)
        z = os.path.join(d, "_tmp.zip")
        if not download(link, z):
            raise RuntimeError(i18n("Download fehlgeschlagen", "Download failed"))
        with zipfile.ZipFile(z) as zf:
            for n in zf.namelist():
                low = n.lower()
                for k, tag in keep.items():
                    if tag in low and low.endswith((".jpg", ".png")):
                        with zf.open(n) as src, open(os.path.join(d, k + os.path.splitext(n)[1].lower()), "wb") as out:
                            shutil.copyfileobj(src, out)
        os.remove(z)
        open(os.path.join(d, ".fertig2"), "w").write("1")
    maps = {}
    for k in keep:
        for ext in (".jpg", ".png"):
            p = os.path.join(d, k + ext)
            if os.path.exists(p):
                maps[k] = p
    return maps

def get(source, sid, root):
    base = os.path.join(root, "materials")
    os.makedirs(base, exist_ok=True)
    open_perms(base)
    maps = (get_polyhaven if source == "polyhaven" else get_ambientcg)(sid, base)
    if "color" not in maps:
        raise RuntimeError(i18n("Material unvollständig", "Material incomplete"))
    for dp, dn, fn in os.walk(os.path.join(base, source)):
        open_perms(dp)
        for f in fn:
            open_perms(os.path.join(dp, f))
    print(json.dumps({"maps": maps}))

if __name__ == "__main__":
    try:
        if sys.argv[1] == "catalog":
            catalog(sys.argv[2])
        elif sys.argv[1] == "get":
            get(sys.argv[2], sys.argv[3], sys.argv[4])
    except SystemExit:
        raise
    except Exception as e:
        print(i18n("FEHLER: %s", "ERROR: %s") % e, file=sys.stderr)
        sys.exit(1)
