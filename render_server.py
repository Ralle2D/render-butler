# Läuft in Blender (blender -b -P render_server.py). Hält das Modell geladen und rendert auf Zuruf.
# Protokoll: eine JSON-Zeile pro Auftrag auf stdin, Antworten als "@@..."-Zeilen auf stdout.
import bpy, bmesh, sys, os, json, math, re
import numpy as np
from mathutils import Vector, Matrix, Quaternion
from bpy_extras.object_utils import world_to_camera_view

# Meldungen und Namen in der Sprache der App (RB_LANG)
_DE = os.environ.get("RB_LANG", "de") == "de"
def i18n(de, en):
    return de if _DE else en



S = {"meshes": [], "rot": None, "pivot": None, "floor": None, "cam": None, "orig": {},
     "dim": Vector((1, 1, 1)), "env": {}, "mats": {}, "gpu": False, "size_mm": 0, "stats": None}

_last_tick = [0.0]
def _tick(*a):
    import time
    t = time.time()
    if t - _last_tick[0] > 0.7:
        _last_tick[0] = t
        say("TICK")
bpy.app.handlers.render_stats.append(_tick)

def tile_areas(n):
    """Flächen der Kacheln, in die Cycles große Bilder zerlegt (zeilenweise). Passt die Anzahl nicht, zählen alle gleich."""
    sc = bpy.context.scene
    w, h, t = sc.render.resolution_x, sc.render.resolution_y, max(sc.cycles.tile_size, 8)
    a = [min(t, w - x) * min(t, h - y) for y in range(0, h, t) for x in range(0, w, t)]
    return a if len(a) == n else [1] * n

@bpy.app.handlers.persistent
def report_progress(*args):
    """Echter Fortschritt beim Endbild: Blender meldet "Sample x/y" (bei großen Bildern je Kachel, dazu "Rendered k/n Tiles").
    Alle Kacheln und Durchgänge zusammen ergeben 0 bis 1."""
    pg = S.get("prog")
    if not pg:
        return
    line = str(args[0]) if args else ""
    m = re.search(r"Sample (\d+)/(\d+)", line)
    if not m:
        return
    x, y = int(m.group(1)), int(m.group(2))
    part = x / max(y, 1)
    t = re.search(r"Rendered (\d+)/(\d+) Tiles", line)
    if t:
        k, n = int(t.group(1)), int(t.group(2))
        if k != pg["tile"]:
            pg["tile"] = k
            if x >= y:          # die erste Meldung einer neuen Kachel trägt noch den Stand der vorigen
                part = 0.0
        ar = tile_areas(n)
        part = (sum(ar[:k]) + (ar[k] * part if k < n else 0.0)) / sum(ar)
    f = min((pg["done"] + part * y) / pg["total"], 1.0)
    if f - pg["last"] >= 0.004:
        pg["last"] = f
        say("PROGRESS", "%.3f" % f)
    if pg["done"] == 0 and part >= 1.0 and not pg.get("glatt"):      # Hauptbild fertig gerechnet, jetzt nur noch Entrauschen
        pg["glatt"] = True
        say("PHASE", i18n("Bild wird geglättet", "Smoothing image"))

bpy.app.handlers.render_stats.append(report_progress)

def phase(text):
    say("PHASE", text)

def say(tag, payload=""):
    print("@@" + tag + " " + (payload if isinstance(payload, str) else json.dumps(payload)), flush=True)

_KERNEL = [False]

@bpy.app.handlers.persistent
def kernel_watch(*a):
    """Meldet der App, solange Blender die Grafikkarten-Programme lädt (beim ersten Mal je Benutzer dauert das lange)."""
    an = bool(a) and "Loading render kernels" in str(a[0])
    if an != _KERNEL[0]:
        _KERNEL[0] = an
        say("KERNEL", "1" if an else "0")

def hexrgb(h):
    h = h.lstrip("#")
    c = [int(h[i:i + 2], 16) / 255 for i in (0, 2, 4)]
    if len(h) >= 8:   # Deckkraft in der Farbe: zu Weiß mischen (Schwarz wird so zu Grau)
        a = int(h[6:8], 16) / 255
        c = [x * a + (1 - a) for x in c]
    return c

def srgb_to_lin(c):
    return [(x / 12.92 if x <= 0.04045 else ((x + 0.055) / 1.055) ** 2.4) for x in c]

# ---------------------------------------------------------------- Laden
def export_proxy(d, budget=600000):
    """Schreibt jedes Teil als Rohdaten (Dreiecke einzeln, Position + Normale) für die schnelle Ansicht in der App."""
    os.makedirs(d, exist_ok=True)
    S["rot"].rotation_euler = (0, 0, 0)
    bpy.context.view_layer.update()
    for f in os.listdir(d):
        os.remove(os.path.join(d, f))
    total = sum(len(o.data.polygons) for o in S["meshes"])
    ratio = min(1.0, budget / max(total, 1))
    res = []
    for i, o in enumerate(S["meshes"]):
        cache = S.setdefault("proxy_cache", {})       # Dreiecke je Teil in dessen eigenen Koordinaten
        lokal = cache.get(o.name)
        if lokal is None:
            mod = None
            if ratio < 1.0:
                mod = o.modifiers.new("dec", "DECIMATE")
                mod.ratio = ratio
            eo = o.evaluated_get(bpy.context.evaluated_depsgraph_get())
            me = eo.to_mesh()
            me.calc_loop_triangles()
            n3 = len(me.loop_triangles) * 3
            co = np.empty(len(me.vertices) * 3, dtype=np.float32)
            me.vertices.foreach_get("co", co)
            vi = np.empty(n3, dtype=np.int32)
            me.loop_triangles.foreach_get("vertices", vi)
            lokal = cache[o.name] = co.reshape(-1, 3)[vi]
            eo.to_mesh_clear()
            if mod:
                o.modifiers.remove(mod)
        nt = len(lokal) // 3
        if nt:
            M = np.array(o.matrix_world, dtype=np.float32)
            pos = (lokal @ M[:3, :3].T + M[:3, 3]).reshape(-1, 3, 3)
            n = np.cross(pos[:, 1] - pos[:, 0], pos[:, 2] - pos[:, 0])
            n /= np.maximum(np.linalg.norm(n, axis=1, keepdims=True), 1e-12)
            nor = np.repeat(n[:, None, :], 3, axis=1)
            fp = os.path.join(d, "%d.bin" % i)
            with open(fp, "wb") as fh:
                fh.write(pos.astype(np.float32).tobytes())
                fh.write(nor.astype(np.float32).tobytes())
            res.append({"name": o.name, "file": fp, "tris": nt})
    return res

def world_points():
    """Alle Eckpunkte der Körper in Weltkoordinaten. Genauer als bound_box: Dessen Ecken überschätzen die Ausdehnung, sobald das Modell schräg zu den Achsen liegt (Modell schwebt dann über dem Boden)."""
    chunks = []
    for o in S["meshes"]:
        n = len(o.data.vertices)
        if not n:
            continue
        co = np.empty(n * 3, dtype=np.float32)
        o.data.vertices.foreach_get("co", co)
        M = np.array(o.matrix_world, dtype=np.float64)
        chunks.append(co.reshape(-1, 3).astype(np.float64) @ M[:3, :3].T + M[:3, 3])
    return np.concatenate(chunks) if chunks else np.zeros((1, 3))

def hull_points(P, k=500):
    """Wenige Außenpunkte, die die Ausdehnung des Modells für die Kameraeinpassung ausreichend genau beschreiben."""
    rng = np.random.default_rng(7)
    d = rng.normal(size=(k, 3))
    d /= np.linalg.norm(d, axis=1, keepdims=True)
    idx = set(np.argmax(P @ d.T, axis=0).tolist()) | set(np.argmin(P @ d.T, axis=0).tolist())
    for ax in range(3):
        idx.add(int(np.argmax(P[:, ax]))); idx.add(int(np.argmin(P[:, ax])))
    return [Vector(P[i]) for i in sorted(idx)]

def set_orient(m9):
    """Grundausrichtung des Modells (3x3, zeilenweise), danach auf den Boden stellen und mittig setzen."""
    o = S["orient"]
    if m9 and len(m9) == 9:
        o.matrix_basis = Matrix(((m9[0], m9[1], m9[2], 0), (m9[3], m9[4], m9[5], 0),
                                 (m9[6], m9[7], m9[8], 0), (0, 0, 0, 1)))
    else:
        o.matrix_basis = Matrix.Identity(4)
    S["mats"] = {}
    S["decals"] = {}
    S["rot"].rotation_euler = (0, 0, 0)
    S["pivot"].scale = (1, 1, 1)
    S["pivot"].location = (0, 0, 0)
    bpy.context.view_layer.update()
    P = world_points()
    mn = Vector(P.min(axis=0))
    mx = Vector(P.max(axis=0))
    size = max((mx - mn).x, (mx - mn).y, (mx - mn).z)
    S["size_mm"] = size
    k = 1.0 / size
    c = (mn + mx) / 2
    S["pivot"].scale = (k, k, k)
    S["pivot"].location = (-c.x * k, -c.y * k, -mn.z * k)
    bpy.context.view_layer.update()
    S["dim"] = (mx - mn) * k

def merge_by_color(meshes, target):
    """Viele Körper nach Farbe zusammenfassen. Deutlich farbige Teile (nicht Grau/Schwarz/Weiß) und die größten Teile bleiben einzeln,
    der Rest wird je Farbe zu 'Kleinteile_n' vereint (höchstens 12 Gruppen). Ergebnis: höchstens 'target' Körper."""
    sc = bpy.context.scene
    def col_of(o):
        m = o.material_slots[0].material if o.material_slots and o.material_slots[0].material else None
        return tuple(m.diffuse_color[:3]) if m is not None else None
    def bunt(c):
        if not c:
            return False
        mx, mn = max(c), min(c)
        return mx > 0.08 and (mx - mn) / mx > 0.25
    cols = {o.name: col_of(o) for o in meshes}
    size = {o.name: o.dimensions.length for o in meshes}
    slots = max(target - 12, 4)
    colored = sorted([o for o in meshes if bunt(cols[o.name])], key=lambda o: -size[o.name])[:max(slots * 2 // 3, 1)]
    keep = set(o.name for o in colored)
    for o in sorted(meshes, key=lambda o: -size[o.name]):
        if len(keep) >= slots:
            break
        keep.add(o.name)
    merged = {}
    for o in meshes:
        if o.name in keep:
            continue
        c = cols[o.name] or (0.8, 0.8, 0.8)
        merged.setdefault(tuple(round(v * 8) for v in c), []).append(o)
    keys = sorted(merged, key=lambda k: -len(merged[k]))
    if len(keys) > 12:
        rest = [o for k in keys[11:] for o in merged[k]]
        keys = keys[:11]
        merged = {k: merged[k] for k in keys}
        merged["rest"] = rest
        keys.append("rest")
    for n, k in enumerate(keys, 1):
        items = merged[k]
        mat0 = items[0].material_slots[0].material if items[0].material_slots else None
        bpy.ops.object.select_all(action="DESELECT")
        for o in items:
            o.select_set(True)
        bpy.context.view_layer.objects.active = items[0]
        if len(items) > 1:
            bpy.ops.object.join()
        jo = bpy.context.view_layer.objects.active
        jo.data.polygons.foreach_set("material_index", [0] * len(jo.data.polygons))
        jo.data.materials.clear()
        if mat0 is not None:
            jo.data.materials.append(mat0)
        jo.name = i18n("Kleinteile_%d", "Small_parts_%d") % n
        jo.data.name = jo.name
    return [o for o in sc.objects if o.type == "MESH"]

def bake():
    """Fertig aufbereitetes Modell (zusammengefügt, getrennt, umbenannt) für die Projektdatei schreiben.
    Damit muss beim Öffnen nichts neu eingelesen werden, bei STEP spart das Minuten."""
    path = S.get("bake")
    if not path:
        return
    try:
        if os.path.exists(path):
            os.remove(path)       # lieber gar keine Fassung als eine veraltete
        inv = S["orient"].matrix_world.inverted()
        objs, netze = [], []
        for i, o in enumerate(S["meshes"]):
            me = o.data.copy()
            orig = S["orig"].get(o.name, [])
            basis = next((int(D["orig_mi"][0]) for D in S["decals"].values() if D["o"] == o and len(D["orig_mi"])), 0)
            if len(me.polygons):       # Aufkleber-Plätze zurücksetzen, die Aufkleber kommen beim Öffnen neu dazu
                mi = np.empty(len(me.polygons), dtype=np.int32)
                me.polygons.foreach_get("material_index", mi)
                mi[mi >= max(len(orig), 1)] = basis
                me.polygons.foreach_set("material_index", mi)
            while len(me.materials) > len(orig):
                me.materials.pop(index=len(me.materials) - 1)
            for k, m in enumerate(orig):          # Farben aus der Datei statt der Vorschaumaterialien
                if k < len(me.materials):
                    me.materials[k] = m
            n = bpy.data.objects.new("rs_bake_%d" % i, me)
            n.matrix_basis = inv @ o.matrix_world
            n["rs_ord"] = i
            n["rs_name"] = o.name
            lokal = S.get("proxy_cache", {}).get(o.name)
            if lokal is not None and len(lokal):
                n["rs_proxy"] = lokal.astype(np.float32).tobytes()      # drehbare Ansicht gleich mitgeben
            objs.append(n)
            netze.append(me)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".neu"
        bpy.data.libraries.write(tmp, set(objs), fake_user=True, compress=True)
        for n in objs:
            bpy.data.objects.remove(n)
        for me in netze:
            bpy.data.meshes.remove(me)
        os.replace(tmp, path)
    except Exception as e:
        say("WARN", i18n("Aufbereitetes Modell: %s", "Prepared model: %s") % e)

def load_prepared(path):
    """Das von bake() geschriebene Modell laden: nur Netze anhängen, nichts aus der Datei ausführen."""
    with bpy.data.libraries.load(path, link=False) as (src, dst):
        dst.objects = list(src.objects)
    objs = sorted([o for o in dst.objects if o is not None and o.type == "MESH"], key=lambda o: o.get("rs_ord", 0))
    for o in objs:
        bpy.context.scene.collection.objects.link(o)
    for o in objs:
        o.name = o.get("rs_name", o.name)
        o.data.name = o.name
        roh = o.get("rs_proxy")
        if roh:
            S["proxy_cache"][o.name] = np.frombuffer(bytes(roh), dtype=np.float32).reshape(-1, 3)
    bpy.context.view_layer.update()

def load_3mf(path):
    """3MF (3D-Druck) lesen: ein ZIP mit XML. Jedes Teil wird ein eigenes Objekt, Maße in Millimetern, Lage wie auf der Druckplatte.
    Modifikatoren, Aussparungen und Stützen aus PrusaSlicer und Bambu/Orca werden nicht mitgeladen."""
    import zipfile, posixpath
    import xml.etree.ElementTree as ET
    def tag(e):
        return e.tag.rsplit("}", 1)[-1]
    def kids(e, name):
        return [c for c in e if tag(c) == name] if e is not None else []
    def kid(e, name):
        return next(iter(kids(e, name)), None)
    def attr(e, name):
        return next((v for k, v in e.attrib.items() if k.rsplit("}", 1)[-1] == name), None)
    def matrix(s):
        v = [float(x) for x in (s or "").split()]
        if len(v) != 12:
            return np.identity(4)
        m = np.identity(4)
        m[:3, :3] = np.array(v[:9]).reshape(3, 3).T
        m[:3, 3] = v[9:]
        return m
    def clean(name):
        n = (name or "").strip()
        if n.lower().endswith((".stl", ".obj", ".step", ".stp", ".3mf", ".amf", ".ply")):
            n = n.rsplit(".", 1)[0]
        return n.replace(".", "_")[:50]
    try:
        z = zipfile.ZipFile(path)
    except zipfile.BadZipFile:
        raise RuntimeError(i18n("Die 3MF-Datei ist beschädigt", "The 3MF file is damaged"))
    with z:
        files = {n.lstrip("/").lower(): n for n in z.namelist()}
        def xml(part):
            n = files.get(part.lstrip("/").lower())
            return ET.fromstring(z.read(n)) if n else None
        start = "3D/3dmodel.model"
        rels = xml("_rels/.rels")
        for r in (rels if rels is not None else []):
            if (r.get("Type") or "").endswith("/3dmodel"):
                start = r.get("Target") or start
        start = start.lstrip("/")
        models = {}
        def model(part):
            if part not in models:
                root = xml(part)
                if root is None:
                    raise RuntimeError(i18n("In der 3MF-Datei fehlt ein Teil: ", "A part is missing in the 3MF file: ") + posixpath.basename(part))
                objs = {o.get("id"): o for o in kids(kid(root, "resources"), "object")}
                models[part] = (root, objs)
            return models[part]
        root = model(start)[0]
        unit = {"micron": 0.001, "millimeter": 1.0, "centimeter": 10.0, "inch": 25.4, "foot": 304.8, "meter": 1000.0}.get(root.get("unit") or "millimeter", 1.0)
        # Namen und Teile-Arten aus den Slicer-Beilagen
        prusa, bambu = {}, {}
        cfg = xml("Metadata/Slic3r_PE_model.config")
        for o in kids(cfg, "object"):
            meta = {m.get("key"): m.get("value") for m in kids(o, "metadata") if m.get("type") == "object"}
            vols = []
            for v in kids(o, "volume"):
                md = {m.get("key"): m.get("value") for m in kids(v, "metadata")}
                vols.append((int(v.get("firstid")), int(v.get("lastid")), md.get("name"),
                             md.get("volume_type", "ModelPart") == "ModelPart" and md.get("modifier") != "1"))
            prusa[o.get("id")] = (meta.get("name"), vols)
        cfg = xml("Metadata/model_settings.config")
        for o in kids(cfg, "object"):
            meta = {m.get("key"): m.get("value") for m in kids(o, "metadata")}
            parts = {p.get("id"): ({m.get("key"): m.get("value") for m in kids(p, "metadata")}.get("name"),
                                   p.get("subtype", "normal_part") == "normal_part") for p in kids(o, "part")}
            bambu[o.get("id")] = (meta.get("name"), parts)
        found = []          # (Name, Punkte, Dreiecke)
        def collect(part, oid, m, name, top, depth=0):
            o = model(part)[1].get(oid)
            if o is None or depth > 16 or o.get("type", "model") in ("support", "other"):
                return
            name = o.get("name") or name
            mesh = kid(o, "mesh")
            if mesh is not None:
                pts = np.array([(float(v.get("x")), float(v.get("y")), float(v.get("z"))) for v in kids(kid(mesh, "vertices"), "vertex")])
                tris = np.array([(int(t.get("v1")), int(t.get("v2")), int(t.get("v3"))) for t in kids(kid(mesh, "triangles"), "triangle")], dtype=np.int64)
                if not len(pts) or not len(tris):
                    return
                pts = (pts @ m[:3, :3].T + m[:3, 3]) * unit
                if np.linalg.det(m[:3, :3]) < 0:        # gespiegelt: Flächen wieder nach außen drehen
                    tris = tris[:, ::-1]
                vols = prusa.get(oid, (None, []))[1] if part == start else []
                if not vols:
                    found.append((name, pts, tris))
                    return
                for first, last, vname, normal in vols:
                    if not normal:
                        continue
                    t = tris[first:last + 1]
                    used, inv = np.unique(t.ravel(), return_inverse=True)
                    if len(used):
                        found.append((vname if len(vols) > 1 and vname else name, pts[used], inv.reshape(-1, 3)))
                return
            for c in kids(kid(o, "components"), "component"):
                sub = bambu.get(top, (None, {}))[1].get(c.get("objectid"))
                if sub and not sub[1]:
                    continue
                p = (attr(c, "path") or part).lstrip("/")
                collect(p, c.get("objectid"), m @ matrix(c.get("transform")), (sub and sub[0]) or name, top, depth + 1)
                if sum(len(f[1]) for f in found) > 20_000_000:
                    raise RuntimeError(i18n("Die 3MF-Datei ist zu groß", "The 3MF file is too large"))
        for it in kids(kid(root, "build"), "item"):
            oid = it.get("objectid")
            name = prusa.get(oid, (None,))[0] or bambu.get(oid, (None,))[0]
            collect((attr(it, "path") or start).lstrip("/"), oid, matrix(it.get("transform")), name, oid)
    taken = set()
    stem = clean(os.path.splitext(os.path.basename(path))[0]) or i18n("Teil", "Part")
    for name, pts, tris in found:
        base = clean(name) or stem
        n, i = base, 1
        while n in taken:
            i += 1
            n = "%s %d" % (base, i)
        taken.add(n)
        me = bpy.data.meshes.new(n)
        me.from_pydata(pts.tolist(), [], tris.tolist())
        me.validate()
        me.update()
        bpy.context.scene.collection.objects.link(bpy.data.objects.new(n, me))
    bpy.context.view_layer.update()

def load(path, split, orient_matrix=None, faces=None, merge_target=0, merges=None, renames=None):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    sc = bpy.context.scene
    S["proxy_cache"] = {}
    ext = os.path.splitext(path)[1].lower()
    if ext == ".blend":
        load_prepared(path)
    elif ext in (".glb", ".gltf"):
        bpy.ops.import_scene.gltf(filepath=path)
    elif ext == ".obj":
        bpy.ops.wm.obj_import(filepath=path, use_split_objects=True, use_split_groups=True)
    elif ext == ".stl":
        bpy.ops.wm.stl_import(filepath=path)
    elif ext == ".3mf":
        load_3mf(path)
    else:
        raise RuntimeError(i18n("Format nicht unterstützt: ", "Unsupported format: ") + ext)
    meshes = [o for o in sc.objects if o.type == "MESH"]
    if not meshes:
        raise RuntimeError(i18n("Keine Geometrie in der Datei", "No geometry in the file"))
    if split:
        S["proxy_cache"] = {}
        for o in list(meshes):
            if len(o.data.polygons) < 4:
                continue
            bpy.ops.object.select_all(action="DESELECT")
            bpy.context.view_layer.objects.active = o
            o.select_set(True)
            before = set(sc.objects)
            dims = o.dimensions
            thr = max(dims.x, dims.y, dims.z, 1e-6) * 1e-6
            bpy.ops.object.mode_set(mode="EDIT")
            bpy.ops.mesh.select_all(action="SELECT")
            bpy.ops.mesh.remove_doubles(threshold=thr)
            bpy.ops.mesh.separate(type="LOOSE")
            bpy.ops.object.mode_set(mode="OBJECT")
            parts = [x for x in sc.objects if x not in before] + [o]
            if len(parts) > 1:
                parts.sort(key=lambda p: (round(p.matrix_world.translation.x, 4), p.name))
                base = o.name.split(".")[0]
                for i, p in enumerate(parts):
                    p.name = "%s Teil %d" % (base, i + 1)
        meshes = [o for o in sc.objects if o.type == "MESH"]
    n_before = len(meshes)
    S["merge_info"] = {"before": n_before, "after": n_before, "forced": False, "done": False}
    if n_before > 400 or (merge_target and n_before > merge_target):
        forced = n_before > 400 and not merge_target
        meshes = merge_by_color(meshes, merge_target if merge_target else 380)
        S["merge_info"] = {"before": n_before, "after": len(meshes), "forced": forced, "done": True}
    if len(meshes) > 400:
        raise RuntimeError(i18n("%d Objekte sind zu viele", "%d objects are too many") % len(meshes))
    # Namen eindeutig und ohne Punkt-Nummern lassen, wie Blender sie vergibt
    S["orig"] = {}
    S["decals"] = {}
    for o in meshes:
        S["orig"][o.name] = [s.material for s in o.material_slots]
    # glatt schattieren, Kanten über 30 Grad bleiben hart
    bpy.ops.object.select_all(action="DESELECT")
    for o in meshes:
        o.select_set(True)
    bpy.context.view_layer.objects.active = meshes[0]
    if ext != ".blend":      # das aufbereitete Modell ist schon geglättet
        try:
            bpy.ops.object.shade_smooth_by_angle(angle=math.radians(30))
        except Exception:
            bpy.ops.object.shade_smooth()
    # Rahmen: rot (Drehung um Z) > pivot (Maßstab, Position) > orient (Grundausrichtung) > Objekte
    rot = bpy.data.objects.new("rot", None)
    pivot = bpy.data.objects.new("pivot", None)
    orient = bpy.data.objects.new("orient", None)
    for e in (rot, pivot, orient):
        sc.collection.objects.link(e)
    pivot.parent = rot
    orient.parent = pivot
    for o in sc.objects:
        if o.parent is None and o not in (rot, pivot, orient):
            o.parent = orient
    S["meshes"], S["rot"], S["pivot"], S["orient"] = meshes, rot, pivot, orient
    for m_ in meshes:   # Ausrichtung und Mitte je Körper für das Material (gebürstete Metalle richten sich nach der Modellansicht)
        Rm = m_.matrix_world.to_3x3().normalized()
        e = Rm.to_euler("XYZ")
        for k, v in zip(("rx", "ry", "rz"), e):
            m_[k] = float(v)
        bb = [Rm @ Vector(c) for c in m_.bound_box]
        for ax, k in enumerate(("cx", "cy", "cz")):
            m_[k] = float((max(v[ax] for v in bb) + min(v[ax] for v in bb)) / 2.0)
    set_orient(orient_matrix)
    S["unit_m"] = 0.001 if S["size_mm"] > 3 else 1.0   # Modelleinheit in Metern (CAD-Programme exportieren meist in mm)
    # Boden (Schattenfänger) und Kamera
    bpy.ops.mesh.primitive_plane_add(size=80, location=(0, 0, 0))
    fl = bpy.context.object
    fl.name = "floor"
    fl.is_shadow_catcher = True
    S["floor"] = fl
    S["cove_obj"] = None
    S["fill_obj"] = None
    S["studio_objs"] = []
    cd = bpy.data.cameras.new("cam")
    cam = bpy.data.objects.new("cam", cd)
    sc.collection.objects.link(cam)
    sc.camera = cam
    S["cam"] = cam
    sc.render.film_transparent = True
    S["mats"] = {}
    # Umbenannte Objekte zuerst (Flächen und Zusammengefügtes nennen schon die neuen Namen); über Zwischennamen, damit auch Tausch geht
    by = {m.name: m for m in S["meshes"]}
    neu = [(by[a], a, b, S["orig"].pop(a, []), S.get("proxy_cache", {}).pop(a, None)) for a, b in (renames or {}).items() if a in by]
    for i, (o, *_) in enumerate(neu):
        o.name = "rs_um_%d" % i
    for o, alt, name, orig, lokal in neu:
        o.name = name
        o.data.name = name
        S["orig"][o.name] = orig
        if lokal is not None:
            S["proxy_cache"][o.name] = lokal
    # Abgetrennte Flächen und zusammengefügte Teile in der richtigen Reihenfolge wiederherstellen
    offen = list(faces or [])
    def flaechen():
        weiter = True
        while weiter:
            weiter = False
            for fg in list(offen):
                if any(m.name == fg["body"] for m in S["meshes"]):
                    offen.remove(fg)
                    weiter = True
                    try:
                        face_split(fg["body"], fg["point"], fg["name"], bool(fg.get("smooth")), bool(fg.get("ring")))
                    except Exception as e:
                        say("WARN", i18n("Fläche %s: %s", "Face %s: %s") % (fg.get("name"), e))
    for mg in (merges or []):
        flaechen()
        try:
            merge_bodies(mg["parts"], mg["name"])
        except Exception as e:
            say("WARN", i18n("Zusammenfügen %s: %s", "Joining %s: %s") % (mg.get("name"), e))
    flaechen()
    return describe_bodies()

def describe_bodies():
    out = []
    for o in S["meshes"]:
        col = None
        m = S["orig"][o.name][0] if S["orig"][o.name] else None
        # Genau 0,8 Grau ist Blenders Platzhalter (z. B. fehlende Materialdatei): zählt als "keine Farbe"
        if m is not None and not all(abs(x - 0.8) < 0.001 for x in m.diffuse_color[:3]):
            col = "#%02x%02x%02x" % tuple(int(max(0, min(1, x)) * 255) for x in m.diffuse_color[:3])
        out.append({"name": o.name, "tris": len(o.data.polygons), "color": col,
                    "material": m.name if m else None})
    return out

def face_region(o, p_local, smooth, ring=False):
    """Zusammenhängende Fläche unter dem Punkt: eben (Knick unter 2 Grad, gleiche Ebene) oder mit Rundung (Knick je Schritt unter 15 Grad)."""
    ok, loc, nrm, fi = o.closest_point_on_mesh(Vector(p_local))
    if not ok:
        raise RuntimeError(i18n("Keine Fläche gefunden", "No face found"))
    bm = bmesh.new()
    bm.from_mesh(o.data)
    bm.faces.ensure_lookup_table()
    bm.normal_update()
    F = bm.faces
    n0 = F[fi].normal.copy()
    c0 = F[fi].calc_center_median()
    tol = max(max(o.dimensions), 1e-9) * 0.002
    # Nachbarschaft über gemeinsame Kanten nach Lage der Ecken (OBJ-Dateien haben oft ungeschweißte Ecken)
    q = max(max(o.dimensions), 1e-9) * 1e-5
    def vk(v):
        c = v.co
        return (round(c.x / q), round(c.y / q), round(c.z / q))
    edge_faces = {}
    edge_vec = {}
    for f in F:
        ks = [vk(v) for v in f.verts]
        for i in range(len(ks)):
            a_, b_ = ks[i], ks[(i + 1) % len(ks)]
            key = (a_, b_) if a_ < b_ else (b_, a_)
            edge_faces.setdefault(key, []).append(f.index)
            edge_vec[key] = f.verts[(i + 1) % len(ks)].co - f.verts[i].co
    nbrs = [[] for _ in range(len(F))]
    for fl in edge_faces.values():
        if len(fl) >= 2:
            for x in fl:
                for y in fl:
                    if x != y:
                        nbrs[x].append(y)
    if ring:
        # Ganzer Umfang: erst die ebene Fläche unter dem Punkt, an ihren Rändern zu den Nachbarn mit 3 bis 45 Grad Knick
        # zeigen die Kanten die Achse der Rundung. Dann wächst die Auswahl um alle Flächen, deren Normale senkrecht zur Achse steht.
        flat = {fi}
        fst = [fi]
        while fst:
            f = F[fst.pop()]
            for gi in nbrs[f.index]:
                if gi in flat:
                    continue
                g = F[gi]
                if g.normal.dot(n0) > 0.9995 and abs((g.calc_center_median() - c0).dot(n0)) <= tol:
                    flat.add(gi)
                    fst.append(gi)
        votes = []
        for key, fl in edge_faces.items():
            if len(fl) == 2 and ((fl[0] in flat) != (fl[1] in flat)):
                d = F[fl[0]].normal.dot(F[fl[1]].normal)
                if 0.7071 < d < 0.9986:
                    v = edge_vec[key]
                    L = v.length
                    if L > 1e-12:
                        votes.append((v / L, L))
        # Kandidaten für die Achse: Richtungen der Knickkanten, nach Kantenlänge gewichtet (bis zu 4 verschiedene).
        # Kanten einer Fase am Rand liegen tangential und würden die Auswahl überallhin wachsen lassen. Deshalb wird jede
        # Richtung ausprobiert: gilt die kleinste Auswahl, die größer als die ebene Fläche ist und nicht ausufert.
        cands = []
        for v, L in votes:
            for c_ in cands:
                if abs(v.dot(c_[0])) > 0.98:
                    c_[1] += L
                    break
            else:
                cands.append([v, L])
        cands.sort(key=lambda c_: -c_[1])
        cap = max(2000, len(F) // 4)
        best = None
        best_ax = None
        flat_verts = [v for fx in flat for v in F[fx].verts]

        def grow_ring(axv, band_mul):
            """Auswahl um die Achse: Normalen senkrecht zur Achse, Höhenband entlang der Achse. Gibt (Menge, ausgeufert) zurück."""
            pr = [v.co.dot(axv) for v in flat_verts]
            a_mid = c0.dot(axv)
            band = ((max(pr) - min(pr)) * 0.6 + tol * 4) * band_mul
            seen = {fi}
            stack = [fi]
            while stack:
                f = F[stack.pop()]
                for gi in nbrs[f.index]:
                    if gi in seen:
                        continue
                    g = F[gi]
                    if abs(g.normal.dot(axv)) < 0.4 and abs(g.calc_center_median().dot(axv) - a_mid) <= band:
                        seen.add(gi)
                        stack.append(gi)
                        if len(seen) > cap:
                            return seen, True
            return seen, False

        def refine(axv):
            """Achse nachbessern: Richtung, zu der die Flächennormalen der Auswahl am besten senkrecht stehen."""
            for _ in range(2):
                reg, leak = grow_ring(axv, 3.0)
                if leak or len(reg) < 6:
                    return axv
                N = np.zeros((3, 3))
                for gi in reg:
                    n = F[gi].normal
                    nv = np.array([n.x, n.y, n.z])
                    N += np.outer(nv, nv)
                w, V = np.linalg.eigh(N)
                v0 = V[:, 0]
                new = Vector((float(v0[0]), float(v0[1]), float(v0[2])))
                if new.dot(axv) < 0:
                    new = -new
                axv = new
            return axv

        for axv, _w in cands[:4]:
            axv = refine(axv)
            seen, leak = grow_ring(axv, 1.0)
            if not leak and len(seen) > len(flat) and (best is None or len(seen) < len(best)):
                best, best_ax = seen, axv
        if best is not None:
            # Die ganze Rundung mitnehmen: weich anschließende Flächen um dieselbe Achse, ohne Höhenband
            # (bei langen Hülsen deckte das Band je nach Klickpunkt nur einen Teil ab)
            rund = {fi}
            stack = [fi]
            while stack and len(rund) <= cap:
                f = F[stack.pop()]
                for gi in nbrs[f.index]:
                    if gi not in rund and abs(F[gi].normal.dot(best_ax)) < 0.4 and f.normal.dot(F[gi].normal) > 0.866:
                        rund.add(gi)
                        stack.append(gi)
            if len(rund) <= cap:
                best |= rund
            total = len(F)
            bm.free()
            return list(loc), sorted(best), total
        smooth = True          # keine Rundung erkennbar: wie "Mit Rundung"
    seen = {fi}
    stack = [fi]
    while stack:
        f = F[stack.pop()]
        for gi in nbrs[f.index]:
            if gi in seen:
                continue
            g = F[gi]
            if smooth:
                good = f.normal.dot(g.normal) > 0.9659
            else:
                good = g.normal.dot(n0) > 0.9995 and abs((g.calc_center_median() - c0).dot(n0)) <= tol
            if good:
                seen.add(gi)
                stack.append(gi)
    total = len(F)
    bm.free()
    return list(loc), sorted(seen), total

def face_split(body, p_local, name, smooth, ring=False):
    """Trennt die Fläche unter dem Punkt als eigenen Körper ab. Gibt den Punkt auf der Fläche (Körperkoordinaten) zurück."""
    o = next((m for m in S["meshes"] if m.name == body), None)
    if o is None:
        raise RuntimeError(i18n("Objekt nicht gefunden: ", "Object not found: ") + body)
    loc, region, total = face_region(o, p_local, smooth, ring)
    if len(region) >= total:
        raise RuntimeError(i18n("Das ist schon die ganze Fläche des Objekts, es bleibt nichts zum Abtrennen.", "This is already the whole surface of the object, nothing is left to separate."))
    sc = bpy.context.scene
    bpy.ops.object.select_all(action="DESELECT")
    bpy.context.view_layer.objects.active = o
    o.select_set(True)
    before = set(sc.objects)
    bpy.ops.object.mode_set(mode="EDIT")
    bpy.context.tool_settings.mesh_select_mode = (False, False, True)
    bpy.ops.mesh.select_all(action="DESELECT")
    bm2 = bmesh.from_edit_mesh(o.data)
    bm2.faces.ensure_lookup_table()
    for i in region:
        bm2.faces[i].select_set(True)
    bmesh.update_edit_mesh(o.data)
    bpy.ops.mesh.separate(type="SELECTED")
    bpy.ops.object.mode_set(mode="OBJECT")
    for n_ in (o.name, name):
        S.get("proxy_cache", {}).pop(n_, None)
    new = [x for x in sc.objects if x not in before and x.type == "MESH"]
    if not new:
        raise RuntimeError(i18n("Abtrennen ist fehlgeschlagen", "Separating failed"))
    n = new[0]
    n.name = name
    n.data.name = name
    n.parent = o.parent
    n.matrix_parent_inverse = o.matrix_parent_inverse.copy()
    for k in ("rx", "ry", "rz", "cx", "cy", "cz"):
        if k in o:
            n[k] = o[k]
    S["orig"][name] = list(S["orig"].get(o.name, []))
    i = S["meshes"].index(o)
    S["meshes"].insert(i + 1, n)
    S["mats"] = {}
    return loc

def merge_bodies(parts, name):
    """Mehrere Körper zu einem zusammenfügen (Rechtsklick in der Liste). Der erste in "parts" bestimmt Lage und Koordinaten."""
    by = {m.name: m for m in S["meshes"]}
    obs = [by[n] for n in parts if n in by]
    if len(obs) < 2:
        raise RuntimeError(i18n("Nichts zum Zusammenfügen", "Nothing to join"))
    if name in by and name not in parts:      # ein eingehendes Teil darf seinen Namen ans Ganze weitergeben
        raise RuntimeError(i18n("Den Namen gibt es schon: ", "This name already exists: ") + name)
    target = obs[0]
    orig = list(S["orig"].get(target.name, []))
    bpy.ops.object.select_all(action="DESELECT")
    for o in obs:
        for md in [m for m in o.modifiers if m.name in ("rs_relief", "rs_decalxfer", "rs_reliefuv")]:
            o.modifiers.remove(md)
        for slot, m in zip(o.material_slots, S["orig"].get(o.name, [])):     # Vorschaumaterial raus, Farbe aus der Datei zurück
            slot.material = m
        o.select_set(True)
    bpy.context.view_layer.objects.active = target
    namen = [o.name for o in obs]
    rest = [o for o in S["meshes"] if o not in obs[1:]]
    bpy.ops.object.join()
    S["meshes"] = rest
    for n_ in namen + [name]:
        S.get("proxy_cache", {}).pop(n_, None)
    for n in namen:
        S["orig"].pop(n, None)
    target.name = name
    target.data.name = name
    S["orig"][name] = orig
    if "rs_uv_done" in target:
        del target["rs_uv_done"]          # Texturkoordinaten für das neue Netz neu anlegen
    bpy.context.view_layer.update()
    Rm = target.matrix_world.to_3x3().normalized()
    bb = [Rm @ Vector(c) for c in target.bound_box]
    for ax, k in enumerate(("cx", "cy", "cz")):
        target[k] = float((max(v[ax] for v in bb) + min(v[ax] for v in bb)) / 2.0)
    S["mats"] = {}
    S.pop("cache", None)

# ---------------------------------------------------------------- Material
METALS = {
    "copper": ([0.955, 0.638, 0.538], 0.18), "gold": ([1.0, 0.766, 0.336], 0.15),
    "brass": ([0.910, 0.778, 0.423], 0.2), "aluminium": ([0.913, 0.922, 0.924], 0.28),
    "steel": ([0.52, 0.51, 0.50], 0.3), "silver": ([0.972, 0.960, 0.915], 0.08), "chrome": ([0.95, 0.95, 0.95], 0.03),
    "brushed": ([0.56, 0.55, 0.54], 0.32), "brushed_alu": ([0.90, 0.91, 0.92], 0.3),
    "black_anodized": ([0.04, 0.04, 0.045], 0.35),
    "blasted_steel": ([0.46, 0.455, 0.45], 0.52), "blasted_alu": ([0.84, 0.85, 0.86], 0.5),
    "iron": ([0.30, 0.28, 0.265], 0.45), "galvanized": ([0.66, 0.69, 0.72], 0.36),
}

def ensure_uv(o):
    """Würfelprojektion als eigene UV-Ebene: 1 UV-Einheit = 1 Modelleinheit."""
    if o.get("rs_uv_done"):
        return
    me = o.data
    layer = me.uv_layers.get("rs_uv") or me.uv_layers.new(name="rs_uv")
    me.uv_layers.active = layer
    bpy.ops.object.select_all(action="DESELECT")
    bpy.context.view_layer.objects.active = o
    o.select_set(True)
    bpy.ops.object.mode_set(mode="EDIT")
    bpy.ops.mesh.select_all(action="SELECT")
    # Seitenverhältnis NICHT anpassen: sonst richtet sich Blender nach einem Aufkleberbild auf dem Teil und zieht die Struktur in Streifen
    bpy.ops.uv.cube_project(cube_size=1.0, scale_to_bounds=False, correct_aspect=False)
    bpy.ops.object.mode_set(mode="OBJECT")
    o["rs_uv_done"] = True

def build_tex_material(spec):
    t = spec["tex"]
    maps = t["maps"]
    mult = float(spec.get("tex_scale", 1.0))
    ex = spec.get("extra") or {}
    tune = [float(ex.get(k, d)) for k, d in (("tx_hue", 0.0), ("tx_sat", 1.0), ("tx_val", 1.0), ("tx_con", 1.0))]
    relief = float(ex.get("tx_relief", 0.0)) if "disp" in maps else 0.0
    key = json.dumps([t.get("id"), mult, spec.get("tex_rot", 0), tune, relief])
    if key in S["mats"]:
        return S["mats"][key]
    m = bpy.data.materials.new("tex_" + str(t.get("id")))
    m.use_nodes = True
    nt = m.node_tree
    b = nt.nodes["Principled BSDF"]
    tile_units = max(float(t.get("size_m", 1.0)) / S.get("unit_m", 0.001), 1e-6)
    uvn = nt.nodes.new("ShaderNodeUVMap")
    uvn.uv_map = "rs_uv"
    mp = nt.nodes.new("ShaderNodeMapping")
    sc_ = mult / tile_units
    mp.inputs["Scale"].default_value = (sc_, sc_, sc_)
    mp.inputs["Rotation"].default_value[2] = math.radians(float(spec.get("tex_rot", 0)))
    nt.links.new(uvn.outputs["UV"], mp.inputs["Vector"])
    def img(name, nonc):
        n = nt.nodes.new("ShaderNodeTexImage")
        n.image = bpy.data.images.load(maps[name], check_existing=True)
        n.image.colorspace_settings.name = "Non-Color" if nonc else "sRGB"
        n.extension = "REPEAT"
        nt.links.new(mp.outputs["Vector"], n.inputs["Vector"])
        return n
    col = img("color", False)
    out_col = col.outputs["Color"]
    if "ao" in maps:
        ao = img("ao", True)
        mix = nt.nodes.new("ShaderNodeMix")
        mix.data_type = "RGBA"
        mix.blend_type = "MULTIPLY"
        mix.inputs["Factor"].default_value = 0.8
        nt.links.new(col.outputs["Color"], mix.inputs["A"])
        nt.links.new(ao.outputs["Color"], mix.inputs["B"])
        out_col = mix.outputs["Result"]
    # Farbton, Sättigung, Helligkeit, Kontrast der Textur (wie in Photoshop)
    hue, sat, val, con = tune
    if abs(hue) > 0.01 or abs(sat - 1) > 0.005 or abs(val - 1) > 0.005:
        hs = nt.nodes.new("ShaderNodeHueSaturation")
        hs.inputs["Hue"].default_value = 0.5 + hue / 360.0
        hs.inputs["Saturation"].default_value = sat
        hs.inputs["Value"].default_value = val
        nt.links.new(out_col, hs.inputs["Color"])
        out_col = hs.outputs["Color"]
    if abs(con - 1) > 0.005:
        bc = nt.nodes.new("ShaderNodeBrightContrast")
        bc.inputs["Contrast"].default_value = (con - 1.0)
        nt.links.new(out_col, bc.inputs["Color"])
        out_col = bc.outputs["Color"]
    nt.links.new(out_col, b.inputs["Base Color"])
    if "rough" in maps:
        nt.links.new(img("rough", True).outputs["Color"], b.inputs["Roughness"])
    if "metal" in maps:
        nt.links.new(img("metal", True).outputs["Color"], b.inputs["Metallic"])
    if "normal" in maps:
        nm = nt.nodes.new("ShaderNodeNormalMap")
        nm.uv_map = "rs_uv"
        nt.links.new(img("normal", True).outputs["Color"], nm.inputs["Color"])
        nt.links.new(nm.outputs["Normal"], b.inputs["Normal"])
    if relief > 0:
        # echte Verschiebung der Oberfläche; Tiefe in Millimetern, umgerechnet in Modelleinheiten
        dn = nt.nodes.new("ShaderNodeDisplacement")
        hm = img("disp", True)
        lo, hi = height_range(hm.image)      # viele Höhenkarten nutzen nur wenig Grauwerte: auf die eingestellte Tiefe spreizen
        dn.inputs["Midlevel"].default_value = (lo + hi) / 2.0
        dn.inputs["Scale"].default_value = relief / _mmk() / max(hi - lo, 0.05)
        nt.links.new(hm.outputs["Color"], dn.inputs["Height"])
        nt.links.new(dn.outputs["Displacement"], nt.nodes["Material Output"].inputs["Displacement"])
        try:
            m.displacement_method = "DISPLACEMENT"
        except Exception:
            pass
    S["mats"][key] = m
    return m

def lamp_nodes(nt, b, col, stärke):
    """Leuchtendes Material: helle Mitte, satter Rand. Sonst sieht eine Lampe wie angemalt aus und wird bei mehr Stärke nur blass."""
    if stärke <= 0:
        return
    col = list(col[:3])
    lw = nt.nodes.new("ShaderNodeLayerWeight"); lw.inputs["Blend"].default_value = 0.5
    rp = nt.nodes.new("ShaderNodeValToRGB"); e = rp.color_ramp.elements
    e[0].position = 0.0; e[0].color = [min(v * 0.88 + 0.12, 1.0) for v in col] + [1]
    e[1].position = 1.0; e[1].color = [v * 0.3 for v in col] + [1]
    mitte = e.new(0.1); mitte.color = col + [1]      # schon nah an der Mitte die volle Farbe: flache Leuchtfelder bleiben satt
    nt.links.new(lw.outputs["Facing"], rp.inputs["Fac"])
    nt.links.new(rp.outputs["Color"], b.inputs["Emission Color"])
    # Die Kamera sieht eine gedämpfte Stärke (Farbe bleibt), auf die Umgebung wirkt die volle
    sicht = stärke if stärke <= 1.0 else stärke ** 0.35
    lp = nt.nodes.new("ShaderNodeLightPath"); mr = nt.nodes.new("ShaderNodeMapRange")
    mr.inputs["To Min"].default_value = stärke; mr.inputs["To Max"].default_value = sicht
    nt.links.new(lp.outputs["Is Camera Ray"], mr.inputs["Value"])
    nt.links.new(mr.outputs["Result"], b.inputs["Emission Strength"])
    nt_mat = next((m for m in bpy.data.materials if m.node_tree == nt), None)
    if nt_mat is not None:
        nt_mat["lamp"] = stärke

def build_material(spec):
    if spec.get("preset") == "tex" and spec.get("tex"):
        return build_tex_material(spec)
    p = spec.get("preset", "plastic_gloss")
    col = spec.get("color")
    rough = spec.get("roughness")
    extra = spec.get("extra") or {}
    key = json.dumps([p, col, rough, extra], sort_keys=True)
    if key in S["mats"]:
        return S["mats"][key]
    m = bpy.data.materials.new("m_" + p)
    m.use_nodes = True
    nt = m.node_tree
    b = nt.nodes["Principled BSDF"]
    base = srgb_to_lin(hexrgb(col)) if col else None
    def setv(name, v):
        if name in b.inputs:
            b.inputs[name].default_value = v
    # Je matter der Regler steht, desto weniger darf der glatte Klarlack die Rauheit überdecken
    fade_r = 0.0 if rough is None else min(max((rough - 0.3) / 0.7, 0.0), 1.0)
    fade = 1.0 - 0.9 * fade_r
    if p in METALS:
        c, r = METALS[p]
        if base is not None:
            k_ = min(max(float(extra.get("tint", 1.0)), 0.0), 1.0)   # Stärke der eigenen Tönung: 0 = Originalmetall, 1 = gewählte Farbe
            base = [c[i] * (1.0 - k_) + base[i] * k_ for i in range(3)]
        setv("Base Color", (base or c) + [1])
        setv("Metallic", 1.0)
        setv("Roughness", r if rough is None else rough)
        if p == "galvanized":
            add_grain(nt, b, r if rough is None else rough, base or c, 0.007 * float(extra.get("struct_scale", 1.0)), 0.22, 0.35, "VORONOI")
        elif p == "iron":
            add_grain(nt, b, r if rough is None else rough, base or c, 0.012 * float(extra.get("struct_scale", 1.0)), 0.2, 0.3, "NOISE")
        if p in ("blasted_steel", "blasted_alu") and not extra.get("bump_kind") and float(extra.get("bump", 0.25)) > 0:
            add_bump(nt, b, "sand", float(extra.get("bump", 0.25)), float(extra.get("struct_scale", 1.0)))      # feine Körnung vom Sandstrahlen
        if p in ("brushed", "brushed_alu"):
            add_brushed(nt, b, r if rough is None else rough, base or c, extra)
    elif p == "emissive":
        # Selbstleuchtend (LED, Neonröhre): die Farbe strahlt selbst, die Oberfläche darunter spielt kaum eine Rolle
        c_ = base or srgb_to_lin(hexrgb("#FFE2B0"))
        setv("Base Color", [v * 0.15 for v in c_] + [1])
        setv("Roughness", 0.5)
        setv("Specular IOR Level", 0.2)
        lamp_nodes(nt, b, c_, float(extra.get("glow", 4.0)))
    elif p in ("lacquer", "plastic_gloss"):
        c_ = base or ([0.75, 0.08, 0.06] if p == "lacquer" else [0.8, 0.8, 0.8])
        # Sehr helle Farben eine Spur dunkler: sonst hat die Spiegelung auf Weiß keinen Platz mehr, heller zu werden
        hell = 0.2126 * c_[0] + 0.7152 * c_[1] + 0.0722 * c_[2]
        deckel = 0.76 if p == "lacquer" else 0.79
        setv("Base Color", [v * min(1.0, deckel / max(hell, 1e-6)) for v in c_] + [1])
        setv("Coat Weight", 1.0 * fade)
        if p == "lacquer":      # Klavierlack: sehr glatter, kräftig spiegelnder Klarlack
            setv("Roughness", 0.3 if rough is None else max(rough, 0.15))
            setv("Coat IOR", 2.8 - 1.3 * fade_r)
            setv("Coat Roughness", 0.0 if rough is None else rough * fade_r * 0.85)
        else:                   # glänzender Kunststoff: eine Stufe darunter
            setv("Roughness", 0.35 if rough is None else max(rough, 0.15))
            setv("Coat IOR", 1.8 if hell > 0.6 else 1.5)
            setv("Coat Roughness", 0.02 if rough is None else rough * (0.15 + 0.85 * fade_r))
    elif p == "plastic_matt":
        setv("Base Color", (base or [0.8, 0.8, 0.8]) + [1])
        setv("Roughness", 0.6 if rough is None else rough)
        setv("Specular IOR Level", 0.4)
    elif p == "rubber":
        setv("Base Color", (base or [0.03, 0.03, 0.03]) + [1])
        setv("Roughness", 0.85 if rough is None else rough)
        setv("Specular IOR Level", 0.3)
        if not extra.get("bump_kind") and float(extra.get("bump", 0.7)) > 0:
            add_bump(nt, b, "rubber", float(extra.get("bump", 0.7)), float(extra.get("struct_scale", 2.0)))   # feine Gummi-Körnung
    elif p == "glass":
        # Die Grundfarbe färbt bei jedem Durchtritt durch eine Oberfläche: ein fast weißes Glas (ab 90 % Helligkeit) gilt deshalb als klar
        gb = base
        if gb is not None and min(hexrgb(col)) >= 0.9:
            gb = [1.0, 1.0, 1.0]
        setv("Base Color", (gb or [1, 1, 1]) + [1])
        setv("Roughness", 0.02 if rough is None else rough)
        setv("Transmission Weight", 1.0)
        setv("IOR", 1.45)
    elif p == "translucent":
        setv("Base Color", (base or [1, 1, 1]) + [1])
        setv("Roughness", 0.4 if rough is None else rough)
        setv("Transmission Weight", 0.9)
        setv("IOR", 1.45)
    else:
        setv("Base Color", (base or [0.8, 0.8, 0.8]) + [1])
        setv("Roughness", 0.5 if rough is None else rough)
    if p == "translucent" and not (extra and "sss" in extra) and (0.4 if rough is None else rough) >= 0.1:
        # Milchig/satiniert: echtes Glas wirkt auf hellem Grund dunkel (Strahlen sehen das Studio dahinter).
        # Deshalb wird nur ein Teil durchgelassen, der Rest scheint im Material (Streuung), Weiß bleibt weiß.
        extra = dict(extra or {})
        extra["trans"] = float(extra.get("trans", 0.9)) * 0.4
        extra["sss"] = 0.9
        extra["sss_scale"] = 0.03
    if extra:
        apply_extra(nt, b, extra, base, fade, fade_r, rough)
    S["mats"][key] = m
    return m

def wdist(mm):
    """Bump-Höhe in echten Millimetern -> Szeneneinheiten (das Modell wird auf Größe 1 skaliert, die Bump-Distanz zählt in Szeneneinheiten)."""
    return (mm / 1000.0) / (S.get("unit_m", 0.001) * max(S.get("size_mm", 1.0), 1e-9))

def add_grain(nt, b, rough, color, cell_m, shade, rough_var, kind):
    """Fleckige Metalloberfläche in echten Maßen. kind "VORONOI": Zinkblumen beim Verzinken, "NOISE": wolkiges Eisen."""
    u = S.get("unit_m", 0.001)          # Modelleinheit in Metern
    tc = nt.nodes.new("ShaderNodeTexCoord")
    tex = nt.nodes.new("ShaderNodeTexVoronoi" if kind == "VORONOI" else "ShaderNodeTexNoise")
    tex.inputs["Scale"].default_value = u / cell_m
    nt.links.new(tc.outputs["Object"], tex.inputs["Vector"])
    bw = nt.nodes.new("ShaderNodeRGBToBW")
    nt.links.new(tex.outputs["Color"], bw.inputs["Color"])
    def span(lo, hi):
        n = nt.nodes.new("ShaderNodeMapRange")
        n.inputs["From Min"].default_value, n.inputs["From Max"].default_value = (0.1, 0.9) if kind == "VORONOI" else (0.35, 0.65)
        n.inputs["To Min"].default_value, n.inputs["To Max"].default_value = lo, hi
        nt.links.new(bw.outputs["Val"], n.inputs["Value"])
        return n.outputs["Result"]
    mul = nt.nodes.new("ShaderNodeVectorMath"); mul.operation = "SCALE"
    mul.inputs[0].default_value = color[:3]
    nt.links.new(span(1.0 - shade, 1.0 + shade), mul.inputs["Scale"])
    nt.links.new(mul.outputs["Vector"], b.inputs["Base Color"])
    nt.links.new(span(max(rough * (1.0 - rough_var), 0.02), min(rough * (1.0 + rough_var), 1.0)), b.inputs["Roughness"])

def add_brushed(nt, b, rough, color, ex=None):
    """Gebürstetes Metall: lange, feine Bürstenstriche in echter Größe (unabhängig von der Modellgröße).
    ex: brush_dir 0 längs (X), 1 quer (Y), 2 hoch (Z), 3 rund um die senkrechte Achse; brush_fine Feinheit (1 = Standard)."""
    ex = ex or {}
    u = S.get("unit_m", 0.001)          # Modelleinheit in Metern
    direction = int(round(float(ex.get("brush_dir", 0))))
    fine_k = max(float(ex.get("brush_fine", 1.0)), 0.1)
    tc = nt.nodes.new("ShaderNodeTexCoord")
    def attr(name):
        at = nt.nodes.new("ShaderNodeAttribute")
        at.attribute_type = "OBJECT"
        at.attribute_name = '["%s"]' % name
        return at.outputs["Fac"]
    # Objektkoordinaten in die Ausrichtung der Modellansicht drehen (Z = oben), unabhängig von den Achsen der Datei
    rcomb = nt.nodes.new("ShaderNodeCombineXYZ")
    for ax_, k_ in zip(("X", "Y", "Z"), ("rx", "ry", "rz")):
        nt.links.new(attr(k_), rcomb.inputs[ax_])
    rotn = nt.nodes.new("ShaderNodeMapping"); rotn.vector_type = "POINT"
    nt.links.new(tc.outputs["Object"], rotn.inputs["Vector"])
    nt.links.new(rcomb.outputs["Vector"], rotn.inputs["Rotation"])
    base_vec = rotn.outputs["Vector"]
    across = u * 2600.0 * fine_k        # Striche je Modelleinheit quer zur Richtung (bei 1.0 etwa 0,4 mm Abstand)
    along = u * 6.0
    if direction == 3:
        # Kreise um die Körpermitte: Abstand von der Achse (Körpermitte als Objekteigenschaft cx, cy)
        cs = [attr("cx"), attr("cy")]
        sep = nt.nodes.new("ShaderNodeSeparateXYZ")
        nt.links.new(base_vec, sep.inputs["Vector"])
        def mth(op, a, bb):
            n = nt.nodes.new("ShaderNodeMath"); n.operation = op
            for idx, v in ((0, a), (1, bb)):
                if isinstance(v, (int, float)): n.inputs[idx].default_value = v
                else: nt.links.new(v, n.inputs[idx])
            return n.outputs[0]
        dx = mth("SUBTRACT", sep.outputs["X"], cs[0])
        dy = mth("SUBTRACT", sep.outputs["Y"], cs[1])
        rad = mth("SQRT", mth("ADD", mth("MULTIPLY", dx, dx), mth("MULTIPLY", dy, dy)), 0.0)
        cb = nt.nodes.new("ShaderNodeCombineXYZ")
        nt.links.new(mth("MULTIPLY", rad, across), cb.inputs["X"])
        vec_out = cb.outputs["Vector"]
    else:
        mp = nt.nodes.new("ShaderNodeMapping")
        sc3 = [across, across, across]
        sc3[direction] = along
        mp.inputs["Scale"].default_value = tuple(sc3)
        nt.links.new(base_vec, mp.inputs["Vector"])
        vec_out = mp.outputs["Vector"]
    def noise(scale, detail, rough_):
        n = nt.nodes.new("ShaderNodeTexNoise")
        n.inputs["Scale"].default_value = scale
        n.inputs["Detail"].default_value = detail
        n.inputs["Roughness"].default_value = rough_
        nt.links.new(vec_out, n.inputs["Vector"])
        return n.outputs["Fac"]
    fine = noise(1.0, 5.0, 0.65)       # feine Striche
    coarse = noise(0.18, 3.0, 0.5)     # breitere Schlieren
    mix = nt.nodes.new("ShaderNodeMath"); mix.operation = "ADD"
    cw = nt.nodes.new("ShaderNodeMath"); cw.operation = "MULTIPLY"; cw.inputs[1].default_value = 0.3
    nt.links.new(coarse, cw.inputs[0])
    nt.links.new(fine, mix.inputs[0]); nt.links.new(cw.outputs[0], mix.inputs[1])
    half = nt.nodes.new("ShaderNodeMath"); half.operation = "MULTIPLY"; half.inputs[1].default_value = 1.0 / 1.3
    nt.links.new(mix.outputs[0], half.inputs[0])
    # Rauheit streift um den eingestellten Wert
    rr = nt.nodes.new("ShaderNodeMapRange")
    rr.inputs["From Min"].default_value = 0.25; rr.inputs["From Max"].default_value = 0.75
    rr.inputs["To Min"].default_value = max(rough - 0.07, 0.04); rr.inputs["To Max"].default_value = min(rough + 0.10, 1.0)
    rr.clamp = True
    nt.links.new(half.outputs[0], rr.inputs["Value"])
    nt.links.new(rr.outputs["Result"], b.inputs["Roughness"])
    # Helligkeit streift leicht
    cm = nt.nodes.new("ShaderNodeMix"); cm.data_type = "RGBA"; cm.blend_type = "MULTIPLY"
    cm.inputs["Factor"].default_value = 1.0
    ramp = nt.nodes.new("ShaderNodeValToRGB")
    ramp.color_ramp.elements[0].position = 0.25; ramp.color_ramp.elements[0].color = (0.90, 0.90, 0.90, 1)
    ramp.color_ramp.elements[1].position = 0.75; ramp.color_ramp.elements[1].color = (1.03, 1.03, 1.03, 1)
    nt.links.new(half.outputs[0], ramp.inputs["Fac"])
    cm.inputs["A"].default_value = list(color) + [1]
    nt.links.new(ramp.outputs["Color"], cm.inputs["B"])
    nt.links.new(cm.outputs["Result"], b.inputs["Base Color"])
    # feine Rillen als Bump
    bump = nt.nodes.new("ShaderNodeBump")
    bump.inputs["Strength"].default_value = 0.3
    bump.inputs["Distance"].default_value = wdist(0.07)
    nt.links.new(fine, bump.inputs["Height"])
    nt.links.new(bump.outputs["Normal"], b.inputs["Normal"])

def add_bump(nt, b, kind, strength, size=1.0):
    """Feine Oberflächenstruktur als Bump in echten Maßen: sand, orange (Orangenhaut), cast, hammer, leather."""
    tc = nt.nodes.new("ShaderNodeTexCoord")
    mp = nt.nodes.new("ShaderNodeMapping")
    u = S.get("unit_m", 0.001)
    mp.inputs["Scale"].default_value = (u / size, u / size, u / size)      # Objektkoordinaten in Metern, size vergrößert die Struktur
    nt.links.new(tc.outputs["Object"], mp.inputs["Vector"])
    vec = mp.outputs["Vector"]
    bump = nt.nodes.new("ShaderNodeBump")
    bump.inputs["Strength"].default_value = min(strength * 2.0, 1.0)
    if kind == "rubber":
        # Gummi: feine, unregelmäßige Körnung wie bei Formgummi (grobes und feines Rauschen gemischt)
        n1 = nt.nodes.new("ShaderNodeTexNoise"); n1.inputs["Scale"].default_value = 1100.0
        n1.inputs["Detail"].default_value = 8.0; n1.inputs["Roughness"].default_value = 0.75
        n2 = nt.nodes.new("ShaderNodeTexNoise"); n2.inputs["Scale"].default_value = 300.0
        n2.inputs["Detail"].default_value = 3.0
        for n_ in (n1, n2):
            nt.links.new(vec, n_.inputs["Vector"])
        mx = nt.nodes.new("ShaderNodeMath"); mx.operation = "MULTIPLY_ADD"
        nt.links.new(n2.outputs["Fac"], mx.inputs[0]); mx.inputs[1].default_value = 0.35
        nt.links.new(n1.outputs["Fac"], mx.inputs[2])
        bump.inputs["Distance"].default_value = wdist(0.24)
        nt.links.new(mx.outputs["Value"], bump.inputs["Height"])
    elif kind in ("sand", "orange"):
        nz = nt.nodes.new("ShaderNodeTexNoise")
        nz.inputs["Scale"].default_value = 900.0 if kind == "sand" else 450.0
        nz.inputs["Detail"].default_value = 5.0
        nz.inputs["Roughness"].default_value = 0.7
        bump.inputs["Distance"].default_value = wdist(0.3 if kind == "sand" else 0.3)
        nt.links.new(vec, nz.inputs["Vector"])
        nt.links.new(nz.outputs["Fac"], bump.inputs["Height"])
    elif kind == "cast":
        # Gusshaut: unregelmäßige Wellen von einigen Millimetern mit etwas Korn darüber
        w_ = nt.nodes.new("ShaderNodeTexNoise"); w_.inputs["Scale"].default_value = 170.0
        w_.inputs["Detail"].default_value = 1.5
        g_ = nt.nodes.new("ShaderNodeTexNoise"); g_.inputs["Scale"].default_value = 900.0
        g_.inputs["Detail"].default_value = 4.0; g_.inputs["Roughness"].default_value = 0.7
        for n_ in (w_, g_):
            nt.links.new(vec, n_.inputs["Vector"])
        mx = nt.nodes.new("ShaderNodeMath"); mx.operation = "MULTIPLY_ADD"
        nt.links.new(g_.outputs["Fac"], mx.inputs[0]); mx.inputs[1].default_value = 0.18
        nt.links.new(w_.outputs["Fac"], mx.inputs[2])
        bump.inputs["Distance"].default_value = wdist(1.6)
        nt.links.new(mx.outputs["Value"], bump.inputs["Height"])
    elif kind == "hammer":
        vo = nt.nodes.new("ShaderNodeTexVoronoi")
        vo.inputs["Scale"].default_value = 380.0
        bump.inputs["Distance"].default_value = wdist(0.45)
        nt.links.new(vec, vo.inputs["Vector"])
        # Abstand zum Zellmittelpunkt quadriert: runde Dellen mit scharfem Rand, wie vom Hammer geschlagen
        sq = nt.nodes.new("ShaderNodeMath"); sq.operation = "POWER"; sq.inputs[1].default_value = 2.0
        nt.links.new(vo.outputs["Distance"], sq.inputs[0])
        nt.links.new(sq.outputs["Value"], bump.inputs["Height"])
    elif kind == "leather":
        # Leder: feine Narben (verzerrte Zellen mit Rillen dazwischen) und etwas Porenkorn, ohne Richtung
        def noise(sc, det=2.0):
            n = nt.nodes.new("ShaderNodeTexNoise"); n.inputs["Scale"].default_value = sc
            n.inputs["Detail"].default_value = det
            nt.links.new(vec, n.inputs["Vector"])
            return n
        off = nt.nodes.new("ShaderNodeVectorMath"); off.operation = "SUBTRACT"
        nt.links.new(noise(720.0).outputs["Color"], off.inputs[0]); off.inputs[1].default_value = (0.5, 0.5, 0.5)
        sk = nt.nodes.new("ShaderNodeVectorMath"); sk.operation = "SCALE"
        nt.links.new(off.outputs[0], sk.inputs[0]); sk.inputs["Scale"].default_value = 0.8 / 900.0
        ad = nt.nodes.new("ShaderNodeVectorMath")
        nt.links.new(vec, ad.inputs[0]); nt.links.new(sk.outputs[0], ad.inputs[1])
        vo = nt.nodes.new("ShaderNodeTexVoronoi"); vo.feature = "DISTANCE_TO_EDGE"
        vo.inputs["Scale"].default_value = 900.0
        nt.links.new(ad.outputs[0], vo.inputs["Vector"])
        rund = nt.nodes.new("ShaderNodeMapRange"); rund.interpolation_type = "SMOOTHSTEP"
        rund.inputs["From Max"].default_value = 0.22
        nt.links.new(vo.outputs["Distance"], rund.inputs["Value"])
        mx = nt.nodes.new("ShaderNodeMath"); mx.operation = "MULTIPLY_ADD"
        nt.links.new(noise(3600.0, 3.0).outputs["Fac"], mx.inputs[0]); mx.inputs[1].default_value = 0.25
        nt.links.new(rund.outputs["Result"], mx.inputs[2])
        bump.inputs["Distance"].default_value = wdist(0.22)
        nt.links.new(mx.outputs["Value"], bump.inputs["Height"])
    bump.inputs["Distance"].default_value *= size * max(strength * 2.0, 1.0)      # über der Hälfte wächst die Tiefe weiter
    nt.links.new(bump.outputs["Normal"], b.inputs["Normal"])

def apply_extra(nt, b, ex, base, fade=1.0, fade_r=0.0, rough=None):
    def setv(name, v):
        if name in b.inputs:
            b.inputs[name].default_value = v
    if "metallic" in ex: setv("Metallic", float(ex["metallic"]))
    if "coat" in ex: setv("Coat Weight", float(ex["coat"]) * fade)
    if "coat_rough" in ex:
        cr_ = float(ex["coat_rough"])
        setv("Coat Roughness", cr_ if rough is None else max(cr_, rough * fade_r))
    if "spec" in ex: setv("Specular IOR Level", float(ex["spec"]))
    if "trans" in ex: setv("Transmission Weight", float(ex["trans"]))
    if "ior" in ex: setv("IOR", float(ex["ior"]))
    if "sheen" in ex: setv("Sheen Weight", float(ex["sheen"]))
    if "aniso" in ex: setv("Anisotropic", float(ex["aniso"]))
    if "sss" in ex:
        setv("Subsurface Weight", float(ex["sss"]))
        setv("Subsurface Scale", float(ex.get("sss_scale", 0.04)))
        c = base or [0.8, 0.8, 0.8]
        setv("Subsurface Radius", (1.0, max(c[1] / max(c[0], 0.05), 0.2) * 0.6, max(c[2] / max(c[0], 0.05), 0.15) * 0.4))
    if "emit" in ex:
        if float(ex["emit"]) >= 0.25:
            lamp_nodes(nt, b, base or [1, 1, 1], float(ex["emit"]))
        else:      # nur leicht aufgehellt (z. B. weißes Porzellan): das ist keine Lampe und bekommt keinen Lichtschein
            setv("Emission Color", (base or [1, 1, 1]) + [1])
            setv("Emission Strength", float(ex["emit"]))
    if ex.get("bump_kind"):
        add_bump(nt, b, ex["bump_kind"], float(ex.get("bump", 0.3)), float(ex.get("struct_scale", 1.0)))
        if float(ex.get("relief", 0)) > 0:       # echtes Relief: dieselbe Höhe verschiebt die Oberfläche
            bn = b.inputs["Normal"].links[0].from_node
            dn = nt.nodes.new("ShaderNodeDisplacement")
            dn.inputs["Midlevel"].default_value = 0.5
            dn.inputs["Scale"].default_value = 2.0 * float(ex["relief"]) / _mmk()
            nt.links.new(bn.inputs["Height"].links[0].from_socket, dn.inputs["Height"])
            nt.links.new(dn.outputs["Displacement"], nt.nodes["Material Output"].inputs["Displacement"])


def apply_materials(scene):
    bodies = scene.get("bodies", {})
    for o in S["meshes"]:
        spec = bodies.get(o.name, scene.get("default", {"preset": "plastic_gloss"}))
        if spec.get("preset") == "file":  # alte Einstellungen: Preset gibt es nicht mehr
            spec = dict(spec, preset="plastic_gloss")
        if spec.get("preset") == "tex" and spec.get("tex"):
            ensure_uv(o)
        mat = build_material(spec)
        if spec.get("preset") != "tex" and relief_mm(spec) > 0:
            mat.displacement_method = "DISPLACEMENT"
        if not o.material_slots:
            o.data.materials.append(mat)
        else:
            for slot in o.material_slots:
                slot.material = mat
    setup_relief(scene)

def relief_mm(spec):
    t = spec.get("tex")
    ex = spec.get("extra") or {}
    if spec.get("preset") != "tex":      # berechnete Strukturen
        return float(ex.get("relief", 0.0)) if ex.get("bump_kind") else 0.0
    if not t or "disp" not in t.get("maps", {}):
        return 0.0
    return float((spec.get("extra") or {}).get("tx_relief", 0.0))

def setup_relief(scene):
    """Körper mit Relief fein unterteilen, damit die Verschiebung genug Punkte hat (Obergrenze nach Speicher)."""
    bodies = scene.get("bodies", {})
    final = bool(scene.get("_final"))
    active = []
    for o in S["meshes"]:
        for md in [m for m in o.modifiers if m.name in ("rs_relief", "rs_decalxfer", "rs_reliefuv")]:
            o.modifiers.remove(md)
        spec = bodies.get(o.name, scene.get("default", {}))
        if relief_mm(spec) > 0:
            active.append(o)
    if not active:
        return
    # Gleichmäßiges neues Netz für alle Reliefs: CAD-Dreiecke sind zu lang, ihnen fehlen Punkte für die Höhen.
    # Maschenweite aus der Oberfläche: so fein, wie es die Punktzahl erlaubt, damit Kanten und kleine Schrift stehen bleiben
    area_mm2 = sum(sum(p.area for p in x.data.polygons) for x in active) * _mmk() ** 2
    # Vorschau: nur so fein, wie man es bei ihrer Größe sieht (spart bei Relief gut ein Viertel der Zeit). Endbild immer voll.
    side = max(int(scene.get("width", 640)), int(scene.get("height", 640)))
    points = 3_000_000 if final else 400_000 if side <= 480 else 700_000 if side <= 640 else 1_500_000
    voxel_mm = max(math.sqrt(area_mm2 / points), 0.1 if final else 0.12)
    for o in active:
        md = o.modifiers.new("rs_relief", "REMESH")
        md.mode = "VOXEL"
        md.voxel_size = voxel_mm / _mmk()
        md.use_smooth_shade = True
        md.use_remove_disconnected = False
        slots = [D["slot"] for D in S["decals"].values() if D["o"] == o]
        if slots:        # das neue Netz weiß nichts mehr vom Aufkleber: Flächen und Lage vom Originalnetz holen
            o.modifiers.new("rs_decalxfer", "NODES").node_group = decal_xfer_nodes(o, min(slots))
        spec = bodies.get(o.name, scene.get("default", {}))
        if spec.get("preset") == "tex":      # das neue Netz hat keine UV mehr: Würfelprojektion neu anlegen
            o.modifiers.new("rs_reliefuv", "NODES").node_group = box_uv_nodes()


def fresh_source(o):
    """Frisch aufgebaute Kopie des Netzes als Quelle für die Übertragung. Am Original selbst stürzt Blender ab,
    sobald ein zweiter Aufkleber die Material-Plätze geändert hat (veralteter Suchbaum)."""
    bm = bmesh.new()
    bm.from_mesh(o.data)
    me = bpy.data.meshes.new("rs_src_" + o.name)
    bm.to_mesh(me)
    bm.free()
    src = bpy.data.objects.get("rs_src_" + o.name)
    if src is None:
        return bpy.data.objects.new("rs_src_" + o.name, me)     # nicht in der Szene: wird nie gerendert
    old, src.data = src.data, me
    if old.users == 0:
        bpy.data.meshes.remove(old)
    return src


def decal_xfer_nodes(o, first_slot):
    """Geometry Nodes: Material-Platz und "rs_decal" vom unveränderten Netz auf das neu aufgebaute übertragen."""
    src = fresh_source(o)
    old = bpy.data.node_groups.get("rs_xfer_" + o.name)
    if old:
        bpy.data.node_groups.remove(old)
    ng = bpy.data.node_groups.new("rs_xfer_" + o.name, "GeometryNodeTree")
    ng.interface.new_socket("Geometry", in_out="INPUT", socket_type="NodeSocketGeometry")
    ng.interface.new_socket("Geometry", in_out="OUTPUT", socket_type="NodeSocketGeometry")
    new, link = ng.nodes.new, ng.links.new
    gin, gout = new("NodeGroupInput"), new("NodeGroupOutput")
    info = new("GeometryNodeObjectInfo")
    info.inputs["Object"].default_value = src
    orig = info.outputs["Geometry"]
    position = new("GeometryNodeInputPosition").outputs[0]
    mi = new("GeometryNodeInputMaterialIndex").outputs[0]
    near = new("GeometryNodeSampleNearest")
    near.domain = "FACE"
    link(orig, near.inputs["Geometry"])
    link(position, near.inputs["Sample Position"])
    pick = new("GeometryNodeSampleIndex")
    pick.data_type, pick.domain = "INT", "FACE"
    link(orig, pick.inputs["Geometry"])
    link(mi, pick.inputs["Value"])
    link(near.outputs["Index"], pick.inputs["Index"])
    setm = new("GeometryNodeSetMaterialIndex")
    link(gin.outputs[0], setm.inputs["Geometry"])
    link(pick.outputs["Value"], setm.inputs["Material Index"])
    # Lage nur aus den Aufkleber-Flächen lesen, sonst verschmiert der Rand
    cmp_ = new("FunctionNodeCompare")
    cmp_.data_type, cmp_.operation = "INT", "LESS_THAN"
    ab = {x.name: x for x in cmp_.inputs if x.enabled}   # ältere Blender-Versionen haben je Datentyp eigene Eingänge
    link(mi, ab["A"])
    ab["B"].default_value = first_slot
    sep = new("GeometryNodeDeleteGeometry")
    sep.domain = "FACE"
    link(orig, sep.inputs["Geometry"])
    link(cmp_.outputs["Result"], sep.inputs["Selection"])
    uv = new("GeometryNodeInputNamedAttribute")
    uv.data_type = "FLOAT_VECTOR"
    uv.inputs["Name"].default_value = "rs_decal"
    surf = new("GeometryNodeSampleNearestSurface")
    surf.data_type = "FLOAT_VECTOR"
    link(sep.outputs["Geometry"], surf.inputs["Mesh"])
    link(uv.outputs["Attribute"], surf.inputs["Value"])
    link(position, surf.inputs["Sample Position"])
    st = new("GeometryNodeStoreNamedAttribute")
    st.data_type, st.domain = "FLOAT2", "CORNER"
    st.inputs["Name"].default_value = "rs_decal"
    link(setm.outputs["Geometry"], st.inputs["Geometry"])
    link(surf.outputs["Value"], st.inputs["Value"])
    link(st.outputs["Geometry"], gout.inputs[0])
    return ng


def box_uv_nodes():
    """Geometry Nodes: Würfelprojektion wie ensure_uv, gespeichert als "rs_uv" (1 UV-Einheit = 1 Modelleinheit)."""
    ng = bpy.data.node_groups.get("rs_boxuv")
    if ng:
        return ng
    ng = bpy.data.node_groups.new("rs_boxuv", "GeometryNodeTree")
    ng.interface.new_socket("Geometry", in_out="INPUT", socket_type="NodeSocketGeometry")
    ng.interface.new_socket("Geometry", in_out="OUTPUT", socket_type="NodeSocketGeometry")
    new, link = ng.nodes.new, ng.links.new
    gin, gout = new("NodeGroupInput"), new("NodeGroupOutput")
    pos = new("ShaderNodeSeparateXYZ")
    bb = new("GeometryNodeBoundBox")          # gleicher Nullpunkt wie cube_project (Mitte + 0,5): die Textur verrutscht nicht
    link(gin.outputs[0], bb.inputs[0])
    def vec(op, a, b=None):
        v = new("ShaderNodeVectorMath")
        v.operation = op
        link(a, v.inputs[0])
        if b is not None:
            link(b, v.inputs[1])
        return v
    mid = vec("ADD", bb.outputs["Min"], bb.outputs["Max"])
    half = vec("SCALE", mid.outputs[0])
    half.inputs["Scale"].default_value = 0.5
    rel = vec("SUBTRACT", new("GeometryNodeInputPosition").outputs[0], half.outputs[0])
    off = vec("ADD", rel.outputs[0])
    off.inputs[1].default_value = (0.5, 0.5, 0.5)
    link(off.outputs[0], pos.inputs[0])
    ab = new("ShaderNodeVectorMath")
    ab.operation = "ABSOLUTE"
    fn = new("GeometryNodeFieldOnDomain")     # eine Richtung je Fläche, sonst Streifen an Rundungen
    fn.data_type = "FLOAT_VECTOR"
    fn.domain = "FACE"
    link(new("GeometryNodeInputNormal").outputs[0], fn.inputs[0])
    link(fn.outputs[0], ab.inputs[0])
    n = new("ShaderNodeSeparateXYZ")
    link(ab.outputs[0], n.inputs[0])
    def math_(op, a, b):
        m = new("ShaderNodeMath")
        m.operation = op
        link(a, m.inputs[0])
        link(b, m.inputs[1])
        return m.outputs[0]
    def plane(u, v):
        c = new("ShaderNodeCombineXYZ")
        link(pos.outputs[u], c.inputs[0])
        link(pos.outputs[v], c.inputs[1])
        return c.outputs[0]
    def pick(cond, no, yes):
        sw = new("GeometryNodeSwitch")
        sw.input_type = "VECTOR"
        link(cond, sw.inputs["Switch"])
        link(no, sw.inputs["False"])
        link(yes, sw.inputs["True"])
        return sw.outputs[0]
    nx, ny, nz = n.outputs[0], n.outputs[1], n.outputs[2]
    is_x = math_("GREATER_THAN", nx, math_("MAXIMUM", ny, nz))
    is_y = math_("GREATER_THAN", ny, nz)
    uv = pick(is_x, pick(is_y, plane(0, 1), plane(0, 2)), plane(1, 2))
    st = new("GeometryNodeStoreNamedAttribute")
    st.data_type = "FLOAT2"
    st.domain = "CORNER"
    st.inputs["Name"].default_value = "rs_uv"
    link(uv, st.inputs["Value"])
    link(gin.outputs[0], st.inputs["Geometry"])
    link(st.outputs["Geometry"], gout.inputs[0])
    return ng


def height_range(img):
    """Tatsächlich genutzter Grauwertbereich einer Höhenkarte (ohne die äußersten 2 %)."""
    import numpy as np
    if "rs_range" not in img:
        px = np.empty(len(img.pixels), dtype=np.float32)
        img.pixels.foreach_get(px)
        lo, hi = np.percentile(px[::img.channels * 7], (2, 98))
        img["rs_range"] = [float(lo), float(hi)]
    return img["rs_range"]


# ---------------------------------------------------------------- Aufkleber (Decals)
def _mmk():
    return S.get("unit_m", 0.001) * 1000.0   # Modelleinheiten -> Millimeter

def _wrap(x, c):
    return (x + c / 2.0) % c - c / 2.0

def cylinder_region(F, fi, flat, smooth):
    """Nur der angeklickte Zylinder: gleiche Achse, gleicher Radius. Sonst läuft der Aufkleber über sanfte Übergänge
    in Abzweige und Muffen. None, wenn unter dem Punkt kein Kreiszylinder liegt (Oval, Kegel, Kugel)."""
    votes, kanten = [], []
    for i in flat:
        for e in F[i].edges:
            for g in e.link_faces:
                if g.index in flat:
                    continue
                d = F[i].normal.dot(g.normal)
                v = e.verts[1].co - e.verts[0].co
                L = v.length
                if 0.9659 < d < 0.999998 and L > 1e-12:
                    kanten.append((v / L, L))
    for v, L in sorted(kanten, key=lambda k: -k[1]):        # die längste Kante gibt die Richtung am genauesten an
        for c_ in votes:
            if abs(v.dot(c_[0])) > 0.99995:      # eng: sonst zählen schräge Kanten vom Übergang mit
                c_[1] += L
                break
        else:
            votes.append([v, L])
    if not votes:
        return None
    a = max(votes, key=lambda c_: c_[1])[0]
    n0 = F[fi].normal
    e1 = (n0 - a * n0.dot(a))
    if e1.length < 0.5:
        return None
    e1.normalize()
    e2 = a.cross(e1).normalized()
    def flach(i):
        c, n = F[i].calc_center_median(), F[i].normal
        m = np.array([n.dot(e1), n.dot(e2)])
        return np.array([c.dot(e1), c.dot(e2)]), m / max(float(np.linalg.norm(m)), 1e-9)
    def quer(i):
        return abs(F[i].normal.dot(a)) < 0.05
    def wachsen(ok):
        seen, st = {fi}, [fi]
        while st:
            f = F[st.pop()]
            for e in f.edges:
                for g in e.link_faces:
                    if g.index not in seen and f.normal.dot(g.normal) > 0.9659 and ok(g.index):
                        seen.add(g.index)
                        st.append(g.index)
        return seen
    # So nah wie möglich um den Klick messen (mindestens drei Richtungen): weiter außen verfälschen Übergänge den Kreis
    for grenze in (0.99, 0.95, 0.85):
        nah = wachsen(lambda i: quer(i) and F[i].normal.dot(n0) > grenze)
        if len({round(math.atan2(*flach(i)[1]), 2) for i in nah}) >= 3:
            break
    else:
        return None
    # Zylinder: rund um den Klick stehen (fast) alle Flächen senkrecht zur Achse. Kugel und Kegel fallen hier heraus
    umfeld = wachsen(lambda i: F[i].normal.dot(n0) > grenze)
    flaeche = {i: F[i].calc_area() for i in umfeld | nah}     # nach Größe gewichtet: winzige Splitter am Übergang zählen kaum
    if sum(flaeche[i] for i in umfeld if abs(F[i].normal.dot(a)) < 0.005) < 0.9 * sum(flaeche[i] for i in umfeld):
        return None
    A, b = [], []
    for i in nah:
        q, m = flach(i)
        g = math.sqrt(max(flaeche[i], 0.0))
        A.append([g, 0.0, g * m[0]]); A.append([0.0, g, g * m[1]]); b.extend([g * q[0], g * q[1]])
    cx, cy, r = np.linalg.lstsq(np.array(A), np.array(b), rcond=None)[0]
    mitte = np.array([cx, cy])
    def rest(i):
        q, m = flach(i)
        return float(np.linalg.norm(q - mitte - r * m)) / max(abs(float(r)), 1e-9)
    if sum(flaeche[i] for i in nah if rest(i) <= 0.02) < 0.9 * sum(flaeche[i] for i in nah):
        return None
    ganz = wachsen(lambda i: quer(i) and rest(i) < 0.025)
    # Nur übernehmen, wenn der Zylinder wirklich ringsherum läuft; Ovale und verrundete Kanten bleiben wie bisher
    w = []
    for i in ganz:
        q, _ = flach(i)
        w.append(math.atan2(q[1] - mitte[1], q[0] - mitte[0]))
    w.sort()
    luecke = max([y - x for x, y in zip(w, w[1:])] + [w[0] + 2 * math.pi - w[-1]])
    return ganz if luecke < math.radians(60) else None


def decal_add(req):
    """Wählt die zusammenhängende Fläche unter dem Punkt und legt die Abwicklung (UV in Modelleinheiten) an."""
    did, body = req["id"], req["body"]
    o = next((m for m in S["meshes"] if m.name == body), None)
    if o is None:
        raise RuntimeError(i18n("Objekt nicht gefunden: ", "Object not found: ") + body)
    S["rot"].rotation_euler = (0, 0, 0)
    bpy.context.view_layer.update()
    if req.get("local"):
        p = Vector(req["point"])
    elif req.get("orig"):   # nur für Tests: Punkt in den Originalkoordinaten der Datei
        p = o.matrix_world.inverted() @ (S["orient"].matrix_world @ Vector(req["point"]))
    else:
        p = o.matrix_world.inverted() @ Vector(req["point"])
    me = o.data
    bm = bmesh.new()
    bm.from_mesh(me)
    bm.faces.ensure_lookup_table()
    bm.normal_update()
    # Nächste Fläche über einen frischen Suchbaum aus dem Netz: o.closest_point_on_mesh stürzte bei einem zweiten
    # Aufkleber ab (veralteter Suchbaum nach Änderung von Materialplätzen am selben Netz)
    from mathutils.bvhtree import BVHTree
    if not all(math.isfinite(c) for c in p):
        raise RuntimeError(i18n("Ungültiger Klickpunkt", "Invalid click point"))
    hit = BVHTree.FromBMesh(bm).find_nearest(p)
    if hit is None or hit[0] is None:
        raise RuntimeError(i18n("Keine Fläche gefunden", "No face found"))
    loc, nrm, fi = hit[0], hit[1], hit[2]
    F = bm.faces
    n0 = F[fi].normal.copy()

    def grow(ok_fn):
        seen = {fi}
        st = [fi]
        while st:
            f = F[st.pop()]
            for e in f.edges:
                for g in e.link_faces:
                    if g.index not in seen and ok_fn(f, g):
                        seen.add(g.index)
                        st.append(g.index)
        return seen
    flat = grow(lambda f, g: g.normal.dot(n0) > 0.99939)           # innerhalb von 2 Grad eben
    smooth = grow(lambda f, g: f.normal.dot(g.normal) > 0.9659)    # Knick unter 15 Grad
    a_flat = sum(F[i].calc_area() for i in flat)
    a_smooth = sum(F[i].calc_area() for i in smooth)
    curved = a_flat < 0.12 * a_smooth   # große ebene Wand (auch mit Rundungen an den Kanten) bleibt eben; Zylinder und Ovale haben nur schmale ebene Streifen
    if curved:
        # Flache Seite eines rundum abgerundeten Körpers: viel kleiner als die ganze Rundung, aber viel größer als jeder
        # Nachbarstreifen. Bei Rohr und Kugel sind die Nachbarn etwa gleich groß wie die angeklickte Stelle.
        rand = [g.calc_area() for i in flat for e in F[i].edges for g in e.link_faces
                if g.index not in flat and g.normal.dot(F[i].normal) > 0.9659]
        if rand and a_flat >= 6.0 * max(rand):
            curved = False
    if curved:
        rund = cylinder_region(F, fi, flat, smooth)
        if rund:
            smooth = rund
    region = sorted(smooth if curved else flat)
    bm.free()
    mp = me.polygons
    nloops = len(me.loops)
    lv = np.empty(nloops, dtype=np.int32)
    me.loops.foreach_get("vertex_index", lv)
    vco = np.empty(len(me.vertices) * 3, dtype=np.float64)
    me.vertices.foreach_get("co", vco)
    vco = vco.reshape(-1, 3)
    pstart = np.empty(len(mp), dtype=np.int32)
    ptotal = np.empty(len(mp), dtype=np.int32)
    mp.foreach_get("loop_start", pstart)
    mp.foreach_get("loop_total", ptotal)
    pmat = np.empty(len(mp), dtype=np.int32)
    mp.foreach_get("material_index", pmat)
    reg = np.array(region, dtype=np.int32)
    loops = np.concatenate([np.arange(pstart[i], pstart[i] + ptotal[i]) for i in reg])
    first = np.concatenate([np.full(ptotal[i], pstart[i]) for i in reg])   # erste Ecke je Polygon (für die Naht)
    P = vco[lv[loops]]
    up = (o.matrix_world.to_3x3().inverted() @ Vector((0, 0, 1))).normalized()
    wy = (o.matrix_world.to_3x3().inverted() @ Vector((0, 1, 0))).normalized()
    L = np.array(loc)
    info = {"id": did, "curved": bool(curved), "full": False, "circ_mm": 0.0}
    info["areas"] = [float(a_flat), float(a_smooth), len(flat), len(smooth)]
    D = {"o": o, "region": reg, "loops": loops, "first": first, "orig_mi": pmat[reg].copy(),
         "curved": bool(curved), "full": False, "C": 0.0, "image": None}
    if not curved:
        ref = up if abs(up.dot(n0)) < 0.99 else wy
        t = ref.cross(n0).normalized()
        b = n0.cross(t).normalized()
        U = (P - L) @ np.array(t)
        V = (P - L) @ np.array(b)
        D["u"], D["v"] = U, V
        D["u0"], D["u1"], D["v0"], D["v1"] = U.min(), U.max(), V.min(), V.max()
    else:
        # Achse aus den Flächennormalen: sie liegen senkrecht zur Achse
        nn = np.empty(len(mp) * 3, dtype=np.float64)
        mp.foreach_get("normal", nn)
        nn = nn.reshape(-1, 3)[reg]
        w, v = np.linalg.eigh(nn.T @ nn)
        a = Vector(v[:, 0]).normalized()
        if a.dot(up) < 0:
            a = -a
        e1 = (up - a * up.dot(a))
        e1 = (wy - a * wy.dot(a)) if e1.length < 0.1 else e1
        e1 = e1.normalized()
        e2 = a.cross(e1).normalized()
        ua = np.array(a); u1 = np.array(e1); u2 = np.array(e2)
        X = (P - L) @ u1
        Y = (P - L) @ u2
        cx, cy = (X.min() + X.max()) / 2, (Y.min() + Y.max()) / 2
        th = np.arctan2(Y - cy, X - cx)
        r = np.hypot(X - cx, Y - cy)
        Vv = (P - L) @ ua
        # Winkel des Anklickpunkts
        xs, ys = (np.array(loc) - L) @ u1, (np.array(loc) - L) @ u2
        th_seed = math.atan2(ys - cy, xs - cx)
        # Abdeckung des Winkelbereichs prüfen: größte Lücke zwischen benachbarten Eckpunkten
        srt = np.sort(th)
        gaps = np.diff(np.concatenate([srt, [srt[0] + 2 * math.pi]]))
        gi = int(np.argmax(gaps))
        full = bool(gaps[gi] < math.radians(50))
        NB = 720
        if full:
            th0 = th_seed + math.pi
        else:
            th0 = srt[gi] + gaps[gi] / 2          # Mitte der größten Lücke als Nahtstelle
        thp = (th - th0) % (2 * math.pi)
        # Radius je Winkelstück, Bogenlänge der Kurve (Kreis oder Oval)
        nb = np.minimum((thp / (2 * math.pi) * NB).astype(int), NB - 1)
        rsum = np.bincount(nb, weights=r, minlength=NB)
        cnt = np.bincount(nb, minlength=NB)
        have = cnt > 0
        rb = np.zeros(NB)
        rb[have] = rsum[have] / cnt[have]
        xb = np.arange(NB)
        if have.sum() >= 2:
            rb[~have] = np.interp(xb[~have], xb[have], rb[have])
        dth = 2 * math.pi / NB
        dr = np.gradient(rb, dth)
        ds = np.sqrt(rb ** 2 + dr ** 2) * dth
        cs = np.concatenate([[0.0], np.cumsum(ds)])            # Bogenlänge am Beginn jedes Stücks
        sv = np.interp(thp / dth, np.arange(NB + 1), cs)
        seed_thp = (th_seed - th0) % (2 * math.pi)
        s_seed = float(np.interp(seed_thp / dth, np.arange(NB + 1), cs))
        C = float(cs[-1])
        D["s"] = sv - s_seed
        D["v"] = Vv
        D["full"], D["C"] = bool(full), C
        D["u0"], D["u1"] = float(D["s"].min()), float(D["s"].max())
        D["v0"], D["v1"] = float(Vv.min()), float(Vv.max())
        info["full"], info["circ_mm"] = bool(full), C * _mmk()
    mmk = _mmk()
    info["width_mm"] = (D["C"] if (curved and D["full"]) else (D["u1"] - D["u0"])) * mmk
    info["height_mm"] = (D["v1"] - D["v0"]) * mmk
    # Mitte der Fläche in Aufkleber-Koordinaten (Ursprung ist der Anklickpunkt): für "auf der Fläche zentrieren"
    info["center_u_mm"] = 0.0 if (curved and D["full"]) else (D["u0"] + D["u1"]) / 2 * mmk
    info["center_v_mm"] = (D["v0"] + D["v1"]) / 2 * mmk
    info["dbg"] = {"loc": list(loc), "u": [float(D["u0"]), float(D["u1"])], "v": [float(D["v0"]), float(D["v1"])]}
    info["seed_local"] = list(p)
    S["decals"][did] = D
    # eigener Material-Platz für die Aufkleber-Fläche
    if len(me.materials) == 0:
        me.materials.append(None)
    me.materials.append(None)
    D["slot"] = len(me.materials) - 1
    mi = np.empty(len(mp), dtype=np.int32)
    mp.foreach_get("material_index", mi)
    mi[reg] = D["slot"]
    mp.foreach_set("material_index", mi)
    me.update()
    say("DECAL", info)

def decal_remove(did):
    D = S["decals"].pop(did, None)
    if not D:
        return
    me = D["o"].data
    mi = np.empty(len(me.polygons), dtype=np.int32)
    me.polygons.foreach_get("material_index", mi)
    mi[D["region"]] = D["orig_mi"]
    me.polygons.foreach_set("material_index", mi)
    me.update()

def _decal_uv(D, d):
    """Schreibt die UV-Koordinaten (Modelleinheiten) in die Ebene rs_decal, mit Naht für umlaufende Flächen."""
    mmk = _mmk()
    me = D["o"].data
    if D["curved"]:
        u = D["s"].copy()
        if D["full"]:
            C = D["C"]
            seam = float(d.get("seam", 0.0)) / 360.0 * C
            u = u - seam
            # Ecken je Polygon an die erste Ecke anlehnen, damit die Naht kein Dreieck zerreißt
            u = _wrap(u, C)
            # Position der ersten Ecke eines Polygons im Feld "loops"
            order = np.argsort(D["loops"])
            pos0 = order[np.searchsorted(D["loops"][order], D["first"])]
            u0 = u[pos0]
            u = u0 + _wrap(u - u0, C)
    else:
        u = D["u"]
    v = D["v"]
    uvl = me.uv_layers.get("rs_decal") or me.uv_layers.new(name="rs_decal")
    arr = np.zeros(len(me.loops) * 2, dtype=np.float32)
    uvl.data.foreach_get("uv", arr)
    a2 = arr.reshape(-1, 2)
    a2[D["loops"], 0] = u
    a2[D["loops"], 1] = v
    uvl.data.foreach_set("uv", a2.ravel())

def apply_decals(scene):
    mmk = _mmk()
    for d in scene.get("decals", []):
        D = S["decals"].get(d["id"])
        if not D or not d.get("image") or not os.path.exists(d["image"]):
            continue
        o = D["o"]
        me = o.data
        _decal_uv(D, d)
        img = bpy.data.images.load(d["image"], check_existing=True)
        mt = os.path.getmtime(d["image"])
        seen = S.setdefault("img_mtime", {})
        if seen.get(d["image"], mt) != mt:
            img.reload()   # Datei wurde auf der Festplatte geändert
        seen[d["image"]] = mt
        img.alpha_mode = "STRAIGHT"
        iw, ih = max(img.size[0], 1), max(img.size[1], 1)
        base_idx = int(D["orig_mi"][0]) if len(D["orig_mi"]) else 0
        base_idx = min(base_idx, len(o.material_slots) - 1)
        base = o.material_slots[base_idx].material if base_idx >= 0 else None
        if base is None:
            base = build_material({"preset": "plastic_matt"})
        mat = base.copy()
        mat.name = "decal_" + d["id"]
        nt = mat.node_tree
        outn = next((n for n in nt.nodes if n.type == "OUTPUT_MATERIAL"), None)
        src = outn.inputs["Surface"].links[0].from_socket if outn.inputs["Surface"].links else None
        uvn = nt.nodes.new("ShaderNodeUVMap")
        uvn.uv_map = "rs_decal"
        mpn = nt.nodes.new("ShaderNodeMapping")
        mpn.vector_type = "TEXTURE"
        if d.get("mode", "free") == "fill":
            if D["curved"] and D["full"]:
                cu, cv, wu, hv = 0.0, (D["v0"] + D["v1"]) / 2, D["C"], D["v1"] - D["v0"]
            else:
                cu, cv, wu, hv = (D["u0"] + D["u1"]) / 2, (D["v0"] + D["v1"]) / 2, D["u1"] - D["u0"], D["v1"] - D["v0"]
            rot = 0.0
            ext = "REPEAT" if (D["curved"] and D["full"]) else "CLIP"
        else:
            cu, cv = float(d.get("pos_u", 0.0)) / mmk, float(d.get("pos_v", 0.0)) / mmk
            wu = max(float(d.get("width", 50.0)) / mmk, 1e-6)
            hv = wu * ih / iw
            rot = float(d.get("rot", 0.0))
            ext = "CLIP"
        mpn.inputs["Location"].default_value = (cu, cv, 0)
        mpn.inputs["Rotation"].default_value = (0, 0, math.radians(rot))
        mpn.inputs["Scale"].default_value = (max(wu, 1e-9), max(hv, 1e-9), 1)
        add = nt.nodes.new("ShaderNodeVectorMath")
        add.operation = "ADD"
        add.inputs[1].default_value = (0.5, 0.5, 0)
        nt.links.new(uvn.outputs["UV"], mpn.inputs["Vector"])
        nt.links.new(mpn.outputs["Vector"], add.inputs[0])
        tx = nt.nodes.new("ShaderNodeTexImage")
        tx.image = img
        tx.extension = ext
        tx.interpolation = "Linear"
        nt.links.new(add.outputs["Vector"], tx.inputs["Vector"])
        pb = nt.nodes.new("ShaderNodeBsdfPrincipled")
        pb.inputs["Roughness"].default_value = float(d.get("rough", 0.45))
        nt.links.new(tx.outputs["Color"], pb.inputs["Base Color"])
        # Aufkleber folgt der Oberfläche: dieselbe Struktur (Körnung, Orangenhaut, Normalkarte) wie das Material darunter
        under = next((n for n in nt.nodes if n.type == "BSDF_PRINCIPLED" and n != pb and n.inputs["Normal"].links), None)
        if under is not None:
            nt.links.new(under.inputs["Normal"].links[0].from_socket, pb.inputs["Normal"])
        mul = nt.nodes.new("ShaderNodeMath")
        mul.operation = "MULTIPLY"
        mul.inputs[1].default_value = float(d.get("opacity", 1.0))
        nt.links.new(tx.outputs["Alpha"], mul.inputs[0])
        mix = nt.nodes.new("ShaderNodeMixShader")
        nt.links.new(mul.outputs[0], mix.inputs["Fac"])
        if src is not None:
            nt.links.new(src, mix.inputs[1])
        nt.links.new(pb.outputs["BSDF"], mix.inputs[2])
        nt.links.new(mix.outputs["Shader"], outn.inputs["Surface"])
        o.material_slots[D["slot"]].material = mat
    # Die Aufkleber-Lage steht erst jetzt im Netz: Quellen für das Relief-Netz erneuern
    for o in S["meshes"]:
        if "rs_decalxfer" in o.modifiers:
            fresh_source(o)
            o.update_tag()

# ---------------------------------------------------------------- Licht
def stats_for(path):
    if path in S["env"]:
        return S["env"][path]
    mean = None
    sf = os.environ.get("RENDER_CACHE")
    if sf:
        sj = os.path.join(sf, "hdri_stats.json")
        if os.path.exists(sj):
            try:
                mean = json.load(open(sj)).get(os.path.basename(path))
            except Exception:
                pass
    img = bpy.data.images.load(path)
    if mean is None:
        px = np.array(img.pixels[:], dtype=np.float32).reshape(-1, 4)[:, :3]
        mean = float((px @ np.array([0.2126, 0.7152, 0.0722], dtype=np.float32)).mean())
    S["env"][path] = (img, mean)
    return S["env"][path]

def blurred_env(img, key, soft):
    """Weichgezeichnete Kopie des Panoramas (Gauß, 1024 Pixel breit) für verschwommene Spiegelungen. soft 0..1."""
    ck = (key, round(soft, 4))
    cache = S.setdefault("blur", {})
    if ck in cache:
        return cache[ck]
    w, h = img.size
    buf = np.empty(w * h * 4, dtype=np.float32)
    img.pixels.foreach_get(buf)
    a = buf.reshape(h, w, 4)[:, :, :3]
    f = max(1, w // 1024)
    if f > 1:
        a = a[:h // f * f, :w // f * f].reshape(h // f, f, w // f, f, 3).mean(axis=(1, 3))
    hh, ww = a.shape[0], a.shape[1]
    sigma = max(0.5, (soft ** 1.5) * 90.0)          # Pixel auf 1024 Breite (100 % ≈ 30 Grad)
    # Weichzeichnen auf der Kugel: waagerecht je Zeile breiter, je näher am Pol, sonst entsteht oben ein Strudel
    lat = (np.arange(hh) + 0.5) / hh * math.pi - math.pi / 2.0
    sx = sigma / np.maximum(np.cos(lat), 0.02)
    gx = np.exp(-2.0 * (math.pi ** 2) * (sx[:, None] ** 2) * (np.fft.rfftfreq(ww)[None, :] ** 2))
    a = np.fft.irfft(np.fft.rfft(a, axis=1) * gx[:, :, None], n=ww, axis=1)
    # senkrecht: über den Pol hinaus geht es auf der gegenüberliegenden Seite weiter
    pad = min(int(sigma * 3) + 2, hh - 1)
    half = ww // 2
    ap = np.concatenate([np.roll(a[:pad][::-1], half, axis=1), a, np.roll(a[-pad:][::-1], half, axis=1)], axis=0)
    gy = np.exp(-2.0 * (math.pi ** 2) * (sigma ** 2) * (np.fft.rfftfreq(ap.shape[0]) ** 2))
    out = np.fft.irfft(np.fft.rfft(ap, axis=0) * gy[:, None, None], n=ap.shape[0], axis=0)
    out = np.clip(out[pad:pad + hh], 0.0, None)
    ni = bpy.data.images.new("refl_blur", ww, hh, float_buffer=True)
    ni.colorspace_settings.name = "Linear Rec.2020" if "Linear Rec.2020" in [e.identifier for e in ni.colorspace_settings.bl_rna.properties["name"].enum_items] else "Linear Rec.709"
    rgba = np.ones((hh, ww, 4), dtype=np.float32)
    rgba[:, :, :3] = out
    ni.pixels.foreach_set(rgba.ravel())
    cache[ck] = ni
    return ni

def raise_env(nt, vec, height_deg):
    """Alle Lichter gleichmäßig höher (positiv) oder tiefer schieben: nur die Höhe der Blickrichtung ändert sich, rundherum gleich."""
    if abs(height_deg) < 0.01:
        return vec
    def mth(op, a, b=None):
        n = nt.nodes.new("ShaderNodeMath")
        n.operation = op
        for idx, v in ((0, a), (1, b)):
            if v is None: continue
            if isinstance(v, (int, float)): n.inputs[idx].default_value = v
            else: nt.links.new(v, n.inputs[idx])
        return n.outputs[0]
    sep = nt.nodes.new("ShaderNodeSeparateXYZ")
    nt.links.new(vec, sep.inputs["Vector"])
    x, y, z = sep.outputs["X"], sep.outputs["Y"], sep.outputs["Z"]
    hxy = mth("MAXIMUM", mth("SQRT", mth("ADD", mth("MULTIPLY", x, x), mth("MULTIPLY", y, y))), 1e-6)
    el = mth("SUBTRACT", mth("ARCTAN2", z, hxy), math.radians(height_deg))
    el = mth("MINIMUM", mth("MAXIMUM", el, -1.5697), 1.5697)
    k = mth("DIVIDE", mth("COSINE", el), hxy)
    comb = nt.nodes.new("ShaderNodeCombineXYZ")
    nt.links.new(mth("MULTIPLY", x, k), comb.inputs["X"])
    nt.links.new(mth("MULTIPLY", y, k), comb.inputs["Y"])
    nt.links.new(mth("SINE", el), comb.inputs["Z"])
    return comb.outputs["Vector"]

def add_env_color(nt, img, rot_deg, hs, tilt_deg=0.0, height_deg=0.0):
    """Panorama als Farbausgang: um die senkrechte Achse gedreht, bei hs != 1 um die Bildmitte gezoomt (hs > 1 = größere Strukturen)."""
    tc = nt.nodes.new("ShaderNodeTexCoord")
    mp = nt.nodes.new("ShaderNodeMapping")
    mp.inputs["Rotation"].default_value[2] = math.radians(rot_deg)
    src = raise_env(nt, tc.outputs["Generated"], height_deg)
    if abs(tilt_deg) > 0.01:
        mt = nt.nodes.new("ShaderNodeMapping")       # Kippen um die waagerechte Achse = Spiegelung höher / tiefer schieben
        mt.inputs["Rotation"].default_value[0] = math.radians(tilt_deg)
        nt.links.new(src, mt.inputs["Vector"])
        nt.links.new(mt.outputs["Vector"], mp.inputs["Vector"])
    else:
        nt.links.new(src, mp.inputs["Vector"])
    if abs(hs - 1.0) < 0.01:
        env = nt.nodes.new("ShaderNodeTexEnvironment")
        env.image = img
        nt.links.new(mp.outputs["Vector"], env.inputs["Vector"])
        return env.outputs["Color"]
    sep = nt.nodes.new("ShaderNodeSeparateXYZ")
    nt.links.new(mp.outputs["Vector"], sep.inputs["Vector"])
    def mth(op, a=None, b=None):
        n = nt.nodes.new("ShaderNodeMath")
        n.operation = op
        for idx, v in ((0, a), (1, b)):
            if v is None: continue
            if isinstance(v, (int, float)): n.inputs[idx].default_value = v
            else: nt.links.new(v, n.inputs[idx])
        return n.outputs[0]
    negy = mth("MULTIPLY", sep.outputs["Y"], -1.0)      # genau wie Blenders Environment-Textur, sonst dreht sich das Licht um 180 Grad
    u = mth("ADD", mth("DIVIDE", mth("ARCTAN2", negy, sep.outputs["X"]), 2 * math.pi), 0.5)
    hxy = mth("SQRT", mth("ADD", mth("MULTIPLY", sep.outputs["X"], sep.outputs["X"]), mth("MULTIPLY", sep.outputs["Y"], sep.outputs["Y"])))
    v = mth("ADD", mth("DIVIDE", mth("ARCTAN2", sep.outputs["Z"], hxy), math.pi), 0.5)
    k = 1.0 / hs
    u2 = mth("ADD", mth("MULTIPLY", mth("SUBTRACT", u, 0.5), k), 0.5)
    v2 = mth("ADD", mth("MULTIPLY", mth("SUBTRACT", v, 0.5), k), 0.5)
    comb = nt.nodes.new("ShaderNodeCombineXYZ")
    nt.links.new(u2, comb.inputs["X"]); nt.links.new(v2, comb.inputs["Y"])
    env = nt.nodes.new("ShaderNodeTexImage")
    env.image = img; env.interpolation = "Linear"; env.extension = "REPEAT"
    nt.links.new(comb.outputs["Vector"], env.inputs["Vector"])
    return env.outputs["Color"]

def setup_world_studio(scene, cam_color=None):
    """Softbox-Studio: kein HDRI, nur ein schwaches neutrales Umgebungslicht (die Softboxen sind eigene Lichter)."""
    sc = bpy.context.scene
    st = scene.get("studio") or {}
    w = sc.world or bpy.data.worlds.new("w")
    sc.world = w
    w.use_nodes = True
    nt = w.node_tree
    nt.nodes.clear()
    bg = nt.nodes.new("ShaderNodeBackground")
    bg.inputs["Color"].default_value = (1.0, 1.0, 1.0, 1.0)
    bg.inputs["Strength"].default_value = AMB_BASE * (2.0 ** float(st.get("ambient", 0.0)))
    out = nt.nodes.new("ShaderNodeOutputWorld")
    base = bg.outputs["Background"]
    rf = st.get("refl")
    if rf and rf.get("hdri") and os.path.exists(rf["hdri"]):
        # Spiegelungs-Bild: ein Panorama, das nur in Spiegelungen auftaucht (Glossy-Strahlen), beleuchtet aber nichts
        img, mean = stats_for(rf["hdri"])
        sf = max(0.0, min(1.0, float(rf.get("soft", 0.0))))             # wie beim HDRI-Licht
        if sf > 0.0005:
            img = blurred_env(img, rf["hdri"], sf)
        env_col = add_env_color(nt, img, float(rf.get("rot", 180)), float(rf.get("scale", 1.0)), float(rf.get("tilt", 0.0)))
        bgr = nt.nodes.new("ShaderNodeBackground")
        bgr.inputs["Strength"].default_value = min(max(0.72 / max(mean, 1e-4), 0.25), 4.0) * (2.0 ** float(rf.get("ev", 0.0)))
        hc = max(0.0, min(1.0, float(rf.get("color", 0.0))))     # 0 = nur Hell und Dunkel, 1 = Originalfarben des Studios
        if hc < 0.999:
            bw = nt.nodes.new("ShaderNodeRGBToBW")
            nt.links.new(env_col, bw.inputs["Color"])
            mx = nt.nodes.new("ShaderNodeMix")
            mx.data_type = "RGBA"
            mx.inputs[0].default_value = 1.0 - hc
            cin = [s_ for s_ in mx.inputs if s_.type == "RGBA"]
            nt.links.new(env_col, cin[0])
            nt.links.new(bw.outputs["Val"], cin[1])
            nt.links.new([s_ for s_ in mx.outputs if s_.type == "RGBA"][0], bgr.inputs["Color"])
        else:
            nt.links.new(env_col, bgr.inputs["Color"])
        lpg = nt.nodes.new("ShaderNodeLightPath")
        mixg = nt.nodes.new("ShaderNodeMixShader")
        nt.links.new(lpg.outputs["Is Glossy Ray"], mixg.inputs["Fac"])
        nt.links.new(bg.outputs["Background"], mixg.inputs[1])
        nt.links.new(bgr.outputs["Background"], mixg.inputs[2])
        base = mixg.outputs["Shader"]
    if cam_color is None:
        nt.links.new(base, out.inputs["Surface"])
    else:
        apply_backdrop(nt, base, cam_color, out)

def setup_studio(scene):
    """Softbox-Studio: bis zu vier rechteckige Flächenlichter, vom Betrachter aus gesehen links/rechts, Höhe, Abstand.
    Die Helligkeit gilt für die Lichtfläche selbst (so sieht man in Spiegelungen gleich helle Softboxen, egal wie groß oder weit weg)."""
    sc = bpy.context.scene
    st = scene.get("studio")
    objs = S.setdefault("studio_objs", [])
    on = bool(st and st.get("on"))
    boxes = (st.get("boxes") if on else None) or []
    while len(objs) < len(boxes):
        ld = bpy.data.lights.new("softbox%d" % len(objs), "AREA")
        o = bpy.data.objects.new("softbox%d" % len(objs), ld)
        sc.collection.objects.link(o)
        o.visible_camera = False       # die Kamera sieht die Lampe nicht
        objs.append(o)
    for o in objs:
        o.hide_render = True
    if not on:
        return
    yaw = math.radians(float(scene.get("yaw", 0)))
    dm = S["dim"]
    maxd = max(dm.x, dm.y, dm.z)
    aim = Vector((0, 0, dm.z * 0.45))
    v = S["cam"].location - aim
    az0 = math.atan2(v.y, v.x)
    for o, bx in zip(objs, boxes):
        if not bx.get("on", True):
            continue
        o.hide_render = False
        az = az0 + math.radians(float(bx.get("side", 0)))
        el = math.radians(min(max(float(bx.get("height", 30)), -10.0), 89.0))
        r = max(float(bx.get("dist", 2.0)), 0.5) * maxd
        d0 = Vector((math.cos(el) * math.cos(az), math.cos(el) * math.sin(az), math.sin(el)))
        pos = aim + d0 * r
        o.location = pos
        o.rotation_euler = (aim - pos).to_track_quat("-Z", "Y").to_euler()
        ld = o.data
        ld.shape = "RECTANGLE"
        wdt = max(float(bx.get("w", 1.0)), 0.05) * maxd
        hgt = max(float(bx.get("h", 1.0)), 0.05) * maxd
        ld.size, ld.size_y = wdt, hgt
        ld.energy = STUDIO_K * wdt * hgt * (2.0 ** float(bx.get("ev", 0.0)))
        ld.color = tuple(srgb_to_lin(hexrgb(bx.get("color", "#FFFFFF"))))
        ld.use_shadow = True

STUDIO_K = 18.0
AMB_BASE = 0.25

def backdrop_only(nt, lp):
    """1 für Strahlen, die nur durch Durchsichtiges gelaufen sind (Transmission Depth > 0, kein Streulicht, keine Spiegelung davor),
    sonst 0. Ohne das sieht man durch Glas die Beleuchtung statt der Hintergrundfarbe, das Glas wirkt wie Rauchglas."""
    def m(op, a, b=None):
        n = nt.nodes.new("ShaderNodeMath")
        n.operation = op
        for i, v in ((0, a), (1, b)):
            if v is None: continue
            if isinstance(v, (int, float)): n.inputs[i].default_value = v
            else: nt.links.new(v, n.inputs[i])
        return n.outputs[0]
    try:
        tr = m("GREATER_THAN", lp.outputs["Transmission Depth"], 0.5)
        nd = m("LESS_THAN", lp.outputs["Diffuse Depth"], 0.5)
        ng = m("LESS_THAN", lp.outputs["Glossy Depth"], 0.5)
        return m("MULTIPLY", tr, m("MULTIPLY", nd, ng))
    except Exception:
        return None

def neutral_inverse(rgb):
    """Szenenfarbe (linear), die nach der Tonwertkurve "Khronos PBR Neutral" die Anzeigefarbe rgb (0..1, sRGB-kodiert) ergibt.
    Ab fast Weiß viel heller, damit auch durch Glas reines Weiß ankommt."""
    t = [min(c, 0.999) for c in srgb_to_lin(rgb)]
    peak_t = max(t)
    if peak_t >= 0.76:                       # oberer Bereich: Stauchung und leichte Entsättigung zurückrechnen
        peak = 0.0576 / (1.0 - peak_t) + 0.52
        g = 1.0 - 1.0 / (0.15 * (peak - peak_t) + 1.0)
        t = [max((c - peak_t * g) / (1.0 - g), 0.0) * peak / peak_t for c in t]
    m = min(t)                               # unterer Bereich: die Kurve zieht einen kleinen Sockel ab
    off = 0.04 if m >= 0.04 else math.sqrt(max(m, 0.0) / 6.25) - m
    return [min(c + off, 64.0) for c in t]

def apply_backdrop(nt, base, cam_color, out):
    """Hintergrundfarbe für Kamerastrahlen und für Strahlen, die nur durch Glas gelaufen sind. Durch Glas wird die Farbe so
    gerechnet, dass sie nach der Tonwertkurve genau der gewünschten Anzeigefarbe entspricht (Weiß 1.0 würde sonst nicht ganz weiß). Dazu rund 15 %
    Zuschlag für das, was das Glas schluckt. Spiegelungen und Streulicht sehen weiter die Beleuchtung."""
    lp = nt.nodes.new("ShaderNodeLightPath")
    bgc = nt.nodes.new("ShaderNodeBackground")
    bgc.inputs["Color"].default_value = srgb_to_lin(hexrgb(cam_color)) + [1]
    bgc.inputs["Strength"].default_value = 1.0
    mix1 = nt.nodes.new("ShaderNodeMixShader")
    nt.links.new(lp.outputs["Is Camera Ray"], mix1.inputs["Fac"])
    nt.links.new(base, mix1.inputs[1])
    nt.links.new(bgc.outputs["Background"], mix1.inputs[2])
    only = backdrop_only(nt, lp)
    if only is None:
        nt.links.new(mix1.outputs["Shader"], out.inputs["Surface"])
        return
    bgt = nt.nodes.new("ShaderNodeBackground")
    bgt.inputs["Color"].default_value = [c / 0.85 for c in neutral_inverse(hexrgb(cam_color)[:3])] + [1]
    bgt.inputs["Strength"].default_value = 1.0
    mix2 = nt.nodes.new("ShaderNodeMixShader")
    nt.links.new(only, mix2.inputs["Fac"])
    nt.links.new(mix1.outputs["Shader"], mix2.inputs[1])
    nt.links.new(bgt.outputs["Background"], mix2.inputs[2])
    nt.links.new(mix2.outputs["Shader"], out.inputs["Surface"])

def setup_world(scene, cam_color=None):
    st_ = scene.get("studio")
    if st_ and st_.get("on"):
        return setup_world_studio(scene, cam_color)
    sc = bpy.context.scene
    path = scene["hdri"]
    img, mean = stats_for(path)
    strength = min(max(0.72 / max(mean, 1e-4), 0.25), 4.0) * (2.0 ** float(scene.get("brightness", 0)))
    w = sc.world or bpy.data.worlds.new("w")
    sc.world = w
    w.use_nodes = True
    nt = w.node_tree
    nt.nodes.clear()
    tc = nt.nodes.new("ShaderNodeTexCoord")
    mp = nt.nodes.new("ShaderNodeMapping")
    mp.inputs["Rotation"].default_value[2] = math.radians(float(scene.get("hdri_rot", 180)))
    hs = float(scene.get("hdri_scale", 1.0))
    if abs(hs - 1.0) < 0.01:
        env = nt.nodes.new("ShaderNodeTexEnvironment")
        env.image = img
        env_vec_in = env.inputs["Vector"]
    else:
        # Größe der Lichtstimmung: Panorama um die Bildmitte zoomen (hs > 1 = größere Lichtquellen)
        sep = nt.nodes.new("ShaderNodeSeparateXYZ")
        nt.links.new(mp.outputs["Vector"], sep.inputs["Vector"])
        def mth(op, a=None, b=None, clamp=False):
            n = nt.nodes.new("ShaderNodeMath")
            n.operation = op
            if a is not None:
                if isinstance(a, (int, float)): n.inputs[0].default_value = a
                else: nt.links.new(a, n.inputs[0])
            if b is not None:
                if isinstance(b, (int, float)): n.inputs[1].default_value = b
                else: nt.links.new(b, n.inputs[1])
            return n.outputs[0]
        negy = mth("MULTIPLY", sep.outputs["Y"], -1.0)      # wie die Environment-Textur (Größe 1,00)
        u = mth("ADD", mth("DIVIDE", mth("ARCTAN2", negy, sep.outputs["X"]), 2 * math.pi), 0.5)
        hxy = mth("SQRT", mth("ADD", mth("MULTIPLY", sep.outputs["X"], sep.outputs["X"]), mth("MULTIPLY", sep.outputs["Y"], sep.outputs["Y"])))
        v = mth("ADD", mth("DIVIDE", mth("ARCTAN2", sep.outputs["Z"], hxy), math.pi), 0.5)
        k = 1.0 / hs
        u2 = mth("ADD", mth("MULTIPLY", mth("SUBTRACT", u, 0.5), k), 0.5)
        v2 = mth("ADD", mth("MULTIPLY", mth("SUBTRACT", v, 0.5), k), 0.5)
        comb = nt.nodes.new("ShaderNodeCombineXYZ")
        nt.links.new(u2, comb.inputs["X"])
        nt.links.new(v2, comb.inputs["Y"])
        env = nt.nodes.new("ShaderNodeTexImage")
        env.image = img
        env.interpolation = "Linear"
        env.extension = "REPEAT"
        nt.links.new(comb.outputs["Vector"], env.inputs["Vector"])
        env_vec_in = None
    bg = nt.nodes.new("ShaderNodeBackground")
    bg.inputs["Strength"].default_value = strength
    out = nt.nodes.new("ShaderNodeOutputWorld")
    tilt = float(scene.get("hdri_tilt", 0))
    height = float(scene.get("hdri_height", 0))
    src = raise_env(nt, tc.outputs["Generated"], height)
    if abs(tilt) > 0.01:
        # Licht kippen um die waagerechte Achse (X), danach um die senkrechte Achse drehen
        mt = nt.nodes.new("ShaderNodeMapping")
        mt.inputs["Rotation"].default_value[0] = math.radians(tilt)
        nt.links.new(src, mt.inputs["Vector"])
        nt.links.new(mt.outputs["Vector"], mp.inputs["Vector"])
    else:
        nt.links.new(src, mp.inputs["Vector"])
    if env_vec_in is not None:
        nt.links.new(mp.outputs["Vector"], env_vec_in)
    # Farbigkeit des Lichts: 1 = Originalfarben, 0 = nur Hell und Dunkel (Helligkeit bleibt erhalten, der Farbstich verschwindet)
    hc = max(0.0, min(1.0, float(scene.get("hdri_color", 1.0))))
    if hc < 0.999:
        bw = nt.nodes.new("ShaderNodeRGBToBW")
        nt.links.new(env.outputs["Color"], bw.inputs["Color"])
        mx = nt.nodes.new("ShaderNodeMix")
        mx.data_type = "RGBA"
        mx.inputs[0].default_value = 1.0 - hc
        cin = [s_ for s_ in mx.inputs if s_.type == "RGBA"]
        nt.links.new(env.outputs["Color"], cin[0])
        nt.links.new(bw.outputs["Val"], cin[1])
        nt.links.new([s_ for s_ in mx.outputs if s_.type == "RGBA"][0], bg.inputs["Color"])
    else:
        nt.links.new(env.outputs["Color"], bg.inputs["Color"])
    src_out = bg.outputs["Background"]
    sf = max(0.0, min(1.0, float(scene.get("hdri_soft", 0.0))))            # Regler 100 % = sehr weich (rund 30 Grad)
    if sf > 0.0005:
        # Weichheit der Spiegelung: Glossy-Strahlen sehen eine weichgezeichnete Kopie des Panoramas, die Beleuchtung bleibt unverändert
        bimg = blurred_env(img, path, sf)
        bcol = add_env_color(nt, bimg, float(scene.get("hdri_rot", 180)), hs, tilt, height)
        if hc < 0.999:
            bbw = nt.nodes.new("ShaderNodeRGBToBW")
            nt.links.new(bcol, bbw.inputs["Color"])
            bmx = nt.nodes.new("ShaderNodeMix")
            bmx.data_type = "RGBA"
            bmx.inputs[0].default_value = 1.0 - hc
            bci = [s_ for s_ in bmx.inputs if s_.type == "RGBA"]
            nt.links.new(bcol, bci[0])
            nt.links.new(bbw.outputs["Val"], bci[1])
            bcol = [s_ for s_ in bmx.outputs if s_.type == "RGBA"][0]
        bgb = nt.nodes.new("ShaderNodeBackground")
        bgb.inputs["Strength"].default_value = strength
        nt.links.new(bcol, bgb.inputs["Color"])
        lpg = nt.nodes.new("ShaderNodeLightPath")
        mg = nt.nodes.new("ShaderNodeMixShader")
        nt.links.new(lpg.outputs["Is Glossy Ray"], mg.inputs["Fac"])
        nt.links.new(bg.outputs["Background"], mg.inputs[1])
        nt.links.new(bgb.outputs["Background"], mg.inputs[2])
        src_out = mg.outputs["Shader"]
    if cam_color is None:
        nt.links.new(src_out, out.inputs["Surface"])
    else:
        apply_backdrop(nt, src_out, cam_color, out)

# ---------------------------------------------------------------- Kamera
def setup_camera(scene, aspect):
    sc = bpy.context.scene
    yaw = math.radians(float(scene.get("yaw", 0)))
    S["rot"].rotation_euler.z = yaw
    bpy.context.view_layer.update()
    R = Matrix.Rotation(yaw, 3, "Z")
    cam = S["cam"]
    cd = cam.data
    cd.lens = float(scene.get("focal", 70))
    cd.clip_start, cd.clip_end = 0.001, 3000
    ortho = bool(scene.get("ortho", False))
    cd.type = "ORTHO" if ortho else "PERSP"
    dof = 0.0 if ortho else float(scene.get("dof", 0))
    cd.dof.use_dof = dof > 0.01
    # bis 1,0 wie bisher (Blende 32 bis 4), darüber hinaus bis Blende 0,5 für sehr starke Unschärfe
    cd.dof.aperture_fstop = 32 - 28 * dof if dof <= 1.0 else 4.0 * 2.0 ** (-3.0 * (dof - 1.0))
    az, el = math.radians(float(scene.get("az", 40))), math.radians(float(scene.get("el", 22)))
    base = Vector((0, 0, S["dim"].z * 0.45))
    direction = Vector((math.sin(az) * math.cos(el), -math.cos(az) * math.cos(el), math.sin(el)))
    # Hüllquader des Modells (wie in der Schnellansicht), mit der Modelldrehung gedreht: so passen beide Ansichten zusammen
    dm = S["dim"]
    pts = [R @ Vector((sx * dm.x / 2, sy * dm.y / 2, z)) for sx in (-1, 1) for sy in (-1, 1) for z in (0.0, dm.z)]
    if ortho:
        # ohne Perspektive: Abstand spielt keine Rolle, der Ausschnitt kommt aus ortho_scale
        cam.location = base + direction * 10.0
        cam.rotation_euler = (base - cam.location).to_track_quat("-Z", "Y").to_euler()
        bpy.context.view_layer.update()
        Rm = cam.matrix_world.to_3x3()
        right, upv = Rm.col[0], Rm.col[1]
        ex = max(abs((p_ - base).dot(right)) for p_ in pts)
        ey = max(abs((p_ - base).dot(upv)) for p_ in pts)
        asp = max(float(aspect), 0.05)
        half_h = max(ey, ex / asp) / 0.82 / max(float(scene.get("zoom", 1.0)), 0.05)
        cd.ortho_scale = 2.0 * half_h * (asp if asp >= 1 else 1.0)
        off = R @ Vector(scene.get("target", [0, 0, 0]))
        target = base + off
        cam.location = target + direction * 10.0
        cam.rotation_euler = (target - cam.location).to_track_quat("-Z", "Y").to_euler()
        bpy.context.view_layer.update()
        cd.dof.focus_distance = 10.0
        return
    d = 3.0
    for _ in range(6):
        cam.location = base + direction * d
        cam.rotation_euler = (base - cam.location).to_track_quat("-Z", "Y").to_euler()
        bpy.context.view_layer.update()
        ext = 0.0
        for p in pts:
            v = world_to_camera_view(sc, cam, p)
            ext = max(ext, abs(v.x - 0.5) * 2, abs(v.y - 0.5) * 2)
        if ext < 1e-4:
            break
        d = min(max(d * ext / 0.82, 0.3), 60)
    d = d / max(float(scene.get("zoom", 1.0)), 0.05)
    off = R @ Vector(scene.get("target", [0, 0, 0]))
    target = base + off
    cam.location = target + direction * d
    cam.rotation_euler = (target - cam.location).to_track_quat("-Z", "Y").to_euler()
    bpy.context.view_layer.update()
    fp = scene.get("focus")
    if fp:
        cd.dof.focus_distance = max((R @ Vector(fp) - cam.location).length, 0.001)
    else:
        cd.dof.focus_distance = (target - cam.location).length


def setup_fill(scene):
    """Aufhelllicht: eine Flächenlampe, die vom Betrachter aus gesehen links/rechts und in einer Höhe steht und auf einen Punkt zielt."""
    sc = bpy.context.scene
    fl = scene.get("fill")
    obj = S.get("fill_obj")
    if not fl or not fl.get("on"):
        if obj is not None:
            obj.hide_render = True
        return
    if obj is None:
        ld = bpy.data.lights.new("fill", "AREA")
        obj = bpy.data.objects.new("fill", ld)
        sc.collection.objects.link(obj)
        S["fill_obj"] = obj
    obj.hide_render = False
    ld = obj.data
    yaw = math.radians(float(scene.get("yaw", 0)))
    R = Matrix.Rotation(yaw, 3, "Z")
    dm = S["dim"]
    maxd = max(dm.x, dm.y, dm.z)
    aim_l = fl.get("aim")
    aim = R @ Vector(aim_l) if aim_l else Vector((0, 0, dm.z * 0.45))
    cam = S["cam"]
    v = cam.location - aim
    nl = fl.get("normal")
    if nl and aim_l:
        # Zielfläche gewählt: das Licht steht im Spiegelwinkel der Fläche (so entsteht der Glanz genau dort, wo man hinsieht).
        # Seite und Höhe sind dann Abweichungen von diesem Winkel.
        c = v.normalized()
        nw = (R @ Vector(nl)).normalized()
        if nw.dot(c) < 0:
            nw = -nw
        rv = (nw * (2.0 * nw.dot(c)) - c).normalized()
        az = math.atan2(rv.y, rv.x) + math.radians(float(fl.get("side", 0)))
        el = math.asin(max(-1.0, min(1.0, rv.z))) + math.radians(float(fl.get("height", 0)))
        # Bei Blick von oben auf eine senkrechte Fläche liegt der Spiegelwinkel unter dem Horizont: die Lampe darf dorthin
        el = min(max(el, math.radians(-80.0)), math.radians(88.0))
    else:
        az = math.atan2(v.y, v.x) + math.radians(float(fl.get("side", 35)))
        el = math.radians(min(max(float(fl.get("height", 30)), 2.0), 88.0))
    r = max(float(fl.get("dist", 2.0)), 0.3) * maxd
    d0 = Vector((math.cos(el) * math.cos(az), math.cos(el) * math.sin(az), math.sin(el)))
    pos = aim + d0 * r
    obj.location = pos
    obj.rotation_euler = (aim - pos).to_track_quat("-Z", "Y").to_euler()
    # Steht die Lampe tief, würde der Boden sie verdecken: dann zählen für sie nur die Teile des Modells
    linked = None
    if el < math.radians(2.0):
        linked = bpy.data.collections.get("fill_nur_modell") or bpy.data.collections.new("fill_nur_modell")
        for m_ in S["meshes"]:
            if m_.name not in linked.objects:
                linked.objects.link(m_)
    obj.light_linking.receiver_collection = linked
    obj.light_linking.blocker_collection = linked
    ld.shape = "SQUARE"
    ld.size = max(float(fl.get("size", 1.0)), 0.05) * maxd
    # Die Leistung wächst mit dem Quadrat des Abstands: gleiche Helligkeit am Zielpunkt, egal wie weit das Licht steht
    ld.energy = 45.0 * r * r * (2.0 ** float(fl.get("ev", 0.0)))
    warm = max(-1.0, min(1.0, float(fl.get("warm", 0.0))))
    ld.color = (1.0, 0.86, 0.70) if warm > 0 else (0.72, 0.86, 1.0)
    if abs(warm) < 0.001:
        ld.color = (1.0, 1.0, 1.0)
    else:
        w0 = (1.0, 1.0, 1.0)
        tgt = ld.color
        ld.color = tuple(w0[i] + (tgt[i] - w0[i]) * abs(warm) for i in range(3))
    obj.visible_camera = False     # die Lampe selbst bleibt unsichtbar, in glänzenden Flächen spiegelt sie sich

# ---------------------------------------------------------------- Rendern
def gpu_on():
    sc = bpy.context.scene
    try:
        prefs = bpy.context.preferences.addons["cycles"].preferences
        prefs.compute_device_type = "METAL"
        prefs.get_devices()
        for d in prefs.devices:
            d.use = True
        sc.cycles.device = "GPU"
    except Exception as e:
        say("WARN", i18n("GPU nicht verfügbar: %s", "GPU not available: %s") % e)

def render_png(path, w, h, samples, denoise, bounces, depth16, transparent=True):
    sc = bpy.context.scene
    sc.render.engine = "CYCLES"
    gpu_on()
    if kernel_watch not in bpy.app.handlers.render_stats:
        bpy.app.handlers.render_stats.append(kernel_watch)
    sc.cycles.samples = samples
    sc.cycles.use_adaptive_sampling = True
    sc.cycles.adaptive_threshold = 0.01
    sc.cycles.use_denoising = denoise
    sc.cycles.max_bounces = bounces
    sc.render.resolution_x, sc.render.resolution_y = w, h
    sc.render.resolution_percentage = 100
    sc.view_settings.view_transform = "Khronos PBR Neutral"     # hält Produktfarben echt (AgX bleicht kräftige Farben aus)
    sc.view_settings.look = "None"
    sc.render.film_transparent = transparent
    r = sc.render.image_settings
    r.file_format, r.color_mode, r.color_depth = "PNG", "RGBA", "16" if depth16 else "8"
    sc.render.filepath = path
    if S.get("prog"):
        S["prog"]["tile"] = -1
    bpy.ops.render.render(write_still=True)
    if S.get("prog"):
        S["prog"]["done"] += samples

def box_mean(a, k=5):
    """Mittelwert über k x k Pixel (Rand wird wiederholt)."""
    r = k // 2
    sq = a.ndim == 3
    ap = np.pad(a, ((r, r), (r, r), (0, 0)) if sq else ((r, r), (r, r)), mode="edge")
    out = np.zeros_like(a, dtype=np.float32)
    for dy in range(k):
        for dx in range(k):
            out += ap[dy:dy + a.shape[0], dx:dx + a.shape[1]]
    return out / (k * k)

def despeckle_alpha(al, punkte=False):
    """Einzelne fast unsichtbare Rauschpunkte (Deckkraft unter ca. 6 %) weit weg von allem anderen entfernen.
    Ein weicher Schatten bleibt erhalten, weil dort auch die Umgebung nicht leer ist."""
    out = al.copy()
    for _ in range(3):                       # mehrere Durchgänge: Punkte, die erst nach dem Entfernen der Nachbarn einzeln stehen
        near = box_mean(out, 7)
        speck = (out < 0.06) & (near < 0.012)
        out[speck] = 0.0
    if punkte:
        # Kleine Flecken im Leeren (Vorschau mit weicher Spiegelung, etwa 5 x 5 Pixel): Umgebung (9 x 9) überwiegend leer.
        # Deckende Teile des Modells (ab 40 %) und zusammenhängende Schatten bleiben unberührt.
        for _ in range(3):                   # dicht stehende Punkte fallen erst im zweiten oder dritten Durchgang
            ys, xs = np.nonzero((out > 0.008) & (out < 0.4) & (box_mean(out, 7) < 0.06))
            ap = np.pad(out, 4, mode="edge")
            weg = np.zeros(len(ys), dtype=bool)
            for i in range(0, len(ys), 100000):       # in Portionen, spart Speicher
                y_, x_ = ys[i:i + 100000], xs[i:i + 100000]
                med = np.median(np.stack([ap[y_ + dy, x_ + dx] for dy in range(9) for dx in range(9)]), axis=0)
                weg[i:i + 100000] = med < 0.006
            out[ys[weg], xs[weg]] = 0.0
    return out

def edge_fade_mask(w, h, pad, fade):
    """Faktor 1 im Bild, zum äußeren Rand der Vergrößerung hin sehr weich auf 0 (nur Seiten mit fade=True).
    Zeile 0 ist unten (so liefert Blender das Bild). pad = links, rechts, oben, unten."""
    if not pad or not fade or not any(fade):
        return None
    pl, pr, pt, pb = [int(v) for v in pad]
    def ramp(n_total, p_lo, p_hi, f_lo, f_hi):
        v = np.ones(n_total, dtype=np.float32)
        def side(p, idx_from_frame):
            u = np.clip(idx_from_frame / float(p), 0.0, 1.0)         # 0 am Bildrand, 1 am äußeren Rand
            u = np.clip((u - 0.12) / 0.88, 0.0, 1.0)                  # erst ein Stück hinter dem Bild beginnen
            t = 1.0 - u
            return t * t * t * (t * (t * 6.0 - 15.0) + 10.0)          # Smootherstep: sanfter Anfang und Ende
        if f_lo and p_lo > 0:
            v[:p_lo] = side(p_lo, np.arange(p_lo - 1, -1, -1, dtype=np.float32) + 0.5)
        if f_hi and p_hi > 0:
            v[n_total - p_hi:] = side(p_hi, np.arange(p_hi, dtype=np.float32) + 0.5)
        return v
    fx = ramp(w, pl, pr, fade[0], fade[1])
    fy = ramp(h, pb, pt, fade[3], fade[2])      # Zeile 0 = unten
    return (fy[:, None] * fx[None, :]).astype(np.float32)

def _box_blur_axis(a, r, axis):
    """Mittelwert über 2r+1 Pixel entlang einer Achse (Rand wird wiederholt), über Summentabelle: schnell auch bei großen Bildern."""
    if r < 1:
        return a
    pw = [(0, 0)] * a.ndim
    pw[axis] = (r + 1, r)
    p = np.pad(a, pw, mode="edge")
    c = np.cumsum(p, axis=axis, dtype=np.float64)
    n = a.shape[axis]
    hi = np.take(c, np.arange(2 * r + 1, 2 * r + 1 + n), axis=axis)
    lo = np.take(c, np.arange(0, n), axis=axis)
    return ((hi - lo) / (2 * r + 1)).astype(np.float32)

def gauss_blur_img(a, sigma):
    """Weichzeichner (Gauß als drei Kastenfilter je Richtung). sigma in Pixeln."""
    if sigma < 0.5:
        return a
    wi = math.sqrt(12.0 * sigma * sigma / 3.0 + 1.0)
    r = max(1, int((wi - 1) / 2 + 0.5))
    out = a
    for _ in range(3):
        out = _box_blur_axis(out, r, 0)
        out = _box_blur_axis(out, r, 1)
    return out

def load_photo(path, w, h, blur, tilt=0.0, focus_y=0.6):
    """Hintergrundfoto als Anzeigewerte (0..1, wie die PNGs der Pipeline) in der Größe w x h: bildfüllend, mittig beschnitten.
    blur 0..1 = Stärke des Weichzeichners (100 % = 3 % der langen Bildseite als Radius). Liefert (Bild, mittlere Farbe als Hex)."""
    key = (path, os.path.getmtime(path), w, h, round(float(blur), 3), round(float(tilt), 3), round(float(focus_y), 3))
    cache = S.setdefault("photo", {})
    if key in cache:
        return cache[key]
    img = bpy.data.images.load(path)
    img.colorspace_settings.name = "Non-Color"
    pw, ph = img.size
    if pw < 1 or ph < 1:
        bpy.data.images.remove(img)
        raise RuntimeError(i18n("Das Hintergrundfoto lässt sich nicht lesen", "The background photo cannot be read"))
    sc_ = max(w / pw, h / ph)
    nw, nh = max(int(math.ceil(pw * sc_)), w), max(int(math.ceil(ph * sc_)), h)
    img.scale(nw, nh)
    a = np.array(img.pixels[:], dtype=np.float32).reshape(nh, nw, 4)[..., :3]
    bpy.data.images.remove(img)
    x0, y0 = (nw - w) // 2, (nh - h) // 2
    a = np.ascontiguousarray(a[y0:y0 + h, x0:x0 + w])
    if float(blur) > 0.004:
        a = gauss_blur_img(a, (float(blur) ** 1.5) * 0.03 * max(w, h))
    m = np.clip(a[::max(1, h // 64), ::max(1, w // 64)].reshape(-1, 3).mean(axis=0), 0.0, 1.0)
    if float(tilt) > 0.004:
        # Tilt-Shift: auf der Höhe des Fokuspunkts scharf (Band von +-6 % der Bildhöhe), nach oben und unten zunehmend weich.
        # Vier Weichzeichner-Stufen, zeilenweise ineinander überblendet.
        smax = float(tilt) * 0.025 * max(w, h)
        levels = [a] + [gauss_blur_img(a, smax * k / 3.0) for k in (1, 2, 3)]
        yy = (np.arange(h, dtype=np.float32) + 0.5) / h
        amt = np.clip((np.abs(yy - float(focus_y)) - 0.06) / 0.45, 0.0, 1.0)
        pos = amt * 3.0
        i0 = np.minimum(pos.astype(np.int32), 2)
        fr = (pos - i0)[:, None, None]
        out = np.empty_like(a)
        for i in range(3):
            rows = np.where(i0 == i)[0]
            if len(rows):
                out[rows] = levels[i][rows] * (1 - fr[rows]) + levels[i + 1][rows] * fr[rows]
        a = out
    hexm = "#%02X%02X%02X" % tuple(int(round(v * 255)) for v in m)
    for k in list(cache):
        del cache[k]
    cache[key] = (a, hexm)
    return cache[key]

def read_rgba(path):
    img = bpy.data.images.load(path)
    img.colorspace_settings.name = "Non-Color"   # Rohwerte lesen: 16-Bit-PNGs kämen sonst linear zurück und das Endbild wäre zu dunkel
    w, h = img.size
    a = np.array(img.pixels[:], dtype=np.float32).reshape(h, w, 4)
    bpy.data.images.remove(img)
    return a

def write_rgba(arr, path):
    h, w = arr.shape[:2]
    im = bpy.data.images.new("o", w, h, alpha=True)
    im.colorspace_settings.name = "sRGB"
    im.alpha_mode = "STRAIGHT"
    im.pixels = arr.ravel().tolist()
    im.filepath_raw = path
    im.file_format = "PNG"
    im.save()
    bpy.data.images.remove(im)

def cove_mesh():
    """Hohlkehle: Ring um den ebenen Boden, der sanft in eine Wand übergeht (kein harter Horizont)."""
    import math
    r0, rc, H = 30.0, 10.0, 10.0
    prof = [(r0, 0.0)]
    N = 28
    for i in range(1, N + 1):
        a = (math.pi / 2) * i / N
        prof.append((r0 + rc * math.sin(a), rc * (1 - math.cos(a))))
    prof.append((r0 + rc, rc + H))
    seg = 96
    verts = []
    for rr, zz in prof:
        for k in range(seg):
            t = 2 * math.pi * k / seg
            verts.append((rr * math.cos(t), rr * math.sin(t), zz))
    faces = []
    for j in range(0, len(prof) - 1):
        a0, b0 = j * seg, (j + 1) * seg
        for k in range(seg):
            k2 = (k + 1) % seg
            faces.append((a0 + k, b0 + k, b0 + k2, a0 + k2))
    me = bpy.data.meshes.new("cove")
    me.from_pydata(verts, [], faces)
    me.update()
    for p_ in me.polygons:
        p_.use_smooth = True
    return me

def floor_material(color, rough, strength=1.0):
    m = bpy.data.materials.new("floor_gloss")
    m.use_nodes = True
    b = m.node_tree.nodes["Principled BSDF"]
    b.inputs["Base Color"].default_value = srgb_to_lin(hexrgb(color)) + [1]
    b.inputs["Roughness"].default_value = 0.6
    # Klarlackschicht darüber: sie liefert die eigentliche Spiegelung (Rauheit vom Regler, hoher IOR = deutlich sichtbar)
    for k, v in (("Coat Weight", min(max(strength, 0.0), 1.0)), ("Coat Roughness", rough), ("Coat IOR", 3.0)):
        if k in b.inputs:
            b.inputs[k].default_value = v
    return m

def upscale2(a, w, h):
    """Verdoppelt ein weiches Bild (Pixel wiederholen, dann leicht glätten) und schneidet auf w x h zu."""
    b = np.repeat(np.repeat(a, 2, axis=0), 2, axis=1)[:h, :w]
    p = np.pad(b, ((1, 1), (1, 1), (0, 0)), mode="edge")
    b = (p[:-2, 1:-1] + 2 * p[1:-1, 1:-1] + p[2:, 1:-1]) / 4
    p = np.pad(b, ((0, 0), (1, 1), (0, 0)), mode="edge")
    return ((p[:, :-2] + 2 * p[:, 1:-1] + p[:, 2:]) / 4).astype(np.float32)

def rotated_shadow(arr, scene, base, w, h, samples, final, fl, color):
    """„Schatten drehen“: Der Boden wird ein zweites Mal mit gedrehtem Licht gerechnet (Modell unsichtbar, wirft aber Schatten).
    Das Modell stammt weiter aus dem Hauptbild, seine Beleuchtung bleibt also gleich."""
    meshes = S["meshes"]
    fl.hide_render = True
    render_png(base + "__mk.png", w, h, 16 if final else 6, False, 4, False)      # nur Modell: Maske
    mk = read_rgba(base + "__mk.png")[..., 3:4]
    os.remove(base + "__mk.png")
    fl.hide_render = False
    try:
        setup_world(dict(scene, hdri_rot=float(scene.get("hdri_rot", 180)) + float(scene["shadow_rot"])), color)
        for o in meshes:
            o.visible_camera = False
        p = base + "__s.png"
        # Schatten sind weich: in der Vorschau genügt die halbe Auflösung, im Endbild genügen weniger Samples
        sw, sh_ = (w, h) if final else ((w + 1) // 2, (h + 1) // 2)
        render_png(p, sw, sh_, min(max(samples // 4, 32), 128) if final else max(samples // 3, 8), True, 4, False)
        sh = read_rgba(p)
        os.remove(p)
        if not final:
            sh = upscale2(sh, w, h)
    finally:
        for o in meshes:
            o.visible_camera = o.name not in S.get("hidden", ())
        setup_world(scene, color)
    out = arr.copy()
    out[..., :3] = np.where(mk > 0.5, arr[..., :3], sh[..., :3])
    out[..., 3] = np.clip(mk[..., 0] + (1 - mk[..., 0]) * sh[..., 3], 0, 1)
    return out

def blur_gauss(a, sigma):
    """Weichzeichnen (Höhe x Breite x Kanäle), angenähert durch dreimal Mitteln in beiden Richtungen."""
    r = max(int(round(sigma)), 1)
    for _ in range(3):
        for ax in (0, 1):
            pad = [(0, 0)] * a.ndim
            pad[ax] = (r + 1, r)
            c = np.cumsum(np.pad(a, pad, mode="constant"), axis=ax, dtype=np.float64)
            n = a.shape[ax]
            hi = np.take(c, range(2 * r + 1, 2 * r + 1 + n), axis=ax)
            lo = np.take(c, range(0, n), axis=ax)
            a = ((hi - lo) / (2 * r + 1)).astype(np.float32)
    return a

def add_glow(arr, base, w, h, fl, cv):
    """Lichtschein um leuchtende Teile (LED, Neonröhre): nur diese Teile als Maske rechnen, weichzeichnen, darüberlegen."""
    def strength(o):
        m_ = o.active_material
        b_ = m_.node_tree.nodes.get("Principled BSDF") if m_ and m_.node_tree else None
        if not b_:
            return 0.0
        v = float(m_.get("lamp", b_.inputs["Emission Strength"].default_value))
        return v if "lamp" in m_.keys() or v >= 0.25 else 0.0
    lit = [o for o in S["meshes"] if strength(o) > 0 and o.name not in S.get("hidden", ())]
    if not lit:
        return arr
    power = max(strength(o) for o in lit)
    hidden = [x for x in (fl, cv) if x is not None and not x.hide_render]
    for x in hidden:
        x.hide_render = True
    others = [o for o in S["meshes"] if o not in lit]
    for o in others:
        o.is_holdout = True        # verdecken den Schein ihrer Rückseite, leuchten selbst nicht
    p = base + "__g.png"
    try:
        render_png(p, w, h, 8, False, 1, False, transparent=True)
        m = read_rgba(p)
    finally:
        for o in others:
            o.is_holdout = False
        for x in hidden:
            x.hide_render = False
    os.remove(p)
    # klein rechnen (ein Schein ist ohnehin weich), das hält auch sehr große Bilder schnell
    k = max(1, max(w, h) // 800)
    H, W = (h // k) * k, (w // k) * k
    src = (np.power(m[:H, :W, :3], 2.6) * m[:H, :W, 3:4]).reshape(H // k, k, W // k, k, 3).mean(axis=(1, 3))
    side = max(src.shape[:2])
    g = 0.45 * blur_gauss(src, side * 0.012) + 1.6 * blur_gauss(src, side * 0.055)
    g = np.clip(g * min((power / 1.5) ** 0.5, 3.0), 0.0, 1.0)
    ys = np.clip((np.arange(h) + 0.5) / k - 0.5, 0, g.shape[0] - 1)
    xs = np.clip((np.arange(w) + 0.5) / k - 0.5, 0, g.shape[1] - 1)
    y0, x0 = ys.astype(int), xs.astype(int)
    y1, x1 = np.minimum(y0 + 1, g.shape[0] - 1), np.minimum(x0 + 1, g.shape[1] - 1)
    fy, fx = (ys - y0)[:, None, None].astype(np.float32), (xs - x0)[None, :, None].astype(np.float32)
    top = g[y0][:, x0] * (1 - fx) + g[y0][:, x1] * fx
    bot = g[y1][:, x0] * (1 - fx) + g[y1][:, x1] * fx
    G = top * (1 - fy) + bot * fy
    # Enger Lichthof passend zur Lampe: 2 x Fläche / Umfang ist beim Knopf der Radius, bei der Röhre die Dicke.
    # Ohne ihn gehen kleine Lämpchen im großen Weichzeichner unter.
    an = m[::k, ::k, 3] > 0.5
    umfang = (np.count_nonzero(an[1:] != an[:-1]) + np.count_nonzero(an[:, 1:] != an[:, :-1])) * (math.pi / 4)
    r0 = 2.0 * np.count_nonzero(an) / max(umfang, 1.0)
    r_ = min(max(r0, 2.0), side * 0.035) * max(power / 4.0, 1.0) ** 0.75      # sehr helle Lampen: auch ein weiterer Hof
    nah = 0.3 * blur_gauss(src, r_ * 0.6) + 0.95 * blur_gauss(src, r_ * 1.5)
    klein = min(max(side * 0.016 / max(r0, 1.0), 0.25), 1.0)      # große Leuchtflächen brauchen kaum zusätzlichen Hof
    nah = nah[y0][:, x0] * klein * min(max((power / 1.3) ** 0.75, 0.6), 5.0) * max(power / 4.0, 1.0) ** 0.6      # Leuchtkraft wirkt auch bei kleinen Lämpchen sichtbar
    G = np.clip(G * (1.0 - 0.85 * m[..., 3:4]) + nah * (1.0 - 0.9 * m[..., 3:4]), 0.0, 1.0)     # auf der Lampe selbst kaum Schein
    t_ = G.max(axis=2, keepdims=True)      # auf hellem Grund hellt Licht kaum auf: die Umgebung nimmt zusätzlich die Lichtfarbe an
    arr[..., :3] *= 1.0 - np.clip(t_ * 1.2, 0.0, 0.8) * (1.0 - G / np.maximum(t_, 1e-4))
    # „Negativ multiplizieren“: hellt Vorhandenes auf; auf durchsichtigem Grund bleibt der Schein als farbiger Hauch
    a = arr[..., 3:4]
    ga = G.max(axis=2, keepdims=True)
    P = arr[..., :3] * a
    P = P + G - P * G
    na = a + ga - a * ga
    out = arr.copy()
    out[..., :3] = np.clip(P / np.maximum(na, 1e-4), 0.0, 1.0)
    out[..., 3:4] = na
    return out

def _shadow_check(scene, out, factor):
    """Misst mit zwei winzigen Vorschauen, wie weit Schatten und Modell über den Bildrand hinausreichen.
    Ergebnis: pad = nötige Zusatzpixel (links, rechts, oben, unten) nur für Seiten, an denen der SCHATTEN abgeschnitten wird."""
    w0, h0 = int(scene["width"]), int(scene["height"])
    q = 240.0 / max(w0, h0)
    ws, hs = max(int(round(w0 * q)), 16), max(int(round(h0 * q)), 16)
    gl, gt = int(ws * factor), int(hs * factor)     # Messrand rund um das Bild
    def probe(no_floor):
        sc2 = dict(scene)
        sc2.update({"width": ws, "height": hs, "pad": [gl, gl, gt, gt], "bg": {"mode": "transparent"}, "preview_samples": 10,
                    "decals": [], "_no_floor": no_floor})
        if no_floor:
            sc2["shadow"] = 1.0
        res = do_render(sc2, out + ("_m" if no_floor else "_s"), "preview")
        a = read_rgba(res["transparent"])[::-1, :, 3]      # Blender liefert die unterste Zeile zuerst: umdrehen, damit oben wirklich oben ist
        os.remove(res["transparent"])
        # Messung robust gegen Rauschen: Deckkraft über 5 x 5 Pixel mitteln. Als Schatten zählt nur, was
        # zusammenhängend vom kräftigen Kern (Modell und dunkler Schatten) ausgeht. Dadurch darf die Schwelle sehr niedrig
        # sein (weicher Auslauf wird erfasst), Einzelpunkte und dünne Streifen im Rauschen zählen nicht.
        sm_ = box_mean(a, 5)
        core = sm_ > 0.25
        if not core.any():
            return None
        m = sm_ > 0.008
        # kleine Lücken (bis ca. 3 Messpixel) überbrücken, damit auch dünne, durch Rauschen unterbrochene Strahlen am Schatten hängen bleiben
        mb = box_mean(m.astype(np.float32), 7) > 0
        # Dünne, aber kräftige Strahlen (Alpha geglättet über 0,06, mindestens eine kurze Linie, keine Einzelpunkte) zählen auch ohne Verbindung zum Kern
        t3 = box_mean(a, 3) > 0.06
        t3 = t3 & (box_mean(t3.astype(np.float32), 9) > 0.05)
        cur = (core | t3) & m
        for _ in range(max(cur.shape) * 2):
            n = cur.copy()
            n[1:] |= cur[:-1]; n[:-1] |= cur[1:]; n[:, 1:] |= cur[:, :-1]; n[:, :-1] |= cur[:, 1:]
            n &= mb
            if (n == cur).all():
                break
            cur = n
        cur &= m
        ys, xs = np.where(cur)
        if len(xs) == 0:
            return None
        return xs.min(), xs.max(), ys.min(), ys.max()
    sh, mo = probe(False), probe(True)
    if sh is None:
        return {"cut": False, "pad": [0, 0, 0, 0]}, False
    cw, ch = ws + 2 * gl, hs + 2 * gt
    reaches_edge = sh[0] <= 2 or sh[1] >= cw - 3 or sh[2] <= 2 or sh[3] >= ch - 3     # Schatten reicht bis ans Ende des Messfelds
    edges = [(gl, "x0"), (gl + ws - 1, "x1"), (gt, "y0"), (gt + hs - 1, "y1")]
    need = [0, 0, 0, 0]
    tol = 0.01
    # links, rechts, oben, unten: Überstand des Schattens in Messpixeln, wenn das Modell selbst dort nicht übersteht
    over = [gl - sh[0], sh[1] - (gl + ws - 1), gt - sh[2], sh[3] - (gt + hs - 1)]
    mover = [0, 0, 0, 0] if mo is None else [gl - mo[0], mo[1] - (gl + ws - 1), gt - mo[2], mo[3] - (gt + hs - 1)]
    dims = [ws, ws, hs, hs]
    full = [w0, w0, h0, h0]
    fade = [False] * 4
    touch = [sh[0] <= 2, sh[1] >= cw - 3, sh[2] <= 2, sh[3] >= ch - 3]      # Schatten reicht links/rechts/oben/unten bis ans Ende des Messfelds
    for i in range(4):
        if over[i] > tol * dims[i] and mover[i] <= 0:
            raw = over[i] / dims[i] * full[i] * 1.04 + 4
            need[i] = int(min(raw, full[i] * 2.0))
            fade[i] = bool(raw >= full[i] * 2.0 or touch[i])     # reicht weiter als erlaubt: zum Rand hin ausblenden
    return {"cut": any(need), "pad": need, "fade": fade}, reaches_edge

def do_shadow_check(scene, out):
    """Zweistufig: erst mit kleinem Messrand (80 %), nur wenn der Schatten dort bis an den Rand reicht, nochmal mit großem (205 %, erlaubt bis 200 % Vergrößerung)."""
    res, edge = _shadow_check(scene, out, 0.8)
    if edge:
        res, _ = _shadow_check(scene, out, 2.05)
    return res

def apply_hidden(scene):
    """Ausgeblendete Objekte (Augensymbol): für Kamera, Spiegelungen, Licht und Schatten unsichtbar. Die Einpassung der Kamera bleibt gleich."""
    S["hidden"] = set(scene.get("hidden") or [])
    for o in S["meshes"]:
        v = o.name not in S["hidden"]
        o.visible_camera = o.visible_diffuse = o.visible_glossy = v
        o.visible_transmission = o.visible_volume_scatter = o.visible_shadow = v

def do_render(scene, out, mode):
    final = mode == "final"
    sc = bpy.context.scene
    w, h = int(scene["width"]), int(scene["height"])
    bgc = scene.get("bg", {"mode": "transparent"})
    color_mode = bgc.get("mode") == "color"
    color = bgc.get("color", "#000000")
    photo = None
    if bgc.get("mode") == "photo" and bgc.get("photo") and os.path.exists(bgc["photo"]):
        photo = load_photo(bgc["photo"], w, h, float(bgc.get("blur", 0.0)), float(bgc.get("tilt", 0.0)), float(bgc.get("focus_y", 0.6)))      # Hintergrundfoto: das Modell wird mit Schatten hineingerechnet
    lit_floor = color_mode and bgc.get("exact", True) is False        # „Studioboden“: echter, vom Licht getönter Boden, auch ohne Spiegelung
    reflect = color_mode and (bool(bgc.get("reflect")) or lit_floor)
    scene["_final"] = final
    apply_materials(scene)
    apply_decals(scene)
    apply_hidden(scene)
    # Auch im transparenten Modus: Strahlen durch Glas sehen Weiß statt der Beleuchtung (sonst wirkt Glas auf hellem Grund wie Rauchglas); der Hintergrund selbst bleibt transparent
    setup_world(scene, color if color_mode else (photo[1] if photo else "#FFFFFF"))      # durch Glas sieht man bei Foto dessen mittlere Farbe
    sc.render.resolution_x, sc.render.resolution_y, sc.render.resolution_percentage = w, h, 100   # die Bildfeldberechnung der Kamera braucht das richtige Seitenverhältnis
    cd_ = S["cam"].data
    cd_.sensor_width, cd_.sensor_fit, cd_.shift_x, cd_.shift_y = 36.0, "AUTO", 0.0, 0.0   # Reste einer vorigen Vergrößerung weg, bevor die Kamera eingepasst wird
    setup_camera(scene, w / h)
    setup_fill(scene)
    setup_studio(scene)
    # Arbeitsfläche links/rechts/oben/unten vergrößern (Pixel im Ausgabebild), Modell bleibt gleich groß
    pad = scene.get("pad")
    if pad and any(pad):
        pl, pr, pt, pb = [int(v) for v in pad]
        w0, h0 = w, h
        w, h = w0 + pl + pr, h0 + pt + pb
        k_ = max(w, h) / max(w0, h0)
        if cd_.type == "ORTHO":
            cd_.ortho_scale *= k_
        else:
            # Bildfeld wie bei einem größeren Sensor: Brennweite kleiner (der Sensor lässt sich nur bis 48 mm vergrößern),
            # Blendenzahl entsprechend kleiner, damit die Tiefenunschärfe im Bild gleich bleibt
            cd_.lens = cd_.lens / k_
            if cd_.dof.use_dof:
                cd_.dof.aperture_fstop = cd_.dof.aperture_fstop / k_
        cd_.shift_x = -((pl - pr) / 2.0) / max(w, h)
        cd_.shift_y = ((pt - pb) / 2.0) / max(w, h)
        sc.render.resolution_x, sc.render.resolution_y = w, h
    fl = S["floor"]
    fl.hide_render = bool(scene.get("_no_floor"))
    fl.is_shadow_catcher = not reflect
    # Ohne Häkchen „Boden mitspiegeln“ sieht das Modell in Spiegelungen am Boden vorbei die Beleuchtung; Schatten bleiben
    fl.visible_glossy = bool(reflect or scene.get("floor_mirror") or (scene.get("studio") or {}).get("on"))
    fmat = None
    if not reflect:
        fl.data.materials.clear()       # sonst bliebe nach dem Ausschalten der spiegelnde Boden liegen
    if reflect:
        exact = bool(bgc.get("exact", True))   # auch in der Vorschau, damit sie wie das Endbild aussieht; Bodenfarbe exakt, unabhängig vom Licht: Boden wird weiß gerechnet und danach auf die Farbe geeicht
        fmat = floor_material("#FFFFFF" if exact else color, float(bgc.get("rough", 0.12)), float(bgc.get("strength", 1.0)) if bgc.get("reflect") else 0.0)
        fl.data.materials.clear()
        fl.data.materials.append(fmat)
    cv = S.get("cove_obj")
    if reflect and bgc.get("cove", True):
        if cv is None:
            cv = bpy.data.objects.new("cove", cove_mesh())
            bpy.context.scene.collection.objects.link(cv)
            # nur für die Kamera und Spiegelungen sichtbar: kein Schatten, kein Streulicht auf das Modell
            cv.visible_shadow = False
            cv.visible_diffuse = False
            cv.visible_glossy = False        # sonst spiegelt der Boden die helle Wand und füllt die Schatten auf
            cv.visible_transmission = False
            cv.visible_volume_scatter = False
            S["cove_obj"] = cv
        cv.hide_render = False
        cv.data.materials.clear()
        cv.data.materials.append(fmat)
    elif cv is not None:
        cv.hide_render = True
    base = os.path.splitext(out)[0]
    tmp = base + "__a.png"
    samples = int(scene.get("samples", 128)) if final else int(scene.get("preview_samples", 20))
    bounces = 12 if final else 6
    S["prog"] = None
    turn = float(scene.get("shadow_rot", 0.0))
    turn = 0.0 if reflect or fl.hide_render or (scene.get("studio") or {}).get("on") else turn
    if final:
        # alle Durchgänge in Samples: Hauptbild, dazu bei Bedarf Boden und Maske (Farbe exakt) und der Schattendurchgang
        total = samples + (24 + 16 if reflect and bgc.get("exact", True) else 0) + (16 if abs(float(scene.get("shadow", 1.0)) - 1.0) > 0.01 and not reflect else 0) + (16 + min(max(samples // 4, 32), 128) if turn else 0)
        S["prog"] = {"done": 0, "total": total, "last": 0.0, "tile": -1}
    if final: phase(i18n("Hauptbild wird berechnet", "Rendering main image"))
    render_png(tmp, w, h, samples, True, bounces, final, transparent=not reflect)
    if final: phase(i18n("Schatten werden ausgewertet", "Evaluating shadows"))
    arr = read_rgba(tmp)
    if turn:
        arr = rotated_shadow(arr, scene, base, w, h, samples, final, fl, color if color_mode else (photo[1] if photo else "#FFFFFF"))
    fade_m = edge_fade_mask(w, h, scene.get("pad"), scene.get("fade")) if final else None
    if fade_m is not None and not reflect:
        arr[..., 3] = arr[..., 3] * fade_m          # Schatten läuft zum Rand der vergrößerten Fläche sehr weich aus
    if reflect and bgc.get("exact", True):
        if final: phase(i18n("Bodenfarbe wird geeicht", "Calibrating floor color"))
        sm = 24 if final else 8
        # Vorschau: Boden-ohne-Modell und Modellmaske ändern sich nicht, wenn nur Materialien getauscht werden.
        # Deshalb merken (Schlüssel = Szene ohne Materialien). Beim Laden, Ausrichten, Aufklebern usw. wird gelöscht.
        cache = S.setdefault("cache", {})
        def _key(drop):
            d = {k: v for k, v in scene.items() if k not in drop}
            if "bg" in d:
                d["bg"] = {k: v for k, v in d["bg"].items() if k != "shadow_sat"}
            return json.dumps(d, sort_keys=True, default=str)
        kF = _key(("bodies", "default", "decals", "samples", "crop", "shadow", "_final"))
        kM = _key(("bodies", "default", "samples", "crop", "shadow", "_final", "hdri", "hdri_rot", "hdri_tilt", "hdri_height", "hdri_scale", "hdri_color", "hdri_soft", "brightness", "bg"))
        if not final and cache.get("kF") == kF:
            F0 = cache["F0"]
        else:
            for o in S["meshes"]:
                o.hide_render = True
            tmpf = base + "__f.png"
            if final:
                render_png(tmpf, w, h, sm, True, 4, False, transparent=False)      # nur Boden, ohne Modell
                F0 = read_rgba(tmpf)[..., :3]
            else:
                # Vorschau: der Boden ist weich verlaufend, halbe Auflösung genügt und spart den größten Teil der Zeit
                hw, hh = (w + 1) // 2, (h + 1) // 2
                render_png(tmpf, hw, hh, sm, True, 4, False, transparent=False)
                F0 = upscale2(read_rgba(tmpf)[..., :3], w, h)
            os.remove(tmpf)
            for o in S["meshes"]:
                o.hide_render = False
            if not final:
                cache["kF"], cache["F0"] = kF, F0
        if not final and cache.get("kM") == kM:
            Mk = cache["Mk"]
        else:
            fl.hide_render = True
            if cv is not None:
                cv.hide_render = True
            tmpm = base + "__mm.png"
            render_png(tmpm, w, h, 6 if not final else 16, False, 4, False, transparent=True)   # nur Modell: Deckkraft
            Mk = read_rgba(tmpm)[..., 3:4]
            os.remove(tmpm)
            fl.hide_render = False
            if cv is not None:
                cv.hide_render = False
            if not final:
                cache["kM"], cache["Mk"] = kM, Mk
        target = np.array(srgb_to_lin_enc(hexrgb(color)), dtype=np.float32)
        A = arr[..., :3]
        ratio = np.clip(A / np.maximum(F0, 1e-3), 0.0, 1.0)            # Schatten und Verdunklung: anteilig
        if fade_m is not None:
            ratio = 1.0 - (1.0 - ratio) * fade_m[..., None]
        dark = 1.0 - ratio.mean(axis=2)
        rs_speck = (dark < 0.03) & (box_mean(dark, 7) < 0.006)         # einzelne Rauschpunkte im reinen Weiß: auf exakt 1 setzen
        ratio[rs_speck] = 1.0
        ssat = float(bgc.get("shadow_sat", 1.0))                        # 0 = neutral grauer Schatten, 1 = Farbton des Studiolichts
        if ssat < 0.999:
            Y = ratio @ np.array([0.2126, 0.7152, 0.0722], dtype=np.float32)
            ratio = Y[..., None] + (ratio - Y[..., None]) * ssat
        extra = np.maximum(A - F0, 0.0)                                 # aufgehellte Stellen (Spiegelung des Modells): additiv
        if fade_m is not None:
            extra = extra * fade_m[..., None]
        floor_px = np.clip(target * ratio + extra, 0.0, 1.0)
        arr[..., :3] = floor_px * (1 - Mk) + A * Mk
    k = float(scene.get("shadow", 1.0))
    if not reflect and abs(k - 1.0) > 0.01:
        fl.hide_render = True
        tmp2 = base + "__m.png"
        render_png(tmp2, w, h, 6 if not final else 16, False, 4, False)
        m = read_rgba(tmp2)[..., 3]
        os.remove(tmp2)
        a = arr[..., 3]
        arr[..., 3] = np.clip(m + (a - m) * k, 0, 1)
        fl.hide_render = False
    os.remove(tmp)
    if not reflect:
        arr[..., 3] = despeckle_alpha(arr[..., 3], punkte=not final)
    arr = add_glow(arr, base, w, h, fl, cv)
    if final and scene.get("crop") and not reflect:
        ys, xs = np.where(arr[..., 3] > 0.004)
        if len(xs):
            pad = int(0.02 * max(w, h))
            x0, x1 = max(xs.min() - pad, 0), min(xs.max() + pad + 1, w)
            y0, y1 = max(ys.min() - pad, 0), min(ys.max() + pad + 1, h)
            arr = arr[y0:y1, x0:x1]

    def over(c):
        col = np.array(srgb_to_lin_enc(hexrgb(c)) + [1.0], dtype=np.float32)
        a = arr[..., 3:4]
        return np.concatenate([arr[..., :3] * a + (1 - a) * col[:3], np.ones_like(a)], axis=2)

    result = {"final": final}
    S["prog"] = None
    if final: phase(i18n("Dateien werden geschrieben", "Writing files"))
    if photo is not None:
        a_ = arr[..., 3:4]
        img = np.concatenate([arr[..., :3] * a_ + (1 - a_) * photo[0], np.ones_like(a_)], axis=2)
        if final:
            write_rgba(img, base + ".png")
            result["color"] = base + ".png"
        else:
            write_rgba(img, base + "_transparent.png")
            result["transparent"] = base + "_transparent.png"
        return result
    if color_mode:
        img = arr if reflect else over(color)
        if final:
            write_rgba(img, base + ".png")      # genau der eingegebene Dateiname, ohne Zusatz
            result["color"] = base + ".png"
        else:
            write_rgba(img, base + "_transparent.png")
            result["transparent"] = base + "_transparent.png"
        return result
    if final and not scene.get("pad"):
        al = arr[..., 3]
        if max(al[0].max(), al[-1].max(), al[:, 0].max(), al[:, -1].max()) > 0.05:
            result["edge_cut"] = True
    write_rgba(arr, base + "_transparent.png")
    result["transparent"] = base + "_transparent.png"
    return result

def srgb_to_lin_enc(c):
    # Das geladene/geschriebene PNG liegt in Anzeigewerten (sRGB), die Farbe ebenfalls
    return list(c)

# ---------------------------------------------------------------- Hauptschleife
say("READY")
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        req = json.loads(line)
        cmd = req["cmd"]
        if cmd not in ("render", "shadow_check"):
            S["cache"] = {}
        if cmd == "quit":
            break
        elif cmd == "load":
            objs = load(req["path"], bool(req.get("split")), req.get("orient"), req.get("faces"), int(req.get("merge_target") or 0), req.get("merges"), req.get("renames"))
            proxy = export_proxy(req["proxy_dir"]) if req.get("proxy_dir") else []
            S["bake"] = req.get("bake")
            bake()
            say("LOADED", {"objects": objs, "size_mm": S["size_mm"], "proxy": proxy,
                           "dim": [S["dim"].x, S["dim"].y, S["dim"].z], "merge": S.get("merge_info")})
        elif cmd == "rename_body":
            o_ = next((m for m in S["meshes"] if m.name == req["old"]), None)
            if o_ is None or any(m.name == req["new"] for m in S["meshes"]):
                raise RuntimeError(i18n("Umbenennen nicht möglich", "Renaming not possible"))
            S["orig"][req["new"]] = S["orig"].pop(req["old"], [])
            o_.name = req["new"]
            cache = S.get("proxy_cache", {})
            if req["old"] in cache:
                cache[req["new"]] = cache.pop(req["old"])
            o_.data.name = req["new"]
            S["mats"] = {}
            bake()
        elif cmd == "merge_bodies":
            S["rot"].rotation_euler = (0, 0, 0)
            bpy.context.view_layer.update()
            done = []
            for g in req["groups"]:
                merge_bodies(g["parts"], g["name"])
                done.append(g["name"])
            proxy = export_proxy(req["proxy_dir"]) if req.get("proxy_dir") else []
            bake()
            say("MERGED", {"names": done, "objects": describe_bodies(), "proxy": proxy})
        elif cmd == "face_add":
            S["rot"].rotation_euler = (0, 0, 0)
            bpy.context.view_layer.update()
            o_ = next((m for m in S["meshes"] if m.name == req["body"]), None)
            if o_ is None:
                raise RuntimeError(i18n("Objekt nicht gefunden: ", "Object not found: ") + req["body"])
            pl = o_.matrix_world.inverted() @ Vector(req["point"])
            seed = face_split(req["body"], list(pl), req["name"], bool(req.get("smooth")), bool(req.get("ring")))
            proxy = export_proxy(req["proxy_dir"]) if req.get("proxy_dir") else []
            bake()
            say("FACES", {"name": req["name"], "seed": seed, "objects": describe_bodies(), "proxy": proxy})
        elif cmd == "decal_add":
            decal_add(req)
        elif cmd == "decal_remove":
            decal_remove(req["id"])
        elif cmd == "orient":
            set_orient(req.get("matrix"))
            proxy = export_proxy(req["proxy_dir"]) if req.get("proxy_dir") else []
            say("REORIENTED", {"proxy": proxy, "size_mm": S["size_mm"], "dim": [S["dim"].x, S["dim"].y, S["dim"].z]})
        elif cmd == "shadow_check":
            res = do_shadow_check(req["scene"], req["out"])
            res["id"] = req.get("id")
            say("SHADOW", res)
        elif cmd == "render":
            res = do_render(req["scene"], req["out"], req.get("mode", "preview"))
            res["id"] = req.get("id")
            say("DONE", res)
    except Exception as e:
        import traceback
        traceback.print_exc()
        say("ERROR", str(e))
