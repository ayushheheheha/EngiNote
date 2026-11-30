import PDFKit
import PencilKit
import SwiftUI

/// For the simulator check (a simulator cannot be tapped): launch flags that put things on the screen, so a
/// picture of it shows whether they work, and "-demo-checks", which drives the editor and writes what held and
/// what did not to Documents/checks.txt. Nothing here runs without a -demo flag.
enum SelfTest {
    static func has(_ flag: String) -> Bool { CommandLine.arguments.contains(flag) }

    @MainActor
    static func run(_ work: Workspace, _ chrome: Chrome) async {
        guard CommandLine.arguments.contains(where: { $0.hasPrefix("-demo") }) else { return }
        await pause(2.5)
        if has("-demo-library") { work.toLibrary(); return }
        if has("-demo-checks") { await Checks(work: work).run(); return }
        guard let model = work.front else { return }
        if has("-demo-ink") { model.demoInk() }
        if has("-demo-zoom") {
            await pause(0.5)
            model.view.scaleFactor = model.view.scaleFactorForSizeToFit * 3.4
            await pause(0.3)
            // (a page's own coordinates start at its bottom left)
            if let p = model.document.page(at: 0) { model.view.go(to: CGRect(x: 0, y: p.shownSize.height - 330, width: 360, height: 300), on: p) }
        }
        if has("-demo-panes") {
            chrome.calc = true
            chrome.pages = true
        }
        if has("-demo-wide") {
            chrome.setWide(true)
            Recording.shared.asking = true
        }
        if has("-demo-full") { chrome.full = true }
        if has("-demo-cover") { await model.toggleCover() }
        if has("-demo-palette") { model.palette = CGPoint(x: 600, y: 520) }
        if has("-demo-shadow") { model.demoShadow() }
        if has("-demo-search") {
            chrome.search = true
            model.search("needle")
        }
    }

    static func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
}

@MainActor
private final class Checks {
    let work: Workspace
    var lines: [String] = []
    init(work: Workspace) { self.work = work }

    private var report: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("checks.txt") }

    private func check(_ ok: Bool, _ name: String, _ extra: String = "") {
        lines.append("\(ok ? "PASS" : "FAIL") \(name) \(extra)")
        try? lines.joined(separator: "\n").write(to: report, atomically: true, encoding: .utf8)
    }

    private func pause(_ s: Double = 0.35) async { await SelfTest.pause(s) }

    /// Thirty pages, each numbered, with a red square in its top left corner; the second turned, the third cropped.
    private func testPDF() -> URL {
        let rect = CGRect(x: 0, y: 0, width: 595, height: 842)
        let data = UIGraphicsPDFRenderer(bounds: rect).pdfData { ctx in
            for n in 1...30 {
                ctx.beginPage()
                UIColor.white.setFill()
                ctx.fill(rect)
                UIColor.systemRed.setFill()
                ctx.fill(CGRect(x: 60, y: 60, width: 80, height: 80))
                let words = n == 5 ? "Page \(n): the needle is here" : "Page \(n) of the test"
                (words as NSString).draw(at: CGPoint(x: 160, y: 80), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 28), .foregroundColor: UIColor.black])
            }
        }
        let doc = PDFDocument(data: data)!
        doc.page(at: 1)?.rotation = 90
        doc.page(at: 2)?.setBounds(rect.insetBy(dx: 40, dy: 40), for: .cropBox)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Test lecture.pdf")
        doc.write(to: url)
        return url
    }

    private func wave(_ o: PageOverlay, _ pen: Pen, y: CGFloat, ripple: CGFloat = 20) -> PKStroke {
        let k = o.k
        let points = (0...40).map { i in CGPoint(x: (100 + CGFloat(i) * 12) * k, y: (y + ripple * sin(CGFloat(i) / 3)) * k) }
        let tool = pen.tool(k: k)
        return EditorModel.stroke(points, ink: tool.ink, width: tool.width)
    }

    /// How dark and how red the picture is at a point (in its own points).
    private func colour(_ image: UIImage, _ p: CGPoint) -> (r: Int, g: Int, b: Int) {
        guard let cg = image.cgImage else { return (-1, -1, -1) }
        var px = [UInt8](repeating: 0, count: 4)
        px.withUnsafeMutableBytes { raw in
            guard let c = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            c.draw(cg, in: CGRect(x: -p.x * image.scale, y: -(CGFloat(cg.height) - 1 - p.y * image.scale), width: CGFloat(cg.width), height: CGFloat(cg.height)))
        }
        return (Int(px[0]), Int(px[1]), Int(px[2]))
    }

    func run() async {
        guard let store = work.store else { return check(false, "a store") }
        // by default, turned pages are drawn upright as the file comes in
        if let up = store.importPDF(at: testPDF(), folder: nil), let doc = PDFDocument(url: store.pdfURL(up.id)), let second = doc.page(at: 1) {
            check(second.rotation == 0 && second.shownSize.width > second.shownSize.height && doc.pageCount == 30, "import: turned pages come in upright", "\(second.rotation) \(second.shownSize)")
            let shot = second.thumbnail(of: CGSize(width: 842, height: 595), for: .cropBox), corner = colour(shot, CGPoint(x: 842 - 100, y: 100))
            check(corner.r > 180 && corner.g < 120, "and look as they did", "\(corner)")
            check(doc.findString("Page 2 of", withOptions: []).count == 1, "and keep their text")
            store.delete(up.id)
        } else { check(false, "import with turned pages") }
        guard let info = store.importPDF(at: testPDF(), folder: nil, keepTurns: true) else { return check(false, "import a PDF") }
        check(info.imported == true, "import a PDF")
        work.show(info)
        await pause(2.5)
        guard let model = work.front, model.id == info.id else { return check(false, "the PDF opens") }
        check(model.pageCount == 30, "thirty pages", "\(model.pageCount)")
        guard let first = model.firstOverlay else { return check(false, "an overlay on the first page") }

        // pens, undo, glow, shapes
        let prefs = Prefs.shared
        var black = Pen(type: "pen", color: "#111111")
        black.size = 10   // broad, so that a point of it can be looked at in a picture
        let glow = Pen(type: "glow", color: "#1c7ed6"), marker = Pen(type: "highlighter", color: "#ffea00")
        prefs.pens = [black, glow, marker] + prefs.pens.prefix(5)
        model.tool = .pen(black.id)
        await pause()
        let count = { first.canvas.drawing.strokes.count }
        model.test(stroke: wave(first, black, y: 400), on: first)
        await pause()
        check(count() == 1, "a stroke", "\(count())")
        check(model.view.history.canUndo, "it can be undone")
        model.undo(); await pause()
        check(count() == 0, "undo takes it away", "\(count())")
        model.redo(); await pause()
        check(count() == 1, "redo brings it back", "\(count())")

        model.tool = .pen(glow.id); await pause()
        model.test(stroke: wave(first, glow, y: 480), on: first); await pause()
        check(count() == 3, "a glow stroke has its light", "\(count())")
        model.undo(); await pause()
        check(count() == 1, "one undo takes stroke and light", "\(count())")
        model.redo(); await pause()

        model.tool = .pen(black.id); await pause()
        let a = CGPoint(x: 120 * first.k, y: 560 * first.k), b = CGPoint(x: 560 * first.k, y: 560 * first.k)
        model.test(stroke: wave(first, black, y: 560, ripple: 60), on: first, held: Shapes.straight(a, b)); await pause()
        let straightened = first.canvas.drawing.strokes.last?.renderBounds.height ?? 999
        check(straightened < 20 * first.k, "a held stroke takes its shape", "height \(straightened)")
        model.undo(); await pause()
        check(count() == 3, "and one undo removes it", "\(count())")
        model.redo(); await pause()

        model.tool = .pen(marker.id); await pause()
        model.test(stroke: wave(first, marker, y: 640, ripple: 3), on: first); await pause()
        let flat = first.canvas.drawing.strokes.last.map { $0.path.map { $0.location.y } } ?? []
        check(!flat.isEmpty && (flat.max()! - flat.min()!) < 1.5, "the highlighter straightens a line", "\((flat.max() ?? 0) - (flat.min() ?? 0))")

        // the page as a picture, in whatever theme: black ink stays black, the red square is top left
        if let shot = model.thumbnail(0, width: 595) {
            let ink = colour(shot, CGPoint(x: 100 * 595 / 900, y: 400 * 595 / 900))
            check(ink.r < 90 && ink.g < 90 && ink.b < 90, "black ink is black on the page", "\(ink)")
            let square = colour(shot, CGPoint(x: 100, y: 100))
            check(square.r > 180 && square.g < 120, "the PDF is the right way up", "\(square)")
        } else { check(false, "a thumbnail") }

        // turned and cropped pages: the overlay is the page as shown
        for index in [1, 2] {
            model.go(to: index); await pause(1)
            guard let page = model.document.page(at: index), let o = model.overlays[page] else { check(false, "an overlay on page \(index + 1)"); continue }
            let want = page.inkSize
            check(abs(o.bounds.width - want.width) < 2 && abs(o.bounds.height - want.height) < 2, "page \(index + 1): the ink layer is the page's", "overlay \(o.bounds.size) page \(want)")
            // where the screen shows a point of that layer is where pictures of the page draw it
            let u = CGPoint(x: want.width * 0.2, y: want.height * 0.1)
            let on = o.convert(u, to: model.view), all = o.convert(o.bounds, to: model.view)
            let seen = CGPoint(x: (on.x - all.minX) / all.width, y: (on.y - all.minY) / all.height)
            let drawn = u.applying(page.inkTransform), size = page.shownSize
            check(abs(seen.x - drawn.x / size.width) < 0.02 && abs(seen.y - drawn.y / size.height) < 0.02,
                  "page \(index + 1): pictures put ink where the screen does", "screen \(seen) picture \(drawn.x / size.width), \(drawn.y / size.height)")
            model.tool = .pen(black.id); await pause(0.2)
            model.test(stroke: wave(o, black, y: 250), on: o); await pause()
        }
        if let turned = model.thumbnail(1, width: 842) {
            // turned a quarter right, the square goes to the top right corner
            let corner = colour(turned, CGPoint(x: 842 - 100, y: 100))
            check(corner.r > 180 && corner.g < 120, "a turned page is drawn turned", "\(corner)")
        }

        for index in [1, 2] {   // the wave drawn at (100, 250) of each is there in its picture
            guard let page = model.document.page(at: index), let shot = model.thumbnail(index, width: page.shownSize.width) else { check(false, "a picture of page \(index + 1)"); continue }
            let k = page.inkSize.width / 900
            let at = CGPoint(x: 100 * k, y: 250 * k).applying(page.inkTransform), ink = colour(shot, at)
            check(ink.r < 90 && ink.g < 90 && ink.b < 90, "page \(index + 1): its ink is in its picture", "\(ink) at \(at)")
        }

        // a long PDF does not keep every page it showed
        for index in 3..<30 { model.go(to: index); await pause(0.25) }
        await pause(1)
        check(model.overlays.count <= 12, "pages only read are let go", "\(model.overlays.count) kept")
        model.go(to: 0); await pause(1)
        check(model.firstOverlay?.canvas.drawing.strokes.count == 5, "the written page keeps its ink", "\(model.firstOverlay?.canvas.drawing.strokes.count ?? -1)")

        // search, contents
        model.search("needle"); await pause()
        check(model.found.count == 1, "find a word", "\(model.found.count)")
        model.endSearch()

        // lasso: duplicate, copy, paste on another page
        model.go(to: 0); await pause(1)
        if let o = model.firstOverlay {
            model.tool = .lasso; await pause()
            o.select(in: UIBezierPath(rect: CGRect(x: 80 * o.k, y: 360 * o.k, width: 520 * o.k, height: 80 * o.k)))
            await pause()
            let before = o.canvas.drawing.strokes.count
            check(model.hasSelection, "the lasso takes a stroke")
            model.duplicateSelection(); await pause()
            check(o.canvas.drawing.strokes.count == before + 1, "duplicate", "\(o.canvas.drawing.strokes.count)")
            model.undo(); await pause()
            check(o.canvas.drawing.strokes.count == before, "undo the duplicate", "\(o.canvas.drawing.strokes.count)")
            o.select(in: UIBezierPath(rect: CGRect(x: 80 * o.k, y: 360 * o.k, width: 520 * o.k, height: 80 * o.k)))
            model.copySelection()
            model.go(to: 3); await pause(1)
            model.paste(); await pause()
            let pasted = model.document.page(at: 3).flatMap { model.overlays[$0] }?.canvas.drawing.strokes.count ?? -1
            check(pasted == 1, "paste on another page", "\(pasted)")
        }

        // saved, and read back
        model.saveNow()
        let again = EditorModel(info: model.info, store: store)
        check(again.written(0) && again.written(1) && again.written(3) && !again.written(10), "what was written is saved")

        // export
        if let url = await model.exportPDF(), let out = PDFDocument(url: url) {
            check(out.pageCount == 30, "export: every page", "\(out.pageCount)")
            let size = out.page(at: 1)?.shownSize ?? .zero
            check(size.width > size.height, "export: the turned page stays turned", "\(size)")
            if let p = out.page(at: 0) {
                let shot = p.thumbnail(of: CGSize(width: 595, height: 842), for: .cropBox)
                let ink = colour(shot, CGPoint(x: 100 * 595 / 900, y: 400 * 595 / 900)), square = colour(shot, CGPoint(x: 100, y: 100))
                check(ink.r < 120 && square.r > 180 && square.g < 120, "export: page and ink are there", "\(ink) \(square)")
            }
        } else { check(false, "export") }

        // pages
        model.addPage(after: 0); await pause(0.8)
        check(model.pageCount == 31, "add a page", "\(model.pageCount)")
        model.deletePage(1); await pause(0.8)
        check(model.pageCount == 30, "delete a page", "\(model.pageCount)")

        // Recently Deleted
        store.duplicate(info.id)
        if let copy = store.kept.first(where: { $0.name == info.name + " copy" }) {
            store.trash(copy.id)
            check(!store.kept.contains { $0.id == copy.id } && store.binned.contains { $0.id == copy.id }, "delete goes to the bin")
            store.recover(copy.id)
            check(store.kept.contains { $0.id == copy.id }, "and comes back")
            store.delete(copy.id)
        } else { check(false, "duplicate a notebook") }

        // a web-app backup: the notebook comes over with its ink and text, the web page is left out
        let json: [String: Any] = ["app": "EngiNote", "docs": [
            ["id": "chk-web", "name": "A web page", "html": "<p>hi</p>", "strokes": []],
            ["id": "chk-book", "name": "From the web app", "html": "", "pages": [["h": 1273], ["h": 1273]], "paper": ["template": "rule"],
             "strokes": [["tool": "pen", "color": "#111111", "size": 3, "points": [[100, 1400], [300, 1420]]]],
             "items": [["type": "text", "x": 100, "y": 1500, "w": 300, "h": 40, "text": "hello", "size": 28, "color": "#111111"]]],
        ]]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("web.json")
        try? JSONSerialization.data(withJSONObject: json).write(to: file)
        let said = (try? await BackupImport.run(url: file, store: store) { _ in }) ?? "threw"
        check(said.contains("Imported 1 notebook") && said.contains("web pages left out"), "backup: PDF-style notes only", said.replacingOccurrences(of: "\n", with: " "))
        check(store.readItems("chk-book").count == 2 && store.readItems("chk-book").last?.first?.text == "hello" && store.readDrawings("chk-book").last?.isEmpty == false, "backup: ink and text on their page")
        store.delete("chk-book")

        // every kind of pen draws
        for type in Pen.types where type != "laser" {
            let pen = Pen(type: type, color: "#111111")
            let image = StrokePreview.render(pen)
            check(image.size.width > 100, "preview: \(type)")
        }
        lines.append("DONE")
        try? lines.joined(separator: "\n").write(to: report, atomically: true, encoding: .utf8)
        model.go(to: 0)
        model.tool = .pen(black.id)
    }
}

extension EditorModel {
    /// Handwriting-like strokes with each kind of pen, a rough circle and a rough line put through the shape
    /// recogniser, a text box; then the lasso takes the first strokes.
    func demoInk() {
        guard let o = firstOverlay else { return Notice.shared.say("Self test: no page overlay") }
        let k = o.k
        var strokes: [PKStroke] = []
        func wave(_ y: CGFloat, _ pen: Pen) {
            let pts = (0...60).map { i in CGPoint(x: (80 + CGFloat(i) * 9) * k, y: (y + 14 * sin(CGFloat(i) / 3)) * k) }
            let tool = pen.tool(k: k)
            let line = EditorModel.stroke(pts, ink: tool.ink, width: tool.width)
            if pen.type == "glow" { strokes.append(Pen.halo(of: line, color: pen.uiColor)) }
            strokes.append(line)
        }
        let kinds = ["pen", "flow", "brush", "pencil", "crayon", "highlighter", "glow"]
        for (i, kind) in kinds.enumerated() { wave(120 + CGFloat(i) * 60, Pen(type: kind, color: kind == "highlighter" || kind == "glow" ? "#ffea00" : "#111111")) }
        let rough = (0...40).map { i -> CGPoint in
            let a = CGFloat(i) / 40 * 2 * .pi
            return CGPoint(x: (300 + (110 + 2 * sin(a * 7)) * cos(a)) * k, y: (640 + (80 + 1.5 * cos(a * 5)) * sin(a)) * k)
        }
        let ink = PKInk(.pen, color: .systemBlue)
        if let clean = Shapes.recognise(rough, min: 24 * Double(k)) { strokes.append(EditorModel.stroke(clean, ink: ink, width: 4 * k)) } else {
            Notice.shared.say("Self test: the circle was NOT recognised")
            strokes.append(EditorModel.stroke(rough, ink: ink, width: 4 * k))
        }
        change(o, drawing: PKDrawing(strokes: strokes), items: [Item(kind: "text", x: 480, y: 700, w: 300, h: 40, text: "Text box: y(t) = x(t) * h(t)", size: 28, color: "#1c7ed6")])
        tool = .lasso
        o.select(in: UIBezierPath(rect: CGRect(x: 60 * k, y: 90 * k, width: 700 * k, height: 50 * k)))
    }
}
