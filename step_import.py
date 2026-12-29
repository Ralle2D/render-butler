#!/usr/bin/python3
# STEP-Import für Render Butler (OpenCascade). Aufruf: step_import.py <datei.step> <ausgabe.obj> [fein]
# Schreibt ein OBJ (Millimeter) mit einem Objekt je Körper, Namen und Farben aus der STEP-Datei.
# Die OpenCascade-Bibliothek lädt die App beim ersten STEP-Import nach und übergibt ihren Ordner in RB_PYLIB.
import sys, os, json
# Meldungen und Namen in der Sprache der App (RB_LANG)
_DE = os.environ.get("RB_LANG", "de") == "de"
def i18n(de, en):
    return de if _DE else en

if os.environ.get("RB_PYLIB"):
    sys.path.insert(0, os.environ["RB_PYLIB"])
try:
    from OCP.STEPCAFControl import STEPCAFControl_Reader
    from OCP.STEPControl import STEPControl_Reader
    from OCP.TDocStd import TDocStd_Document
    from OCP.XCAFApp import XCAFApp_Application
    from OCP.XCAFDoc import XCAFDoc_DocumentTool, XCAFDoc_ColorGen, XCAFDoc_ColorSurf
    from OCP.TCollection import TCollection_ExtendedString
    from OCP.TDF import TDF_LabelSequence, TDF_Label
    from OCP.TDataStd import TDataStd_Name
    from OCP.Quantity import Quantity_Color, Quantity_ColorRGBA
    from OCP.TopAbs import TopAbs_SOLID, TopAbs_SHELL, TopAbs_FACE, TopAbs_REVERSED
    from OCP.TopExp import TopExp_Explorer
    from OCP.TopLoc import TopLoc_Location
    from OCP.TopoDS import TopoDS
    from OCP.BRep import BRep_Tool
    from OCP.BRepMesh import BRepMesh_IncrementalMesh
    from OCP.BRepBndLib import BRepBndLib
    from OCP.Bnd import Bnd_Box
    from OCP.IFSelect import IFSelect_RetDone
except Exception as e:
    print(i18n("OpenCascade nicht gefunden (%s)", "OpenCascade not found (%s)") % e, file=sys.stderr)
    sys.exit(3)

import re, tempfile




_CD = re.compile(rb"(#\d+)=CONTEXT_DEPENDENT_OVER_RIDING_STYLED_ITEM\('[^']*',(\((?:#\d+,?\s*)*\)),(#\d+),#\d+,\s*\(\s*\)\);")

def repair_step(src):
    """Manche CAD-Exporte (z. B. Inventor/ST-Developer) enthalten überschreibende Stilobjekte mit leerer Kontextliste.
    OpenCascade stürzt beim Einlesen darauf ab. Solche Einträge werden hier in einfache Stilobjekte umgewandelt
    (in einer temporären Kopie, die Originaldatei bleibt unberührt)."""
    try:
        with open(src, "rb") as f:
            data = f.read()
        if b"CONTEXT_DEPENDENT_OVER_RIDING_STYLED_ITEM" not in data:
            return src, None
        new, n = _CD.subn(lambda m: m.group(1) + b"=STYLED_ITEM('',"  + m.group(2) + b"," + m.group(3) + b");", data)
        if n == 0:
            return src, None
        del data
        fd, path = tempfile.mkstemp(suffix=".step", prefix="rs-fix-")
        with os.fdopen(fd, "wb") as o:
            o.write(new)
        print("HINWEIS: %d fehlerhafte Stil-Einträge repariert" % n, file=sys.stderr)
        return path, path
    except Exception as e:
        print("HINWEIS: Reparatur übersprungen (%s)" % e, file=sys.stderr)
        return src, None

def name_of(label):
    n = TDataStd_Name()
    if label.FindAttribute(TDataStd_Name.GetID_s(), n):
        return n.Get().ToExtString()
    return ""

def color_of(ctool, label):
    c = Quantity_ColorRGBA()
    for kind in (XCAFDoc_ColorSurf, XCAFDoc_ColorGen):
        if ctool.GetColor_s(label, kind, c):
            rgb = c.GetRGB()
            return (rgb.Red(), rgb.Green(), rgb.Blue())
    return None

def main():
    src, dst = sys.argv[1], sys.argv[2]
    fine = len(sys.argv) > 3 and sys.argv[3] == "fein"
    src, tmp_fix = repair_step(src)
    app = XCAFApp_Application.GetApplication_s()
    doc = TDocStd_Document(TCollection_ExtendedString("MDTV-XCAF"))
    app.NewDocument(TCollection_ExtendedString("MDTV-XCAF"), doc)
    rd = STEPCAFControl_Reader()
    rd.SetColorMode(True); rd.SetNameMode(True); rd.SetLayerMode(False)
    ok_read = rd.ReadFile(src) == IFSelect_RetDone
    if tmp_fix:
        try: os.remove(tmp_fix)
        except Exception: pass
    if not ok_read:
        print(i18n("STEP-Datei nicht lesbar", "STEP file cannot be read"), file=sys.stderr); sys.exit(4)
    if not rd.Transfer(doc):
        print(i18n("STEP-Datei enthält keine Geometrie", "STEP file contains no geometry"), file=sys.stderr); sys.exit(4)
    main_label = doc.Main()
    stool = XCAFDoc_DocumentTool.ShapeTool_s(main_label)
    ctool = XCAFDoc_DocumentTool.ColorTool_s(main_label)

    # Körper einsammeln: (Name, Form mit Platzierung, Farbe)
    parts = []
    def walk(label, loc, inherited, path):
        nm = name_of(label) or path
        col = color_of(ctool, label) or inherited
        if stool.IsAssembly_s(label):
            comps = TDF_LabelSequence()
            stool.GetComponents_s(label, comps)
            for i in range(1, comps.Length() + 1):
                c = comps.Value(i)
                ref = TDF_Label()
                if stool.GetReferredShape_s(c, ref):
                    cloc = stool.GetLocation_s(c)
                    walk(ref, loc.Multiplied(cloc), color_of(ctool, c) or col, (name_of(c) or name_of(ref) or i18n("Teil%d", "Part%d") % i))
        else:
            shp = stool.GetShape_s(label)
            if not shp.IsNull():
                parts.append((nm, shp.Moved(loc), col, label))
    free = TDF_LabelSequence()
    stool.GetFreeShapes(free)
    for i in range(1, free.Length() + 1):
        walk(free.Value(i), TopLoc_Location(), None, name_of(free.Value(i)) or i18n("Teil%d", "Part%d") % i)
    if not parts:
        print(i18n("Keine Objekte gefunden", "No objects found"), file=sys.stderr); sys.exit(4)

    # Größe bestimmen, Netzfeinheit danach
    box = Bnd_Box()
    sizes = []
    for _, shp, _, _ in parts:
        pb = Bnd_Box()
        BRepBndLib.Add_s(shp, pb)
        BRepBndLib.Add_s(shp, box)
        try:
            x0, y0, z0, x1, y1, z1 = pb.Get()
            sizes.append(((x1 - x0) ** 2 + (y1 - y0) ** 2 + (z1 - z0) ** 2) ** 0.5)
        except Exception:
            sizes.append(0.0)
    xmin, ymin, zmin, xmax, ymax, zmax = box.Get()
    diag = ((xmax - xmin) ** 2 + (ymax - ymin) ** 2 + (zmax - zmin) ** 2) ** 0.5
    lin = diag * (0.00015 if fine else 0.0004)
    ang = 0.25 if fine else 0.4

    # Sehr viele Teile (Fahrzeuge, Maschinen mit Schrauben): die größten bleiben einzeln, der Rest wird nach Farbe zusammengefasst
    MAXB = 10 ** 9     # Zusammenfassen übernimmt jetzt der Render-Server (nach Rückfrage in der App)
    groups = []
    if len(parts) <= MAXB:
        groups = [(nm, [shp], col) for nm, shp, col, _ in parts]
    else:
        def bunt(c):
            # deutlich farbige Teile (nicht Grau/Schwarz/Weiß) bleiben möglichst einzeln wählbar
            if not c: return False
            mx, mn = max(c), min(c)
            return mx > 0.08 and (mx - mn) / mx > 0.25
        slots = MAXB - 12
        colored = sorted([i for i in range(len(parts)) if bunt(parts[i][2])], key=lambda i: -sizes[i])[:slots * 2 // 3]
        keep = set(colored)
        for i in sorted(range(len(parts)), key=lambda i: -sizes[i]):
            if len(keep) >= slots: break
            keep.add(i)
        print("HINWEIS: %d deutlich farbige Teile bleiben einzeln" % len(colored), file=sys.stderr)
        merged = {}
        for i in range(len(parts)):
            nm, shp, col, _ = parts[i]
            if i in keep:
                groups.append((nm, [shp], col))
            else:
                key = tuple(round(v * 8) for v in (col or (0.5412, 0.5412, 0.5412)))
                merged.setdefault(key, []).append((shp, col))
        keys = sorted(merged, key=lambda k: -len(merged[k]))
        if len(keys) > 12:
            rest = [e for k in keys[11:] for e in merged[k]]
            keys = keys[:11]
            merged = {k: merged[k] for k in keys}
            merged["rest"] = rest
            keys.append("rest")
        for n, k in enumerate(keys, 1):
            items = merged[k]
            groups.append((i18n("Kleinteile_%d", "Small_parts_%d") % n, [e[0] for e in items], items[0][1]))
        print("HINWEIS: %d Teile, %d davon in %d Kleinteile-Gruppen zusammengefasst" % (len(parts), len(parts) - len(keep), len(keys)), file=sys.stderr)

    objs, mats, used = [], {}, set()
    base = os.path.splitext(os.path.basename(dst))[0]
    voff = 1
    out = open(dst, "w")
    out.write("# Render Butler STEP-Import (mm)\nmtllib %s.mtl\n" % base)
    for idx, (nm, shps, col) in enumerate(groups):
        clean = "".join(ch if ch.isalnum() or ch in "-_" else "_" for ch in nm) or i18n("Teil", "Part")
        unique, k = clean, 2
        while unique in used:
            unique = "%s_%d" % (clean, k); k += 1
        used.add(unique)
        mname = "m_" + unique
        c = col or (0.5412, 0.5412, 0.5412)
        mats[mname] = c
        out.write("o %s\nusemtl %s\n" % (unique, mname))
        ntri = 0
        for shp in shps:
         BRepMesh_IncrementalMesh(shp, lin, False, ang, True)
         ex = TopExp_Explorer(shp, TopAbs_FACE)
         while ex.More():
             face = TopoDS.Face_s(ex.Current())
             loc = TopLoc_Location()
             tri = BRep_Tool.Triangulation_s(face, loc)
             ex.Next()
             if tri is None:
                 continue
             tr = loc.Transformation()
             rev = face.Orientation() == TopAbs_REVERSED
             n = tri.NbNodes()
             for i in range(1, n + 1):
                 p = tri.Node(i).Transformed(tr)
                 out.write("v %.5f %.5f %.5f\n" % (p.X(), p.Y(), p.Z()))
             for i in range(1, tri.NbTriangles() + 1):
                 a, b, cc = tri.Triangle(i).Get()
                 if rev:
                     b, cc = cc, b
                 out.write("f %d %d %d\n" % (voff + a - 1, voff + b - 1, voff + cc - 1))
                 ntri += 1
             voff += n
        objs.append((unique, ntri))
    out.close()
    with open(os.path.splitext(dst)[0] + ".mtl", "w") as m:
        for k, c in mats.items():
            m.write("newmtl %s\nKd %.4f %.4f %.4f\nKa 0 0 0\nKs 0.2 0.2 0.2\nNs 50\nd 1\n\n" % (k, c[0], c[1], c[2]))
    print(json.dumps({"bodies": [{"name": n, "tris": t} for n, t in objs], "diag_mm": diag}))

main()
