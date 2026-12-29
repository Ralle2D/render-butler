import SwiftUI
import Combine
import CryptoKit
import AppKit
import UniformTypeIdentifiers
import SceneKit
import Metal
import simd
import ImageIO
import CryptoKit

// MARK: - Sprache

/// Sprache der Oberfläche: Deutsch auf deutschen Macs, sonst Englisch (steht vor allem anderen, gilt auch für feste Listen)
let uiGerman = Bundle.main.preferredLocalizations.first?.hasPrefix("de") ?? false
func tr(_ de: String, _ en: String) -> String { uiGerman ? de : en }

let appVersion = "1.1.29"
/// Winkel in den Bereich −180° bis +180° bringen (für Drehregler mit 0° als Standard)
func wrap180(_ v: Double) -> Double { var x = v.truncatingRemainder(dividingBy: 360); if x > 180 { x -= 360 } else if x < -180 { x += 360 }; return x }
let blenderPath = "/Applications/Blender.app/Contents/MacOS/Blender"
/// Das Python, das in Blender steckt (sonst das von macOS): So ist auf fremden Macs nichts weiter nötig.
var blenderPython: String {
    let fm = FileManager.default, res = "/Applications/Blender.app/Contents/Resources"
    for v in ((try? fm.contentsOfDirectory(atPath: res)) ?? []).sorted().reversed() {
        let bin = res + "/" + v + "/python/bin"
        if let f = ((try? fm.contentsOfDirectory(atPath: bin)) ?? []).sorted().first(where: { $0.hasPrefix("python3.") && !$0.contains("config") }) { return bin + "/" + f }
    }
    return "/usr/bin/python3"
}

/// Grenzen für das fertige Bild (Pixel je Seite)
enum ImageSize {
    static let min = 64, max = 20000
    /// Breite und Höhe in die Grenzen bringen; bei gesperrtem Seitenverhältnis wird beides gemeinsam skaliert
    static func fit(_ w: Double, _ h: Double, locked: Bool) -> (Int, Int, Bool) {
        var x = Swift.max(w, 1), y = Swift.max(h, 1)
        if locked {
            let klein = Double(min) / Swift.min(x, y); if klein > 1 { x *= klein; y *= klein }
            let gross = Double(max) / Swift.max(x, y); if gross < 1 { x *= gross; y *= gross }
        }
        func k(_ v: Double) -> Int { Int(Swift.min(Swift.max(v.rounded(), Double(min)), Double(max))) }
        let nw = k(x), nh = k(y)
        return (nw, nh, abs(Double(nw) - w) <= 1 && abs(Double(nh) - h) <= 1)
    }
}

/// Zusatzbibliothek für STEP-Dateien (OpenCascade). Wird beim ersten STEP-Import nachgeladen.
enum StepSupport {
    static let paket = "cadquery-ocp-novtk==7.9.3.1.1"
    private static var name: String { "pylib-" + (blenderPython as NSString).lastPathComponent }
    private static var shared: String { Library.root + "/" + name }
    private static var own: String { NSHomeDirectory() + "/Library/Application Support/Render Butler/Bibliothek/" + name }
    static var folder: String? { [shared, own].first { FileManager.default.fileExists(atPath: $0 + "/OCP") } }
    /// nil = geklappt, sonst die letzte Fehlerzeile
    static func install() -> String? {
        let fm = FileManager.default, ziel = HDRILib.target(shared, own: own), tmp = ziel + ".laden"
        try? fm.removeItem(atPath: tmp)
        try? fm.createDirectory(atPath: (ziel as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let r = OnlineCatalog.runPython("-m", ["pip", "install", "--disable-pip-version-check", "--no-deps", "--only-binary=:all:", "--target", tmp, paket])
        guard r.code == 0, fm.fileExists(atPath: tmp + "/OCP") else {
            try? fm.removeItem(atPath: tmp)
            return r.err.split(separator: "\n").last.map(String.init) ?? "Code \(r.code)"
        }
        try? fm.removeItem(atPath: ziel)
        do { try fm.moveItem(atPath: tmp, toPath: ziel) } catch { return error.localizedDescription }
        return nil
    }
}

/// Mitgeliefert werden nur freie Beleuchtungen (Poly Haven, CC0). Eigene bindet der Nutzer über "Eigene laden …" selbst ein, ab Werk ist keiner gewählt.
enum HDRILib {
    static let standard = "monochrome_studio_04"      // Beleuchtung beim Programmstart
    static var shared: String { Library.root + "/hdris/" }
    /// Ziel für nachgeladene Lichter: der gemeinsame Ordner. Gehört er einem anderen Benutzerkonto, der eigene Ordner.
    static var folder: String { target(shared, own: NSHomeDirectory() + "/Library/Application Support/Render Butler/Bibliothek/hdris/") }
    static func target(_ shared: String, own: String) -> String {
        var d = shared
        while d.count > 1 && !FileManager.default.fileExists(atPath: d) { d = (d as NSString).deletingLastPathComponent }
        return FileManager.default.isWritableFile(atPath: d) ? shared : own
    }
    static let ownKey = "eigeneHDRIOrdner"
    /// Nachgeladene Lichter einer Auflösung ("2k" oder "4k") im gemeinsamen und im eigenen Ordner
    static func downloaded(_ res: String) -> [URL] {
        var seen = Set<String>()
        return [folder, shared].filter { seen.insert($0).inserted }.flatMap { d in
            ((try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []).filter { $0.hasSuffix("_" + res + ".hdr") }.sorted().map { URL(fileURLWithPath: d + $0) }
        }
    }
    static func reveal(_ res: String) {
        let files = downloaded(res)
        NSWorkspace.shared.activateFileViewerSelecting(files.isEmpty ? [URL(fileURLWithPath: folder)] : files)
    }
    static var ownFolder: String { UserDefaults.standard.string(forKey: ownKey) ?? "" }

    /// Passende Datei der Bibliothek zu einem Namen oder alten Pfad (4k, früher eigener Ordner). nil, wenn es sie dort nicht gibt.
    static func match(_ f: String) -> String? {
        if !ownFolder.isEmpty && f.hasPrefix(ownFolder + "/") && FileManager.default.fileExists(atPath: f) { return f }
        var n = ((f as NSString).lastPathComponent as NSString).deletingPathExtension
        for suf in ["_4k", "_2k", "_1k"] where n.hasSuffix(suf) { n = String(n.dropLast(suf.count)) }
        // die schärfste vorhandene Fassung: nachgeladen 4K oder 2K, sonst die mitgelieferte 1K
        let orte = folder == shared ? [shared] : [folder, shared]
        return (orte.map { $0 + n + "_4k.hdr" } + orte.map { $0 + n + "_2k.hdr" } + [bundled + n + "_1k.hdr"]).first { FileManager.default.fileExists(atPath: $0) }
    }
    static func resolve(_ f: String) -> String { match(f) ?? match(standard) ?? bundled + standard + "_1k.hdr" }
    /// In der App mitgelieferte Beleuchtungen
    static var bundled: String { (Bundle.main.resourcePath ?? "") + "/Lichter/" }
    /// Listen (Favoriten, zuletzt benutzt, feste): nur Vorhandenes, ohne Doppelte
    static func clean(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.compactMap { match($0) }.filter { seen.insert($0).inserted }
    }
}

// MARK: - Materialien

struct Preset: Identifiable {
    let id: String
    let name: String
    let swatch: [Color]
    let colorable: Bool          // Farbwähler immer an (Lack, Kunststoff ...)
    let tintable: Bool           // Metalle: Farbe optional
    let defaultColor: String
    let defaultRough: Double
}

let presets: [Preset] = [
    Preset(id: "lacquer", name: tr("Lack", "Paint"), swatch: [Color(white: 0.7), Color(white: 0.3)], colorable: true, tintable: false, defaultColor: "#8A8A8A", defaultRough: 0.3),
    Preset(id: "plastic_gloss", name: tr("Kunststoff glänzend", "Glossy plastic"), swatch: [Color(white: 0.95), Color(white: 0.6)], colorable: true, tintable: false, defaultColor: "#E6E6E6", defaultRough: 0.35),
    Preset(id: "plastic_matt", name: tr("Kunststoff matt", "Matte plastic"), swatch: [Color(white: 0.85), Color(white: 0.55)], colorable: true, tintable: false, defaultColor: "#CFCFCF", defaultRough: 0.6),
    Preset(id: "rubber", name: tr("Gummi", "Rubber"), swatch: [Color(white: 0.25), Color(white: 0.08)], colorable: true, tintable: false, defaultColor: "#1A1A1A", defaultRough: 0.85),
    Preset(id: "iron", name: tr("Eisen", "Iron"), swatch: [Color(white: 0.55), Color(white: 0.16)], colorable: false, tintable: true, defaultColor: "#948F8B", defaultRough: 0.45),
    Preset(id: "steel", name: tr("Stahl", "Steel"), swatch: [Color(white: 0.68), Color(white: 0.26)], colorable: false, tintable: true, defaultColor: "#A3A19F", defaultRough: 0.3),
    Preset(id: "brushed", name: tr("Stahl gebürstet", "Brushed steel"), swatch: [Color(white: 0.68), Color(white: 0.26)], colorable: false, tintable: true, defaultColor: "#A3A19F", defaultRough: 0.32),
    Preset(id: "blasted_steel", name: tr("Stahl sandgestrahlt", "Sandblasted steel"), swatch: [Color(white: 0.6), Color(white: 0.3)], colorable: false, tintable: true, defaultColor: "#A3A19F", defaultRough: 0.52),
    Preset(id: "galvanized", name: tr("Verzinkt", "Galvanized"), swatch: [Color(white: 0.88), Color(white: 0.45)], colorable: false, tintable: true, defaultColor: "#D4D8DC", defaultRough: 0.36),
    Preset(id: "aluminium", name: tr("Aluminium", "Aluminum"), swatch: [Color(white: 0.97), Color(white: 0.6)], colorable: false, tintable: true, defaultColor: "#E6E8E8", defaultRough: 0.28),
    Preset(id: "brushed_alu", name: tr("Alu gebürstet", "Brushed aluminum"), swatch: [Color(white: 0.9), Color(white: 0.5)], colorable: false, tintable: true, defaultColor: "#E3E5E6", defaultRough: 0.3),
    Preset(id: "blasted_alu", name: tr("Alu sandgestrahlt", "Sandblasted aluminum"), swatch: [Color(white: 0.88), Color(white: 0.58)], colorable: false, tintable: true, defaultColor: "#DCDEDF", defaultRough: 0.5),
    Preset(id: "chrome", name: tr("Chrom", "Chrome"), swatch: [Color.white, Color(white: 0.3)], colorable: false, tintable: true, defaultColor: "#F0F0F0", defaultRough: 0.03),
    Preset(id: "brass", name: tr("Messing", "Brass"), swatch: [Color(red: 1, green: 0.9, blue: 0.55), Color(red: 0.6, green: 0.45, blue: 0.15)], colorable: false, tintable: true, defaultColor: "#D8B24A", defaultRough: 0.2),
    Preset(id: "copper", name: tr("Kupfer", "Copper"), swatch: [Color(red: 1, green: 0.78, blue: 0.65), Color(red: 0.55, green: 0.27, blue: 0.15)], colorable: false, tintable: true, defaultColor: "#D98A5F", defaultRough: 0.18),
    Preset(id: "silver", name: tr("Silber", "Silver"), swatch: [Color(white: 0.98), Color(red: 0.62, green: 0.62, blue: 0.6)], colorable: false, tintable: true, defaultColor: "#F5F2E9", defaultRough: 0.08),
    Preset(id: "gold", name: "Gold", swatch: [Color(red: 1, green: 0.92, blue: 0.5), Color(red: 0.7, green: 0.5, blue: 0.1)], colorable: false, tintable: true, defaultColor: "#E8B84A", defaultRough: 0.15),
    Preset(id: "black_anodized", name: tr("Schwarz eloxiert", "Black anodized"), swatch: [Color(white: 0.3), Color(white: 0.02)], colorable: false, tintable: true, defaultColor: "#0A0A0C", defaultRough: 0.35),
    Preset(id: "translucent", name: tr("Transluzent", "Translucent"), swatch: [Color(white: 0.98).opacity(0.7), Color(white: 0.7).opacity(0.6)], colorable: true, tintable: false, defaultColor: "#FFFFFF", defaultRough: 0.4),
    Preset(id: "glass", name: tr("Glas", "Glass"), swatch: [Color(red: 0.85, green: 0.95, blue: 1), Color(red: 0.4, green: 0.6, blue: 0.7)], colorable: true, tintable: false, defaultColor: "#FFFFFF", defaultRough: 0.02),
    Preset(id: "emissive", name: tr("Leuchtend", "Emissive"), swatch: [Color.white, Color(red: 1, green: 0.7, blue: 0.3)], colorable: true, tintable: false, defaultColor: "#FFE2B0", defaultRough: 0.5),
    Preset(id: "tex", name: tr("Bibliothek", "Library"), swatch: [Color.gray, Color.gray.opacity(0.5)], colorable: false, tintable: false, defaultColor: "#999999", defaultRough: 0.5),
]
func preset(_ id: String) -> Preset { presets.first { $0.id == id } ?? presets[1] }

// MARK: - Standardbibliothek (eigene Shader, keine Fototexturen)

struct StdMat: Identifiable, Equatable {
    let id: String
    let name: String
    let cat: String
    let preset: String        // Grundmaterial im Server
    let color: String
    let rough: Double
    var extra: [String: Double] = [:]
    var bump: String? = nil
    var metal: Bool { LiveScene.metals.contains(preset) || (extra["metallic"] ?? 0) > 0.5 }
    var trans: Double { extra["trans"] ?? (preset == "glass" ? 1 : 0) }
}
private func sm(_ id: String, _ name: String, _ cat: String, _ preset: String, _ color: String, _ rough: Double,
                _ extra: [String: Double] = [:], bump: String? = nil) -> StdMat {
    StdMat(id: id, name: name, cat: cat, preset: preset, color: color, rough: rough, extra: extra, bump: bump)
}

let stdCategories = [tr("Lack", "Paint"), tr("Kunststoff", "Plastic"), tr("Transluzent", "Translucent"), tr("Metall", "Metal"), tr("Eloxiert", "Anodized"), tr("Gummi & Silikon", "Rubber & silicone"), tr("Glas", "Glass"), tr("Keramik & Technik", "Ceramic & technical")]

let stdMaterials: [StdMat] = [
    // Lack
    sm("lack-hochglanz", tr("Lack Hochglanz", "High-gloss paint"), tr("Lack", "Paint"), "lacquer", "#C62828", 0.12),
    sm("lack-seidenglanz", tr("Lack seidenglänzend", "Satin paint"), tr("Lack", "Paint"), "lacquer", "#C62828", 0.35),
    sm("lack-matt", tr("Lack matt", "Matte paint"), tr("Lack", "Paint"), "lacquer", "#C62828", 0.65, ["coat": 0.15]),
    sm("lack-metallic", tr("Metallic-Lack", "Metallic paint"), tr("Lack", "Paint"), "lacquer", "#1F4E9C", 0.25, ["metallic": 0.65, "coat": 1.0, "coat_rough": 0.01]),
    sm("lack-perl", tr("Perleffekt-Lack", "Pearl paint"), tr("Lack", "Paint"), "lacquer", "#F4F1EA", 0.22, ["metallic": 0.25, "coat": 1.0, "sheen": 0.5]),
    sm("lack-klavier", tr("Klavierlack", "Piano lacquer"), tr("Lack", "Paint"), "lacquer", "#0B0B0C", 0.04, ["coat": 1.0, "coat_rough": 0.0]),
    sm("lack-pulver-fein", tr("Pulverlack fein", "Fine powder coat"), tr("Lack", "Paint"), "plastic_matt", "#2E3135", 0.55, ["coat": 0.0], bump: "orange"),
    sm("lack-pulver-grob", tr("Pulverlack grob / Hammerschlag", "Coarse powder coat / hammered"), tr("Lack", "Paint"), "plastic_matt", "#3A3D40", 0.45, ["coat": 0.0, "bump": 0.35], bump: "hammer"),
    sm("lack-softtouch", tr("Softtouch-Lack", "Soft-touch paint"), tr("Lack", "Paint"), "plastic_matt", "#4A4F55", 0.8, ["spec": 0.2, "sheen": 0.4]),
    sm("lack-gummiert", tr("Gummierter Lack", "Rubberized paint"), tr("Lack", "Paint"), "rubber", "#2B2E31", 0.7, ["spec": 0.3]),
    // Kunststoff
    sm("abs-glanz", tr("ABS glänzend", "Glossy ABS"), tr("Kunststoff", "Plastic"), "plastic_gloss", "#EDEDED", 0.22),
    sm("abs-matt", tr("ABS matt", "Matte ABS"), tr("Kunststoff", "Plastic"), "plastic_matt", "#D8D8D8", 0.55),
    sm("abs-genarbt", tr("ABS genarbt (Gehäuse)", "Textured ABS (housing)"), tr("Kunststoff", "Plastic"), "plastic_matt", "#3B3E42", 0.6, ["bump": 0.45], bump: "orange"),
    sm("pc-glanz", tr("Polycarbonat glänzend", "Glossy polycarbonate"), tr("Kunststoff", "Plastic"), "plastic_gloss", "#F2F2F2", 0.12, ["coat": 0.7]),
    sm("pp-halbmatt", tr("Polypropylen halbmatt", "Satin polypropylene"), tr("Kunststoff", "Plastic"), "plastic_matt", "#F3F1EA", 0.42, ["sss": 0.2, "sss_scale": 0.02]),
    sm("nylon", tr("Nylon (PA) matt", "Matte nylon (PA)"), tr("Kunststoff", "Plastic"), "plastic_matt", "#E8E1CF", 0.7, ["sss": 0.3, "sss_scale": 0.03]),
    sm("pom", tr("POM weiß", "White POM"), tr("Kunststoff", "Plastic"), "plastic_gloss", "#F5F5F2", 0.32, ["coat": 0.2, "sss": 0.25, "sss_scale": 0.02]),
    sm("druck-matt", tr("3D-Druck matt (PLA)", "Matte 3D print (PLA)"), tr("Kunststoff", "Plastic"), "plastic_matt", "#E1E1E1", 0.8, ["bump": 0.35], bump: "orange"),
    sm("druck-silk", tr("3D-Druck Silk (seidig, metallisch)", "Silk 3D print (metallic sheen)"), tr("Kunststoff", "Plastic"), "plastic_gloss", "#C8A25C", 0.28, ["metallic": 0.55, "coat": 0.4]),
    sm("plexi-weiss", tr("Plexiglas weiß", "White acrylic"), tr("Kunststoff", "Plastic"), "plastic_gloss", "#FAFAFA", 0.08, ["coat": 0.8]),
    sm("schwarz-glanz", tr("Kunststoff schwarz glänzend", "Glossy black plastic"), tr("Kunststoff", "Plastic"), "plastic_gloss", "#0E0E10", 0.1, ["coat": 0.8]),
    // Transluzent
    sm("tr-milch", tr("Milchig weiß (durchscheinend)", "Milky white (translucent)"), tr("Transluzent", "Translucent"), "translucent", "#FFFFFF", 0.55, ["trans": 0.85, "ior": 1.45]),
    sm("tr-opal", tr("Opal / Milchglas", "Opal glass"), tr("Transluzent", "Translucent"), "translucent", "#F4F4F4", 0.7, ["trans": 0.7, "ior": 1.45]),
    sm("tr-frost", tr("Satiniert klar (Frostglas)", "Frosted clear"), tr("Transluzent", "Translucent"), "translucent", "#FFFFFF", 0.35, ["trans": 1.0, "ior": 1.5]),
    sm("tr-acryl", tr("Klar glänzend (Acryl)", "Clear gloss (acrylic)"), tr("Transluzent", "Translucent"), "translucent", "#FFFFFF", 0.03, ["trans": 1.0, "ior": 1.49]),
    sm("tr-rauch", tr("Getönt klar (Rauchgrau)", "Tinted clear (smoke)"), tr("Transluzent", "Translucent"), "translucent", "#3A3A3C", 0.05, ["trans": 1.0, "ior": 1.49]),
    sm("tr-farbig", tr("Farbig klar", "Colored clear"), tr("Transluzent", "Translucent"), "translucent", "#2F7FD6", 0.05, ["trans": 1.0, "ior": 1.49]),
    sm("tr-farbig-milch", tr("Farbig milchig", "Colored milky"), tr("Transluzent", "Translucent"), "translucent", "#E05A5A", 0.5, ["trans": 0.85, "ior": 1.45]),
    sm("tr-bernstein", tr("Bernstein", "Amber"), tr("Transluzent", "Translucent"), "translucent", "#FFA630", 0.08, ["trans": 1.0, "ior": 1.54]),
    sm("tr-silikon", tr("Silikon transluzent", "Translucent silicone"), tr("Transluzent", "Translucent"), "translucent", "#F2F2F2", 0.35, ["trans": 0.3, "sss": 0.7, "sss_scale": 0.025]),
    sm("tr-silikon-farbig", tr("Silikon farbig durchscheinend", "Colored translucent silicone"), tr("Transluzent", "Translucent"), "translucent", "#46B3A8", 0.4, ["trans": 0.25, "sss": 0.8, "sss_scale": 0.03]),
    sm("tr-wachs", tr("Wachs / Kerze", "Wax / candle"), tr("Transluzent", "Translucent"), "translucent", "#F5E6C8", 0.4, ["trans": 0.1, "sss": 1.0, "sss_scale": 0.05]),
    sm("tr-lampenschirm", tr("Lampenschirm (Diffusor)", "Lampshade (diffuser)"), tr("Transluzent", "Translucent"), "translucent", "#FFF7E8", 0.9, ["trans": 0.6, "sheen": 0.3]),
    // Metall
    sm("m-alu-poliert", tr("Aluminium poliert", "Polished aluminum"), tr("Metall", "Metal"), "aluminium", "#E6E8E8", 0.12),
    sm("m-alu-gebuerstet", tr("Aluminium gebürstet", "Brushed aluminum "), tr("Metall", "Metal"), "brushed_alu", "#E3E5E6", 0.3),
    sm("m-alu-sand", tr("Aluminium sandgestrahlt", "Sandblasted aluminum "), tr("Metall", "Metal"), "aluminium", "#DCDEDF", 0.5, ["bump": 0.25], bump: "sand"),
    sm("m-edelstahl-geb", tr("Edelstahl gebürstet", "Brushed stainless steel"), tr("Metall", "Metal"), "brushed", "#C9CCCF", 0.35),
    sm("m-edelstahl-pol", tr("Edelstahl poliert", "Polished stainless steel"), tr("Metall", "Metal"), "steel", "#D3D6D8", 0.08),
    sm("m-chrom", tr("Chrom", "Chrome"), tr("Metall", "Metal"), "chrome", "#F0F0F0", 0.03),
    sm("m-spiegel", tr("Spiegel", "Mirror"), tr("Metall", "Metal"), "chrome", "#FFFFFF", 0.0),
    sm("m-nickel", "Nickel", tr("Metall", "Metal"), "steel", "#C6C0B4", 0.2),
    sm("m-titan", tr("Titan", "Titanium"), tr("Metall", "Metal"), "steel", "#8F8C88", 0.3),
    sm("m-zink", tr("Zink / verzinkt", "Zinc / galvanized"), tr("Metall", "Metal"), "galvanized", "#D4D8DC", 0.36),
    sm("m-kupfer", tr("Kupfer", "Copper"), tr("Metall", "Metal"), "copper", "#D98A5F", 0.18),
    sm("m-messing", tr("Messing", "Brass"), tr("Metall", "Metal"), "brass", "#D8B24A", 0.2),
    sm("m-bronze", "Bronze", tr("Metall", "Metal"), "brass", "#B0793F", 0.28),
    sm("m-gold", "Gold", tr("Metall", "Metal"), "gold", "#E8B84A", 0.15),
    sm("m-rose", tr("Roségold", "Rose gold"), tr("Metall", "Metal"), "gold", "#E0A38F", 0.16),
    sm("m-silber", tr("Silber", "Silver"), tr("Metall", "Metal"), "silver", "#F5F2E9", 0.08),
    sm("m-stahl-geb", tr("Stahl gebürstet", "Brushed steel"), tr("Metall", "Metal"), "brushed", "#BFC2C4", 0.32),
    sm("m-guss", tr("Gusseisen / Gussstahl", "Cast iron / cast steel"), tr("Metall", "Metal"), "steel", "#4A4C4F", 0.55, ["bump": 0.4], bump: "cast"),
    sm("m-schwarzstahl", tr("Schwarzstahl", "Black steel"), tr("Metall", "Metal"), "steel", "#1F2022", 0.4),
    // Eloxiert
    sm("e-silber", tr("Eloxiert Silber", "Anodized silver"), tr("Eloxiert", "Anodized"), "brushed_alu", "#D8DADC", 0.4, ["bump": 0.2], bump: "sand"),
    sm("e-schwarz", tr("Eloxiert Schwarz", "Anodized black"), tr("Eloxiert", "Anodized"), "black_anodized", "#121316", 0.4, ["bump": 0.2], bump: "sand"),
    sm("e-grau", tr("Eloxiert Space Grau", "Anodized space gray"), tr("Eloxiert", "Anodized"), "brushed_alu", "#6C6E72", 0.4, ["bump": 0.2], bump: "sand"),
    sm("e-rot", tr("Eloxiert Rot", "Anodized red"), tr("Eloxiert", "Anodized"), "brushed_alu", "#B3202A", 0.38, ["bump": 0.2], bump: "sand"),
    sm("e-orange", tr("Eloxiert Orange", "Anodized orange"), tr("Eloxiert", "Anodized"), "brushed_alu", "#E8731A", 0.38, ["bump": 0.2], bump: "sand"),
    sm("e-gold", tr("Eloxiert Gold", "Anodized gold"), tr("Eloxiert", "Anodized"), "brushed_alu", "#C79A3B", 0.38, ["bump": 0.2], bump: "sand"),
    sm("e-gruen", tr("Eloxiert Grün", "Anodized green"), tr("Eloxiert", "Anodized"), "brushed_alu", "#2E7D4F", 0.38, ["bump": 0.2], bump: "sand"),
    sm("e-blau", tr("Eloxiert Blau", "Anodized blue"), tr("Eloxiert", "Anodized"), "brushed_alu", "#1F4FA3", 0.38, ["bump": 0.2], bump: "sand"),
    sm("e-violett", tr("Eloxiert Violett", "Anodized violet"), tr("Eloxiert", "Anodized"), "brushed_alu", "#5B3A8C", 0.38, ["bump": 0.2], bump: "sand"),
    // Gummi & Silikon
    sm("g-schwarz", tr("Gummi schwarz", "Black rubber"), tr("Gummi & Silikon", "Rubber & silicone"), "rubber", "#1A1A1A", 0.85),
    sm("g-grau", tr("Gummi grau", "Gray rubber"), tr("Gummi & Silikon", "Rubber & silicone"), "rubber", "#6B6E70", 0.85),
    sm("g-weich", tr("Gummi weich (matt)", "Soft rubber (matte)"), tr("Gummi & Silikon", "Rubber & silicone"), "rubber", "#2A2A2C", 0.95, ["sheen": 0.3]),
    sm("g-neopren", tr("Neopren", "Neoprene"), tr("Gummi & Silikon", "Rubber & silicone"), "rubber", "#242628", 0.98, ["bump": 0.4], bump: "orange"),
    sm("s-opak", tr("Silikon opak", "Opaque silicone"), tr("Gummi & Silikon", "Rubber & silicone"), "plastic_matt", "#E8E8E8", 0.62, ["sss": 0.08, "sss_scale": 0.006, "coat": 0.0]),
    sm("s-farbig", tr("Silikon farbig", "Colored silicone"), tr("Gummi & Silikon", "Rubber & silicone"), "plastic_matt", "#E4572E", 0.45, ["sss": 0.4, "sss_scale": 0.02, "coat": 0.2]),
    // Glas
    sm("gl-klar", tr("Glas klar", "Clear glass"), tr("Glas", "Glass"), "glass", "#FFFFFF", 0.02),
    sm("gl-gruen", tr("Glas grün (Flasche)", "Green glass (bottle)"), tr("Glas", "Glass"), "glass", "#5FA36A", 0.02),
    sm("gl-braun", tr("Glas braun", "Brown glass"), tr("Glas", "Glass"), "glass", "#8A5A2B", 0.02),
    sm("gl-blau", tr("Glas blau", "Blue glass"), tr("Glas", "Glass"), "glass", "#3E78C4", 0.02),
    sm("gl-rauch", tr("Glas getönt", "Tinted glass"), tr("Glas", "Glass"), "glass", "#44474A", 0.02),
    // Keramik & Technik
    sm("k-keramik", tr("Keramik glasiert", "Glazed ceramic"), tr("Keramik & Technik", "Ceramic & technical"), "plastic_gloss", "#F6F4EE", 0.08, ["coat": 1.0, "coat_rough": 0.0]),
    sm("k-porzellan", tr("Porzellan", "Porcelain"), tr("Keramik & Technik", "Ceramic & technical"), "plastic_gloss", "#FBFAF6", 0.1, ["coat": 0.8, "sss": 0.15, "sss_scale": 0.01]),
    sm("k-led-weiss", tr("LED leuchtend weiß", "Glowing LED, white"), tr("Keramik & Technik", "Ceramic & technical"), "plastic_matt", "#FFFFFF", 0.5, ["emit": 8.0]),
    sm("k-led-warm", tr("LED leuchtend warmweiß", "Glowing LED, warm white"), tr("Keramik & Technik", "Ceramic & technical"), "plastic_matt", "#FFC884", 0.5, ["emit": 8.0]),
    sm("k-led-rot", tr("LED leuchtend rot", "Glowing LED, red"), tr("Keramik & Technik", "Ceramic & technical"), "plastic_matt", "#FF2A1F", 0.5, ["emit": 10.0]),
]

/// Ab Werk unter „Eigene Materialien“: nur das, was man mit Schnellwahl und Farbe nicht selbst hinbekommt
let factoryMaterials: [(String, String)] = [
    ("lack-metallic", tr("Metallic-Lack", "Metallic paint")), ("lack-perl", tr("Perleffekt-Lack", "Pearl paint")), ("lack-klavier", tr("Klavierlack", "Piano lacquer")), ("lack-pulver-grob", tr("Hammerschlag", "Hammered")), ("lack-softtouch", tr("Softtouch-Lack", "Soft-touch paint")),
    
    ("tr-opal", tr("Milchglas", "Milk glass")), ("tr-frost", tr("Frostglas", "Frosted glass")), ("tr-rauch", tr("Rauchglas", "Smoked glass")), ("tr-bernstein", tr("Bernstein", "Amber")), ("tr-silikon", tr("Silikon transluzent", "Translucent silicone")), ("tr-wachs", tr("Wachs", "Wax")), ("tr-lampenschirm", tr("Lampenschirm", "Lampshade")),
    ("gl-gruen", tr("Flaschenglas grün", "Green bottle glass")), ("gl-braun", tr("Flaschenglas braun", "Brown bottle glass")),
    ("k-keramik", tr("Keramik glasiert", "Glazed ceramic")), ("k-porzellan", tr("Porzellan", "Porcelain")),
    ("g-neopren", tr("Neopren", "Neoprene")),
    ("m-titan", tr("Titan", "Titanium")), ("m-bronze", "Bronze"), ("m-rose", tr("Roségold", "Rose gold")), ("m-guss", tr("Gusseisen", "Cast iron")),
    ("e-schwarz", tr("Eloxiert Schwarz", "Anodized black")), ("e-rot", tr("Eloxiert Rot", "Anodized red")), ("e-blau", tr("Eloxiert Blau", "Anodized blue")), ("e-gold", tr("Eloxiert Gold", "Anodized gold")),
]

/// Drei Reihen zu je 15 (Pastell, kräftig, dunkel): drei Neutraltöne, neun Farbfamilien, drei Spalten Beige und Braun
let quickColors: [(String, String)] = [
    (tr("Weiß", "White"), "#F5F5F5"), (tr("Perlgrau", "Pearl gray"), "#E2E2E2"), (tr("Hellgrau", "Light gray"), "#CFCFCF"), (tr("Zartrosa", "Pale pink"), "#F4A9A8"), (tr("Aprikose", "Apricot"), "#FFCC99"), (tr("Vanille", "Vanilla"), "#FFF0A6"), (tr("Lindgrün", "Lime green"), "#C8E6A0"), ("Mint", "#A8DDB5"), (tr("Eisblau", "Ice blue"), "#A6E3E9"), (tr("Himmelblau", "Sky blue"), "#AFD4F5"), (tr("Flieder", "Lilac"), "#CDB8E8"), ("Rosé", "#F8BBD0"), (tr("Elfenbein", "Ivory"), "#F2E9D5"), ("Beige", "#E8D8B8"), ("Greige", "#CBBFAE"),
    ("Silbergrau", "#B4B4B4"), (tr("Grau", "Gray"), "#9E9E9E"), (tr("Mittelgrau", "Medium gray"), "#808080"), (tr("Rot", "Red"), "#E53935"), ("Orange", "#FB8C00"), (tr("Gelb", "Yellow"), "#FDD835"), (tr("Hellgrün", "Light green"), "#8BC34A"), (tr("Grün", "Green"), "#43A047"), (tr("Türkis", "Turquoise"), "#00ACC1"), (tr("Blau", "Blue"), "#1E6FE0"), (tr("Violett", "Violet"), "#8E44AD"), ("Pink", "#EC407A"), ("Sand", "#D2B48C"), (tr("Karamell", "Caramel"), "#B07D4B"), ("Taupe", "#8B7D6B"),
    (tr("Dunkelgrau", "Dark gray"), "#5F5F5F"), (tr("Anthrazit", "Anthracite"), "#3A3D40"), (tr("Schwarz", "Black"), "#101010"), (tr("Weinrot", "Wine red"), "#8E1F24"), (tr("Terrakotta", "Terracotta"), "#B5533C"), (tr("Senfgelb", "Mustard"), "#C69214"), (tr("Oliv", "Olive"), "#6B7B2A"), (tr("Dunkelgrün", "Dark green"), "#1B5E20"), (tr("Petrol", "Teal"), "#00606B"), (tr("Dunkelblau", "Dark blue"), "#12306B"), (tr("Aubergine", "Eggplant"), "#4A235A"), (tr("Himbeere", "Raspberry"), "#A0164F"), (tr("Haselnuss", "Hazelnut"), "#8A5A36"), (tr("Braun", "Brown"), "#6D4C41"), (tr("Dunkelbraun", "Dark brown"), "#3E2A20"),
]

/// Öffnet den Mac-Farbwähler für ein Farbfeld (Doppelklick) und gibt jede Änderung als Hex zurück
final class QuickColorEditor: NSObject {
    static let shared = QuickColorEditor()
    var handler: ((String) -> Void)?
    func begin(initial: String, handler: @escaping (String) -> Void) {
        self.handler = handler
        let panel = NSColorPanel.shared
        let p = hexParts(initial)
        panel.setTarget(nil)
        panel.setAction(nil)
        panel.showsAlpha = false      // Aufhellen geht über den Regler "Helligkeit"
        // ältere Farben mit Deckkraft so zeigen, wie sie gerendert werden (zu Weiß gemischt)
        let mix = { (x: Double) in CGFloat(x * p.a + (1 - p.a)) }
        panel.color = NSColor(srgbRed: mix(p.r), green: mix(p.g), blue: mix(p.b), alpha: 1)
        panel.setTarget(self)
        panel.setAction(#selector(changed(_:)))
        panel.orderFront(nil)
    }
    @objc func changed(_ sender: NSColorPanel) {
        let n = sender.color.usingColorSpace(.sRGB) ?? .gray
        let hex = String(format: "#%02X%02X%02X", Int(round(n.redComponent * 255)), Int(round(n.greenComponent * 255)), Int(round(n.blueComponent * 255)))
        handler?(hex)
    }
}

/// Farbfeld. Ein eigenes, weil das von macOS beim zweiten Klick die Verbindung zum Farbwähler kappt.
struct HexWell: View {
    let hex: String
    let set: (String) -> Void
    var body: some View {
        Button { QuickColorEditor.shared.begin(initial: hex, handler: set) } label: {
            Capsule().fill(hexToColor(hex)).frame(width: 34, height: 18)
                .overlay(Capsule().stroke(Color.secondary.opacity(0.7), lineWidth: 1))
                .contentShape(Capsule())
        }.buttonStyle(.plain)
    }
}

struct MatSwatch: View {
    let m: StdMat
    var size: CGFloat = 64
    var body: some View {
        let c = hexToColor(m.color)
        ZStack {
            if m.trans > 0.3 { Checker().clipShape(Circle()).opacity(0.7) }
            Circle().fill(
                m.metal
                ? AnyShapeStyle(LinearGradient(stops: [.init(color: .white.opacity(0.95), location: 0), .init(color: c, location: 0.35),
                                                       .init(color: c.opacity(0.55), location: 0.7), .init(color: .white.opacity(0.5), location: 0.88),
                                                       .init(color: c.opacity(0.7), location: 1)], startPoint: .topLeading, endPoint: .bottomTrailing))
                : AnyShapeStyle(RadialGradient(colors: [c.opacity(m.trans > 0.3 ? 0.55 : 1), c.opacity(m.trans > 0.3 ? 0.8 : 1)], center: .init(x: 0.35, y: 0.3), startRadius: 0, endRadius: size * 0.8)))
            if m.bump == "cast" {
                Canvas { ctx, sz in      // wellige Gusshaut
                    for i in 0..<70 {
                        let x = sz.width * abs(sin(Double(i) * 12.9898)), y = sz.height * abs(sin(Double(i) * 78.233))
                        ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: sz.width * 0.1, height: sz.width * 0.08)), with: .color(i % 2 == 0 ? .white.opacity(0.22) : .black.opacity(0.28)))
                    }
                }.blur(radius: 1)
            }
            // Glanzlicht je nach Rauheit
            Ellipse().fill(Color.white.opacity(m.rough < 0.3 ? 0.75 : (m.rough < 0.6 ? 0.35 : 0.12)))
                .frame(width: size * (m.rough < 0.3 ? 0.22 : 0.4), height: size * (m.rough < 0.3 ? 0.14 : 0.24))
                .blur(radius: m.rough < 0.3 ? 0.5 : 4).offset(x: -size * 0.17, y: -size * 0.2)
            if (m.extra["emit"] ?? 0) > 0 { Circle().stroke(c.opacity(0.9), lineWidth: 3).blur(radius: 3) }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().stroke(Color.primary.opacity(0.18), lineWidth: 1))
    }
}


struct MatSpec: Codable, Equatable {
    var preset: String = "plastic_gloss"
    var color: String? = nil
    var roughness: Double? = nil
    var tex: TexRef? = nil
    var texScale: Double? = nil
    var texRot: Double? = nil
    var extra: [String: Double]? = nil   // Zusatzwerte der Standardbibliothek (Transmission, Streuung, Glanzschicht ...)
    var bump: String? = nil              // Oberflächenstruktur: sand, orange, cast, hammer, leather
    var std: String? = nil               // Name des Eintrags aus der Standardbibliothek
    var colorBase: String? = nil         // Ausgangsfarbe für den Regler Dunkler/Heller
    var colorShift: Double? = nil        // -1 (schwarz) bis +1 (weiß), 0 = Ausgangsfarbe
    var colorSat: Double? = nil          // -1 (grau) bis +1 (volle Sättigung), 0 = Ausgangsfarbe
    var kept: String? = nil              // Farbe des Teils, solange ein Material ohne eigene Farbe (Metall ...) darauf liegt
}

/// Lack, Kunststoff, Gummi: hier ist die Farbe die des Teils
let paintGloss: Set<String> = ["lacquer", "plastic_gloss"]
let paintPresets: Set<String> = ["lacquer", "plastic_gloss", "plastic_matt", "rubber"]

/// Erst dunkler/heller, dann Sättigung: so lässt sich der Farbverlust beim Aufhellen wieder ausgleichen
func adjustedHex(_ base: String, _ shift: Double, _ sat: Double) -> String {
    let h = shiftedHex(base, shift)
    if abs(sat) < 0.0005 { return h }
    let p = hexParts(h)
    let c = NSColor(srgbRed: CGFloat(p.r), green: CGFloat(p.g), blue: CGFloat(p.b), alpha: 1)
    var hh: CGFloat = 0, ss: CGFloat = 0, bb: CGFloat = 0, aa: CGFloat = 0
    c.getHue(&hh, saturation: &ss, brightness: &bb, alpha: &aa)
    let ns = sat < 0 ? Double(ss) * (1 + sat) : Double(ss) + (1 - Double(ss)) * sat
    let n = NSColor(hue: hh, saturation: CGFloat(ns), brightness: bb, alpha: 1).usingColorSpace(.sRGB) ?? c
    let out = String(format: "#%02X%02X%02X", Int(round(n.redComponent * 255)), Int(round(n.greenComponent * 255)), Int(round(n.blueComponent * 255)))
    return p.a < 0.995 ? out + String(format: "%02X", Int(round(p.a * 255))) : out
}

/// Macht eine Farbe dunkler (Regler links: Richtung Schwarz) oder heller (rechts: Richtung Weiß). Die Deckkraft bleibt erhalten.
func shiftedHex(_ base: String, _ shift: Double) -> String {
    let p = hexParts(base)
    func f(_ c: Double) -> Double { shift < 0 ? c * (1 + shift) : c + (1 - c) * shift }
    let h = String(format: "#%02X%02X%02X", Int(round(f(p.r) * 255)), Int(round(f(p.g) * 255)), Int(round(f(p.b) * 255)))
    return p.a < 0.995 ? h + String(format: "%02X", Int(round(p.a * 255))) : h
}

struct ModelBody: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let tris: Int
    let color: String?
}

/// Aufhelllicht: Flächenlampe, vom Betrachter aus gesehen platziert und auf einen Punkt am Modell gerichtet
struct FillLight: Codable, Equatable {
    var on = false
    var aim: [Double]? = nil     // Zielpunkt am Modell (wie der Fokuspunkt); nil = Modellmitte
    var normal: [Double]? = nil  // Richtung, in die die gewählte Fläche zeigt: von dort kommt das Licht
    var side = 35.0              // Grad links (-) / rechts (+) vom Betrachter aus gesehen
    var height = 30.0            // Grad über dem Boden
    var dist = 2.0               // Abstand in Modellgrößen
    var size = 1.0               // Größe der Lichtfläche in Modellgrößen
    var ev = 0.0                 // Stärke in Blenden
    var warm = 0.0               // -1 kalt bis +1 warm
}

/// Eine Softbox im Fotostudio: Lage vom Betrachter aus gesehen
struct SoftBox: Codable, Equatable {
    var on = true
    var side = 40.0        // Grad links (-) / rechts (+), 180 = hinter dem Modell
    var height = 25.0      // Grad über dem Boden
    var dist = 2.0         // Abstand in Modellgrößen
    var w = 1.2            // Breite in Modellgrößen
    var h = 1.0            // Höhe in Modellgrößen
    var ev = 0.0           // Helligkeit in Blenden
    var color = "#FFFFFF"  // Lichtfarbe
}

/// Softbox-Studio: drei Softboxen und ein Reflektor oben, dazu Hohlkehle in frei wählbarer Farbe
struct StudioLight: Codable, Equatable {
    var on = false
    var boxes: [SoftBox] = StudioLight.defaults
    var ambient = 0.0      // Grundhelligkeit des Raums in Blenden
    var floor = "#FFFFFF"  // Farbe von Boden und Hohlkehle
    var reflFile: String? = nil   // HDRI nur für Spiegelungen (beleuchtet nichts)
    var reflEV: Double? = nil     // Helligkeit der Spiegelung in Blenden
    var reflRot: Double? = nil    // Drehung in Grad
    var reflScale: Double? = nil  // Größe der Spiegelung (wie bei der HDRI-Beleuchtung)
    var reflTilt: Double? = nil   // Spiegelung höher / tiefer schieben in Grad
    var reflSoft: Double? = nil   // Weichheit (Gauß-Weichzeichner), 0 bis 1
    var reflColor: Double? = nil  // Farbigkeit der Spiegelung, 0 = farblos (Standard), 1 = Originalfarben
    static let names = [tr("Hauptlicht (Key)", "Key light"), tr("Aufhelllicht (Fill)", "Fill light"), tr("Streiflicht hinten (Rim)", "Rim light (back)"), tr("Reflektor oben (Top)", "Top reflector")]
    static let defaults: [SoftBox] = [
        SoftBox(side: 40, height: 25, dist: 2.0, w: 1.0, h: 1.0, ev: 0),
        SoftBox(side: -50, height: 15, dist: 2.2, w: 1.2, h: 1.2, ev: -1.0),
        SoftBox(side: 150, height: 20, dist: 2.0, w: 0.3, h: 1.2, ev: 0.5),      // Streifenlicht: schmal und hoch
        SoftBox(side: 0, height: 80, dist: 1.6, w: 1.4, h: 1.4, ev: -0.5)]
}

struct LightPreset: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var hdriFile: String
    var hdriRot: Double
    var hdriScale: Double?
    var hdriTilt: Double?
    var hdriHeight: Double? = nil
    var brightness: Double
    var shadow: Double
    var shadowRot: Double? = nil
    var fill: FillLight? = nil
    var hdriColor: Double? = nil
    var studio: StudioLight? = nil
    var hdriSoft: Double? = nil
    var floorMirror: Bool? = nil
}

struct MatPreset: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var spec: MatSpec
    var cat: String? = nil       // Gruppe der mitgelieferten Materialien; nil = selbst gespeichert
}

struct RenderPreset: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var width: Int
    var height: Int
    var samples: Int
    var crop: Bool
    var bgMode: String
    var bgExact: Bool?
    var bgReflect: Bool
    var bgRough: Double
    var bgCove: Bool?
    var shadowSat: Double?
    var bgStrength: Double?
}

/// Legt den gemeinsamen Ordner vor dem ersten Zugriff an. Sonst entsteht er erst beim ersten Nachladen,
/// und bis dahin Gespeichertes wäre scheinbar verschwunden.
enum SharedFolder {
    static func prepare() {
        let fm = FileManager.default, root = Library.root
        if !fm.fileExists(atPath: root) {
            try? fm.createDirectory(atPath: root, withIntermediateDirectories: true, attributes: nil)
            try? fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: root)
        }
        guard fm.isWritableFile(atPath: root) else { return }
        let own = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Render Butler").path
        var copy = [(own + "/eigene-presets.json", root + "/eigene-presets.json")]
        for n in (try? fm.contentsOfDirectory(atPath: own + "/Bibliothek")) ?? [] { copy.append((own + "/Bibliothek/" + n, root + "/" + n)) }
        for (from, to) in copy where fm.fileExists(atPath: from) && !fm.fileExists(atPath: to) { try? fm.copyItem(atPath: from, toPath: to) }
    }
}

/// Eigene Licht- und Material-Presets: eine Datei, gemeinsam für alle Modelle (und beide Mac-Konten, wenn der gemeinsame Ordner beschreibbar ist)
enum PresetFile {
    struct Doc: Codable {
        var lights: [LightPreset] = []
        var mats: [MatPreset] = []
        var renders: [RenderPreset] = []
        init(lights: [LightPreset] = [], mats: [MatPreset] = [], renders: [RenderPreset] = []) { self.lights = lights; self.mats = mats; self.renders = renders }
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            lights = try c.decodeIfPresent([LightPreset].self, forKey: .lights) ?? []
            mats = try c.decodeIfPresent([MatPreset].self, forKey: .mats) ?? []
            renders = try c.decodeIfPresent([RenderPreset].self, forKey: .renders) ?? []
        }
    }
    static var url: URL {
        let fm = FileManager.default
        let shared = URL(fileURLWithPath: Library.root)
        if fm.isWritableFile(atPath: shared.path) { return shared.appendingPathComponent("eigene-presets.json") }
        let d = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Render Butler")
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("eigene-presets.json")
    }
    static func load() -> Doc {
        var doc = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Doc.self, from: $0) } ?? Doc()
        // Mitgelieferte Materialien nur ein einziges Mal anlegen: Löschen und Umbenennen bleiben bestehen
        let marker = url.deletingLastPathComponent().appendingPathComponent("werksmaterialien-angelegt")
        if !FileManager.default.fileExists(atPath: marker.path) {
            doc.mats += factoryMaterials.map { id, name in
                let m = stdMaterials.first { $0.id == id }!
                return MatPreset(name: name, spec: MatSpec(preset: m.preset, color: m.color, roughness: m.rough, extra: m.extra.isEmpty ? nil : m.extra, bump: m.bump, std: m.id), cat: m.cat)
            }
            save(doc)
            if FileManager.default.fileExists(atPath: url.path) { try? Data().write(to: marker) }
        }
        // Carbon gibt es nicht mehr
        if doc.mats.contains(where: { $0.spec.std?.hasPrefix("k-carbon") == true }) {
            doc.mats.removeAll { $0.spec.std?.hasPrefix("k-carbon") == true }
            save(doc)
        }
        // Einmalige Nachbesserung der mitgelieferten Materialien: Kunststoffe raus, Gusseisen mit Gussstruktur
        let marker2 = url.deletingLastPathComponent().appendingPathComponent("werksmaterialien-170")
        if !FileManager.default.fileExists(atPath: marker2.path) {
            doc.mats.removeAll { $0.cat == tr("Kunststoff", "Plastic") && ["abs-genarbt", "druck-matt", "druck-silk"].contains($0.spec.std ?? "") }
            for i in doc.mats.indices where doc.mats[i].spec.std == "m-guss" && doc.mats[i].spec.bump == "sand" {
                doc.mats[i].spec.bump = "cast"; doc.mats[i].spec.extra = ["bump": 0.4]
            }
            save(doc)
            if FileManager.default.fileExists(atPath: url.path) { try? Data().write(to: marker2) }
        }
        // Einmalig: Gummi und Silikon auffüllen
        let marker3 = url.deletingLastPathComponent().appendingPathComponent("werksmaterialien-191")
        if !FileManager.default.fileExists(atPath: marker3.path) {
            let cat = tr("Gummi & Silikon", "Rubber & silicone")
            for (id, name) in [("g-schwarz", tr("Gummi schwarz", "Black rubber")), ("tr-silikon", tr("Silikon transluzent", "Translucent silicone")), ("s-opak", tr("Silikon weiß", "White silicone")), ("s-farbig", tr("Silikon farbig", "Colored silicone"))]
            where !doc.mats.contains(where: { $0.cat == cat && ($0.spec.std == id || $0.name == name) }) {
                guard let m = stdMaterials.first(where: { $0.id == id }) else { continue }
                doc.mats.append(MatPreset(name: name, spec: MatSpec(preset: m.preset, color: m.color, roughness: m.rough, extra: m.extra.isEmpty ? nil : m.extra, bump: m.bump, std: m.id), cat: cat))
            }
            save(doc)
            if FileManager.default.fileExists(atPath: url.path) { try? Data().write(to: marker3) }
        }
        return doc
    }
    static func save(_ doc: Doc) {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(doc) { try? d.write(to: url, options: .atomic) }
    }
}

struct Params: Codable, Equatable {
    var hdriFile: String = HDRILib.resolve(HDRILib.standard)
    var hdriRot: Double = 180
    var hdriTilt: Double? = nil       // Licht kippen um die waagerechte Achse in Grad
    var hdriHeight: Double? = nil     // alle Lichter höher (positiv) oder tiefer, in Grad
    var fill: FillLight? = nil        // Aufhelllicht
    var studio: StudioLight? = nil    // Softbox-Studio (statt HDRI-Beleuchtung, wenn an)
    var hdriColor: Double? = nil      // Farbigkeit der Beleuchtung: 1 = Original, 0 = nur hell/dunkel (nil = 1)
    var hdriSoft: Double? = nil       // Weichheit der Spiegelung in der HDRI-Beleuchtung (0 = scharf, nil = 0)
    var floorMirror: Bool? = nil     // Boden spiegelt sich im Modell (nil = nein)
    var hdriScale: Double? = nil      // Größe der Beleuchtung (1 = Original), optional damit alte Einstellungen lesbar bleiben
    var brightness: Double = 0
    var shadow: Double = 1.0
    var shadowRot: Double? = nil      // Schatten gegenüber dem Licht drehen, in Grad (nil = 0)
    var yaw: Double = 0
    var az: Double = 40
    var el: Double = 22
    var zoom: Double = 1.0
    var focal: Double = 70
    var ortho: Bool? = nil           // ohne Perspektive (orthogonal)
    var dof: Double = 0.0
    var width: Int = 1920
    var height: Int = 1080
    var samples: Int = 128
    var crop: Bool = false
    var bgMode: String = "transparent"    // transparent | color
    var bgColor: String = "#FFFFFF"   // Boden-/Hintergrundfarbe (Reiter Rendern, für HDRI und Softbox)
    var bgReflect: Bool = false
    var bgRough: Double = 0.12
    var bgExact: Bool? = nil        // Boden exakt in der gewählten Farbe, unabhängig von der Beleuchtung
    var bgPhoto: String? = nil      // Hintergrundfoto (Pfad), bgMode = "photo"
    var bgPhotoBlur: Double? = nil  // Weichzeichner für das Foto, 0 bis 1
    var bgPhotoTilt: Double? = nil  // Tiefenschärfe (Tilt-Shift) des Fotos, 0 bis 1
    var bgPhotoFocusY: Double? = nil // Höhe des Fokuspunkts im Foto, 0 = oben, 1 = unten
    var bgCove: Bool? = nil         // Hohlkehle statt endlichem Boden, nil = an
    var shadowSat: Double? = nil    // Sättigung des Schattens im exakten Bodenmodus, nil = 100 %
    var bgStrength: Double? = nil   // Sichtbarkeit der Boden-Spiegelung, nil = 100 %
    var tx: Double = 0      // Bildmitte, am Modell festgemacht
    var ty: Double = 0
    var tz: Double = 0
    var focusOn: Bool = false
    var fx: Double = 0
    var fy: Double = 0
    var fz: Double = 0
}

extension Params {
    /// Gespeicherte Projekte: Beleuchtung und Spiegelung auf die Dateien der Bibliothek umbiegen
    func nurBibliothek() -> Params {
        var q = self
        q.hdriFile = HDRILib.resolve(hdriFile)
        if let f = q.studio?.reflFile, !f.isEmpty { q.studio?.reflFile = HDRILib.match(f) }
        return q
    }
}

struct SavedView: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var yaw: Double, el: Double, az: Double, zoom: Double, focal: Double, dof: Double
    var tx: Double, ty: Double, tz: Double
    var focusOn: Bool, fx: Double, fy: Double, fz: Double
    var ori: [Double]
}

/// Eine abgetrennte Fläche, die als eigener Körper ein eigenes Material bekommt
/// Per Rechtsklick zusammengefügte Teile. parts[0] gibt Material und Koordinaten vor.
struct MergeGroup: Codable, Equatable { var name: String; var parts: [String] }

struct FaceGroup: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    var parent: String
    var seed: [Double] = []     // Punkt auf der Fläche in Körperkoordinaten
    var smooth: Bool = false    // mit Rundung (Knick bis 15 Grad) statt nur eben
    var ring: Bool? = nil       // ganzer Umfang einer Rundung (Achse aus den Knickkanten)
}

struct Decal: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    var body: String
    var imagePath: String
    var mode: String = "fill"          // fill = ganze Fläche füllen, free = frei platzieren
    var posU: Double = 0               // mm
    var posV: Double = 0
    var width: Double = 100            // mm, nur frei
    var rot: Double = 0                // Grad
    var seam: Double = 0               // Grad, nur umlaufende Flächen im Füllmodus
    var opacity: Double = 1
    var seed: [Double] = []            // Anklickpunkt in Modellkoordinaten
    var curved = false
    var full = false
    var circMM = 0.0
    var widthMM = 0.0
    var heightMM = 0.0
    var centerU: Double? = nil         // mm: Mitte der Fläche in Aufkleber-Koordinaten (Ursprung ist der Anklickpunkt)
    var centerV: Double? = nil
    var autoFit: Bool? = nil           // frei: Lage und Breite noch nicht von Hand verstellt

    /// Breite, mit der das unverzerrte Bild die Fläche waagerecht oder senkrecht ganz ausfüllt
    var fitWidth: Double? {
        guard widthMM > 0, heightMM > 0, let (w, h) = AppState.pixelSize(imagePath), w > 0, h > 0 else { return nil }
        return min(widthMM, heightMM * Double(w) / Double(h))
    }
    var untouched: Bool { autoFit ?? (posU == 0 && posV == 0 && width == max(10, (widthMM * 0.5).rounded())) }
    /// Mitten auf die Fläche setzen und einpassen
    mutating func fitToFace() {
        posU = centerU ?? 0; posV = centerV ?? 0
        width = fitWidth ?? max(10, (widthMM * 0.5).rounded())
        autoFit = true
    }
}

struct ProxyMesh { let name: String; let tris: Int; let data: Data }

/// Mischt eine Farbe zu Weiß (amount > 0) oder Schwarz (amount < 0)
func shaded(_ c: Color, _ amount: Double) -> Color {
    let n = NSColor(c).usingColorSpace(.sRGB) ?? NSColor.gray
    let t = CGFloat(min(abs(amount), 1)), target: CGFloat = amount >= 0 ? 1 : 0
    return Color(.sRGB, red: Double(n.redComponent + (target - n.redComponent) * t), green: Double(n.greenComponent + (target - n.greenComponent) * t),
                 blue: Double(n.blueComponent + (target - n.blueComponent) * t), opacity: Double(n.alphaComponent))
}

/// Kleine gezeichnete Kugel, die den Charakter des Materials zeigt (Lack, Gummi, Chrom, Glas …)
struct MaterialBall: View {
    let id: String
    let color: Color
    func blob(_ d: CGFloat, w: CGFloat, h: CGFloat, x: CGFloat, y: CGFloat, o: Double, blur: CGFloat, angle: Double = -35, tint: Color = .white) -> some View {
        Ellipse().fill(tint.opacity(o)).frame(width: d * w, height: d * h).rotationEffect(.degrees(angle)).blur(radius: d * blur).offset(x: d * x, y: d * y)
    }
    func env(_ c: Color, _ k: Double) -> LinearGradient {   // Umgebung: heller Himmel, dunkle Horizontlinie, helleres Dunkel unten
        LinearGradient(stops: [.init(color: shaded(c, 0.85 * k), location: 0), .init(color: shaded(c, 0.35 * k), location: 0.44),
                               .init(color: shaded(c, -0.78 * k), location: 0.5), .init(color: shaded(c, -0.3 * k), location: 0.62),
                               .init(color: shaded(c, 0.25 * k), location: 1)], startPoint: .top, endPoint: .bottom)
    }
    var body: some View {
        GeometryReader { g in
            let d = min(g.size.width, g.size.height)
            ZStack { content(d) }
                .frame(width: d, height: d)
                .clipShape(Circle())
        }.aspectRatio(1, contentMode: .fit)
    }
    @ViewBuilder func content(_ d: CGFloat) -> some View {
        let sphere = RadialGradient(colors: [shaded(color, 0.3), color, shaded(color, -0.55)], center: UnitPoint(x: 0.35, y: 0.3), startRadius: 0, endRadius: d * 0.85)
        let vignette = Circle().fill(RadialGradient(colors: [.clear, .black.opacity(0.4)], center: .center, startRadius: d * 0.28, endRadius: d * 0.5))
        switch id {
        case "lacquer":
            Circle().fill(RadialGradient(colors: [shaded(color, 0.12), shaded(color, -0.12), shaded(color, -0.62)], center: UnitPoint(x: 0.35, y: 0.3), startRadius: 0, endRadius: d * 0.85))
            blob(d, w: 0.7, h: 0.3, x: -0.05, y: -0.27, o: 0.28, blur: 0.05, angle: -20)
            blob(d, w: 0.2, h: 0.11, x: -0.18, y: -0.24, o: 1, blur: 0.012)
            Circle().stroke(LinearGradient(colors: [.clear, .white.opacity(0.4)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: d * 0.05).blur(radius: d * 0.02)
        case "plastic_gloss":
            Circle().fill(sphere)
            blob(d, w: 0.3, h: 0.17, x: -0.17, y: -0.2, o: 0.85, blur: 0.04)
        case "plastic_matt":
            Circle().fill(sphere)
            blob(d, w: 0.6, h: 0.45, x: -0.1, y: -0.12, o: 0.22, blur: 0.14)
        case "rubber":
            Circle().fill(RadialGradient(colors: [shaded(color, 0.05), shaded(color, -0.2), shaded(color, -0.7)], center: UnitPoint(x: 0.4, y: 0.35), startRadius: 0, endRadius: d * 0.85))
            blob(d, w: 0.55, h: 0.4, x: -0.1, y: -0.1, o: 0.1, blur: 0.15)
        case "chrome":
            Circle().fill(env(color, 1.0)); vignette
            blob(d, w: 0.16, h: 0.09, x: -0.2, y: -0.22, o: 1, blur: 0.012)
        case "silver":
            Circle().fill(env(color, 0.85)); vignette
            blob(d, w: 0.2, h: 0.1, x: -0.2, y: -0.22, o: 0.9, blur: 0.02)
        case "aluminium", "steel":
            Circle().fill(env(color, 0.55)); vignette
            blob(d, w: 0.3, h: 0.14, x: -0.16, y: -0.2, o: 0.5, blur: 0.05)
        case "gold", "copper", "brass":
            Circle().fill(env(color, 0.75)); vignette
            blob(d, w: 0.22, h: 0.11, x: -0.2, y: -0.22, o: 0.7, blur: 0.03)
        case "iron":
            Circle().fill(env(color, 0.35)); vignette
            blob(d, w: 0.5, h: 0.3, x: -0.1, y: -0.14, o: 0.2, blur: 0.1)
        case "galvanized":
            Circle().fill(env(color, 0.4))
            Canvas { ctx, size in      // angedeutete Zinkblumen
                for i in 0..<38 {
                    let a = Double(i) * 12.9898, b = Double(i) * 78.233
                    let x = size.width * abs(sin(a)), y = size.height * abs(sin(b)), r = size.width * 0.11
                    var p = Path()
                    for k in 0..<5 {
                        let w = Double(k) * 1.2566 + a
                        let q = CGPoint(x: x + cos(w) * r, y: y + sin(w) * r)
                        if k == 0 { p.move(to: q) } else { p.addLine(to: q) }
                    }
                    p.closeSubpath()
                    ctx.fill(p, with: .color(i % 2 == 0 ? .white.opacity(0.22) : .black.opacity(0.16)))
                }
            }
            vignette
            blob(d, w: 0.3, h: 0.14, x: -0.16, y: -0.2, o: 0.4, blur: 0.05)
        case "blasted_steel", "blasted_alu":
            Circle().fill(env(color, 0.25))
            Canvas { ctx, size in      // feine Körnung
                for i in 0..<320 {
                    let x = size.width * abs(sin(Double(i) * 12.9898)), y = size.height * abs(sin(Double(i) * 78.233))
                    ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.2, height: 1.2)), with: .color(i % 2 == 0 ? .white.opacity(0.45) : .black.opacity(0.3)))
                }
            }
            vignette
            blob(d, w: 0.55, h: 0.35, x: -0.12, y: -0.16, o: 0.28, blur: 0.12)
        case "brushed", "brushed_alu":
            Circle().fill(env(color, 0.4))
            Canvas { ctx, size in
                for i in 0..<26 {
                    let y = size.height * (Double(i) + 0.5) / 26
                    let o = 0.06 + 0.1 * abs(sin(Double(i) * 12.9898))
                    var p = Path(); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: size.width, y: y))
                    ctx.stroke(p, with: .color(i % 2 == 0 ? .white.opacity(o) : .black.opacity(o)), lineWidth: 0.6)
                }
            }.rotationEffect(.degrees(id == "brushed_alu" ? 28 : 0)).scaleEffect(1.5)
            vignette
            blob(d, w: 0.5, h: 0.14, x: -0.05, y: -0.22, o: 0.3, blur: 0.06, angle: -20)
        case "black_anodized":
            Circle().fill(RadialGradient(colors: [Color(white: 0.28), Color(white: 0.09), Color(white: 0.0)], center: UnitPoint(x: 0.35, y: 0.3), startRadius: 0, endRadius: d * 0.8))
            blob(d, w: 0.5, h: 0.2, x: -0.1, y: -0.2, o: 0.22, blur: 0.07)
            Circle().stroke(Color.white.opacity(0.12), lineWidth: d * 0.03).blur(radius: d * 0.01)
        case "emissive":
            Circle().fill(color.opacity(0.55)).blur(radius: d * 0.09)      // Lichtschein
            Circle().fill(RadialGradient(colors: [.white, color], center: .center, startRadius: d * 0.05, endRadius: d * 0.4)).padding(d * 0.09)
        case "glass":
            Circle().fill(color.opacity(0.1))
            Circle().fill(RadialGradient(colors: [.clear, .white.opacity(0.25)], center: .center, startRadius: d * 0.25, endRadius: d * 0.5))
            Circle().stroke(Color.white.opacity(0.75), lineWidth: d * 0.035).blur(radius: d * 0.006)
            Circle().stroke(LinearGradient(colors: [.white.opacity(0.0), .white.opacity(0.5)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: d * 0.03).padding(d * 0.13)
            blob(d, w: 0.24, h: 0.1, x: -0.2, y: -0.24, o: 0.95, blur: 0.012)
            blob(d, w: 0.3, h: 0.12, x: 0.16, y: 0.24, o: 0.4, blur: 0.04, angle: -35, tint: shaded(color, 0.5))
        case "translucent":
            Circle().fill(RadialGradient(colors: [shaded(color, 0.7).opacity(0.95), color.opacity(0.75), shaded(color, -0.3).opacity(0.55)], center: UnitPoint(x: 0.5, y: 0.45), startRadius: 0, endRadius: d * 0.55))
            blob(d, w: 0.5, h: 0.4, x: 0.02, y: 0.02, o: 0.35, blur: 0.12)
            Circle().stroke(Color.white.opacity(0.35), lineWidth: d * 0.03).blur(radius: d * 0.012)
        default:
            Circle().fill(LinearGradient(colors: [color.opacity(0.75), color], startPoint: .topLeading, endPoint: .bottomTrailing))
        }
    }
}

/// Zerlegt "#RRGGBB" oder "#RRGGBBAA" in Rot, Grün, Blau, Deckkraft
func hexParts(_ h: String) -> (r: Double, g: Double, b: Double, a: Double) {
    let s = h.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
    var v: UInt64 = 0
    Scanner(string: s).scanHexInt64(&v)
    if s.count >= 8 {
        return (Double((v >> 24) & 255) / 255, Double((v >> 16) & 255) / 255, Double((v >> 8) & 255) / 255, Double(v & 255) / 255)
    }
    return (Double((v >> 16) & 255) / 255, Double((v >> 8) & 255) / 255, Double(v & 255) / 255, 1)
}
/// Die Farbe, wie sie gerendert wird: eine Deckkraft unter 100 % mischt die Farbe zu Weiß (Schwarz wird so zu Grau)
func hexToColor(_ h: String) -> Color {
    let p = hexParts(h)
    return Color(red: p.r * p.a + (1 - p.a), green: p.g * p.a + (1 - p.a), blue: p.b * p.a + (1 - p.a))
}
/// Die Farbe samt Deckkraft für den Farbwähler
func hexToColorRaw(_ h: String) -> Color {
    let p = hexParts(h)
    return Color(red: p.r, green: p.g, blue: p.b).opacity(p.a)
}
func colorToHex(_ c: Color) -> String {
    let n = NSColor(c).usingColorSpace(.sRGB) ?? .gray
    let base = String(format: "#%02X%02X%02X", Int(round(n.redComponent * 255)), Int(round(n.greenComponent * 255)), Int(round(n.blueComponent * 255)))
    return n.alphaComponent < 0.995 ? base + String(format: "%02X", Int(round(n.alphaComponent * 255))) : base
}

// MARK: - Bibliothek (Materialien und HDRIs aus /Users/Shared/Render-Butler-Bibliothek)

struct TexRef: Codable, Equatable {
    var id: String
    var name: String
    var maps: [String: String]
    var sizeM: Double
}

struct LibMaterial: Identifiable {
    let id: String
    let name: String
    let category: String
    let thumb: String?
    let maps: [String: String]
    let sizeM: Double
}

struct LibHDRI: Identifiable {
    let id: String
    let name: String
    let cats: [String]
    let file: String
    let thumb: String?
    var original = ""          // Name bei Poly Haven
}

/// Deutsche Namen der mitgelieferten Beleuchtungen (Schlüssel: Dateiname ohne _2k)
/// Angezeigte Namen: Reihen je Name fortlaufend nummeriert (1, 2, 3 statt der Nummern bei Poly Haven)
let hdriNamesShown: [String: String] = {
    var reihen: [String: [(Int, String)]] = [:]
    for (key, name) in hdriNamesDE {
        guard let r = name.range(of: " [0-9]+$", options: .regularExpression), let n = Int(name[r].dropFirst()) else { continue }
        reihen[String(name[..<r.lowerBound]), default: []].append((n, key))
    }
    var out = hdriNamesDE
    for (stamm, liste) in reihen {
        // gibt es denselben Namen auch ohne Nummer, zählt die Reihe ab 2
        let start = hdriNamesDE.values.contains(stamm) ? 2 : 1
        for (i, e) in liste.sorted(by: { $0.0 < $1.0 }).enumerated() { out[e.1] = "\(stamm) \(start + i)" }
    }
    return out
}()

let hdriNamesDE: [String: String] = [
    "abandoned_bakery": tr("Verlassene Bäckerei", "Abandoned bakery"),
    "abandoned_construction": tr("Verlassener Rohbau", "Abandoned construction"),
    "abandoned_factory_canteen_01": tr("Alte Werkskantine", "Old factory canteen"),
    "abandoned_games_room_01": tr("Verlassener Spieleraum", "Abandoned games room"),
    "abandoned_hall_01": tr("Verlassene Halle", "Abandoned hall"),
    "acoustical_shell": tr("Konzertmuschel", "Acoustic shell"),
    "aircraft_workshop_01": tr("Flugzeugwerkstatt", "Aircraft workshop"),
    "artist_workshop": tr("Künstleratelier", "Artist studio"),
    "autoshop_01": tr("Autowerkstatt", "Auto service"),
    "beach_cloudy_bridge": tr("Strand unter der Brücke", "Beach under the bridge"),
    "belfast_farmhouse": tr("Wiese am Bauernhaus", "Farm meadow"),
    "blocky_photo_studio": tr("Fotostudio mit Blöcken", "Studio with blocks"),
    "blue_photo_studio": tr("Blaues Fotostudio", "Blue photo studio"),
    "boiler_room": tr("Heizungsraum", "Boiler room"),
    "brown_photostudio_01": tr("Braunes Fotostudio 1", "Brown photo studio 1"),
    "brown_photostudio_05": tr("Braunes Fotostudio 5", "Brown photo studio 5"),
    "brown_photostudio_07": tr("Braunes Fotostudio 7", "Brown photo studio 7"),
    "cape_hill": tr("Felskuppe am Abend", "Cliff top, evening"),
    "cape_recife_beach": tr("Weiter Sandstrand", "Wide sandy beach"),
    "charolettenbrunn_park": tr("Park, bedeckt", "Park, overcast"),
    "christmas_photo_studio_01": tr("Weihnachtsstudio 1", "Christmas studio 1"),
    "christmas_photo_studio_04": tr("Weihnachtsstudio 4", "Christmas studio 4"),
    "church_meeting_room": tr("Gemeindesaal", "Community hall"),
    "church_museum": tr("Kirchenmuseum", "Church museum"),
    "cinema_lobby": tr("Kinofoyer", "Cinema lobby"),
    "circus_arena": tr("Zirkusmanege", "Circus arena"),
    "creepy_bathroom": tr("Düsteres Bad", "Gloomy bathroom"),
    "cyclorama_hard_light": tr("Hohlkehle, hartes Licht", "Cyclorama, hard light"),
    "dancing_hall": tr("Tanzsaal", "Dance hall"),
    "decor_shop": tr("Dekoladen", "Décor shop"),
    "dry_cracked_lake": tr("Ausgetrockneter See", "Dry lake bed"),
    "ferndale_studio_02": "Studio Ferndale 2",
    "ferndale_studio_03": "Studio Ferndale 3",
    "ferndale_studio_04": "Studio Ferndale 4",
    "ferndale_studio_05": "Studio Ferndale 5",
    "ferndale_studio_07": "Studio Ferndale 7",
    "ferndale_studio_09": "Studio Ferndale 9",
    "ferndale_studio_10": "Studio Ferndale 10",
    "flower_road": tr("Sandweg zwischen Blumenfeldern", "Flower field path"),
    "fouriesburg_mountain_midday": tr("Berge am Mittag", "Mountains at noon"),
    "future_parking": tr("Schotterplatz vor Hochhäusern", "Gravel plaza by towers"),
    "garage": "Garage",
    "gear_store": tr("Gerätelager", "Equipment shed"),
    "glass_passage": tr("Glasgang", "Glass passage"),
    "glasshouse_interior": tr("Gewächshaus", "Greenhouse"),
    "golden_gate_hills": tr("Dünen und Hügel", "Dunes and hills"),
    "hamburg_hbf": tr("Hamburg Hauptbahnhof", "Hamburg central station"),
    "hangar_interior": tr("Flugzeughangar", "Aircraft hangar"),
    "historic_cloister_passage": tr("Alter Kreuzgang", "Old cloister"),
    "hochsal_field": tr("Feldweg", "Dirt road"),
    "hospital_room_2": tr("Krankenzimmer", "Hospital room"),
    "industrial_workshop_foundry": tr("Gießereihalle", "Foundry hall"),
    "ingwe_beach_sunny": tr("Sonniger Strand", "Sunny beach"),
    "je_gray_park": tr("Weite Wiese", "Open meadow"),
    "lake_pier": tr("Bootssteg", "Jetty"),
    "lakes": tr("Seenlandschaft", "Lake landscape"),
    "lakeside": tr("Felsen am See", "Lakeside rocks"),
    "lakeside_sunrise": tr("Seeufer bei Sonnenaufgang", "Lakeshore at sunrise"),
    "lookout": tr("Beobachtungsstand", "Lookout"),
    "machine_shop_01": tr("Maschinenhalle 1", "Machine hall 1"),
    "machine_shop_02": tr("Maschinenhalle 2", "Machine hall 2"),
    "machine_shop_03": tr("Maschinenhalle 3", "Machine hall 3"),
    "marry_hall": tr("Festsaal Hochzeit", "Wedding hall"),
    "mirrored_hall": tr("Spiegelsaal", "Hall of mirrors"),
    "modern_bathroom": tr("Modernes Bad", "Modern bathroom"),
    "monbachtal_riverbank": tr("Bachufer im Wald", "Forest stream"),
    "monks_forest": tr("Waldweg", "Forest path"),
    "monkstown_castle": tr("Burgruine", "Castle ruin"),
    "monochrome_studio_04": tr("Monochrom-Studio", "Monochrome studio"),
    "mossy_forest": tr("Mooswald", "Mossy forest"),
    "museum_of_ethnography": tr("Völkerkundemuseum", "Ethnology museum"),
    "neon_photostudio": tr("Neon-Fotostudio", "Neon photo studio"),
    "newman_lobby": tr("Foyer Newman", "Newman lobby"),
    "old_apartments_walkway": tr("Laubengang Altbau", "Old building arcade"),
    "old_depot": tr("Altes Depot", "Old depot"),
    "park_parking": tr("Parkplatz im Grünen", "Green parking lot"),
    "paul_lobe_haus": "Paul-Löbe-Haus",
    "pav_studio_02": tr("Studio PAV 2", "PAV studio 2"),
    "pav_studio_03": tr("Studio PAV 3", "PAV studio 3"),
    "penguin_museum": tr("Pinguinmuseum", "Penguin museum"),
    "phalzer_forest_01": tr("Pfälzer Wald", "Palatinate forest"),
    "photo_studio_broadway_hall": tr("Fotostudio Broadway", "Broadway photo studio"),
    "pillars": tr("Säulenhalle", "Pillared hall"),
    "poly_haven_studio": tr("Studio Poly Haven", "Poly Haven studio"),
    "pond_bridge_night": tr("Teich bei Nacht", "Pond at night"),
    "qwantani_moon_noon_puresky": tr("Mondnacht, klar", "Clear moonlit night"),
    "qwantani_moonrise_puresky": tr("Mondaufgang", "Moonrise"),
    "qwantani_night_puresky": tr("Nachthimmel", "Night sky"),
    "qwantani_sunrise_puresky": tr("Sonnenaufgang", "Sunrise"),
    "qwantani_sunset_puresky": tr("Sonnenuntergang", "Sunset"),
    "reading_room": tr("Lesesaal", "Reading room"),
    "river_alcove": tr("Flussufer", "Riverbank"),
    "rooitou_park": tr("Grüne Wiese", "Green meadow"),
    "royal_esplanade": tr("Einkaufspassage", "Shopping arcade"),
    "salt_rock_beach_cloudy": tr("Strand mit Wolken", "Beach with clouds"),
    "salt_rock_beach_sunrise": tr("Strand bei Sonnenaufgang", "Beach at sunrise"),
    "san_giuseppe_bridge": tr("Brücke in Venedig", "Bridge in Venice"),
    "school_quad": tr("Überdachter Schulhof", "Covered schoolyard"),
    "scythian_tombs_puresky": tr("Schleierwolken am Abend", "Wispy evening clouds"),
    "secluded_beach": tr("Einsame Bucht", "Lonely bay"),
    "short_tunnel": tr("Kurzer Tunnel", "Short tunnel"),
    "shudu_lake": tr("Stiller See, bedeckt", "Quiet lake, overcast"),
    "signal_hill_sunrise": tr("Aussichtsstraße bei Sonnenaufgang", "Scenic road at sunrise"),
    "small_cathedral_02": tr("Kleine Kathedrale", "Small cathedral"),
    "small_empty_room_2": tr("Leeres Zimmer 2", "Empty room 2"),
    "small_empty_room_3": tr("Leeres Zimmer 3", "Empty room 3"),
    "small_empty_room_4": tr("Leeres Zimmer 4", "Empty room 4"),
    "snow_field_2_puresky": tr("Bedeckter Himmel", "Overcast sky"),
    "snowy_field": tr("Schneefeld", "Snow field"),
    "snowy_park_01": tr("Park im Schnee", "Park in snow"),
    "spaichingen_hill": tr("Grüner Hügel", "Green hill"),
    "st_peters_square_night": tr("Petersplatz bei Nacht", "St. Peter's Square at night"),
    "storeroom": tr("Abstellraum", "Storage room"),
    "story_studio_04": tr("Story-Studio", "Story studio"),
    "studio_country_hall": tr("Studio Landhaussaal", "Country hall studio"),
    "studio_kominka_03": "Studio Kominka",
    "studio_kontrast_01": tr("Studio Kontrast 1", "Contrast studio 1"),
    "studio_kontrast_02": tr("Studio Kontrast 2", "Contrast studio 2"),
    "studio_kontrast_04": tr("Studio Kontrast 4", "Contrast studio 4"),
    "studio_small_01": tr("Kleines Studio 1", "Small studio 1"),
    "studio_small_07": tr("Kleines Studio 7", "Small studio 7"),
    "studio_small_08": tr("Kleines Studio 8", "Small studio 8"),
    "studio_small_09": tr("Kleines Studio 9", "Small studio 9"),
    "sunny_vondelpark": tr("Herbstpark in der Sonne", "Sunny autumn park"),
    "sunset_in_the_chalk_quarry": tr("Kreidegrube im Abendlicht", "Chalk pit, evening"),
    "surgery": tr("Operationssaal", "Operating room"),
    "syferfontein_1d_clear_puresky": tr("Tiefe Abendsonne", "Low evening sun"),
    "syferfontein_6d_clear_puresky": tr("Klare Morgensonne", "Clear morning sun"),
    "table_mountain_1": tr("Tafelberg", "Table mountain"),
    "teufelsberg_lookout": tr("Ausblick Teufelsberg", "Teufelsberg view"),
    "tv_studio": tr("Fernsehstudio", "TV studio"),
    "unfinished_office": tr("Rohbau-Büro", "Unfinished office"),
    "unfinished_office_night": tr("Rohbau-Büro bei Nacht", "Unfinished office at night"),
    "university_workshop": tr("Uni-Werkstatt", "University workshop"),
    "urban_courtyard_02": tr("Hof zwischen Wohnblocks", "Courtyard between blocks"),
    "urban_street_04": tr("Straße in der Stadt", "City street"),
    "ushaka_sea_world_aquarium": "Aquarium",
    "vulture_hide": tr("Beobachtungshütte", "Bird hide"),
    "warm_restaurant": tr("Gemütliches Restaurant", "Cozy restaurant"),
    "wasteland_clouds_puresky": tr("Wolkenhimmel", "Cloudy sky"),
    "white_chapel": tr("Weiße Kapelle", "White chapel"),
    "white_home_studio": tr("Weißes Heimstudio", "White home studio"),
    "white_studio_01": tr("Weißes Studio 1", "White studio 1"),
    "white_studio_02": tr("Weißes Studio 2", "White studio 2"),
    "white_studio_03": tr("Weißes Studio 3", "White studio 3"),
    "white_studio_04": tr("Weißes Studio 4", "White studio 4"),
    "white_studio_05": tr("Weißes Studio 5", "White studio 5"),
    "winter_river": tr("Fluss im Winter", "River in winter"),
    "witsand_woolshop": tr("Dorfladen Witsand", "Witsand village shop"),
    "wooden_lounge": tr("Holz-Lounge", "Wooden lounge"),
    "wooden_studio_02": tr("Holzstudio 2", "Wood studio 2"),
    "wooden_studio_07": tr("Holzstudio 7", "Wood studio 7"),
    "wooden_studio_09": tr("Holzstudio 9", "Wood studio 9"),
    "wooden_studio_10": tr("Holzstudio 10", "Wood studio 10"),
    "wooden_studio_11": tr("Holzstudio 11", "Wood studio 11"),
    "wooden_studio_18": tr("Holzstudio 18", "Wood studio 18"),
    "workshop": tr("Werkstatt", "Workshop"),
    "yaris_interior_garage": tr("Auto-Innenraum in Garage", "Car interior in garage"),
    "zwartkops_pit": tr("Boxengasse Rennstrecke", "Pit lane, race track"),
]
/// Schlüssel zu Pfad oder Dateiname: ohne Endung und ohne _2k / _4k
func hdriKey(_ file: String) -> String {
    var n = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
    for suf in ["_4k", "_2k", "_1k"] where n.hasSuffix(suf) { n = String(n.dropLast(suf.count)) }
    return n
}
/// Anzeigename einer Beleuchtung; eigene und nachgeladene Bilder heißen wie ihre Datei
func hdriName(_ file: String) -> String { hdriNamesShown[hdriKey(file)] ?? hdriKey(file).replacingOccurrences(of: "_", with: " ") }

/// Studios mit farbigem Licht (bei Poly Haven "Coloured & Gel Lighting")
let effectStudios: Set<String> = ["ferndale_studio_02", "ferndale_studio_04", "ferndale_studio_05", "ferndale_studio_10", "neon_photostudio",
                                  "wooden_studio_07", "wooden_studio_09", "wooden_studio_10", "wooden_studio_11"]
/// Wenige Gruppen reichen: farbiges Licht = Effektstudio, "pure skies" = Himmel, "studio" = Fotostudio, nur "outdoor" (ohne "indoor") = Außenaufnahme, der Rest Innenraum
let hdriCategories = [tr("Fotostudios", "Photo studios"), tr("Effektstudios", "Effect studios"), tr("Innenräume", "Interiors"), tr("Außenaufnahmen", "Outdoors"), tr("Himmel", "Skies")]
/// Feste Reihenfolge in „Himmel“, alle anderen Gruppen sind nach Namen sortiert
let skyOrder = ["wasteland_clouds_puresky", "snow_field_2_puresky", "scythian_tombs_puresky", "qwantani_night_puresky", "qwantani_sunrise_puresky",
                "qwantani_sunset_puresky", "syferfontein_6d_clear_puresky", "syferfontein_1d_clear_puresky", "qwantani_moon_noon_puresky", "qwantani_moonrise_puresky"]
func skyRank(_ file: String) -> Int { skyOrder.firstIndex(of: hdriKey(file)) ?? skyOrder.count }
func hdriGroup(id: String, cats: [String]) -> String {
    let c = cats.map { $0.lowercased() }
    if effectStudios.contains(hdriKey(id)) { return tr("Effektstudios", "Effect studios") }
    if c.contains("pure skies") { return tr("Himmel", "Skies") }
    if c.contains("studio") || id.lowercased().contains("studio") { return tr("Fotostudios", "Photo studios") }
    return c.contains("outdoor") && !c.contains("indoor") ? tr("Außenaufnahmen", "Outdoors") : tr("Innenräume", "Interiors")
}

/// Weiter / Zurück: erst durch die gewählte Kategorie, an deren Ende in die nächste
enum HDRIStep {
    static func next(_ cur: String, _ d: Int, category: String, chain: [String], list: (String) -> [String]) -> (String, String)? {
        let here = list(category)
        if let i = here.firstIndex(of: cur) {
            if here.indices.contains(i + d) { return (category, here[i + d]) }
        } else if let f = d > 0 ? here.first : here.last { return (category, f) }
        guard var c = chain.firstIndex(of: category) else {        // "Alle": einfach im Kreis
            return (d > 0 ? here.first : here.last).map { (category, $0) }
        }
        for _ in chain.indices {
            c = (c + d + chain.count) % chain.count
            let l = list(chain[c]), inOrder = d > 0 ? l : l.reversed()
            if let f = inOrder.first(where: { $0 != cur }) { return (chain[c], f) }   // nie zweimal dasselbe Bild hintereinander
        }
        return nil
    }
}

struct EmbedChoice: Codable, Equatable { var model = true; var decals = true; var textures = true; var photo = true }

/// Projektdatei: ohne Inhalte wie früher reiner Text (JSON), sonst ein gepacktes Archiv mit project.json und den Dateien
enum ProjectBundle {
    struct Ref { let kind: Int; let original: String; let source: URL; let inPack: String }   // 0 Modell, 1 Aufkleber, 2 Textur, 3 Hintergrundfoto

    static var cacheRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(tr("Render Butler/Projekte", "Render Butler/Projects"))
    }

    /// Begleitdateien neben dem Modell (OBJ: Materialdatei, glTF: Geometrie und Bilder)
    static func companions(_ model: URL) -> [String] {
        let dir = model.deletingLastPathComponent()
        var names: [String] = []
        switch model.pathExtension.lowercased() {
        case "obj":
            if let h = try? FileHandle(forReadingFrom: model), let d = try? h.read(upToCount: 1_000_000) {
                for line in String(decoding: d, as: UTF8.self).split(whereSeparator: \.isNewline) where line.hasPrefix("mtllib ") {
                    names.append(line.dropFirst(7).trimmingCharacters(in: .whitespaces))
                }
                try? h.close()
            }
        case "gltf":
            if let d = try? Data(contentsOf: model), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                for key in ["buffers", "images"] {
                    for e in (j[key] as? [[String: Any]]) ?? [] {
                        if let u = e["uri"] as? String, !u.hasPrefix("data:") { names.append(u.removingPercentEncoding ?? u) }
                    }
                }
            }
        default: break
        }
        return names.filter { safe($0) && FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }
    static func safe(_ rel: String) -> Bool { !rel.hasPrefix("/") && !rel.split(separator: "/").contains("..") }

    static func references(model: URL, origin: String, decals: [Decal], specs: [String: MatSpec], photo: String?) -> [Ref] {
        var out: [Ref] = [Ref(kind: 0, original: origin, source: model, inPack: "model/" + model.lastPathComponent)]
        for n in companions(model) {
            out.append(Ref(kind: 0, original: URL(fileURLWithPath: origin).deletingLastPathComponent().appendingPathComponent(n).path,
                           source: model.deletingLastPathComponent().appendingPathComponent(n), inPack: "model/" + n))
        }
        var seen = Set<String>()
        func add(_ kind: Int, _ path: String) {
            guard !path.isEmpty, FileManager.default.fileExists(atPath: path), seen.insert(path).inserted else { return }
            out.append(Ref(kind: kind, original: path, source: URL(fileURLWithPath: path),
                           inPack: "\(["model", "decals", "textures", "photo"][kind])/\(seen.count)-\((path as NSString).lastPathComponent)"))
        }
        for d in decals { add(1, d.imagePath) }
        for m in specs.values { for v in (m.tex?.maps ?? [:]).values { add(2, v) } }
        add(3, photo ?? "")
        return out
    }

    static func size(_ refs: [Ref], _ kind: Int) -> Int64 {
        refs.filter { $0.kind == kind }.reduce(0) { $0 + (((try? FileManager.default.attributesOfItem(atPath: $1.source.path))?[.size] as? Int64) ?? 0) }
    }

    /// Die drei Haken im Speichern-Dialog
    @MainActor static func checkboxes(_ refs: [Ref], _ c: EmbedChoice) -> (view: NSView, choice: () -> EmbedChoice) {
        let titles = [tr("Modell(e) in die Projektdatei einbeziehen", "Include model(s) in the project file"), tr("Aufkleber in die Projektdatei einbeziehen", "Include stickers in the project file"), tr("Texturen in die Projektdatei einbeziehen", "Include textures in the project file"), tr("Hintergrundfoto in die Projektdatei einbeziehen", "Include background photo in the project file")]
        let on = [c.model, c.decals, c.textures, c.photo]
        let boxes: [NSButton] = (0..<4).map { i in
            let n = size(refs, i)
            let b = NSButton(checkboxWithTitle: titles[i] + (n > 0 ? " (\(ByteCountFormatter.string(fromByteCount: n, countStyle: .file)))" : tr(" (keine)", " (none)")), target: nil, action: nil)
            b.state = on[i] ? .on : .off
            b.isEnabled = n > 0
            return b
        }
        let stack = NSStackView(views: boxes)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 12, right: 20)
        stack.frame = NSRect(x: 0, y: 0, width: 440, height: 124)
        return (stack, { EmbedChoice(model: boxes[0].state == .on, decals: boxes[1].state == .on, textures: boxes[2].state == .on, photo: boxes[3].state == .on) })
    }

    private static func ditto(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = args
        try p.run(); p.waitUntilExit()
        if p.terminationStatus != 0 { throw CocoaError(.fileWriteUnknown) }
    }

    static func write(_ project: AppState.ProjectFile, refs: [Ref], to target: URL) throws {
        let fm = FileManager.default
        var f = project
        let c = f.embed ?? EmbedChoice()
        let take = refs.filter { [c.model, c.decals, c.textures, c.photo][$0.kind] }
        f.files = take.isEmpty ? nil : Dictionary(take.map { ($0.original, $0.inPack) }, uniquingKeysWith: { a, _ in a })
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let json = try enc.encode(f)
        if take.isEmpty { try json.write(to: target, options: .atomic); return }
        let tmp = fm.temporaryDirectory.appendingPathComponent("rb-" + UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        let stage = tmp.appendingPathComponent("inhalt")
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        try json.write(to: stage.appendingPathComponent("project.json"))
        for r in take {
            let dst = stage.appendingPathComponent("files/" + r.inPack)
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: dst.path) { try fm.copyItem(at: r.source, to: dst) }
        }
        let zip = tmp.appendingPathComponent("paket.zip")
        try ditto(["-c", "-k", "--norsrc", "--zlibCompressionLevel", "1", stage.path, zip.path])     // Stufe 1: deutlich schneller, kaum größer
        // erst die fertige Datei an ihren Platz: bricht etwas ab, bleibt die alte Projektdatei heil
        try Data(contentsOf: zip, options: .mappedIfSafe).write(to: target, options: .atomic)
    }

    /// Liest beide Formen. Bei einem Paket liegen die Dateien danach in "folder"
    static func read(_ url: URL) -> (AppState.ProjectFile, URL?)? {
        let fm = FileManager.default
        guard let h = try? FileHandle(forReadingFrom: url), let head = try? h.read(upToCount: 2) else { return nil }
        try? h.close()
        if head != Data("PK".utf8) {
            guard let d = try? Data(contentsOf: url), let f = try? JSONDecoder().decode(AppState.ProjectFile.self, from: d) else { return nil }
            return (f, nil)
        }
        // ein fester Ordner je Projektdatei, damit die Pfade auch beim nächsten Start noch stimmen
        let key = url.path.utf8.reduce(UInt64(5381)) { ($0 &* 33) &+ UInt64($1) }
        let folder = cacheRoot.appendingPathComponent(String(key, radix: 16))
        try? fm.removeItem(at: folder)
        do { try fm.createDirectory(at: folder, withIntermediateDirectories: true); try ditto(["-x", "-k", url.path, folder.path]) } catch { return nil }
        guard let d = try? Data(contentsOf: folder.appendingPathComponent("project.json")),
              let f = try? JSONDecoder().decode(AppState.ProjectFile.self, from: d) else { return nil }
        return (f, folder)
    }

    static func packed(_ original: String, _ files: [String: String]?, _ folder: URL?) -> String? {
        guard let rel = files?[original], safe(rel), let folder else { return nil }
        let p = folder.appendingPathComponent("files/" + rel).path
        return FileManager.default.fileExists(atPath: p) ? p : nil
    }
}

@MainActor
final class Library: ObservableObject {
    static let root: String = {
        return "/Users/Shared/Render-Butler-Bibliothek"
    }()
    @Published var materials: [LibMaterial] = []
    @Published var hdris: [LibHDRI] = []
    var hdriThumb: [String: String] = [:]

    init() { reload() }

    func reload() {
        // Bei einem neuen Nutzer gibt es noch keine Bibliothek, dann bleibt j leer
        let j = FileManager.default.contents(atPath: Library.root + "/library_index.json")
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        func abs(_ r: String?) -> String? { r.map { Library.root + "/" + $0 } }
        var ms: [LibMaterial] = []
        for e in (j["materials"] as? [[String: Any]]) ?? [] {
            guard let id = e["id"] as? String, let maps = e["maps"] as? [String: String] else { continue }
            var am: [String: String] = [:]
            for (k, v) in maps { am[k] = Library.root + "/" + v }
            ms.append(LibMaterial(id: id, name: e["name"] as? String ?? id, category: e["category"] as? String ?? tr("Sonstiges", "Other"),
                                  thumb: abs(e["thumb"] as? String), maps: am, sizeM: e["size_m"] as? Double ?? 1))
        }
        ms.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        var hs: [LibHDRI] = []
        var th: [String: String] = [:]
        let own = FileManager.default.contents(atPath: HDRILib.bundled + "liste.json")
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] }
        for e in own ?? (j["hdris"] as? [[String: Any]]) ?? [] {
            guard let id = e["id"] as? String else { continue }
            let f = e["file"] as? String ?? "hdris/\(id)_1k.hdr"
            let file = HDRILib.match(f) ?? Library.root + "/" + f
            let t = own != nil ? HDRILib.bundled + "thumbs/\(id).png" : abs(e["thumb"] as? String)
            hs.append(LibHDRI(id: id, name: hdriNamesShown[hdriKey(f)] ?? e["name"] as? String ?? id, cats: e["categories"] as? [String] ?? [], file: file, thumb: t, original: e["name"] as? String ?? id))
            if let t { th[file] = t }
        }
        hs.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        materials = ms; hdris = hs; hdriThumb = th
    }
}

/// Lädt alle Beleuchtungen in 2K oder 4K von Poly Haven. Fertige Dateien bleiben, ein zweiter Klick holt nur den Rest.
@MainActor
final class HDRILoader: ObservableObject {
    static let shared = HDRILoader()
    @Published var res = ""          // "2k" oder "4k", leer = es läuft nichts
    @Published var done = 0
    @Published var total = 0
    @Published var message = ""
    @Published var broken = false     // Poly Haven antwortet anders als gewohnt, das muss der Entwickler wissen
    private var task: Task<Void, Never>?
    enum Outcome { case ok, offline, gone, failed }
    static let reportPage = URL(string: "https://github.com/Ralle2D/render-butler/issues")!

    /// Beim Öffnen des Beleuchtungsfensters: gibt es die Adresse noch? Geprüft wird ein Licht, geladen wird nichts.
    func check(ids: [String], folder: String) {
        guard res.isEmpty, !Self.missing(folder, ids, "4k").isEmpty else { broken = false; return }
        Task {
            let r = await Self.probe(HDRILib.standard)
            if r == .gone { broken = true } else if r == .ok { broken = false }     // ohne Netz bleibt alles, wie es war
        }
    }
    nonisolated static func probe(_ id: String) async -> Outcome {
        do {
            var q = get(try await link(id, "4k").url)
            q.httpMethod = "HEAD"
            try status(await URLSession.shared.data(for: q).1)
            return .ok
        } catch { return outcome(error) }
    }
    private struct Gone: Error {}
    nonisolated private static func status(_ r: URLResponse) throws {
        let c = (r as? HTTPURLResponse)?.statusCode ?? 0
        if c == 200 { return }
        if (400..<500).contains(c) && c != 429 { throw Gone() }
        throw URLError(.badServerResponse)
    }
    nonisolated private static func outcome(_ e: Error) -> Outcome {
        if e is Gone { return .gone }
        let net: [URLError.Code] = [.notConnectedToInternet, .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed]
        if let u = e as? URLError, net.contains(u.code) { return .offline }
        return .failed
    }
    /// Aktuelle Adresse und Prüfsumme einer Datei bei Poly Haven erfragen
    nonisolated private static func link(_ id: String, _ res: String) async throws -> (url: URL, md5: String) {
        guard let api = URL(string: "https://api.polyhaven.com/files/" + id) else { throw Gone() }
        let (d, resp) = try await URLSession.shared.data(for: get(api))
        try status(resp)
        guard let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let h = (j["hdri"] as? [String: Any])?[res] as? [String: Any], let f = h["hdr"] as? [String: Any],
              let s = f["url"] as? String, let url = URL(string: s), let md5 = f["md5"] as? String else { throw Gone() }
        return (url, md5)
    }

    nonisolated static func file(_ folder: String, _ id: String, _ res: String) -> String { folder + id + "_" + res + ".hdr" }
    nonisolated static func missing(_ folder: String, _ ids: [String], _ res: String) -> [String] {
        ids.filter { id in ![folder, HDRILib.shared].contains { FileManager.default.fileExists(atPath: file($0, id, res)) } }
    }

    func start(_ r: String, ids: [String], folder: String, finished: @escaping () -> Void) {
        guard res.isEmpty else { return }
        let todo = Self.missing(folder, ids, r)
        if todo.isEmpty { return }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let need = Int64(todo.count) * (r == "4k" ? 26_000_000 : 7_000_000)
        if let free = (try? URL(fileURLWithPath: folder).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage, free < need {
            message = tr("Zu wenig Speicherplatz.", "Not enough disk space."); return
        }
        res = r; total = ids.count; done = ids.count - todo.count; message = ""; broken = false
        task = Task {
            var count: [Outcome: Int] = [:], inARow = 0
            await withTaskGroup(of: Outcome.self) { group in
                var rest = todo[...]
                for _ in 0..<min(4, rest.count) { let id = rest.removeFirst(); group.addTask { await Self.fetch(id, r, folder) } }
                while let o = await group.next() {
                    count[o, default: 0] += 1
                    if o == .ok { done += 1; inARow = 0 } else { inARow += 1 }
                    if inARow >= 8 { group.cancelAll(); break }      // dann nicht alle durchprobieren
                    if !Task.isCancelled, let id = rest.popFirst() { group.addTask { await Self.fetch(id, r, folder) } }
                }
            }
            let gone = count[.gone] ?? 0, offline = count[.offline] ?? 0, failed = count[.failed] ?? 0
            if Task.isCancelled { message = tr("Abgebrochen.", "Canceled.") }
            else if gone >= 8 && count[.ok] == nil { broken = true }
            else if offline > 0 { message = tr("Keine Verbindung. Bitte später noch einmal.", "No connection. Please try again later.") }
            else if failed > 0 { message = tr("\(failed) nicht geladen. Noch einmal klicken.", "\(failed) not downloaded. Click again.") }
            else if gone > 0 { message = gone == 1 ? tr("1 Licht gibt es bei Poly Haven nicht mehr. Es bleibt in 1K.", "1 light is no longer available at Poly Haven. It stays at 1K.") : tr("\(gone) Lichter gibt es bei Poly Haven nicht mehr. Sie bleiben in 1K.", "\(gone) lights are no longer available at Poly Haven. They stay at 1K.") }
            res = ""
            finished()
        }
    }
    func cancel() { task?.cancel() }

    nonisolated private static func get(_ url: URL) -> URLRequest {
        var q = URLRequest(url: url)
        q.setValue("Render-Butler/\(appVersion) (+https://github.com/Ralle2D/render-butler)", forHTTPHeaderField: "User-Agent")
        return q
    }
    /// Eine Datei holen und gegen die Prüfsumme von Poly Haven prüfen
    nonisolated private static func fetch(_ id: String, _ res: String, _ folder: String) async -> Outcome {
        var last = Outcome.failed
        for attempt in 0..<3 {
            if Task.isCancelled { break }
            do {
                let l = try await link(id, res)
                let (tmp, resp) = try await URLSession.shared.download(for: get(l.url))
                defer { try? FileManager.default.removeItem(at: tmp) }
                try status(resp)
                let sum = Insecure.MD5.hash(data: try Data(contentsOf: tmp, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
                guard sum == l.md5 else { throw URLError(.cannotDecodeContentData) }
                let dst = file(folder, id, res)
                try? FileManager.default.removeItem(atPath: dst)
                try FileManager.default.moveItem(atPath: tmp.path, toPath: dst)
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dst)   // auch für andere Konten lesbar
                return .ok
            } catch {
                last = outcome(error)
                if last == .gone { break }      // nochmal fragen bringt hier nichts
                if attempt < 2 { try? await Task.sleep(nanoseconds: 2_000_000_000) }
            }
        }
        return last
    }
}

/// Die beiden Knöpfe oben im Beleuchtungsfenster
struct HDRILoadBar: View {
    @ObservedObject var st: AppState
    @ObservedObject var lib: Library
    @ObservedObject var loader = HDRILoader.shared
    var body: some View {
        let ids = lib.hdris.map { $0.id }
        HStack(spacing: 10) {
            if loader.res.isEmpty {
                let has4 = HDRILoader.missing(HDRILib.folder, ids, "4k").isEmpty
                let has2 = HDRILoader.missing(HDRILib.folder, ids, "2k").isEmpty
                if has4 {
                    Text(tr("Alle Beleuchtungen sind in 4K da.", "All lighting is available in 4K."))
                    Button(tr("Im Finder zeigen", "Show in Finder")) { HDRILib.reveal("4k") }
                } else {
                    Text(tr("Schärfere Spiegelungen:", "Sharper reflections:"))
                    if has2 {       // geladen: der Knopf führt zu den Dateien
                        Button { HDRILib.reveal("2k") } label: { Text(tr("2K geladen ✓", "2K downloaded ✓")).foregroundStyle(.secondary) }
                            .help(tr("Im Finder zeigen", "Show in Finder"))
                            .contextMenu { Button(tr("Im Finder zeigen", "Show in Finder")) { HDRILib.reveal("2k") } }
                    } else {
                        Button(tr("2K laden (1 GB)", "Download 2K (1 GB)")) { load("2k", ids) }
                            .contextMenu { if !HDRILib.downloaded("2k").isEmpty { Button(tr("Im Finder zeigen", "Show in Finder")) { HDRILib.reveal("2k") } } }
                    }
                    Button(tr("4K laden (4 GB)", "Download 4K (4 GB)")) { load("4k", ids) }
                        .contextMenu { if !HDRILib.downloaded("4k").isEmpty { Button(tr("Im Finder zeigen", "Show in Finder")) { HDRILib.reveal("4k") } } }
                }
                Text(loader.message).foregroundStyle(.secondary)
            } else {
                Text(tr("Lade \(loader.res.uppercased()): \(loader.done) von \(loader.total)", "Loading \(loader.res.uppercased()): \(loader.done) of \(loader.total)")).monospacedDigit()
                ProgressView(value: Double(loader.done), total: Double(max(loader.total, 1))).frame(width: 200)
                Button(tr("Abbrechen", "Cancel")) { loader.cancel() }
            }
            Spacer()
        }.font(.callout)
        .onAppear { loader.check(ids: ids, folder: HDRILib.folder) }
        if loader.broken {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(tr("Der Download geht nicht mehr.", "The download no longer works."))
                Link(tr("Dem Entwickler melden", "Report to the developer"), destination: HDRILoader.reportPage)
                Spacer()
            }.font(.callout)
        }
    }
    private func load(_ r: String, _ ids: [String]) {
        loader.start(r, ids: ids, folder: HDRILib.folder) { [weak st] in st?.lightFilesChanged() }
    }
}

final class ThumbCache {
    static let shared = NSCache<NSString, NSImage>()
    static func image(_ path: String?) -> NSImage? {
        guard let path else { return nil }
        if let i = shared.object(forKey: path as NSString) { return i }
        guard let i = NSImage(contentsOfFile: path) else { return nil }
        shared.setObject(i, forKey: path as NSString)
        return i
    }
    static func average(_ path: String?) -> NSColor? {
        guard let img = image(path), let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return NSColor(red: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
    }
}

struct ThumbView: View {
    let path: String?
    var body: some View {
        Group {
            if let i = ThumbCache.image(path) { Image(nsImage: i).resizable().aspectRatio(contentMode: .fill) }
            else { Color.gray.opacity(0.25) }
        }
    }
}

/// Kreuz im Suchfeld, leert den Suchbegriff
struct ClearSearch: ViewModifier {
    @Binding var text: String
    func body(content: Content) -> some View {
        content.overlay(alignment: .trailing) {
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).padding(.trailing, 6).help(tr("Suche löschen", "Clear search"))
            }
        }
    }
}

struct StarButton: View {
    let on: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: on ? "star.fill" : "star").font(.system(size: 12))
                .foregroundStyle(on ? Color.yellow : Color.secondary)
                .padding(4).background(.ultraThinMaterial, in: Circle())
        }.buttonStyle(.plain).help(on ? tr("Aus den Favoriten entfernen", "Remove from favorites") : tr("Zu den Favoriten", "Add to favorites"))
    }
}

/// Kugel zu einem beliebigen Material
struct SpecSwatch: View {
    let spec: MatSpec
    @ObservedObject var lib: Library
    let size: CGFloat
    var body: some View {
        if spec.preset == "tex", let t = spec.tex {
            ThumbView(path: lib.materials.first { $0.id == t.id }?.thumb ?? t.maps["color"]).frame(width: size, height: size).clipShape(Circle())
        } else {
            let pr = preset(spec.preset)
            if spec.std != nil || spec.extra != nil || spec.bump != nil {
                MatSwatch(m: StdMat(id: "", name: "", cat: "", preset: spec.preset, color: spec.color ?? pr.defaultColor, rough: spec.roughness ?? pr.defaultRough, extra: spec.extra ?? [:], bump: spec.bump), size: size)
            } else {
                MaterialBall(id: spec.preset, color: hexToColor(spec.color ?? pr.defaultColor)).frame(width: size, height: size)
            }
        }
    }
}

struct MaterialLibrarySheet: View {
    @ObservedObject var st: AppState
    @ObservedObject var lib: Library
    @Environment(\.dismiss) var dismiss
    static let own = tr("Ohne Gruppe", "No group"), textures = tr("Foto-Texturen", "Photo textures")
    func group(_ m: MatPreset) -> String { m.cat ?? Self.own }
    var cats: [String] { [tr("Alle", "All")] + st.matGroups + (st.matPresets.contains { $0.cat == nil } ? [Self.own] : []) + (lib.materials.isEmpty ? [] : [Self.textures]) }
    func matches(_ name: String) -> Bool { st.libQuery.isEmpty || name.localizedCaseInsensitiveContains(st.libQuery) }
    func count(_ c: String) -> Int {
        if c == Self.textures { return lib.materials.count }
        if c == tr("Alle", "All") { return st.matPresets.count + lib.materials.count }
        return st.matPresets.filter { group($0) == c }.count
    }
    func swatch(_ spec: MatSpec) -> some View { SpecSwatch(spec: spec, lib: lib, size: 76) }
    func iconButton(_ icon: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 12)).frame(width: 24, height: 24).background(.regularMaterial, in: Circle())
        }.buttonStyle(.plain).help(help)
    }
    func tile<V: View>(_ name: String, _ active: Bool, @ViewBuilder _ image: () -> V) -> some View {
        VStack(spacing: 4) {
            image().overlay(Circle().stroke(Color.accentColor, lineWidth: active ? 4 : 0))
            Text(name).font(.caption).fontWeight(active ? .bold : .regular).lineLimit(2).multilineTextAlignment(.center).frame(width: 112, height: 30, alignment: .top)
        }
    }
    var body: some View {
        let cat = cats.contains(st.libCat) ? st.libCat : tr("Alle", "All")
        let mine = st.matPresets.filter { (cat == tr("Alle", "All") || group($0) == cat) && matches($0.name) }
        let tex = lib.materials.filter { (cat == tr("Alle", "All") || cat == Self.textures) && matches($0.name) }
        HStack(spacing: 0) {
            List {
                ForEach(cats, id: \.self) { c in
                    Button { st.libCat = c } label: { HStack { Text(c); Spacer(); Text("\(count(c))").foregroundStyle(.secondary) }.contentShape(Rectangle()) }
                        .buttonStyle(.plain).fontWeight(cat == c ? .bold : .regular)
                        .contextMenu {
                            if st.matGroups.contains(c) {
                                Button(tr("Gruppe umbenennen …", "Rename group …")) { st.groupText = c; st.groupDialog = c }
                                Button(tr("Gruppe löschen (Materialien bleiben)", "Delete group (materials stay)")) { st.deleteGroup(c) }
                            }
                        }
                }
                Button { st.groupText = ""; st.groupForMat = nil; st.groupDialog = "" } label: { Label(tr("Neue Gruppe", "New group"), systemImage: "plus") }
                    .buttonStyle(.borderless)
            }.frame(width: 210)
            .alert(tr("„\(st.matPresets.first { $0.id == st.deleteMat }?.name ?? "")“ löschen?", "Delete “\(st.matPresets.first { $0.id == st.deleteMat }?.name ?? "")”?"), isPresented: Binding(get: { st.deleteMat != nil }, set: { if !$0 { st.deleteMat = nil } })) {
                Button(tr("Löschen", "Delete"), role: .destructive) { st.matPresets.removeAll { $0.id == st.deleteMat }; st.deleteMat = nil }
                Button(tr("Abbrechen", "Cancel"), role: .cancel) { st.deleteMat = nil }
            }
            Divider()
            VStack(spacing: 8) {
                HStack {
                    TextField(tr("Suchen", "Search"), text: $st.libQuery).textFieldStyle(.roundedBorder).modifier(ClearSearch(text: $st.libQuery))
                    Button(tr("Poly Haven und ambientCG …", "Poly Haven and ambientCG …")) { dismiss(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { st.showOnlineLib = true } }
                    Button(tr("Schließen", "Close")) { dismiss() }
                }
                if mine.isEmpty && tex.isEmpty {
                    Spacer()
                    Text(!st.libQuery.isEmpty ? tr("Nichts gefunden.", "Nothing found.") : tr("Noch leer. Rechtsklick auf ein Material: „Verschieben nach“.", "Still empty. Right-click a material: “Move to”.")).foregroundStyle(.secondary)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 10)], spacing: 14) {
                            ForEach(mine) { m in
                                tile(m.name, st.selectedSpec == m.spec) { swatch(m.spec) }
                                    .contentShape(Rectangle())
                                    .onTapGesture(count: 2) { st.applyMatPreset(m); dismiss(); st.openMatEditor(m.id) }
                                    .onTapGesture { st.applyMatPreset(m); dismiss() }
                                    .overlay(alignment: .top) {
                                        if st.hoverMat == m.id {
                                            HStack {
                                                iconButton("pencil", tr("Umbenennen", "Rename")) { st.presetRenameText = m.name; st.renamingMat = m.id }
                                                Spacer()
                                                iconButton("trash", tr("Löschen", "Delete")) { st.deleteMat = m.id }
                                            }.frame(width: 108)
                                        }
                                    }
                                    .onHover { inside in if inside { st.hoverMat = m.id } else if st.hoverMat == m.id { st.hoverMat = nil } }
                                    .contextMenu {
                                        Button(tr("Bearbeiten …", "Edit …")) { st.applyMatPreset(m); dismiss(); st.openMatEditor(m.id) }
                                        Menu(tr("Verschieben nach", "Move to")) {
                                            ForEach(st.allMatGroups, id: \.self) { g in Button(g) { st.moveMat(m.id, to: g) } }
                                            Button(Self.own) { st.moveMat(m.id, to: nil) }
                                            Divider()
                                            Button(tr("Neue Gruppe …", "New group …")) { st.groupText = ""; st.groupForMat = m.id; st.groupDialog = "" }
                                        }
                                        Button(tr("Umbenennen …", "Rename …")) { st.presetRenameText = m.name; st.renamingMat = m.id }
                                        Button(tr("Mit aktuellem Material überschreiben", "Overwrite with current material")) {
                                            if let i = st.matPresets.firstIndex(where: { $0.id == m.id }), let s = st.selectedSpec { st.matPresets[i].spec = s }
                                        }
                                        Button(tr("Löschen …", "Delete …"), role: .destructive) { st.deleteMat = m.id }
                                    }
                            }
                            ForEach(tex) { m in
                                Button { st.applyLibrary(m); dismiss() } label: {
                                    tile(m.name, st.selectedSpec?.tex?.id == m.id) { ThumbView(path: m.thumb).frame(width: 76, height: 76).clipShape(Circle()) }
                                }.buttonStyle(.plain)
                            }
                        }.padding(6)
                    }
                    Text(tr("Doppelklick: bearbeiten. Rechtsklick: umbenennen, überschreiben oder löschen.", "Double-click: edit. Right-click: rename, overwrite or delete.")).font(.caption).foregroundStyle(.secondary)
                }
            }.padding(10)
        }
        .frame(width: 900, height: 660)
        .onAppear { lib.reload() }
        .background(Color.clear.alert(st.groupDialog == "" ? tr("Neue Gruppe", "New group") : tr("Gruppe umbenennen", "Rename group"), isPresented: Binding(get: { st.groupDialog != nil }, set: { if !$0 { st.groupDialog = nil } })) {
            TextField("Name", text: $st.groupText)
            Button(tr("Speichern", "Save")) { st.confirmGroup() }
            Button(tr("Abbrechen", "Cancel"), role: .cancel) { st.groupDialog = nil }
        })
        .alert(tr("Material umbenennen", "Rename material"), isPresented: Binding(get: { st.renamingMat != nil }, set: { if !$0 { st.renamingMat = nil } })) {
            TextField("Name", text: $st.presetRenameText)
            Button(tr("Speichern", "Save")) {
                let n = st.presetRenameText.trimmingCharacters(in: .whitespaces)
                if !n.isEmpty, let i = st.matPresets.firstIndex(where: { $0.id == st.renamingMat }) { st.matPresets[i].name = n }
                st.renamingMat = nil
            }
            Button(tr("Abbrechen", "Cancel"), role: .cancel) { st.renamingMat = nil }
        }
    }
}

/// Kleines schwebendes Fenster zum Bearbeiten eines Materials (Doppelklick). Die Änderungen sieht man direkt am Modell.
@MainActor final class MatEditorWindow {
    static let shared = MatEditorWindow()
    private var panel: NSPanel?
    private weak var back: NSWindow?      // bekommt nach dem Schließen wieder den Fokus, sonst verpufft der nächste Klick
    func open(_ st: AppState) {
        close()
        let main = NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible }
        back = main
        let host = NSHostingController(rootView: MaterialEditorView(st: st))
        let p = NSPanel(contentViewController: host)
        p.styleMask = [.titled, .utilityWindow]        // kein Schließknopf: beendet wird mit den drei Knöpfen
        p.title = tr("Material bearbeiten", "Edit material")
        p.isFloatingPanel = true
        p.isReleasedWhenClosed = false
        if let f = main?.frame { p.setFrameTopLeftPoint(NSPoint(x: f.minX + 24, y: f.maxY - 90)) }
        p.makeKeyAndOrderFront(nil)
        panel = p
    }
    func close() {
        guard panel != nil else { return }
        panel?.close(); panel = nil
        back?.makeKey()
    }
}

/// Regler für ein Fotomaterial: Größe, Drehung, Relief und Farbe (rechte Spalte und Materialfenster)
struct TexControls: View {
    @ObservedObject var st: AppState
    let spec: MatSpec
    let t: TexRef
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        ThumbView(path: st.library.materials.first { $0.id == t.id }?.thumb ?? t.maps["color"]).frame(width: 54, height: 54).clipShape(RoundedRectangle(cornerRadius: 6))
                        VStack(alignment: .leading) { Text(t.name).font(.callout.bold()); Text(tr("Echte Größe der Kachel: \(String(format: "%.1f", t.sizeM)) m", "Real tile size: \(String(format: "%.1f", t.sizeM)) m")).font(.caption).foregroundStyle(.secondary) }
                    }
                    // angezeigt wird die Größe der Struktur (rechts = gröber); gespeichert bleibt wie bisher der Kehrwert texScale
            SliderRow(title: tr("Größe der Struktur", "Structure size"), value: Binding(
                get: { -log2(spec.texScale ?? 1) }, set: { v in st.edit { $0.texScale = pow(2, -v) } }),
                range: -12...3, typed: -14...7, display: { String(format: "%.2f×", pow(2, $0)) }, log2Scale: true, standard: -log2(st.fittingTexScale(t.sizeM)))
            SliderRow(title: tr("Struktur drehen", "Rotate structure"), value: Binding(
                        get: { wrap180(spec.texRot ?? 0) }, set: { v in st.edit { $0.texRot = v < 0 ? v + 360 : v } }), range: -180...180, format: "%+.0f", unit: "°", standard: 0)
                    Text(tr("Schnellansicht zeigt nur die Grundfarbe.", "Quick view shows the base color only.")).font(.caption).foregroundStyle(.secondary)
                    SliderRow(title: tr("Relief (echte Tiefe)", "Relief (real depth)"), value: Binding(
                        get: { spec.extra?["tx_relief"] ?? 0 }, set: { v in
                            st.edit { var e = $0.extra ?? [:]; e["tx_relief"] = v > 0 ? v : nil; $0.extra = e.isEmpty ? nil : e }
                            if v > 0, t.maps["disp"] == nil { st.fetchDisp(t) }
                        }), range: 0...5, typed: 0...20, format: "%.2f", unit: " mm", standard: 0, curve: 3)
                    Text(tr("Längere Renderzeit.", "Longer render time.")).font(.caption2).foregroundStyle(.secondary)
                    Text(tr("Farbe anpassen", "Adjust color")).font(.subheadline).foregroundStyle(.secondary)
                    SliderRow(title: tr("Farbton", "Hue"), value: Binding(
                        get: { spec.extra?["tx_hue"] ?? 0 }, set: { v in st.edit { var e = $0.extra ?? [:]; e["tx_hue"] = v; $0.extra = e } }), range: -180...180, unit: "°", standard: 0)
                    SliderRow(title: tr("Sättigung", "Saturation"), value: Binding(
                        get: { (spec.extra?["tx_sat"] ?? 1) * 100 }, set: { v in st.edit { var e = $0.extra ?? [:]; e["tx_sat"] = v / 100; $0.extra = e } }), range: 0...200, typed: 0...500, unit: " %", standard: 100)
                    SliderRow(title: tr("Helligkeit", "Brightness"), value: Binding(
                        get: { (spec.extra?["tx_val"] ?? 1) * 100 }, set: { v in st.edit { var e = $0.extra ?? [:]; e["tx_val"] = v / 100; $0.extra = e } }), range: 20...250, typed: 0...1000, unit: " %", standard: 100)
                    SliderRow(title: tr("Kontrast", "Contrast"), value: Binding(
                        get: { (spec.extra?["tx_con"] ?? 1) * 100 }, set: { v in st.edit { var e = $0.extra ?? [:]; e["tx_con"] = v / 100; $0.extra = e } }), range: 50...150, typed: 0...200, unit: " %", standard: 100)
                    Button(tr("Farbe zurücksetzen", "Reset color")) { st.edit { var e = $0.extra ?? [:]; for k in ["tx_hue", "tx_sat", "tx_val", "tx_con"] { e[k] = nil }; $0.extra = e.isEmpty ? nil : e } }
                        .font(.caption).disabled(!(["tx_hue", "tx_sat", "tx_val", "tx_con"].contains { spec.extra?[$0] != nil }))
        }
    }
}

struct MaterialEditorView: View {
    @ObservedObject var st: AppState
    static let metalPresets: Set<String> = ["copper", "brass", "gold", "aluminium", "silver", "brushed", "brushed_alu", "steel", "chrome", "black_anodized", "iron", "galvanized", "blasted_steel", "blasted_alu"]

    func setExtra(_ key: String, _ value: Double?) {
        st.edit { var e = $0.extra ?? [:]; e[key] = value; $0.extra = e.isEmpty ? nil : e }
    }
    /// Regler von 0 bis 100 % für einen Zusatzwert
    func percent(_ title: String, _ key: String, _ spec: MatSpec, _ fallback: Double) -> some View {
        SliderRow(title: title, value: Binding(get: { (spec.extra?[key] ?? fallback) * 100 }, set: { setExtra(key, $0 / 100) }),
                  range: 0...100, unit: " %", standard: fallback * 100)
    }
    /// Welche Struktur gerade wirkt: Gummi und Sandgestrahlt bringen von Haus aus eine mit
    func structure(_ spec: MatSpec) -> String {
        if let b = spec.bump { return b }
        if spec.extra?["bump"] == 0 { return "" }
        if spec.preset == "rubber" { return "sand" }      // die Körnung von Gummi läuft unter „Sand“
        return spec.preset.hasPrefix("blasted") ? "sand" : ""
    }
    func defaultStrength(_ spec: MatSpec) -> Double {
        if spec.bump == "leather" { return 0.5 }
        return spec.preset.hasPrefix("blasted") ? 0.25 : (spec.preset == "rubber" ? 0.7 : 0.3) }
    /// Größe ab Werk, in Verdopplungen: die eingebaute Gummikörnung ist doppelt so groß
    func defaultSize(_ spec: MatSpec) -> Double { spec.preset == "rubber" && spec.bump == nil ? 1 : 0 }
    func glow(_ spec: MatSpec) -> Double {
        glowPercent(spec.preset == "emissive" ? (spec.extra?["glow"] ?? 4.0) : (spec.extra?["emit"] ?? 0))
    }
    func setGlow(_ spec: MatSpec, _ p: Double) {
        let v = glowStrength(p)
        if spec.preset == "emissive" { setExtra("glow", v) } else { setExtra("emit", v == 0 ? nil : v) }
    }
    /// Gleich große Knöpfe in zwei Zeilen
    func structureButtons(_ spec: MatSpec, _ kind: String) -> some View {
        let options = [("", tr("Keine", "None")), ("sand", "Sand"), ("orange", tr("Orangenhaut", "Orange peel")), ("cast", tr("Guss", "Cast")), ("hammer", tr("Hammerschlag", "Hammered")), ("leather", tr("Leder", "Leather"))]
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 4) {
            ForEach(options, id: \.0) { k, name in
                Button {
                    st.edit { m in
                        var e = m.extra ?? [:]
                        m.bump = k.isEmpty || (k == "sand" && m.preset == "rubber") ? nil : k
                        e["bump"] = k.isEmpty ? 0 : defaultStrength(m)
                        if k.isEmpty { e["relief"] = nil }
                        m.extra = e }
                } label: {
                    Text(name).font(.callout).lineLimit(1).frame(maxWidth: .infinity).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(kind == k ? Color.accentColor : Color.primary.opacity(0.08)))
                        .foregroundStyle(kind == k ? Color.white : Color.primary)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let spec = st.selectedSpec {
                if spec.preset == "tex", let t = spec.tex {
                    ScrollView { TexControls(st: st, spec: spec, t: t).padding(.trailing, 6) }.frame(height: 430)
                } else {
                let pr = preset(spec.preset)
                HStack {
                    Text(tr("Farbe", "Color")).font(.callout)
                    HexWell(hex: spec.color ?? pr.defaultColor) { h in st.edit { $0.color = h; $0.colorBase = nil; $0.colorShift = nil; $0.colorSat = nil } }
                }
                BrightnessRow(st: st, spec: spec)
                SaturationRow(st: st, spec: spec)
                SliderRow(title: tr("Oberfläche", "Surface"), value: Binding(get: { spec.roughness ?? pr.defaultRough }, set: { v in st.edit { $0.roughness = v } }),
                          range: 0.0...1.0, display: { $0 < 0.15 ? tr("spiegelnd", "mirror") : ($0 < 0.4 ? tr("glänzend", "glossy") : ($0 < 0.7 ? tr("seidenmatt", "satin") : tr("matt", "matte"))) }, typeScale: 100, standard: pr.defaultRough)
                percent(tr("Metallisch", "Metallic"), "metallic", spec, Self.metalPresets.contains(spec.preset) ? 1 : 0)
                percent(tr("Durchsichtigkeit", "Transparency"), "trans", spec, spec.preset == "glass" ? 1 : (spec.preset == "translucent" ? 0.9 : 0))
                percent(tr("Klarlack", "Clear coat"), "coat", spec, paintGloss.contains(spec.preset) ? 1 : 0)
                SliderRow(title: tr("Leuchtkraft", "Glow"), value: Binding(get: { glow(spec) }, set: { setGlow(spec, $0) }),
                          range: 0...100, typed: 0...250, unit: " %", standard: spec.preset == "emissive" ? 50 : 0, snapZero: false)
                Text(tr("Struktur", "Structure")).font(.callout)
                let kind = structure(spec)
                structureButtons(spec, kind)
                if !kind.isEmpty {
                    SliderRow(title: tr("Tiefe der Struktur", "Structure depth"), value: Binding(get: { (spec.extra?["bump"] ?? defaultStrength(spec)) * 100 }, set: { setExtra("bump", $0 / 100) }),
                              range: 0...100, typed: 0...500, unit: " %", standard: defaultStrength(spec) * 100)
                }
                if !kind.isEmpty || spec.preset == "galvanized" || spec.preset == "iron" {
                    // Verdoppeln je Schritt: von 1/16 bis 16-fach, passend vom Fingerhut bis zum Garagentor
                    SliderRow(title: tr("Größe der Struktur", "Structure size"), value: Binding(
                        get: { log2(spec.extra?["struct_scale"] ?? pow(2, defaultSize(spec))) }, set: { setExtra("struct_scale", abs($0 - defaultSize(spec)) < 0.05 ? nil : pow(2, $0)) }),
                        range: -4...4, typed: -6...5, display: { String(format: "%.2f×", pow(2, $0)) }, log2Scale: true, standard: defaultSize(spec))
                }
                if !kind.isEmpty {
                    SliderRow(title: tr("Echtes Relief", "Real relief"), value: Binding(
                        get: { spec.extra?["relief"] ?? 0 },
                        set: { v in st.edit { m in
                            var e = m.extra ?? [:]
                            // Gummi und Sandgestrahlt: die eingebaute Körnung wird dafür zu „Sand“
                            if v > 0, m.bump == nil { if m.preset == "rubber" { e["struct_scale"] = e["struct_scale"] ?? 2 }; e["bump"] = e["bump"] ?? defaultStrength(m); m.bump = "sand" }
                            e["relief"] = v > 0 ? v : nil; m.extra = e } }),
                        range: 0...2, typed: 0...5, format: "%.2f", unit: " mm", standard: 0, curve: 1.5)
                    Text(tr("Verformt die Oberfläche(n). Längere Renderzeit.", "Deforms the surface(s). Longer render time.")).font(.caption2).foregroundStyle(.secondary)
                }
                }
                Divider()
                Text(tr("Als Material speichern (optional)", "Save as material (optional)")).font(.subheadline).foregroundStyle(.secondary)
                TextField("Name", text: $st.matEditName).textFieldStyle(.roundedBorder)
                HStack(spacing: 6) {
                    Picker(tr("Gruppe", "Group"), selection: $st.matEditGroup) {
                        Text(tr("Ohne Gruppe", "No group")).tag("")
                        ForEach(st.allMatGroups, id: \.self) { Text($0).tag($0) }
                    }
                    Button { st.groupText = ""; st.groupForMat = nil; st.groupDialog = "" } label: { Image(systemName: "plus") }.help(tr("Neue Gruppe", "New group"))
                    Button { st.groupText = st.matEditGroup; st.groupDialog = st.matEditGroup } label: { Image(systemName: "pencil") }
                        .help(tr("Gruppe umbenennen", "Rename group")).disabled(st.matEditGroup.isEmpty)
                    Button { st.groupToDelete = st.matEditGroup } label: { Image(systemName: "trash") }
                        .help(tr("Gruppe löschen", "Delete group")).disabled(st.matEditGroup.isEmpty)
                }
                .alert(st.groupDialog == "" ? tr("Neue Gruppe", "New group") : tr("Gruppe umbenennen", "Rename group"), isPresented: Binding(get: { st.groupDialog != nil }, set: { if !$0 { st.groupDialog = nil } })) {
                    TextField("Name", text: $st.groupText)
                    Button(tr("Speichern", "Save")) { st.confirmGroup() }
                    Button(tr("Abbrechen", "Cancel"), role: .cancel) { st.groupDialog = nil }
                }
                .background(Color.clear.alert(tr("Gruppe „\(st.groupToDelete ?? "")“ löschen?", "Delete group “\(st.groupToDelete ?? "")”?"), isPresented: Binding(get: { st.groupToDelete != nil }, set: { if !$0 { st.groupToDelete = nil } })) {
                    Button(tr("Löschen", "Delete"), role: .destructive) { if let g = st.groupToDelete { st.deleteGroup(g) }; st.groupToDelete = nil }
                    Button(tr("Abbrechen", "Cancel"), role: .cancel) { st.groupToDelete = nil }
                } message: { Text(tr("Die Materialien bleiben erhalten.", "The materials are kept.")) })
                HStack {
                    Button(tr("Preset überschreiben", "Overwrite preset")) { st.saveMatEditor() }.disabled(st.matEditID == nil && st.matEditQuick == nil)
                        .help(st.matEditQuick != nil ? tr("Ändert die Kugel in der Schnellwahl.", "Changes the ball in the quick selection.") : tr("Ersetzt das gespeicherte Material.", "Replaces the saved material."))
                    Spacer()
                    Button(tr("Neu speichern", "Save as new")) { st.saveMatEditorAsNew() }.disabled(st.matEditName.trimmingCharacters(in: .whitespaces).isEmpty)
                        .help(tr("Legt ein zusätzliches Material an.", "Creates an additional material."))
                }
                Divider()
                HStack {
                    Button(tr("Abbrechen", "Cancel")) { st.cancelMatEditor() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(tr("Anwenden", "Apply")) { st.applyMatEditor() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                        .help(tr("Nur am Modell, Presets bleiben unverändert.", "Only on the model, presets stay unchanged."))
                }
            } else {
                Text(tr("Links ein Objekt wählen.", "Select an object on the left.")).foregroundStyle(.secondary)
                Button(tr("Schließen", "Close")) { st.cancelMatEditor() }
            }
        }
        .padding(14).frame(width: 340)
    }
}

extension AppState {
    /// id: eigenes Material, das mit „Speichern“ überschrieben wird; nil bei der Schnellwahl
    func openMatEditor(_ id: UUID?) {
        guard let spec = selectedSpec else { return }
        matEditID = id
        matEditQuick = id == nil && spec.std == nil && spec.preset != "tex" ? spec.preset : nil
        matEditName = matPresets.first { $0.id == id }?.name ?? specName(spec)
        matEditBackup = specs
        matEditGroup = matPresets.first { $0.id == id }?.cat ?? ""
        MatEditorWindow.shared.open(self)
    }
    /// Bearbeitet das zugewiesene Material; stammt es aus „Eigene Materialien“, überschreibt „Speichern“ den Eintrag dort
    func editCurrentMaterial() {
        guard let s = selectedSpec else { return }
        let own = matPresets.first { $0.spec == s } ?? (s.std == nil ? nil : matPresets.first { $0.spec.std == s.std })
        openMatEditor(own?.id)
    }
    func cancelMatEditor() {
        specs = matEditBackup
        MatEditorWindow.shared.close()
    }
    /// Änderungen bleiben am Modell, kein Preset wird angefasst
    func applyMatEditor() {
        MatEditorWindow.shared.close()
        setStatus(tr("Nur am Modell geändert.", "Changed on the model only."))
    }
    func saveMatEditor() {
        if let q = matEditQuick, let spec = selectedSpec {
            quickMats[q] = spec
            MatEditorWindow.shared.close()
            setStatus(tr("Schnellwahl „\(preset(q).name)“ geändert.", "Quick selection “\(preset(q).name)” changed."))
            return
        }
        guard let spec = selectedSpec, let i = matPresets.firstIndex(where: { $0.id == matEditID }) else { return }
        let n = matEditName.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty { matPresets[i].name = n }
        matPresets[i].spec = spec
        matPresets[i].cat = matEditGroup.isEmpty ? nil : matEditGroup
        MatEditorWindow.shared.close()
        setStatus(tr("Material gespeichert.", "Material saved."))
    }
    func saveMatEditorAsNew() {
        guard var spec = selectedSpec else { return }
        spec.std = nil
        edit { $0.std = nil }
        matPresets.append(MatPreset(name: matEditName.trimmingCharacters(in: .whitespaces), spec: spec, cat: matEditGroup.isEmpty ? nil : matEditGroup))
        MatEditorWindow.shared.close()
        setStatus(tr("Unter „Eigene Materialien“ gespeichert.", "Saved under “My materials”."))
    }
}

/// Selbst angelegte Gruppen der eigenen Materialien (auch leere), neben der Preset-Datei
enum MatGroups {
    static var url: URL { PresetFile.url.deletingLastPathComponent().appendingPathComponent("gruppen.json") }
    static func read(_ u: URL) -> [String]? { (try? Data(contentsOf: u)).flatMap { try? JSONDecoder().decode([String].self, from: $0) } }
    /// Beim ersten Mal: die Gruppen der vorhandenen Materialien plus früher selbst angelegte. Danach gehören alle dem Benutzer.
    static func load() -> [String] {
        if let g = read(url) { return g }
        let used = Set(PresetFile.load().mats.compactMap { $0.cat })
        var g = stdCategories.filter { used.contains($0) }
        for n in read(url.deletingLastPathComponent().appendingPathComponent("materialgruppen.json")) ?? [] where !g.contains(n) { g.append(n) }
        save(g)
        return g
    }
    static func save(_ g: [String]) { if let d = try? JSONEncoder().encode(g) { try? d.write(to: url, options: .atomic) } }
}

extension AppState {
    /// Alle Gruppen, in die man ein Material legen kann
    var allMatGroups: [String] { matGroups }
    func moveMat(_ id: UUID, to group: String?) {
        if let i = matPresets.firstIndex(where: { $0.id == id }) { matPresets[i].cat = group }
    }
    /// Legt eine Gruppe an oder benennt sie um (groupDialog: "" = neu, sonst alter Name)
    func confirmGroup() {
        let n = groupText.trimmingCharacters(in: .whitespaces)
        defer { groupDialog = nil; groupForMat = nil; groupText = "" }
        guard let old = groupDialog, !n.isEmpty, n != tr("Alle", "All") else { return }
        if old.isEmpty {
            if !allMatGroups.contains(n) { matGroups.append(n) }
            if let id = groupForMat { moveMat(id, to: n) }
            libCat = n
            matEditGroup = n
        } else if !allMatGroups.contains(n), let i = matGroups.firstIndex(of: old) {
            matGroups[i] = n
            for k in matPresets.indices where matPresets[k].cat == old { matPresets[k].cat = n }
            libCat = n
            if matEditGroup == old { matEditGroup = n }
        }
    }
    /// Die Materialien bleiben erhalten und stehen dann unter „Ohne Gruppe“
    func deleteGroup(_ name: String) {
        for k in matPresets.indices where matPresets[k].cat == name { matPresets[k].cat = nil }
        matGroups.removeAll { $0 == name }
        if matEditGroup == name { matEditGroup = "" }
    }
}

/// Vom Benutzer geänderte Kugeln der Schnellwahl (Kennung der Kugel -> Material), neben der Preset-Datei
enum QuickMats {
    static var url: URL { PresetFile.url.deletingLastPathComponent().appendingPathComponent("schnellwahl.json") }
    static func load() -> [String: MatSpec] { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: MatSpec].self, from: $0) } ?? [:] }
    static func save(_ m: [String: MatSpec]) { if let d = try? JSONEncoder().encode(m) { try? d.write(to: url, options: .atomic) } }
}

struct HDRILibrarySheet: View {
    @ObservedObject var st: AppState
    @ObservedObject var lib: Library
    @Environment(\.dismiss) var dismiss
    struct Item: Identifiable { let id: String; let name: String; let path: String; let thumb: String?; let cats: [String]; var original = "" }
    var all: [Item] {
        var out: [Item] = lib.hdris.map { Item(id: $0.file, name: $0.name, path: $0.file, thumb: $0.thumb, cats: $0.cats, original: $0.original) }
        for f in st.hdris {
            let path = st.hdriFolder + "/" + f
            let n = ((f as NSString).deletingPathExtension).replacingOccurrences(of: "_", with: " ")
            out.append(Item(id: path, name: n, path: path, thumb: st.cacheDir + "/" + (f as NSString).deletingPathExtension + ".png", cats: ["eigene"]))
        }
        return out
    }
    func isActive(_ i: Item) -> Bool {
        if st.hdriPickForReflection { return i.path == (st.p.studio ?? StudioLight()).reflFile }
        return i.path == st.p.hdriFile
    }
    func has(_ i: Item, _ c: String) -> Bool {
        if c == tr("Alle", "All") { return true }
        if c == tr("Favoriten", "Favorites") { return st.favHDRIs.contains(i.id) }
        if c == tr("Eigene", "Own") { return i.cats.contains("eigene") }
        return !i.cats.contains("eigene") && hdriGroup(id: (i.path as NSString).lastPathComponent, cats: i.cats) == c
    }
    var body: some View {
        // Beim Suchen zählen alle Gruppen, ohne Suchbegriff nur die gewählte
        let found = all.filter { (st.hdriQuery.isEmpty ? has($0, st.hdriCat) : $0.name.localizedCaseInsensitiveContains(st.hdriQuery) || $0.original.localizedCaseInsensitiveContains(st.hdriQuery) || hdriKey($0.path).replacingOccurrences(of: "_", with: " ").localizedCaseInsensitiveContains(st.hdriQuery)) }
        let items = st.hdriQuery.isEmpty && st.hdriCat == tr("Himmel", "Skies") ? found.sorted { skyRank($0.path) < skyRank($1.path) } : found
        HStack(spacing: 0) {
            List {
                ForEach([tr("Favoriten", "Favorites"), tr("Alle", "All")] + hdriCategories + [tr("Eigene", "Own")], id: \.self) { c in
                    Button { st.hdriCat = c } label: { HStack { Text(c); Spacer(); Text("\(all.filter { has($0, c) }.count)").foregroundStyle(.secondary) }.contentShape(Rectangle()) }
                        .buttonStyle(.plain).fontWeight(st.hdriCat == c ? .bold : .regular)
                }
            }.frame(width: 220)
            Divider()
            VStack(spacing: 8) {
                HStack {
                    TextField(tr("Suchen", "Search"), text: $st.hdriQuery).textFieldStyle(.roundedBorder).modifier(ClearSearch(text: $st.hdriQuery))
                    Button(tr("Neu laden", "Reload")) { lib.reload() }
                    Button(tr("Schließen", "Close")) { dismiss() }
                }
                if st.hdriCat != tr("Eigene", "Own") {
                    HStack(spacing: 4) {
                        Text(tr("Beleuchtungen von", "Lighting by"))
                        Link("Poly Haven", destination: URL(string: "https://polyhaven.com/hdris")!)
                        Text(tr("· frei nutzbar (CC0)", "· free to use (CC0)"))
                    }.font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    HDRILoadBar(st: st, lib: lib)
                }
                ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 12) {
                        ForEach(items) { i in
                            Button {
                                if st.hdriPickForReflection { var s = st.p.studio ?? StudioLight(); s.reflFile = i.path; st.p.studio = s; st.hdriPickForReflection = false }
                                else { st.selectHDRI(i.path) }
                                dismiss()
                            } label: {
                                VStack(spacing: 3) {
                                    ThumbView(path: i.thumb).frame(width: 144, height: 72).clipShape(RoundedRectangle(cornerRadius: 6))
                                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: isActive(i) ? 4 : 0))
                                        .overlay(alignment: .topLeading) {
                                            if isActive(i) { Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, Color.accentColor).font(.system(size: 18)).padding(4) }
                                        }
                                        .overlay(alignment: .topTrailing) { StarButton(on: st.favHDRIs.contains(i.id)) { st.toggleFav(hdri: i.id) }.padding(3) }
                                    Text(i.name).font(.caption).fontWeight(isActive(i) ? .bold : .regular).lineLimit(1).frame(width: 144)
                                }
                            }.buttonStyle(.plain).id(i.id).help(i.original.isEmpty ? i.name : "Poly Haven: " + i.original)
                        }
                    }.padding(4)
                }
                .onAppear {
                    if st.hdriCat.isEmpty && !all.contains(where: { isActive($0) }) { st.hdriCat = st.hdriPickForReflection ? tr("Fotostudios", "Photo studios") : tr("Alle", "All") }
                    if let cur = all.first(where: { isActive($0) }) {
                        if st.hdriCat != tr("Favoriten", "Favorites") && (st.hdriCat.isEmpty || !has(cur, st.hdriCat)) { st.hdriCat = hdriCategories.first { has(cur, $0) } ?? tr("Alle", "All") }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { proxy.scrollTo(cur.id, anchor: .center) }
                    }
                }
                }
                if items.isEmpty && st.hdriCat == tr("Favoriten", "Favorites") { Text(tr("Noch keine Favoriten.", "No favorites yet.")).foregroundStyle(.secondary) }
                Text(st.hdriQuery.isEmpty ? tr("\(items.count) Beleuchtungen.", "\(items.count) lightings.") : tr("\(items.count) Treffer in allen Gruppen.", "\(items.count) matches in all groups.")).font(.caption).foregroundStyle(.secondary)
            }.padding(10)
        }
        .frame(width: 960, height: 680)
        .onAppear { lib.reload() }
    }
}


// MARK: - Ergebnisfenster mit "Speichern unter"

final class ResultModel: ObservableObject {
    let transparentPath: String
    let whitePath: String?
    let baseName: String
    let outDir: String
    @Published var useWhite = false
    @Published var zoom: CGFloat = 0          // 0 = einpassen
    var fitScale: CGFloat = 1                 // Maßstab bei „Einpassen“, Ausgangspunkt für ⌘+ und ⌘−
    @Published var format = "png"             // png | jpg | tif
    @Published var quality = 10.0             // wie Photoshop, 0 bis 12
    @Published var jpgBG = Color.white
    @Published var message = ""
    var saved = false                         // wurde das Bild über "Speichern unter" geschrieben?
    init(transparent: String, white: String?, name: String, outDir: String) {
        transparentPath = transparent; whitePath = white; baseName = name; self.outDir = outDir
    }
    var currentPath: String { useWhite ? (whitePath ?? transparentPath) : transparentPath }
    private var cache: [String: NSImage] = [:]
    /// Nur einmal von der Platte lesen, sonst blitzt es beim Neuzeichnen
    var image: NSImage? {
        if let i = cache[currentPath] { return i }
        let i = NSImage(contentsOfFile: currentPath); cache[currentPath] = i; return i
    }
    var hasTransparency: Bool { whitePath != nil }

    func save() {
        let panel = NSSavePanel()
        let ext = format
        panel.allowedContentTypes = [UTType(filenameExtension: ext == "jpg" ? "jpg" : ext)].compactMap { $0 }
        panel.nameFieldStringValue = baseName + "." + ext
        // Startordner: der Ordner vom letzten Speichern, sonst Bilder/Render Butler
        var start = UserDefaults.standard.string(forKey: "lastSaveDir") ?? ""
        if start.isEmpty || !FileManager.default.fileExists(atPath: start) { start = NSHomeDirectory() + "/Pictures" }
        panel.directoryURL = URL(fileURLWithPath: start)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dst = panel.url else { return }
        UserDefaults.standard.set(dst.deletingLastPathComponent().path, forKey: "lastSaveDir")
        export(to: dst)
    }

    func export(to dst: URL) {
        do {
            switch format {
            case "png":
                try Data(contentsOf: URL(fileURLWithPath: currentPath), options: .mappedIfSafe).write(to: dst, options: .atomic)
            case "tif":
                let data = try Data(contentsOf: URL(fileURLWithPath: currentPath))
                guard let rep = NSBitmapImageRep(data: data),
                      let out = rep.tiffRepresentation(using: .lzw, factor: 0) else { throw CocoaError(.fileWriteUnknown) }
                try out.write(to: dst, options: .atomic)
            default:
                guard let img = NSImage(contentsOfFile: currentPath), let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
                      let ctx = CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CocoaError(.fileWriteUnknown) }
                let c = (NSColor(jpgBG).usingColorSpace(.sRGB) ?? .white)
                ctx.setFillColor(CGColor(srgbRed: c.redComponent, green: c.greenComponent, blue: c.blueComponent, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
                guard let flat = ctx.makeImage(),
                      let out = NSBitmapImageRep(cgImage: flat).representation(using: .jpeg, properties: [.compressionFactor: max(0.0, min(1.0, quality / 12.0))]) else { throw CocoaError(.fileWriteUnknown) }
                try out.write(to: dst, options: .atomic)
            }
            message = tr("Gespeichert: ", "Saved: ") + dst.lastPathComponent
            saved = true
        } catch { message = tr("Speichern fehlgeschlagen: \(error.localizedDescription)", "Saving failed: \(error.localizedDescription)") }
    }
}

/// Bildfläche des Ergebnisfensters auf Basis der Zoom-Ansicht von macOS: Vergrößern und Ausschnitt
/// ändern sich in einem Schritt, deshalb springt beim Zoomen nichts
struct ZoomImage: NSViewRepresentable {
    let image: NSImage?
    let checker: Bool
    let zoom: CGFloat                       // 0 = einpassen
    let onFit: (CGFloat) -> Void
    let onPinch: (CGFloat) -> Void

    /// Hält ein Bild, das kleiner als das Fenster ist, in der Mitte
    final class Center: NSClipView {
        override func constrainBoundsRect(_ r: NSRect) -> NSRect {
            var o = super.constrainBoundsRect(r)
            guard let d = documentView else { return o }
            if d.frame.width < o.width { o.origin.x = (d.frame.width - o.width) / 2 }
            if d.frame.height < o.height { o.origin.y = (d.frame.height - o.height) / 2 }
            return o
        }
    }
    /// Das Bild selbst; Maustaste halten und ziehen verschiebt den Ausschnitt
    final class Canvas: NSView {
        var image: NSImage?
        var checker = true
        private var last = NSPoint.zero
        override func draw(_ dirty: NSRect) {
            let area = dirty.intersection(bounds)      // macOS meldet auch Flächen neben dem Bild
            if checker && !area.isEmpty {
                let mag = max(enclosingScrollView?.magnification ?? 1, 0.01)
                let q = 10 / mag            // Karos bleiben auf dem Bildschirm gleich groß
                // Ohne Kantenglättung: sonst bleiben beim stückweisen Neuzeichnen (Verschieben) Haarlinien stehen
                NSGraphicsContext.saveGraphicsState()
                defer { NSGraphicsContext.restoreGraphicsState() }
                NSGraphicsContext.current?.shouldAntialias = false
                NSColor(white: 0.92, alpha: 1).setFill(); area.fill()
                NSColor(white: 0.78, alpha: 1).setFill()
                var row = Int(area.minY / q)
                while CGFloat(row) * q < area.maxY {
                    var col = Int(area.minX / q)
                    while CGFloat(col) * q < area.maxX {
                        if (row + col) % 2 != 0 { NSRect(x: CGFloat(col) * q, y: CGFloat(row) * q, width: q, height: q).intersection(area).fill() }
                        col += 1
                    }
                    row += 1
                }
            }
            image?.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
        }
        override func resetCursorRects() { addCursorRect(visibleRect, cursor: .openHand) }
        override func mouseDown(with e: NSEvent) { last = e.locationInWindow; NSCursor.closedHand.push() }
        override func mouseUp(with e: NSEvent) { NSCursor.pop() }
        override func mouseDragged(with e: NSEvent) {
            guard let sv = enclosingScrollView else { return }
            let clip = sv.contentView, mag = max(sv.magnification, 0.01), p = e.locationInWindow
            var r = clip.bounds
            r.origin.x -= (p.x - last.x) / mag
            r.origin.y -= (p.y - last.y) / mag
            last = p
            clip.scroll(to: clip.constrainBoundsRect(r).origin)
            sv.reflectScrolledClipView(clip)
        }
    }
    final class Scroll: NSScrollView {
        var wanted: CGFloat = 0             // 0 = einpassen
        var onFit: (CGFloat) -> Void = { _ in }
        var onPinch: (CGFloat) -> Void = { _ in }
        var fit: CGFloat {
            guard let d = documentView, d.frame.width > 0, d.frame.height > 0, frame.width > 0 else { return 1 }
            return min(frame.width / d.frame.width, frame.height / d.frame.height)
        }
        func apply() {
            guard frame.width > 0, let d = documentView else { return }
            onFit(fit)
            let z = wanted == 0 ? fit : wanted
            guard abs(magnification - z) > 0.0001 else { return }
            let v = contentView.bounds
            setMagnification(z, centeredAt: wanted == 0 ? NSPoint(x: d.frame.midX, y: d.frame.midY) : NSPoint(x: v.midX, y: v.midY))
            d.needsDisplay = true
        }
        override func layout() { super.layout(); apply() }
        @objc func pinched() {
            wanted = magnification
            documentView?.needsDisplay = true
            onPinch(magnification)
        }
    }
    func makeNSView(context: Context) -> Scroll {
        let sv = Scroll()
        sv.contentView = Center()
        sv.documentView = Canvas()
        sv.hasVerticalScroller = true; sv.hasHorizontalScroller = true; sv.autohidesScrollers = true
        sv.scrollerStyle = .overlay         // Rollbalken liegen über dem Bild und ändern seine Größe nicht
        sv.drawsBackground = true; sv.backgroundColor = NSColor(white: 0.11, alpha: 1)
        sv.allowsMagnification = true; sv.minMagnification = 0.01; sv.maxMagnification = 8
        NotificationCenter.default.addObserver(sv, selector: #selector(Scroll.pinched), name: NSScrollView.didEndLiveMagnifyNotification, object: sv)
        return sv
    }
    func updateNSView(_ sv: Scroll, context: Context) {
        guard let c = sv.documentView as? Canvas else { return }
        let size = image?.size ?? .zero
        if c.image !== image || c.checker != checker || c.frame.size != size {
            c.image = image; c.checker = checker
            c.setFrameSize(size)
            c.needsDisplay = true
        }
        sv.wanted = zoom; sv.onFit = onFit; sv.onPinch = onPinch
        sv.apply()
    }
}

struct ResultView: View {
    @ObservedObject var m: ResultModel
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if m.hasTransparency {
                    Picker(tr("Fassung", "Format"), selection: $m.useWhite) {
                        Text("Transparent").tag(false)
                        Text(tr("Weißer Hintergrund", "White background")).tag(true)
                    }.pickerStyle(.segmented).frame(width: 280)
                }
                Button(tr("Einpassen", "Fit")) { m.zoom = 0 }.help(tr("⌘0 · Zoomen: ⌘+ und ⌘−", "⌘0 · Zoom: ⌘+ and ⌘−"))
                Button("100 %") { m.zoom = 1 }.help("⌘1")
                Spacer()
                Picker("", selection: $m.format) {
                    Text("PNG").tag("png"); Text("JPG").tag("jpg"); Text("TIF").tag("tif")
                }.pickerStyle(.segmented).labelsHidden().frame(width: 170)
                if m.format == "jpg" {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(tr("Qualität \(Int(m.quality)) von 12", "Quality \(Int(m.quality)) of 12")).font(.caption2)
                        Slider(value: $m.quality, in: 0...12, step: 1).frame(width: 110).onDoubleClickReset { m.quality = 10 }
                    }
                    HexWell(hex: colorToHex(m.jpgBG)) { m.jpgBG = hexToColor($0) }.help(tr("JPG hat keine Transparenz. Hier die Hintergrundfarbe wählen.", "JPG has no transparency. Choose the background color here."))
                }
                Button(tr("Speichern unter …", "Save as …")) { m.save() }.buttonStyle(.borderedProminent)
            }.padding(10)
            Divider()
            ZoomImage(image: m.image, checker: !m.useWhite, zoom: m.zoom,
                      onFit: { m.fitScale = $0 }, onPinch: { m.zoom = $0 })
            Divider()
            HStack {
                Text(m.message.isEmpty ? m.currentPath : m.message).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(tr("Im Finder zeigen", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: m.currentPath)]) }.font(.caption)
            }.padding(8)
        }
        .frame(minWidth: 760, minHeight: 320)
    }
}

/// Ergebnisfenster mit den Zoom-Tasten wie in Photoshop: ⌘+ ⌘− ⌘0 (einpassen) ⌘1 (100 %)
final class ResultNSWindow: NSWindow {
    var model: ResultModel?
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        if let m = model, e.modifierFlags.contains(.command), !e.modifierFlags.contains(.control), !e.modifierFlags.contains(.option) {
            let now = m.zoom == 0 ? m.fitScale : m.zoom
            switch e.charactersIgnoringModifiers ?? "" {
            case "+", "=": zoom(to: step(now, 1.25)); return true
            case "-", "_": zoom(to: step(now, 0.8)); return true
            case "0": m.zoom = 0; return true
            case "1": zoom(to: 1); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: e)
    }
    /// Bei 100 % wird immer angehalten, auch wenn die Stufe darüber hinausginge
    private func step(_ now: CGFloat, _ f: CGFloat) -> CGFloat {
        let next = min(max(now * f, 0.05), 8)
        return (now - 1) * (next - 1) < 0 && abs(now - 1) > 0.001 ? 1 : next
    }
    /// Die Bildmitte im Fenster bleibt beim Zoomen stehen (erledigt die Zoom-Ansicht)
    private func zoom(to z: CGFloat) { model?.zoom = z }
}

/// Fragt beim Schließen eines Ergebnisfensters nach, wenn das Bild noch nicht gespeichert wurde
final class ResultDelegate: NSObject, NSWindowDelegate {
    let m: ResultModel
    init(_ m: ResultModel) { self.m = m }
    func windowShouldClose(_ sender: NSWindow) -> Bool { MainActor.assumeIsolated { ResultWindow.confirm(m) } }
    func windowWillClose(_ notification: Notification) {
        // Zwischendatei samt Ordner aufräumen
        let dir = (m.transparentPath as NSString).deletingLastPathComponent
        if dir.contains("/final/") { try? FileManager.default.removeItem(atPath: dir) }
        ResultWindow.models.removeAll { $0 === m }
    }
}

enum ResultWindow {
    static var windows: [NSWindow] = []
    static var delegates: [ResultDelegate] = []
    static var models: [ResultModel] = []
    /// true = weitermachen (gespeichert oder bewusst verworfen), false = abbrechen
    @MainActor static func confirm(_ m: ResultModel) -> Bool {
        if m.saved { return true }
        let a = NSAlert()
        a.messageText = tr("Das Bild „\(m.baseName)“ ist noch nicht gespeichert", "The image “\(m.baseName)” has not been saved yet")
        a.addButton(withTitle: tr("Speichern", "Save"))
        a.addButton(withTitle: tr("Nicht speichern", "Don’t save"))
        a.addButton(withTitle: tr("Abbrechen", "Cancel"))
        switch a.runModal() {
        case .alertFirstButtonReturn: m.save(); return m.saved
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }
    @MainActor static func confirmAll() -> Bool {
        for m in models where !m.saved { if !confirm(m) { return false } }
        return true
    }
    static func show(_ m: ResultModel) {
        // Fenster an das Bild anpassen: Bildgröße, höchstens 100 %, höchstens so groß wie der Bildschirm
        var pw = 980.0, ph = 720.0
        if let rep = NSImageRep(contentsOfFile: m.currentPath), rep.pixelsWide > 0 {
            let vis = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
            let chrome = 88.0
            let iw = Double(rep.pixelsWide), ih = Double(rep.pixelsHigh)
            let k = min(1.0, (Double(vis.width) * 0.95) / iw, (Double(vis.height) * 0.95 - chrome) / ih)
            pw = max(iw * k, 760); ph = max(ih * k + chrome, 320)
        }
        let w = ResultNSWindow(contentRect: NSRect(x: 0, y: 0, width: pw, height: ph), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                               backing: .buffered, defer: false)
        w.model = m
        w.title = tr("Ergebnis: ", "Result: ") + m.baseName
        w.contentView = NSHostingView(rootView: ResultView(m: m))
        w.isReleasedWhenClosed = false
        let d = ResultDelegate(m)
        delegates.append(d); models.append(m)
        w.delegate = d
        w.center()
        windows.append(w)
        // Auch nach langem Rendern nach vorn holen, wenn du inzwischen in einer anderen App warst
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        w.orderFrontRegardless()
    }
}


/// Richtet eine Beleuchtung so aus, dass ihre hellste Seite schräg von vorne links auf das Modell fällt
enum LightAlign {
    private static var cache: [String: Double] = [:]

    /// Wert für hdriRot (0 bis 360), bei dem das Hauptlicht von vorne links kommt. 180, wenn die Datei nicht lesbar ist.
    static func rot(_ path: String) -> Double {
        if let r = cache[path] { return r }
        let r = measure(path).map { ($0 + 180 + 85).truncatingRemainder(dividingBy: 360) } ?? 180   // 85 = Kamera bei -50 Grad, Licht 35 Grad links davon
        cache[path] = r
        return r
    }

    /// Weltrichtung in Grad (bei hdriRot 180), auf deren senkrechte Fläche am meisten Licht fällt
    private static func measure(_ path: String) -> Double? {
        let W = 128, H = 64
        let opts = [kCGImageSourceShouldAllowFloat: true] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, opts),
              let img = CGImageSourceCreateImageAtIndex(src, 0, opts),
              let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 32, bytesPerRow: W * 16, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
        guard let data = ctx.data else { return nil }
        let px = data.bindMemory(to: Float.self, capacity: W * H * 4)
        var column = [Double](repeating: 0, count: W)       // Licht je Himmelsrichtung, auf die Waagerechte bezogen
        for y in 0..<H {
            let el = Double.pi / 2 - (Double(y) + 0.5) / Double(H) * Double.pi
            let k = cos(el) * cos(el)
            for x in 0..<W {
                let i = (y * W + x) * 4
                let l = 0.2126 * Double(px[i]) + 0.7152 * Double(px[i + 1]) + 0.0722 * Double(px[i + 2])
                if l.isFinite && l > 0 { column[x] += l * k }
            }
        }
        var best = 0.0, bestAngle = 0.0
        for deg in stride(from: 0.0, to: 360.0, by: 5.0) {
            var sum = 0.0
            for x in 0..<W {
                let phi = -2 * Double.pi * (Double(x) + 0.5) / Double(W)
                sum += column[x] * max(cos(phi - deg * .pi / 180), 0)
            }
            if sum > best { best = sum; bestAngle = deg }
        }
        return best > 0 ? bestAngle : nil
    }
}

// MARK: - Online-Materialsuche (Poly Haven und ambientCG, beide CC0)

struct OnlineMat: Identifiable, Equatable {
    let id: String
    let source: String
    let sid: String
    let name: String
    let category: String
    let thumb: String?
    let sizeM: Double
    var sourceName: String { source == "polyhaven" ? "Poly Haven" : "ambientCG" }
}

final class OnlineCatalog: ObservableObject {
    @Published var entries: [OnlineMat] = []
    @Published var loading = false
    @Published var error: String?
    @Published var busy: Set<String> = []
    @Published var tick = 0
    /// Ablageort der heruntergeladenen Materialien: gemeinsamer Ordner, sonst der eigene
    static var root: String {
        let shared = Library.root
        if FileManager.default.isWritableFile(atPath: shared) { return shared }
        let own = NSHomeDirectory() + "/Library/Application Support/Render Butler/Bibliothek"
        try? FileManager.default.createDirectory(atPath: own, withIntermediateDirectories: true)
        return own
    }
    var catalogFile: String { Self.root + "/online_catalog.json" }

    func cachedMaps(_ m: OnlineMat) -> [String: String]? {
        let dir = Self.root + "/materials/" + m.source + "/" + m.sid
        var maps: [String: String] = [:]
        for k in ["color", "normal", "rough", "metal", "ao", "disp"] {
            for e in ["jpg", "png"] where FileManager.default.fileExists(atPath: dir + "/" + k + "." + e) { maps[k] = dir + "/" + k + "." + e }
        }
        return maps["color"] != nil ? maps : nil
    }

    /// Ordner eines geladenen Materials
    static func folder(_ source: String, _ sid: String) -> String { root + "/materials/" + source + "/" + sid }

    /// Alles, was schon heruntergeladen ist, nach Namen sortiert (auch was der Katalog nicht mehr führt)
    var downloaded: [OnlineMat] {
        var known: [String: OnlineMat] = [:]
        for m in entries { known[m.source + "/" + m.sid] = m }
        var out: [OnlineMat] = []
        for source in ["polyhaven", "ambientcg"] {
            for sid in (try? FileManager.default.contentsOfDirectory(atPath: Self.root + "/materials/" + source)) ?? [] where !sid.hasPrefix(".") {
                let m = known[source + "/" + sid] ?? OnlineMat(id: source + ":" + sid, source: source, sid: sid, name: sid, category: tr("Sonstiges", "Other"), thumb: nil, sizeM: 1)
                if cachedMaps(m) != nil { out.append(m) }
            }
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Alle geladenen Materialien in den Papierkorb; gibt zurück, wie viele sich nicht verschieben ließen
    func trashDownloaded() -> Int {
        var failed = 0
        for m in downloaded {
            do { try FileManager.default.trashItem(at: URL(fileURLWithPath: Self.folder(m.source, m.sid)), resultingItemURL: nil) } catch { failed += 1 }
        }
        tick += 1
        return failed
    }

    func load(force: Bool = false) {
        if loading { return }
        if !force, parse() { return }
        guard let script = Bundle.main.url(forResource: "online_materials", withExtension: "py") else { error = tr("online_materials.py fehlt in der App.", "online_materials.py is missing in the app."); return }
        loading = true; error = nil
        let root = Self.root
        DispatchQueue.global().async {
            let r = Self.runPython(script.path, ["catalog", root])
            DispatchQueue.main.async {
                self.loading = false
                if r.code == 0 { _ = self.parse() }
                else { self.error = tr("Katalog konnte nicht geladen werden (", "Catalog could not be loaded (") + (r.err.isEmpty ? tr("kein Internet?", "no internet?") : r.err.prefix(160).description) + ")" }
            }
        }
    }

    private func parse() -> Bool {
        guard let d = FileManager.default.contents(atPath: catalogFile),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let arr = j["entries"] as? [[String: Any]], !arr.isEmpty else { return false }
        let age = Date().timeIntervalSince1970 - (j["time"] as? Double ?? 0)
        entries = arr.compactMap { e in
            guard let id = e["id"] as? String, let src = e["source"] as? String, let sid = e["sid"] as? String else { return nil }
            return OnlineMat(id: id, source: src, sid: sid, name: e["name"] as? String ?? sid, category: e["category"] as? String ?? tr("Sonstiges", "Other"),
                             thumb: e["thumb"] as? String, sizeM: e["size_m"] as? Double ?? 1)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return age < 7 * 86400
    }

    func download(_ m: OnlineMat, force: Bool = false, done: @escaping ([String: String]?) -> Void) {
        if !force, let c = cachedMaps(m) { done(c); return }
        guard let script = Bundle.main.url(forResource: "online_materials", withExtension: "py") else { done(nil); return }
        busy.insert(m.id)
        let root = Self.root
        DispatchQueue.global().async {
            let r = Self.runPython(script.path, ["get", m.source, m.sid, root])
            DispatchQueue.main.async {
                self.busy.remove(m.id)
                if r.code == 0, let d = r.out.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                   let maps = j["maps"] as? [String: String] { self.tick += 1; done(maps) }
                else { self.error = tr("Download fehlgeschlagen: ", "Download failed: ") + r.err.prefix(160); done(nil) }
            }
        }
    }

    static func runPython(_ script: String, _ args: [String], isolated: Bool = true) -> (code: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: blenderPython)
        p.arguments = ["-B"] + (isolated ? ["-I"] : []) + [script] + args     // -B: nichts in Blender hineinschreiben
        var env = ProcessInfo.processInfo.environment
        env["SSL_CERT_FILE"] = "/etc/ssl/cert.pem"      // Blenders Python bringt keine Zertifikate mit
        if let lib = StepSupport.folder { env["RB_PYLIB"] = lib }
        env["RB_LANG"] = uiGerman ? "de" : "en"
        p.environment = env
        let o = Pipe(), e = Pipe()
        p.standardOutput = o; p.standardError = e
        do { try p.run() } catch { return (-1, "", error.localizedDescription) }
        let od = o.fileHandleForReading.readDataToEndOfFile()
        let ed = e.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: od, as: UTF8.self), String(decoding: ed, as: UTF8.self))
    }
}

/// Kategorien des Online-Katalogs (stehen deutsch im Katalog, angezeigt in der Sprache der Oberfläche)
func catName(_ s: String) -> String {
    if uiGerman { return s }
    let en = ["Holz": "Wood", "Metall": "Metal", "Ziegel & Mauerwerk": "Brick & masonry", "Beton & Putz": "Concrete & plaster", "Fliesen & Keramik": "Tiles & ceramic", "Stein & Fels": "Stone & rock", "Stoff & Textil": "Fabric & textile", "Leder": "Leather", "Kunststoff & Gummi": "Plastic & rubber", "Papier & Karton": "Paper & cardboard", "Glas": "Glass", "Asphalt & Straße": "Asphalt & road", "Dach": "Roof", "Boden & Gelände": "Ground & terrain", "Sonstiges": "Other"]
    return en[s] ?? s
}

struct OnlineMaterialSheet: View {
    @ObservedObject var st: AppState
    @ObservedObject var cat: OnlineCatalog
    @Environment(\.dismiss) var dismiss
        var cats: [(String, Int)] {
        var c: [String: Int] = [:]
        for m in cat.entries { c[m.category, default: 0] += 1 }
        return c.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }
    var showsDownloaded: Bool { st.onlineCat == tr("Geladen", "Downloaded") }
    var items: [OnlineMat] {
        (showsDownloaded ? cat.downloaded : cat.entries).filter { (showsDownloaded || st.onlineCat == tr("Alle", "All") || $0.category == st.onlineCat) && (st.onlineQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(st.onlineQuery) || $0.sid.localizedCaseInsensitiveContains(st.onlineQuery)) }
    }
    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 6) {
            List {
                Button { st.onlineCat = tr("Alle", "All") } label: { HStack { Text(tr("Alle", "All")); Spacer(); Text("\(cat.entries.count)").foregroundStyle(.secondary) } }
                    .buttonStyle(.plain).fontWeight(st.onlineCat == tr("Alle", "All") ? .bold : .regular)
                ForEach(cats, id: \.0) { c in
                    Button { st.onlineCat = c.0 } label: { HStack { Text(catName(c.0)); Spacer(); Text("\(c.1)").foregroundStyle(.secondary) } }
                        .buttonStyle(.plain).fontWeight(st.onlineCat == c.0 ? .bold : .regular)
                }
            }
            Button { st.onlineCat = tr("Geladen", "Downloaded") } label: {
                Text(tr("Heruntergeladene Texturen", "Downloaded textures")).fontWeight(showsDownloaded ? .bold : .regular).frame(maxWidth: .infinity)
            }.padding([.horizontal, .bottom], 10)
            }.frame(width: 210)
            Divider()
            VStack(spacing: 8) {
                HStack {
                    TextField(tr("Suchen (englisch, z. B. steel)", "Search (e.g. steel)"), text: $st.onlineQuery).textFieldStyle(.roundedBorder).modifier(ClearSearch(text: $st.onlineQuery))
                    Button(tr("Katalog aktualisieren", "Update catalog")) { cat.load(force: true) }.disabled(cat.loading)
                    Button(tr("Schließen", "Close")) { dismiss() }
                }
                if cat.loading {
                    Spacer(); ProgressView(tr("Katalog wird aus dem Netz geladen …", "Loading catalog from the web …")); Spacer()
                } else if cat.entries.isEmpty {
                    Spacer()
                    Text(cat.error ?? tr("Noch kein Katalog.", "No catalog yet.")).foregroundStyle(.secondary)
                    Button(tr("Erneut versuchen", "Try again")) { cat.load(force: true) }
                    Spacer()
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 10)], spacing: 12) {
                            ForEach(items) { m in
                                Button { pick(m) } label: {
                                    VStack(spacing: 3) {
                                        ZStack {
                                            Color.gray.opacity(0.2)
                                            if let t = m.thumb, let u = URL(string: t) {
                                                AsyncImage(url: u) { img in img.resizable().aspectRatio(contentMode: .fill) } placeholder: { ProgressView().controlSize(.small) }
                                            }
                                            if cat.busy.contains(m.id) { Color.black.opacity(0.45); ProgressView().controlSize(.small) }
                                        }
                                        .frame(width: 110, height: 110).clipShape(RoundedRectangle(cornerRadius: 8))
                                        .overlay(alignment: .topTrailing) {
                                            if cat.cachedMaps(m) != nil { Image(systemName: "arrow.down.circle.fill").foregroundStyle(.white, Color.green).padding(4) }
                                        }
                                        Text(m.name).font(.caption).lineLimit(1).frame(width: 112)
                                        Text(m.sourceName).font(.system(size: 9)).foregroundStyle(.secondary)
                                    }
                                }.buttonStyle(.plain).disabled(cat.busy.contains(m.id))
                                    .contextMenu {
                                        if cat.cachedMaps(m) != nil {
                                            Button(tr("Im Finder zeigen", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: OnlineCatalog.folder(m.source, m.sid))]) }
                                        }
                                    }
                            }
                        }.padding(4)
                    }
                    if let e = cat.error { Text(e).font(.caption).foregroundStyle(.red) }
                    if showsDownloaded {
                        HStack {
                            Text(tr("\(items.count) geladen. Rechtsklick: Im Finder zeigen.", "\(items.count) downloaded. Right-click: show in Finder.")).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button(tr("Alle löschen …", "Delete all …")) { deleteAll() }.disabled(cat.downloaded.isEmpty)
                        }
                    } else {
                        Text(tr("\(items.count) Materialien (CC0). Grüner Pfeil: geladen.", "\(items.count) materials (CC0). Green arrow: downloaded."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.padding(10)
        }
        .frame(width: 940, height: 680)
        .onAppear { cat.load() }
    }
    func deleteAll() {
        let n = cat.downloaded.count
        let a = NSAlert()
        a.messageText = n == 1 ? tr("1 Textur in den Papierkorb legen?", "Move 1 texture to the Trash?") : tr("\(n) Texturen in den Papierkorb legen?", "Move \(n) textures to the Trash?")
        a.informativeText = tr("Werden bei Bedarf wieder geladen.", "They are downloaded again when needed.")
        a.addButton(withTitle: tr("In den Papierkorb", "Move to Trash"))
        a.addButton(withTitle: tr("Abbrechen", "Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let failed = cat.trashDownloaded()
        if failed > 0 { cat.error = tr("\(failed) ließen sich nicht verschieben (keine Rechte?).", "\(failed) could not be moved (no permission?).") }
        st.texFailed = []
        st.restoreTextures()
    }
    func pick(_ m: OnlineMat) {
        cat.download(m) { maps in
            guard let maps else { return }
            st.applyOnline(m, maps: maps)
            dismiss()
        }
    }
}

// MARK: - Blender-Sitzung

final class BlenderSession: @unchecked Sendable {
    private var proc: Process?
    private var inPipe = Pipe()
    private var outPipe = Pipe()
    private var buffer = Data()
    var onLine: (@Sendable (String) -> Void)?
    var onExit: (@Sendable (Int32) -> Void)?

    func start(script: URL, cache: String) throws {
        // Jede Sitzung bekommt eigene Leitungen, sonst liest ein neuer Blender den "quit" des alten
        inPipe = Pipe(); outPipe = Pipe(); buffer = Data()
        let debug = ProcessInfo.processInfo.environment["RS_DEBUG"] != nil
        let p = Process()
        p.executableURL = URL(fileURLWithPath: blenderPath)
        p.arguments = ["-b", "--factory-startup", "-P", script.path]
        var env = ProcessInfo.processInfo.environment
        env["RENDER_CACHE"] = cache
        env["RB_LANG"] = uiGerman ? "de" : "en"
        p.environment = env
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = outPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            guard let self else { return }
            let d = h.availableData
            if d.isEmpty { return }
            self.buffer.append(d)
            while let r = self.buffer.firstIndex(of: 10) {
                let line = String(decoding: self.buffer[self.buffer.startIndex..<r], as: UTF8.self)
                self.buffer.removeSubrange(self.buffer.startIndex...r)
                if debug { print("BLENDER:", line.prefix(160)) }
                self.onLine?(line)
            }
        }
        p.terminationHandler = { [weak self] pr in
            // nur melden, wenn es noch die aktuelle Sitzung ist (kein gewollter Neustart)
            if debug { print(tr("BLENDER beendet, Code \(pr.terminationStatus)", "BLENDER quit, code \(pr.terminationStatus)")) }
            guard let self, self.proc === pr else { return }
            self.onExit?(pr.terminationStatus)
        }
        try p.run()
        proc = p
    }

    func send(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        var line = d
        line.append(10)
        try? inPipe.fileHandleForWriting.write(contentsOf: line)
    }

    func stop() {
        outPipe.fileHandleForReading.readabilityHandler = nil
        let old = proc
        proc = nil
        if let p = old, p.isRunning {
            send(["cmd": "quit"])
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { if p.isRunning { p.terminate() } }
        }
    }
}

// MARK: - Zustand

enum PreviewBG: String, CaseIterable, Identifiable {
    case weiss, schach, grau, schwarz
    var id: String { rawValue }
    var label: String {
        switch self {
        case .weiss: return tr("Weiß", "White")
        case .schach: return tr("Schachbrett", "Checkerboard")
        case .grau: return tr("Grau", "Gray")
        case .schwarz: return tr("Schwarz", "Black")
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var modelURL: URL?
    @Published var sizeHint = ""
    @Published var bodies: [ModelBody] = []
    /// Anzeigereihenfolge: erst die Körper des Modells, dann die abgetrennten Flächen in der Reihenfolge, in der sie entstanden sind (neueste ganz unten)
    var bodiesOrdered: [ModelBody] {
        let faceNames = faceGroups.map { $0.name }
        let set = Set(faceNames)
        let base = bodies.filter { !set.contains($0.name) }
        let byName = Dictionary(bodies.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        return base + faceNames.compactMap { byName[$0] }
    }
    @Published var selection = Set<String>()
    @Published var specs: [String: MatSpec] = [:] { didSet { saveModelState(); restoreTextures(); changed() } }
    @Published var texLoading = false { didSet { busyChanged() } }
    var texPending: Set<String> = [], texFailed: Set<String> = []
    @Published var splitLoose = false
    // Viele Körper nach Farbe zusammenfassen (0 = aus, sonst Zielanzahl)
    @Published var mergeTarget = 0
    @Published var mergedFrom = 0          // Anzahl Körper vor dem Zusammenfassen, 0 = nicht zusammengefasst
    @Published var mergeForced = false     // über 400 Körper: zwingend zusammengefasst
    var mergeDeclined = false
    static var mergeAskOff: Bool {
        get { UserDefaults.standard.bool(forKey: "mergeAskOff") }
        set { UserDefaults.standard.set(newValue, forKey: "mergeAskOff") }
    }
    /// Es gibt drei Qualitätsstufen (48, 128, 512 Durchgänge). Andere Werte aus älteren Dateien werden zugeordnet, die frühere Stufe "Sehr gut" (256) wird zu Maximal.
    static func normSamples(_ n: Int) -> Int { n <= 48 ? 48 : (n <= 128 ? 128 : 512) }
    @Published var p = Params() { didSet {
        if p == oldValue { return }     // nichts geändert: keine laufende Vorschau verwerfen
        if p.bgMode == "photo", oldValue.bgMode != "photo" { modusVorFoto = oldValue.bgMode }
        if p.samples != Self.normSamples(p.samples) { var q = p; q.samples = Self.normSamples(p.samples); p = q; return }
        saveParams()
        if loaded, !restoring { dirty = true }      // auch die Ansicht steht im Projekt
        // Kamera- und Lichtregler wie die Maus behandeln: sofort die schnelle Ansicht zeigen, Blender erst nach Ruhe
        if loaded, !proxy.isEmpty, !restoring, p.yaw != oldValue.yaw || p.el != oldValue.el || p.az != oldValue.az || p.zoom != oldValue.zoom
            || p.focal != oldValue.focal || p.ortho != oldValue.ortho || p.tx != oldValue.tx || p.ty != oldValue.ty || p.tz != oldValue.tz
            || p.hdriRot != oldValue.hdriRot || p.brightness != oldValue.brightness || p.shadow != oldValue.shadow
            || p.hdriScale != oldValue.hdriScale || p.hdriTilt != oldValue.hdriTilt || p.hdriHeight != oldValue.hdriHeight || p.hdriFile != oldValue.hdriFile {
            lastGesture = Date(); liveMode = true
        }
        if !booting, p.hdriFile != oldValue.hdriFile { addRecent(p.hdriFile) }
        changed()
    } }
    // Rückgängig / Wiederholen für alles: Nach jeder Aktion (Maus losgelassen, Taste losgelassen) wird der komplette Stand gemerkt
    struct Stand: Codable { var p: Params; var m: ModelState; var mats: [MatPreset]; var lights: [LightPreset]; var quick: [String: MatSpec]; var renders: [RenderPreset] }
    private var undoStack: [Stand] = []
    private var redoStack: [Stand] = []
    private var gemerkt: (stand: Stand, key: Data)?      // letzter bekannter Stand
    private var vorhin: Data?                            // Stand beim letzten Zeittakt
    private var angleichen = false                       // nach Rückgängig: den Ist-Stand übernehmen, kein neuer Schritt
    private var undoReload = false
    private var undoWache: (Timer, Any?)?
    private var merkAuftrag: DispatchWorkItem?
    @Published var undoCount = 0
    @Published var redoCount = 0
    private func standJetzt() -> (stand: Stand, key: Data) {
        let st = Stand(p: p, m: currentModelState(), mats: matPresets, lights: lightPresets, quick: quickMats, renders: renderPresets)
        let e = JSONEncoder(); e.outputFormatting = .sortedKeys
        return (st, (try? e.encode(st)) ?? Data())
    }
    private func zaehlen() {
        if undoCount != undoStack.count { undoCount = undoStack.count }
        if redoCount != redoStack.count { redoCount = redoStack.count }
    }
    /// Hat sich seit dem letzten Mal etwas geändert, wird der Stand davor zu einem Rückgängig-Schritt
    func merken() {
        if booting || loading || importing || Self.isTestRun { return }
        let n = standJetzt()
        if let g = gemerkt, !angleichen {
            if g.key != n.key {
                undoStack.append(g.stand)
                if undoStack.count > 50 { undoStack.removeFirst() }
                redoStack.removeAll()
            }
        }
        gemerkt = n; angleichen = false
        zaehlen()
    }
    private func starteUndoWache() {
        let takt = Timer(timeInterval: 0.8, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, NSEvent.pressedMouseButtons == 0 else { return }
                let k = self.standJetzt().key
                if k == self.vorhin { self.merken() }      // Änderungen ohne Klick (Menü, Nachladen): erst wenn Ruhe ist
                self.vorhin = k
            }
        }
        RunLoop.main.add(takt, forMode: .default)
        let ohr = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .rightMouseUp, .keyUp, .scrollWheel, .magnify, .rotate]) { [weak self] e in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.merkAuftrag?.cancel()
                let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { if NSEvent.pressedMouseButtons == 0 { self?.merken() } } }
                self.merkAuftrag = w
                let ruhe = e.type == .scrollWheel || e.type == .magnify || e.type == .rotate ? 0.5 : 0.15
                DispatchQueue.main.asyncAfter(deadline: .now() + ruhe, execute: w)
            }
            return e
        }
        undoWache = (takt, ohr)
    }
    func clearUndo() { undoStack = []; redoStack = []; gemerkt = nil; vorhin = nil; angleichen = false; zaehlen() }
    func undo() { schritt(zurueck: true) }
    func redo() { schritt(zurueck: false) }
    private func schritt(zurueck: Bool) {
        if loading || importing { return }
        if finalBusy { setStatus(tr("Während des Renderns nicht möglich.", "Not possible while rendering."), error: true); return }
        merken()
        guard let ziel = zurueck ? undoStack.popLast() : redoStack.popLast() else { return }
        let jetzt = standJetzt().stand
        if zurueck { redoStack.append(jetzt) } else { undoStack.append(jetzt) }
        anwenden(ziel)
        gemerkt = standJetzt(); angleichen = true
        zaehlen()
        setStatus(zurueck ? tr("Rückgängig gemacht.", "Undone.") : tr("Wiederholt.", "Redone."))
    }
    private func anwenden(_ z: Stand) {
        if matPresets != z.mats { matPresets = z.mats }
        if lightPresets != z.lights { lightPresets = z.lights }
        if quickMats != z.quick { quickMats = z.quick }
        if renderPresets != z.renders { renderPresets = z.renders }
        let cur = currentModelState(), m = z.m
        // Teile zusammengefügt, getrennt, umbenannt oder Modell neu ausgerichtet: dafür wird das Modell neu aufgebaut
        let umbau = m.split != cur.split || m.merge != cur.merge || m.merges != cur.merges || m.faces != cur.faces || m.renames != cur.renames || m.ori != cur.ori
        if p != z.p {
            let fotoAnders = p.bgPhoto != z.p.bgPhoto || p.bgMode != z.p.bgMode
            p = z.p
            if fotoAnders { photoInfo = ""; loadPhotoPreview() }
        }
        if umbau, let mu = modelURL {
            let name = outName
            pendingProjectState = m; undoReload = true
            open(mu, loadFrom: URL(fileURLWithPath: loadPath ?? mu.path), ask: false)
            undoReload = false
            outName = name
        } else {
            restoring = true
            specs = m.specs
            hidden = Set(m.hidden ?? [])
            decals = m.decals ?? []
            views = m.views ?? []
            restoring = false
            decalRefresh += 1
            lastGesture = Date(); liveMode = !proxy.isEmpty
            changed()
        }
        if modelURL != nil { dirty = true }
    }
    /// HDRI-Beleuchtung durchblättern (alle Bilder der Bibliothek oder nur Favoriten)
    @Published var hdriStepFavsOnly = false
    /// Die Gruppe, in der „Zurück“ und „Weiter“ blättern: die gewählte, solange das Bild dazugehört, sonst die Gruppe des Bildes
    var stepCategory: String {
        if hdriStepFavsOnly { return tr("Favoriten", "Favorites") }
        let cur = hdriPath(p.hdriFile)
        if !hdriCat.isEmpty && hdriList(hdriCat).contains(cur) { return hdriCat }
        return (hdriCategories + [tr("Eigene", "Own")]).first { hdriList($0).contains(cur) } ?? tr("Alle", "All")
    }
    func stepHDRI(_ d: Int) {
        let cur = hdriPath(p.hdriFile)
        let group = stepCategory
        if group == tr("Favoriten", "Favorites") {
            let list = hdriList(tr("Favoriten", "Favorites"))
            guard !list.isEmpty else { setStatus(tr("Keine Favoriten markiert.", "No favorites marked."), error: true); return }
            let i = list.firstIndex(of: cur) ?? (d > 0 ? -1 : 0)
            selectHDRI(list[((i + d) % list.count + list.count) % list.count])
            return
        }
        let chain = hdriCategories + [tr("Eigene", "Own")]
        let next = HDRIStep.next(cur, d, category: group, chain: chain, list: hdriList)
        guard let (cat, file) = next else { return }
        hdriCat = cat
        selectHDRI(file)
    }
    /// Die Beleuchtungen einer Kategorie, in der Reihenfolge wie im Auswahlfenster
    func hdriList(_ c: String) -> [String] {
        let own = hdris.map { hdriFolder + "/" + $0 }
        if c == tr("Eigene", "Own") { return own }
        let all = library.hdris.map { $0.file } + own
        if c == tr("Alle", "All") { return all }
        if c == tr("Favoriten", "Favorites") { return all.filter { favHDRIs.contains($0) }.sorted { hdriName($0).localizedStandardCompare(hdriName($1)) == .orderedAscending } }
        let group = library.hdris.filter { hdriGroup(id: $0.id, cats: $0.cats) == c }.map { $0.file }
        return c == tr("Himmel", "Skies") ? group.sorted { skyRank($0) < skyRank($1) } : group
    }
    /// Anzeige unter den Knöpfen, zum Beispiel "Studio 3 von 40"
    var hdriPosition: String {
        let c = stepCategory
        let list = hdriList(c)
        guard let i = list.firstIndex(of: hdriPath(p.hdriFile)) else { return c }
        return tr("\(c) \(i + 1) von \(list.count)", "\(c) \(i + 1) of \(list.count)")
    }
    @Published var previewImage: NSImage?
    @Published var showingFinal = false
    /// Breite der Vorschau in Pixeln: 640 = schnell, 1280 = gut (vierfache Rechenzeit, dafür scharf auf großen Monitoren)
    @Published var previewWidth: Int = ([480, 640, 1280].first { $0 == UserDefaults.standard.integer(forKey: "previewWidth") } ?? (UserDefaults.standard.integer(forKey: "previewWidth") == 360 ? 480 : 640)) {
        didSet { UserDefaults.standard.set(previewWidth, forKey: "previewWidth"); if oldValue != previewWidth { changed() } }
    }
    var finalShownInView = true
    @Published var status = tr("Modell ins Fenster ziehen.", "Drag a model into the window.")
    @Published var statusIsError = false
    @Published var loading = false { didSet { busyChanged() } }
    @Published var finalBusy = false
    @Published var previewBusy = false { didSet { busyChanged() } }
    var busySince: Date?     // seit wann gerechnet oder geladen wird, für den drehenden Kreis
    private var busyEnd = Date.distantPast
    func busyChanged() {
        if !(previewBusy || loading || texLoading) { busyEnd = Date() }
        else if busySince == nil || Date().timeIntervalSince(busyEnd) > 0.6 { busySince = Date(); busyEnd = .distantFuture }
        else { busyEnd = .distantFuture }
    }
    @Published var finalStart = Date()
    @Published var lastFinal: [String: String] = [:]
    @Published var thumbTick = 0
    @Published var outDir: String = UserDefaults.standard.string(forKey: "outDir") ?? (NSHomeDirectory() + "/Pictures/Render Butler") { didSet { UserDefaults.standard.set(outDir, forKey: "outDir") } }
    @Published var outName = ""
    @Published var previewBG: PreviewBG = .weiss
    @Published var proxy: [ProxyMesh] = []
    @Published var proxyID = UUID()
    @Published var liveMode = false
    @Published var pickingFocus = false { didSet { if pickingFocus { pickingFill = false } } }
    var sizeMM: Double = 0         // größte Kantenlänge des ausgerichteten Modells in Modelleinheiten (vom Server)
    var keepCam: (target: SIMD3<Float>, dist: Float, size: Double)? = nil    // Kamera vor einer Ringdrehung (nur mit Hintergrundfoto): sie bleibt in der Welt stehen
    var keepHalfH: Float? = nil    // sichtbare halbe Bildhöhe vor einer Ringdrehung: nach dem Neuausrichten wird der Zoom so angepasst, dass der Ausschnitt gleich bleibt
    @Published var tiltOpen = false
    @Published var barDrag: CGPoint? = nil     // Mitte der Werkzeugleiste, während sie gezogen wird
    @Published var barSize = CGSize(width: 660, height: 66)
    @Published var freeRotate = false { didSet { if freeRotate != oldValue { ringViewToggled(freeRotate) }; if freeRotate { pickingFocus = false; pickingFace = false; pickingDecal = false; pickingFaceGroup = false; pickingFill = false; setStatus(tr("Ringe drehen (Umschalt: 15°), Pfeile verschieben.", "Drag rings to rotate (Shift: 15°), arrows to move.")) } } }
    @Published var pickingFill = false { didSet { if pickingFill { pickingFocus = false; pickingFace = false; pickingDecal = false; pickingFaceGroup = false } } }
    @Published var copiedBoxColor: String? = nil   // kopierte Softbox-Farbe (Rechtsklick)
    @Published var hdriPickForReflection = false   // HDRI-Bibliothek wählt das Spiegelungs-Bild statt der Beleuchtung
    @Published var showMaterialLib = false
    @Published var renamingMat: UUID? = nil
    @Published var matEditName = ""
    @Published var hoverMat: UUID? = nil        // Kugel unter der Maus: zeigt Stift und Papierkorb
    @Published var deleteMat: UUID? = nil
    @Published var matGroups: [String] = MatGroups.load() { didSet { MatGroups.save(matGroups) } }
    @Published var groupDialog: String? = nil
    @Published var groupText = ""
    @Published var groupToDelete: String? = nil
    var groupForMat: UUID? = nil                 // dieses Material kommt in die neu angelegte Gruppe
    @Published var quickMats: [String: MatSpec] = QuickMats.load() { didSet { QuickMats.save(quickMats) } }
    var matEditQuick: String? = nil              // Kugel der Schnellwahl, die „Speichern“ ändert
    @Published var matEditGroup = ""             // "" = Selbst gespeichert
    var matEditID: UUID? = nil
    var matEditBackup: [String: MatSpec] = [:]
    @Published var showHDRILib = false
    @Published var libCat = tr("Alle", "All")
    @Published var libQuery = ""
    @Published var hdriCat = ""     // leer: die Gruppe des gewählten Bildes
    @Published var hdriQuery = ""
    @Published var favMats: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "favMats") ?? []) { didSet { UserDefaults.standard.set(Array(favMats), forKey: "favMats") } }
    @Published var favHDRIs: Set<String> = Set(HDRILib.clean(UserDefaults.standard.stringArray(forKey: "favHDRIs") ?? [])) { didSet { UserDefaults.standard.set(Array(favHDRIs), forKey: "favHDRIs") } }
    @Published var recentHDRIs: [String] = []
    /// Die 14 Farbfelder der Materialfarbe, per Doppelklick änderbar und fest gespeichert
    @Published var quickColorNames: [String] = {
        let d = quickColors.map { $0.0 }
        if let saved = UserDefaults.standard.stringArray(forKey: "quickColorNames"), saved.count == d.count { return saved }
        return d
    }() { didSet { if !Self.isTestRun { UserDefaults.standard.set(quickColorNames, forKey: "quickColorNames") } } }
    func renameQuickColor(_ i: Int) {
        let a = NSAlert()
        a.messageText = tr("Name des Farbfelds", "Name of the color swatch")
        a.informativeText = tr("z. B. „Blau“", "e.g. “Blue”")
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        f.stringValue = quickColorNames[i]
        a.accessoryView = f
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: tr("Abbrechen", "Cancel"))
        a.window.initialFirstResponder = f
        if a.runModal() == .alertFirstButtonReturn {
            let n = f.stringValue.trimmingCharacters(in: .whitespaces)
            if !n.isEmpty { quickColorNames[i] = n }
        }
    }
    @Published var quickColorHex: [String] = {
        let d = quickColors.map { $0.1 }
        if let saved = UserDefaults.standard.stringArray(forKey: "quickColorHex"), saved.count == d.count { return saved }
        return d
    }() { didSet { if !Self.isTestRun { UserDefaults.standard.set(quickColorHex, forKey: "quickColorHex") } } }
    @Published var hdriFolder: String = HDRILib.ownFolder { didSet { UserDefaults.standard.set(hdriFolder, forKey: HDRILib.ownKey) } }
    @Published var hdris: [String] = []
    private var booting = true   // während init keine Änderungen als Benutzeraktion werten (sonst überschreibt der Start die Zuletzt-Liste)
    @Published var recentModels: [URL] = (UserDefaults.standard.stringArray(forKey: "recentModels") ?? []).map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    func noteRecentModel(_ u: URL) {
        if u.path.hasPrefix(ProjectBundle.cacheRoot.path) { return }      // ausgepackte Fassungen gehören nicht in die Liste
        var r = recentModels.filter { $0 != u }
        r.insert(u, at: 0)
        recentModels = Array(r.prefix(10))
        UserDefaults.standard.set(recentModels.map { $0.path }, forKey: "recentModels")
        NSDocumentController.shared.noteNewRecentDocumentURL(u)
    }
    func clearRecentModels() {
        recentModels = []
        UserDefaults.standard.removeObject(forKey: "recentModels")
        NSDocumentController.shared.clearRecentDocuments(nil)
    }
    @Published var pickingFace = false { didSet { if pickingFace { pickingFill = false } } }
    @Published var showAxes = false      // Achsenkreuz, solange die Maus über "Ausrichtung des Modells" ist
    @Published var pickingDecal = false { didSet { if pickingDecal { pickingFill = false } } }
    @Published var pickingFaceGroup = false { didSet { if pickingFaceGroup { pickingFace = false; pickingDecal = false; pickingFocus = false; pickingFill = false } } }
    @Published var faceRing = false                   // ganzer Umfang einer Rundung
    @Published var faceSmooth = false                 // Fläche mit Rundung (Knick bis 15 Grad) statt nur eben
    @Published var faceGroups: [FaceGroup] = [] { didSet { if !restoring { saveModelStateNow() } } }
    private var pendingFace: FaceGroup?
    static let firstPictureKey = "erstesBildBerechnet"
    @Published var kernelSince: Date?        // Blender lädt gerade die Grafikkarten-Programme
    private var pendingMerge: [MergeGroup] = []
    var forcedTold = false        // Hinweis „auf 400 zusammengefasst“ schon gezeigt
    @Published var showOnlineLib = false
    @Published var onlineCat = tr("Alle", "All")
    @Published var onlineQuery = ""
    let online = OnlineCatalog()
    @Published var decals: [Decal] = [] { didSet { if !restoring { saveModelStateNow(); changed() } } }
    private var pendingDecal: Decal?
    @Published var decalRefresh = 0
    @Published var views: [SavedView] = [] { didSet { if !restoring { saveModelStateNow() } } }
    // Eigene Presets
    @Published var lightPresets: [LightPreset] = PresetFile.load().lights { didSet { PresetFile.save(.init(lights: lightPresets, mats: matPresets, renders: [])) } }
    @Published var matPresets: [MatPreset] = PresetFile.load().mats { didSet { PresetFile.save(.init(lights: lightPresets, mats: matPresets, renders: [])) } }
    /// Render-Presets gehören zum Projekt: neues Modell = leere Liste, gespeichert wird nur in der Projektdatei
    @Published var renderPresets: [RenderPreset] = [] { didSet { if !booting, oldValue != renderPresets { dirty = true } } }
    @Published var newRenderName = ""
    @Published var newLightName = ""
    @Published var newMatName = ""
    // Hilfslinien (Anteile 0 bis 1 am Bildrahmen), nur Anzeige, nicht im Endbild
    @Published var guidesOn: Bool = UserDefaults.standard.bool(forKey: "guidesOn") { didSet { UserDefaults.standard.set(guidesOn, forKey: "guidesOn") } }
    @Published var guideColor: String = UserDefaults.standard.string(forKey: "guideColor") ?? "#19D1F2" { didSet { UserDefaults.standard.set(guideColor, forKey: "guideColor") } }
    @Published var guideV: [Double] = (UserDefaults.standard.array(forKey: "guideV") as? [Double]) ?? [] { didSet { UserDefaults.standard.set(guideV, forKey: "guideV") } }
    @Published var guideH: [Double] = (UserDefaults.standard.array(forKey: "guideH") as? [Double]) ?? [] { didSet { UserDefaults.standard.set(guideH, forKey: "guideH") } }
    @Published var newViewName = ""
    @Published var renameViewID: UUID?
    @Published var renameText = ""
    private var pendingView: SavedView?
    @Published var ori: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
    // Der Fortschritt lebt in einem eigenen Objekt: Alle 0,25 s aktualisieren sich nur die kleinen Fortschrittsanzeigen, nicht das ganze Fenster
    var finalProgress: Double { get { RenderProgress.shared.value } set { RenderProgress.shared.value = newValue } }
    var finalPhase: String { get { RenderProgress.shared.phase } set { RenderProgress.shared.phase = newValue } }
    var finalEta: String { get { RenderProgress.shared.eta } set { RenderProgress.shared.eta = newValue } }
    let library = Library()
    private var colorCache: [String: NSColor] = [:]
    private var lastGesture = Date.distantPast
    private var version = 0
    private var inFlightVersion = -1

    private let session = BlenderSession()
    private var ready = false
    private var loaded = false
    private var previewTask: Task<Void, Never>?
    private var pendingPreview = false
    private var pendingFinal = false
    private var counter = 0
    private var restoring = false
    let cacheDir = NSHomeDirectory() + "/Library/Caches/Render Butler"
    let workDir = NSTemporaryDirectory() + "Render Butler"

    init() {
        if let d = UserDefaults.standard.data(forKey: "params"), let v = try? JSONDecoder().decode(Params.self, from: d) {
            // Beleuchtung, Boden, Ansicht und Co. starten bei jedem Programmstart wieder auf dem Ausgangswert.
            // Nur Bildgröße, Qualität und Zuschnitt bleiben, die gehören zur Ausgabe und nicht zur Szene.
            var fresh = Params()
            fresh.width = v.width; fresh.height = v.height; fresh.crop = v.crop
            fresh.samples = Self.normSamples(v.samples)
            p = fresh
        }
        try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: workDir, withIntermediateDirectories: true)
        var rec: [String]? = (try? Data(contentsOf: Self.recentsFile)).flatMap { try? JSONDecoder().decode([String].self, from: $0) }
        if rec == nil { rec = UserDefaults.standard.stringArray(forKey: "recentHDRIs") }
        var list = rec ?? []   // nichts aussortieren: fehlende Dateien (z. B. Laufwerk nicht angeschlossen) werden nur nicht angezeigt
        if !list.contains(p.hdriFile) { list.insert(p.hdriFile, at: 0) }
        recentHDRIs = Array(HDRILib.clean(list).prefix(6))
        refreshHDRIs()
        p.hdriRot = LightAlign.rot(hdriPath(p.hdriFile))     // frisch gestartet steht „Licht drehen“ auf 0°
        buildThumbs()
        booting = false
        starteUndoWache()
    }
    func addRecent(_ f: String) {
        // Schon vorhandene bleiben an ihrem Platz (nichts springt), nur neue kommen vorn dazu
        if !recentHDRIs.contains(f) {
            var r = recentHDRIs
            r.insert(f, at: 0)
            recentHDRIs = Array(r.prefix(6))
        }
        if Self.isTestRun { return }   // Selbsttests dürfen die echten Einstellungen nicht verändern
        UserDefaults.standard.set(recentHDRIs, forKey: "recentHDRIs")
        // zusätzlich als Datei, weil Programmeinstellungen beim Beenden verloren gehen können
        if let d = try? JSONEncoder().encode(recentHDRIs) { try? d.write(to: Self.recentsFile, options: .atomic) }
    }
    /// Verschiebt eine Beleuchtung der Zuletzt-Liste an die Stelle einer anderen (per Ziehen mit der Maus)
    func moveRecent(_ f: String, to target: String) {
        guard f != target, let from = recentHDRIs.firstIndex(of: f), let to = recentHDRIs.firstIndex(of: target) else { return }
        var r = recentHDRIs
        let item = r.remove(at: from)
        r.insert(item, at: to)
        recentHDRIs = r
        if Self.isTestRun { return }
        UserDefaults.standard.set(recentHDRIs, forKey: "recentHDRIs")
        if let d = try? JSONEncoder().encode(recentHDRIs) { try? d.write(to: Self.recentsFile, options: .atomic) }
    }
    func removeRecent(_ f: String) {
        recentHDRIs = recentHDRIs.filter { $0 != f }
        UserDefaults.standard.set(recentHDRIs, forKey: "recentHDRIs")
        if let d = try? JSONEncoder().encode(recentHDRIs) { try? d.write(to: Self.recentsFile, options: .atomic) }
    }
    static var recentsFile: URL {
        let dir = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/Render Butler")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("zuletzt-benutzte-beleuchtungen.json")
    }

    static let identity: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
    /// Version des installierten Blender, z. B. "5.3.1"
    var blenderVersion: String? { NSDictionary(contentsOfFile: "/Applications/Blender.app/Contents/Info.plist")?["CFBundleShortVersionString"] as? String }
    var blenderTooOld: Bool { blenderVersion.map { $0.compare("4.2", options: .numeric) == .orderedAscending } ?? false }
    /// fehlt oder ist zu alt
    var blenderMissing: Bool { !FileManager.default.fileExists(atPath: blenderPath) || blenderTooOld }

    static let isTestRun = CommandLine.arguments.contains { $0.hasPrefix("--selftest") }
    func saveParams() {
        if Self.isTestRun { return }
        if let d = try? JSONEncoder().encode(p) { UserDefaults.standard.set(d, forKey: "params") }
    }

    // Der Zustand eines Modells wird nicht mehr von selbst gemerkt, sondern nur per Speichern (.renderbutler).
    struct ModelState: Codable { var specs: [String: MatSpec]; var split: Bool; var ori: [Double]?; var views: [SavedView]?; var decals: [Decal]?; var faces: [FaceGroup]?; var merge: Int?; var hidden: [String]? = nil; var merges: [MergeGroup]? = nil; var renames: [String: String]? = nil }
    @Published var dirty = false          // ungesicherte Änderungen am Modell
    @Published var hidden: Set<String> = []          // mit dem Auge ausgeblendete Objekte
    @Published var highlight = false                  // markierte Objekte in der Vorschau umranden
    weak var liveScene: LiveScene?
    @Published var merges: [MergeGroup] = []          // zu einem Teil zusammengefügte Objekte
    var renames: [String: String] = [:]               // Name aus der Datei → neuer Name
    /// Knopf über der Liste: sind alle sichtbar, blendet er alle aus, sonst alle wieder ein
    func toggleAllHidden() {
        guard !bodies.isEmpty, !finalBusy else { return }
        hidden = hidden.isEmpty ? Set(bodies.map { $0.name }) : []
        saveModelStateNow()
        lastGesture = Date(); liveMode = !proxy.isEmpty
        changed()
    }
    /// Objekt (oder die Auswahl) aus- oder einblenden. Die Schnellansicht zeigt es sofort, das gerechnete Bild folgt.
    func toggleHidden(_ name: String) {
        // Gehört die Zeile zur Auswahl, gilt der Klick für alle markierten; alle bekommen denselben Zustand
        let ziele = selection.contains(name) ? selection : [name]
        if hidden.contains(name) { hidden.subtract(ziele) } else { hidden.formUnion(ziele) }
        saveModelStateNow()
        lastGesture = Date(); liveMode = !proxy.isEmpty
        changed()
    }
    func saveModelStateNow() { if !restoring { dirty = true } }
    private func saveModelState() { if !restoring { dirty = true } }
    func currentModelState() -> ModelState {
        ModelState(specs: specs, split: splitLoose, ori: ori, views: views, decals: decals, faces: faceGroups, merge: mergeTarget > 0 ? mergeTarget : nil,
                   hidden: hidden.isEmpty ? nil : hidden.sorted(), merges: merges.isEmpty ? nil : merges, renames: renames.isEmpty ? nil : renames)
    }
    var renderAbortOK = false
    /// Ein Endbild ist in Arbeit, auch schon während der Prüfung davor
    var rendering: Bool { finalBusy || checkingShadow || pendingFinal }
    /// Läuft ein Endbild, erst fragen. true = darf abgebrochen werden
    func mayAbortRender() -> Bool {
        guard rendering, !renderAbortOK else { return true }
        let a = NSAlert()
        a.messageText = tr("Es wird gerade ein Bild gerendert", "An image is being rendered")
        a.addButton(withTitle: tr("Weiter rendern", "Keep rendering"))
        a.addButton(withTitle: tr("Rendern abbrechen", "Cancel rendering"))
        renderAbortOK = a.runModal() == .alertSecondButtonReturn
        return renderAbortOK
    }
    /// Fragt bei ungesicherten Änderungen nach. true = weitermachen
    func confirmDiscard() -> Bool {
        guard dirty, modelURL != nil else { return true }
        let a = NSAlert()
        if let n = projectName {
            a.messageText = tr("Änderungen am Projekt „\(n)“ speichern?", "Save changes to project “\(n)”?")
        } else {
            a.messageText = tr("Neues Projekt speichern?", "Save new project?")
        }
        a.addButton(withTitle: projectName == nil ? tr("Speichern unter …", "Save as …") : tr("Speichern", "Save"))
        a.addButton(withTitle: tr("Nicht speichern", "Don’t save"))
        a.addButton(withTitle: tr("Abbrechen", "Cancel"))
        switch a.runModal() {
        case .alertFirstButtonReturn: saveProject(forceAsk: false); return !dirty
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    /// Nach dem Nachladen zeigen Favoriten, Verlauf und das aktuelle Licht auf die schärfere Datei
    func lightFilesChanged() {
        library.reload()
        favHDRIs = Set(HDRILib.clean(Array(favHDRIs)))
        recentHDRIs = HDRILib.clean(recentHDRIs)
        var q = p
        q.hdriFile = HDRILib.resolve(q.hdriFile)
        if var s = q.studio, let r = s.reflFile, !r.isEmpty { s.reflFile = HDRILib.resolve(r); q.studio = s }
        if q != p { p = q }
    }

    func refreshHDRIs() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(atPath: hdriFolder)) ?? []
        let all = files.filter { ["exr", "hdr"].contains(($0 as NSString).pathExtension.lowercased()) }
        // Dubletten (gleiche Aufnahme als EXR und HDR oder in anderer Auflösung): die größte Datei gewinnt
        func key(_ f: String) -> String {
            var n = (f as NSString).deletingPathExtension.lowercased()
            for suf in ["_16k", "_8k", "_4k", "_2k", "_1k", "_env", "_ref"] { if n.hasSuffix(suf) { n = String(n.dropLast(suf.count)) } }
            return n
        }
        func size(_ f: String) -> Int { ((try? fm.attributesOfItem(atPath: hdriFolder + "/" + f))?[.size] as? Int) ?? 0 }
        var best: [String: String] = [:]
        for f in all { let k = key(f); if let o = best[k] { if size(f) > size(o) { best[k] = f } } else { best[k] = f } }
        hdris = best.values.sorted()
    }

    func buildThumbs() {
        guard !blenderMissing, let script = Bundle.main.url(forResource: "thumbs", withExtension: "py") else { return }
        let folder = hdriFolder, cache = cacheDir
        Task.detached {
            let pr = Process()
            pr.executableURL = URL(fileURLWithPath: blenderPath)
            pr.arguments = ["-b", "--factory-startup", "-P", script.path, "--", folder, cache]
            pr.standardOutput = FileHandle.nullDevice
            pr.standardError = FileHandle.nullDevice
            try? pr.run()
            pr.waitUntilExit()
            await MainActor.run { self.thumbTick += 1 }
        }
    }

    func hdriPath(_ f: String) -> String { HDRILib.resolve(f) }

    /// Andere Beleuchtung wählen: Sie kommt gleich passend ausgerichtet (Regler "Licht drehen" auf 0)
    func selectHDRI(_ f: String) {
        guard hdriPath(f) != hdriPath(p.hdriFile) else { return }
        var q = p; q.hdriFile = f; q.hdriRot = LightAlign.rot(hdriPath(f)); p = q
    }

    /// Maßstab, bei dem eine Textur zum Modell passt: 1 = echte Größe; Luftaufnahmen (viele Meter) werden auf Modellgröße verkleinert
    func fittingTexScale(_ sizeM: Double) -> Double {
        let modelMM = sizeMM > 3 ? sizeMM : sizeMM * 1000
        guard modelMM > 0, sizeM * 1000 > 3 * modelMM else { return 1 }
        return sizeM * 1000 / modelMM
    }

    /// Fehlt eine Online-Textur auf diesem Mac (gelöscht, anderer Rechner), wird sie nachgeladen.
    /// Quelle und Name stehen im Pfad: …/materials/<Quelle>/<Name>/color.jpg
    func restoreTextures() {
        for spec in specs.values where spec.preset == "tex" {
            guard let t = spec.tex, let color = t.maps["color"], !FileManager.default.fileExists(atPath: color) else { continue }
            let parts = (color as NSString).pathComponents
            guard parts.count >= 4, parts[parts.count - 4] == "materials", ["polyhaven", "ambientcg"].contains(parts[parts.count - 3]),
                  !texPending.contains(color), !texFailed.contains(color) else { continue }
            texPending.insert(color); texLoading = true
            let m = OnlineMat(id: t.id, source: parts[parts.count - 3], sid: parts[parts.count - 2], name: t.name, category: "", thumb: nil, sizeM: t.sizeM)
            online.download(m) { maps in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.texPending.remove(color); self.texLoading = !self.texPending.isEmpty
                        if let maps {
                            var all = self.specs
                            for (k, v) in all where v.tex?.maps["color"] == color { all[k]?.tex?.maps = maps }
                            self.specs = all
                        } else {
                            self.texFailed.insert(color)
                            self.changed()
                            self.setStatus(tr("Textur „\(t.name)“ konnte nicht geladen werden.", "Texture “\(t.name)” could not be loaded."), error: true)
                        }
                    }
                }
            }
        }
    }

    func applyLibrary(_ m: LibMaterial) {
        edit { s in
            s.preset = "tex"
            if s.texScale == nil || s.tex?.id != m.id { s.texScale = fittingTexScale(m.sizeM) }
            s.tex = TexRef(id: m.id, name: m.name, maps: m.maps, sizeM: m.sizeM)
            s.color = nil; s.roughness = nil
        }
    }

    func applyOnline(_ m: OnlineMat, maps: [String: String]) {
        edit { s in
            s.preset = "tex"
            if s.texScale == nil || s.tex?.id != m.id { s.texScale = fittingTexScale(m.sizeM) }
            s.tex = TexRef(id: m.id, name: m.name, maps: maps, sizeM: m.sizeM)
            s.color = nil; s.roughness = nil; s.extra = nil; s.bump = nil; s.std = nil
        }
    }

    /// Lädt die Höhenkarte eines Online-Materials nach, wenn es noch ohne gespeichert wurde
    func fetchDisp(_ t: TexRef) {
        let isPH = t.id.hasPrefix("ph_")
        let sid = String(t.id.dropFirst(isPH ? 3 : 4))
        let m = OnlineMat(id: t.id, source: isPH ? "polyhaven" : "ambientcg", sid: sid, name: t.name, category: "", thumb: nil, sizeM: t.sizeM)
        setStatus(tr("Höhenkarte wird geladen …", "Loading height map …"))
        online.download(m, force: true) { [weak self] maps in
            guard let self else { return }
            guard let maps, maps["disp"] != nil else { self.setStatus(tr("Kein Relief: Material ohne Höhenkarte.", "No relief: material without height map."), error: true); return }
            var s = self.specs
            for (k, v) in s where v.tex?.id == t.id { var n = v; n.tex?.maps = maps; s[k] = n }
            self.specs = s
            self.setStatus(tr("Höhenkarte geladen.", "Height map loaded."))
        }
    }

    func texColors() -> [String: NSColor] {
        var out: [String: NSColor] = [:]
        for (_, v) in specs where v.preset == "tex" {
            guard let t = v.tex else { continue }
            if let c = colorCache[t.id] { out[t.id] = c; continue }
            let thumb = library.materials.first { $0.id == t.id }?.thumb ?? t.maps["color"]
            if let c = ThumbCache.average(thumb) { colorCache[t.id] = c; out[t.id] = c }
        }
        return out
    }

    func specName(_ s: MatSpec) -> String {
        if let m = matPresets.first(where: { $0.spec == s }) { return m.name }
        if let i = s.std, let m = stdMaterials.first(where: { $0.id == i }) { return m.name }
        return s.preset == "tex" ? (s.tex?.name ?? tr("Bibliothek", "Library")) : preset(s.preset).name
    }

    func thumb(_ file: String) -> NSImage? {
        _ = thumbTick
        if file.hasPrefix("/") {
            if let t = library.hdriThumb[file] { return ThumbCache.image(t) }
            let n = ((file as NSString).lastPathComponent as NSString).deletingPathExtension + ".png"
            return ThumbCache.image(cacheDir + "/" + n)
        }
        let n = (file as NSString).deletingPathExtension + ".png"
        return NSImage(contentsOfFile: cacheDir + "/" + n)
    }

    // MARK: Laden

    /// Datei, die tatsächlich an Blender geht (bei STEP das umgewandelte OBJ)
    private var loadPath: String?
    /// Hierhin schreibt die Render-Maschine das fertig aufbereitete Modell (kommt beim Speichern ins Projekt)
    var preparedPath: String {
        workDir + "/fertig/" + (modelURL?.deletingPathExtension().lastPathComponent ?? tr("Modell", "Model")) + ".blend"
    }

    /// Die Projektdatei neu von der Platte laden und alle Änderungen seitdem verwerfen
    func revertToSaved() {
        guard let u = projectURL, mayAbortRender() else { return }
        let a = NSAlert()
        a.messageText = tr("Änderungen verwerfen?", "Discard changes?")
        a.addButton(withTitle: tr("Verwerfen", "Discard")).hasDestructiveAction = true
        a.addButton(withTitle: tr("Abbrechen", "Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { renderAbortOK = false; return }
        dirty = false
        openProject(u)
    }

    // MARK: Projektdatei (Speichern / Speichern unter)

    struct ProjectFile: Codable { var format: Int; var modelPath: String; var params: Params; var state: ModelState; var renderPresets: [RenderPreset]? = nil
        var embed: EmbedChoice? = nil; var files: [String: String]? = nil }     // files: ursprünglicher Pfad -> Pfad im Paket
    var embed = EmbedChoice()
    var modelOrigin: String? = nil       // wo das Modell herkam, falls gerade die Fassung aus dem Projekt geladen ist
    @Published var projectURL: URL?
    /// Name des Projekts, sobald es gespeichert oder geöffnet wurde
    var projectName: String? { projectURL?.deletingPathExtension().lastPathComponent }
    var windowTitle: String {
        let name = projectName ?? modelURL.map { $0.deletingPathExtension().lastPathComponent + tr(" (nicht gespeichert)", " (not saved)") } ?? "Render Butler"
        return (dirty ? "\u{25CF} " : "") + name
    }
    private var pendingProjectState: ModelState?

    func chooseAndOpenModel() {
        let panel = NSOpenPanel()
        panel.message = tr("Modell ersetzen", "Replace model")
        panel.allowedContentTypes = ["step", "stp", "3mf", "obj", "glb", "gltf", "stl"].compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, let u = panel.url { open(u) }
    }
    func chooseAndOpenAny() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["step", "stp", "3mf", "obj", "glb", "gltf", "stl", "renderbutler", "rstudio"].compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, let u = panel.url { open(u) }
    }
    func reloadModelFromDisk() {
        guard let u = modelURL, !loading, !finalBusy else { return }
        guard FileManager.default.fileExists(atPath: u.path) else { setStatus(tr("Die Datei \(u.lastPathComponent) liegt nicht mehr am alten Ort.", "The file \(u.lastPathComponent) is no longer in its old location."), error: true); return }
        let keep = projectURL, keepOrigin = modelOrigin, keepEmbed = embed
        let wasDirty = dirty
        let keepName = outName
        pendingProjectState = currentModelState()
        open(u, ask: false)
        projectURL = keep; modelOrigin = keepOrigin; embed = keepEmbed
        outName = keepName
        dirty = wasDirty
    }
    func saveProject(forceAsk: Bool) {
        guard let mu = modelURL, !bodies.isEmpty else { setStatus(tr("Es ist kein Modell geladen.", "No model is loaded."), error: true); return }
        var target = projectURL
        let origin = modelOrigin ?? mu.path
        var choice = embed
        // Fertig aufbereitetes Modell statt Original: öffnet schnell, Zusammengefügtes bleibt zusammen
        let fertig = !loading && pendingMerge.isEmpty && pendingFace == nil && FileManager.default.fileExists(atPath: preparedPath) ? URL(fileURLWithPath: preparedPath) : nil
        let refs = ProjectBundle.references(model: fertig ?? mu, origin: origin, decals: decals, specs: specs, photo: p.bgMode == "photo" ? p.bgPhoto : nil)
        if target == nil || forceAsk {
            let panel = NSSavePanel()
            panel.message = tr("Projekt speichern", "Save project")
            panel.nameFieldStringValue = (projectURL?.deletingPathExtension().lastPathComponent ?? outName) + ".renderbutler"
            if let d = projectURL?.deletingLastPathComponent() ?? Optional(URL(fileURLWithPath: origin).deletingLastPathComponent()) { panel.directoryURL = d }
            let boxes = ProjectBundle.checkboxes(refs, choice)
            panel.accessoryView = boxes.view
            guard panel.runModal() == .OK, var u = panel.url else { return }
            if !["renderbutler", "rstudio"].contains(u.pathExtension.lowercased()) { u.appendPathExtension("renderbutler") }
            target = u
            choice = boxes.choice()
        }
        guard let t = target else { return }
        var state = currentModelState()
        if fertig != nil && choice.model { state.merges = nil; state.faces = nil; state.renames = nil; state.split = false; state.merge = nil }
        let f = ProjectFile(format: 1, modelPath: origin, params: p, state: state, renderPresets: renderPresets, embed: choice)
        do {
            try ProjectBundle.write(f, refs: refs, to: t)
            embed = choice
            // Der Dateiname fürs Rendern folgt dem Projekt, außer er wurde von Hand geändert
            let auto = projectName ?? mu.deletingPathExtension().lastPathComponent
            if outName == auto || outName.isEmpty { outName = t.deletingPathExtension().lastPathComponent }
            projectURL = t
            dirty = false
            noteRecentModel(t)
            setStatus(tr("Gespeichert: \(t.lastPathComponent)", "Saved: \(t.lastPathComponent)"))
        } catch { setStatus(tr("Speichern fehlgeschlagen: \(error.localizedDescription)", "Saving failed: \(error.localizedDescription)"), error: true) }
    }
    /// Das mitgelieferte Beispiel. Es öffnet sich wie ein neues, ungesichertes Projekt, damit niemand die Vorlage in der App überschreibt.
    func openDemo() {
        guard let u = Bundle.main.url(forResource: "Demo", withExtension: "renderbutler") else { setStatus(tr("Das Demo-Projekt fehlt.", "The demo project is missing."), error: true); return }
        openProject(u, demo: true)
    }
    func openProject(_ url: URL, demo: Bool = false) {
        if busyImport() { return }
        guard let (read, folder) = ProjectBundle.read(url) else {
            setStatus(tr("Die Projektdatei lässt sich nicht lesen.", "The project file cannot be read."), error: true); return
        }
        guard mayAbortRender(), confirmDiscard() else { renderAbortOK = false; return }
        cancelFinal(); renderAbortOK = false
        var f = read
        // Aufkleber und Texturen: das Original, sonst die Fassung aus dem Projekt
        func here(_ path: String) -> String {
            if FileManager.default.fileExists(atPath: path) { return path }
            return ProjectBundle.packed(path, f.files, folder) ?? path
        }
        f.state.decals = f.state.decals?.map { var d = $0; d.imagePath = here(d.imagePath); return d }
        f.state.specs = f.state.specs.mapValues { var m = $0; if let t = m.tex { m.tex?.maps = t.maps.mapValues(here) }; return m }
        var mu = URL(fileURLWithPath: f.modelPath)
        var origin: String? = nil
        let inside = ProjectBundle.packed(f.modelPath, f.files, folder)
        if let i = inside, i.hasSuffix(".blend") {        // fertig aufbereitet: direkt nehmen, nichts neu einlesen
            mu = URL(fileURLWithPath: i); origin = f.modelPath
        } else if !FileManager.default.fileExists(atPath: mu.path) {
            if let i = inside { mu = URL(fileURLWithPath: i); origin = f.modelPath }
            else {
                let panel = NSOpenPanel()
                panel.message = tr("„\(mu.lastPathComponent)“ wurde nicht gefunden. Wo liegt das Modell?", "“\(mu.lastPathComponent)” was not found. Where is the model?")
                panel.allowedContentTypes = ["step", "stp", "3mf", "obj", "glb", "gltf", "stl"].compactMap { UTType(filenameExtension: $0) }
                guard panel.runModal() == .OK, let u = panel.url else { return }
                mu = u
            }
        } else if let i = inside, !FileManager.default.contentsEqual(atPath: i, andPath: mu.path) {
            let a = NSAlert()
            a.messageText = tr("Das Modell wurde geändert", "The model has changed")
            a.informativeText = tr("„\(mu.lastPathComponent)“ sieht anders aus als beim Speichern des Projekts.", "“\(mu.lastPathComponent)” looks different from when the project was saved.")
            a.addButton(withTitle: tr("Neuen Stand übernehmen", "Use the new version"))
            a.addButton(withTitle: tr("Gespeicherten behalten", "Keep the saved one"))
            if a.runModal() == .alertSecondButtonReturn { mu = URL(fileURLWithPath: i); origin = f.modelPath }
        }
        f.params.bgPhoto = f.params.bgPhoto.map(here)
        let oldParams = p
        if demo { RenderDemo.name(&f.state) }
        pendingProjectState = f.state
        restoring = true
        p = f.params.nurBibliothek()
        photoImage = nil; photoInfo = ""; photoFocal35 = nil
        loadPhotoPreview()
        // Ältere Projekte mit Softbox-Studio: die Bodenfarbe stand im Studio, jetzt gilt die Bodenfarbe im Reiter Rendern
        if let sf = p.studio?.floor, p.studio?.on == true, p.bgColor.uppercased() == "#FFFFFF", sf.uppercased() != "#FFFFFF" {
            p.bgColor = sf
            if p.bgMode == "color" { p.bgExact = false }
        }
        restoring = false
        open(mu, ask: false)      // gefragt wurde schon
        let apply = { [weak self] in
            guard let self else { return }
            self.modelOrigin = origin
            self.embed = f.embed ?? EmbedChoice()
            self.renderPresets = f.renderPresets ?? []
            self.projectURL = demo ? nil : url
            self.outName = demo ? "Demo-Butler" : url.deletingPathExtension().lastPathComponent
            if !demo { self.noteRecentModel(url) }
            self.dirty = false      // das Einsetzen der gespeicherten Angaben ist keine Änderung
        }
        if importing {      // erst wenn die Umwandlung gelungen ist, gehört die Projektdatei dazu
            afterImport = apply
            let wasDirty = dirty
            importFailed = { [weak self] in self?.p = oldParams; self?.dirty = wasDirty }
        } else if modelURL == mu { apply() }
    }

    /// STEP wird geladen oder umgewandelt: solange nichts anderes öffnen
    var importing = false
    private var afterImport: (() -> Void)?      // Projektangaben, die erst nach gelungener Umwandlung gelten
    private var importFailed: (() -> Void)?
    private func busyImport() -> Bool {
        if importing { setStatus(tr("Bitte warten, die STEP-Datei wird noch verarbeitet.", "Please wait, the STEP file is still being processed."), error: true) }
        return importing
    }
    private func abortImport() {
        importing = false; loading = false; pendingProjectState = nil
        afterImport = nil
        let f = importFailed; importFailed = nil; f?()
    }

    func open(_ url: URL, loadFrom: URL? = nil, ask: Bool = true) {
        freeRotate = false
        let ext = url.pathExtension.lowercased()
        if ext == "renderbutler" || ext == "rstudio" { openProject(url); return }
        if loadFrom == nil && busyImport() { return }
        let prepared = ext == "blend" && url.path.hasPrefix(ProjectBundle.cacheRoot.path)     // nur aus einer Projektdatei
        guard prepared || ["obj", "glb", "gltf", "stl", "step", "stp", "3mf"].contains(ext) else {
            setStatus(tr("Importierbare Formate: STEP, 3MF, OBJ, GLB und STL.", "Supported formats: STEP, 3MF, OBJ, GLB and STL."), error: true); return
        }
        if blenderMissing { setStatus(blenderTooOld ? tr("Blender ist zu alt, nötig ist 4.2 oder neuer.", "Blender is too old, 4.2 or newer is required.") : tr("Blender fehlt in /Applications.", "Blender is missing in /Applications."), error: true); return }
        if loadFrom == nil && ask {
            guard mayAbortRender(), confirmDiscard() else { renderAbortOK = false; return }
            cancelFinal(); renderAbortOK = false
        }
        if ["step", "stp"].contains(ext) && loadFrom == nil {
            convertStep(url); return
        }
        if loadFrom == nil { projectURL = nil; modelOrigin = nil; embed = EmbedChoice() }   // anderes Modell: Speichern fragt neu nach dem Projektnamen
        loadPath = loadFrom?.path
        if !undoReload { clearUndo() }
        if loadFrom == nil { renderPresets = [] }
        if !prepared { noteRecentModel(url) }
        session.stop()
        ready = false; loaded = false
        modelURL = url
        outName = projectName ?? url.deletingPathExtension().lastPathComponent
        bodies = []; selection = []; previewImage = nil; showingFinal = false
        previewBusy = false; finalBusy = false; pendingPreview = false; pendingFinal = false; checkingShadow = false
        loading = true
        setStatus(tr("Lade \(url.lastPathComponent) …", "Loading \(url.lastPathComponent) …"))
        restoring = true
        let restored: ModelState? = pendingProjectState
        pendingProjectState = nil
        if let st = restored {
            specs = st.specs; splitLoose = st.split
            mergeTarget = st.merge ?? 0; mergeDeclined = true
            ori = (st.ori?.count == 9) ? st.ori! : Self.identity
            views = st.views ?? []
            decals = st.decals ?? []
            faceGroups = st.faces ?? []
            hidden = Set(st.hidden ?? [])
            merges = st.merges ?? []
            renames = st.renames ?? [:]
            forcedTold = true
        } else {
            // ein Modell, das du lädst, beginnt immer frisch
            specs = [:]
            splitLoose = false
            mergeTarget = 0; mergeDeclined = false
            ori = Self.identity
            views = []
            decals = []
            faceGroups = []
            hidden = []
            merges = []
            renames = [:]
            forcedTold = false
            var q = p; let d = Params()
            q.yaw = d.yaw; q.el = d.el; q.az = d.az; q.zoom = d.zoom; q.focal = d.focal; q.dof = d.dof; q.ortho = d.ortho
            q.tx = d.tx; q.ty = d.ty; q.tz = d.tz; q.focusOn = d.focusOn; q.fx = d.fx; q.fy = d.fy; q.fz = d.fz
            p = q
        }
        restoring = false
        dirty = false
        startSession(load: true)
    }

    /// Beim ersten STEP-Import: Zusatzbibliothek einmalig laden, danach die Datei öffnen
    private func offerStepSupport(_ url: URL) {
        let a = NSAlert()
        a.messageText = tr("STEP-Unterstützung laden?", "Download STEP support?")
        a.informativeText = tr("Für STEP-Dateien braucht es einmalig eine Zusatzbibliothek (OpenCascade, etwa 220 MB).", "STEP files need a one-time add-on library (OpenCascade, about 220 MB).")
        a.addButton(withTitle: tr("Laden", "Download")); a.addButton(withTitle: tr("Abbrechen", "Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { abortImport(); return }
        loading = true; importing = true
        setStatus(tr("STEP-Unterstützung wird geladen …", "Downloading STEP support …"))
        DispatchQueue.global().async {
            let fehler = StepSupport.install()
            DispatchQueue.main.async {
                self.loading = false
                if let f = fehler { self.abortImport(); self.setStatus(tr("Laden fehlgeschlagen: ", "Download failed: ") + f.prefix(160), error: true) } else { self.convertStep(url) }
            }
        }
    }

    /// STEP lesen und fein in Dreiecke zerlegen (OpenCascade), danach wie ein OBJ laden
    private func convertStep(_ url: URL) {
        importing = true
        guard StepSupport.folder != nil else { offerStepSupport(url); return }
        guard let script = Bundle.main.url(forResource: "step_import", withExtension: "py") else {
            setStatus(tr("step_import.py fehlt in der App.", "step_import.py is missing in the app."), error: true); return
        }
        loading = true
        setStatus(tr("STEP wird umgewandelt (bis 2 Minuten) …", "Converting STEP (up to 2 minutes) …"))
        let dir = workDir + "/step"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let out = dir + "/" + url.deletingPathExtension().lastPathComponent + ".obj"
        DispatchQueue.global().async {
            let r = OnlineCatalog.runPython(script.path, [url.path, out])
            DispatchQueue.main.async {
                self.loading = false
                if r.code == 0, FileManager.default.fileExists(atPath: out) {
                    self.importing = false; self.importFailed = nil
                    self.projectURL = nil; self.modelOrigin = nil; self.embed = EmbedChoice(); self.renderPresets = []
                    self.open(url, loadFrom: URL(fileURLWithPath: out))
                    let f = self.afterImport; self.afterImport = nil; f?()
                } else {
                    self.abortImport()
                    let msg = r.err.split(separator: "\n").last.map(String.init) ?? tr("Umwandlung abgebrochen (Code \(r.code)), Datei vermutlich fehlerhaft", "Conversion aborted (code \(r.code)), the file is probably damaged")
                    self.setStatus(tr("STEP konnte nicht gelesen werden: ", "STEP could not be read: ") + msg, error: true)
                }
            }
        }
    }

    /// Meldung bei über 400 Körpern: Zusammenfassen ist zwingend
    private func tellForcedMerge(before: Int, after: Int) {
        let a = NSAlert()
        a.messageText = tr("Dieses Modell hat \(before) Objekte", "This model has \(before) objects")
        a.informativeText = tr("Höchstens 400 Objekte möglich. Nach Farbe zusammengefasst: \(after).", "At most 400 objects are possible. Grouped by color: \(after).")
        a.addButton(withTitle: "OK")
        a.runModal()
    }

    /// Frage bei über 50 Körpern: nach Farbe zusammenfassen?
    private func askMerge(count: Int) {
        let a = NSAlert()
        a.messageText = tr("Dieses Modell hat \(count) Objekte", "This model has \(count) objects")
        a.informativeText = tr("Nach Farbe zusammenfassen? Jederzeit umkehrbar.", "Group by color? Can be undone at any time.")
        a.addButton(withTitle: tr("Zusammenfassen", "Group"))
        a.addButton(withTitle: tr("Einzeln lassen", "Keep separate"))
        a.showsSuppressionButton = true
        a.suppressionButton?.title = tr("Nicht mehr fragen", "Don’t ask again")
        let r = a.runModal()
        if a.suppressionButton?.state == .on { Self.mergeAskOff = true }
        if r == .alertFirstButtonReturn { mergeBodies(true) } else { mergeDeclined = true }
    }

    func mergeBodies(_ on: Bool) {
        guard modelURL != nil else { return }
        mergeTarget = on ? 40 : 0
        merges = []
        renames = [:]
        if !on { mergeDeclined = true }
        if !faceGroups.isEmpty { restoring = true; faceGroups = []; hidden = []; restoring = false }
        restoring = true; specs = [:]; restoring = false
        session.stop()
        ready = false; loaded = false; loading = true
        previewBusy = false; finalBusy = false; pendingPreview = false; pendingFinal = false; checkingShadow = false   // eine abgebrochene Vorschau darf die nächste nicht blockieren
        bodies = []; selection = []
        setStatus(on ? tr("Objekte werden nach Farbe zusammengefasst …", "Grouping objects by color …") : tr("Alle Objekte werden einzeln geladen …", "Loading all objects separately …"))
        startSession(load: true)
    }

    func reloadSplit() {
        guard modelURL != nil else { return }
        merges = []
        renames = [:]
        if !faceGroups.isEmpty { restoring = true; faceGroups = []; hidden = []; restoring = false; setStatus(tr("Teile geändert, abgetrennte Flächen verworfen.", "Parts changed, separated faces discarded.")) }
        session.stop()
        ready = false; loaded = false; loading = true
        previewBusy = false; finalBusy = false; pendingPreview = false; pendingFinal = false; checkingShadow = false   // eine abgebrochene Vorschau darf die nächste nicht blockieren
        bodies = []; selection = []
        setStatus(tr("Objekte werden getrennt …", "Separating objects …"))
        startSession(load: true)
    }

    private func startSession(load: Bool) {
        guard let script = Bundle.main.url(forResource: "render_server", withExtension: "py") else {
            setStatus(tr("render_server.py fehlt in der App.", "render_server.py is missing in the app."), error: true); return
        }
        session.onLine = { [weak self] line in
            DispatchQueue.main.async { self?.handle(line) }
        }
        session.onExit = { [weak self] code in
            DispatchQueue.main.async {
                guard let self else { return }
                self.previewBusy = false; self.finalBusy = false; self.loading = false; self.ready = false; self.loaded = false
                self.stopProgress(success: false)
                self.setStatus(tr("Blender unerwartet beendet (Code \(code)). Modell neu öffnen.", "Blender quit unexpectedly (code \(code)). Open the model again."), error: true)
            }
        }
        do { try session.start(script: script, cache: cacheDir) } catch {
            setStatus(tr("Blender startet nicht: \(error.localizedDescription)", "Blender won’t start: \(error.localizedDescription)"), error: true)
        }
    }

    private func handle(_ line: String) {
        guard line.hasPrefix("@@") else { return }
        let rest = line.dropFirst(2)
        let tag = rest.prefix { $0 != " " }
        let payload = String(rest.dropFirst(tag.count)).trimmingCharacters(in: .whitespaces)
        switch tag {
        case "READY":
            ready = true
            if let u = modelURL {
                try? FileManager.default.removeItem(atPath: preparedPath)
                session.send(["cmd": "load", "bake": preparedPath, "path": loadPath ?? u.path, "split": splitLoose, "merge_target": mergeTarget, "proxy_dir": workDir + "/proxy", "orient": ori,
                                   "renames": renames,
                                   "merges": merges.map { ["name": $0.name, "parts": $0.parts] as [String: Any] },
                                   "faces": faceGroups.filter { $0.seed.count == 3 }.map { ["body": $0.parent, "point": $0.seed, "name": $0.name, "smooth": $0.smooth, "ring": $0.ring ?? false] as [String: Any] }])
            }
        case "LOADED":
            guard let d = payload.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let arr = j["objects"] as? [[String: Any]] else { return }
            var pm: [ProxyMesh] = []
            for e in (j["proxy"] as? [[String: Any]]) ?? [] {
                if let f = e["file"] as? String, let d = try? Data(contentsOf: URL(fileURLWithPath: f)) {
                    pm.append(ProxyMesh(name: e["name"] as? String ?? "", tris: e["tris"] as? Int ?? 0, data: d))
                }
            }
            proxy = pm; proxyID = UUID(); liveMode = !pm.isEmpty
            sizeMM = j["size_mm"] as? Double ?? sizeMM
            bodies = arr.map { ModelBody(name: $0["name"] as? String ?? "?", tris: $0["tris"] as? Int ?? 0, color: $0["color"] as? String) }
            var s = specs
            for b in bodies where s[b.name] == nil {
                var m = MatSpec()
                m.color = b.color ?? "#8A8A8A"      // bringt das Modell keine Farbe mit: mittelgrau, damit man vor der Vorschau etwas sieht
                s[b.name] = m
            }
            restoring = true; specs = s; restoring = false
            if bodies.count == 1 { selection = [bodies[0].name] } else if selection.isEmpty { selection = Set(bodies.map { $0.name }) }
            loaded = true; loading = false
            for d in decals where d.seed.count == 3 {
                session.send(["cmd": "decal_add", "id": d.id, "body": d.body, "point": d.seed, "local": true])
            }
            mergedFrom = 0; mergeForced = false
            if let m = j["merge"] as? [String: Any], (m["done"] as? Bool) == true {
                mergedFrom = m["before"] as? Int ?? 0; mergeForced = m["forced"] as? Bool ?? false
            }
            if mergedFrom > 0 {
                setStatus(tr("\(mergedFrom) Objekte nach Farbe zusammengefasst zu \(bodies.count). Bunte Teile sind einzeln wählbar, der Rest steckt in „Kleinteile“.", "\(mergedFrom) objects grouped by color into \(bodies.count). Colored parts can be selected individually, the rest is in “Small parts”."))
            } else {
                setStatus(tr("\(bodies.count) \(bodies.count == 1 ? tr("Objekt", "object") : tr("Objekte", "objects")) geladen.", "\(bodies.count) \(bodies.count == 1 ? "object" : "objects") loaded."))
            }
            requestPreview()
            if !Self.isTestRun {
                if mergeForced && !forcedTold {     // nur beim ersten Laden eines Modells, nicht bei Projekten und Neuladen
                    forcedTold = true
                    let before = mergedFrom, after = bodies.count
                    DispatchQueue.main.async { self.tellForcedMerge(before: before, after: after) }
                } else if mergedFrom == 0, bodies.count > 50, !mergeDeclined, !Self.mergeAskOff {
                    let n = bodies.count
                    DispatchQueue.main.async { self.askMerge(count: n) }
                }
            }
        case "SHADOW":
            if let d = payload.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { handleShadowCheck(j) } else { previewBusy = false; startFinal() }
        case "DONE":
            guard let d = payload.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
            let wasFinal = (j["final"] as? Bool) ?? false
            kernelSince = nil
            if !Self.isTestRun { UserDefaults.standard.set(true, forKey: Self.firstPictureKey) }
            if let t = (j["transparent"] as? String) ?? (j["color"] as? String), let data = try? Data(contentsOf: URL(fileURLWithPath: t)) {
                // Ein kleines Endbild (zum Beispiel 100 x 100 Probe) würde als unscharfer Klumpen hochgezogen: dann bleibt die scharfe Vorschau stehen
                let img = NSImage(data: data)
                let small = wasFinal && img.flatMap { i in i.representations.first.map { max($0.pixelsWide, $0.pixelsHigh) < Int(Double(previewWidth) * 0.9) } } == true
                if !small { previewImage = img }
                finalShownInView = !small
            }
            if wasFinal {
                stopProgress(success: true)
                finalBusy = false
                showingFinal = finalShownInView
                liveMode = false
                lastFinal = ["transparent": (j["transparent"] as? String) ?? (j["color"] as? String) ?? "", "white": j["white"] as? String ?? ""]
                setStatus(tr("Fertig nach \(Int(Date().timeIntervalSince(finalStart))) s.", "Done after \(Int(Date().timeIntervalSince(finalStart))) s.") + (((j["edge_cut"] as? Bool) == true) ? tr(" Schatten am Bildrand.", " Shadow touches the image edge.") : ""))
                NSSound(named: "Glass")?.play()
                if let t = lastFinal["transparent"], !t.isEmpty, ProcessInfo.processInfo.environment["RS_NO_RESULT"] == nil {
                    ResultWindow.show(ResultModel(transparent: t, white: nil, name: safeFileName(outName), outDir: outDir))
                }
            } else {
                previewBusy = false
                if inFlightVersion == version && Date().timeIntervalSince(lastGesture) > 0.3 { liveMode = false }
                if !loading && !finalBusy { setStatus(tr("Vorschau aktuell.", "Preview up to date.")) }
            }
            runPending()
        case "ERROR":
            pendingMerge = []
            previewBusy = false; finalBusy = false; checkingShadow = false; loading = false; stopProgress(success: false); pendingDecal = nil
            setStatus(tr("Fehler: \(payload)", "Error: \(payload)"), error: true)
        case "KERNEL":
            kernelSince = payload == "1" ? Date() : nil
        case "MERGED":
            guard let d = payload.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let arr = j["objects"] as? [[String: Any]], !pendingMerge.isEmpty else { return }
            let groups = pendingMerge; pendingMerge = []
            var pm: [ProxyMesh] = []
            for e in (j["proxy"] as? [[String: Any]]) ?? [] {
                if let f = e["file"] as? String, let d = try? Data(contentsOf: URL(fileURLWithPath: f)) {
                    pm.append(ProxyMesh(name: e["name"] as? String ?? "", tris: e["tris"] as? Int ?? 0, data: d))
                }
            }
            restoring = true
            var s = specs
            for g in groups {
                s[g.name] = s[g.parts[0]]      // die Einträge der Einzelteile bleiben für „Wieder trennen“
                merges.append(g)
                if hidden.contains(g.parts[0]) { hidden.subtract(g.parts); hidden.insert(g.name) }
            }
            specs = s
            restoring = false
            proxy = pm; proxyID = UUID(); liveMode = !pm.isEmpty
            bodies = arr.map { ModelBody(name: $0["name"] as? String ?? "?", tris: $0["tris"] as? Int ?? 0, color: $0["color"] as? String) }
            selection = Set(groups.map { $0.name })
            saveModelStateNow()
            let n = groups.reduce(0) { $0 + $1.parts.count }
            setStatus(groups.count == 1 ? tr("\(n) Teile zu einem zusammengefügt. Zurück per Rechtsklick auf das Teil.", "\(n) parts joined into one. Undo by right-clicking the part.") : tr("\(n) Teile zu \(groups.count) zusammengefügt, je Material eines. Zurück per Rechtsklick.", "\(n) parts joined into \(groups.count), one per material. Undo by right-click."))
            changed()
        case "FACES":
            guard let d = payload.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let arr = j["objects"] as? [[String: Any]], var g = pendingFace, (j["name"] as? String) == g.name else { return }
            pendingFace = nil
            var pm: [ProxyMesh] = []
            for e in (j["proxy"] as? [[String: Any]]) ?? [] {
                if let f = e["file"] as? String, let d = try? Data(contentsOf: URL(fileURLWithPath: f)) {
                    pm.append(ProxyMesh(name: e["name"] as? String ?? "", tris: e["tris"] as? Int ?? 0, data: d))
                }
            }
            if let sd = j["seed"] as? [Double], sd.count == 3 { g.seed = sd }
            proxy = pm; proxyID = UUID(); liveMode = !pm.isEmpty
            bodies = arr.map { ModelBody(name: $0["name"] as? String ?? "?", tris: $0["tris"] as? Int ?? 0, color: $0["color"] as? String) }
            restoring = true
            var s = specs
            s[g.name] = s[g.parent] ?? { var m = MatSpec(); m.color = bodies.first(where: { $0.name == g.parent })?.color ?? "#8A8A8A"; return m }()
            specs = s
            faceGroups.append(g)
            restoring = false
            selection = [g.name]
            saveModelStateNow()
            setStatus(tr("„\(g.name)“ abgetrennt.", "“\(g.name)” separated."))
            requestPreview()
        case "DECAL":
            guard let d = payload.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let id = j["id"] as? String else { return }
            func apply(_ x: inout Decal) {
                x.curved = j["curved"] as? Bool ?? false
                x.full = j["full"] as? Bool ?? false
                x.circMM = j["circ_mm"] as? Double ?? 0
                x.widthMM = j["width_mm"] as? Double ?? 0
                x.heightMM = j["height_mm"] as? Double ?? 0
                x.centerU = j["center_u_mm"] as? Double
                x.centerV = j["center_v_mm"] as? Double
                if let s = j["seed_local"] as? [Double], s.count == 3 { x.seed = s }
            }
            restoring = true
            var geaendert = false       // beim Laden werden Aufkleber nur nachgemessen: das ist keine Änderung
            if let i = decals.firstIndex(where: { $0.id == id }) {
                let alt = decals[i].seed; apply(&decals[i])
                geaendert = alt.count != decals[i].seed.count || zip(alt, decals[i].seed).contains { abs($0 - $1) > 0.01 }
            }
            else if var n = pendingDecal, n.id == id {
                apply(&n)
                n.fitToFace()
                decals.append(n)
                pendingDecal = nil
                geaendert = true
            }
            restoring = false
            if geaendert { saveModelStateNow() }
            changed()
        case "PROGRESS":
            renderProgress(Double(payload) ?? 0)
        case "PHASE":
            finalPhase = payload
            if payload == tr("Bild wird geglättet", "Smoothing image") { beginTail() }
        case "REORIENTED":
            guard let d = payload.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
            var pm: [ProxyMesh] = []
            for e in (j["proxy"] as? [[String: Any]]) ?? [] {
                if let f = e["file"] as? String, let d = try? Data(contentsOf: URL(fileURLWithPath: f)) {
                    pm.append(ProxyMesh(name: e["name"] as? String ?? "", tris: e["tris"] as? Int ?? 0, data: d))
                }
            }
            proxy = pm; proxyID = UUID(); liveMode = !pm.isEmpty
            sizeMM = j["size_mm"] as? Double ?? sizeMM
            if keepCam == nil {
                restoring = true
                var q = p; q.tx = 0; q.ty = 0; q.tz = 0; q.zoom = 1; q.focusOn = false; p = q
                restoring = false
            }
            saveModelStateNow()
            if let v = pendingView { pendingView = nil; applyViewParams(v) }
            else { setStatus(tr("Modell neu ausgerichtet.", "Model reoriented.")); changed() }
        case "WARN", "TICK":
            break
        default: break
        }
    }

    // MARK: Rendern

    func changed() {
        guard loaded, !restoring else { return }
        version += 1
        if showingFinal { showingFinal = false }
        previewTask?.cancel()
        previewTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            if Task.isCancelled { return }
            self?.requestPreview()
        }
    }

    private var shadowPad: [Int]? = nil      // Zusatzpixel links, rechts, oben, unten für das nächste Endbild
    private var shadowFade: [Bool]? = nil    // Seiten, an denen der Schatten über die Grenze hinausreicht und weich ausläuft
    /// Bodenfarbe im Softbox-Studio (nil = Studio aus)
    /// Boden-/Hintergrundfarbe aus dem Reiter Rendern (gilt für HDRI-Beleuchtung und Softbox-Studio gleich)
    func applyStudioFloor(_ hex: String) {
        var s = p.studio ?? StudioLight()
        s.floor = hex
        p.studio = s
        p.bgColor = hex
    }
    // MARK: Hintergrundfoto
    @Published var photoImage: NSImage? = nil
    @Published var photoFocal35: Double? = nil
    @Published var photoInfo: String = ""
    @Published var pickingPhotoFocus = false

    var modusVorFoto = Params().bgMode       // dahin geht es zurück, wenn das Foto entfernt wird
    func removePhoto() {
        var q = p
        q.bgMode = modusVorFoto == "photo" ? Params().bgMode : modusVorFoto
        q.bgPhoto = nil; q.bgPhotoBlur = nil; q.bgPhotoTilt = nil; q.bgPhotoFocusY = nil
        p = q
        photoImage = nil; photoInfo = ""; photoFocal35 = nil; pickingPhotoFocus = false
    }

    func choosePhoto() {
        let panel = NSOpenPanel()
        panel.message = tr("Hintergrundfoto wählen", "Choose background photo")
        panel.allowedContentTypes = [.image]
        if panel.runModal() == .OK, let u = panel.url { setPhoto(u) } else if p.bgPhoto == nil && p.bgMode == "photo" { p.bgMode = "transparent" }
    }

    /// Foto übernehmen: Drehung aus den Metadaten anwenden (der Server kennt sie nicht), bei Bedarf als PNG kopieren, Arbeitsfläche auf die Fotogröße setzen
    func setPhoto(_ url: URL) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              var pw = props[kCGImagePropertyPixelWidth] as? Int, var ph = props[kCGImagePropertyPixelHeight] as? Int else {
            setStatus(tr("Das Foto lässt sich nicht lesen.", "The photo cannot be read."), error: true); return
        }
        let orient = props[kCGImagePropertyOrientation] as? Int ?? 1
        if orient >= 5 { swap(&pw, &ph) }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let f35 = (exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.doubleValue ?? 0
        photoFocal35 = f35 > 1 ? f35 : nil
        let longSide = max(pw, ph)
        var usePath = url.path
        var fw = pw, fh = ph
        let okExt = ["jpg", "jpeg", "png", "tif", "tiff"].contains(url.pathExtension.lowercased())
        if orient != 1 || longSide > ImageSize.max || !okExt {
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: min(longSide, ImageSize.max), kCGImageSourceShouldCacheImmediately: true]
            let dir = NSHomeDirectory() + "/Library/Application Support/Render Butler/Fotos"
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let outPath = dir + "/" + url.deletingPathExtension().lastPathComponent + "-" + String(Int(Date().timeIntervalSince1970)) + ".png"
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
                  let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outPath) as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                setStatus(tr("Das Foto lässt sich nicht umwandeln.", "The photo cannot be converted."), error: true); return
            }
            CGImageDestinationAddImage(dest, cg, nil)
            guard CGImageDestinationFinalize(dest) else { setStatus(tr("Das Foto lässt sich nicht umwandeln.", "The photo cannot be converted."), error: true); return }
            usePath = outPath; fw = cg.width; fh = cg.height
        }
        p.bgPhoto = usePath
        p.bgMode = "photo"
        p.bgExact = nil
        p.width = fw; p.height = fh
        let la = lockAspect; lockAspect = la      // Seitenverhältnis der Sperre neu merken
        photoInfo = url.lastPathComponent + ", \(fw) × \(fh) px"
        loadPhotoPreview()
        setStatus(tr("Foto übernommen, Arbeitsfläche \(fw) × \(fh) px.", "Photo applied, canvas \(fw) × \(fh) px."))
    }

    /// Kleine Fassung des Fotos für die Anzeige hinter der Schnellansicht
    func loadPhotoPreview() {
        guard p.bgMode == "photo", let path = p.bgPhoto, FileManager.default.fileExists(atPath: path),
              let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else {
            photoImage = nil
            if p.bgMode == "photo", p.bgPhoto != nil { setStatus(tr("Hintergrundfoto nicht gefunden.", "Background photo not found."), error: true) }
            return
        }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 1600]
        if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) { photoImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)) }
        if photoInfo.isEmpty { photoInfo = (path as NSString).lastPathComponent }
    }

    private func sceneDict(width: Int, height: Int, samples: Int, final: Bool) -> [String: Any] {
        var bodiesJ: [String: Any] = [:]
        for (k, v) in specs {
            var d: [String: Any] = ["preset": v.preset]
            if v.preset == "tex", let t = v.tex {
                d["tex"] = ["id": t.id, "maps": t.maps, "size_m": t.sizeM]
                d["tex_scale"] = v.texScale ?? 1.0
                d["tex_rot"] = v.texRot ?? 0.0
            }
            if let c = v.color { d["color"] = c }
            if let r = v.roughness { d["roughness"] = r }
            if v.extra != nil || v.bump != nil {
                var ex: [String: Any] = v.extra ?? [:]
                if let b = v.bump { ex["bump_kind"] = b }
                d["extra"] = ex
            }
            bodiesJ[k] = d
        }
        var result: [String: Any] = [
            "bodies": bodiesJ,
            "hdri": hdriPath(p.hdriFile), "hdri_rot": p.hdriRot, "hdri_tilt": p.hdriTilt ?? 0, "hdri_height": p.hdriHeight ?? 0, "hdri_scale": p.hdriScale ?? 1.0, "hdri_color": p.hdriColor ?? 1.0, "hdri_soft": p.hdriSoft ?? 0.0, "floor_mirror": p.floorMirror ?? false, "brightness": p.brightness,
            "hidden": hidden.sorted(),
            "shadow": p.shadow, "shadow_rot": p.shadowRot ?? 0, "yaw": p.yaw, "az": p.az, "el": p.el, "zoom": p.zoom,
            "focal": p.focal, "ortho": p.ortho ?? false, "dof": p.dof, "width": width, "height": height,
            "samples": samples, "preview_samples": 12, "crop": false,
            "bg": ["mode": p.bgMode, "color": p.bgColor, "reflect": p.bgReflect, "rough": p.bgRough, "strength": p.bgStrength ?? 1.0, "cove": p.bgCove ?? true, "exact": p.bgExact ?? true, "photo": p.bgMode == "photo" ? (p.bgPhoto ?? "") : "", "blur": p.bgPhotoBlur ?? 0.0, "tilt": p.bgPhotoTilt ?? 0.0, "focus_y": p.bgPhotoFocusY ?? 0.6, "shadow_sat": p.shadowSat ?? 1.0],
            "target": [p.tx, p.ty, p.tz],
            "decals": decals.map { d in
                ["id": d.id, "image": d.imagePath, "mode": d.mode, "pos_u": d.posU, "pos_v": d.posV, "width": d.width,
                 "rot": d.rot, "seam": d.seam, "opacity": d.opacity] as [String: Any]
            },
        ].merging(p.focusOn ? ["focus": [p.fx, p.fy, p.fz]] : [:]) { a, _ in a }
         .merging((p.fill?.on == true && (p.fill?.ev ?? 0) > -20 ? p.fill : nil).map { f in
            var d: [String: Any] = ["on": true, "side": f.side, "height": f.height, "dist": f.dist, "size": f.size, "ev": f.ev, "warm": f.warm]
            if let a = f.aim { d["aim"] = a }
            if let nn = f.normal { d["normal"] = nn }
            return ["fill": d]
         } ?? [:]) { a, _ in a }
         .merging((p.studio?.on == true ? p.studio : nil).map { s in
            var d: [String: Any] = ["on": true, "ambient": s.ambient, "boxes": s.boxes.map { b in
                ["on": b.on, "side": b.side, "height": b.height, "dist": b.dist, "w": b.w, "h": b.h, "ev": b.ev, "color": b.color] as [String: Any] }]
            if let f = s.reflFile, !f.isEmpty { d["refl"] = ["hdri": hdriPath(f), "ev": s.reflEV ?? 0, "rot": s.reflRot ?? 180, "scale": s.reflScale ?? 1.0, "color": s.reflColor ?? 0.0, "tilt": s.reflTilt ?? 0.0, "soft": s.reflSoft ?? 0.0] as [String: Any] }
            return ["studio": d]
         } ?? [:]) { a, _ in a }
        if final, let sp = shadowPad {
            result["pad"] = sp
            if let sf = shadowFade { result["fade"] = sf }
        }
        return result
    }

    func requestPreview() {
        if texLoading { return }     // erst die Textur, danach stößt ihr Eintrag die Vorschau an
        guard loaded, ready, !blenderMissing else { return }
        if previewBusy || finalBusy { pendingPreview = true; return }
        previewBusy = true
        inFlightVersion = version
        counter += 1
        let w = previewWidth
        let h = max(64, min(previewWidth * 3, Int(Double(w) * Double(max(p.height, 1)) / Double(max(p.width, 1)))))
        session.send(["cmd": "render", "mode": "preview", "id": counter,
                      "out": workDir + "/preview.png",
                      "scene": sceneDict(width: w, height: h, samples: 20, final: false)])
    }

    func renderFinal() {
        guard loaded, ready, !checkingShadow, !finalBusy else { return }
        freeRotate = false
        if previewBusy { pendingFinal = true; setStatus(tr("Warte auf die laufende Vorschau …", "Waiting for the running preview …")); return }
        startFinalFlow()
    }

    /// Vor dem Endbild prüfen, ob der Schatten am Bildrand abgeschnitten würde
    @Published var checkingShadow = false
    private func startFinalFlow() {
        pendingFinal = false   // ein weiterer Klick während der Prüfung darf kein zweites Rendern anstoßen
        shadowPad = nil; shadowFade = nil
        if ProcessInfo.processInfo.environment["RS_NO_RESULT"] != nil || p.bgMode == "photo" { startFinal(); return }      // beim Foto wird der Schatten am Fotorand einfach abgeschnitten
        previewBusy = true
        checkingShadow = true
        setStatus(tr("Schatten wird geprüft …", "Checking shadow …"))
        counter += 1
        session.send(["cmd": "shadow_check", "id": counter, "out": workDir + "/shadowcheck",
                      "scene": sceneDict(width: min(max(p.width, 64), ImageSize.max), height: min(max(p.height, 64), ImageSize.max), samples: 8, final: false)])
    }

    private func handleShadowCheck(_ j: [String: Any]) {
        // Steht gerade eine andere Frage auf dem Bildschirm, erst danach weitermachen (sonst liegen zwei übereinander)
        if NSApp.modalWindow != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.handleShadowCheck(j) }
            return
        }
        guard checkingShadow else { return }
        previewBusy = false
        checkingShadow = false
        pendingFinal = false
        let pad = (j["pad"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
        let fade = (j["fade"] as? [Any])?.compactMap { ($0 as? NSNumber)?.boolValue } ?? []
        guard (j["cut"] as? Bool) == true, pad.count == 4 else { startFinal(); return }
        let W = min(max(p.width, 64), ImageSize.max), H = min(max(p.height, 64), ImageSize.max)
        let nw = min(W + pad[0] + pad[1], ImageSize.max), nh = min(H + pad[2] + pad[3], ImageSize.max)
        var sides: [String] = []
        if pad[0] > 0 { sides.append(tr("links", "left")) }
        if pad[1] > 0 { sides.append(tr("rechts", "right")) }
        if pad[2] > 0 { sides.append(tr("oben", "top")) }
        if pad[3] > 0 { sides.append(tr("unten", "bottom")) }
        var fadeSides: [String] = []
        if fade.count == 4 {
            for (i, n) in [tr("links", "left"), tr("rechts", "right"), tr("oben", "top"), tr("unten", "bottom")].enumerated() where fade[i] && pad[i] > 0 { fadeSides.append(n) }
        }
        let a = NSAlert()
        a.messageText = tr("Der Schatten wird am Bildrand abgeschnitten", "The shadow is cut off at the image edge")
        a.informativeText = tr("Betrifft: \(sides.joined(separator: ", ")). Vergrößern von \(W) × \(H) auf \(nw) × \(nh) px? Das Modell bleibt gleich groß.", "Affects: \(sides.joined(separator: ", ")). Enlarge from \(W) × \(H) to \(nw) × \(nh) px? The model keeps its size.") + (fadeSides.isEmpty ? "" : tr(" \(fadeSides.joined(separator: ", ")): Schatten läuft weich aus.", " \(fadeSides.joined(separator: ", ")): shadow fades out softly."))
        a.addButton(withTitle: tr("Arbeitsfläche vergrößern", "Enlarge canvas"))
        a.addButton(withTitle: tr("So lassen", "Leave as is"))
        a.addButton(withTitle: tr("Abbrechen", "Cancel"))
        switch a.runModal() {
        case .alertFirstButtonReturn:
            shadowPad = [min(pad[0], max(ImageSize.max - W, 0)), pad[1], min(pad[2], max(ImageSize.max - H, 0)), pad[3]]
            shadowFade = fade.count == 4 ? fade : nil
            startFinal()
        case .alertSecondButtonReturn: startFinal()
        default:
            setStatus(tr("Rendern abgebrochen.", "Rendering canceled."))
            runPending()
        }
    }

    private func startFinal() {
        let fm = FileManager.default
        // Das Bild entsteht zuerst in einem Zwischenordner und wird erst über "Speichern unter" im Ergebnisfenster gesichert
        let finalDir = workDir + "/final/" + String(Int(Date().timeIntervalSince1970 * 1000))
        try? fm.createDirectory(atPath: finalDir, withIntermediateDirectories: true)
        let name = safeFileName(outName)
        finalBusy = true
        finalStart = Date()
        let fw = min(max(p.width, 64), ImageSize.max) + (shadowPad?[0] ?? 0) + (shadowPad?[1] ?? 0)
        let fh = min(max(p.height, 64), ImageSize.max) + (shadowPad?[2] ?? 0) + (shadowPad?[3] ?? 0)
        beginProgress(width: fw, height: fh)
        counter += 1
        setStatus(tr("Endbild wird berechnet (\(fw) × \(fh), \(p.samples) Samples) …", "Rendering final image (\(fw) × \(fh), \(p.samples) samples) …"))
        session.send(["cmd": "render", "mode": "final", "id": counter,
                      "out": finalDir + "/" + name + ".png",
                      "scene": sceneDict(width: min(max(p.width, 64), ImageSize.max), height: min(max(p.height, 64), ImageSize.max), samples: p.samples, final: true)])
    }

    /// Laufendes Endbild abbrechen: Blender wird beendet und mit demselben Modell und allen Einstellungen neu gestartet
    func cancelFinal() {
        guard rendering else { return }
        let sel = selection
        session.stop()   // gewollter Abbruch: meldet keinen Absturz
        stopProgress(success: false)
        finalBusy = false; previewBusy = false; pendingPreview = false; pendingFinal = false; checkingShadow = false
        ready = false; loaded = false; loading = true
        bodies = []
        selection = sel
        setStatus(tr("Rendern abgebrochen. Blender startet neu.", "Rendering canceled. Blender is restarting."))
        startSession(load: true)
    }

    // MARK: Fortschritt

    private var renderActivity: NSObjectProtocol?
    private var progressStart: (time: Date, value: Double)?    // erste echte Meldung von Blender
    private var renderFraction = 0.0       // zuletzt gemeldeter Anteil der Samples
    private var renderStamp = Date()
    private var renderSeconds = 0.0        // geschätzte Dauer aller Samples
    private var tailSeconds = 0.0          // Glätten, Schatten, Speichern: dabei meldet Blender nichts
    private var tailStart: Date?
    private var progressTimer: Timer?

    private func beginProgress(width: Int, height: Int) {
        tailSeconds = 2.4 * Double(width * height) / 1_000_000      // gemessen: 3000 px etwa 20 s, 10.000 px gut 4 min
        finalProgress = 0; finalPhase = tr("Szene wird vorbereitet", "Preparing scene"); finalEta = ""
        progressStart = nil; renderFraction = 0; renderSeconds = 0; tailStart = nil
        // macOS darf die App beim Rendern nicht drosseln (auch nicht im Hintergrund) und nicht einschlafen
        renderActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: tr("Endbild rendern", "Render final image"))
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickProgress() }
        }
    }
    /// Blender meldet den Anteil der berechneten Samples, bei großen Bildern aber nur in Schüben
    private func renderProgress(_ f: Double) {
        guard finalBusy, f > renderFraction else { return }
        renderFraction = f; renderStamp = Date()
        guard let s = progressStart else { progressStart = (renderStamp, f); return }
        let el = renderStamp.timeIntervalSince(s.time)
        if el > 1.5, f > s.value { renderSeconds = el / (f - s.value) }
    }
    /// Zwischen den Meldungen läuft der Balken mit dem gemessenen Tempo weiter
    private func tickProgress() {
        guard finalBusy, renderSeconds > 0 else { return }
        let all = renderSeconds + tailSeconds
        var done = 0.0
        if let t = tailStart {
            done = renderSeconds + min(Date().timeIntervalSince(t), tailSeconds)
        } else {
            let f = min(renderFraction + Date().timeIntervalSince(renderStamp) / renderSeconds, renderFraction + 0.3, 0.995)
            done = f * renderSeconds
        }
        finalProgress = max(finalProgress, 0.99 * done / all)
        let rest = all - done
        finalEta = rest > 1 ? tr("noch etwa \(Self.dur(rest))", "about \(Self.dur(rest)) left") : tr("noch einen Moment", "just a moment")
    }
    /// Alle Samples sind gerechnet: ab jetzt zählt die Uhr für die stille Schlussphase
    private func beginTail() {
        guard finalBusy, renderFraction >= 0.99, tailStart == nil else { return }
        tailStart = Date()
    }
    private func stopProgress(success: Bool) {
        progressTimer?.invalidate(); progressTimer = nil
        if let a = renderActivity { ProcessInfo.processInfo.endActivity(a); renderActivity = nil }
        if success { finalProgress = 1 } else { finalProgress = 0 }
        finalPhase = ""; finalEta = ""
    }
    static func dur(_ s: Double) -> String {
        let n = Int(s.rounded())
        return n >= 90 ? tr("\(n / 60) Min. \(n % 60) s", "\(n / 60) min \(n % 60) s") : "\(n) s"
    }

    // MARK: Ausrichtung

    static func mul(_ a: [Double], _ b: [Double]) -> [Double] {
        var r = [Double](repeating: 0, count: 9)
        for i in 0..<3 { for j in 0..<3 { for k in 0..<3 { r[i * 3 + j] += a[i * 3 + k] * b[k * 3 + j] } } }
        return r.map { abs($0) < 1e-9 ? 0 : $0 }
    }
    static func rotation(axis: Int, degrees: Double) -> [Double] {
        let a = degrees * .pi / 180, c = cos(a), s = sin(a)
        let cc = abs(c) < 1e-9 ? 0 : c, ss = abs(s) < 1e-9 ? 0 : s
        switch axis {
        case 0: return [1, 0, 0, 0, cc, -ss, 0, ss, cc]
        case 1: return [cc, 0, ss, 0, 1, 0, -ss, 0, cc]
        default: return [cc, -ss, 0, ss, cc, 0, 0, 0, 1]
        }
    }
    var orientedAway: Bool { ori != Self.identity }
    func tilt(axis: Int, degrees: Double) { applyOrientation(Self.mul(Self.rotation(axis: axis, degrees: degrees), ori)) }
    func resetOrientation() { applyOrientation(Self.identity) }
    /// Freie Drehung mit den Ringen: Drehung um eine Modellachse (0 = X, 1 = Y, 2 = Z). false, wenn gerade nicht möglich.
    @discardableResult
    func rotateFree(axis: Int, degrees: Double) -> Bool {
        guard loaded, !finalBusy, abs(degrees) > 0.05 else { return false }
        applyOrientation(Self.mul(Self.rotation(axis: axis, degrees: degrees), ori))
        return true
    }
    /// Dreht das Modell so, dass die Fläche mit dieser Normale (im aktuellen Modellrahmen) nach unten zeigt.
    func laySurfaceDown(worldNormal w: SIMD3<Float>) {
        pickingFace = false
        let nn = simd_normalize(rotZ(w, -p.yaw))
        let down = SIMD3<Float>(0, 0, -1)
        let c = simd_dot(nn, down)
        if c > 0.9999 { setStatus(tr("Diese Fläche liegt bereits auf dem Boden.", "This face is already on the floor.")); return }
        var r: [Double]
        if c < -0.9999 { r = Self.rotation(axis: 0, degrees: 180) }
        else {
            let ax = simd_normalize(simd_cross(nn, down))
            let ang = Double(acos(max(-1, min(1, c))))
            let x = Double(ax.x), y = Double(ax.y), z = Double(ax.z), co = cos(ang), si = sin(ang), t = 1 - co
            r = [co + x * x * t, x * y * t - z * si, x * z * t + y * si,
                 y * x * t + z * si, co + y * y * t, y * z * t - x * si,
                 z * x * t - y * si, z * y * t + x * si, co + z * z * t]
        }
        applyOrientation(Self.mul(r, ori))
    }
    private func applyOrientation(_ m: [Double]) {
        guard loaded, !finalBusy else { return }
        ori = m
        previewTask?.cancel()
        setStatus(tr("Modell wird neu ausgerichtet …", "Reorienting model …"))
        session.send(["cmd": "orient", "matrix": m, "proxy_dir": workDir + "/proxy"])
    }

    // MARK: Einzelne Flächen als eigene Körper

    func startFaceGroup() {
        pickingFaceGroup.toggle()
        if pickingFaceGroup { setStatus(tr("Fläche anklicken, sie wird ein eigenes Objekt.", "Click a face, it becomes its own object.")) }
    }
    func createFaceGroup(world w: SIMD3<Float>, body: String) {
        guard !finalBusy, !loading else { return }
        pickingFaceGroup = false
        var n = faceGroups.filter { $0.parent == body }.count + 1
        var name = tr("\(body) Fläche \(n)", "\(body) face \(n)")
        while bodies.contains(where: { $0.name == name }) { n += 1; name = tr("\(body) Fläche \(n)", "\(body) face \(n)") }
        let l = rotZ(w, -p.yaw)
        pendingFace = FaceGroup(name: name, parent: body, smooth: faceSmooth, ring: faceRing ? true : nil)
        setStatus(tr("Fläche wird abgetrennt …", "Separating face …"))
        session.send(["cmd": "face_add", "name": name, "body": body, "point": [Double(l.x), Double(l.y), Double(l.z)],
                      "smooth": faceSmooth, "ring": faceRing, "proxy_dir": workDir + "/proxy"])
    }
    @Published var renamingPreset: UUID?
    @Published var presetRenameText = ""
    @Published var renamingBody: String?
    @Published var bodyRenameText = ""
    func beginRename(_ name: String) {
        guard bodies.contains(where: { $0.name == name }), !loading, !finalBusy else { return }
        bodyRenameText = name; renamingBody = name
    }
    func commitRename() {
        guard let old = renamingBody else { return }
        renamingBody = nil
        let new = bodyRenameText.trimmingCharacters(in: .whitespaces)
        guard !new.isEmpty, new != old else { return }
        if bodies.contains(where: { $0.name == new }) { setStatus(tr("Diesen Namen gibt es bereits.", "This name already exists."), error: true); return }
        session.send(["cmd": "rename_body", "old": old, "new": new])
        // Flächen und Zusammengefügtes tragen ihren Namen selbst; Objekte aus der Datei merkt sich diese Liste
        if !faceGroups.contains(where: { $0.name == old }) && !merges.contains(where: { $0.name == old }) {
            let datei = renames.first { $0.value == old }?.key ?? old
            renames[datei] = datei == new ? nil : new
        }
        restoring = true
        faceGroups = faceGroups.map { var g = $0; if g.name == old { g.name = new }; if g.parent == old { g.parent = new }; return g }
        decals = decals.map { var d = $0; if d.body == old { d.body = new }; return d }
        var s = specs; s[new] = s[old]; s[old] = nil; specs = s
        if hidden.remove(old) != nil { hidden.insert(new) }
        try? FileManager.default.removeItem(atPath: preparedPath)
        merges = merges.map { var m = $0; if m.name == old { m.name = new }; m.parts = m.parts.map { $0 == old ? new : $0 }; return m }
        // Ein umbenanntes Ganzes beim Neuladen zuletzt zusammenfügen: dann ist sein neuer Name sicher frei
        if let i = merges.firstIndex(where: { $0.name == new }), !merges.contains(where: { $0.parts.contains(new) && $0.name != new }) { merges.append(merges.remove(at: i)) }
        bodies = bodies.map { $0.name == old ? ModelBody(name: new, tris: $0.tris, color: $0.color) : $0 }
        proxy = proxy.map { $0.name == old ? ProxyMesh(name: new, tris: $0.tris, data: $0.data) : $0 }
        proxyID = UUID()
        selection = Set(selection.map { $0 == old ? new : $0 })
        restoring = false
        saveModelStateNow()
        changed()
    }
    // MARK: Gleiches Material auswählen und zusammenfügen

    /// Gleiche Art und sichtbar gleiche Farbe (kleine Abweichungen aus CAD-Dateien zählen nicht)
    func sameMaterial(_ a: MatSpec?, _ b: MatSpec?) -> Bool {
        guard var x = a, var y = b else { return false }
        func rgb(_ h: String?) -> [Int]? {
            guard let h, h.count == 7, let v = Int(h.dropFirst(), radix: 16) else { return nil }
            return [v >> 16, (v >> 8) & 255, v & 255]
        }
        let c = rgb(x.color), d = rgb(y.color)
        x.color = nil; y.color = nil
        guard x == y else { return false }
        if let c, let d { return zip(c, d).allSatisfy { abs($0 - $1) <= 6 } }
        return c == nil && d == nil
    }
    func sameAs(_ name: String) -> [String] {
        let s = specs[name]
        return bodies.map { $0.name }.filter { $0 == name || sameMaterial(s, specs[$0]) }
    }
    /// Zusammenfügbar: gleiches Material, gleich sichtbar, ohne Aufkleber (der würde sonst verrutschen). Der angeklickte Teil steht vorn.
    func mergeCandidates(_ name: String) -> [String] {
        let sticker = Set(decals.map { $0.body })
        if sticker.contains(name) { return [] }
        let aus = hidden.contains(name)
        return [name] + sameAs(name).filter { $0 != name && hidden.contains($0) == aus && !sticker.contains($0) }
    }
    /// Wie viele ursprüngliche Teile stecken in diesem Objekt
    private func leaves(_ name: String) -> Int {
        merges.first { $0.name == name }.map { $0.parts.reduce(0) { $0 + leaves($1) } } ?? 1
    }
    private func mergeGroup(_ parts: [String], taken: inout Set<String>) -> MergeGroup {
        let stamm = parts[0].replacingOccurrences(of: " \\+[0-9]+( \\([0-9]+\\))?$", with: "", options: .regularExpression)
        let zahl = parts.reduce(0) { $0 + leaves($1) } - 1
        var neu = "\(stamm) +\(zahl)", n = 2
        while taken.contains(neu) { neu = "\(stamm) +\(zahl) (\(n))"; n += 1 }
        taken.insert(neu)
        return MergeGroup(name: neu, parts: parts)
    }
    private var takenNames: Set<String> { Set(bodies.map { $0.name }).union(merges.map { $0.name }) }
    /// Je Material eine Gruppe (nur solche mit mindestens zwei Teilen)
    func materialGroups() -> [[String]] {
        var done = Set<String>(), result: [[String]] = []
        for b in bodies where !done.contains(b.name) {
            let parts = mergeCandidates(b.name).filter { !done.contains($0) }
            done.formUnion(parts)
            if parts.count > 1 { result.append(parts) }
        }
        return result
    }
    private func sendMerge(_ groups: [[String]]) {
        guard ready, loaded, !loading, !finalBusy, pendingMerge.isEmpty, !groups.isEmpty else { return }
        var taken = takenNames
        pendingMerge = groups.map { mergeGroup($0, taken: &taken) }
        setStatus(tr("\(groups.reduce(0) { $0 + $1.count }) Teile werden zusammengefügt …", "Joining \(groups.reduce(0) { $0 + $1.count }) parts …"))
        session.send(["cmd": "merge_bodies", "groups": pendingMerge.map { ["name": $0.name, "parts": $0.parts] as [String: Any] }, "proxy_dir": workDir + "/proxy"])
    }
    func mergeSame(_ name: String) {
        let parts = mergeCandidates(name)
        if parts.count > 1 { sendMerge([parts]) }
    }
    /// Die Auswahl, wenn sie sich zusammenfügen lässt (angeklicktes Teil vorn, es gibt das Material vor). Leer, wenn nicht.
    func selectedForMerge(_ name: String) -> [String] {
        guard selection.count > 1, selection.contains(name) else { return [] }
        return [name] + bodies.map { $0.name }.filter { $0 != name && selection.contains($0) }
    }
    /// Mit Aufklebern oder gemischt aus sichtbar und ausgeblendet geht es nicht
    func canMerge(_ parts: [String]) -> Bool {
        let sticker = Set(decals.map { $0.body })
        return parts.count > 1 && !parts.contains(where: sticker.contains) && Set(parts.map { hidden.contains($0) }).count == 1
    }
    func mergeSelected(_ name: String) {
        let parts = selectedForMerge(name)
        if canMerge(parts) { sendMerge([parts]) }
    }
    func mergeAllMaterials() { sendMerge(materialGroups()) }
    func unmergeAll() {
        guard !loading, !finalBusy, !merges.isEmpty else { return }
        let namen = Set(merges.map { $0.name })
        if decals.contains(where: { namen.contains($0.body) }) { setStatus(tr("Erst die Aufkleber auf zusammengefügten Teilen entfernen.", "Remove the stickers on joined parts first."), error: true); return }
        var weg = namen
        var weiter = true
        while weiter {
            weiter = false
            for f in faceGroups where weg.contains(f.parent) && !weg.contains(f.name) { weg.insert(f.name); weiter = true }
        }
        restoring = true
        var s = specs
        for g in merges.reversed() { for p in g.parts { s[p] = s[g.name] }; if hidden.remove(g.name) != nil { hidden.formUnion(g.parts) } }
        let teile = Set(merges.flatMap { $0.parts })
        for w in weg where !teile.contains(w) { s[w] = nil }
        specs = s
        merges = []
        faceGroups.removeAll { weg.contains($0.name) }
        restoring = false
        saveModelStateNow()
        restartModel(tr("Teile werden wieder getrennt …", "Separating parts again …"))
    }
    func unmerge(_ name: String) {
        guard !loading, !finalBusy, let g = merges.first(where: { $0.name == name }) else { return }
        if decals.contains(where: { $0.body == name }) { setStatus(tr("Erst den Aufkleber auf diesem Teil entfernen.", "Remove the sticker on this part first."), error: true); return }
        var weg: Set<String> = [name]
        var weiter = true
        while weiter {
            weiter = false
            for f in faceGroups where weg.contains(f.parent) && !weg.contains(f.name) { weg.insert(f.name); weiter = true }
        }
        restoring = true
        var s = specs
        for p in g.parts { s[p] = s[name] }                   // später geändertes Material bleibt an allen Teilen
        for w in weg where !g.parts.contains(w) { s[w] = nil }      // ein Einzelteil kann so heißen wie das Ganze
        specs = s
        merges.removeAll { $0.name == name }
        faceGroups.removeAll { weg.contains($0.name) }
        decals.removeAll { weg.contains($0.body) }
        if hidden.remove(name) != nil { hidden.formUnion(g.parts) }
        restoring = false
        saveModelStateNow()
        restartModel(tr("Teile werden wieder getrennt …", "Separating parts again …"))
    }

    func removeFaceGroup(_ g: FaceGroup) {
        guard !loading, !finalBusy else { return }
        var gone: Set<String> = [g.name]
        var changedSet = true
        while changedSet {
            changedSet = false
            for f in faceGroups where gone.contains(f.parent) && !gone.contains(f.name) { gone.insert(f.name); changedSet = true }
        }
        restoring = true
        faceGroups.removeAll { gone.contains($0.name) }
        decals.removeAll { gone.contains($0.body) }
        var s = specs
        for n in gone { s[n] = nil }
        specs = s
        restoring = false
        saveModelStateNow()
        restartModel(tr("Fläche wird wieder mit dem Objekt vereint …", "Merging the face back into the object …"))
    }

    /// Modell neu laden, damit eine rückgängig gemachte Teilung oder Zusammenfügung verschwindet
    private func restartModel(_ status: String) {
        pendingMerge = []
        session.stop()
        ready = false; loaded = false; loading = true
        previewBusy = false; finalBusy = false; pendingPreview = false; pendingFinal = false; checkingShadow = false   // eine abgebrochene Vorschau darf die nächste nicht blockieren
        bodies = []; selection = []
        setStatus(status)
        startSession(load: true)
    }

    // MARK: Aufkleber

    func startDecal() {
        pickingDecal.toggle()
        if pickingDecal { pickingFace = false; pickingFocus = false; pickingFaceGroup = false; setStatus(tr("Fläche für den Aufkleber anklicken.", "Click a face for the sticker.")) }
    }
    func createDecal(world w: SIMD3<Float>, body: String, image: URL? = nil) {
        pickingDecal = false
        var imgURL = image
        if imgURL == nil {
            let panel = NSOpenPanel()
            panel.message = tr("Bild für den Aufkleber wählen (PNG, JPG, TIF)", "Choose an image for the sticker (PNG, JPG, TIF)")
            panel.allowedContentTypes = ["png", "jpg", "jpeg", "tif", "tiff"].compactMap { UTType(filenameExtension: $0) }
            if panel.runModal() == .OK { imgURL = panel.url }
        }
        guard let url = imgURL else { setStatus(tr("Kein Bild gewählt.", "No image chosen.")); return }
        let l = rotZ(w, -p.yaw)
        let d = Decal(name: url.deletingPathExtension().lastPathComponent, body: body, imagePath: url.path)
        pendingDecal = d
        setStatus(tr("Fläche wird ausgewertet …", "Analyzing face …"))
        session.send(["cmd": "decal_add", "id": d.id, "body": body, "point": [Double(l.x), Double(l.y), Double(l.z)]])
    }
    func removeDecal(_ d: Decal) {
        session.send(["cmd": "decal_remove", "id": d.id])
        decals.removeAll { $0.id == d.id }
    }
    /// Liest die Bilddatei des Aufklebers ohne Dateiauswahl neu von der Festplatte ein
    func refreshDecalImage(_ d: Decal) {
        guard FileManager.default.fileExists(atPath: d.imagePath) else { setStatus(tr("Die Bilddatei \(d.imagePath) gibt es nicht mehr.", "The image file \(d.imagePath) no longer exists."), error: true); return }
        decalRefresh += 1
        let all = decals
        decals = all
        setStatus(tr("Aufkleber „\(d.name)“ neu von der Festplatte eingelesen.", "Sticker “\(d.name)” reloaded from disk."))
    }
    func replaceImage(_ d: Decal) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["png", "jpg", "jpeg", "tif", "tiff"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url, let i = decals.firstIndex(where: { $0.id == d.id }) else { return }
        decals[i].imagePath = url.path
        decals[i].name = url.deletingPathExtension().lastPathComponent
    }
    nonisolated static func pixelSize(_ path: String) -> (Int, Int)? {
        guard let data = FileManager.default.contents(atPath: path), let rep = NSBitmapImageRep(data: data) else { return nil }
        return (rep.pixelsWide, rep.pixelsHigh)
    }

    // MARK: Benannte Ansichten

    func saveLightPreset() {
        let n = newLightName.trimmingCharacters(in: .whitespaces)
        lightPresets.append(makeLightPreset(n.isEmpty ? tr("Licht \(lightPresets.count + 1)", "Light \(lightPresets.count + 1)") : n))
        newLightName = ""
        setStatus(tr("Licht-Preset gespeichert.", "Light preset saved."))
    }
    func makeLightPreset(_ n: String) -> LightPreset {
        LightPreset(name: n, hdriFile: p.hdriFile, hdriRot: p.hdriRot, hdriScale: p.hdriScale, hdriTilt: p.hdriTilt, hdriHeight: p.hdriHeight, brightness: p.brightness, shadow: p.shadow, shadowRot: p.shadowRot, fill: p.fill, hdriColor: p.hdriColor, studio: p.studio, hdriSoft: p.hdriSoft, floorMirror: p.floorMirror)
    }
    func applyLightPreset(_ l: LightPreset) {
        var q = p
        q.hdriFile = HDRILib.resolve(l.hdriFile); q.hdriRot = l.hdriRot; q.hdriScale = l.hdriScale; q.hdriTilt = l.hdriTilt; q.hdriHeight = l.hdriHeight; q.brightness = l.brightness; q.shadow = l.shadow; q.shadowRot = l.shadowRot; q.fill = l.fill; q.hdriColor = l.hdriColor; q.hdriSoft = l.hdriSoft; q.floorMirror = l.floorMirror; q.studio = l.studio
        if let f = l.studio, f.on, f.floor.uppercased() != "#FFFFFF" { applyStudioFloor(f.floor) }
        p = q.nurBibliothek()
    }
    func makeRenderPreset(_ n: String) -> RenderPreset {
        RenderPreset(name: n, width: p.width, height: p.height, samples: p.samples, crop: p.crop, bgMode: p.bgMode, bgExact: p.bgExact,
                     bgReflect: p.bgReflect, bgRough: p.bgRough, bgCove: p.bgCove, shadowSat: p.shadowSat, bgStrength: p.bgStrength)
    }
    func saveRenderPreset() {
        let n = newRenderName.trimmingCharacters(in: .whitespaces)
        renderPresets.append(makeRenderPreset(n.isEmpty ? "Render \(renderPresets.count + 1)" : n))
        newRenderName = ""
        setStatus(tr("Render-Preset gespeichert.", "Render preset saved."))
    }
    func applyRenderPreset(_ r: RenderPreset) {
        var q = p
        q.width = r.width; q.height = r.height; q.samples = r.samples; q.crop = r.crop; q.bgMode = r.bgMode; q.bgExact = r.bgExact
        q.bgReflect = r.bgReflect; q.bgRough = r.bgRough; q.bgCove = r.bgCove; q.shadowSat = r.shadowSat; q.bgStrength = r.bgStrength
        p = q
        lockRatio = Double(max(q.width, 1)) / Double(max(q.height, 1))
    }
    func saveMatPreset() {
        guard let spec = selectedSpec else { return }
        let n = newMatName.trimmingCharacters(in: .whitespaces)
        matPresets.append(MatPreset(name: n.isEmpty ? "Material \(matPresets.count + 1)" : n, spec: spec))
        newMatName = ""
        setStatus(tr("Unter „Eigene Materialien“ gespeichert.", "Saved under “My materials”."))
    }
    func applyMatPreset(_ m: MatPreset) {
        edit { $0 = m.spec }
    }
    func saveView() {
        let n = newViewName.trimmingCharacters(in: .whitespaces)
        views.append(makeView(named: n.isEmpty ? tr("Ansicht \(views.count + 1)", "View \(views.count + 1)") : n))
        newViewName = ""
        setStatus(tr("Ansicht gespeichert.", "View saved."))
    }
    private func makeView(named n: String) -> SavedView {
        SavedView(name: n, yaw: p.yaw, el: p.el, az: p.az, zoom: p.zoom, focal: p.focal, dof: p.dof,
                  tx: p.tx, ty: p.ty, tz: p.tz, focusOn: p.focusOn, fx: p.fx, fy: p.fy, fz: p.fz, ori: ori)
    }
    func overwriteView(_ v: SavedView) {
        guard let i = views.firstIndex(where: { $0.id == v.id }) else { return }
        var nv = makeView(named: v.name); nv.id = v.id
        views[i] = nv
        setStatus(tr("Ansicht „\(v.name)“ mit der aktuellen überschrieben.", "View “\(v.name)” overwritten with the current one."))
    }
    func deleteView(_ v: SavedView) { views.removeAll { $0.id == v.id } }
    func renameCurrentView() {
        guard let id = renameViewID, let i = views.firstIndex(where: { $0.id == id }) else { return }
        let n = renameText.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty { views[i].name = n }
        renameViewID = nil
    }
    func recallView(_ v: SavedView) {
        guard loaded, !finalBusy else { return }
        if v.ori != ori { pendingView = v; applyOrientation(v.ori); return }
        applyViewParams(v)
    }
    private func applyViewParams(_ v: SavedView) {
        var q = p
        q.yaw = v.yaw; q.el = v.el; q.az = v.az; q.zoom = v.zoom; q.focal = v.focal; q.dof = v.dof
        q.tx = v.tx; q.ty = v.ty; q.tz = v.tz; q.focusOn = v.focusOn; q.fx = v.fx; q.fy = v.fy; q.fz = v.fz
        liveMode = true
        p = q
        setStatus(tr("Ansicht „\(v.name)“ geladen.", "View “\(v.name)” loaded."))
    }

    // MARK: Favoriten

    func toggleFav(mat id: String) { if favMats.contains(id) { favMats.remove(id) } else { favMats.insert(id) } }
    func toggleFav(hdri id: String) { if favHDRIs.contains(id) { favHDRIs.remove(id) } else { favHDRIs.insert(id) } }

    func applyStd(_ m: StdMat) {
        edit { s in
            s.preset = m.preset; s.tex = nil
            s.color = m.color; s.roughness = m.rough
            s.extra = m.extra.isEmpty ? nil : m.extra
            s.bump = m.bump
            s.std = m.id
        }
    }

    private func runPending() {
        if pendingFinal { pendingFinal = false; startFinalFlow(); return }
        if pendingPreview && !finalBusy { pendingPreview = false; requestPreview() }
    }

    func setStatus(_ s: String, error: Bool = false) { status = s; statusIsError = error }

    // Maussteuerung der Schnellansicht
    func orbit(dx: Double, dy: Double) {
        guard dx != 0 || dy != 0 else { return }
        lastGesture = Date(); liveMode = true
        var q = p
        var y = q.yaw + dx * 0.4
        while y > 180 { y -= 360 }
        while y < -180 { y += 360 }
        q.yaw = y
        q.el = min(max(q.el + dy * 0.4, -89), 89)
        p = q
    }
    private var viewAnim: Timer?
    /// Ansicht weich auf neue Werte fahren (Anzeigewürfel, Home)
    func animateView(yaw: Double, az: Double, el: Double) {
        viewAnim?.invalidate()
        let y0 = p.yaw, a0 = p.az, e0 = p.el
        var dy = yaw - y0
        while dy > 180 { dy -= 360 }
        while dy < -180 { dy += 360 }
        var step = 0
        let n = 10
        viewAnim = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { t.invalidate(); return }
                step += 1
                let k = min(Double(step) / Double(n), 1)
                let e = (1 - cos(k * .pi)) / 2
                self.lastGesture = Date(); self.liveMode = true
                var q = self.p
                var y = y0 + dy * e
                while y > 180 { y -= 360 }
                while y < -180 { y += 360 }
                q.yaw = y; q.az = a0 + (az - a0) * e; q.el = e0 + (el - e0) * e
                self.p = q
                if step >= n { t.invalidate() }
            }
        }
    }
    /// Blick aus der Richtung d (im Rahmen des Modells; Vorderseite = -Y), wie beim Anzeigewürfel in CAD-Programmen
    func viewFrom(_ d: SIMD3<Float>) {
        let h = hypot(d.x, d.y)
        let el = max(-89, min(89, Double(atan2(d.z, h)) * 180 / .pi))
        var yaw = p.yaw
        if h > 0.01 {
            yaw = -Double(atan2(d.x, -d.y)) * 180 / .pi
            while yaw > 180 { yaw -= 360 }
            while yaw < -180 { yaw += 360 }
        }
        animateView(yaw: yaw, az: 0, el: el)
    }
    /// Rotation (3x3, zeilenweise), die die Richtung a auf die Richtung b dreht
    static func rotationFromTo(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> [Double] {
        let na = simd_normalize(a), nb = simd_normalize(b)
        let c = simd_dot(na, nb)
        if c > 0.9999 { return identity }
        if c < -0.9999 { return rotation(axis: abs(na.z) > 0.9 ? 0 : 2, degrees: 180) }
        let ax = simd_normalize(simd_cross(na, nb))
        let ang = Double(acos(max(-1, min(1, c))))
        let x = Double(ax.x), y = Double(ax.y), z = Double(ax.z), co = cos(ang), si = sin(ang), t = 1 - co
        return [co + x * x * t, x * y * t - z * si, x * z * t + y * si,
                y * x * t + z * si, co + y * y * t, y * z * t - x * si,
                z * x * t - y * si, z * y * t + x * si, co + z * z * t]
    }
    /// Anzeigewürfel, Rechtsklick: Die angeklickte Seite des Modells soll künftig "Vorne/Hinten/Links/Rechts/Oben/Unten" sein
    func assignFace(_ n: SIMD3<Float>, as target: SIMD3<Float>, name: String) {
        guard loaded, !finalBusy else { return }
        applyOrientation(Self.mul(Self.rotationFromTo(n, target), ori))
        viewFrom(target)       // weiter auf diese Seite schauen
        setStatus(tr("Diese Seite ist jetzt \(name.lowercased()).", "This side is now the \(name.lowercased())."))
    }
    /// Home-Ansicht: standardmäßig isometrisch von vorne rechts oben, oder die vom Nutzer festgelegte (yaw, az, el, zoom)
    var homeValues: [Double] {
        if let a = UserDefaults.standard.array(forKey: "homeView") as? [Double], a.count == 4 { return a }
        return [-45, 0, 35, 1]
    }
    func homeView() {
        let h = homeValues
        var q = p; q.tx = 0; q.ty = 0; q.tz = 0; q.zoom = h[3]; p = q
        animateView(yaw: h[0], az: h[1], el: h[2])
    }
    func setHomeToCurrent() {
        if !Self.isTestRun { UserDefaults.standard.set([p.yaw, p.az, p.el, p.zoom], forKey: "homeView") }
        setStatus(tr("Die aktuelle Ansicht ist jetzt die Home-Ansicht.", "The current view is now the home view."))
    }
    func resetHomeDefault() {
        if !Self.isTestRun { UserDefaults.standard.removeObject(forKey: "homeView") }
        setStatus(tr("Home auf Standard zurückgesetzt.", "Home reset to default."))
    }
    /// Pfeile am Anzeigewürfel: 0 = hoch, 1 = runter, 2 = links, 3 = rechts. Springt auf den nächsten Schritt (90° seitlich, Blickwinkel unten/waagerecht/oben)
    func stepView(_ dir: Int) {
        var yaw = p.yaw, el = p.el
        switch dir {
        case 0: el = [-89.0, 0.0, 89.0].first(where: { $0 > p.el + 0.5 }) ?? 89
        case 1: el = [-89.0, 0.0, 89.0].last(where: { $0 < p.el - 0.5 }) ?? -89
        case 2: yaw = (ceil(p.yaw / 90 - 1e-6) - 1) * 90
        default: yaw = (floor(p.yaw / 90 + 1e-6) + 1) * 90
        }
        animateView(yaw: yaw, az: 0, el: el)
    }
    func zoom(by f: Double) {
        let new = min(max(p.zoom * f, min(0.05, p.zoom)), max(10.0, p.zoom))   // eingetippte Werte außerhalb bleiben
        guard new != p.zoom else { return }
        lastGesture = Date(); liveMode = true
        p.zoom = new
    }
    /// Zoomt so, dass der Punkt unter dem Mauszeiger an derselben Bildstelle bleibt.
    func zoom(by f: Double, shift worldShiftPerUnit: (Double) -> SIMD3<Float>) {
        let old = p.zoom
        let new = min(max(old * f, 0.05), 10.0)
        guard new != old else { return }
        lastGesture = Date(); liveMode = true
        // d(neu) = d(alt) * old / new; Verschiebung des Ziels in Richtung des Mauspunkts
        let sh = worldShiftPerUnit(old / new)
        let l = rotZ(sh, -p.yaw)
        var q = p
        q.zoom = new
        q.tx += Double(l.x); q.ty += Double(l.y); q.tz += Double(l.z)
        p = q
    }
    // Seitenverhältnis-Schloss für Breite und Höhe
    @Published var lockAspect: Bool = (UserDefaults.standard.object(forKey: "lockAspect") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(lockAspect, forKey: "lockAspect"); lockRatio = Double(max(p.width, 1)) / Double(max(p.height, 1)) }
    }
    private var lockRatio: Double = 1
    private func currentLockRatio() -> Double {
        // Verhältnis neu übernehmen, wenn Breite und Höhe von außen verändert wurden (Menü, Projekt laden)
        let expected = Int((Double(p.width) / max(lockRatio, 0.0001)).rounded())
        if lockRatio <= 0 || abs(expected - p.height) > 1 { lockRatio = Double(max(p.width, 1)) / Double(max(p.height, 1)) }
        return lockRatio
    }
    func setWidth(_ w: Int) {
        let r = currentLockRatio()
        setSize(Double(w), lockAspect ? Double(w) / r : Double(p.height), typed: w)
    }
    func setHeight(_ h: Int) {
        let r = currentLockRatio()
        setSize(lockAspect ? Double(h) * r : Double(p.width), Double(h), typed: h)
    }
    /// Bildgröße innerhalb der Grenzen übernehmen; war die Eingabe außerhalb, steht kurz ein Hinweis darunter
    private func setSize(_ w: Double, _ h: Double, typed: Int) {
        let (nw, nh, passte) = ImageSize.fit(w, h, locked: lockAspect)
        var q = p; q.width = nw; q.height = nh; p = q
        guard !passte || typed < ImageSize.min || typed > ImageSize.max else { return }
        let text = tr("Möglich sind 64 bis 20.000 Pixel.", "Possible: 64 to 20,000 pixels.")
        sizeHint = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if self.sizeHint == text { self.sizeHint = "" } }
    }
    func setRatio(_ r: Double) {
        lockRatio = r
        let long = max(p.width, p.height)
        var q = p
        if r >= 1 { q.width = long; q.height = Int((Double(long) / r).rounded()) }
        else { q.height = long; q.width = Int((Double(long) * r).rounded()) }
        p = q
    }
    func setLongEdge(_ l: Int) {
        let m = max(p.width, p.height)
        guard m > 0 else { return }
        var q = p
        q.width = Int((Double(p.width) * Double(l) / Double(m)).rounded())
        q.height = Int((Double(p.height) * Double(l) / Double(m)).rounded())
        p = q
    }
    private func rotZ(_ v: SIMD3<Float>, _ deg: Double) -> SIMD3<Float> {
        let a = Float(deg * .pi / 180), c = cos(a), s = sin(a)
        return SIMD3<Float>(v.x * c - v.y * s, v.x * s + v.y * c, v.z)
    }
    /// Verschiebt die Bildmitte um einen Weltvektor (wird am Modell festgemacht gespeichert)
    func pan(world d: SIMD3<Float>) {
        guard d != SIMD3<Float>(0, 0, 0) else { return }
        lastGesture = Date(); liveMode = true
        let l = rotZ(d, -p.yaw)
        var q = p
        q.tx += Double(l.x); q.ty += Double(l.y); q.tz += Double(l.z)
        p = q
    }
    func setFillAim(world w: SIMD3<Float>, normal n: SIMD3<Float>) {
        let l = rotZ(w, -p.yaw)
        let nl = rotZ(n, -p.yaw)
        var q = p
        var f = q.fill ?? FillLight()
        f.aim = [Double(l.x), Double(l.y), Double(l.z)]
        f.normal = [Double(nl.x), Double(nl.y), Double(nl.z)]
        f.side = 0; f.height = 0      // jetzt Abweichungen vom Spiegelwinkel der Fläche
        f.on = true
        q.fill = f
        pickingFill = false
        p = q
        setStatus(tr("Aufhelllicht zielt jetzt auf diese Stelle.", "The fill light now aims at this spot."))
    }
    func setFocus(world w: SIMD3<Float>) {
        let l = rotZ(w, -p.yaw)
        var q = p
        q.fx = Double(l.x); q.fy = Double(l.y); q.fz = Double(l.z)
        q.focusOn = true
        if q.dof < 0.2 { q.dof = 0.5 }
        pickingFocus = false
        p = q
    }
    /// Die Drehringe ändern die Ansicht nie: Zoom, Verschiebung und Modellgröße bleiben, wie sie sind (mit und ohne Hintergrundfoto)
    func ringViewToggled(_ on: Bool) {}
    /// Den sichtbaren Umriss mittig ins Bild rücken. Verkleinert wird nur, wenn das Modell sonst nicht hineinpasst.
    func centerModel() {
        var q = p; q.tx = 0; q.ty = 0; q.tz = 0
        let a = Double(max(q.width, 1)) / Double(max(q.height, 1))
        if let ls = liveScene {
            ls.rotNode.eulerAngles = SCNVector3(0, 0, CGFloat(q.yaw * .pi / 180))
            ls.rig(p: q, aspect: a)
            if let c = ls.centering(p: q, aspect: a) {
                q.tx = Double(c.shift.x); q.ty = Double(c.shift.y); q.tz = Double(c.shift.z); q.zoom = max(c.zoom, 0.05)
            }
        }
        lastGesture = Date(); liveMode = !proxy.isEmpty
        p = q
    }
    func resetView() { var q = p; let d = Params(); q.yaw = d.yaw; q.az = d.az; q.el = d.el; q.zoom = d.zoom; q.tx = d.tx; q.ty = d.ty; q.tz = d.tz; p = q }
    func swapSize() { lockRatio = Double(max(p.height, 1)) / Double(max(p.width, 1)); var q = p; q.width = p.height; q.height = p.width; p = q }

    func shutdown() { session.stop() }

    // MARK: Material-Bearbeitung der Auswahl

    var selectedSpec: MatSpec? {
        guard let f = bodies.first(where: { selection.contains($0.name) }) else { return nil }
        return specs[f.name]
    }
    func edit(_ f: (inout MatSpec) -> Void) {
        var s = specs
        for n in selection {
            var m = s[n] ?? MatSpec()
            let old = m
            f(&m)
            if paintPresets.contains(old.preset) && !paintPresets.contains(m.preset), let c = old.color { m.kept = c }
            s[n] = m
        }
        specs = s
    }
    /// Welche Farbe das Teil bekommt, wenn man diese Kugel anklickt. Kugel und Klick rechnen gleich.
    func colorAfter(_ m: MatSpec, _ id: String) -> String? {
        let pr = preset(id)
        let custom = quickMats[id]?.color.flatMap { $0.uppercased() == pr.defaultColor.uppercased() ? nil : $0 }   // selbst geänderte Kugel
        if !pr.colorable { return custom }
        if let c = custom { return c }
        if paintPresets.contains(id) && !paintPresets.contains(m.preset), let k = m.kept { return k }
        if preset(m.preset).colorable, let c = m.color { return c }
        return pr.defaultColor
    }

    func setPreset(_ id: String) {
        edit { m in
            let c = colorAfter(m, id)
            m.preset = id
            m.tex = nil
            m.roughness = nil
            m.extra = nil; m.bump = nil; m.std = nil
            m.color = c
            if let o = quickMats[id] {      // selbst geänderte Kugel
                m.roughness = o.roughness; m.extra = o.extra; m.bump = o.bump
            }
        }
    }
}

// MARK: - Oberfläche

/// Auswahlknöpfe nebeneinander, die sich jeder Breite anpassen (der System-Segmentknopf hat bei vier langen Beschriftungen eine Mindestbreite von etwa 410 pt und ließ die Spalte beim Einstellen springen)
struct FlexSegments<T: Hashable>: View {
    let options: [(T, String)]
    @Binding var selection: T
    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, o in
                Button { selection = o.0 } label: {
                    Text(o.1).font(.callout).lineLimit(1).minimumScaleFactor(0.6)
                        .frame(maxWidth: .infinity, minHeight: 22)
                        .background(RoundedRectangle(cornerRadius: 6).fill(selection == o.0 ? Color.accentColor : Color.clear))
                        .foregroundStyle(selection == o.0 ? Color.white : Color.primary)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.08)))
        .frame(maxWidth: .infinity)
    }
}

/// Fängt den Doppelklick auf einem Regler ab. SwiftUI-Gesten kommen beim Regler nicht durch, darum direkt am Fenster.
struct DoubleClickCatcher: NSViewRepresentable {
    let action: () -> Void
    final class Catcher: NSView {
        var action: (() -> Void)?
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }   // normale Klicks gehen an den Regler
        private func stop() { if let m = monitor { NSEvent.removeMonitor(m); monitor = nil } }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
                guard let self = self, let a = self.action, e.clickCount == 2, e.window === self.window,
                      !self.isHiddenOrHasHiddenAncestor else { return e }
                let p = self.convert(e.locationInWindow, from: nil)
                // bounds: nur der eigene Regler (visibleRect reicht über ihn hinaus), visibleRect: nicht weggerollt
                guard self.bounds.contains(p), self.visibleRect.contains(p) else { return e }
                a()
                return nil
            }
        }
        deinit { stop() }
    }
    func makeNSView(context: Context) -> Catcher { let v = Catcher(); v.action = context.environment.isEnabled ? action : nil; return v }
    func updateNSView(_ v: Catcher, context: Context) { v.action = context.environment.isEnabled ? action : nil }
}

extension View {
    func onDoubleClickReset(_ action: @escaping () -> Void) -> some View { overlay(DoubleClickCatcher(action: action)) }
}

/// Leuchtkraft in Prozent <-> Stärke im Renderer: quadratisch, damit kleine Werte fein einstellbar sind (50 % = 1, 100 % = 4)
func glowPercent(_ v: Double) -> Double { 100 * (max(v, 0) / 16).squareRoot() }
func glowStrength(_ p: Double) -> Double { p < 0.5 ? 0 : 16 * (p / 100) * (p / 100) }

struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var typed: ClosedRange<Double>? = nil   // per Tastatur darf es über den Regler hinausgehen
    var format: String = "%.0f"
    var unit: String = ""
    var display: ((Double) -> String)? = nil
    var log2Scale = false            // Regler läuft in Verdopplungen, getippt wird der Faktor
    var typeScale: Double? = nil     // Anzeige in Worten, getippt wird in Prozent
    var snapStep: Double? = nil      // rastet in diesen Schritten ein (zum Beispiel 45 Grad), dazwischen frei
    var standard: Double? = nil      // Doppelklick auf den Regler setzt diesen Wert
    var snapZero = true              // nahe null auf genau 0 einrasten
    var onReset: (() -> Void)? = nil // oder führt das hier aus (wenn "Standard" kein fester Wert ist)
    var curve: Double = 1            // größer 1: unten fein, oben grob (nur für Bereiche ab 0, Schritte von 0,01)
    final class Edit: ObservableObject { @Published var editing = false; @Published var text = ""; @Published var hint = "" }
    @StateObject private var ed = Edit()
    @FocusState private var focused: Bool

    /// Nahe an Null rastet der Regler auf genau 0 ein (nur wenn 0 im Bereich liegt)
    private var snapped: Binding<Double> {
        Binding(get: { min(max(value, range.lowerBound), range.upperBound) }, set: { v in
            let span = range.upperBound - range.lowerBound
            if let st = snapStep {
                let n = (v / st).rounded() * st
                value = abs(v - n) <= st * 0.1 ? min(max(n, range.lowerBound), range.upperBound) : v
                return
            }
            if snapZero, range.contains(0), abs(v) < span * 0.025 { value = 0 } else { value = v }
        })
    }
    /// Reglerstellung 0...1 bei ungleichmäßiger Teilung
    private var curved: Binding<Double> {
        Binding(get: { pow(min(max(value / range.upperBound, 0), 1), 1 / curve) },
                set: { x in value = (range.upperBound * pow(x, curve) * 100).rounded() / 100 })
    }
    private func commit() {
        ed.editing = false
        if let hinweis = eingabe(ed.text) { melde(hinweis) }
    }
    /// Getippten Text übernehmen; gibt den Hinweis zurück, falls die Eingabe so nicht geht
    func eingabe(_ text: String) -> String? {
        let t = text.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: CharacterSet(charactersIn: "×x%° ").union(.whitespaces))
        let grenze = typed ?? range
        guard var d = Double(t.replacingOccurrences(of: unit.trimmingCharacters(in: .whitespaces), with: "").trimmingCharacters(in: .whitespaces)), d.isFinite else {
            return t.isEmpty ? nil : tr("Bitte eine Zahl eingeben.", "Please enter a number.")
        }
        // Winkel rund um den Kreis: 400 Grad sind 40 Grad, das braucht keinen Hinweis
        if unit == "°", grenze.upperBound - grenze.lowerBound >= 360, !grenze.contains(d) { d = wrap180(d) }
        // die Grenzen so, wie sie angezeigt werden: nach innen auf zwei Stellen gerundet, damit sie selbst gültig sind
        func anzeige(_ x: Double) -> Double { log2Scale ? pow(2, x) : x * (typeScale ?? 1) }
        let unten = (anzeige(grenze.lowerBound) * 100 - 1e-6).rounded(.up) / 100
        let oben = (anzeige(grenze.upperBound) * 100 + 1e-6).rounded(.down) / 100
        // nicht "value" zurücklesen: manche Bindungen zeigen bis zum nächsten Neuzeichnen noch den alten Stand
        let v = log2Scale ? (d > 0 ? log2(d) : -Double.infinity) : d / (typeScale ?? 1)
        value = min(max(v, grenze.lowerBound), grenze.upperBound)
        if d >= unten - 1e-9 && d <= oben + 1e-9 { return nil }
        func zahl(_ x: Double) -> String { String(format: "%g", x + 0.0).replacingOccurrences(of: ".", with: ",") }
        let einheit = log2Scale ? "×" : ((typeScale ?? 1) != 1 ? " %" : unit)
        return tr("Möglich sind \(zahl(unten)) bis \(zahl(oben))\(einheit).", "Possible: \(zahl(unten)) to \(zahl(oben))\(einheit).")
    }
    private func melde(_ text: String) {
        ed.hint = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if ed.hint == text { ed.hint = "" } }
    }
    private var typable: Bool { display == nil || log2Scale || typeScale != nil }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.callout)
                Spacer()
                if ed.editing {
                    TextField("", text: $ed.text)
                        .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                        .frame(width: 70).font(.callout.monospacedDigit())
                        .focused($focused)
                        .onSubmit { commit() }
                        .onExitCommand { ed.editing = false }
                        .onChange(of: focused) { f in if !f { ed.editing = false } }
                } else {
                    Text(display?(value) ?? (String(format: format, value) + unit)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        .onTapGesture(count: 2) {
                            guard typable else { return }
                            ed.text = log2Scale ? String(format: "%.2f", pow(2, value)) : (typeScale.map { String(format: "%.0f", value * $0) } ?? String(format: format, value))
                            ed.editing = true
                            DispatchQueue.main.async { focused = true }
                        }
                        .help(typable ? tr("Doppelklick: Wert eintippen", "Double-click: type a value") : "")
                }
            }
            Slider(value: curve == 1 ? snapped : curved, in: curve == 1 ? range : 0...1)
                .onDoubleClickReset { if let r = onReset { r() } else if let s = standard { value = min(max(s, range.lowerBound), range.upperBound) } }
            if !ed.hint.isEmpty { Text(ed.hint).font(.caption).foregroundStyle(.orange) }
        }
    }
}

/// Bereich der rechten Seitenleiste, per Klick auf die Überschrift auf- und zuklappbar (Zustand wird gemerkt)
struct Card<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    init(title: String, id: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title.uppercased()).font(.system(size: 11, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Karte mit Symbol und Überschrift; mit "open" lässt sie sich einklappen
struct Box<Content: View>: View {
    let title: String
    let icon: String
    var open: Binding<Bool>? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: icon).foregroundStyle(.secondary).frame(width: 18)
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer()
                if let o = open { Image(systemName: o.wrappedValue ? "chevron.down" : "chevron.right").font(.caption).foregroundStyle(.secondary) }
            }
            .contentShape(Rectangle())
            .onTapGesture { open?.wrappedValue.toggle() }
            if open?.wrappedValue ?? true { content }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.1), lineWidth: 0.5))
    }
}

struct Checker: View {
    var body: some View {
        Canvas { ctx, size in
            let s: CGFloat = 14
            for y in 0..<Int(size.height / s) + 1 {
                for x in 0..<Int(size.width / s) + 1 {
                    let dark = (x + y) % 2 == 0
                    ctx.fill(Path(CGRect(x: CGFloat(x) * s, y: CGFloat(y) * s, width: s, height: s)),
                             with: .color(dark ? Color(white: 0.82) : Color(white: 0.95)))
                }
            }
        }
    }
}

// MARK: - Schnellansicht (SceneKit)

final class LiveScene {
    let scene = SCNScene()
    let camNode = SCNNode()
    let rotNode = SCNNode()
    let modelRoot = SCNNode()      // trägt die Körper; wird beim Drehen mit den Ringen vorläufig gedreht
    let blob = SCNNode()
    var nodes: [String: SCNNode] = [:]
    var corners: [SIMD3<Float>] = []
    var dimZ: Float = 0.3
    var footprint: Float = 1
    var contactCenter = SIMD2<Float>(0, 0)
    var contactHalf = SIMD2<Float>(0.5, 0.5)
    var proxyKey = ""
    var envKey = ""
    static let metals: Set<String> = ["copper", "brass", "gold", "aluminium", "silver", "brushed", "brushed_alu", "steel", "chrome", "black_anodized", "iron", "galvanized", "blasted_steel", "blasted_alu"]

    init() {
        let cam = SCNCamera()
        cam.zNear = 0.01; cam.zFar = 500
        cam.projectionDirection = .vertical
        camNode.camera = cam
        scene.rootNode.addChildNode(camNode)
        scene.rootNode.addChildNode(rotNode)
        rotNode.addChildNode(modelRoot)
        let plane = SCNPlane(width: 1, height: 1)
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = LiveScene.blobImage()
        m.writesToDepthBuffer = false
        m.isDoubleSided = true
        plane.materials = [m]
        blob.geometry = plane
        blob.position = SCNVector3(0, 0, 0.0004)
        blob.renderingOrder = -10
        blob.categoryBitMask = 4        // Schattenfläche wird bei Klick und Treffersuche ignoriert
        scene.rootNode.addChildNode(blob)
        scene.background.contents = NSColor.clear
        let amb = SCNNode(); amb.light = SCNLight(); amb.light?.type = .ambient; amb.light?.intensity = 650
        scene.rootNode.addChildNode(amb)
        let key = SCNNode(); key.light = SCNLight(); key.light?.type = .directional; key.light?.intensity = 1100
        key.eulerAngles = SCNVector3(-0.9, 0.0, 0.6)
        key.look(at: SCNVector3(0, 0, 0), up: SCNVector3(0, 0, 1), localFront: SCNVector3(0, 0, -1))
        key.position = SCNVector3(1.5, -1.5, 3)
        key.look(at: SCNVector3(0, 0, 0), up: SCNVector3(0, 0, 1), localFront: SCNVector3(0, 0, -1))
        scene.rootNode.addChildNode(key)
    }

    static func blobImage() -> NSImage {
        let s = 256
        let img = NSImage(size: NSSize(width: s, height: s))
        img.lockFocus()
        NSGradient(colors: [NSColor(white: 0, alpha: 0.5), NSColor(white: 0, alpha: 0.22), NSColor(white: 0, alpha: 0)],
                   atLocations: [0, 0.45, 1], colorSpace: .sRGB)!
            .draw(in: NSBezierPath(ovalIn: NSRect(x: 0, y: 0, width: s, height: s)), relativeCenterPosition: .zero)
        img.unlockFocus()
        return img
    }

    // MARK: Fläche unter dem Mauszeiger hervorheben (für "Fläche auf den Boden legen")
    var posArrays: [String: [SIMD3<Float>]] = [:]
    var topo: [String: [[Int32]]] = [:]
    private var hlNode: SCNNode?
    private var hlName = ""
    private var hlSet = Set<Int32>()
    private var hlSticker = false
    private var hlSmooth = false
    private var hlRing = false

    // MARK: Drehringe (X rot, Y grün, Z blau) zum freien Ausrichten
    private var ringsNode: SCNNode?
    private var ringsKey = ""
    var ringR: Float = 0.5
    var ringCenter = SIMD3<Float>(0, 0, 0.15)
    func setRings(visible: Bool) {
        guard visible, !nodes.isEmpty else { ringsNode?.isHidden = true; return }
        let R = max(footprint, dimZ) * 0.375      // Durchmesser der Ringe = 75 % der Modellgröße: sie bleiben im Bild, die Ansicht muss sich nie ändern
        let c = SIMD3<Float>(0, 0, dimZ * 0.5)
        let key = String(format: "%.4f|%.4f", R, dimZ)
        if key != ringsKey || ringsNode == nil {
            ringsNode?.removeFromParentNode()
            let root = SCNNode()
            root.simdPosition = c
            let cols: [NSColor] = [NSColor(calibratedRed: 1.0, green: 0.2, blue: 0.2, alpha: 1),
                                   NSColor(calibratedRed: 0.1, green: 0.85, blue: 0.2, alpha: 1),
                                   NSColor(calibratedRed: 0.25, green: 0.5, blue: 1.0, alpha: 1)]
            for ax in 0..<3 {
                let t = SCNTorus(ringRadius: CGFloat(R), pipeRadius: CGFloat(R * 0.022))
                t.ringSegmentCount = 72; t.pipeSegmentCount = 10
                let m = SCNMaterial(); m.lightingModel = .constant; m.diffuse.contents = cols[ax]
                m.readsFromDepthBuffer = false; m.writesToDepthBuffer = false
                t.materials = [m]
                let n = SCNNode(geometry: t)
                n.renderingOrder = 100
                n.categoryBitMask = 8
                // SCNTorus liegt in der XZ-Ebene (Achse = Y)
                if ax == 0 { n.eulerAngles = SCNVector3(0, 0, CGFloat.pi / 2) }
                if ax == 2 { n.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0) }
                // Doppelpfeile in beide Drehrichtungen, zwei gegenüberliegende Stellen je Ring (weg von den Kreuzungspunkten)
                for th in [Float.pi / 4, Float.pi / 4 + Float.pi] {
                    let tan = SIMD3<Float>(-sin(th), 0, cos(th))
                    let pos = SIMD3<Float>(cos(th), 0, sin(th)) * Float(R)
                    for dir: Float in [1, -1] {
                        let cone = SCNCone(topRadius: 0, bottomRadius: CGFloat(R * 0.06), height: CGFloat(R * 0.15))
                        cone.materials = [m]
                        let cn = SCNNode(geometry: cone)
                        cn.renderingOrder = 101
                        cn.categoryBitMask = 8
                        cn.simdPosition = pos + tan * (dir * Float(R) * 0.20)
                        cn.simdOrientation = simd_quatf(from: SIMD3<Float>(0, 1, 0), to: tan * dir)
                        n.addChildNode(cn)
                    }
                }
                root.addChildNode(n)
            }
            // Verschiebe-Pfeile: je Achse zwei Pfeile außerhalb der Ringe (nach links/rechts, oben/unten, vorne/hinten)
            for ax in 0..<3 {
                for sign: Float in [1, -1] {
                    let m = SCNMaterial(); m.lightingModel = .constant; m.diffuse.contents = cols[ax]
                    m.readsFromDepthBuffer = false; m.writesToDepthBuffer = false
                    let holder = SCNNode()
                    let r0 = R * 1.05, r1 = R * 1.42, r2 = R * 1.66
                    let shaft = SCNCylinder(radius: CGFloat(R * 0.032), height: CGFloat(r1 - r0)); shaft.materials = [m]
                    let sn = SCNNode(geometry: shaft); sn.position = SCNVector3(0, CGFloat((r0 + r1) / 2), 0); sn.renderingOrder = 102; sn.categoryBitMask = 8
                    let cone = SCNCone(topRadius: 0, bottomRadius: CGFloat(R * 0.1), height: CGFloat(r2 - r1)); cone.materials = [m]
                    let cn = SCNNode(geometry: cone); cn.position = SCNVector3(0, CGFloat((r1 + r2) / 2), 0); cn.renderingOrder = 102; cn.categoryBitMask = 8
                    holder.addChildNode(sn); holder.addChildNode(cn)
                    let dir: SIMD3<Float> = (ax == 0 ? SIMD3<Float>(1, 0, 0) : (ax == 1 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(0, 0, 1))) * sign
                    if dir.y < -0.99 { holder.eulerAngles = SCNVector3(CGFloat.pi, 0, 0) }
                    else { holder.simdOrientation = simd_quatf(from: SIMD3<Float>(0, 1, 0), to: dir) }
                    root.addChildNode(holder)
                }
            }
            rotNode.addChildNode(root)
            ringsNode = root; ringsKey = key
        }
        ringR = R; ringCenter = c
        ringsNode?.isHidden = false
    }
    private var ringAxis = -1
    private var ringStartAngle: Float = 0
    private var ringAngle: Double = 0
    /// Achse in Weltkoordinaten (die Ringe hängen an rotNode, das um Z gedreht ist)
    private func ringAxisLocal(_ ax: Int) -> SIMD3<Float> {
        ax == 0 ? SIMD3<Float>(1, 0, 0) : (ax == 1 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(0, 0, 1))
    }
    private func ringAxisWorld(_ ax: Int) -> SIMD3<Float> {
        let y = Float(rotNode.eulerAngles.z)
        let a = ringAxisLocal(ax)
        return SIMD3<Float>(a.x * cos(y) - a.y * sin(y), a.x * sin(y) + a.y * cos(y), a.z)
    }
    private func ringBasis(_ a: SIMD3<Float>) -> (SIMD3<Float>, SIMD3<Float>) {
        let h: SIMD3<Float> = abs(a.z) < 0.9 ? SIMD3<Float>(0, 0, 1) : SIMD3<Float>(1, 0, 0)
        let e1 = simd_normalize(simd_cross(a, h)), e2 = simd_cross(a, e1)
        return (e1, e2)
    }
    private func planeHit(_ p0: SIMD3<Float>, _ p1: SIMD3<Float>, normal a: SIMD3<Float>) -> SIMD3<Float>? {
        let d = p1 - p0
        let den = simd_dot(d, a)
        if abs(den) < 1e-6 { return nil }
        let t = simd_dot(ringCenter - p0, a) / den
        return p0 + d * t
    }
    private func angleOf(_ q: SIMD3<Float>, axis a: SIMD3<Float>) -> Float {
        let (e1, e2) = ringBasis(a)
        let v = q - ringCenter
        return atan2(simd_dot(v, e2), simd_dot(v, e1))
    }
    /// Maus gedrückt: trifft sie einen Ring? (p0/p1 = Strahl durch den Mauspunkt, nah/fern)
    func ringDown(p0: SIMD3<Float>, p1: SIMD3<Float>) -> Bool {
        guard ringsNode?.isHidden == false else { return false }
        var best = -1; var bestD = Float.infinity
        for ax in 0..<3 {
            let a = ringAxisWorld(ax)
            guard let q = planeHit(p0, p1, normal: a) else { continue }
            let off = abs(simd_length(q - ringCenter) - ringR)
            // Strahl möglichst nah am Ring: Abstand Punkt zum Ring in der Ebene, bei schrägem Blick großzügiger
            if off < ringR * 0.10 && off < bestD { best = ax; bestD = off }
        }
        if best < 0 {
            // kein Ring getroffen: ein Verschiebe-Pfeil?
            var bestA = -1; var bestDist = Float.infinity
            let d = p1 - p0
            for ax in 0..<3 {
                let a = ringAxisWorld(ax)
                guard let s = axisParam(a, p0, d) else { continue }
                for sign: Float in [1, -1] {
                    let sc = min(max(s * sign, ringR * 1.05), ringR * 1.66) * sign
                    let pt = ringCenter + a * sc
                    let t = simd_dot(d, pt - p0) / max(simd_dot(d, d), 1e-9)
                    let dist = simd_length(pt - (p0 + d * t))
                    if dist < ringR * 0.12 && dist < bestDist { bestA = ax; bestDist = dist }
                }
            }
            if bestA >= 0, let s0 = axisParam(ringAxisWorld(bestA), p0, d) {
                moveAxis = bestA; moveStartS = s0; moveDelta = 0
                return true
            }
            return false
        }
        guard let q = planeHit(p0, p1, normal: ringAxisWorld(best)) else { return false }
        ringAxis = best; ringStartAngle = angleOf(q, axis: ringAxisWorld(best)); ringAngle = 0; ringDeg = 0
        return true
    }
    /// Maus gezogen: Ringdrehung vorläufig am Modell anzeigen; liefert (Achse, Grad)
    private var moveAxis = -1
    private var moveStartS: Float = 0
    private var moveDelta: Float = 0
    var moveActive: Bool { moveAxis >= 0 }
    /// Punkt auf der Achse (durch den Ringmittelpunkt), der dem Mausstrahl am nächsten liegt (Abstand vom Mittelpunkt)
    private func axisParam(_ a: SIMD3<Float>, _ p0: SIMD3<Float>, _ d: SIMD3<Float>) -> Float? {
        let w0 = ringCenter - p0
        let B = simd_dot(a, d), C = simd_dot(d, d), D = simd_dot(a, w0), E = simd_dot(d, w0)
        let den = B * B - C
        if abs(den) < 1e-9 { return nil }
        let t = (D * B - E) / den
        return t * B - D
    }
    /// Maus losgelassen nach dem Ziehen eines Pfeils: Verschiebung in Weltkoordinaten (oder nil)
    func moveUp() -> SIMD3<Float>? {
        defer { moveAxis = -1 }
        guard moveAxis >= 0 else { return nil }
        return abs(moveDelta) < 1e-5 ? nil : ringAxisWorld(moveAxis) * moveDelta
    }
    func ringDrag(p0: SIMD3<Float>, p1: SIMD3<Float>, snap: Bool) -> (Int, Double)? {
        if moveAxis >= 0 {
            let a = ringAxisWorld(moveAxis)
            if let s = axisParam(a, p0, p1 - p0) {
                moveDelta = s - moveStartS
                var t = matrix_identity_float4x4
                t.columns.3 = SIMD4<Float>(ringAxisLocal(moveAxis) * moveDelta, 1)     // modelRoot hängt am gedrehten rotNode: hier die Achse ohne Drehung
                modelRoot.simdTransform = t
            }
            return nil
        }
        guard ringAxis >= 0, let q = planeHit(p0, p1, normal: ringAxisWorld(ringAxis)) else { return nil }
        var d = angleOf(q, axis: ringAxisWorld(ringAxis)) - ringStartAngle
        while d > .pi { d -= 2 * .pi }
        while d < -.pi { d += 2 * .pi }
        // fortlaufend mitzählen, damit mehrere Umdrehungen und Sprünge über ±180° sauber bleiben
        let prev = ringAngle
        var diff = Double(d) - prev.truncatingRemainder(dividingBy: 2 * .pi)
        while diff > .pi { diff -= 2 * .pi }
        while diff < -.pi { diff += 2 * .pi }
        ringAngle = prev + diff
        var deg = ringAngle * 180 / .pi
        deg = snap ? (deg / 15).rounded() * 15 : deg.rounded()
        let rad = Float(deg * .pi / 180)
        let q4 = simd_quatf(angle: rad, axis: ringAxisLocal(ringAxis))     // wie oben: in den Koordinaten von rotNode
        // Drehung um den Mittelpunkt der Ringe
        var m = matrix_identity_float4x4
        m = simd_float4x4(q4)
        m.columns.3 = SIMD4<Float>(ringCenter - q4.act(ringCenter), 1)
        modelRoot.simdTransform = m
        ringDeg = deg
        return (ringAxis, deg)
    }
    private var ringDeg: Double = 0
    func ringUp() -> (Int, Double)? {
        defer { ringAxis = -1 }
        guard ringAxis >= 0 else { return nil }
        return (ringAxis, ringDeg)
    }
    var ringActive: Bool { ringAxis >= 0 || moveAxis >= 0 }
    func resetModelRoot() { modelRoot.simdTransform = matrix_identity_float4x4 }

    // MARK: Achsenkreuz (X rot, Y grün, Z blau) beim Kippen
    private var axesNode: SCNNode?
    private var axesKey = ""
    func setAxes(visible: Bool) {
        guard visible, !nodes.isEmpty else { axesNode?.isHidden = true; return }
        let B = max(footprint, dimZ) * 0.40      // Maß für Dicke, Spitzen und Buchstaben
        let L = B * 0.6                          // Länge der Achsen (40 % kürzer als zuerst)
        let key = String(format: "%.4f|%.4f", L, dimZ)
        if key != axesKey || axesNode == nil {
            axesNode?.removeFromParentNode()
            let root = SCNNode()
            root.position = SCNVector3(0, 0, dimZ * 0.5)
            root.categoryBitMask = 2
            let defs: [(String, NSColor, SIMD3<Float>)] = [
                ("X", NSColor(calibratedRed: 1.0, green: 0.15, blue: 0.15, alpha: 1), SIMD3<Float>(1, 0, 0)),
                ("Y", NSColor(calibratedRed: 0.1, green: 0.85, blue: 0.1, alpha: 1), SIMD3<Float>(0, 1, 0)),
                ("Z", NSColor(calibratedRed: 0.2, green: 0.45, blue: 1.0, alpha: 1), SIMD3<Float>(0, 0, 1))]
            func mat(_ c: NSColor) -> SCNMaterial {
                let m = SCNMaterial(); m.lightingModel = .constant; m.diffuse.contents = c
                m.readsFromDepthBuffer = false; m.writesToDepthBuffer = false; return m
            }
            for (label, color, dir) in defs {
                let holder = SCNNode()
                let coneH = CGFloat(B * 0.12)
                let shaft = SCNCylinder(radius: CGFloat(B * 0.013), height: CGFloat(L) - coneH)
                shaft.materials = [mat(color)]
                let sn = SCNNode(geometry: shaft); sn.position = SCNVector3(0, (CGFloat(L) - coneH) / 2, 0); sn.renderingOrder = 100
                let cone = SCNCone(topRadius: 0, bottomRadius: CGFloat(B * 0.04), height: coneH)
                cone.materials = [mat(color)]
                let cn = SCNNode(geometry: cone); cn.position = SCNVector3(0, CGFloat(L) - coneH / 2, 0); cn.renderingOrder = 100
                holder.addChildNode(sn); holder.addChildNode(cn)
                if dir.x == 1 { holder.eulerAngles = SCNVector3(0, 0, -CGFloat.pi / 2) }
                if dir.z == 1 { holder.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0) }
                root.addChildNode(holder)
                // Beschriftung, immer zur Kamera gedreht
                let t = SCNText(string: label, extrusionDepth: 0)
                t.font = NSFont.boldSystemFont(ofSize: 10)
                t.flatness = 0.1
                t.materials = [mat(color)]
                let tn = SCNNode(geometry: t)
                let (lo, hi) = tn.boundingBox
                tn.pivot = SCNMatrix4MakeTranslation((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, 0)
                let k = CGFloat(B) * 0.16 / 10
                tn.scale = SCNVector3(k, k, k)
                let off = CGFloat(L) + CGFloat(B) * 0.14
                tn.position = SCNVector3(CGFloat(dir.x) * off, CGFloat(dir.y) * off, CGFloat(dir.z) * off)
                tn.constraints = [SCNBillboardConstraint()]
                tn.renderingOrder = 101
                root.addChildNode(tn)
            }
            rotNode.addChildNode(root)
            axesNode = root; axesKey = key
        }
        axesNode?.isHidden = false
    }

    func clearHighlight() {
        hlNode?.removeFromParentNode(); hlNode = nil; hlName = ""; hlSet = []
    }

    private func neighbors(_ name: String) -> [[Int32]] {
        if let t = topo[name] { return t }
        let pos = posArrays[name] ?? []
        let nt = pos.count / 3
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for v in pos { lo = simd_min(lo, v); hi = simd_max(hi, v) }
        let scale = 2e4 / max(simd_reduce_max(hi - lo), 1e-6)
        struct K: Hashable { var a: SIMD3<Int32>; var b: SIMD3<Int32> }
        func q(_ v: SIMD3<Float>) -> SIMD3<Int32> { SIMD3<Int32>(Int32(((v.x - lo.x) * scale).rounded()), Int32(((v.y - lo.y) * scale).rounded()), Int32(((v.z - lo.z) * scale).rounded())) }
        func less(_ a: SIMD3<Int32>, _ b: SIMD3<Int32>) -> Bool { (a.x, a.y, a.z) < (b.x, b.y, b.z) }
        var edges: [K: [Int32]] = [:]
        edges.reserveCapacity(nt * 2)
        for t in 0..<nt {
            for e in 0..<3 {
                let a = q(pos[3 * t + e]), b = q(pos[3 * t + (e + 1) % 3])
                edges[less(a, b) ? K(a: a, b: b) : K(a: b, b: a), default: []].append(Int32(t))
            }
        }
        var nb = [[Int32]](repeating: [], count: nt)
        for (_, ts) in edges where ts.count >= 2 {
            for t in ts { for u in ts where u != t { nb[Int(t)].append(u) } }
        }
        topo[name] = nb
        return nb
    }

    /// Zusammenhängende ebene Fläche um das Dreieck `tri` markieren
    /// Nur der angeklickte Zylinder (gleiche Achse, gleicher Radius), wie cylinder_region im Server
    private func cylinderRegion(pos: [SIMD3<Float>], nb: [[Int32]], tri: Int, flat: Set<Int32>, ext: Float) -> Set<Int32>? {
        func nrm(_ t: Int) -> SIMD3<Float> {
            let n = simd_cross(pos[3 * t + 1] - pos[3 * t], pos[3 * t + 2] - pos[3 * t])
            let l = simd_length(n); return l > 1e-12 ? n / l : SIMD3<Float>(0, 0, 1)
        }
        let tol = (ext * 1e-5) * (ext * 1e-5)
        var votes: [(SIMD3<Float>, Float)] = [], kanten: [(SIMD3<Float>, Float)] = []
        for t in flat.sorted() {
            for u in nb[Int(t)] where !flat.contains(u) {
                let d = simd_dot(nrm(Int(t)), nrm(Int(u)))
                guard d > 0.9659, d < 0.999998 else { continue }
                var common: [SIMD3<Float>] = []
                for i in 0..<3 {
                    let p = pos[3 * Int(t) + i]
                    for j in 0..<3 where simd_length_squared(p - pos[3 * Int(u) + j]) < tol { common.append(p); break }
                }
                guard common.count == 2 else { continue }
                let v = common[1] - common[0], l = simd_length(v)
                if l < 1e-9 { continue }
                kanten.append((v / l, l))
            }
        }
        // die längste Kante gibt die Richtung am genauesten an (feste Reihenfolge, sonst wechselt das Ergebnis von Start zu Start)
        for (v, l) in kanten.sorted(by: { $0.1 != $1.1 ? $0.1 > $1.1 : ($0.0.x, $0.0.y, $0.0.z) < ($1.0.x, $1.0.y, $1.0.z) }) {
            if let k = votes.firstIndex(where: { abs(simd_dot($0.0, v)) > 0.99995 }) { votes[k].1 += l } else { votes.append((v, l)) }
        }
        guard let a = votes.max(by: { $0.1 < $1.1 })?.0 else { return nil }
        let n0 = nrm(tri)
        var e1 = n0 - a * simd_dot(n0, a)
        if simd_length(e1) < 0.5 { return nil }
        e1 = simd_normalize(e1)
        let e2 = simd_normalize(simd_cross(a, e1))
        func flach(_ t: Int) -> (SIMD2<Float>, SIMD2<Float>) {
            let c = (pos[3 * t] + pos[3 * t + 1] + pos[3 * t + 2]) / 3, n = nrm(t)
            let m = SIMD2<Float>(simd_dot(n, e1), simd_dot(n, e2))
            return (SIMD2<Float>(simd_dot(c, e1), simd_dot(c, e2)), m / max(simd_length(m), 1e-9))
        }
        func quer(_ t: Int) -> Bool { abs(simd_dot(nrm(t), a)) < 0.05 }
        func wachsen(_ ok: (Int) -> Bool) -> Set<Int32> {
            var seen = Set<Int32>([Int32(tri)]), st: [Int32] = [Int32(tri)]
            while let t = st.popLast() {
                for u in nb[Int(t)] where !seen.contains(u) && simd_dot(nrm(Int(u)), nrm(Int(t))) > 0.9659 && ok(Int(u)) { seen.insert(u); st.append(u) }
            }
            return seen
        }
        // So nah wie möglich um den Klick messen (mindestens drei Richtungen): weiter außen verfälschen Übergänge den Kreis
        var nah = Set<Int32>(), genug = false
        for grenze: Float in [0.99, 0.95, 0.85] {
            nah = wachsen { quer($0) && simd_dot(nrm($0), n0) > grenze }
            if Set(nah.map { t -> Int in let m = flach(Int(t)).1; return Int((atan2(m.x, m.y) * 100).rounded()) }).count >= 3 { genug = true; break }
        }
        if !genug { return nil }
        // Zylinder: rund um den Klick stehen (fast) alle Flächen senkrecht zur Achse. Kugel und Kegel fallen hier heraus
        let grenzeUmfeld = simd_dot(nrm(Int(nah.min { simd_dot(nrm(Int($0)), n0) < simd_dot(nrm(Int($1)), n0) } ?? Int32(tri))), n0) - 0.001
        let umfeld = wachsen { simd_dot(nrm($0), n0) > grenzeUmfeld }
        // nach Größe gewichtet: winzige Splitter am Übergang zählen kaum
        func inhalt(_ t: Int32) -> Double { let i = 3 * Int(t); return Double(simd_length(simd_cross(pos[i + 1] - pos[i], pos[i + 2] - pos[i]))) }
        func summe(_ s: Set<Int32>, _ ok: (Int32) -> Bool) -> Double { s.sorted().reduce(0) { ok($1) ? $0 + inhalt($1) : $0 } }
        if summe(umfeld, { abs(simd_dot(nrm(Int($0)), a)) < 0.005 }) < 0.9 * summe(umfeld, { _ in true }) { return nil }
        // Kreis durch die Nachbarschaft: q = Mitte + r * m (kleinste Quadrate)
        // In doppelter Genauigkeit und um den Klick herum gerechnet: auf kleinen Bogenstücken ist der Kreis sonst wacklig
        let q0 = flach(tri).0
        var M = simd_double3x3(0), y = SIMD3<Double>(0, 0, 0)
        for t in nah.sorted() {
            let (q, m) = flach(Int(t))
            for (row, val) in [(SIMD3<Double>(1, 0, Double(m.x)), Double(q.x - q0.x)), (SIMD3<Double>(0, 1, Double(m.y)), Double(q.y - q0.y))] {
                let g = inhalt(t)
                M += simd_double3x3(row * (row.x * g), row * (row.y * g), row * (row.z * g)); y += row * (val * g)
            }
        }
        if M.determinant == 0 { return nil }
        let x = M.inverse * y, mitte = q0 + SIMD2<Float>(Float(x.x), Float(x.y)), r = Float(x.z)
        func rest(_ t: Int) -> Float { let (q, m) = flach(t); return simd_length(q - mitte - r * m) / max(abs(r), 1e-9) }
        if summe(nah, { rest(Int($0)) <= 0.02 }) < 0.9 * summe(nah, { _ in true }) { return nil }
        let ganz = wachsen { quer($0) && rest($0) < 0.025 }
        // Nur übernehmen, wenn der Zylinder wirklich ringsherum läuft; Ovale und verrundete Kanten bleiben wie bisher
        let w = ganz.map { t -> Float in let d = flach(Int(t)).0 - mitte; return atan2(d.y, d.x) }.sorted()
        guard let erster = w.first, let letzter = w.last else { return nil }
        let luecke = max(zip(w, w.dropFirst()).map { $1 - $0 }.max() ?? 0, erster + 2 * .pi - letzter)
        return luecke < .pi / 3 ? ganz : nil
    }

    func highlightFace(name: String, tri: Int, smooth: Bool = false, ring: Bool = false, sticker: Bool = false) {
        guard let node = nodes[name], let pos = posArrays[name], tri >= 0, 3 * tri + 2 < pos.count else { clearHighlight(); return }
        if name == hlName, hlSmooth == smooth, hlRing == ring, hlSticker == sticker, hlSet.contains(Int32(tri)) { return }
        hlSticker = sticker
        func nrm(_ t: Int) -> SIMD3<Float> {
            let n = simd_cross(pos[3 * t + 1] - pos[3 * t], pos[3 * t + 2] - pos[3 * t])
            let l = simd_length(n); return l > 1e-12 ? n / l : SIMD3<Float>(0, 0, 1)
        }
        let seedN = nrm(tri), seedP = pos[3 * tri]
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for v in pos { lo = simd_min(lo, v); hi = simd_max(hi, v) }
        let ext = simd_reduce_max(hi - lo)
        let planeTol = ext * 0.002
        let nb = neighbors(name)
        var seen = Set<Int32>([Int32(tri)]), stack: [Int32] = [Int32(tri)]
        func flatOK(_ ui: Int) -> Bool {
            if simd_dot(nrm(ui), seedN) < 0.9995 { return false }
            let c = (pos[3 * ui] + pos[3 * ui + 1] + pos[3 * ui + 2]) / 3
            return abs(simd_dot(c - seedP, seedN)) <= planeTol
        }
        var ringDone = false
        if ring {
            // Wie im Server (face_region): ebene Fläche, Achse aus den Knickkanten (3 bis 45 Grad), Achse nachbessern,
            // dann alle zusammenhängenden Flächen mit Normale senkrecht zur Achse in einem Höhenband
            var flat = Set<Int32>([Int32(tri)]), fst: [Int32] = [Int32(tri)]
            while let t = fst.popLast() {
                for u in nb[Int(t)] where !flat.contains(u) && flatOK(Int(u)) { flat.insert(u); fst.append(u) }
            }
            let tol2 = (ext * 1e-5) * (ext * 1e-5)
            var votes: [(SIMD3<Float>, Float)] = []
            for t in flat {
                for u in nb[Int(t)] where !flat.contains(u) {
                    let d = simd_dot(nrm(Int(t)), nrm(Int(u)))
                    guard d > 0.7071, d < 0.9986 else { continue }
                    var common: [SIMD3<Float>] = []
                    for i in 0..<3 {
                        let p = pos[3 * Int(t) + i]
                        for j in 0..<3 where simd_length_squared(p - pos[3 * Int(u) + j]) < tol2 { common.append(p); break }
                    }
                    if common.count == 2 {
                        let v = common[1] - common[0], l = simd_length(v)
                        if l > 1e-9 { votes.append((v / l, l)) }
                    }
                }
            }
            var cands: [(SIMD3<Float>, Float)] = []
            for (v, l) in votes {
                if let k = cands.firstIndex(where: { abs(simd_dot($0.0, v)) > 0.98 }) { cands[k].1 += l } else { cands.append((v, l)) }
            }
            cands.sort { $0.1 > $1.1 }
            let nt = pos.count / 3
            let cap = max(2000, nt / 4)
            let c0 = (pos[3 * tri] + pos[3 * tri + 1] + pos[3 * tri + 2]) / 3
            func center(_ t: Int) -> SIMD3<Float> { (pos[3 * t] + pos[3 * t + 1] + pos[3 * t + 2]) / 3 }
            func growRing(_ ax: SIMD3<Float>, _ bandMul: Float) -> (Set<Int32>, Bool) {
                var lo = Float.infinity, hi = -Float.infinity
                for t in flat { for k in 0..<3 { let d = simd_dot(pos[3 * Int(t) + k], ax); lo = min(lo, d); hi = max(hi, d) } }
                let mid = simd_dot(c0, ax)
                let band = ((hi - lo) * 0.6 + planeTol * 4) * bandMul
                var s = Set<Int32>([Int32(tri)]), st: [Int32] = [Int32(tri)]
                while let t = st.popLast() {
                    for u in nb[Int(t)] where !s.contains(u) {
                        let ui = Int(u)
                        if abs(simd_dot(nrm(ui), ax)) < 0.4 && abs(simd_dot(center(ui), ax) - mid) <= band {
                            s.insert(u); st.append(u)
                            if s.count > cap { return (s, true) }
                        }
                    }
                }
                return (s, false)
            }
            func refine(_ start: SIMD3<Float>) -> SIMD3<Float> {
                var ax = start
                for _ in 0..<2 {
                    let (reg, leak) = growRing(ax, 3)
                    if leak || reg.count < 6 { return ax }
                    // Matrix N = Summe n nT; kleinster Eigenvektor per Potenzmethode auf (Spur * I - N)
                    var xx: Float = 0, xy: Float = 0, xz: Float = 0, yy: Float = 0, yz: Float = 0, zz: Float = 0
                    for t in reg { let n = nrm(Int(t)); xx += n.x * n.x; xy += n.x * n.y; xz += n.x * n.z; yy += n.y * n.y; yz += n.y * n.z; zz += n.z * n.z }
                    let tr = xx + yy + zz
                    var v = ax
                    for _ in 0..<40 {
                        let w = SIMD3<Float>(tr * v.x - (xx * v.x + xy * v.y + xz * v.z),
                                             tr * v.y - (xy * v.x + yy * v.y + yz * v.z),
                                             tr * v.z - (xz * v.x + yz * v.y + zz * v.z))
                        let l = simd_length(w)
                        if l < 1e-9 { break }
                        v = w / l
                    }
                    if simd_dot(v, ax) < 0 { v = -v }
                    ax = v
                }
                return ax
            }
            var best: Set<Int32>? = nil
            var bestAx = SIMD3<Float>(0, 0, 1)
            for cnd in cands.prefix(4) {
                let ax = refine(cnd.0)
                let (reg, leak) = growRing(ax, 1)
                if !leak, reg.count > flat.count, best == nil || reg.count < best!.count { best = reg; bestAx = ax }
            }
            if var b = best {
                // Die ganze Rundung mitnehmen, ohne Höhenband (wie im Server)
                var rund = Set<Int32>([Int32(tri)]), st: [Int32] = [Int32(tri)]
                while let t = st.popLast(), rund.count <= cap {
                    for u in nb[Int(t)] where !rund.contains(u) && abs(simd_dot(nrm(Int(u)), bestAx)) < 0.4 && simd_dot(nrm(Int(t)), nrm(Int(u))) > 0.866 {
                        rund.insert(u); st.append(u)
                    }
                }
                if rund.count <= cap { b.formUnion(rund) }
                seen = b; ringDone = true
            }
        }
        while !ringDone, let t = stack.popLast() {
            for u in nb[Int(t)] where !seen.contains(u) {
                let ui = Int(u)
                if smooth || ring {
                    if simd_dot(nrm(ui), nrm(Int(t))) < 0.9659 { continue }
                } else if !flatOK(ui) { continue }
                seen.insert(u); stack.append(u)
            }
        }
        if sticker {
            // Wie im Server (decal_add): schmale ebene Streifen gehören zu einer Rundung
            var weich = Set<Int32>([Int32(tri)]), st: [Int32] = [Int32(tri)]
            while let t = st.popLast() {
                for u in nb[Int(t)] where !weich.contains(u) && simd_dot(nrm(Int(u)), nrm(Int(t))) > 0.9659 { weich.insert(u); st.append(u) }
            }
            func flaeche(_ s: Set<Int32>) -> Float {
                s.reduce(0) { $0 + simd_length(simd_cross(pos[3 * Int($1) + 1] - pos[3 * Int($1)], pos[3 * Int($1) + 2] - pos[3 * Int($1)])) }
            }
            if flaeche(seen) < 0.12 * flaeche(weich) { seen = cylinderRegion(pos: pos, nb: nb, tri: tri, flat: seen, ext: ext) ?? weich }
        }
        hlNode?.removeFromParentNode()
        hlName = name; hlSet = seen; hlSmooth = smooth; hlRing = ring
        let eps = ext * 0.0008
        var verts: [SCNVector3] = []
        var idx: [Int32] = []
        for t in seen {
            let n = nrm(Int(t))
            for k in 0..<3 {
                let v = pos[3 * Int(t) + k] + n * eps
                idx.append(Int32(verts.count)); verts.append(SCNVector3(v.x, v.y, v.z))
            }
        }
        let g = SCNGeometry(sources: [SCNGeometrySource(vertices: verts)],
                            elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = NSColor(calibratedRed: 1.0, green: 0.0, blue: 1.0, alpha: 0.88)
        m.isDoubleSided = true
        m.writesToDepthBuffer = false
        m.readsFromDepthBuffer = true
        g.materials = [m]
        let hl = SCNNode(geometry: g)
        hl.categoryBitMask = 2        // Klicks und Treffersuche ignorieren die Markierung
        hl.renderingOrder = 10
        node.addChildNode(hl)
        hlNode = hl
    }

    func setProxy(_ meshes: [ProxyMesh]) {
        modelRoot.simdTransform = matrix_identity_float4x4
        for n in nodes.values { n.removeFromParentNode() }
        nodes = [:]
        clearHighlight()
        posArrays = [:]; topo = [:]
        corners = []
        var minZ: Float = 0, maxZ: Float = 0.01
        var ext: Float = 0.5
        var allLo = SIMD3<Float>(repeating: .infinity), allHi = SIMD3<Float>(repeating: -.infinity)
        for m in meshes where m.tris > 0 {
            let n = m.tris * 3
            guard m.data.count >= n * 24 else { continue }
            let posData = m.data.subdata(in: 0..<(n * 12))
            let norData = m.data.subdata(in: (n * 12)..<(n * 24))
            let ps = SCNGeometrySource(data: posData, semantic: .vertex, vectorCount: n, usesFloatComponents: true,
                                       componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
            let ns = SCNGeometrySource(data: norData, semantic: .normal, vectorCount: n, usesFloatComponents: true,
                                       componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
            var idx = [Int32](repeating: 0, count: n)
            for i in 0..<n { idx[i] = Int32(i) }
            let el = SCNGeometryElement(data: Data(bytes: idx, count: n * 4), primitiveType: .triangles,
                                        primitiveCount: m.tris, bytesPerIndex: 4)
            let node = SCNNode(geometry: SCNGeometry(sources: [ps, ns], elements: [el]))
            modelRoot.addChildNode(node)
            nodes[m.name] = node
            var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
            var plist: [SIMD3<Float>] = []
            plist.reserveCapacity(n)
            posData.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let f = raw.bindMemory(to: Float.self)
                var i = 0
                while i + 2 < f.count {
                    let v = SIMD3<Float>(f[i], f[i + 1], f[i + 2])
                    lo = simd_min(lo, v); hi = simd_max(hi, v)
                    plist.append(v)
                    i += 3
                }
            }
            posArrays[m.name] = plist
            allLo = simd_min(allLo, lo); allHi = simd_max(allHi, hi)
            minZ = min(minZ, lo.z); maxZ = max(maxZ, hi.z)
            ext = max(ext, hypot(hi.x - lo.x, hi.y - lo.y))
        }
        dimZ = maxZ - minZ
        footprint = ext
        // Hüllquader des ganzen Modells, genau wie in Blender (sonst weichen Ausschnitt und Lage bei mehreren Körpern ab)
        if allLo.x.isFinite { for x in [allLo.x, allHi.x] { for y in [allLo.y, allHi.y] { for z in [allLo.z, allHi.z] { corners.append(SIMD3<Float>(x, y, z)) } } } }
        // Schattenfleck nur dort, wo das Modell wirklich den Boden berührt (unterste 4 % der Höhe)
        let zl = minZ + max(dimZ * 0.04, 0.002)
        var clo = SIMD2<Float>(repeating: .infinity), chi = SIMD2<Float>(repeating: -.infinity)
        for (_, arr) in posArrays { for v in arr where v.z <= zl { clo = simd_min(clo, SIMD2<Float>(v.x, v.y)); chi = simd_max(chi, SIMD2<Float>(v.x, v.y)) } }
        if clo.x.isFinite {
            contactCenter = (clo + chi) / 2
            contactHalf = simd_max((chi - clo) / 2, SIMD2<Float>(repeating: ext * 0.06))
        } else { contactCenter = .zero; contactHalf = SIMD2<Float>(repeating: ext / 2) }
    }

    var distance: Float = 2
    var vtanStored: Float = 0.3
    var rightVec = SIMD3<Float>(1, 0, 0)
    var upVec = SIMD3<Float>(0, 0, 1)
    var fwdVec = SIMD3<Float>(0, 1, 0)
    var targetPos = SIMD3<Float>(0, 0, 0)

    func rig(p: Params, aspect: Double) {
        blob.isHidden = p.el < 1      // von unten gesehen gibt es keinen Schattenfleck
        let yaw = Float(p.yaw * .pi / 180)
        let cy = cos(yaw), sy = sin(yaw)
        func rot(_ v: SIMD3<Float>) -> SIMD3<Float> { SIMD3<Float>(v.x * cy - v.y * sy, v.x * sy + v.y * cy, v.z) }
        let pts = corners.map(rot)
        let az = Float(p.az * .pi / 180), el = Float(p.el * .pi / 180)
        let dir = SIMD3<Float>(sin(az) * cos(el), -cos(az) * cos(el), sin(el))
        let base = SIMD3<Float>(0, 0, dimZ * 0.45)
        let t = Float(18.0 / max(p.focal, 1))
        let a = Float(max(aspect, 0.05))
        let htan: Float = a >= 1 ? t : t * a
        let vtan: Float = a >= 1 ? t / a : t
        let up = SIMD3<Float>(0, 0, 1)
        let f = -dir
        let r = simd_normalize(simd_cross(f, up))
        let u = simd_cross(r, f)
        if p.ortho == true {
            // ohne Perspektive: Ausschnitt über orthographicScale (halbe Bildhöhe), Abstand beliebig
            var ex: Float = 0, ey: Float = 0
            for c in pts { let v = c - base; ex = max(ex, abs(simd_dot(v, r))); ey = max(ey, abs(simd_dot(v, u))) }
            let half = max(ey, ex / a) / 0.82 / Float(max(p.zoom, 0.05))
            let dO: Float = 6
            let tgt = base + rot(SIMD3<Float>(Float(p.tx), Float(p.ty), Float(p.tz)))
            camNode.simdPosition = tgt + dir * dO
            camNode.look(at: SCNVector3(tgt.x, tgt.y, tgt.z), up: SCNVector3(0, 0, 1), localFront: SCNVector3(0, 0, -1))
            camNode.camera?.usesOrthographicProjection = true
            camNode.camera?.orthographicScale = Double(half)
            camNode.camera?.zNear = 0.001
            camNode.camera?.zFar = 3000
            distance = dO; vtanStored = half / dO; rightVec = r; upVec = u; fwdVec = f; targetPos = tgt
            return
        }
        camNode.camera?.usesOrthographicProjection = false
        var d: Float = 3
        for _ in 0..<6 {
            let cam = base + dir * d
            var ext: Float = 0
            for c in pts {
                let v = c - cam
                let zc = simd_dot(v, f)
                if zc < 0.001 { continue }
                ext = max(ext, abs(simd_dot(v, r) / (zc * htan)), abs(simd_dot(v, u) / (zc * vtan)))
            }
            if ext < 1e-4 { break }
            d = min(max(d * ext / 0.82, 0.3), 60)
        }
        d = d / Float(max(p.zoom, 0.05))
        let target = base + rot(SIMD3<Float>(Float(p.tx), Float(p.ty), Float(p.tz)))
        let pos = target + dir * d
        camNode.simdPosition = pos
        camNode.look(at: SCNVector3(target.x, target.y, target.z), up: SCNVector3(0, 0, 1), localFront: SCNVector3(0, 0, -1))
        camNode.camera?.fieldOfView = Double(2 * atan(vtan)) * 180 / .pi
        camNode.camera?.zNear = 0.001
        distance = d; vtanStored = vtan; rightVec = r; upVec = u; fwdVec = f; targetPos = target
    }

    /// Verschiebung (im Modell gespeichert) und Zoom, mit denen der sichtbare Umriss aller Teile mittig im Bild liegt.
    /// Vorher muss `rig` mit unverschobenem Ziel gelaufen sein.
    func centering(p: Params, aspect: Double) -> (shift: SIMD3<Float>, zoom: Double)? {
        let yaw = Float(p.yaw * .pi / 180), cy = cos(yaw), sy = sin(yaw)
        var pts: [SIMD3<Float>] = []
        for (name, node) in nodes where !node.isHidden {
            let m = node.simdWorldTransform
            for v in posArrays[name] ?? [] { let w = m * SIMD4<Float>(v.x, v.y, v.z, 1); pts.append(SIMD3<Float>(w.x, w.y, w.z)) }
        }
        guard !pts.isEmpty else { return nil }
        let ortho = p.ortho == true, a = Float(max(aspect, 0.05))
        let htan = ortho ? vtanStored * a : vtanStored * a, vtan = vtanStored      // gleiche Bildwinkel wie die Kamera
        let base = targetPos, dir = -fwdVec
        var target = base, dist = distance, zoom = p.zoom
        for _ in 0..<12 {
            let cam = target + dir * dist
            var lo = SIMD2<Float>(repeating: .infinity), hi = SIMD2<Float>(repeating: -.infinity)
            for q in pts {
                let v = q - cam
                let zc = ortho ? distance : simd_dot(v, fwdVec)
                if zc < 0.001 { continue }
                let n = SIMD2<Float>(simd_dot(v, rightVec) / (zc * htan), simd_dot(v, upVec) / (zc * vtan))
                lo = simd_min(lo, n); hi = simd_max(hi, n)
            }
            guard lo.x.isFinite else { return nil }
            let mid = (lo + hi) / 2, half = max((hi.x - lo.x) / 2, (hi.y - lo.y) / 2)
            target += rightVec * (mid.x * htan * distance(dist, ortho)) + upVec * (mid.y * vtan * distance(dist, ortho))
            if half > 0.92, !ortho { let k = half / 0.90; dist *= k; zoom /= Double(k) }      // ragt hinaus: etwas zurücktreten
        }
        let w = target - base
        let local = SIMD3<Float>(w.x * cy + w.y * sy, -w.x * sy + w.y * cy, w.z)
        return (local, zoom)
    }
    private func distance(_ d: Float, _ ortho: Bool) -> Float { ortho ? distance : d }

    private var envGain = 1.0
    /// Mittlere Beleuchtungsstärke eines Umgebungsbildes (Mittel über sechs Richtungen, linear), aus einer kleinen Kopie
    static func meanIrradiance(_ img: NSImage) -> Double {
        let w = 128, h = 64
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0.4 }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return 0.4 }
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var sum = 0.0
        for y in 0..<h {
            let th = (Double(y) + 0.5) / Double(h) * Double.pi
            let dw = sin(th) * (Double.pi / Double(h)) * (2 * Double.pi / Double(w))
            let cz = cos(th), sx = sin(th)
            for x in 0..<w {
                let i = (y * w + x) * 4
                let r = pow(Double(px[i]) / 255, 2.2), g = pow(Double(px[i + 1]) / 255, 2.2), b = pow(Double(px[i + 2]) / 255, 2.2)
                let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                let ph = (Double(x) + 0.5) / Double(w) * 2 * Double.pi
                let dx = sx * cos(ph), dy = sx * sin(ph)
                // Summe der positiven Anteile für +/-x, +/-y, +/-z, im Mittel durch 6 geteilt
                sum += lum * dw * (max(dx, 0) + max(-dx, 0) + max(dy, 0) + max(-dy, 0) + max(cz, 0) + max(-cz, 0))
            }
        }
        return sum / Double.pi / 6
    }

    func update(p: Params, specs: [String: MatSpec], env: NSImage?, envFile: String, aspect: Double, texColors: [String: NSColor] = [:], neutral: Bool = false) {
        rotNode.eulerAngles = SCNVector3(0, 0, CGFloat(p.yaw * .pi / 180))
        for (name, node) in nodes {
            let spec = specs[name] ?? MatSpec()
            let pr = preset(spec.preset)
            let m = SCNMaterial()
            m.lightingModel = .physicallyBased
            m.isDoubleSided = true      // auch Innenseiten zeigen: abgetrennte Flächen sind dünne Häute ohne Rückwand
            if neutral {
                // Beim Wählen von Flächen und Punkten: mittelgrau, damit das Modell bei jedem Material und Hintergrund sichtbar bleibt
                m.diffuse.contents = NSColor(white: 0.5, alpha: 1)
                m.metalness.contents = 0.0
                m.roughness.contents = 0.55
                node.geometry?.materials = [m]
                continue
            }
            if spec.preset == "tex", let t = spec.tex, let c = texColors[t.id] { m.diffuse.contents = c }
            else { m.diffuse.contents = NSColor(hexToColor(spec.color ?? pr.defaultColor)) }
            let ex = spec.extra ?? [:]
            let isMetal = LiveScene.metals.contains(spec.preset)
            // Metall spiegelt in der Schnellansicht die helle Umgebung und wird sonst auf weißem Grund unsichtbar: Farbe abdunkeln
            if isMetal, spec.preset != "tex", let c = (m.diffuse.contents as? NSColor)?.usingColorSpace(.sRGB) {
                m.diffuse.contents = NSColor(srgbRed: c.redComponent * 0.55, green: c.greenComponent * 0.55, blue: c.blueComponent * 0.55, alpha: 1)
            } else if let c = (m.diffuse.contents as? NSColor)?.usingColorSpace(.sRGB), max(c.redComponent, c.greenComponent, c.blueComponent) > 0.62 {
                // Helle Modelle (Weiß, Creme) sonst unsichtbar auf weißem Vorschau-Grund: nur in der Schnellansicht auf ein helles Grau abdunkeln
                let k = 0.62 / max(c.redComponent, c.greenComponent, c.blueComponent)
                m.diffuse.contents = NSColor(srgbRed: c.redComponent * k, green: c.greenComponent * k, blue: c.blueComponent * k, alpha: c.alphaComponent)
            }
            m.metalness.contents = ex["metallic"] ?? (isMetal ? 1.0 : 0.0)
            let rr = spec.roughness ?? pr.defaultRough
            m.roughness.contents = isMetal ? max(rr, 0.3) : rr
            if spec.preset == "glass" { m.transparency = 0.4 }
            if spec.preset == "translucent" || (ex["trans"] ?? 0) > 0.3 {
                m.transparency = CGFloat(max(0.3, 1 - 0.65 * (ex["trans"] ?? 0.9)))
                m.isDoubleSided = true
            }
            if let e = ex["emit"], e > 0 { m.emission.contents = NSColor(hexToColor(spec.color ?? pr.defaultColor)); m.emission.intensity = CGFloat(min(e / 8, 1.5)) }
            node.geometry?.materials = [m]
        }
        if envFile != envKey {
            envKey = envFile
            scene.lightingEnvironment.contents = env ?? NSColor(white: 0.8, alpha: 1)
            // Jede Lichtstimmung auf gleiche mittlere Beleuchtung bringen (wie der Blender-Server). Sonst überbelichten helle
            // Aufnahmen die Schnellansicht und das weiße Modell verschwindet auf weißem Grund.
            envGain = env.map { min(max(0.10 / max(LiveScene.meanIrradiance($0), 0.03), 0.3), 4.0) } ?? 2.4
        }
        scene.lightingEnvironment.intensity = CGFloat(envGain * pow(2.0, p.brightness))
        let tilt = SCNMatrix4MakeRotation(.pi / 2, 1, 0, 0)
        let turn = SCNMatrix4Mult(SCNMatrix4MakeRotation(CGFloat((p.hdriRot - 180) * .pi / 180), 0, 1, 0), SCNMatrix4MakeRotation(CGFloat((p.hdriTilt ?? 0) * .pi / 180), 1, 0, 0))
        let hs = CGFloat(p.hdriScale ?? 1)
        let zoomEnv = SCNMatrix4MakeScale(1 / hs, 1 / hs, 1)
        scene.lightingEnvironment.contentsTransform = SCNMatrix4Mult(SCNMatrix4Mult(turn, tilt), zoomEnv)
        let yawR = CGFloat(p.yaw * .pi / 180), cyaw = cos(yawR), syaw = sin(yawR)
        blob.eulerAngles = SCNVector3(0, 0, yawR)
        blob.position = SCNVector3(CGFloat(contactCenter.x) * cyaw - CGFloat(contactCenter.y) * syaw, CGFloat(contactCenter.x) * syaw + CGFloat(contactCenter.y) * cyaw, 0.0004)
        blob.scale = SCNVector3(CGFloat(contactHalf.x) * 1.7, CGFloat(contactHalf.y) * 1.7, 1)
        blob.opacity = CGFloat(min(max(p.shadow, 0), 1.5) * 0.55)
        rig(p: p, aspect: aspect)
    }
}

/// Zeiger beim Anklicken des Fokuspunkts: gelber Fokusrahmen wie beim Scharfstellen an einer Kamera, weicher Schatten für helle Flächen
let focusCursor: NSCursor = {
    let s: CGFloat = 44, c = s / 2
    let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { _ in
        let h: CGFloat = 13, l: CGFloat = 7, radius: CGFloat = 4
        let frame = NSBezierPath()
        for (sx, sy) in [(-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)] as [(CGFloat, CGFloat)] {
            let corner = NSPoint(x: c + sx * h, y: c + sy * h)
            frame.move(to: NSPoint(x: corner.x - sx * l, y: corner.y))
            frame.appendArc(from: corner, to: NSPoint(x: corner.x, y: corner.y - sy * l), radius: radius)
            frame.line(to: NSPoint(x: corner.x, y: corner.y - sy * l))
        }
        frame.lineWidth = 2; frame.lineCapStyle = .round
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(white: 0, alpha: 0.75); shadow.shadowBlurRadius = 3; shadow.shadowOffset = .zero
        shadow.set()
        NSColor(srgbRed: 1.0, green: 0.80, blue: 0.10, alpha: 1).set()
        frame.stroke()
        NSBezierPath(ovalIn: NSRect(x: c - 2, y: c - 2, width: 4, height: 4)).fill()
        return true
    }
    return NSCursor(image: img, hotSpot: NSPoint(x: c, y: c))
}()

final class OrbitSCNView: SCNView {
    var onOrbit: ((Double, Double) -> Void)?
    var onPan: ((Double, Double) -> Void)?
    var onZoom: ((Double) -> Void)?
    var onZoomAt: ((Double, SCNVector3?, CGPoint) -> Void)?
    var onPick: ((SCNVector3, SCNVector3, SCNNode) -> Void)?
    var onHover: ((SCNNode?, Int) -> Void)?
    var onRingDown: ((SIMD3<Float>, SIMD3<Float>) -> Bool)?
    var onRingDrag: ((SIMD3<Float>, SIMD3<Float>, Bool) -> Void)?
    var onRingUp: (() -> Void)?
    private var ringDragging = false
    private func mouseRay(_ e: NSEvent) -> (SIMD3<Float>, SIMD3<Float>) {
        let pt = convert(e.locationInWindow, from: nil)
        let a = unprojectPoint(SCNVector3(pt.x, pt.y, 0)), b = unprojectPoint(SCNVector3(pt.x, pt.y, 1))
        return (SIMD3<Float>(Float(a.x), Float(a.y), Float(a.z)), SIMD3<Float>(Float(b.x), Float(b.y), Float(b.z)))
    }
    // Beim Anklicken einer Fläche: Ziehen dreht das Modell, erst ein Klick ohne Ziehen wählt
    private var dragDistance: CGFloat = 0
    override func mouseUp(with event: NSEvent) {
        if ringDragging { ringDragging = false; onRingUp?(); return }
        if picking, dragDistance < 4 {
            let pt = convert(event.locationInWindow, from: nil)
            let hits = hitTest(pt, options: [SCNHitTestOption.searchMode: SCNHitTestSearchMode.closest.rawValue, SCNHitTestOption.categoryBitMask: 1])
            if let h = hits.first { onPick?(h.worldCoordinates, h.worldNormal, h.node) }
        }
    }
    private var lastScrollTime = Date.distantPast
    private var lastScrollPos = CGPoint(x: -999, y: -999)
    private var lastScrollHit: SCNVector3?
    var picking = false { didSet { window?.invalidateCursorRects(for: self) } }
    override var acceptsFirstResponder: Bool { true }
    var focusPick = false { didSet { if focusPick != oldValue { window?.invalidateCursorRects(for: self) } } }
    override func resetCursorRects() { if picking { addCursorRect(bounds, cursor: focusPick ? focusCursor : .crosshair) } }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas where a.owner === self { removeTrackingArea(a) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }
    // Die angemeldeten Zeigerflächen allein reichen neben SwiftUI nicht, darum wird der Zeiger bei jeder Bewegung selbst gesetzt
    private func showPickCursor() {
        let c = focusPick ? focusCursor : NSCursor.crosshair
        c.set()
        DispatchQueue.main.async { [weak self] in if self?.picking == true { c.set() } }     // nach SwiftUI noch einmal
    }
    override func cursorUpdate(with event: NSEvent) { if picking { showPickCursor() } else { super.cursorUpdate(with: event) } }
    override func mouseEntered(with event: NSEvent) { if picking { showPickCursor() } }
    override func mouseMoved(with event: NSEvent) {
        guard picking else { return }
        showPickCursor()
        let pt = convert(event.locationInWindow, from: nil)
        let hits = hitTest(pt, options: [SCNHitTestOption.searchMode: SCNHitTestSearchMode.closest.rawValue, SCNHitTestOption.categoryBitMask: 1])
        if let h = hits.first { onHover?(h.node, h.faceIndex) } else { onHover?(nil, 0) }
    }
    override func mouseExited(with event: NSEvent) { onHover?(nil, 0); if picking { NSCursor.arrow.set() } }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let down = onRingDown {
            let r = mouseRay(event)
            if down(r.0, r.1) { ringDragging = true; return }
        }
        dragDistance = 0
    }
    override func mouseDragged(with e: NSEvent) {
        if ringDragging { let r = mouseRay(e); onRingDrag?(r.0, r.1, e.modifierFlags.contains(.shift)); return }
        dragDistance += hypot(e.deltaX, e.deltaY)
        if picking {
            if dragDistance < 4 { return }      // kleines Wackeln beim Klicken dreht noch nicht
            onHover?(nil, 0)
        }
        if e.modifierFlags.contains(.shift) || e.modifierFlags.contains(.option) { onPan?(Double(e.deltaX), Double(e.deltaY)) }
        else { onOrbit?(Double(e.deltaX), Double(e.deltaY)) }
    }
    override func rightMouseDragged(with e: NSEvent) { onPan?(Double(e.deltaX), Double(e.deltaY)) }
    override func otherMouseDragged(with e: NSEvent) { onPan?(Double(e.deltaX), Double(e.deltaY)) }
    override func scrollWheel(with e: NSEvent) {
        // Aufgelegte Finger auf Magic Mouse oder Trackpad melden Scrollen ohne Weg: das ist kein Zoomen
        if abs(e.scrollingDeltaY) < (e.hasPreciseScrollingDeltas ? 0.5 : 0.001) { return }
        let k = e.hasPreciseScrollingDeltas ? 0.006 : 0.07
        let d = Double(e.scrollingDeltaY) * (e.isDirectionInvertedFromDevice ? -1 : 1)
        zoomAtCursor(exp(d * k), e)
    }
    override func magnify(with e: NSEvent) { if abs(e.magnification) < 0.002 { return }; zoomAtCursor(1 + Double(e.magnification), e) }
    private func zoomAtCursor(_ f: Double, _ e: NSEvent) {
        let pt = convert(e.locationInWindow, from: nil)
        let now = Date()
        // Treffer nur neu suchen, wenn die Maus sich bewegt hat oder eine Pause war (spart Rechenzeit bei vielen Scrollschritten)
        if now.timeIntervalSince(lastScrollTime) > 0.35 || hypot(pt.x - lastScrollPos.x, pt.y - lastScrollPos.y) > 3 {
            let hits = hitTest(pt, options: [SCNHitTestOption.searchMode: SCNHitTestSearchMode.closest.rawValue])
            lastScrollHit = hits.first?.worldCoordinates
            lastScrollPos = pt
        }
        lastScrollTime = now
        let ndc = CGPoint(x: (pt.x / max(bounds.width, 1)) * 2 - 1, y: (pt.y / max(bounds.height, 1)) * 2 - 1)
        onZoomAt?(f, lastScrollHit, ndc)
    }
}

struct CubeArrow: View {
    let icon: String
    let help: String
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 15, weight: .bold)).frame(width: 32, height: 32) }
            .buttonStyle(.plain)
            .background(Circle().fill(Color(white: 0.16, opacity: 0.92)))
            .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1))
            .foregroundStyle(Color.white)
            .help(help)
    }
}

final class CubeSCNView: SCNView {
    var onDirection: ((SIMD3<Float>) -> Void)?
    var onOrbit: ((Double, Double) -> Void)?
    var onAssign: ((SIMD3<Float>, SIMD3<Float>, String) -> Void)?
    private var moved: CGFloat = 0
    private var menuFace = SIMD3<Float>(0, 0, 0)
    private static let sides: [(String, SIMD3<Float>)] = [
        (tr("Vorne", "Front"), SIMD3<Float>(0, -1, 0)), (tr("Hinten", "Back"), SIMD3<Float>(0, 1, 0)), (tr("Links", "Left"), SIMD3<Float>(-1, 0, 0)),
        (tr("Rechts", "Right"), SIMD3<Float>(1, 0, 0)), (tr("Oben", "Top"), SIMD3<Float>(0, 0, 1)), (tr("Unten", "Bottom"), SIMD3<Float>(0, 0, -1))]
    override func rightMouseDown(with e: NSEvent) {
        let pt = convert(e.locationInWindow, from: nil)
        guard let h = hitTest(pt, options: [SCNHitTestOption.searchMode: SCNHitTestSearchMode.closest.rawValue]).first else { return }
        let c = h.worldCoordinates
        let a = [abs(c.x), abs(c.y), abs(c.z)]
        let i = a.firstIndex(of: a.max()!)!
        var n = SIMD3<Float>(0, 0, 0)
        n[i] = (i == 0 ? c.x : (i == 1 ? c.y : c.z)) > 0 ? 1 : -1
        menuFace = n
        let menu = NSMenu()
        let cur = Self.sides.first(where: { $0.1 == n })?.0 ?? ""
        let head = NSMenuItem(title: tr("Die Seite „\(cur)“ des Modells ist …", "The “\(cur)” side of the model is …"), action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        for (name, d) in Self.sides where d != n {
            let it = NSMenuItem(title: name, action: #selector(pickSide(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = name
            menu.addItem(it)
        }
        NSMenu.popUpContextMenu(menu, with: e, for: self)
    }
    @objc private func pickSide(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, let t = Self.sides.first(where: { $0.0 == name })?.1 else { return }
        onAssign?(menuFace, t, name)
    }
    private var hoverNode: SCNNode?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas where a.owner === self { removeTrackingArea(a) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }
    private func setHover(_ node: SCNNode?, cell: Int) {
        if let old = hoverNode, old !== node, let nm = old.name { old.geometry?.firstMaterial?.diffuse.contents = ViewCubeView.faceImage(nm) }
        if let n = node, let nm = n.name { n.geometry?.firstMaterial?.diffuse.contents = ViewCubeView.faceImage(nm, cell: cell) }
        hoverNode = node
    }
    override func mouseMoved(with e: NSEvent) {
        let pt = convert(e.locationInWindow, from: nil)
        if let h = hitTest(pt, options: [SCNHitTestOption.searchMode: SCNHitTestSearchMode.closest.rawValue]).first {
            let l = h.localCoordinates
            let col = l.x < -0.55 ? 0 : (l.x > 0.55 ? 2 : 1), row = l.y > 0.55 ? 0 : (l.y < -0.55 ? 2 : 1)
            setHover(h.node, cell: row * 3 + col)
        } else { setHover(nil, cell: -1) }
    }
    override func mouseExited(with e: NSEvent) { setHover(nil, cell: -1) }
    override func mouseDown(with e: NSEvent) { moved = 0 }
    override func mouseDragged(with e: NSEvent) {
        moved += abs(e.deltaX) + abs(e.deltaY)
        onOrbit?(Double(e.deltaX), Double(e.deltaY))
    }
    override func mouseUp(with e: NSEvent) {
        guard moved < 3 else { return }
        let pt = convert(e.locationInWindow, from: nil)
        if let h = hitTest(pt, options: [SCNHitTestOption.searchMode: SCNHitTestSearchMode.closest.rawValue]).first {
            let c = h.worldCoordinates
            func s(_ v: CGFloat) -> Float { v > 0.55 ? 1 : (v < -0.55 ? -1 : 0) }
            let d = SIMD3<Float>(s(c.x), s(c.y), s(c.z))
            if d != .zero { onDirection?(d) }
        }
    }
}

/// Anzeigewürfel wie in CAD-Programmen: Klick auf Fläche, Kante oder Ecke springt in diese Ansicht, Ziehen dreht
struct ViewCubeView: NSViewRepresentable {
    @ObservedObject var st: AppState
    final class Coord { let scene = SCNScene(); let cam = SCNNode() }
    func makeCoordinator() -> Coord { Coord() }
    static var imageCache: [String: NSImage] = [:]
    /// Würfelseite als 3x3-Gitter: Mitte = Seite, Ränder = Kanten, Ecken = Ecken (so sieht man, wo es Schrägansichten gibt). cell = Hover-Feld (0 bis 8, oben links beginnend), -1 = keins
    static func faceImage(_ text: String, cell: Int = -1) -> NSImage {
        let key = "\(text)|\(cell)"
        if let c = imageCache[key] { return c }
        let s: CGFloat = 256
        let img = NSImage(size: NSSize(width: s, height: s))
        img.lockFocus()
        let b: [CGFloat] = [6, 57.6, 198.4, 250]
        for r in 0..<3 {
            for c in 0..<3 {
                let x0 = b[c], x1 = b[c + 1]
                let yTop = s - b[r], yBot = s - b[r + 1]
                let rect = NSRect(x: x0 + 1.5, y: yBot + 1.5, width: x1 - x0 - 3, height: yTop - yBot - 3)
                let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
                let isCenter = r == 1 && c == 1
                if r * 3 + c == cell { NSColor(calibratedRed: 0.22, green: 0.5, blue: 1.0, alpha: 1).setFill() }
                else { NSColor(white: isCenter ? 0.30 : 0.20, alpha: 1).setFill() }
                path.fill()
            }
        }
        let letters = [tr("Vorne", "Front"): "V", tr("Hinten", "Back"): "H", tr("Links", "Left"): "L", tr("Rechts", "Right"): "R", tr("Oben", "Top"): "O", tr("Unten", "Bottom"): "U"]
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 96, weight: .semibold), .foregroundColor: NSColor(white: cell == 4 ? 1 : 0.95, alpha: 1)]
        let str = NSAttributedString(string: letters[text] ?? text, attributes: attrs)
        let sz = str.size()
        str.draw(at: NSPoint(x: (s - sz.width) / 2, y: (s - sz.height) / 2))
        img.unlockFocus()
        imageCache[key] = img
        return img
    }
    func makeNSView(context: Context) -> CubeSCNView {
        let v = CubeSCNView(frame: .zero, options: nil)
        let c = context.coordinator
        v.scene = c.scene
        v.backgroundColor = .clear
        v.antialiasingMode = .multisampling4X
        v.allowsCameraControl = false
        let cam = SCNCamera()
        cam.usesOrthographicProjection = true; cam.orthographicScale = 2.0; cam.zNear = 0.1; cam.zFar = 50
        c.cam.camera = cam
        c.scene.rootNode.addChildNode(c.cam)
        v.pointOfView = c.cam
        let faces: [(String, SIMD3<Float>, SIMD3<Float>)] = [
            (tr("Vorne", "Front"), SIMD3<Float>(0, -1, 0), SIMD3<Float>(0, 0, 1)), (tr("Hinten", "Back"), SIMD3<Float>(0, 1, 0), SIMD3<Float>(0, 0, 1)),
            (tr("Rechts", "Right"), SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 0, 1)), (tr("Links", "Left"), SIMD3<Float>(-1, 0, 0), SIMD3<Float>(0, 0, 1)),
            (tr("Oben", "Top"), SIMD3<Float>(0, 0, 1), SIMD3<Float>(0, 1, 0)), (tr("Unten", "Bottom"), SIMD3<Float>(0, 0, -1), SIMD3<Float>(0, -1, 0))]
        for (name, n, u) in faces {
            let plane = SCNPlane(width: 2, height: 2)
            let m = SCNMaterial(); m.lightingModel = .constant; m.diffuse.contents = Self.faceImage(name); m.isDoubleSided = false
            m.diffuse.minificationFilter = .linear; m.diffuse.mipFilter = .linear
            plane.materials = [m]
            let node = SCNNode(geometry: plane)
            node.name = name
            let right = simd_cross(u, n)
            node.simdOrientation = simd_quatf(simd_float3x3(columns: (right, u, n)))
            node.simdPosition = n
            c.scene.rootNode.addChildNode(node)
        }
        v.onDirection = { d in MainActor.assumeIsolated { st.viewFrom(d) } }
        v.onAssign = { n, t, name in MainActor.assumeIsolated { st.assignFace(n, as: t, name: name) } }
        v.onOrbit = { dx, dy in MainActor.assumeIsolated { st.orbit(dx: dx, dy: dy) } }
        return v
    }
    func updateNSView(_ v: CubeSCNView, context: Context) {
        let az = st.p.az * .pi / 180, el = st.p.el * .pi / 180, yaw = st.p.yaw * .pi / 180
        // Kamerarichtung aus Sicht des Modells (das Modell ist um yaw gedreht)
        let dx = sin(az) * cos(el), dy = -cos(az) * cos(el), dz = sin(el)
        let rx = dx * cos(-yaw) - dy * sin(-yaw), ry = dx * sin(-yaw) + dy * cos(-yaw)
        let cam = context.coordinator.cam
        cam.position = SCNVector3(rx * 8, ry * 8, dz * 8)
        cam.look(at: SCNVector3(0, 0, 0), up: SCNVector3(0, 0, 1), localFront: SCNVector3(0, 0, -1))
    }
}

struct LiveView: NSViewRepresentable {
    @ObservedObject var st: AppState
    let aspect: Double
    func makeCoordinator() -> LiveScene { LiveScene() }
    func makeNSView(context: Context) -> OrbitSCNView {
        let v = OrbitSCNView(frame: .zero, options: nil)
        v.scene = context.coordinator.scene
        v.pointOfView = context.coordinator.camNode
        v.backgroundColor = .clear
        v.antialiasingMode = .multisampling4X
        v.allowsCameraControl = false
        v.wantsLayer = true
        v.layer?.isOpaque = false
        v.onOrbit = { dx, dy in MainActor.assumeIsolated { st.orbit(dx: dx, dy: dy) } }
        v.onZoom = { f in MainActor.assumeIsolated { st.zoom(by: f) } }
        let ls = context.coordinator
        v.onPan = { [weak v] dx, dy in
            MainActor.assumeIsolated {
                guard let v else { return }
                let perPx = 2 * ls.distance * ls.vtanStored / Float(max(v.bounds.height, 1))
                st.pan(world: (-Float(dx) * ls.rightVec + Float(dy) * ls.upVec) * perPx)
            }
        }
        v.onZoomAt = { [weak v] f, hit, ndc in
            MainActor.assumeIsolated {
                guard let v else { return }
                st.zoom(by: f) { rho in
                    let d = ls.distance
                    var qr: Float, qu: Float, qf: Float = 0
                    if let h = hit {
                        let q = SIMD3<Float>(Float(h.x), Float(h.y), Float(h.z)) - ls.targetPos
                        qr = simd_dot(q, ls.rightVec); qu = simd_dot(q, ls.upVec); qf = simd_dot(q, ls.fwdVec)
                    } else {
                        let a = Float(v.bounds.width / max(v.bounds.height, 1))
                        qr = Float(ndc.x) * d * ls.vtanStored * a
                        qu = Float(ndc.y) * d * ls.vtanStored
                    }
                    return (qr * ls.rightVec + qu * ls.upVec) * (d * Float(1 - rho) / max(d + qf, 0.01))
                }
            }
        }
        v.onRingDown = { a, b in MainActor.assumeIsolated { st.freeRotate && ls.ringDown(p0: a, p1: b) } }
        v.onRingDrag = { a, b, snap in
            MainActor.assumeIsolated {
                if let r = ls.ringDrag(p0: a, p1: b, snap: snap) { st.setStatus(tr("Drehung um \(["X", "Y", "Z"][r.0]): \(Int(r.1))°", "Rotation about \(["X", "Y", "Z"][r.0]): \(Int(r.1))°")) }
                else if ls.moveActive { st.setStatus(tr("Modell wird entlang der Achse verschoben.", "Moving the model along the axis.")) }
            }
        }
        v.onRingUp = {
            MainActor.assumeIsolated {
                if let d = ls.moveUp() {
                    // Modell entlang einer Achse gezogen: die Kamera folgt entgegengesetzt, das Bild bleibt, wie es beim Ziehen aussah
                    ls.resetModelRoot()
                    st.pan(world: -d)
                    return
                }
                if let r = ls.ringUp() {
                    if st.p.bgMode == "photo", st.p.ortho != true { st.keepCam = (ls.targetPos, ls.distance, st.sizeMM) }
                    st.keepHalfH = ls.distance * ls.vtanStored
                    if !st.rotateFree(axis: r.0, degrees: r.1) { st.keepHalfH = nil; st.keepCam = nil; ls.resetModelRoot() }
                }
            }
        }
        v.onHover = { node, tri in
            MainActor.assumeIsolated {
                guard st.pickingFace || st.pickingDecal || st.pickingFaceGroup || st.pickingFill, let node, let name = ls.nodes.first(where: { $0.value === node })?.key else { ls.clearHighlight(); return }
                ls.highlightFace(name: name, tri: tri, smooth: st.pickingFaceGroup && st.faceSmooth, ring: st.pickingFaceGroup && st.faceRing, sticker: st.pickingDecal)
            }
        }
        v.onPick = { w, n, node in
            MainActor.assumeIsolated {
                if st.pickingFaceGroup {
                    if let name = ls.nodes.first(where: { $0.value === node })?.key {
                        st.createFaceGroup(world: SIMD3<Float>(Float(w.x), Float(w.y), Float(w.z)), body: name)
                    }
                } else if st.pickingDecal {
                    if let name = ls.nodes.first(where: { $0.value === node })?.key {
                        st.createDecal(world: SIMD3<Float>(Float(w.x), Float(w.y), Float(w.z)), body: name)
                    }
                } else if st.pickingFace { st.laySurfaceDown(worldNormal: SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z))) }
                else if st.pickingFill { st.setFillAim(world: SIMD3<Float>(Float(w.x), Float(w.y), Float(w.z)), normal: SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z))) }
                else { st.setFocus(world: SIMD3<Float>(Float(w.x), Float(w.y), Float(w.z))) }
            }
        }
        return v
    }
    func updateNSView(_ v: OrbitSCNView, context: Context) {
        let ls = context.coordinator
        v.picking = st.pickingFocus || st.pickingFill || st.pickingFace || st.pickingDecal || st.pickingFaceGroup
        v.focusPick = st.pickingFocus
        if !(st.pickingFace || st.pickingDecal || st.pickingFaceGroup || st.pickingFill) { context.coordinator.clearHighlight() }
        let key = st.proxyID.uuidString
        let proxyChanged = ls.proxyKey != key
        if proxyChanged { ls.setProxy(st.proxy); ls.proxyKey = key }
        let studioOn = st.p.studio?.on == true      // Schnellansicht im Studio: gleichmäßiges Licht, die Softboxen zeigt nur das gerechnete Bild
        ls.update(p: st.p, specs: st.specs, env: studioOn ? nil : st.thumb(st.p.hdriFile), envFile: studioOn ? "studio" : st.p.hdriFile, aspect: aspect, texColors: st.texColors(), neutral: v.picking)
        if proxyChanged, let kc = st.keepCam {
            // Mit Hintergrundfoto bleibt die Kamera nach einer Ringdrehung exakt dort, wo sie war (Ziel und Abstand, umgerechnet auf die neue Modellgröße)
            st.keepCam = nil; st.keepHalfH = nil
            let s = (kc.size > 0 && st.sizeMM > 0) ? Float(kc.size / st.sizeMM) : 1
            let wantT = kc.target * s, wantD = kc.dist * s
            let autoD = ls.distance * Float(max(st.p.zoom, 0.05))
            if wantD > 0.001, autoD > 0.001 {
                let yaw = st.p.yaw * .pi / 180
                let base = SIMD3<Float>(0, 0, ls.dimZ * 0.45)
                let v = wantT - base
                let cy = Float(cos(-yaw)), sy = Float(sin(-yaw))
                let l = SIMD3<Float>(v.x * cy - v.y * sy, v.x * sy + v.y * cy, v.z)
                let z = Double(autoD / wantD)
                DispatchQueue.main.async {
                    var q = st.p
                    q.tx = Double(l.x); q.ty = Double(l.y); q.tz = Double(l.z); q.zoom = min(max(z, min(0.05, q.zoom)), max(10, q.zoom))
                    st.p = q
                }
            }
        } else if proxyChanged, let keep = st.keepHalfH {
            // Nach einer Drehung mit den Ringen passt die automatische Einpassung das Bild neu an das gedrehte Modell an. Damit der Ausschnitt gleich groß bleibt, wird der Zoom entsprechend korrigiert.
            st.keepHalfH = nil
            let nowH = ls.distance * ls.vtanStored
            if keep > 0, nowH > 0, abs(nowH / keep - 1) > 0.03 {
                let f = Double(nowH / keep)
                DispatchQueue.main.async { st.p.zoom = min(max(st.p.zoom * f, min(0.05, st.p.zoom)), max(10, st.p.zoom)) }
            }
        }
        for (name, node) in ls.nodes { node.isHidden = st.hidden.contains(name) }
        ls.setAxes(visible: st.showAxes)
        ls.setRings(visible: st.freeRotate)
        st.liveScene = ls
    }
}

/// Magenta-Linie um die markierten Objekte, auch wo sie verdeckt sind. Nur eine Hilfe in der Ansicht, nie im Bild.
enum SelectionOutline {
    static let color = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)      // reines RGB-Magenta, kommt an echten Modellen nicht vor
    static let device = MTLCreateSystemDefaultDevice()

    /// Bild in Ansichtsgröße: nur die Linie, sonst durchsichtig
    static func image(_ ls: LiveScene, names: Set<String>, size: CGSize, scale: CGFloat) -> NSImage? {
        guard size.width > 1, size.height > 1, !names.isEmpty, let cam = ls.camNode.camera?.copy() as? SCNCamera else { return nil }
        let scene = SCNScene()
        scene.background.contents = NSColor.clear
        let flat = SCNMaterial(); flat.lightingModel = .constant; flat.diffuse.contents = NSColor.white; flat.isDoubleSided = true
        var count = 0
        for n in names {
            guard let node = ls.nodes[n], let g = node.geometry?.copy() as? SCNGeometry else { continue }
            g.materials = [flat]
            let c = SCNNode(geometry: g); c.transform = node.worldTransform
            scene.rootNode.addChildNode(c); count += 1
        }
        guard count > 0 else { return nil }
        let cn = SCNNode(); cn.camera = cam; cn.transform = ls.camNode.worldTransform
        scene.rootNode.addChildNode(cn)
        let r = SCNRenderer(device: device, options: nil)
        r.scene = scene; r.pointOfView = cn
        let px = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let shot = r.snapshot(atTime: 0, with: px, antialiasingMode: .multisampling4X)
        guard let cg = shot.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let mask = CIImage(cgImage: cg)
        let line = mask.applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": 2.0 * scale])
            .applyingFilter("CISourceOutCompositing", parameters: ["inputBackgroundImage": mask])
        guard let rgb = color.usingColorSpace(.sRGB),
              let solid = CIFilter(name: "CIConstantColorGenerator", parameters: ["inputColor": CIColor(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent)])?.outputImage else { return nil }
        let out = solid.applyingFilter("CISourceInCompositing", parameters: ["inputBackgroundImage": line]).cropped(to: mask.extent)
        guard let done = context.createCGImage(out, from: mask.extent) else { return nil }
        return NSImage(cgImage: done, size: size)
    }
    static let context = CIContext()
}

struct SelectionOverlay: View {
    @ObservedObject var st: AppState
    let size: CGSize
    @Environment(\.displayScale) var scale
    final class Holder: ObservableObject { @Published var img: NSImage? }
    @StateObject private var h = Holder()   // gerechnet erst, nachdem die Ansicht darunter nachgezogen hat
    private var key: String {
        let cam = (try? JSONEncoder().encode(st.p)).map { String($0.hashValue) } ?? ""
        return [cam, st.proxyID.uuidString, st.selection.sorted().joined(separator: "|"), st.hidden.sorted().joined(separator: "|"), "\(size)", "\(st.liveMode)"].joined()
    }
    var body: some View {
        ZStack { if let img = h.img { Image(nsImage: img).resizable() } }
            .frame(width: size.width, height: size.height)
            .allowsHitTesting(false)
            .task(id: key) {
                try? await Task.sleep(nanoseconds: 15_000_000)
                guard !Task.isCancelled, let ls = st.liveScene else { return }
                h.img = SelectionOutline.image(ls, names: st.selection.subtracting(st.hidden), size: size, scale: scale)
            }
    }
}

/// Griff am Rand der Modellansicht: Ziehen ändert die Größe der Ansicht (Rand, unten, Ecke)
struct ViewSizeHandle: View {
    enum Kind { case right, bottom, corner }
    let kind: Kind
    let fullW: CGFloat, fullH: CGFloat       // Größe bei 100 %
    let curW: CGFloat, curH: CGFloat
    @Binding var scale: Double
    final class Holder: ObservableObject { var start: Double? }
    @StateObject private var h = Holder()
    var body: some View {
        let t: CGFloat = 14
        Rectangle().fill(Color.white.opacity(0.001))
            .overlay(kind == .corner ? Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary) : nil)
            .frame(width: kind == .bottom ? curW : t, height: kind == .right ? curH : t)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { (kind == .right ? NSCursor.resizeLeftRight : kind == .bottom ? NSCursor.resizeUpDown : NSCursor.crosshair).push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { v in
                    if h.start == nil { h.start = scale }
                    let s0 = h.start ?? scale
                    let dx = v.translation.width, dy = v.translation.height
                    var ns: CGFloat
                    switch kind {
                    case .right: ns = (fullW * CGFloat(s0) + 2 * dx) / fullW
                    case .bottom: ns = (fullH * CGFloat(s0) + 2 * dy) / fullH
                    case .corner: ns = max((fullW * CGFloat(s0) + 2 * dx) / fullW, (fullH * CGFloat(s0) + 2 * dy) / fullH)
                    }
                    scale = Double(min(max(ns, 0.25), 1.0))
                }
                .onEnded { _ in h.start = nil })
            .onTapGesture(count: 2) { scale = 1 }
            .help(tr("Ziehen verkleinert die Ansicht. Doppelklick: volle Größe.", "Dragging shrinks the view. Double-click: full size."))
    }
}

/// Lineale und Hilfslinien wie in Photoshop: aus dem Lineal oben oder links ziehen, zurück ins Lineal ziehen löscht die Linie
struct GuideOverlay: View {
    @ObservedObject var st: AppState
    let fw: CGFloat, fh: CGFloat
    final class Holder: ObservableObject { var idx: Int? = nil }
    @StateObject private var h = Holder()
    private var line: Color { hexToColor(st.guideColor) }
    private func snap(_ f: CGFloat, _ len: CGFloat) -> Double {
        // rastet in der Bildmitte ein (innerhalb von 7 Punkten)
        abs(f - 0.5) * len < 7 ? 0.5 : Double(f)
    }
    private func drag(vertical: Bool, existing: Int?) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("pframe"))
            .onChanged { v in
                if h.idx == nil {
                    if let e = existing { h.idx = e }
                    else if vertical { st.guideV.append(0); h.idx = st.guideV.count - 1 }
                    else { st.guideH.append(0); h.idx = st.guideH.count - 1 }
                }
                guard let i = h.idx else { return }
                if vertical, i < st.guideV.count { st.guideV[i] = snap(v.location.x / fw, fw) }
                if !vertical, i < st.guideH.count { st.guideH[i] = snap(v.location.y / fh, fh) }
            }
            .onEnded { _ in
                if let i = h.idx {
                    if vertical, i < st.guideV.count, st.guideV[i] < 0 || st.guideV[i] > 1 { st.guideV.remove(at: i) }
                    if !vertical, i < st.guideH.count, st.guideH[i] < 0 || st.guideH[i] > 1 { st.guideH.remove(at: i) }
                }
                h.idx = nil
            }
    }
    private func ticks(horizontal: Bool) -> some View {
        let len = horizontal ? fw : fh
        let step: CGFloat = 50
        return Canvas { ctx, size in
            var x: CGFloat = 0
            while x <= len {
                var path = Path()
                if horizontal { path.move(to: CGPoint(x: x, y: size.height)); path.addLine(to: CGPoint(x: x, y: size.height - (x.truncatingRemainder(dividingBy: 100) == 0 ? 9 : 5))) }
                else { path.move(to: CGPoint(x: size.width, y: x)); path.addLine(to: CGPoint(x: size.width - (x.truncatingRemainder(dividingBy: 100) == 0 ? 9 : 5), y: x)) }
                ctx.stroke(path, with: .color(.white.opacity(0.55)), lineWidth: 0.5)
                x += step
            }
        }
    }
    var body: some View {
        ZStack(alignment: .topLeading) {
            // Lineal oben: erzeugt waagerechte Linien
            Rectangle().fill(Color.black.opacity(0.55)).frame(width: fw, height: 14).overlay(ticks(horizontal: true))
                .contentShape(Rectangle()).offset(y: -14)
                .onHover { if $0 { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
                .gesture(drag(vertical: false, existing: nil))
            // Lineal links: erzeugt senkrechte Linien
            Rectangle().fill(Color.black.opacity(0.55)).frame(width: 14, height: fh).overlay(ticks(horizontal: false))
                .contentShape(Rectangle()).offset(x: -14)
                .onHover { if $0 { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                .gesture(drag(vertical: true, existing: nil))
            ForEach(Array(st.guideV.enumerated()), id: \.offset) { i, x in
                ZStack { Color.white.opacity(0.001); Rectangle().fill(line).frame(width: 1) }
                    .frame(width: 9, height: fh).contentShape(Rectangle())
                    .offset(x: CGFloat(x) * fw - 4.5)
                    .onHover { if $0 { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                    .gesture(drag(vertical: true, existing: i))
            }
            ForEach(Array(st.guideH.enumerated()), id: \.offset) { i, y in
                ZStack { Color.white.opacity(0.001); Rectangle().fill(line).frame(height: 1) }
                    .frame(width: fw, height: 9).contentShape(Rectangle())
                    .offset(y: CGFloat(y) * fh - 4.5)
                    .onHover { if $0 { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
                    .gesture(drag(vertical: false, existing: i))
            }
        }
        .frame(width: fw, height: fh, alignment: .topLeading)
    }
}

// Startbildschirm: gerenderter Butler nach einer Montage. Alles (Bild, Symbol, Schrift, Abstände) ist für eine
// Fläche von 776 x 827 Punkten bemessen und wächst als Einheit mit dem Fenster. Der Butler sitzt mittig
// über der Schrift, die Schatten werden am Fensterrand abgeschnitten.
struct StartScreen: View {
    let demo: () -> Void
    static let bild: NSImage? = Bundle.main.url(forResource: "Startbild", withExtension: "png").flatMap { NSImage(contentsOf: $0) }
    var body: some View {
        GeometryReader { geo in
            let f = min(geo.size.width / 776, geo.size.height / 827)
            let mitte = geo.size.width / 2, oben = (geo.size.height - 827 * f) / 2
            ZStack {
                if let b = Self.bild {
                    // 1066,3 = Mitte der Figur innerhalb des 2103 breiten Bildes
                    Image(nsImage: b).resizable().interpolation(.high)
                        .frame(width: 2103 * f, height: 1262 * f)
                        .position(x: mitte + (2103 / 2 - 1066.3) * f, y: oben + (61.6 + 1262 / 2) * f)
                        .allowsHitTesting(false)
                }
                VStack(spacing: 12 * f) {
                    Image(systemName: "cube.transparent").font(.system(size: 54 * f)).foregroundStyle(.secondary)
                    Text(tr("Modell hierher ziehen", "Drop a model here")).font(.system(size: 15 * f))
                    Text("STEP, 3MF, OBJ, GLB, STL").font(.system(size: 13 * f)).foregroundStyle(.secondary)
                    Button(action: demo) {
                        Text(tr("Demo-Projekt öffnen", "Open demo project")).font(.system(size: 13 * f, weight: .medium)).foregroundStyle(.white)
                            .padding(.horizontal, 16 * f).padding(.vertical, 8 * f)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 8 * f))
                    }.buttonStyle(.plain).padding(.top, 14 * f)
                }.fixedSize().position(x: mitte, y: oben + 601 * f)
            }.frame(width: geo.size.width, height: geo.size.height)
        }.clipped()
    }
}

struct PreviewArea: View {
    @ObservedObject var st: AppState
    @AppStorage("viewScale") private var viewScale: Double = 1
    // Platz der Werkzeugleiste als Anteil der Fläche; -1 = angedockt unter dem Bild
    @AppStorage("toolbar.x") private var barFX: Double = -1
    @AppStorage("toolbar.y") private var barFY: Double = -1
    var aspect: Double { Double(max(st.p.width, 1)) / Double(max(st.p.height, 1)) }
    var frameBG: some View {
        Group {
            if st.p.bgMode == "photo", let ph = st.photoImage {
                ZStack {
                    Color.black.overlay(Image(nsImage: ph).resizable().scaledToFill().blur(radius: CGFloat((st.p.bgPhotoBlur ?? 0) * 12))).clipped()
                    if let t = st.p.bgPhotoTilt, t > 0 {
                        // Näherung des Tilt-Shift in der Schnellansicht: unscharfe Kopie, zum Fokus hin ausgeblendet
                        let fy = st.p.bgPhotoFocusY ?? 0.6
                        let amt: (Double) -> Double = { y in min(max((abs(y - fy) - 0.06) / 0.45, 0), 1) }
                        let ys = Array(Set([0.0, 1.0, min(max(fy - 0.51, 0), 1), min(max(fy - 0.06, 0), 1), min(max(fy + 0.06, 0), 1), min(max(fy + 0.51, 0), 1)])).sorted()
                        Color.black.overlay(Image(nsImage: ph).resizable().scaledToFill().blur(radius: CGFloat((st.p.bgPhotoBlur ?? 0) * 12 + t * 14))).clipped()
                            .mask(LinearGradient(stops: ys.map { Gradient.Stop(color: Color.black.opacity(amt($0)), location: CGFloat($0)) }, startPoint: .top, endPoint: .bottom))
                    }
                }
            } else if st.p.bgMode == "color" {
                Color.white
            } else {
                switch st.previewBG {
                case .weiss: Color.white
                case .schach: Checker()
                case .grau: Color(white: 0.55)
                case .schwarz: Color.black
                }
            }
        }
    }
    private static var barStartStore = CGPoint.zero
    private var barStart: CGPoint { get { Self.barStartStore } nonmutating set { Self.barStartStore = newValue } }
    static let barBlue = Color(red: 0.094, green: 0.373, blue: 0.647)     // #185FA5
    static let barNavy = Color(red: 0.047, green: 0.267, blue: 0.486)     // #0C447C
    static let barOneRow: CGFloat = 690     // ab dieser Breite passt die Leiste in eine Zeile

    /// Werkzeug in der blauen Leiste: großes Symbol, Name darunter; weiß nur, solange es eingeschaltet ist
    func tool(_ title: String, _ icon: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            if icon != "rotate.3d" { st.freeRotate = false }      // jede andere Funktion beendet "Drehen und verschieben"
            action()
        } label: {
            VStack(spacing: 3) {
                if icon == "rotate.3d" {      // Drehringe mit vier Pfeilen: hier wird gedreht und verschoben
                    ZStack {
                        Image(systemName: icon).font(.system(size: 13))
                        ForEach([("up", 0.0, -11.0), ("down", 0.0, 11.0), ("left", -11.0, 0.0), ("right", 11.0, 0.0)], id: \.0) { a in
                            Image(systemName: "arrowtriangle.\(a.0).fill").font(.system(size: 5)).offset(x: a.1, y: a.2)
                        }
                    }.frame(height: 22)
                } else {
                    Image(systemName: icon).font(.system(size: 19)).frame(height: 22)
                }
                Text(title).font(.system(size: 11)).multilineTextAlignment(.center).lineLimit(2).fixedSize()
            }
            .foregroundStyle(active ? Self.barNavy : Color.white)
            .frame(minWidth: 40).padding(.horizontal, 5).padding(.vertical, 5)
            .background(active ? Color.white : Color.clear, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var barDivider: some View { Rectangle().fill(Color.white.opacity(0.4)).frame(width: 1, height: 34).padding(.horizontal, 3) }

    @ViewBuilder var orientTools: some View {
        tool(st.pickingFace ? tr("Jetzt Fläche\nanklicken", "Now click\na face") : tr("Fläche auf den\nBoden legen", "Lay face\non floor"), "arrow.down.to.line", active: st.pickingFace) {
            st.pickingFace.toggle(); if st.pickingFace { st.pickingFocus = false; st.pickingDecal = false; st.pickingFaceGroup = false }
        }.disabled(st.finalBusy).help(tr("Eine Fläche anklicken, sie kommt nach unten.", "Click a face, it goes to the bottom."))
        tool(tr("Drehen und\nverschieben", "Rotate and\nmove"), "rotate.3d", active: st.freeRotate) { st.freeRotate.toggle() }
            .disabled(st.finalBusy).help(tr("Ringe drehen, Pfeile verschieben. Umschalt: 15°.", "Drag rings to rotate, arrows to move. Shift: 15°."))
        tool(tr("Modell\nkippen", "Tip\nmodel"), "rotate.right", active: st.tiltOpen) { st.tiltOpen.toggle() }
            .disabled(st.finalBusy).help(tr("Um 90° kippen.", "Tip by 90°."))
            .popover(isPresented: $st.tiltOpen, arrowEdge: .bottom) {
                VStack(spacing: 8) {
                    ForEach([(0, "X"), (1, "Y"), (2, "Z")], id: \.0) { ax in
                        HStack {
                            Text(tr("Um \(ax.1)", "Around \(ax.1)")).frame(width: 44, alignment: .leading)
                            Button("−90°") { st.tilt(axis: ax.0, degrees: -90) }
                            Button("+90°") { st.tilt(axis: ax.0, degrees: 90) }
                        }.disabled(st.finalBusy)
                    }
                }
                .padding(12)
                .onAppear { st.showAxes = true }.onDisappear { st.showAxes = false }
            }
        tool(tr("Ausrichtung\nzurücksetzen", "Reset\norientation"), "arrow.counterclockwise") { st.resetOrientation() }
            .disabled(st.finalBusy || !st.orientedAway).help(tr("Ursprüngliche Ausrichtung.", "Original orientation."))
    }

    @ViewBuilder var viewTools: some View {
        tool(tr("Modell\nzentrieren", "Center\nmodel"), "scope") { st.centerModel() }.help(tr("Modell mittig ins Bild. Blickrichtung bleibt.", "Center the model in the picture. The viewing direction stays."))
        tool(st.guidesOn ? tr("Hilfslinien\nausblenden", "Hide\nguides") : tr("Hilfslinien\nzeigen", "Show\nguides"), "ruler", active: st.guidesOn) { st.guidesOn.toggle() }
            .help(tr("Löschen: Linie ins Lineal ziehen.", "To delete, drag a line into the ruler."))
        if st.guidesOn {
            HexWell(hex: st.guideColor) { st.guideColor = $0 }.help(tr("Farbe der Hilfslinien.", "Guide color."))
        }
        if st.guidesOn, !(st.guideV.isEmpty && st.guideH.isEmpty) {
            tool(tr("Linien\nlöschen", "Delete\nguides"), "trash") { st.guideV = []; st.guideH = [] }.help(tr("Alle Hilfslinien löschen.", "Delete all guides."))
        }
    }

    @ViewBuilder var historyTools: some View {
        tool(tr("Rück-\ngängig", "Undo"), "arrow.uturn.backward") { st.undo() }
            .disabled(st.undoCount == 0).help(tr("⌘Z, bis zu 50 Schritte.", "⌘Z, up to 50 steps."))
        tool(tr("Wieder-\nholen", "Redo"), "arrow.uturn.forward") { st.redo() }
            .disabled(st.redoCount == 0).help("⇧⌘Z")
        if st.p.bgMode != "color" && st.p.bgMode != "photo" {
            Picker(tr("Hintergrund", "Background"), selection: $st.previewBG) {
                ForEach(PreviewBG.allCases) { Text($0.label).tag($0) }
            }.fixedSize().pickerStyle(.menu).controlSize(.small).labelsHidden().help(tr("Vorschau-Hintergrund.", "Preview background."))
        }
    }

    /// Anfasser links an der Leiste: ziehen verschiebt, Doppelklick dockt wieder unter dem Bild an
    func grip(center: CGPoint, area: CGSize) -> some View {
        VStack(spacing: 4) {
            ForEach(0..<4, id: \.self) { _ in
                HStack(spacing: 4) { ForEach(0..<2, id: \.self) { _ in Circle().frame(width: 3, height: 3) } }
            }
        }
        .foregroundStyle(Color.white.opacity(0.65))
        .frame(width: 18, height: 46).contentShape(Rectangle())
        .onHover { $0 ? NSCursor.openHand.push() : NSCursor.pop() }
        .onTapGesture(count: 2) { barFX = -1; barFY = -1 }
        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { v in
                if st.barDrag == nil { barStart = center }
                st.barDrag = clampBar(CGPoint(x: barStart.x + v.translation.width, y: barStart.y + v.translation.height), area)
            }
            .onEnded { _ in
                if let p = st.barDrag { barFX = Double(p.x / max(area.width, 1)); barFY = Double(p.y / max(area.height, 1)) }
                st.barDrag = nil
            })
        .help(tr("Ziehen verschiebt die Leiste. Doppelklick: zurück unter das Bild.", "Drag to move the bar. Double-click: back below the image."))
    }

    /// Die Leiste bleibt immer ganz im Vorschaubereich
    func clampBar(_ p: CGPoint, _ area: CGSize) -> CGPoint {
        let hw = st.barSize.width / 2 + 6, hh = st.barSize.height / 2 + 6
        return CGPoint(x: min(max(p.x, hw), max(area.width - hw, hw)), y: min(max(p.y, hh), max(area.height - hh, hh)))
    }

    func floatingBar(oneRow: Bool, center: CGPoint = .zero, area: CGSize = .zero) -> some View {
        HStack(spacing: 4) {
        grip(center: center, area: area)
        Group {
            if oneRow {
                HStack(spacing: 1) { orientTools; barDivider; viewTools; barDivider; historyTools }
            } else {
                VStack(spacing: 2) {
                    HStack(spacing: 2) { orientTools }
                    HStack(spacing: 2) { viewTools; barDivider; historyTools }
                }
            }
        }
        }
        .environment(\.colorScheme, .dark)
        .padding(.leading, 3).padding(.trailing, 8).padding(.vertical, 5)
        .background(Self.barBlue, in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
        .fixedSize()
    }
    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color(nsColor: .underPageBackgroundColor)
                if st.modelURL == nil {
                    StartScreen { st.openDemo() }
                } else {
                    GeometryReader { geo in
                    let pad: CGFloat = 14
                    // unter dem Bild bleibt Platz für die Werkzeugleiste, sie hängt direkt an der Bildkante
                    let oneRow = geo.size.width >= Self.barOneRow
                    let barH: CGFloat = oneRow ? 66 : 128
                    // verschoben: das Bild bekommt die ganze Höhe
                    let docked = barFX < 0
                    let reserve: CGFloat = docked ? barH + 10 : 0
                    let aw = max(geo.size.width - 2 * pad, 50), ah = max(geo.size.height - 2 * pad - reserve, 50)
                    // Ein für den Schatten vergrößertes Endbild hat ein anderes Format: dann bekommt der Rahmen dessen Form, sonst blieben Balken
                    let shape: Double = st.showingFinal && !st.liveMode ? (st.previewImage?.representations.first.map { Double(max($0.pixelsWide, 1)) / Double(max($0.pixelsHigh, 1)) } ?? aspect) : aspect
                    let fullW = min(aw, ah * CGFloat(shape)), fullH = fullW / CGFloat(shape)
                    let fw = fullW * CGFloat(viewScale), fh = fullH * CGFloat(viewScale)
                    ZStack {
                        frameBG
                        if !st.proxy.isEmpty { LiveView(st: st, aspect: aspect) }
                        if let img = st.previewImage, !st.liveMode, !st.pickingFace, !st.pickingDecal, !st.pickingFaceGroup, !st.pickingFill, !st.freeRotate, !st.showAxes {
                            // deckt die Schnellansicht optisch ab, lässt Mausereignisse aber durch
                            ZStack {
                                frameBG
                                Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                            }.allowsHitTesting(false)
                        }
                        if st.highlight, !st.proxy.isEmpty, !st.loading, !st.freeRotate, !(st.showingFinal && !st.liveMode && abs(shape - aspect) > 0.01) {
                            SelectionOverlay(st: st, size: CGSize(width: fw, height: fh))
                        }
                        if st.p.bgMode == "photo", (st.p.bgPhotoTilt ?? 0) > 0 || st.pickingPhotoFocus {
                            // gelbe Fokuslinie: ganze Linie ziehbar (hoch und runter), der Punkt zeigt die Stärke (links 0 %, rechts 100 %) und lässt sich in beide Richtungen ziehen
                            let t = st.p.bgPhotoTilt ?? 0
                            ZStack {
                                Rectangle().fill(Color.yellow.opacity(0.9)).frame(width: fw, height: 1)
                                    .overlay(Color.clear.frame(width: fw, height: 20).contentShape(Rectangle())
                                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("pframe")).onChanged { v in
                                            st.p.bgPhotoFocusY = min(max(Double(v.location.y / max(fh, 1)), 0.0), 1.0)
                                            if st.p.bgPhotoTilt == nil { st.p.bgPhotoTilt = 0.5 }
                                        }))
                                HStack(spacing: 4) {
                                    Circle().fill(Color.yellow).frame(width: 14, height: 14).overlay(Circle().stroke(Color.black.opacity(0.55), lineWidth: 1))
                                    Text("\(Int((t * 100).rounded())) %").font(.caption2.monospacedDigit()).foregroundStyle(.black)
                                        .padding(.horizontal, 4).padding(.vertical, 1).background(Color.yellow.opacity(0.9), in: Capsule())
                                }
                                .contentShape(Rectangle())
                                .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("pframe")).onChanged { v in
                                    st.p.bgPhotoFocusY = min(max(Double(v.location.y / max(fh, 1)), 0.0), 1.0)
                                    st.p.bgPhotoTilt = min(max(Double((v.location.x - 20) / max(fw - 40, 1)), 0.01), 1.0)
                                })
                                .offset(x: -fw / 2 + 20 + CGFloat(t) * (fw - 40) + 22)
                            }
                            .frame(width: fw, height: 24)
                            .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
                            .offset(y: fh * CGFloat((st.p.bgPhotoFocusY ?? 0.6) - 0.5))
                            .help(tr("Linie: Fokuslage. Punkt: Stärke.", "Line: focus position. Dot: strength."))
                        }
                        if st.p.bgMode == "photo", st.pickingPhotoFocus {
                            Color.clear.contentShape(Rectangle()).frame(width: fw, height: fh)
                                .gesture(SpatialTapGesture().onEnded { v in
                                    st.p.bgPhotoFocusY = min(max(Double(v.location.y / max(fh, 1)), 0.0), 1.0)
                                    if st.p.bgPhotoTilt == nil { st.p.bgPhotoTilt = 0.5 }
                                    st.pickingPhotoFocus = false
                                })
                        }
                        if st.previewBusy || st.loading || st.texLoading {
                            BusyBadge(text: st.loading ? tr("Modell wird geladen", "Loading model") : st.texLoading ? tr("Textur wird geladen", "Loading texture") : tr("Vorschau wird berechnet", "Rendering preview"), since: st.busySince, kernelSince: st.kernelSince)
                                .padding(8).frame(width: fw, height: fh, alignment: .topLeading).allowsHitTesting(false)
                        }
                    }
                    .frame(width: fw, height: fh)
                    .clipped()
                    .overlay { if st.guidesOn { GuideOverlay(st: st, fw: fw, fh: fh) } }
                    .overlay(alignment: .trailing) { ViewSizeHandle(kind: .right, fullW: fullW, fullH: fullH, curW: fw, curH: fh, scale: $viewScale).offset(x: 7) }
                    .overlay(alignment: .bottom) { ViewSizeHandle(kind: .bottom, fullW: fullW, fullH: fullH, curW: fw, curH: fh, scale: $viewScale).offset(y: 7) }
                    .overlay(alignment: .topTrailing) {
                        if st.modelURL != nil && !st.bodies.isEmpty {
                            HStack(alignment: .top, spacing: 4) {
                                CubeArrow(icon: "house.fill", help: tr("Home-Ansicht. Rechtsklick: aktuelle Ansicht als Home.", "Home view. Right-click: use current view as home.")) { st.homeView() }
                                    .contextMenu {
                                        Button(tr("Aktuelle Ansicht als Home festlegen", "Set current view as home")) { st.setHomeToCurrent() }
                                        Button(tr("Home auf Standard zurücksetzen", "Reset home to default")) { st.resetHomeDefault() }
                                    }
                                ViewCubeView(st: st).frame(width: 96, height: 96)
                            }
                            .padding(4)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) { ViewSizeHandle(kind: .corner, fullW: fullW, fullH: fullH, curW: fw, curH: fh, scale: $viewScale).offset(x: 7, y: 7) }
                    .coordinateSpace(name: "pframe")
                    .position(x: geo.size.width / 2, y: (geo.size.height - reserve) / 2)
                    let dockPos = CGPoint(x: geo.size.width / 2, y: min((geo.size.height - reserve) / 2 + fh / 2 + 14 + barH / 2, geo.size.height - barH / 2 - 8))
                    let barPos = st.barDrag ?? (docked ? dockPos : clampBar(CGPoint(x: CGFloat(barFX) * geo.size.width, y: CGFloat(barFY) * geo.size.height), geo.size))
                    floatingBar(oneRow: oneRow, center: barPos, area: geo.size)
                        .onGeometryChange(for: CGSize.self, of: { $0.size }) { st.barSize = $0 }
                        .position(barPos)
                    }
                }
            }
        }
    }
}

struct BodyList: View {
    @ObservedObject var st: AppState
    @FocusState private var renameFocus: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(tr("Modell öffnen …", "Open model …")) { pick() }
                Spacer()
            }
            Toggle(isOn: Binding(get: { st.splitLoose }, set: { st.splitLoose = $0; st.reloadSplit() })) {
                Text(tr("Einzelne Objekte trennen", "Separate objects")).font(.callout)
            }
            .disabled(st.modelURL == nil)
            if st.mergedFrom > 0 {
                Text(tr("Nach Farbe zusammengefasst, vorher \(st.mergedFrom) Objekte.", "Grouped by color, previously \(st.mergedFrom) objects.")).font(.caption).foregroundStyle(.secondary)
                if !st.mergeForced {
                    Button(tr("Wieder alle einzeln laden", "Load all separately again")) { st.mergeBodies(false) }.buttonStyle(.link).font(.callout)
                }
            } else if st.bodies.count > 50 {
                Button(tr("Nach Farbe zusammenfassen …", "Group by color …")) { st.mergeBodies(true) }.buttonStyle(.link).font(.callout)
                    .help(tr("Fasst graue, schwarze und weiße Kleinteile je Farbton zusammen.", "Groups small gray, black and white parts by shade."))
            }
            Divider()
            HStack {
                Text(tr("Objekte", "objects")).font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Button(tr("Hervorheben", "Highlight")) { st.highlight.toggle() }.buttonStyle(.plain).font(.callout)
                    .foregroundStyle(st.highlight ? AnyShapeStyle(Color(nsColor: SelectionOutline.color)) : AnyShapeStyle(.secondary))
                    .fontWeight(st.highlight ? .semibold : .regular)
                    .help(tr("Markierte Objekte in der Vorschau umranden", "Outline selected objects in the preview"))
                    .disabled(st.bodies.isEmpty)
                    .padding(.trailing, 8)
                Button(st.hidden.isEmpty ? tr("Alle ausblenden", "Hide all") : tr("Alle einblenden", "Show all")) { st.toggleAllHidden() }.buttonStyle(.link).font(.callout)
                    .disabled(st.bodies.isEmpty || st.finalBusy)
            }
            List(st.bodiesOrdered, selection: $st.selection) { b in
                HStack(spacing: 8) {
                    Group {
                    if let sp = st.specs[b.name], sp.preset != "tex" {
                        let pr = preset(sp.preset)
                        MaterialBall(id: sp.preset, color: hexToColor(pr.colorable ? (sp.color ?? pr.defaultColor) : pr.defaultColor)).frame(width: 20, height: 20)
                            .opacity(st.hidden.contains(b.name) ? 0.35 : 1)
                    } else {
                        Circle().fill(LinearGradient(colors: swatch(b), startPoint: .topLeading, endPoint: .bottomTrailing)).frame(width: 20, height: 20)
                            .opacity(st.hidden.contains(b.name) ? 0.35 : 1)
                    }
                    }
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture(count: 2).onEnded {
                        st.selection = [b.name]      // die Kugel meint genau dieses Teil, auch wenn gerade alle markiert sind
                        DispatchQueue.main.async { st.openMatEditor(nil) }
                    })
                    .help(tr("Doppelklick: Material bearbeiten.", "Double-click: edit material."))
                    VStack(alignment: .leading, spacing: 0) {
                        if st.renamingBody == b.name {
                            TextField("Name", text: $st.bodyRenameText)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .frame(minWidth: 0, idealWidth: 60, maxWidth: .infinity)     // wächst nicht über die Spalte hinaus, sonst springt das Fenster
                                .fixedSize(horizontal: false, vertical: true)
                                .focused($renameFocus)
                                .onSubmit { st.commitRename() }
                                .onExitCommand { st.renamingBody = nil }
                                .onAppear { renameFocus = true }
                        } else {
                            Text(b.name).lineLimit(1)
                                .simultaneousGesture(TapGesture(count: 2).onEnded { st.beginRename(b.name) })
                        }
                        Text(st.specs[b.name].map { st.specName($0) } ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                    .opacity(st.hidden.contains(b.name) ? 0.4 : 1)
                    Spacer(minLength: 4)
                    let aus = st.hidden.contains(b.name)
                    Button { st.toggleHidden(b.name) } label: {
                        Image(systemName: aus ? "eye.slash" : "eye")
                            .foregroundStyle(aus ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                            .frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(st.finalBusy)
                    .help(aus ? tr("Einblenden", "Show") : tr("Ausblenden", "Hide"))
                }
                .contentShape(Rectangle())
                .contextMenu {
                    let gleich = st.sameAs(b.name), fuegbar = st.mergeCandidates(b.name), wahl = st.selectedForMerge(b.name)
                    if !wahl.isEmpty {
                        Button(tr("Ausgewählte Teile (\(wahl.count)) zu einem Teil zusammenfügen", "Join selected parts (\(wahl.count)) into one part")) { st.mergeSelected(b.name) }
                            .disabled(!st.canMerge(wahl) || st.finalBusy)
                        Divider()
                    }
                    Button(tr("Alle Teile mit diesem Material (\(gleich.count)) auswählen", "Select all parts with this material (\(gleich.count))")) { st.selection = Set(gleich) }
                    Button(tr("Alle Teile mit diesem Material (\(fuegbar.count)) zu einem einzigen Teil zusammenfügen", "Join all parts with this material (\(fuegbar.count)) into one part")) { st.mergeSame(b.name) }
                        .disabled(fuegbar.count < 2 || st.finalBusy)
                    if st.merges.contains(where: { $0.name == b.name }) {
                        Button(tr("Dieses Teil wieder in seine Einzelteile trennen", "Split this part back into its pieces")) { st.unmerge(b.name) }
                    }
                    Button(tr("Umbenennen …", "Rename …")) { st.beginRename(b.name) }
                    Divider()
                    Button { st.mergeAllMaterials() } label: {
                        Text(tr("Im ganzen Modell: gleiche Materialien zu je einem Teil zusammenfügen", "Whole model: join identical materials into one part each"))
                    }
                    .disabled(st.finalBusy)
                    if !st.merges.isEmpty { Button(tr("Alle zusammengefügten Teile wieder trennen", "Split all joined parts again")) { st.unmergeAll() } }
                    if let g = st.faceGroups.first(where: { $0.name == b.name }) {
                        Divider()
                        Button(tr("Wieder mit dem Objekt vereinen", "Merge back into the object")) { st.removeFaceGroup(g) }
                    }
                }
                .tag(b.name)
            }
            .listStyle(.inset)
            Text(tr("Mehrfachauswahl mit ⌘ oder ⇧.", "Multi-select with ⌘ or ⇧.")).font(.caption).foregroundStyle(.secondary)
            Divider()
            Text(tr("Einzelne Flächen", "Single faces")).font(.subheadline).foregroundStyle(.secondary)
            Button { st.startFaceGroup() } label: {
                Label(st.pickingFaceGroup ? tr("Fläche anklicken …", "Click a face …") : tr("Fläche als eigenes Objekt abtrennen", "Separate face as its own object"), systemImage: "square.on.square.dashed")
            }
            .disabled(st.modelURL == nil || st.loading || st.finalBusy)
            FlexSegments(options: [(0, tr("Eben", "Flat")), (1, tr("Mit Rundung", "With rounding")), (2, tr("Ganzer Umfang", "Full circumference"))], selection: Binding(
                get: { st.faceRing ? 2 : (st.faceSmooth ? 1 : 0) },
                set: { v in st.faceRing = v == 2; st.faceSmooth = v == 1 }))
            if !st.faceGroups.isEmpty {
                ForEach(st.faceGroups) { g in
                    HStack {
                        Text(g.name).font(.caption).lineLimit(1)
                        Spacer()
                        Button { st.removeFaceGroup(g) } label: { Label(tr("Wieder vereinen", "Merge back"), systemImage: "arrow.uturn.backward") }
                            .controlSize(.small)
                    }
                }
            }
        }
        .padding(12)
    }
    func swatch(_ b: ModelBody) -> [Color] {
        guard let s = st.specs[b.name] else { return [.gray, .gray] }
        let pr = preset(s.preset)
        if s.preset == "tex", let t = s.tex, let c = st.texColors()[t.id] { let col = Color(nsColor: c); return [col.opacity(0.75), col] }
        if pr.colorable, let c = s.color { return [hexToColor(c).opacity(0.75), hexToColor(c)] }
        return pr.swatch
    }
    func pick() {
        let p = NSOpenPanel()
        p.allowedContentTypes = ["step", "stp", "3mf", "obj", "glb", "gltf", "stl"].compactMap { UTType(filenameExtension: $0) }
        p.allowsMultipleSelection = false
        if p.runModal() == .OK, let u = p.url { st.open(u) }
    }
}


/// Merkt sich die Farbe, die der Mac-Farbwähler zuletzt geliefert hat. Gibt man sie unverändert zurück,
/// bleibt der Farbwähler im gewählten Modus (zum Beispiel CMYK) und springt nicht auf RGB zurück.
final class PickerColorCache {
    static let shared = PickerColorCache()
    var color: Color?
    var hex = ""
}

/// Ziehen zum Umsortieren der Zuletzt-Liste
enum RecentDrag { static var current: String? }
struct RecentDropDelegate: DropDelegate {
    let target: String
    let st: AppState
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func validateDrop(info: DropInfo) -> Bool { RecentDrag.current != nil }
    func performDrop(info: DropInfo) -> Bool {
        guard let d = RecentDrag.current else { return false }
        defer { RecentDrag.current = nil }
        st.moveRecent(d, to: target)
        return true
    }
}

/// Ziehen aus „Zuletzt benutzt“ in die Favoriten
struct FavoriteDropDelegate: DropDelegate {
    let st: AppState
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }
    func validateDrop(info: DropInfo) -> Bool { RecentDrag.current != nil }
    func performDrop(info: DropInfo) -> Bool {
        guard let d = RecentDrag.current else { return false }
        defer { RecentDrag.current = nil }
        st.favHDRIs.insert(d)
        return true
    }
}

/// Eine Beleuchtung als Vorschaubild; in der Zuletzt-Liste ziehbar
struct HDRIThumb: View {
    @ObservedObject var st: AppState
    let f: String
    let favorite: Bool
    var body: some View {
        let tile = Button { st.selectHDRI(f) } label: {
            VStack(spacing: 2) {
                Color.clear.aspectRatio(2, contentMode: .fit)
                    .overlay {
                        if let t = st.thumb(f) { Image(nsImage: t).resizable().aspectRatio(contentMode: .fill) } else { Color.gray.opacity(0.3) }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.accentColor, lineWidth: st.p.hdriFile == f ? 3 : 0))
                Text(hdriName(f)).font(.system(size: 9)).lineLimit(1)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).help(hdriName(f))
        .overlay(alignment: .topLeading) { StarButton(on: st.favHDRIs.contains(f)) { st.toggleFav(hdri: f) }.padding(3) }
        .overlay(alignment: .topTrailing) {
            if !favorite {   // bei Favoriten reicht der Stern zum Entfernen
                Button { st.removeRecent(f) } label: {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 16, height: 16).background(Circle().fill(Color.black.opacity(0.65)))
                }.buttonStyle(.plain).padding(3).help(tr("Aus der Liste entfernen", "Remove from list"))
            }
        }
        if favorite { tile } else {
            tile.onDrag { RecentDrag.current = f; return NSItemProvider(object: f as NSString) }
                .onDrop(of: [.plainText], delegate: RecentDropDelegate(target: f, st: st))
        }
    }
}

/// Beleuchtungen in drei Spalten, alle direkt sichtbar
struct HDRIGrid: View {
    @ObservedObject var st: AppState
    let files: [String]
    let favorite: Bool
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
            ForEach(files.filter { FileManager.default.fileExists(atPath: $0) || !$0.hasPrefix("/") }, id: \.self) { f in
                HDRIThumb(st: st, f: f, favorite: favorite)
            }
        }
    }
}

/// Preset-Knopf: Klick wendet an, Doppelklick benennt um
struct PresetNameButton: View {
    @ObservedObject var st: AppState
    let pid: UUID
    let name: String
    let icon: String
    let apply: () -> Void
    let rename: (String) -> Void
    @FocusState private var focus: Bool
    var body: some View {
        if st.renamingPreset == pid {
            TextField("Name", text: $st.presetRenameText)
                .textFieldStyle(.roundedBorder)
                .focused($focus)
                .onSubmit {
                    let n = st.presetRenameText.trimmingCharacters(in: .whitespaces)
                    st.renamingPreset = nil
                    if !n.isEmpty { rename(n) }
                }
                .onExitCommand { st.renamingPreset = nil }
                .onAppear { focus = true }
        } else {
            // Ein Klick wendet an, ein Doppelklick benennt nur um (der Einzelklick feuert erst, wenn kein zweiter folgt)
            Label(name, systemImage: icon)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.1)))
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { st.presetRenameText = name; st.renamingPreset = pid }
                .onTapGesture { apply() }
                .help(tr("Klick: anwenden. Doppelklick: umbenennen.", "Click: apply. Double-click: rename."))
        }
    }
}

/// Stimmt die Farbe noch mit Ausgangsfarbe + Reglern überein? Sonst hat sie jemand anders gesetzt und die Regler stehen wieder auf 0.
func colorAdjValid(_ spec: MatSpec) -> Bool {
    guard let b = spec.colorBase, let c = spec.color else { return false }
    return adjustedHex(b, spec.colorShift ?? 0, spec.colorSat ?? 0).uppercased() == c.uppercased()
}
func colorAdjBase(_ spec: MatSpec, _ pr: Preset) -> (String, Double) {
    if colorAdjValid(spec), let b = spec.colorBase { return (b, spec.colorSat ?? 0) }
    return (spec.color ?? pr.defaultColor, 0)
}

/// Regler Dunkler/Heller, in der Materialkarte und im Bearbeiten-Fenster
struct BrightnessRow: View {
    @ObservedObject var st: AppState
    let spec: MatSpec
    var body: some View {
        SliderRow(title: tr("Helligkeit", "Brightness"), value: Binding(
            get: { colorAdjValid(spec) ? (spec.colorShift ?? 0) * 100 : 0 },
            set: { v in
                let (base, sat) = colorAdjBase(spec, preset(spec.preset))
                let sh = v / 100
                st.edit { $0.colorBase = base; $0.colorShift = sh; $0.colorSat = sat; $0.color = adjustedHex(base, sh, sat) }
            }), range: -100...100, unit: " %", standard: 0)
            .help(tr("Mitte: eingestellte Farbe.", "Center: the chosen color."))
    }
}

struct SaturationRow: View {
    @ObservedObject var st: AppState
    let spec: MatSpec
    var body: some View {
        SliderRow(title: tr("Sättigung", "Saturation"), value: Binding(
            get: { colorAdjValid(spec) ? (spec.colorSat ?? 0) * 100 : 0 },
            set: { v in
                let (base, _) = colorAdjBase(spec, preset(spec.preset))
                let sh = colorAdjValid(spec) ? (spec.colorShift ?? 0) : 0
                let sat = v / 100
                st.edit { $0.colorBase = base; $0.colorShift = sh; $0.colorSat = sat; $0.color = adjustedHex(base, sh, sat) }
            }), range: -100...100, unit: " %", standard: 0)
    }
}

struct MaterialCard: View {
    @ObservedObject var st: AppState
    let cols = [GridItem(.adaptive(minimum: 86), spacing: 8)]
    /// Das gewählte Material aus der Materialbibliothek, falls es von dort stammt
    func stdOf(_ s: MatSpec) -> StdMat? { stdMaterials.first { $0.id == s.std } }
    func colorRow(_ spec: MatSpec) -> some View {
        let pr = preset(spec.preset)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(tr("Farbe", "Color")).font(.callout)
                HexWell(hex: spec.color ?? pr.defaultColor) { h in st.edit { $0.color = h; $0.colorBase = nil; $0.colorShift = nil; $0.colorSat = nil } }
            }
            VStack(alignment: .leading, spacing: 4) {
              ForEach(0..<3, id: \.self) { row in
              HStack(spacing: 3) {
                ForEach(row * 15 ..< row * 15 + 15, id: \.self) { i in
                    let hex = st.quickColorHex[i]
                    let sel = spec.color?.uppercased() == hex.uppercased()
                    Circle().fill(hexToColor(hex)).aspectRatio(1, contentMode: .fit).frame(maxWidth: 19, maxHeight: 19)
                        .padding(.leading, i % 15 == 3 || i % 15 == 12 ? 4 : 0)      // Lücken um die Farbfamilien
                        .overlay(Circle().stroke(Color.primary.opacity(sel ? 0.9 : 0.25), lineWidth: sel ? 2 : 1))
                        .contentShape(Circle())
                        .onTapGesture(count: 2) {
                            QuickColorEditor.shared.begin(initial: st.quickColorHex[i]) { h in st.quickColorHex[i] = h }
                        }
                        .onTapGesture { st.edit { $0.color = hex; $0.colorBase = nil; $0.colorShift = nil; $0.colorSat = nil } }
                        .help(st.quickColorNames[i] + " (" + hex.uppercased() + tr("Klick: setzen. Doppelklick: belegen. Rechtsklick: umbenennen.", "Click: apply. Double-click: assign. Right-click: rename."))
                        .contextMenu {
                            Button(tr("Name ändern …", "Rename …")) { st.renameQuickColor(i) }
                            Button(tr("Auf Standardfarbe und -namen zurücksetzen", "Reset to default color and name")) { st.quickColorHex[i] = quickColors[i].1; st.quickColorNames[i] = quickColors[i].0 }
                        }
                }
              }
              }
            }
            BrightnessRow(st: st, spec: spec)
            SaturationRow(st: st, spec: spec)
        }
    }
    var body: some View {
        Card(title: "Material" + (st.selection.count > 1 ? tr(" (\(st.selection.count) Objekte)", " (\(st.selection.count) objects)") : ""), id: "material") {
            if let spec = st.selectedSpec {
                Button { st.showMaterialLib = true } label: {
                    Label(tr("Eigene Materialien (\(st.matPresets.count + st.library.materials.count))", "My materials (\(st.matPresets.count + st.library.materials.count))"), systemImage: "square.grid.3x3.fill").frame(maxWidth: .infinity)
                }.controlSize(.large)
                Button { st.showOnlineLib = true } label: {
                    Label {
                        VStack(spacing: 0) {
                            Text(tr("Online-Bibliothek", "Online library"))
                            Text(tr("Poly Haven und ambientCG", "Poly Haven and ambientCG")).font(.caption2).foregroundStyle(.secondary)
                        }
                    } icon: { Image(systemName: "network") }.frame(maxWidth: .infinity)
                }
                Text(tr("Gewählt: ", "Selected: ") + st.specName(spec)).font(.caption).foregroundStyle(.secondary)
                if spec.preset == "tex", let t = spec.tex {
                    TexControls(st: st, spec: spec, t: t)
                    Divider()
                }
                Text(tr("Schnellwahl", "Quick selection")).font(.subheadline).foregroundStyle(.secondary)
                LazyVGrid(columns: cols, spacing: 8) {
                    ForEach(presets.filter { $0.id != "tex" && $0.id != "black_anodized" }) { pr in      // eloxiert gibt es in der Bibliothek
                        Button { st.setPreset(pr.id) } label: {
                            VStack(spacing: 3) {
                                MaterialBall(id: pr.id, color: hexToColor(st.colorAfter(spec, pr.id) ?? pr.defaultColor))
                                    .frame(width: 38, height: 38)
                                    .overlay(Circle().stroke(Color.primary.opacity(spec.preset == pr.id && spec.std == nil ? 0.9 : 0.15), lineWidth: spec.preset == pr.id && spec.std == nil ? 2.5 : 1))
                                Text(pr.name).font(.caption2).multilineTextAlignment(.center).lineLimit(2).frame(height: 26, alignment: .top)
                            }.frame(maxWidth: .infinity)
                        }.buttonStyle(.plain)
                        .simultaneousGesture(TapGesture(count: 2).onEnded { st.openMatEditor(nil) })
                        .help(tr("Doppelklick: bearbeiten.", "Double-click: edit."))
                        .contextMenu {
                            Button(tr("Bearbeiten …", "Edit …")) { st.setPreset(pr.id); st.openMatEditor(nil) }
                            if st.quickMats[pr.id] != nil {
                                Button(tr("Auf Original zurücksetzen", "Reset to original")) { st.quickMats[pr.id] = nil; st.setPreset(pr.id) }
                            }
                        }
                    }
                    // Das Material, das dem gewählten Objekt gerade zugewiesen ist
                    VStack(spacing: 3) {
                        SpecSwatch(spec: spec, lib: st.library, size: 38)
                            .overlay(Circle().stroke(Color.accentColor, lineWidth: 2.5))
                        Text(tr("Aktuell", "Current")).font(.caption2.bold()).foregroundStyle(Color.accentColor).frame(height: 26, alignment: .top)
                    }
                    .frame(maxWidth: .infinity).contentShape(Rectangle())
                    .onTapGesture(count: 2) { st.editCurrentMaterial() }
                    .help(st.specName(spec) + (spec.preset == "tex" ? ". Regler stehen darunter." : ". Doppelklick: bearbeiten."))
                }
                let pr = preset(spec.preset)
                if pr.colorable {
                    colorRow(spec)
                } else if pr.tintable {
                    Toggle(tr("Eigene Tönung", "Own tint"), isOn: Binding(
                        get: { spec.color != nil },
                        set: { on in st.edit {
                            $0.color = on ? pr.defaultColor : nil
                            if !on { var e = $0.extra ?? [:]; e["tint"] = nil; $0.extra = e.isEmpty ? nil : e }
                        } }))
                    if spec.color != nil {
                        colorRow(spec)
                        SliderRow(title: tr("Stärke der Tönung", "Tint strength"), value: Binding(
                            get: { (spec.extra?["tint"] ?? 1) * 100 },
                            set: { v in st.edit { var e = $0.extra ?? [:]; e["tint"] = v >= 99.5 ? nil : v / 100; $0.extra = e.isEmpty ? nil : e } }),
                            range: 0...100, unit: " %", standard: 100)
                    }
                }
                if spec.preset == "emissive" {
                    SliderRow(title: tr("Leuchtkraft", "Glow"), value: Binding(
                        get: { glowPercent(spec.extra?["glow"] ?? 4.0) },
                        set: { v in st.edit { var e = $0.extra ?? [:]; e["glow"] = glowStrength(v); $0.extra = e } }),
                        range: 0...100, typed: 0...250, unit: " %", standard: 50, snapZero: false)
                }
                if spec.preset != "tex" && spec.preset != "emissive" {
                    SliderRow(title: tr("Oberfläche", "Surface"), value: Binding(
                        get: { spec.roughness ?? pr.defaultRough },
                        set: { v in st.edit { $0.roughness = v } }), range: 0.0...1.0,
                        display: { $0 < 0.15 ? tr("spiegelnd", "mirror") : ($0 < 0.4 ? tr("glänzend", "glossy") : ($0 < 0.7 ? tr("seidenmatt", "satin") : tr("matt", "matte"))) }, typeScale: 100, onReset: { st.edit { $0.roughness = stdOf($0)?.rough } })
                    HStack { Text(tr("glänzend", "glossy")).font(.caption2); Spacer(); Text(tr("matt", "matte")).font(.caption2) }.foregroundStyle(.secondary)
                }
                if spec.preset == "brushed" || spec.preset == "brushed_alu" {
                    Text(tr("Strichrichtung", "Brush direction")).font(.callout)
                    FlexSegments(options: [(0, tr("Längs", "Lengthwise")), (1, tr("Quer", "Crosswise")), (2, tr("Hoch", "Upright")), (3, tr("Rund", "Round"))], selection: Binding(
                        get: { Int(spec.extra?["brush_dir"] ?? 0) },
                        set: { v in st.edit { var e = $0.extra ?? [:]; e["brush_dir"] = Double(v); $0.extra = e } }))
                    Text(tr("„Rund“: Kreise um die senkrechte Achse.", "“Round”: circles around the vertical axis.")).font(.caption2).foregroundStyle(.secondary)
                    SliderRow(title: tr("Feinheit der Striche", "Stroke fineness"), value: Binding(
                        get: { spec.extra?["brush_fine"] ?? 1.0 },
                        set: { v in st.edit { var e = $0.extra ?? [:]; e["brush_fine"] = v; $0.extra = e } }), range: 0.3...4.0, typed: 0.05...20, format: "%.1f", onReset: { st.edit { var e = $0.extra ?? [:]; e["brush_fine"] = stdOf($0)?.extra["brush_fine"]; $0.extra = e.isEmpty ? nil : e } })
                    Text(tr("Rechts = feiner.", "Right = finer.")).font(.caption2).foregroundStyle(.secondary)
                }
                if spec.preset == "translucent" || (spec.extra?["trans"] ?? 0) > 0 {
                    SliderRow(title: tr("Durchsichtigkeit", "Transparency"), value: Binding(
                        get: { spec.extra?["trans"] ?? 0.9 },
                        set: { v in st.edit { var e = $0.extra ?? [:]; e["trans"] = v; $0.extra = e } }), range: 0.0...1.0, format: "%.2f", onReset: { st.edit { var e = $0.extra ?? [:]; e["trans"] = stdOf($0)?.extra["trans"]; $0.extra = e.isEmpty ? nil : e } })
                }
                Divider()
                Text(tr("Als eigenes Material speichern", "Save as own material")).font(.subheadline).foregroundStyle(.secondary)
                HStack {
                    TextField("Name", text: $st.newMatName).textFieldStyle(.roundedBorder).onSubmit { st.saveMatPreset() }
                    Button(tr("Speichern", "Save")) { st.saveMatPreset() }
                }
            } else {
                Text(tr("Links ein Objekt wählen.", "Select an object on the left.")).foregroundStyle(.secondary)
            }
        }
    }
}

final class RenderProgress: ObservableObject {
    static let shared = RenderProgress()
    @Published var value = 0.0
    @Published var phase = ""
    @Published var eta = ""
    @Published var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled   // Energiesparmodus bremst das Rendern
    private init() {
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled }
        }
    }
}
struct RenderProgressBlock: View {
    @ObservedObject var pr = RenderProgress.shared
    let cancel: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ProgressView(value: pr.value < 0.01 ? nil : pr.value).progressViewStyle(.linear)
            HStack {
                Text(pr.value < 0.01 ? tr("Szene wird vorbereitet …", "Preparing scene …") : pr.phase).font(.caption).lineLimit(1).truncationMode(.tail)
                Spacer()
                if pr.value >= 0.01 { Text("\(Int(pr.value * 100)) %").font(.caption.monospacedDigit()) }
            }
            HStack {
                Text(pr.eta).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                Spacer()
                Button(tr("Rendern abbrechen", "Cancel rendering"), action: cancel).controlSize(.small)
            }.frame(height: 22)
        }
    }
}
/// Fortschrittsbalken mit sichtbarer Bahn (so sieht man, wo 100 % sind). value = nil: Bewegung ohne Prozentangabe.
struct StatusTrack: View {
    var value: Double?
    var ink: Color
    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(ink.opacity(0.22))
            Capsule().strokeBorder(ink.opacity(0.55), lineWidth: 1)
            GeometryReader { g in
                if let v = value {
                    Capsule().fill(ink).frame(width: max(8, g.size.width * CGFloat(min(max(v, 0), 1))))
                } else {
                    TimelineView(.animation) { tl in
                        let t = tl.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                        let w = g.size.width * 0.3
                        Capsule().fill(ink).frame(width: w).offset(x: (g.size.width + w) * CGFloat(t) - w)
                    }
                }
            }
            .clipShape(Capsule())
        }
        .frame(width: 140, height: 8)
    }
}

struct StatusProgress: View {
    @ObservedObject var pr = RenderProgress.shared
    var ink: Color? = nil
    var body: some View {
        HStack(spacing: 14) {
            StatusTrack(value: pr.value < 0.01 ? nil : pr.value, ink: ink ?? Color.accentColor)
            if pr.value < 0.01 {
                Text(tr("Szene wird vorbereitet …", "Preparing scene …")).foregroundStyle(ink ?? Color.secondary).lineLimit(1).fixedSize()
            } else {
                Text("\(Int(pr.value * 100)) %").monospacedDigit().foregroundStyle(ink ?? Color.secondary).frame(width: 40, alignment: .trailing)
            }
            if !pr.eta.isEmpty { Text(pr.eta).monospacedDigit().foregroundStyle(ink ?? Color.secondary).lineLimit(1).fixedSize() }
        }
    }
}

struct StudioControls: View {
    @ObservedObject var st: AppState
    func boxBind<T>(_ i: Int, _ kp: WritableKeyPath<SoftBox, T>) -> Binding<T> {
        Binding(get: { (st.p.studio ?? StudioLight()).boxes[i][keyPath: kp] },
                set: { v in var s = st.p.studio ?? StudioLight(); s.boxes[i][keyPath: kp] = v; st.p.studio = s })
    }
    static func presetPath(_ file: String) -> String { HDRILib.resolve(file) }
    /// Gruppe, in der „Zurück“ und „Weiter“ durch die Spiegelungsbilder blättern (wie bein der HDRI-Beleuchtung)
    var reflCategory: String {
        if st.hdriStepFavsOnly { return tr("Favoriten", "Favorites") }
        guard let f = (st.p.studio ?? StudioLight()).reflFile else { return tr("Fotostudios", "Photo studios") }
        if !st.hdriCat.isEmpty && st.hdriList(st.hdriCat).contains(f) { return st.hdriCat }
        return (hdriCategories + [tr("Eigene", "Own")]).first { st.hdriList($0).contains(f) } ?? tr("Alle", "All")
    }
    func stepRefl(_ d: Int) {
        var s = st.p.studio ?? StudioLight()
        let group = reflCategory
        if group == tr("Favoriten", "Favorites") {
            let list = st.hdriList(group)
            guard !list.isEmpty else { st.setStatus(tr("Keine Favoriten markiert.", "No favorites marked."), error: true); return }
            let i = s.reflFile.flatMap { list.firstIndex(of: $0) } ?? (d > 0 ? -1 : 0)
            s.reflFile = list[((i + d) % list.count + list.count) % list.count]
        } else {
            guard let (cat, file) = HDRIStep.next(s.reflFile ?? "", d, category: group, chain: hdriCategories + [tr("Eigene", "Own")], list: st.hdriList) else { return }
            st.hdriCat = cat
            s.reflFile = file
        }
        st.p.studio = s
    }
    func reflThumb(_ f: String) -> String? {
        if let h = st.library.hdris.first(where: { $0.file == f }) { return h.thumb }
        let n = ((f as NSString).lastPathComponent as NSString).deletingPathExtension
        return st.cacheDir + "/" + n + ".png"
    }
    var reflName: String {
        guard let f = (st.p.studio ?? StudioLight()).reflFile else { return tr("Kein Bild gewählt", "No image chosen") }
        return hdriName(f)
    }
    var body: some View {
        Group {
            Divider()
            Text(tr("Boden und Hintergrund: Reiter „Rendern“.", "Floor and background: “Render” tab.")).font(.caption).foregroundStyle(.secondary)
            Divider()
            Text(tr("Softboxen", "Softboxes")).font(.subheadline).foregroundStyle(.secondary)
            ForEach(0..<StudioLight.names.count, id: \.self) { i in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Toggle(StudioLight.names[i], isOn: boxBind(i, \.on)).font(.callout)
                        Spacer()
                        HexWell(hex: (st.p.studio ?? StudioLight()).boxes[i].color) { h in var s = st.p.studio ?? StudioLight(); s.boxes[i].color = h; st.p.studio = s }
                            .help(tr("Farbton der Softbox. Rechtsklick: Farbe kopieren oder einfügen.", "Softbox color. Right-click: copy or paste color."))
                    }
                    .contentShape(Rectangle())
                    .contextMenu {
                        Button(tr("Farbe kopieren", "Copy color")) { st.copiedBoxColor = (st.p.studio ?? StudioLight()).boxes[i].color }
                        Button(tr("Farbe einfügen", "Paste color")) {
                            if let c = st.copiedBoxColor { var s = st.p.studio ?? StudioLight(); s.boxes[i].color = c; st.p.studio = s }
                        }.disabled(st.copiedBoxColor == nil)
                        Button(tr("Farbe in alle anderen Softboxen einfügen", "Paste color into all other softboxes")) {
                            let c = (st.p.studio ?? StudioLight()).boxes[i].color
                            var s = st.p.studio ?? StudioLight()
                            for j in s.boxes.indices where j != i { s.boxes[j].color = c }
                            st.p.studio = s
                        }
                    }
                    if (st.p.studio ?? StudioLight()).boxes[i].on {
                        SliderRow(title: tr("Helligkeit", "Brightness"), value: boxBind(i, \.ev), range: -3...3, typed: -5...5, format: "%+.1f", unit: " EV", standard: StudioLight.defaults[i].ev)
                        SliderRow(title: tr("Position: Seite (links / rechts)", "Position: side (left / right)"), value: boxBind(i, \.side), range: -180...180, unit: "°", standard: StudioLight.defaults[i].side)
                        SliderRow(title: tr("Position: Standhöhe über dem Boden", "Position: height above floor"), value: boxBind(i, \.height), range: -5...89, unit: "°", standard: StudioLight.defaults[i].height)
                        SliderRow(title: tr("Position: Abstand zum Modell", "Position: distance to model"), value: boxBind(i, \.dist), range: 0.8...5, typed: 0.3...20, format: "%.1f", unit: "×", standard: StudioLight.defaults[i].dist)
                        SliderRow(title: tr("Größe der Softbox", "Softbox size"), value: Binding(
                            get: { let b = (st.p.studio ?? StudioLight()).boxes[i]; return max(b.w, b.h) },
                            set: { v in
                                var s = st.p.studio ?? StudioLight()
                                let m = max(s.boxes[i].w, s.boxes[i].h, 0.01)
                                s.boxes[i].w *= v / m; s.boxes[i].h *= v / m
                                st.p.studio = s
                            }), range: 0.2...3, typed: 0.05...20, format: "%.1f", unit: "×", standard: max(StudioLight.defaults[i].w, StudioLight.defaults[i].h))
                    }
                }
                .padding(.vertical, 2)
                if i < StudioLight.names.count - 1 { Divider() }
            }
            Text(tr("0° vorne, 90° rechts, 180° hinten.", "0° front, 90° right, 180° back.")).font(.caption2).foregroundStyle(.secondary)
            Divider()
            Text(tr("Spiegelung mit HDRI-Bild", "Reflection with HDRI image")).font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button { st.hdriPickForReflection = true; st.showHDRILib = true } label: {
                    Group {
                        if let f = (st.p.studio ?? StudioLight()).reflFile {
                            ThumbView(path: reflThumb(f)).frame(width: 96, height: 48).clipShape(RoundedRectangle(cornerRadius: 5))
                        } else {
                            RoundedRectangle(cornerRadius: 5).strokeBorder(Color.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [4])).frame(width: 96, height: 48)
                        }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help(tr("Bild wählen", "Choose image"))
                VStack(alignment: .leading, spacing: 4) {
                    Text((st.p.studio?.reflFile == nil ? "" : reflCategory + " · ") + reflName).font(.caption).lineLimit(2)
                    VStack(alignment: .leading, spacing: 4) {      // untereinander, damit nichts abgeschnitten wird
                        Button(tr("Alle Bilder …", "All images …")) { st.hdriPickForReflection = true; st.showHDRILib = true }.controlSize(.small)
                        if (st.p.studio ?? StudioLight()).reflFile != nil {
                            Button(tr("Entfernen", "Remove")) { var s = st.p.studio ?? StudioLight(); s.reflFile = nil; st.p.studio = s }.controlSize(.small)
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                Button(tr("◀ Zurück", "◀ Back")) { stepRefl(-1) }.controlSize(.small)
                Button(tr("Weiter ▶", "Next ▶")) { stepRefl(1) }.controlSize(.small)
                if let f = (st.p.studio ?? StudioLight()).reflFile {
                    Button(st.favHDRIs.contains(f) ? tr("★ Favorit", "★ Favorite") : tr("☆ Favorit", "☆ Favorite")) { st.toggleFav(hdri: f) }.controlSize(.small)
                }
                Toggle(tr("nur Favoriten", "favorites only"), isOn: $st.hdriStepFavsOnly).toggleStyle(.checkbox).font(.caption)
                Text("\(st.favHDRIs.count)").font(.caption).foregroundStyle(.secondary)
            }
            .help(tr("Blättert durch die Gruppe des Bildes.", "Steps through the image’s group."))
            if (st.p.studio ?? StudioLight()).reflFile != nil {
                SliderRow(title: tr("Spiegelung: Helligkeit", "Reflection: brightness"), value: Binding(get: { (st.p.studio ?? StudioLight()).reflEV ?? 0 }, set: { v in var s = st.p.studio ?? StudioLight(); s.reflEV = v; st.p.studio = s }), range: -3...3, typed: -5...5, format: "%+.1f", unit: " EV", standard: 0)
                SliderRow(title: tr("Spiegelung: seitlich schieben", "Reflection: move sideways"), value: Binding(get: { ((st.p.studio ?? StudioLight()).reflRot ?? 180) - 180 }, set: { v in var s = st.p.studio ?? StudioLight(); s.reflRot = v + 180; st.p.studio = s }), range: -180...180, format: "%+.0f", unit: "°", standard: 0)
                SliderRow(title: tr("Spiegelung: höher / tiefer schieben", "Reflection: move up / down"), value: Binding(get: { (st.p.studio ?? StudioLight()).reflTilt ?? 0 }, set: { v in var s = st.p.studio ?? StudioLight(); s.reflTilt = v; st.p.studio = s }), range: -80...80, unit: "°", standard: 0)
                SliderRow(title: tr("Spiegelung: Weichheit", "Reflection: softness"), value: Binding(get: { ((st.p.studio ?? StudioLight()).reflSoft ?? 0) * 100 }, set: { v in var s = st.p.studio ?? StudioLight(); s.reflSoft = v / 100; st.p.studio = s }), range: 0...100, unit: " %", standard: 0)
                SliderRow(title: tr("Spiegelung: Sättigung", "Reflection: saturation"), value: Binding(get: { ((st.p.studio ?? StudioLight()).reflColor ?? 0) * 100 }, set: { v in var s = st.p.studio ?? StudioLight(); s.reflColor = v / 100; st.p.studio = s }), range: 0...100, unit: " %", standard: 0)
                SliderRow(title: tr("Spiegelung: Größe", "Reflection: size"), value: Binding(get: { (st.p.studio ?? StudioLight()).reflScale ?? 1 }, set: { v in var s = st.p.studio ?? StudioLight(); s.reflScale = v; st.p.studio = s }), range: 0.3...4, typed: 0.1...10, format: "%.1f", unit: "×", standard: 1)
            }
            Text(tr("Nur Spiegelung, keine Beleuchtung.", "Reflection only, no lighting.")).font(.caption2).foregroundStyle(.secondary)
            Divider()
            SliderRow(title: tr("Bodenschatten", "Floor shadow"), value: Binding(get: { st.p.shadow * 100 }, set: { st.p.shadow = $0 / 100 }), range: 0...150, typed: 0...200, unit: " %", standard: 100)
            SliderRow(title: tr("Grundhelligkeit des Raums", "Room base brightness"), value: Binding(get: { (st.p.studio ?? StudioLight()).ambient }, set: { v in var s = st.p.studio ?? StudioLight(); s.ambient = v; st.p.studio = s }), range: -3...3, typed: -5...5, format: "%+.1f", unit: " EV", standard: 0)
            Button(tr("Standard-Studio wiederherstellen", "Restore default studio")) {
                var s = st.p.studio ?? StudioLight(); s.boxes = StudioLight.defaults; s.ambient = 0
                s.reflFile = nil; s.reflEV = nil; s.reflRot = nil; s.reflScale = nil; s.reflTilt = nil; s.reflSoft = nil; s.reflColor = nil   // auch das Spiegelungsbild entfernen
                st.p.studio = s
            }.controlSize(.small)
        }
    }
}

/// Blau abgesetzte Knöpfe, die nicht zwischen den anderen untergehen
struct BlueTileStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .lineLimit(1).minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.accentColor.opacity(configuration.isPressed ? 0.45 : 0.22)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor, lineWidth: 1.5))
            .contentShape(Rectangle())
    }
}

/// Drehender offener Kreis mit Text, erst nach einer halben Sekunde, damit kurze Rechnungen nicht flackern
struct BusyBadge: View {
    let text: String
    let since: Date?
    var kernelSince: Date? = nil
    static let once = tr("Einmalig: Grafikkarte wird vorbereitet, bis zu 1 Minute", "One time only: preparing the graphics card, up to 1 minute")
    /// Lange Wartezeit beim allerersten Bild erklären, sonst wirkt die App wie eingefroren
    private func line(_ now: Date) -> String {
        if let k = kernelSince, now.timeIntervalSince(k) > 2 { return Self.once }
        if let s = since, now.timeIntervalSince(s) > 8, !UserDefaults.standard.bool(forKey: AppState.firstPictureKey) { return Self.once }
        return text
    }
    var body: some View {
        TimelineView(.animation) { t in
            HStack(spacing: 8) {
                Circle().trim(from: 0, to: 0.75).stroke(Color.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .frame(width: 14, height: 14)
                    .rotationEffect(.degrees(t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9 * 360))
                Text(line(t.date)).font(.caption.weight(.semibold)).foregroundStyle(.white)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Capsule().fill(Color.black.opacity(0.7)))
            .opacity(t.date.timeIntervalSince(since ?? t.date) > 0.5 ? 1 : 0)
        }
    }
}

/// Lichtbild als Rohdaten: daraus wird die Vorschau passend zu den Reglern berechnet
final class LightPixels {
    static let w = 1024, h = 512
    let px: [Float]          // RGBA, linear
    let exposure: Float
    init?(_ path: String) {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let raw = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldAllowFloat: true] as CFDictionary) else { return nil }
        let w = Self.w, h = Self.h
        var p = [Float](repeating: 0, count: w * h * 4)
        let info = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let drawn = p.withUnsafeMutableBytes { buf -> Bool in
            guard let c = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16,
                                    space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, bitmapInfo: info) else { return false }
            c.draw(raw, in: CGRect(x: 0, y: 0, width: w, height: h)); return true
        }
        guard drawn else { return nil }
        var sum: Float = 0
        for i in stride(from: 0, to: p.count, by: 4) { sum += 0.2126 * p[i] + 0.7152 * p[i + 1] + 0.0722 * p[i + 2] }
        px = p
        exposure = 0.5 / Swift.max(sum / Float(w * h), 1e-4)
    }
    /// Blick von der Kamera aus: Bildmitte = hinter der Kamera (spiegelt sich vorn im Modell), rechts = rechts.
    /// Die Richtungen laufen durch dieselben Schritte wie in render_server.py: höher/tiefer, kippen, drehen, Größe.
    func view(rot: Double, tilt: Double, height: Double, scale: Double) -> NSImage? {
        let ow = 632, oh = 172
        var out = [UInt8](repeating: 255, count: ow * oh * 4)
        let rz = Float(rot * .pi / 180), rx = Float(tilt * .pi / 180), up = Float(height * .pi / 180)
        let cz = cos(rz), sz = sin(rz), cx = cos(rx), sx = sin(rx), k = abs(scale - 1) < 0.01 ? Float(1) : Float(1 / scale)
        let pi = Float.pi, w = Self.w, h = Self.h
        var sinPhi = [Float](repeating: 0, count: ow), cosPhi = sinPhi
        for i in 0..<ow { let phi = ((Float(i) + 0.5) / Float(ow) - 0.5) * 2 * pi; sinPhi[i] = sin(phi); cosPhi[i] = cos(phi) }
        var lut = [UInt8](repeating: 0, count: 4097)      // Tonwerte: x / (1 + x), dann Gamma
        for i in 0...4096 { let t = Float(i) / 4096; lut[i] = UInt8(powf(t, 1 / 2.2) * 255) }
        px.withUnsafeBufferPointer { p in
            for j in 0..<oh {
                let el = (0.5 - (Float(j) + 0.5) / Float(oh)) * (2 * pi * Float(oh) / Float(ow))
                let el2 = Swift.min(Swift.max(el - up, -1.5697), 1.5697)
                let ce = cos(el2), se = sin(el2)
                for i in 0..<ow {
                    let x = ce * sinPhi[i], y0 = -ce * cosPhi[i], z0 = se
                    let y1 = y0 * cx - z0 * sx, z = y0 * sx + z0 * cx
                    let xr = x * cz - y1 * sz, yr = x * sz + y1 * cz
                    var u = atan2(-yr, xr) / (2 * pi) + 0.5
                    var v = atan2(z, (xr * xr + yr * yr).squareRoot()) / pi + 0.5
                    if k != 1 { u = (u - 0.5) * k + 0.5; v = (v - 0.5) * k + 0.5 }
                    u -= u.rounded(.down); v -= v.rounded(.down)
                    let col = Swift.min(Int(u * Float(w)), w - 1), row = Swift.min(Int((1 - v) * Float(h)), h - 1)
                    let s = (row * w + col) * 4, o = (j * ow + i) * 4
                    for c in 0..<3 {
                        let val = Swift.max(p[s + c], 0) * exposure
                        let t = val / (1 + val)
                        out[o + c] = lut[t.isFinite ? Int(t * 4096) : 4096]
                    }
                }
            }
        }
        guard let data = CGDataProvider(data: Data(out) as CFData),
              let cg = CGImage(width: ow, height: oh, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: ow * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: data, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: ow, height: oh))
    }
}

/// Flaches Bild der gewählten Beleuchtung, das beim Drehen, Heben und Kippen mitläuft
struct LightPreview: View {
    let file: String
    let rot: Double, tilt: Double, height: Double, scale: Double
    let fallback: NSImage?
    final class Loader: ObservableObject {
        @Published var pixels: LightPixels?
        static let cache: NSCache<NSString, LightPixels> = { let c = NSCache<NSString, LightPixels>(); c.countLimit = 8; return c }()
        var wanted = ""
        func load(_ f: String) {
            wanted = f
            if let p = Self.cache.object(forKey: f as NSString) { pixels = p; return }
            pixels = nil
            DispatchQueue.global(qos: .userInitiated).async {
                let p = LightPixels(f)
                DispatchQueue.main.async {
                    if let p { Self.cache.setObject(p, forKey: f as NSString) }
                    if self.wanted == f { self.pixels = p }
                }
            }
        }
    }
    @StateObject private var loader = Loader()
    var body: some View {
        Color.clear.frame(maxWidth: .infinity).frame(height: 86)
            .overlay {
                if let i = loader.pixels?.view(rot: rot, tilt: tilt, height: height, scale: scale) ?? fallback { Image(nsImage: i).resizable().aspectRatio(contentMode: .fill) } else { Color.gray.opacity(0.3) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .onAppear { loader.load(file) }
            .onChange(of: file) { _, f in loader.load(f) }
    }
}

/// Runder Pfeil zum Durchblättern
struct ArrowButton: View {
    let icon: String
    let help: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                .frame(width: 36, height: 36).background(Circle().fill(Color.accentColor)).contentShape(Circle())
        }.buttonStyle(.plain).help(help)
    }
}

struct LightCard: View {
    @ObservedObject var st: AppState
    func fillBind(_ kp: WritableKeyPath<FillLight, Double>) -> Binding<Double> {
        Binding(get: { (st.p.fill ?? FillLight())[keyPath: kp] }, set: { v in var f = st.p.fill ?? FillLight(); f[keyPath: kp] = v; st.p.fill = f })
    }
    var body: some View {
        Card(title: tr("Beleuchtung", "Lighting"), id: "licht") {
            Text(tr("Art der Beleuchtung", "Type of lighting")).font(.callout)
            FlexSegments(options: [(false, tr("HDRI-Beleuchtung", "HDRI lighting")), (true, tr("Softbox-Studio", "Softbox studio"))], selection: Binding<Bool>(get: { st.p.studio?.on == true }, set: { v in
                var s = st.p.studio ?? StudioLight(); s.on = v; st.p.studio = s
                if v { st.pickingFill = false }
            }))
            if st.p.studio?.on == true {
                StudioControls(st: st)
            } else {
            HStack(spacing: 8) {
                Button(tr("Alle Beleuchtungen", "All lightings")) { st.showHDRILib = true }
                Button(tr("Eigene laden …", "Load own …")) {
                    let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false
                    p.message = tr("Ordner mit eigenen HDRIs wählen", "Choose a folder with your own HDRIs"); p.prompt = tr("Laden", "Download")
                    if p.runModal() == .OK, let u = p.url { st.hdriFolder = u.path; st.refreshHDRIs(); st.buildThumbs() }
                }
            }
            .buttonStyle(BlueTileStyle())
            let cur = st.hdriPath(st.p.hdriFile)
            VStack(spacing: 4) {
                LightPreview(file: cur, rot: st.p.hdriRot, tilt: st.p.hdriTilt ?? 0, height: st.p.hdriHeight ?? 0, scale: st.p.hdriScale ?? 1, fallback: st.thumb(st.p.hdriFile))
                    .overlay(alignment: .leading) { ArrowButton(icon: "chevron.left", help: tr("Vorherige Beleuchtung", "Previous lighting")) { st.stepHDRI(-1) }.padding(.leading, 8) }
                    .overlay(alignment: .trailing) { ArrowButton(icon: "chevron.right", help: tr("Nächste Beleuchtung", "Next lighting")) { st.stepHDRI(1) }.padding(.trailing, 8) }
                Text(hdriName(st.p.hdriFile)).font(.callout.weight(.semibold)).lineLimit(1)
                let pos = st.hdriPosition     // zum Beispiel „Fotostudios 3 von 45“
                Text(st.stepCategory + (pos.contains(tr(" von ", " of ")) ? " · \(pos.dropFirst(st.stepCategory.count + 1))" : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button(st.favHDRIs.contains(cur) ? tr("★ Favorit", "★ Favorite") : tr("☆ Favorit", "☆ Favorite")) { st.toggleFav(hdri: cur) }.controlSize(.small)
                Toggle(tr("nur Favoriten", "favorites only"), isOn: $st.hdriStepFavsOnly).toggleStyle(.checkbox).font(.caption)
                Text("\(st.favHDRIs.count)").font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 8) {
                Text(tr("Favoriten", "Favorites")).font(.callout)
                if st.favHDRIs.isEmpty {
                    Text(tr("Bild hierher ziehen oder Stern anklicken.", "Drag an image here or click the star.")).font(.caption2).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [4])))
                } else {
                    // Höchstens 6: die Sechsergruppe, in der das gewählte Bild steht, beim Blättern wandert sie mit
                    let favs = st.hdriList(tr("Favoriten", "Favorites"))
                    let start = (favs.firstIndex(of: st.hdriPath(st.p.hdriFile)) ?? 0) / 6 * 6
                    HDRIGrid(st: st, files: Array(favs.dropFirst(start).prefix(6)), favorite: true)
                    if favs.count > 6 {
                        Button(tr("Alle Favoriten (\(favs.count)) …", "All favorites (\(favs.count)) …")) { st.hdriCat = tr("Favoriten", "Favorites"); st.hdriPickForReflection = false; st.showHDRILib = true }.font(.caption)
                    }
                }
            }
            .contentShape(Rectangle())
            .onDrop(of: [.plainText], delegate: FavoriteDropDelegate(st: st))
            Text(tr("Zuletzt benutzt", "Recently used")).font(.callout)
            HDRIGrid(st: st, files: st.recentHDRIs, favorite: false)
            SliderRow(title: tr("Größe der Beleuchtung", "Size of the lighting"), value: Binding(get: { log2(st.p.hdriScale ?? 1) }, set: { st.p.hdriScale = pow(2, $0) }),
                      range: -2...2, typed: -4...4, display: { String(format: "%.2f×", pow(2, $0)) }, log2Scale: true, standard: 0)
            Text(tr("Größer = weichere Schatten.", "Larger = softer shadows.")).font(.caption2).foregroundStyle(.secondary)
            Divider()
            Text(tr("Licht und Schatten", "Light and shadow")).font(.subheadline).foregroundStyle(.secondary)
            SliderRow(title: tr("Licht drehen (senkrechte Achse)", "Rotate light (vertical axis)"), value: Binding(get: { wrap180(st.p.hdriRot - LightAlign.rot(st.hdriPath(st.p.hdriFile))) }, set: { st.p.hdriRot = $0 + LightAlign.rot(st.hdriPath(st.p.hdriFile)) }), range: -180...180, format: "%+.0f", unit: "°", standard: 0)
            SliderRow(title: tr("Licht höher / tiefer", "Light up / down"), value: Binding(get: { st.p.hdriHeight ?? 0 }, set: { st.p.hdriHeight = abs($0) < 0.5 ? nil : $0 }), range: -45...45, typed: -85...85, format: "%+.0f", unit: "°", standard: 0)
                .help(tr("Schiebt alle Lichter rundherum nach oben oder unten.", "Moves all lights up or down, all around."))
            SliderRow(title: tr("Licht kippen (waagerechte Achse)", "Tilt light (horizontal axis)"), value: Binding(get: { st.p.hdriTilt ?? 0 }, set: { st.p.hdriTilt = abs($0) < 0.5 ? nil : $0 }), range: -90...90, typed: -180...180, unit: "°", standard: 0)
            SliderRow(title: tr("Helligkeit", "Brightness"), value: $st.p.brightness, range: -2...2, typed: -4...4, format: "%+.1f", unit: " EV", standard: 0)
            SliderRow(title: tr("Bodenschatten", "Floor shadow"), value: Binding(get: { st.p.shadow * 100 }, set: { st.p.shadow = $0 / 100 }), range: 0...150, typed: 0...200, unit: " %", standard: 100)
            let glossy = st.p.bgMode == "color" && (st.p.bgReflect || st.p.bgExact == false)
            SliderRow(title: tr("Bodenschatten drehen", "Rotate floor shadow"), value: Binding(get: { st.p.shadowRot ?? 0 }, set: { st.p.shadowRot = abs($0) < 0.5 ? nil : $0 }), range: -180...180, format: "%+.0f", unit: "°", snapStep: 45, standard: 0)
                .disabled(glossy)
                .help(glossy ? tr("Nicht bei Spiegel- oder Studioboden.", "Not with mirror or studio floor.") : tr("Dreht nur den Schatten, das Modell bleibt gleich beleuchtet.", "Rotates only the shadow, the model is lit the same."))
            SliderRow(title: tr("Sättigung des Lichts", "Light saturation"), value: Binding(get: { (st.p.hdriColor ?? 1.0) * 100 }, set: { v in st.p.hdriColor = v >= 99.5 ? nil : v / 100 }), range: 0...100, unit: " %", snapStep: 25, standard: 100)
                .help(tr("0 %: Licht ohne Farbstich.", "0%: light without color cast."))
            SliderRow(title: tr("Weichheit der Spiegelungen", "Reflection softness"), value: Binding(get: { (st.p.hdriSoft ?? 0) * 100 }, set: { v in st.p.hdriSoft = v < 0.5 ? nil : v / 100 }), range: 0...100, unit: " %", standard: 0)
            Toggle(tr("Boden mitspiegeln", "Reflect the floor"), isOn: Binding(get: { glossy || (st.p.floorMirror ?? false) }, set: { st.p.floorMirror = $0 ? true : nil }))
                .disabled(glossy)
                .help(glossy ? tr("Beim Spiegel- oder Studioboden immer an.", "Always on with mirror or studio floor.") : tr("Senkrechte Flächen spiegeln dann auch den weißen Boden.", "Vertical faces then also reflect the white floor."))
            Divider()
            Text(tr("Aufhelllicht", "Fill light")).font(.subheadline).foregroundStyle(.secondary)
            Toggle(tr("Aufhelllicht einschalten", "Turn on fill light"), isOn: Binding(get: { st.p.fill?.on ?? false }, set: { v in var f = st.p.fill ?? FillLight(); f.on = v; st.p.fill = f; if !v { st.pickingFill = false } }))
                .help(tr("Im Bild unsichtbar, in Spiegelungen sichtbar.", "Invisible in the image, visible in reflections."))
            if st.p.fill?.on == true {
                HStack {
                    Button(st.pickingFill ? tr("Modell anklicken …", "Click the model …") : tr("Fläche wählen, die aufgehellt wird", "Choose the face to brighten")) { st.pickingFill.toggle() }
                        .help(tr("Zielpunkt des Lichts anklicken.", "Click the light’s target point."))
                    if st.p.fill?.aim != nil { Button(tr("Modellmitte", "Model center")) { var f = st.p.fill ?? FillLight(); f.aim = nil; f.normal = nil; f.side = 35; f.height = 30; st.p.fill = f } }
                    Spacer()
                }.font(.callout)
                if st.p.fill?.normal != nil {
                    SliderRow(title: tr("Glanz seitlich verschieben", "Move highlight sideways"), value: fillBind(\.side), range: -90...90, unit: "°", standard: 0)
                    SliderRow(title: tr("Glanz höher / tiefer schieben", "Move highlight up / down"), value: fillBind(\.height), range: -60...60, unit: "°", standard: 0)
                } else {
                    SliderRow(title: tr("Seite (links / rechts)", "Side (left / right)"), value: fillBind(\.side), range: -90...90, unit: "°", standard: FillLight().side)
                    SliderRow(title: tr("Höhe", "Height"), value: fillBind(\.height), range: 5...85, unit: "°", standard: FillLight().height)
                }
                SliderRow(title: tr("Abstand", "Distance"), value: fillBind(\.dist), range: 0.8...5, typed: 0.3...20, format: "%.1f", unit: "×", standard: FillLight().dist)
                SliderRow(title: tr("Größe der Lichtfläche", "Size of the light panel"), value: fillBind(\.size), range: 0.2...3, typed: 0.05...15, format: "%.1f", unit: "×", standard: FillLight().size)
                // In Prozent: 0 ist wirklich aus, 100 steht in der Mitte, ganz rechts das Achtfache
                SliderRow(title: tr("Stärke", "Strength"), value: Binding(get: { let e = st.p.fill?.ev ?? 0; return e <= -20 ? 0 : (pow(2, e) * 100).rounded() },
                                                          set: { v in var f = st.p.fill ?? FillLight(); f.ev = v < 0.5 ? -100 : log2(v / 100); st.p.fill = f }),
                          range: 0...800, typed: 0...3000, format: "%.0f", unit: " %", standard: pow(2, FillLight().ev) * 100, curve: 3)
                SliderRow(title: tr("Farbe (kalt / warm)", "Color (cool / warm)"), value: Binding(get: { (st.p.fill?.warm ?? 0) * 100 }, set: { v in var f = st.p.fill ?? FillLight(); f.warm = v / 100; st.p.fill = f }), range: -100...100, unit: " %", standard: 0)
                Text(tr("Seiten aus Betrachtersicht.", "Sides as seen by the viewer.")).font(.caption2).foregroundStyle(.secondary)
            }
            }
            Divider()
            Text(tr("Eigene Licht-Presets", "My light presets")).font(.subheadline).foregroundStyle(.secondary)
            HStack {
                TextField(tr("Name des Licht-Presets", "Name of the light preset"), text: $st.newLightName).textFieldStyle(.roundedBorder).onSubmit { st.saveLightPreset() }
                Button(tr("Speichern", "Save")) { st.saveLightPreset() }
            }
            ForEach(st.lightPresets) { l in
                HStack(spacing: 6) {
                    PresetNameButton(st: st, pid: l.id, name: l.name, icon: "lightbulb", apply: { st.applyLightPreset(l) }) { n in
                        if let i = st.lightPresets.firstIndex(where: { $0.id == l.id }) { st.lightPresets[i].name = n }
                    }
                    Button { if let i = st.lightPresets.firstIndex(where: { $0.id == l.id }) { var n = st.makeLightPreset(l.name); n.id = l.id; st.lightPresets[i] = n } } label: { Image(systemName: "arrow.triangle.2.circlepath") }
                        .help(tr("Mit dem aktuellen Licht überschreiben.", "Overwrite with the current light.")).buttonStyle(.borderless)
                    Button { st.presetRenameText = l.name; st.renamingPreset = l.id } label: { Image(systemName: "pencil") }
                        .help(tr("Umbenennen.", "Rename.")).buttonStyle(.borderless)
                    Button { if confirmDelete(l.name) { st.lightPresets.removeAll { $0.id == l.id } } } label: { Image(systemName: "trash") }
                        .help(tr("Löschen.", "Delete.")).buttonStyle(.borderless)
                }
            }
        }
        .onDisappear { st.pickingFill = false }
    }
}

struct CameraCard: View {
    @ObservedObject var st: AppState
    @AppStorage("camera.lensOpen") private var lensOpen = false
    var body: some View {
        VStack(spacing: 10) {
            Box(title: tr("Blickwinkel", "Angle of view"), icon: "eye") {
            SliderRow(title: tr("Modell drehen", "Rotate model"), value: $st.p.yaw, range: -180...180, unit: "°", standard: Params().yaw)
            SliderRow(title: tr("Kamera drehen", "Rotate camera"), value: $st.p.az, range: -90...90, typed: -180...180, unit: "°", standard: Params().az)
            SliderRow(title: tr("Kamera hoch / runter", "Camera up / down"), value: $st.p.el, range: -89...89, unit: "°", standard: Params().el)
            SliderRow(title: "Zoom", value: Binding(get: { log2(st.p.zoom) }, set: { st.p.zoom = pow(2, $0) }),
                      range: -4.32...3.33, typed: log2(0.01)...log2(50), display: { String(format: pow(2, $0) < 1 ? "%.2f×" : "%.1f×", pow(2, $0)) }, log2Scale: true, standard: log2(Params().zoom))
            Button(tr("Blickwinkel zurücksetzen", "Reset angle")) { st.resetView() }.font(.callout)
            }
            Box(title: tr("Ansichten", "Views"), icon: "bookmark") {
            HStack {
                TextField(tr("Name der Ansicht", "Name of the view"), text: $st.newViewName).textFieldStyle(.roundedBorder).onSubmit { st.saveView() }
                Button(tr("Speichern", "Save")) { st.saveView() }.buttonStyle(.borderedProminent).disabled(st.modelURL == nil)
            }
            ForEach(st.views) { v in
                HStack(spacing: 6) {
                    PresetNameButton(st: st, pid: v.id, name: v.name, icon: "camera.viewfinder", apply: { st.recallView(v) }) { n in
                        if let i = st.views.firstIndex(where: { $0.id == v.id }) { st.views[i].name = n }
                    }
                    Button { st.overwriteView(v) } label: { Image(systemName: "arrow.triangle.2.circlepath") }
                        .help(tr("Mit der aktuellen Ansicht überschreiben.", "Overwrite with the current view.")).buttonStyle(.borderless)
                    Button { st.presetRenameText = v.name; st.renamingPreset = v.id } label: { Image(systemName: "pencil") }
                        .help(tr("Umbenennen.", "Rename.")).buttonStyle(.borderless)
                    Button { if confirmDelete(v.name) { st.deleteView(v) } } label: { Image(systemName: "trash") }
                        .help(tr("Löschen.", "Delete.")).buttonStyle(.borderless)
                }.disabled(st.finalBusy)
            }
            }
            Box(title: tr("Objektiv und Schärfe", "Lens and focus"), icon: "camera.aperture", open: $lensOpen) {
            Toggle(tr("Ohne Perspektive (orthogonal)", "No perspective (orthographic)"), isOn: Binding(get: { st.p.ortho ?? false }, set: { st.p.ortho = $0 ? true : nil }))
                .help(tr("Brennweite und Tiefenschärfe ohne Wirkung.", "Focal length and depth of field have no effect."))
            SliderRow(title: tr("Brennweite", "Focal length"), value: $st.p.focal, range: 14...135, typed: 4...800, unit: " mm", standard: Params().focal).disabled(st.p.ortho == true).opacity(st.p.ortho == true ? 0.4 : 1)
            SliderRow(title: tr("Tiefenunschärfe", "Depth-of-field blur"), value: $st.p.dof, range: 0...2, typed: 0...3, format: "%.2f", standard: Params().dof).disabled(st.p.ortho == true).opacity(st.p.ortho == true ? 0.4 : 1)
            HStack {
                Button(st.pickingFocus ? tr("Modell anklicken …", "Click the model …") : tr("Fokuspunkt anklicken", "Click focus point")) { st.pickingFocus.toggle(); if st.pickingFocus { st.pickingFace = false; st.pickingDecal = false; st.pickingFaceGroup = false } }
                    .help(tr("Scharfen Punkt anklicken.", "Click the point that should be sharp."))
                if st.p.focusOn { Button(tr("Fokus löschen", "Clear focus")) { st.p.focusOn = false } }
                Spacer()
            }.font(.callout)
            }
            Button { st.reloadModelFromDisk() } label: { Label(tr("Modell neu laden", "Reload model"), systemImage: "arrow.clockwise").frame(maxWidth: .infinity) }
                .disabled(st.modelURL == nil || st.loading || st.finalBusy)
                .help(tr("Von der Festplatte. Material, Ausrichtung und Aufkleber bleiben.", "From disk. Material, orientation and stickers stay."))
            Text(tr("Links drehen, rechts oder Scrollrad gedrückt verschieben, Scrollrad zoomt.", "Left to rotate, right or wheel pressed to pan, wheel zooms.")).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Kleine Vorschau des Aufkleber-Bildes (mit Schachbrett für Transparenz)
struct DecalThumb: View {
    let path: String
    let refresh: Int
    static let cache = NSCache<NSString, NSImage>()
    static func load(_ path: String) -> NSImage? {
        let mt = ((try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(path)|\(mt)" as NSString
        if let c = cache.object(forKey: key) { return c }
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 160] as CFDictionary) else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(img, forKey: key)
        return img
    }
    var body: some View {
        ZStack {
            Checker()
            if let img = DecalThumb.load(path) { Image(nsImage: img).resizable().aspectRatio(contentMode: .fit) }
            else { Image(systemName: "questionmark").foregroundStyle(.secondary) }
        }
        .frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.2), lineWidth: 0.5))
        .id(refresh)
    }
}

struct DecalCard: View {
    @ObservedObject var st: AppState
    func binding<T>(_ d: Decal, _ kp: WritableKeyPath<Decal, T>) -> Binding<T> {
        Binding(get: { st.decals.first(where: { $0.id == d.id })?[keyPath: kp] ?? d[keyPath: kp] },
                set: { v in if let i = st.decals.firstIndex(where: { $0.id == d.id }) { st.decals[i][keyPath: kp] = v } })
    }
    /// wie binding, merkt sich aber, dass von Hand verstellt wurde
    func placing(_ d: Decal, _ kp: WritableKeyPath<Decal, Double>) -> Binding<Double> {
        let b = binding(d, kp)
        return Binding(get: { b.wrappedValue }, set: { v in
            guard v != b.wrappedValue, let i = st.decals.firstIndex(where: { $0.id == d.id }) else { return }
            var x = st.decals[i]
            x[keyPath: kp] = v
            x.autoFit = false
            st.decals[i] = x
        })
    }
    /// Halbe Breite und halbe Höhe des Aufklebers auf der Fläche, mit Drehung
    func halbeAusdehnung(_ d: Decal) -> (Double, Double) {
        var h = d.width
        if let (w, hp) = AppState.pixelSize(d.imagePath), w > 0, hp > 0 { h = d.width * Double(hp) / Double(w) }
        let c = abs(cos(d.rot * .pi / 180)), s = abs(sin(d.rot * .pi / 180))
        return ((d.width * c + h * s) / 2, (d.width * s + h * c) / 2)
    }
    /// "40 × 11 mm": die Höhe folgt aus dem Seitenverhältnis des Bildes
    func groesse(_ d: Decal, _ breite: Double) -> String {
        func mm(_ x: Double) -> String { x < 9.95 ? String(format: "%.1f", x).replacingOccurrences(of: ".", with: ",") : String(format: "%.0f", x) }
        guard let (w, h) = AppState.pixelSize(d.imagePath), w > 0, h > 0 else { return mm(breite) + " mm" }
        return "\(mm(breite)) × \(mm(breite * Double(h) / Double(w))) mm"
    }
    func info(_ d: Decal) -> String {
        guard d.widthMM > 0 else { return "" }
        var t = String(format: tr("Fläche: %.0f × %.0f mm (Verhältnis %.2f)", "Face: %.0f × %.0f mm (ratio %.2f)"), d.widthMM, d.heightMM, d.widthMM / max(d.heightMM, 1))
        if let (w, h) = AppState.pixelSize(d.imagePath) { t += String(format: tr(". Bild: %d × %d px (Verhältnis %.2f)", ". Image: %d × %d px (ratio %.2f)"), w, h, Double(w) / Double(max(h, 1))) }
        return t
    }
    func mismatch(_ d: Decal) -> Bool {
        guard d.mode == "fill", d.heightMM > 0, let (w, h) = AppState.pixelSize(d.imagePath) else { return false }
        let a = d.widthMM / d.heightMM, b = Double(w) / Double(max(h, 1))
        return abs(a - b) / max(a, 0.001) > 0.03
    }
    var body: some View {
        Card(title: tr("Aufkleber", "Stickers"), id: "aufkleber") {
            Button(st.pickingDecal ? tr("Fläche anklicken …", "Click a face …") : tr("Aufkleber auf eine Fläche setzen", "Put a sticker on a face")) { st.startDecal() }
                .controlSize(.large).frame(maxWidth: .infinity).disabled(st.modelURL == nil || st.proxy.isEmpty)
            ForEach(st.decals) { d in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        DecalThumb(path: d.imagePath, refresh: st.decalRefresh)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(d.name).font(.callout.bold()).lineLimit(1)
                            Text(tr("auf ", "on ") + d.body).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button { st.refreshDecalImage(d) } label: { Image(systemName: "arrow.triangle.2.circlepath") }.help(tr("Bild neu laden.", "Reload image.")).buttonStyle(.borderless)
                        Button { st.replaceImage(d) } label: { Image(systemName: "photo.badge.plus") }.help(tr("Bild ersetzen.", "Replace image.")).buttonStyle(.borderless)
                        Button { st.removeDecal(d) } label: { Image(systemName: "trash") }.help(tr("Aufkleber löschen.", "Delete sticker.")).buttonStyle(.borderless)
                    }
                    FlexSegments(options: [("fill", tr("Fläche füllen", "Fill face")), ("free", tr("Frei platzieren", "Place freely"))], selection: Binding(get: { binding(d, \.mode).wrappedValue }, set: { m in
                        guard let i = st.decals.firstIndex(where: { $0.id == d.id }), st.decals[i].mode != m else { return }
                        var x = st.decals[i]
                        x.mode = m
                        if m == "free" && x.untouched { x.fitToFace() }
                        st.decals[i] = x
                    }))
                    if d.mode == "free" {
                        // Der Aufkleber darf so weit verschoben werden, bis er ganz von der Fläche gerutscht ist (auch gedreht und lang)
                        let halb = halbeAusdehnung(d)
                        let rangeU = max(d.curved && d.full ? d.circMM / 2 : d.widthMM / 2 + halb.0, 10)
                        let rangeV = max(d.heightMM / 2 + halb.1, 10)
                        let cu = d.centerU ?? 0, cv = d.centerV ?? 0
                        // Der Ursprung ist der Anklickpunkt, die Fläche kann daneben liegen: Bereich so wählen, dass ihre Mitte und beide Ränder erreichbar sind
                        SliderRow(title: tr("Position waagerecht", "Horizontal position"), value: placing(d, \.posU), range: min(-rangeU, cu - rangeU)...max(rangeU, cu + rangeU), typed: -10000...10000, format: "%.0f", unit: " mm", standard: d.centerU ?? 0)
                        SliderRow(title: tr("Position senkrecht", "Vertical position"), value: placing(d, \.posV), range: min(-rangeV, cv - rangeV)...max(rangeV, cv + rangeV), typed: -10000...10000, format: "%.0f", unit: " mm", standard: d.centerV ?? 0)
                        Button(tr("Auf der Fläche zentrieren", "Center on the face")) {
                            if let i = st.decals.firstIndex(where: { $0.id == d.id }) {
                                st.decals[i].posU = st.decals[i].centerU ?? 0
                                st.decals[i].posV = st.decals[i].centerV ?? 0
                            }
                        }.disabled(d.centerU == nil || d.centerV == nil)
                        SliderRow(title: tr("Größe des Aufklebers", "Sticker size"), value: placing(d, \.width), range: 5...max(d.widthMM, d.heightMM, 50) * 1.5, typed: 1...10000, unit: " mm", display: { groesse(d, $0) }, typeScale: 1, standard: d.fitWidth ?? max(10, (d.widthMM * 0.5).rounded()))
                        SliderRow(title: tr("Drehung", "Rotation"), value: placing(d, \.rot), range: -180...180, unit: "°", snapStep: 45, standard: 0)
                    } else if d.curved && d.full {
                        SliderRow(title: tr("Naht (Nahtstelle verschieben)", "Seam (move the joint)"), value: Binding(get: { wrap180(binding(d, \.seam).wrappedValue) }, set: { v in binding(d, \.seam).wrappedValue = v < 0 ? v + 360 : v }), range: -180...180, format: "%+.0f", unit: "°", standard: 0)
                    }
                    SliderRow(title: tr("Deckkraft", "Opacity"), value: Binding(get: { binding(d, \.opacity).wrappedValue * 100 }, set: { binding(d, \.opacity).wrappedValue = $0 / 100 }), range: 0...100, unit: " %", standard: 100)
                    Text(info(d)).font(.caption2).foregroundStyle(mismatch(d) ? Color.red : Color.secondary)
                    if mismatch(d) { Text(tr("Bild würde verzerrt.", "Image would be distorted.")).font(.caption2).foregroundStyle(.red) }
                }
                .padding(8).background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
            }
            if st.decals.isEmpty { Text(tr("Gekrümmte Flächen werden umwickelt.", "Curved faces are wrapped.")).font(.caption).foregroundStyle(.secondary) }
            else { Text(tr("In der Schnellansicht nicht sichtbar.", "Not visible in the quick view.")).font(.caption2).foregroundStyle(.secondary) }
        }
    }
}

/// Aus dem getippten Dateinamen einen gültigen machen (kein Schrägstrich, nicht zu lang, nicht leer)
func safeFileName(_ s: String) -> String {
    let n = String(s.map { "/:\n".contains($0) ? "-" : $0 }.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
    return n.isEmpty ? "Rendering" : n
}

/// Eingabefeld für Breite und Höhe: geprüft wird erst mit Enter oder beim Verlassen, beim Tippen darf es auch leer sein
struct SizeField: View {
    let title: String
    let value: Int
    let current: () -> Int      // der Stand nach dem Übernehmen, `value` ist dann noch der alte
    let commit: (Int) -> Void
    final class Edit: ObservableObject { @Published var text = "" }
    @StateObject private var ed = Edit()
    @FocusState private var focused: Bool

    private func apply() {
        let t = ed.text.filter { $0.isNumber }
        if let n = Int(t), n != value { commit(n) }
        // der übernommene Wert steht erst im nächsten Durchlauf fest
        DispatchQueue.main.async { if !focused { ed.text = String(current()) } }
    }
    var body: some View {
        TextField(title, text: $ed.text)
            .textFieldStyle(.roundedBorder).frame(width: 72)
            .focused($focused)
            .onAppear { ed.text = String(value) }
            .onChange(of: value) { _, v in ed.text = String(v) }
            .onChange(of: focused) { _, f in if !f { apply() } }
            .onSubmit {
                let t = ed.text.filter { $0.isNumber }
                if let n = Int(t) { commit(n) }
                DispatchQueue.main.async { ed.text = String(current()) }
            }
    }
}

struct OutputCard: View {
    @ObservedObject var st: AppState
    let ratios: [(String, Double)] = [(tr("Quadrat 1:1", "Square 1:1"), 1), (tr("Quer 3:2", "Landscape 3:2"), 1.5), (tr("Quer 4:3", "Landscape 4:3"), 4.0 / 3), (tr("Quer 16:9", "Landscape 16:9"), 16.0 / 9), (tr("Quer 21:9", "Landscape 21:9"), 21.0 / 9), (tr("Quer 5:4", "Landscape 5:4"), 1.25),
                                      (tr("Hoch 2:3", "Portrait 2:3"), 2.0 / 3), (tr("Hoch 3:4", "Portrait 3:4"), 0.75), (tr("Hoch 4:5", "Portrait 4:5"), 0.8), (tr("Hoch 9:16", "Portrait 9:16"), 9.0 / 16)]
    let edges = [1000, 1500, 2000, 3000, 4000, 6000]
    /// Tatsächliche Größe der Vorschau im gewählten Seitenverhältnis
    func previewSize(_ w: Int) -> String {
        let h = max(64, min(w * 3, Int(Double(w) * Double(max(st.p.height, 1)) / Double(max(st.p.width, 1)))))
        return tr("\(w) × \(h) Pixel", "\(w) × \(h) pixels")
    }
    var body: some View {
        Card(title: tr("Rendern", "Render"), id: "rendering") {
            HStack(spacing: 6) {
                SizeField(title: tr("Breite", "Width"), value: st.p.width, current: { st.p.width }) { st.setWidth($0) }
                Button { st.lockAspect.toggle() } label: {
                    Image(systemName: st.lockAspect ? "lock.fill" : "lock.open").frame(width: 18)
                        .foregroundStyle(st.lockAspect ? Color.accentColor : Color.secondary)
                }.buttonStyle(.plain)
                    .help(st.lockAspect ? tr("Seitenverhältnis gesperrt.", "Aspect ratio locked.") : tr("Seitenverhältnis frei.", "Aspect ratio free."))
                SizeField(title: tr("Höhe", "Height"), value: st.p.height, current: { st.p.height }) { st.setHeight($0) }
                Text("px").foregroundStyle(.secondary).font(.callout)
                Spacer()
                Button { st.swapSize() } label: { Image(systemName: "arrow.left.arrow.right") }.help(tr("Hoch- und Querformat tauschen.", "Swap portrait and landscape."))
            }
            if !st.sizeHint.isEmpty { Text(st.sizeHint).font(.caption).foregroundStyle(.orange) }
            HStack {
                Menu(tr("Seitenverhältnis", "Aspect ratio")) { ForEach(ratios, id: \.0) { r in Button(r.0) { st.setRatio(r.1) } } }
                Menu(tr("Längste Seite", "Longest side")) { ForEach(edges, id: \.self) { e in Button("\(e) px") { st.setLongEdge(e) } } }
            }
            Picker(tr("Qualität", "Quality"), selection: $st.p.samples) {
                Text(tr("Schnell", "Fast")).tag(48); Text(tr("Gut", "Good")).tag(128); Text(tr("Maximal", "Maximum")).tag(512)
            }
            Picker(tr("Vorschau", "Preview"), selection: $st.previewWidth) {
                Text(tr("Schnell (\(previewSize(480)))", "Fast (\(previewSize(480)))")).tag(480); Text(tr("Gut (\(previewSize(640)))", "Good (\(previewSize(640)))")).tag(640); Text(tr("Maximal (\(previewSize(1280)))", "Maximum (\(previewSize(1280)))")).tag(1280)
            }.help(tr("„Gut“: etwa vierfache Rechenzeit.", "“Good”: about four times the computing time."))
            Divider()
            Text(tr("Hintergrund", "Background")).font(.callout)
            FlexSegments(options: [("transparent", "Transparent"), ("studio", tr("Studioboden", "Studio floor")), ("color", tr("Farbe", "Color")), ("photo", tr("Foto", "Photo"))], selection: Binding<String>(
                get: { st.p.bgMode == "photo" ? "photo" : (st.p.bgMode != "color" ? "transparent" : (st.p.bgExact == false ? "studio" : "color")) },
                set: { v in
                    switch v {
                    case "transparent": st.p.bgMode = "transparent"
                    case "photo": if st.p.bgPhoto == nil { st.choosePhoto() } else { st.p.bgMode = "photo"; st.loadPhotoPreview() }
                    case "studio": st.p.bgMode = "color"; st.p.bgExact = false
                    default: st.p.bgMode = "color"; st.p.bgExact = nil
                    }
                }))
            if st.p.bgMode == "photo" {
                HStack {
                    Button(tr("Foto wählen …", "Choose photo …")) { st.choosePhoto() }.controlSize(.small)
                    Text(st.photoInfo).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    if st.p.bgPhoto != nil {
                        Spacer(minLength: 0)
                        Button { st.removePhoto() } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help(tr("Foto entfernen", "Remove photo"))
                    }
                }
                SliderRow(title: tr("Foto weichzeichnen", "Blur photo"), value: Binding(get: { (st.p.bgPhotoBlur ?? 0) * 100 }, set: { v in st.p.bgPhotoBlur = v < 0.5 ? nil : v / 100 }), range: 0...100, unit: " %", standard: 0)
                    .help(tr("Nur das Foto, nicht das Modell.", "Only the photo, not the model."))
                SliderRow(title: tr("Tiefenschärfe des Fotos", "Depth of field of the photo"), value: Binding(get: { (st.p.bgPhotoTilt ?? 0) * 100 }, set: { v in st.p.bgPhotoTilt = v < 0.5 ? nil : v / 100 }), range: 0...100, unit: " %", standard: 0)
                    .help(tr("Um die Fokuslinie bleibt das Foto scharf.", "The photo stays sharp around the focus line."))
                HStack {
                    Button(st.pickingPhotoFocus ? tr("Foto anklicken …", "Click photo …") : tr("Fokuspunkt im Foto anklicken", "Click the focus point in the photo")) { st.pickingPhotoFocus.toggle() }.controlSize(.small)
                        .help(tr("Scharfen Punkt anklicken.", "Click the point that should be sharp."))
                    Spacer()
                }
                if st.photoFocal35 == nil {
                    Text(tr("Keine Brennweite im Foto.", "No focal length in the photo.")).font(.caption).foregroundStyle(.secondary)
                }
                if let f = st.photoFocal35 {
                    Button(tr("Brennweite aus dem Foto übernehmen (\(Int(f.rounded())) mm)", "Use focal length from the photo (\(Int(f.rounded())) mm)")) { st.p.focal = min(max(f, 14), 135) }.controlSize(.small)
                        .help(tr("Kleinbild-Äquivalent.", "35 mm equivalent."))
                }
            }
            if st.p.bgMode == "color" {
                HStack(spacing: 10) {
                    Text(tr("Bodenfarbe", "Floor color")).font(.callout)
                    HexWell(hex: st.p.bgColor) { st.p.bgColor = $0 }
                    ForEach([(tr("Weiß", "White"), "#FFFFFF"), (tr("Hellgrau", "Light gray"), "#C8C8C8"), (tr("Grau", "Gray"), "#808080"), (tr("Schwarz", "Black"), "#0A0A0A")], id: \.1) { c in
                        Button { st.p.bgColor = c.1 } label: {
                            RoundedRectangle(cornerRadius: 4).fill(hexToColor(c.1)).frame(width: 22, height: 22)
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.6), lineWidth: 1))
                        }.buttonStyle(.plain).help(c.0)
                    }
                }
                Text(st.p.bgExact == false ? tr("Boden in der Bodenfarbe, vom Licht getönt.", "Floor in the floor color, tinted by the light.") : tr("Im Endbild exakt die Bodenfarbe.", "Exact floor color in the final image.")).font(.caption).foregroundStyle(.secondary)
                Toggle(tr("Spiegelung auf dem Boden", "Reflection on the floor"), isOn: $st.p.bgReflect)
                if st.p.bgReflect {
                    SliderRow(title: tr("Boden (spiegelnd bis matt)", "Floor (mirror to matte)"), value: $st.p.bgRough, range: 0.02...0.6, typed: 0...1, format: "%.2f", standard: Params().bgRough)
                    if st.p.bgExact != false {
                        SliderRow(title: tr("Schattenfarbe (Sättigung)", "Shadow color (saturation)"), value: Binding(
                            get: { (st.p.shadowSat ?? 1.0) * 100 },
                            set: { v in st.p.shadowSat = v >= 99.5 ? nil : v / 100 }), range: 0...100, unit: " %", snapStep: 25, standard: 100)
                            .help(tr("100 %: Schatten im Farbton des Studiolichts. 0 %: neutral abgedunkelte Bodenfarbe.", "100%: shadow in the hue of the studio light. 0%: neutrally darkened floor color."))
                    }
                    Toggle(tr("Hohlkehle (weicher Übergang)", "Cyclorama (soft transition)"), isOn: Binding(get: { st.p.bgCove ?? true }, set: { st.p.bgCove = $0 ? nil : false }))
                    SliderRow(title: tr("Stärke der Spiegelung", "Reflection strength"), value: Binding(
                        get: { (st.p.bgStrength ?? 1.0) * 100 },
                        set: { v in st.p.bgStrength = v >= 99.5 ? nil : v / 100 }), range: 0...100, unit: " %", standard: 100)
                }
            }
            Divider()
            Text(tr("Eigene Render-Presets", "My render presets")).font(.callout)
            HStack {
                TextField(tr("Name des Render-Presets", "Name of the render preset"), text: $st.newRenderName).textFieldStyle(.roundedBorder).onSubmit { st.saveRenderPreset() }
                Button(tr("Speichern", "Save")) { st.saveRenderPreset() }
            }
            ForEach(st.renderPresets) { r in
                HStack(spacing: 6) {
                    PresetNameButton(st: st, pid: r.id, name: r.name, icon: "photo", apply: { st.applyRenderPreset(r) }) { n in
                        if let i = st.renderPresets.firstIndex(where: { $0.id == r.id }) { st.renderPresets[i].name = n }
                    }
                    Button { if let i = st.renderPresets.firstIndex(where: { $0.id == r.id }) { var n = st.makeRenderPreset(r.name); n.id = r.id; st.renderPresets[i] = n } } label: { Image(systemName: "arrow.triangle.2.circlepath") }
                        .help(tr("Mit den aktuellen Einstellungen überschreiben.", "Overwrite with the current settings.")).buttonStyle(.borderless)
                    Button { st.presetRenameText = r.name; st.renamingPreset = r.id } label: { Image(systemName: "pencil") }
                        .help(tr("Umbenennen.", "Rename.")).buttonStyle(.borderless)
                    Button { if confirmDelete(r.name) { st.renderPresets.removeAll { $0.id == r.id } } } label: { Image(systemName: "trash") }
                        .help(tr("Löschen.", "Delete.")).buttonStyle(.borderless)
                }
            }
            Divider()
            Text(tr("Dateiname (Vorschlag beim Speichern)", "File name (suggested when saving)")).font(.caption).foregroundStyle(.secondary)
            TextField(tr("Dateiname", "File name"), text: $st.outName)
            if st.finalBusy {
                RenderProgressBlock { st.cancelFinal() }
            }
            if st.p.bgMode == "photo" || st.p.bgMode == "color" { Text(st.p.bgMode == "photo" ? tr("Foto als Hintergrund, mit Schatten.", "Photo as background, with shadow.") : st.p.bgMode == "color" ? tr("Mit Schatten und Spiegelungen.", "With shadow and reflections.") : "").font(.caption).foregroundStyle(.secondary) }
        }
    }
}

/// Trennlinie, die sich mit der Maus ziehen lässt (ändert die Breite eines Seitenbereichs)
struct DragDivider: View {
    @Binding var width: Double
    let range: ClosedRange<Double>
    let growsToLeft: Bool            // true: Ziehen nach links macht den Bereich rechts breiter
    final class Holder: ObservableObject { var start: Double? }
    @StateObject private var h = Holder()
    var body: some View {
        Rectangle().fill(Color.white.opacity(0.001)).frame(width: 9)
            .overlay(Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1))
            .contentShape(Rectangle())
        .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { v in
                if h.start == nil { h.start = width }
                let d = Double(v.translation.width)
                width = min(max((h.start ?? width) + (growsToLeft ? -d : d), range.lowerBound), range.upperBound)
            }
            .onEnded { _ in h.start = nil })
        .help(tr("Ziehen ändert die Breite. Doppelklick: Standardbreite.", "Drag to change the width. Double-click: default width."))
    }
}

enum RightTab: Int, CaseIterable, Identifiable {
    case material, licht, ansicht, aufkleber, bild
    var id: Int { rawValue }
    var title: String { ["Material", tr("Beleuchtung", "Lighting"), tr("Modell und Kamera", "Model and camera"), tr("Aufkleber", "Stickers"), tr("Rendern", "Render")][rawValue] }
    var short: String { ["Material", tr("Licht", "Light"), tr("Kamera", "Camera"), tr("Aufkleber", "Stickers"), tr("Rendern", "Render")][rawValue] }
    var icon: String { ["circle.lefthalf.filled", "lightbulb", "camera", "tag", "photo"][rawValue] }
}

/// Meldet Mausklicks im selben Fenster, die außerhalb dieser Fläche liegen
struct ClickOutside: NSViewRepresentable {
    let action: () -> Void
    final class Watch: NSView {
        var action: () -> Void = {}
        private var monitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
                if let self, e.window === self.window, !self.bounds.contains(self.convert(e.locationInWindow, from: nil)) { self.action() }
                return e
            }
        }
        override func hitTest(_ p: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Watch { let v = Watch(); v.action = action; return v }
    func updateNSView(_ v: Watch, context: Context) { v.action = action }
}

/// Untere Statuszeile über die ganze Fensterbreite
struct StatusBar: View {
    @ObservedObject var st: AppState
    @ObservedObject var pr = RenderProgress.shared
    /// Solange das Programm arbeitet (Modell laden, Schatten prüfen, Endbild rechnen), wird die ganze Zeile pastellgrün mit dunklem Text
    var active: Bool { (st.loading || st.finalBusy || st.checkingShadow) && !st.statusIsError }
    static let pastel = Color(red: 0.47, green: 0.79, blue: 0.57)
    static let ink = Color(red: 0.04, green: 0.20, blue: 0.10)
    var body: some View {
        HStack(spacing: 14) {
            if st.finalBusy && pr.lowPower {     // ganz vorne und auffällig: er bremst das Rendern
                Label(tr("Energiesparmodus ist an", "Low Power Mode is on"), systemImage: "leaf.fill")
                    .font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill(Color(red: 0.80, green: 0.38, blue: 0.0)))
                    .fixedSize()
            }
            Text(st.status)
                .foregroundStyle(st.statusIsError ? Color.red : (active ? StatusBar.ink : Color.secondary))
                .fontWeight(active ? .medium : .regular)
                .lineLimit(1).truncationMode(.tail).frame(minWidth: 0, alignment: .leading)
            if st.loading && !st.statusIsError {
                StatusTrack(value: nil, ink: StatusBar.ink)
            }
            if st.finalBusy {
                StatusProgress(ink: active ? StatusBar.ink : nil)
            }
            if st.showingFinal { Label(tr("Endbild", "Final image"), systemImage: "checkmark.seal.fill").foregroundStyle(active ? StatusBar.ink : Color.green) }
            Spacer()
            if !st.bodies.isEmpty {
                Text("\(st.bodies.count) \(st.bodies.count == 1 ? tr("Objekt", "object") : tr("Objekte", "objects"))").foregroundStyle(active ? StatusBar.ink : Color.secondary)
                Text(tr("\(st.bodies.reduce(0) { $0 + $1.tris }.formatted()) Polygone", "\(st.bodies.reduce(0) { $0 + $1.tris }.formatted()) polygons")).foregroundStyle(active ? StatusBar.ink : Color.secondary)
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(active ? AnyShapeStyle(StatusBar.pastel) : AnyShapeStyle(.bar))
        .overlay(alignment: .top) { Divider() }
        .animation(.easeInOut(duration: 0.2), value: active)
    }
}

struct ContentView: View {
    @ObservedObject var st: AppState
    @AppStorage("sideWidth") private var sideWRaw: Double = 320
    private var sideW: Double { min(max(sideWRaw, 320), 420) }      // linke Spalte nie schmaler als 320 pt, sonst ist die Objektliste abgeschnitten
    @AppStorage("panelWidth") private var panelW: Double = 340
    @AppStorage("rightTab") private var tabRaw: Int = 0
    var tab: RightTab { RightTab(rawValue: tabRaw) ?? .material }
    /// Beim Wechsel des Reiters endet jedes „Anklicken im Modell“, sonst bliebe die Vorschau grau
    private func endPicking() {
        st.freeRotate = false
        if st.pickingDecal || st.pickingFocus || st.pickingFill { st.status = "" }
        st.pickingDecal = false; st.pickingFocus = false; st.pickingFill = false
    }
    var body: some View {
        VStack(spacing: 0) {
        // Feste Aufteilung: die Größe kommt nur vom Fenster, nie vom Inhalt der Spalten. So kann beim Einstellen nichts mehr springen.
        GeometryReader { geo in
        HStack(spacing: 0) {
            BodyList(st: st).frame(width: sideW, alignment: .leading).clipped()      // feste Breite: der Inhalt darf die Spalte nie aufweiten
            DragDivider(width: Binding(get: { sideW }, set: { sideWRaw = $0 }), range: 320...420, growsToLeft: false)
                .onTapGesture(count: 2) { sideWRaw = 320 }
            PreviewArea(st: st).frame(minWidth: 300, maxWidth: .infinity)
                .background(ClickOutside { if st.freeRotate { st.freeRotate = false } })      // Klick in eine der Seitenspalten
            DragDivider(width: $panelW, range: 300...720, growsToLeft: true)
                .onTapGesture(count: 2) { panelW = 340 }
            VStack(spacing: 0) {
                HStack(spacing: 2) {
                    ForEach(RightTab.allCases) { t in
                        Button { tabRaw = t.rawValue } label: {
                            VStack(spacing: 3) {
                                Image(systemName: t.icon).font(.system(size: 15)).frame(height: 18)
                                Text(t.short).font(.system(size: 10)).lineLimit(1)
                            }.frame(maxWidth: .infinity).frame(height: 44)
                                .background(RoundedRectangle(cornerRadius: 7).fill(tab == t ? Color.primary.opacity(0.12) : Color.clear))
                                .foregroundStyle(tab == t ? Color.primary : Color.secondary)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).help(t.title)
                    }
                }.padding(.horizontal, 10).padding(.vertical, 8)
                    .onChange(of: tabRaw) { _ in endPicking() }
                Divider()
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 16) {
                        switch tab {
                        case .material: MaterialCard(st: st)
                        case .licht: LightCard(st: st)
                        case .ansicht: CameraCard(st: st)
                        case .aufkleber: DecalCard(st: st)
                        case .bild: OutputCard(st: st)
                        }
                    }.frame(width: max(panelW - 28, 180), alignment: .leading).padding(14)      // feste Breite: auch zu breite Elemente (Auswahlknöpfe, lange Namen) lassen das Fenster nicht mehr springen. 17 pt bleiben für den Rollbalken frei
                }
                .frame(width: panelW, alignment: .leading)      // sonst macht SwiftUI die Rollfläche um die Breite des Rollbalkens breiter, sobald er erscheint: das war das Hüpfen
            }.frame(width: panelW, alignment: .leading).clipped()
        }
        .frame(width: geo.size.width, height: geo.size.height, alignment: .leading).clipped()
        }
        StatusBar(st: st)
        }
        .frame(minWidth: max(860, sideW + panelW + 300 + 24), minHeight: 600)      // Fenster nie schmaler als beide Spalten plus Vorschau, sonst wird die rechte Spalte abgeschnitten
        .navigationTitle(st.windowTitle)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { st.renderFinal() } label: {
                    HStack(spacing: 6) {
                        if st.finalBusy { ProgressView().controlSize(.small) } else { Image(systemName: "play.fill").font(.system(size: 10)) }
                        Text(st.finalBusy ? tr("Wird berechnet …", "Calculating …") : tr("Rendern", "Render")).fontWeight(.medium)
                    }.padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .disabled(st.finalBusy || st.checkingShadow || st.modelURL == nil || st.loading)
                .help(tr("Bild rendern (⌘R).", "Render image (⌘R)."))
            }
            ToolbarItem(placement: .primaryAction) {
                if st.finalBusy || st.checkingShadow {
                    Button { st.cancelFinal() } label: {
                        HStack(spacing: 6) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)); Text(tr("Abbrechen", "Cancel")).fontWeight(.medium) }.padding(.horizontal, 6)
                    }
                    .keyboardShortcut(".", modifiers: .command)
                    .help(tr("Rendern abbrechen (⌘.).", "Cancel rendering (⌘.)."))
                }
            }
        }
        .sheet(isPresented: $st.showMaterialLib) { MaterialLibrarySheet(st: st, lib: st.library) }
        .alert(tr("Ansicht umbenennen", "Rename view"), isPresented: Binding(get: { st.renameViewID != nil }, set: { if !$0 { st.renameViewID = nil } })) {
            TextField("Name", text: $st.renameText)
            Button(tr("Abbrechen", "Cancel"), role: .cancel) { st.renameViewID = nil }
            Button("OK") { st.renameCurrentView() }
        }
        .sheet(isPresented: $st.showOnlineLib) { OnlineMaterialSheet(st: st, cat: st.online) }
        .sheet(isPresented: $st.showHDRILib, onDismiss: { st.hdriPickForReflection = false }) { HDRILibrarySheet(st: st, lib: st.library) }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let p = providers.first else { return false }
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { DispatchQueue.main.async { st.open(url) } }
            }
            return true
        }
        .overlay(alignment: .top) {
            if st.blenderMissing {
                HStack(spacing: 10) {
                    Text(st.blenderTooOld ? tr("Blender ist zu alt. Nötig ist 4.2 oder neuer.", "Blender is too old. 4.2 or newer is required.") : tr("Render Butler braucht Blender (kostenlos). Laden, in „Programme“ ziehen und einmal öffnen.", "Render Butler needs Blender (free). Download it, drag it into “Applications” and open it once."))
                    Link(tr("Blender laden", "Download Blender"), destination: URL(string: "https://www.blender.org/download/")!).buttonStyle(.borderedProminent)
                    Button(tr("Erneut prüfen", "Check again")) { st.objectWillChange.send(); st.buildThumbs() }
                }
                .padding(8).background(Color.red.opacity(0.9)).foregroundStyle(.white).cornerRadius(6).padding(.top, 6)
            }
        }
    }
}

@MainActor func confirmDelete(_ name: String) -> Bool {
    let a = NSAlert()
    a.messageText = tr("„\(name)“ löschen?", "Delete “\(name)”?")
    a.addButton(withTitle: tr("Löschen", "Delete")).hasDestructiveAction = true
    a.addButton(withTitle: tr("Abbrechen", "Cancel"))
    return a.runModal() == .alertFirstButtonReturn
}

/// Fragt beim Schließen des Hauptfensters nach ungesicherten Änderungen; bei „Abbrechen“ bleibt das Fenster offen.
final class CloseGuard: NSObject, NSWindowDelegate {
    let st: AppState
    var original: NSWindowDelegate?
    init(st: AppState, original: NSWindowDelegate?) { self.st = st; self.original = original }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let ok = MainActor.assumeIsolated { () -> Bool in
            if !st.mayAbortRender() { return false }
            if !st.confirmDiscard() { st.renderAbortOK = false; return false }
            st.dirty = false      // bewusst verworfen oder gesichert: das Beenden fragt nicht noch einmal
            return true
        }
        guard ok else { return false }
        return original?.windowShouldClose?(sender) ?? true
    }
    override func responds(to aSelector: Selector!) -> Bool { super.responds(to: aSelector) || (original?.responds(to: aSelector) ?? false) }
    override func forwardingTarget(for aSelector: Selector!) -> Any? { original?.responds(to: aSelector) == true ? original : super.forwardingTarget(for: aSelector) }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var state: AppState?
    private var closeGuard: CloseGuard?
    func installCloseGuard(_ st: AppState) {
        // Das Fenster ist beim ersten Aufruf oft noch nicht sichtbar: wiederholen, bis die Fensterüberwachung sitzt
        // (und erneut prüfen, falls SwiftUI den Fensterdelegaten später wieder austauscht)
        var tries = 0
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { t in
            tries += 1
            MainActor.assumeIsolated {
                if let w = NSApp.windows.first(where: { $0.isVisible && $0.styleMask.contains(.closable) && $0.contentView != nil && !($0 is NSPanel) && !($0.delegate is ResultDelegate) }) {
                    if !(w.delegate is CloseGuard) {
                        let g = CloseGuard(st: st, original: w.delegate)
                        self.closeGuard = g
                        w.delegate = g
                    }
                }
                if tries > 60 { t.invalidate() }
            }
        }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        setvbuf(stdout, nil, _IONBF, 0)
        try? FileManager.default.removeItem(atPath: NSTemporaryDirectory() + "Render Butler/final")      // Reste ungespeicherter Ergebnisse
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            if !ResultWindow.confirmAll() { return .terminateCancel }
            if let st = state {
                if !st.mayAbortRender() { return .terminateCancel }
                if !st.confirmDiscard() { st.renderAbortOK = false; return .terminateCancel }
            }
            return .terminateNow
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { state?.shutdown(); state?.saveParams() }
        UserDefaults.standard.synchronize()
    }
    private var pendingURLs: [URL] = []
    func application(_ sender: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            if let st = state, let u = urls.first { st.open(u) } else { pendingURLs = urls }   // App startet gerade erst
        }
    }
    func flushPending() {
        guard let st = state, let u = pendingURLs.first else { return }
        pendingURLs = []
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { st.open(u) }
    }
}

/// Sprechende Namen für die Teile des Demo-Modells, in der Sprache der App
enum RenderDemo {
    static var names: [String: String] {
        ["Blitz": tr("Blitz", "Flash"), "Fliege": tr("Fliege", "Bow tie"), "Gold": tr("Golddetails", "Gold details"),
         "Kamera": tr("Kamera und Körper", "Camera and tuxedo"), "Linse": tr("Linse", "Lens"),
         "Silber": tr("Metallteile", "Metal trim"), "Weiß": tr("Gesicht und Hemd", "Face and shirt")]
    }
    static func name(_ state: inout AppState.ModelState) {
        let neu = names.filter { $0.key != $0.value }
        state.renames = neu
        state.specs = Dictionary(uniqueKeysWithValues: state.specs.map { (neu[$0.key] ?? $0.key, $0.value) })
        state.hidden = state.hidden?.map { neu[$0] ?? $0 }
    }
}

// MARK: - Update-Suche

/// Fragt bei GitHub nach der neuesten Version und lädt sie auf Wunsch als ZIP. Installiert wird nichts.
/// Ohne den Schalter in den Einstellungen geht die App von sich aus nie ins Internet.
final class Updates: ObservableObject {
    static let shared = Updates()
    struct Release: Equatable { var version: String, url: URL, sha256: String }
    enum State: Equatable { case idle, searching, current, found(Release), loading(Double), loaded(URL), failed(String) }

    @Published var atStart = UserDefaults.standard.bool(forKey: "updateSuche") {
        didSet { UserDefaults.standard.set(atStart, forKey: "updateSuche") }
    }
    @Published var state = State.idle
    var api = URL(string: "https://api.github.com/repos/Ralle2D/render-butler/releases/latest")!
    var installed = appVersion
    private var watch: NSKeyValueObservation?
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral   // keine Cookies, kein Zwischenspeicher
        c.timeoutIntervalForRequest = 15
        c.httpAdditionalHeaders = ["User-Agent": "Render Butler", "Accept": "application/vnd.github+json"]
        return URLSession(configuration: c)
    }()

    var busy: Bool { if case .loading = state { return true }; return state == .searching }

    var text: String {
        switch state {
        case .idle: return tr("Installiert ist \(installed)", "You have \(installed)")
        case .searching: return tr("Suche läuft …", "Checking…")
        case .current: return tr("\(installed) ist die neueste Version", "\(installed) is the latest version")
        case .found(let r): return tr("\(r.version) ist verfügbar", "\(r.version) is available")
        case .loading(let p): return tr("Update wird geladen: \(Int(p * 100)) %", "Downloading update: \(Int(p * 100))%")
        case .loaded(let u): return tr("Geladen: \(u.lastPathComponent)", "Downloaded: \(u.lastPathComponent)")
        case .failed(let t): return t
        }
    }

    /// „1.10.0“ ist neuer als „1.9.2“
    static func newer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    /// Antwort von GitHub lesen; geladen wird nur eine ZIP von github.com, zu der eine Prüfsumme vorliegt
    static func parse(_ data: Data) -> Release? {
        guard let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let tag = d["tag_name"] as? String,
              let assets = d["assets"] as? [[String: Any]] else { return nil }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        for a in assets {
            guard let n = a["name"] as? String, n.hasPrefix("Render-Butler-"), n.hasSuffix(".zip"),
                  let u = (a["browser_download_url"] as? String).flatMap(URL.init(string:)), u.scheme == "https", u.host == "github.com",
                  let h = a["digest"] as? String, h.hasPrefix("sha256:") else { continue }
            return Release(version: version, url: u, sha256: String(h.dropFirst(7)))
        }
        return nil
    }

    func searchAtStart() {
        guard atStart else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.search(quiet: true) }
    }

    /// quiet: beim Start, Fehler stehen dann nur im Protokoll
    func search(quiet: Bool = false, ask: Bool = true) {
        guard !busy else { return }
        state = .searching
        session.dataTask(with: api) { data, resp, err in
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            let r = ok ? data.flatMap(Updates.parse) : nil
            DispatchQueue.main.async {
                guard let r else {
                    NSLog("%@", "Update-Suche: \(err?.localizedDescription ?? "keine brauchbare Antwort (\((resp as? HTTPURLResponse)?.statusCode ?? 0))")")
                    self.state = quiet ? .idle : .failed(err != nil ? tr("Keine Verbindung zu GitHub", "Can’t connect to GitHub") : tr("GitHub hat keine Version gemeldet", "GitHub didn’t report a version"))
                    return
                }
                guard Updates.newer(r.version, than: self.installed) else { self.state = .current; return }
                self.state = .found(r)
                if ask { self.offer(r) }
            }
        }.resume()
    }

    func offer(_ r: Release) {
        // steht gerade ein anderer Dialog offen, nicht dazwischenfunken
        if NSApp.modalWindow != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.offer(r) }; return }
        let a = NSAlert()
        a.messageText = tr("Render Butler \(r.version) ist verfügbar", "Render Butler \(r.version) is available")
        a.informativeText = tr("Installiert ist \(installed).", "You have \(installed).")
        a.addButton(withTitle: tr("Laden", "Download")); a.addButton(withTitle: tr("Später", "Later"))
        if a.runModal() == .alertFirstButtonReturn { load(r) }
    }

    func load(_ r: Release, into folder: URL? = nil) {
        guard !busy, let dir = folder ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        state = .loading(0)
        let t = session.downloadTask(with: r.url) { tmp, resp, err in
            let result: State
            do {
                if let err { throw err }
                guard let tmp, (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure(tr("GitHub hat die Datei nicht geliefert", "GitHub didn’t deliver the file")) }
                let hash = SHA256.hash(data: try Data(contentsOf: tmp, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
                guard hash == r.sha256.lowercased() else { throw Failure(tr("Prüfsumme stimmt nicht", "Checksum doesn’t match")) }
                let base = r.url.deletingPathExtension().lastPathComponent
                var to = dir.appendingPathComponent(base + ".zip"), n = 2
                while FileManager.default.fileExists(atPath: to.path) { to = dir.appendingPathComponent("\(base) \(n).zip"); n += 1 }
                try FileManager.default.moveItem(at: tmp, to: to)
                // wie beim Laden im Browser kennzeichnen, damit macOS die neue App beim ersten Öffnen prüft
                var v = URLResourceValues()
                v.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Render Butler", kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
                try to.setResourceValues(v)
                result = .loaded(to)
            } catch { result = .failed(error.localizedDescription) }
            DispatchQueue.main.async {
                self.watch = nil
                self.state = result
                switch result {
                case .loaded(let u): NSLog("%@", "Update geladen: \(u.lastPathComponent)"); if folder == nil { NSWorkspace.shared.activateFileViewerSelecting([u]) }
                case .failed(let why):
                    NSLog("%@", "Update nicht geladen: \(why)")
                    guard folder == nil else { return }
                    let a = NSAlert(); a.messageText = tr("Update nicht geladen", "Update not downloaded"); a.informativeText = why; a.runModal()
                default: break
                }
            }
        }
        watch = t.progress.observe(\.fractionCompleted) { p, _ in
            let f = p.fractionCompleted
            DispatchQueue.main.async { if case .loading = self.state { self.state = .loading(min(1, max(0, f))) } }
        }
        t.resume()
    }

    struct Failure: LocalizedError { let t: String; init(_ t: String) { self.t = t }; var errorDescription: String? { t } }
}

/// Ergebnis der Suche aus dem Menü, falls es keine neue Version gibt
enum UpdateStatus {
    static func show() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            let u = Updates.shared
            if u.state == .searching { show(); return }
            switch u.state {
            case .current, .failed:
                let a = NSAlert(); a.messageText = u.text; a.runModal()
            default: break
            }
        }
    }
}

// MARK: - Über Render Butler

struct AboutView: View {
    static let gitHub = URL(string: "https://github.com/Ralle2D/render-butler")!
    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: 112, height: 112)
            Text("Render Butler").font(.system(size: 22, weight: .bold)).padding(.top, 10)
            Text("Version \(appVersion)").font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 2)
            Text(tr("Macht aus deinem 3D-Modell ein schönes Bild.\nStets zu Diensten.", "Turns your 3D model into a beautiful picture.\nAt your service."))
                .font(.system(size: 13)).multilineTextAlignment(.center).fixedSize().padding(.top, 14)
            Text(tr("von Ralle", "by Ralle")).font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 12)
            Button("GitHub") { NSWorkspace.shared.open(Self.gitHub) }.padding(.top, 14)
            Divider().padding(.top, 18)
            Text(tr("Rendert mit Blender. Beleuchtungen: Poly Haven.\nMaterialien: Poly Haven und ambientCG (alle CC0).\nFreie Software unter der GPL 3.0.", "Renders with Blender. Lighting: Poly Haven.\nMaterials: Poly Haven and ambientCG (all CC0).\nFree software under the GPL 3.0."))
                .font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize().padding(.top, 14)
        }
        .padding(.horizontal, 32).padding(.top, 12).padding(.bottom, 18)
        .fixedSize()
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

enum AboutController {
    private static var window: NSWindow?
    static func show() {
        if window == nil {
            let v = NSHostingView(rootView: AboutView())
            let w = NSWindow(contentRect: NSRect(origin: .zero, size: v.fittingSize), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.title = tr("Über Render Butler", "About Render Butler")
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.contentView = v
            window = w; w.center()
        }
        window?.makeKeyAndOrderFront(nil)
    }
}

@main
struct RenderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var st = AppState()
    @ObservedObject private var updates = Updates.shared     // sonst merkt das Menü nicht, dass sich der Haken geändert hat
    init() {
        signal(SIGPIPE, SIG_IGN)      // stirbt Blender, darf das Schreiben an ihn die App nicht mitreißen
        SharedFolder.prepare()
    }
    /// Erster Start: rund 85 % des Bildschirms, sonst wirkt das Fenster auf großen Monitoren winzig. Danach merkt sich macOS die eigene Größe
    static var startSize: CGSize {
        let s = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        return CGSize(width: (s.width * 0.85).rounded(), height: (s.height * 0.9).rounded())
    }
    var body: some Scene {
        WindowGroup("Render Butler") {
            ContentView(st: st).onAppear { delegate.state = st; delegate.flushPending(); delegate.installCloseGuard(st); Updates.shared.searchAtStart() }
        }
        .windowToolbarStyle(.unified(showsTitle: true))
        .defaultSize(width: RenderApp.startSize.width, height: RenderApp.startSize.height)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(tr("Über Render Butler", "About Render Butler")) { AboutController.show() }
                Button(tr("Nach Updates suchen …", "Check for Updates…")) { Updates.shared.search(); UpdateStatus.show() }
                Toggle(tr("Beim Start nach Updates suchen", "Check for Updates at Launch"), isOn: $updates.atStart)
            }
            CommandGroup(replacing: .undoRedo) {
                Button(tr("Rückgängig", "Undo")) {
                    if NSApp.keyWindow?.firstResponder is NSText { NSApp.sendAction(Selector(("undo:")), to: nil, from: nil) } else { st.undo() }
                }.keyboardShortcut("z").disabled(st.undoCount == 0 && !(NSApp.keyWindow?.firstResponder is NSText))
                Button(tr("Wiederholen", "Redo")) {
                    if NSApp.keyWindow?.firstResponder is NSText { NSApp.sendAction(Selector(("redo:")), to: nil, from: nil) } else { st.redo() }
                }.keyboardShortcut("z", modifiers: [.command, .shift]).disabled(st.redoCount == 0 && !(NSApp.keyWindow?.firstResponder is NSText))
            }
            CommandGroup(replacing: .sidebar) {}
            CommandGroup(replacing: .toolbar) {}
            CommandGroup(replacing: .saveItem) {
                Button(tr("Schließen", "Close")) { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w")     // fragt beim Hauptfenster wie der rote Knopf
                Divider()
                Button(tr("Speichern", "Save")) { st.saveProject(forceAsk: false) }.keyboardShortcut("s").disabled(st.modelURL == nil || st.loading || (!st.dirty && st.projectName != nil))
                Button(tr("Speichern unter …", "Save as …")) { st.saveProject(forceAsk: true) }.keyboardShortcut("s", modifiers: [.command, .shift]).disabled(st.modelURL == nil || st.loading)
                Divider()
                Button(tr("Zurück zur gespeicherten Version …", "Revert to Saved…")) { st.revertToSaved() }.disabled(st.projectURL == nil || st.loading || !st.dirty)
            }
            CommandGroup(replacing: .newItem) {
                Button(tr("Modell oder Projekt öffnen …", "Open model or project …")) { st.chooseAndOpenAny() }.keyboardShortcut("o")
                Menu(tr("Zuletzt benutzt", "Recently used")) {
                    ForEach(st.recentModels, id: \.self) { u in
                        Button(u.lastPathComponent) { st.open(u) }
                    }
                    if !st.recentModels.isEmpty { Divider() }
                    Button(tr("Menü löschen", "Clear menu")) { st.clearRecentModels() }.disabled(st.recentModels.isEmpty)
                }
                Divider()
                Button(tr("Bild rendern", "Render image")) { st.renderFinal() }.keyboardShortcut("r").disabled(st.finalBusy || st.modelURL == nil || st.loading)
            }
        }
    }
}
