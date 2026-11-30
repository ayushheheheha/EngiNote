import PencilKit
import SwiftUI

/// One of the user's pens in the tray: its kind, colour, thickness and opacity.
struct Pen: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var type: String            // pen, flow, brush, pencil, crayon, highlighter, glow, laser
    var color: String           // #rrggbb
    var size: Double            // 0.5...12
    var opacity: Double         // 0.1...1
    var straight: Bool?         // a highlighter that makes a nearly straight stroke straight

    static let types = ["pen", "flow", "brush", "pencil", "crayon", "highlighter", "glow", "laser"]
    static let names = ["pen": "Ballpoint", "flow": "Fountain pen", "brush": "Brush", "pencil": "Pencil",
                        "crayon": "Crayon", "highlighter": "Highlighter", "glow": "Glow pen", "laser": "Laser"]
    static let most = 12
    private static let sizes = ["pen": 3.0, "flow": 4, "brush": 5, "pencil": 3, "crayon": 4, "highlighter": 4, "glow": 4, "laser": 4]

    init(type: String, color: String) {
        self.type = type
        self.color = color
        size = Pen.usualSize(type)
        opacity = type == "highlighter" ? 0.35 : 1
        straight = type == "highlighter" ? true : nil
    }

    static func usualSize(_ type: String) -> Double { sizes[type] ?? 3 }
    /// Three thicknesses a tap away: fine, usual, broad.
    var presets: [Double] { [0.5, 1, 2].map { min(12, max(0.5, (Pen.usualSize(type) * $0 * 2).rounded() / 2)) } }

    var name: String { Pen.names[type] ?? "Pen" }
    var uiColor: UIColor { UIColor(hex: color) }

    /// The PencilKit ink this pen is, and how wide a size of 1 is in page units (a page is 900 units wide).
    private var ink: (PKInkingTool.InkType, CGFloat) {
        switch type {
        case "pen": return (.monoline, 1)
        case "flow": return (.fountainPen, 1.7)
        case "brush": return (.pen, 2)
        case "pencil": return (.pencil, 1.8)
        case "crayon": return (.crayon, 4)
        case "highlighter": return (.marker, 5.5)
        case "glow": return (.monoline, 1.4)
        default: return (.pen, 1.4)
        }
    }

    /// The tool this pen draws with. `k`: page units to the canvas's points.
    func tool(k: CGFloat) -> PKInkingTool {
        let (kind, per) = ink
        let range = kind.validWidthRange
        let width = min(max(CGFloat(size) * k * per, range.lowerBound), range.upperBound)
        return PKInkingTool(kind, color: uiColor.withAlphaComponent(CGFloat(opacity)), width: width)
    }

    /// The soft light round a glow pen's stroke.
    static func halo(of stroke: PKStroke, color: UIColor) -> PKStroke {
        let points = stroke.path.map {
            PKStrokePoint(location: $0.location, timeOffset: $0.timeOffset, size: CGSize(width: $0.size.width * 3.5, height: $0.size.height * 3.5),
                          opacity: $0.opacity, force: $0.force, azimuth: $0.azimuth, altitude: $0.altitude)
        }
        return PKStroke(ink: PKInk(.marker, color: color.withAlphaComponent(0.3)),
                        path: PKStrokePath(controlPoints: points, creationDate: stroke.path.creationDate), transform: stroke.transform, mask: nil)
    }
}

/// What is remembered between launches: the pens, and the switches of Settings (those live in UserDefaults
/// under the names in `defaults`, and the views read them with @AppStorage).
@MainActor
final class Prefs: ObservableObject {
    static let shared = Prefs()

    static let defaults: [String: Any] = [
        "eraserSize": 8.0, "eraserPixels": false, "autoErase": false, "textSize": 28.0, "fingerDraws": false,
        "penShadow": true, "pencilTap": "eraser", "pencilSqueeze": "palette", "followPen": true, "noteTabs": true,
        "holdShape": true, "quickBar": true,
        "lecCam": false, "lecFull": false, "precheck": true,
        "recCount": true, "recMic": true, "recEnhance": false, "recWrap": false, "recQuality": "standard",
        "theme": "", "sort": "edited",
    ]
    static let pencilActions: [(String, String)] = [
        ("palette", "Quick palette"), ("eraser", "Switch to the eraser"), ("undo", "Undo"), ("redo", "Redo"),
        ("previous", "Go back to the last tool"), ("lasso", "Lasso"), ("hand", "Hand"), ("none", "Nothing"),
    ]
    static let colors = ["#111111", "#ffffff", "#e03131", "#ff1744", "#1c7ed6", "#2f9e44", "#f08c00", "#ffea00", "#7048e8"]

    @Published var pens: [Pen] { didSet { save() } }
    @Published var recent: [String] { didSet { UserDefaults.standard.set(recent, forKey: "recentColors") } }

    private init() {
        UserDefaults.standard.register(defaults: Prefs.defaults)
        let first = [("pen", "#111111"), ("flow", "#1c7ed6"), ("pen", "#ff1744"), ("pencil", "#111111"), ("glow", "#ffea00"), ("highlighter", "#ffea00")]
        var list: [Pen] = []
        if let d = UserDefaults.standard.data(forKey: "pens"), let saved = try? JSONDecoder().decode([Pen].self, from: d) {
            list = saved.filter { Pen.types.contains($0.type) }
        }
        pens = list.isEmpty ? first.map { Pen(type: $0.0, color: $0.1) } : Array(list.prefix(Pen.most))
        recent = UserDefaults.standard.stringArray(forKey: "recentColors") ?? []
    }

    private func save() {
        if let d = try? JSONEncoder().encode(pens) { UserDefaults.standard.set(d, forKey: "pens") }
    }

    func pen(_ id: String) -> Pen? { pens.first { $0.id == id } }

    func update(_ id: String, _ change: (inout Pen) -> Void) {
        guard let i = pens.firstIndex(where: { $0.id == id }) else { return }
        change(&pens[i])
    }

    /// Another pen like this one, beside it.
    @discardableResult
    func duplicate(_ id: String) -> Pen? {
        guard pens.count < Pen.most, let i = pens.firstIndex(where: { $0.id == id }) else { return nil }
        var copy = pens[i]
        copy.id = UUID().uuidString
        pens.insert(copy, at: i + 1)
        return copy
    }

    func move(_ id: String, by step: Int) {
        guard let i = pens.firstIndex(where: { $0.id == id }), pens.indices.contains(i + step) else { return }
        pens.swapAt(i, i + step)
    }

    /// A colour chosen with the colour picker comes back as a swatch.
    func remember(_ hex: String) {
        guard !Prefs.colors.contains(hex) else { return }
        recent = Array(([hex] + recent.filter { $0 != hex }).prefix(5))
    }
}

extension UIColor {
    var hex: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        func c(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", c(r), c(g), c(b))
    }
}
