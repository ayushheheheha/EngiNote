import JavaScriptCore
import PDFKit
import PencilKit
import SwiftUI

enum Tool: Equatable {
    case pen(String)   // a pen of the tray, by its id
    case eraser, hand, text, lasso
}

/// The PDF view with the notebook's own undo history, which the whole view (and the keyboard) then uses.
final class NotePDFView: PDFView {
    let history = UndoManager()
    override var undoManager: UndoManager? { history }
}

/// One open notebook. The pages are a PDFDocument shown by PDFView; each page gets a PageOverlay
/// (text and pictures, a PencilKit canvas, the tools' marks) laid over it. The tray chooses the tool.
@MainActor
final class EditorModel: NSObject, ObservableObject, Identifiable, PDFPageOverlayViewProvider, PKCanvasViewDelegate,
                         UIPencilInteractionDelegate, UIGestureRecognizerDelegate {
    @Published private(set) var info: NotebookInfo
    let store: Store
    let document: PDFDocument
    let id: String
    var folder: URL { store.dir(info.id) }

    @Published var tool: Tool { didSet { if tool != oldValue { toolChanged(from: oldValue) } } }
    private var previous: Tool
    @Published var pageCount = 0
    @Published var pageIndex = 0
    @Published var zoom: CGFloat = 1
    @Published var isFit = true
    @Published var hasSelection = false
    @Published var hasCover: Bool
    @Published var canUndo = false
    @Published var canRedo = false
    @Published var ruler = false { didSet { placeRuler() } }
    /// Where the quick palette is open (a point of the window), if it is.
    @Published var palette: CGPoint?
    @Published private(set) var found: [PDFSelection] = []
    @Published private(set) var foundAt = 0
    private(set) var selected: PageOverlay?

    private var saved: [PDFPage: Data] = [:]            // each page's drawing as last saved
    private var items: [PDFPage: [Item]] = [:]
    private(set) var overlays: [PDFPage: PageOverlay] = [:]
    private var known: [PDFPage: PKDrawing] = [:]       // each shown page's drawing as undo last knew it
    private var touched: Set<PDFPage> = []              // written on since it was opened: kept, since undo points at it
    private var dirty: Set<PDFPage> = []
    private var structureDirty = false, itemsDirty = false
    private var saveTask: Task<Void, Never>?
    private var revision: [PDFPage: Int] = [:]

    init(info: NotebookInfo, store: Store) {
        self.info = info
        self.id = info.id
        self.store = store
        self.document = PDFDocument(url: store.pdfURL(info.id)) ?? PaperPDF.document(paper: info.paper, pages: 1)
        let prefs = Prefs.shared
        let pen = UserDefaults.standard.string(forKey: "pen").flatMap { prefs.pen($0) } ?? prefs.pens[0]
        tool = .pen(pen.id)
        previous = .pen(pen.id)
        hasCover = UserDefaults.standard.bool(forKey: "cover-" + info.id)
        let data = store.readDrawings(info.id), its = store.readItems(info.id)
        for i in 0..<document.pageCount {
            guard let p = document.page(at: i) else { continue }
            if i < data.count, !data[i].isEmpty { saved[p] = data[i] }
            if i < its.count, !its[i].isEmpty { items[p] = its[i] }
        }
        super.init()
        pageCount = document.pageCount
    }

    // MARK: the view

    private let watch = PenWatch(target: nil, action: nil)
    private let shadow = PenShadow()
    private var feedback: UICanvasFeedbackGenerator?

    private(set) lazy var view: NotePDFView = {
        let v = NotePDFView()
        v.displayMode = .singlePageContinuous
        v.displayDirection = .vertical
        v.autoScales = true
        v.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.04, green: 0.05, blue: 0.09, alpha: 1) : .systemGray5 }
        v.pageOverlayViewProvider = self
        v.isInMarkupMode = true
        v.document = document
        watch.down = { [weak self] t in self?.penDown(t) }
        watch.move = { [weak self] t in self?.penMoved(t) }
        watch.up = { [weak self] in self?.penUp() }
        v.addGestureRecognizer(watch)
        v.addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:))))
        let pencil = UIPencilInteraction()
        pencil.delegate = self
        v.addInteraction(pencil)
        // two fingers tapped: undo; three: redo
        for fingers in [2, 3] {
            let tap = UITapGestureRecognizer(target: self, action: fingers == 2 ? #selector(twoFingers) : #selector(threeFingers))
            tap.numberOfTouchesRequired = fingers
            tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            tap.cancelsTouchesInView = false
            tap.delegate = self
            v.addGestureRecognizer(tap)
        }
        v.addSubview(shadow)
        feedback = UICanvasFeedbackGenerator(view: v)
        allowPen()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(scaleChanged), name: .PDFViewScaleChanged, object: v)
        center.addObserver(self, selector: #selector(pageTurned), name: .PDFViewPageChanged, object: v)
        for name in [Notification.Name.NSUndoManagerDidCloseUndoGroup, .NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            center.addObserver(self, selector: #selector(historyChanged), name: name, object: v.history)
        }
        // back where the note was left: the page and the zoom
        if let place = UserDefaults.standard.array(forKey: "place-" + info.id) as? [Double], place.count == 2 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak v] in
                guard let self, let v else { return }
                let fit = v.scaleFactorForSizeToFit
                if fit > 0, abs(place[1] - 1) > 0.02 { v.scaleFactor = fit * place[1] }
                if let p = self.document.page(at: Int(place[0])) { v.go(to: p) }
                self.pageIndex = self.currentIndex
            }
        }
        return v
    }()

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    @objc private func twoFingers() { undo() }
    @objc private func threeFingers() { redo() }

    private var scrollView: UIScrollView? {
        func find(_ v: UIView) -> UIScrollView? {
            for s in v.subviews {
                if let sv = s as? UIScrollView, !(s is PKCanvasView) { return sv }
                if let f = find(s) { return f }
            }
            return nil
        }
        return find(view)
    }

    // MARK: PDFPageOverlayViewProvider

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
        if let o = overlays[page] { return o }
        let o = PageOverlay(page: page, model: self)
        if let d = saved[page], let drawing = try? PKDrawing(data: d) { o.canvas.drawing = drawing }
        known[page] = o.canvas.drawing
        o.canvas.delegate = self
        o.items = items[page] ?? []
        overlays[page] = o
        o.configure()
        return o
    }

    /// A page that scrolls away and was only read is let go of, so that a long PDF does not fill the memory.
    func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: UIView, for page: PDFPage) {
        guard let o = overlays[page], o === overlayView, !touched.contains(page), !o.busy else { return }
        overlays[page] = nil
        known[page] = nil
    }

    var firstOverlay: PageOverlay? { document.page(at: 0).flatMap { overlays[$0] } }

    private func overlay(of canvas: PKCanvasView) -> PageOverlay? { canvas.superview as? PageOverlay }
    private var frontOverlay: PageOverlay? { view.currentPage.flatMap { overlays[$0] } }

    // MARK: tools

    /// The colour new text takes: the pen last used.
    var inkColor: String {
        if case .pen(let id) = tool, let p = Prefs.shared.pen(id) { return p.color }
        if case .pen(let id) = previous, let p = Prefs.shared.pen(id) { return p.color }
        return "#111111"
    }

    var currentPen: Pen? {
        if case .pen(let id) = tool { return Prefs.shared.pen(id) }
        return nil
    }

    private func toolChanged(from old: Tool) {
        previous = old
        if case .pen(let id) = tool { UserDefaults.standard.set(id, forKey: "pen") }
        refreshTools()
    }

    /// The tool, a pen's settings, the eraser's size or "draw with a finger" changed.
    func refreshTools() {
        if case .pen(let id) = tool, Prefs.shared.pen(id) == nil { tool = .pen(Prefs.shared.pens[0].id); return }
        allowPen()
        overlays.values.forEach { $0.configure() }
        objectWillChange.send()
    }

    /// Which touches count as the pen's: the Pencil's, and a finger's when fingers draw.
    private func allowPen() {
        let fingers = UserDefaults.standard.bool(forKey: "fingerDraws")
        watch.allowedTouchTypes = (fingers ? [UITouch.TouchType.pencil, .direct] : [.pencil]).map { NSNumber(value: $0.rawValue) }
    }

    func back() { tool = previous }

    private func placeRuler() {
        let front = frontOverlay
        for o in overlays.values { o.canvas.isRulerActive = ruler && o === front }
    }

    func selectionChanged(_ o: PageOverlay) {
        if o.hasSelection {
            if let s = selected, s !== o { s.clearSelection() }
            selected = o
        } else if selected === o { selected = nil }
        hasSelection = selected != nil
    }

    func recolourSelection(_ hex: String) { selected?.recolour(hex) }
    func deleteSelection() { selected?.deleteSelection() }
    func copySelection() { selected?.copySelection(); objectWillChange.send() }
    func duplicateSelection() { selected?.duplicateSelection() }

    /// What was copied, onto the middle of what is on the screen.
    func paste() {
        guard let clip = Clipping.held, let o = frontOverlay else { return }
        tool = .lasso
        var middle = o.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), from: view)
        middle = CGPoint(x: min(max(middle.x, 40), max(40, o.bounds.width - 40)), y: min(max(middle.y, 40), max(40, o.bounds.height - 40)))
        o.place(clip, middle: middle)
    }

    /// All the ink of the page in front, gone (one undo step).
    func clearPage() {
        guard let o = frontOverlay, !o.canvas.drawing.strokes.isEmpty else { return }
        o.clearSelection()
        change(o, drawing: PKDrawing(), items: o.items)
    }

    // MARK: Apple Pencil: double-tap and squeeze do what Settings says

    private func pencil(_ key: String, at point: CGPoint?) {
        switch UserDefaults.standard.string(forKey: key) {
        case "palette":
            if palette != nil { palette = nil; return }
            let at = point ?? CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            palette = view.convert(at, to: nil)
        case "eraser": tool = tool == .eraser ? previous : .eraser
        case "undo": undo()
        case "redo": redo()
        case "previous": back()
        case "lasso": tool = tool == .lasso ? previous : .lasso
        case "hand": tool = tool == .hand ? previous : .hand
        default: break
        }
    }

    private var hover: CGPoint?   // where the Pencil last hovered, in the view

    nonisolated func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        Task { @MainActor in self.pencil("pencilTap", at: self.hover) }
    }

    nonisolated func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        let ended = squeeze.phase == .ended
        Task { @MainActor in if ended { self.pencil("pencilSqueeze", at: self.hover) } }
    }

    // MARK: the pen, watched: the shadow, the hold that makes a shape, "page follows pen", Studio's pen path

    private var isDown = false
    private var anchor = CGPoint.zero
    private var lastY: CGFloat = 0
    private var lastTrace: TimeInterval = 0
    private var follow: Task<Void, Never>?
    private weak var penOn: PageOverlay?
    private var path: [CGPoint] = []        // the stroke being drawn, in its page's points
    private var shape: [CGPoint]?           // what it is going to become, once held still
    private var holding: Timer?

    private var darkPaper: Bool { info.imported != true && info.paper.color == "#111111" }

    private func cast(_ t: UITouch) {
        guard t.type == .pencil, UserDefaults.standard.bool(forKey: "penShadow") else { return }
        shadow.show(tip: t.location(in: view), azimuth: t.azimuthAngle(in: view), altitude: t.altitudeAngle, roll: t.rollAngle, lift: 0, onDark: darkPaper)
    }

    private func penDown(_ t: UITouch) {
        isDown = true
        follow?.cancel()
        palette = nil
        shape = nil
        let p = t.location(in: view)
        penOn = overlays.values.first { $0.window != nil && $0.bounds.contains(t.location(in: $0)) }
        path = penOn.map { [t.location(in: $0)] } ?? []
        anchor = p
        lastY = p.y
        cast(t)
        waitForHold()
    }

    private func penMoved(_ t: UITouch) {
        let p = t.location(in: view)
        cast(t)
        if hypot(p.x - anchor.x, p.y - anchor.y) > 4 {
            anchor = p
            if shape == nil { waitForHold() }
        }
        lastY = p.y
        if let o = penOn {
            let q = t.location(in: o)
            if let s = shape {
                // a line that has been held can still be aimed: its far end follows the tip
                if let a = s.first, let b = s.last, Shapes.isLine(s), hypot(a.x - b.x, a.y - b.y) > 1 {
                    shape = Shapes.straight(a, Shapes.aim(a, q))
                    showShape(on: o)
                }
            } else { path.append(q) }
        }
        if t.type == .pencil, t.timestamp - lastTrace > 0.05 {
            lastTrace = t.timestamp
            Recording.shared.pen(at: t.location(in: nil), down: true)
        }
    }

    private func waitForHold() {
        holding?.invalidate()
        holding = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.held() } }
    }

    /// The tip has rested: if what was drawn is a line, an ellipse, a rectangle or a triangle, it is shown at once.
    private func held() {
        guard isDown, shape == nil, let o = penOn, let pen = currentPen, pen.type != "laser",
              UserDefaults.standard.bool(forKey: "holdShape"),
              let clean = Shapes.recognise(path, min: 24 * Double(o.k)) else { return }
        shape = clean
        showShape(on: o)
        feedback?.pathCompleted(at: anchor)
    }

    private func showShape(on o: PageOverlay) {
        guard let s = shape, let pen = currentPen else { return }
        o.preview(s, color: pen.uiColor, width: pen.tool(k: o.k).width)
    }

    private func penUp() {
        isDown = false
        holding?.invalidate()
        shadow.hide()
        // the preview goes when the stroke has taken its shape (finalize), or shortly if no stroke came of it
        if let o = penOn, shape != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak o] in o?.preview(nil) } }
        guard UserDefaults.standard.bool(forKey: "followPen"), let pen = currentPen, pen.type != "laser" else { return }
        let y = lastY, h = view.bounds.height
        guard y > 0.75 * h else { return }
        follow = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)   // never between the letters of a word
            guard !Task.isCancelled, let self, !self.isDown, let sv = self.scrollView else { return }
            let most = max(sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.bottom, sv.contentOffset.y)
            sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: min(sv.contentOffset.y + y - 0.4 * h, most)), animated: true)
        }
    }

    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        let p = g.location(in: view)
        let over = g.state == .began || g.state == .changed
        if over { hover = p; Recording.shared.pen(at: g.location(in: nil), down: false) }
        guard !isDown else { return }
        // altitude is 0 for a pointer that is not a Pencil (a trackpad): no shadow then
        guard over, g.altitudeAngle > 0, UserDefaults.standard.bool(forKey: "penShadow") else { return shadow.hide() }
        shadow.show(tip: p, azimuth: g.azimuthAngle(in: view), altitude: g.altitudeAngle, roll: g.rollAngle, lift: g.zOffset, onDark: darkPaper)
    }

    // MARK: PKCanvasViewDelegate: each use of a tool is one step of undo

    private weak var inUse: PKCanvasView?
    private var usedTool = Tool.hand

    func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
        finalize(canvasView)       // whatever the last use left unrecorded
        inUse = canvasView
        usedTool = tool
        selected?.clearSelection()
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        if inUse !== canvasView { finalize(canvasView) }
    }

    func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
        if inUse === canvasView { inUse = nil }
        DispatchQueue.main.async { [weak self, weak canvasView] in
            guard let self, let c = canvasView, self.inUse !== c else { return }
            self.finalize(c)
            if self.usedTool == .eraser, self.tool == .eraser, UserDefaults.standard.bool(forKey: "autoErase") { self.back() }
        }
    }

    /// If a canvas's drawing is not what undo last knew: a stroke held into a shape takes it, a glow pen's stroke
    /// gets its halo, and the whole change is recorded.
    func finalize(_ canvas: PKCanvasView) {
        guard let o = overlay(of: canvas), let before = known[o.page] else { return }
        var now = canvas.drawing
        guard now != before else { return }
        if case .pen(let id) = usedTool, let pen = Prefs.shared.pen(id), now.strokes.count == before.strokes.count + 1, var last = now.strokes.last {
            var changed = false
            var clean = shape
            if clean == nil, pen.type == "highlighter", pen.straight == true {
                let pts = last.path.map { $0.location.applying(last.transform) }
                if let s = Shapes.recognise(pts, min: 24 * Double(o.k)), Shapes.isLine(s) { clean = s }
            }
            if let clean {
                let widths = last.path.map { $0.size.width }.sorted()
                if !widths.isEmpty {
                    last = EditorModel.stroke(clean, ink: last.ink, width: widths[widths.count / 2])
                    changed = true
                }
            }
            var strokes = Array(now.strokes.dropLast())
            if pen.type == "glow" {
                strokes.append(Pen.halo(of: last, color: pen.uiColor))
                changed = true
            }
            if changed {
                strokes.append(last)
                now = PKDrawing(strokes: strokes)
            }
        }
        shape = nil
        o.preview(nil)
        registerRestore(o, drawing: before, items: o.items)
        show(now, on: o)
    }

    static func stroke(_ pts: [CGPoint], ink: PKInk, width: CGFloat) -> PKStroke {
        let cps = pts.enumerated().map {
            PKStrokePoint(location: $1, timeOffset: Double($0) * 0.005, size: CGSize(width: width, height: width), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        return PKStroke(ink: ink, path: PKStrokePath(controlPoints: cps, creationDate: Date()), transform: .identity, mask: nil)
    }

    // MARK: changes and their undo

    /// This is now the page's ink (no undo step of its own).
    func show(_ drawing: PKDrawing, on o: PageOverlay) {
        known[o.page] = drawing
        if o.canvas.drawing != drawing { o.canvas.drawing = drawing }
        mark(o.page)
    }

    private func mark(_ page: PDFPage) {
        touched.insert(page)
        dirty.insert(page)
        revision[page, default: 0] += 1
        scheduleSave()
    }

    @objc private func historyChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.canUndo = self.view.history.canUndo
            self.canRedo = self.view.history.canRedo
        }
    }

    func undo() { finishText(); if view.history.canUndo { view.history.undo() } }
    func redo() { if view.history.canRedo { view.history.redo() } }
    private func finishText() { overlays.values.forEach { $0.endText() } }

    /// Undo puts this drawing and these items back (and redo what was there before that).
    func registerRestore(_ o: PageOverlay, drawing: PKDrawing, items its: [Item]) {
        view.history.registerUndo(withTarget: o) { [weak self] o in
            MainActor.assumeIsolated {
                guard let self else { return }
                let d = o.canvas.drawing, i = o.items
                o.clearSelection()
                self.registerRestore(o, drawing: d, items: i)
                self.show(drawing, on: o)
                self.set(o, its)
            }
        }
    }

    /// A new drawing and/or new items for a page, undoable.
    func change(_ o: PageOverlay, drawing: PKDrawing?, items its: [Item]) {
        registerRestore(o, drawing: o.canvas.drawing, items: o.items)
        if let drawing { show(drawing, on: o) }
        set(o, its)
    }

    /// The lasso has moved things (they are already where they are to be): recorded as one step.
    func moved(_ o: PageOverlay, from drawing: PKDrawing, items its: [Item]) {
        registerRestore(o, drawing: drawing, items: its)
        set(o, o.items)
    }

    private func set(_ o: PageOverlay, _ its: [Item]) {
        o.items = its
        items[o.page] = its.isEmpty ? nil : its
        itemsDirty = true
        mark(o.page)
    }

    /// A picture from Photos or the clipboard, put in the middle of what is on the screen.
    func addPicture(_ image: UIImage) {
        guard let o = frontOverlay else { return }
        let name = "img-\(UUID().uuidString.prefix(8)).jpg"
        let longest = max(image.size.width, image.size.height)
        let scale = min(1, 2000 / max(longest, 1))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let data = UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 0.85) { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        guard (try? data.write(to: folder.appendingPathComponent(name))) != nil else { return }
        let w = min(420, Double(size.width)), h = w * Double(size.height / max(size.width, 1))
        let mid = o.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), from: view)
        let x = min(max(Double(mid.x / o.k) - w / 2, 0), Paper.width - w), y = max(Double(mid.y / o.k) - h / 2, 0)
        change(o, drawing: nil, items: o.items + [Item(kind: "image", x: x, y: y, w: w, h: h, file: name)])
        tool = .lasso
    }

    // MARK: zoom

    @objc private func scaleChanged() { DispatchQueue.main.async { [weak self] in self?.scaled() } }

    private func scaled() {
        let fit = view.scaleFactorForSizeToFit
        zoom = fit > 0 ? view.scaleFactor / fit : 1
        isFit = abs(zoom - 1) < 0.005
        shadow.hide()
        magnet?.cancel()
        // Freenotes' band round fit-width: a pinch that ends inside it settles on fit-width.
        // ponytail: it settles after the pinch, where the web app's fitband.js skips the band while pinching.
        guard !isFit, zoom > 135.0 / 144, zoom < 155.0 / 144 else { return }
        magnet = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 160_000_000)
            guard !Task.isCancelled, let self, self.scrollView?.isZooming != true else { return }
            self.fitWidth()
        }
    }
    private var magnet: Task<Void, Never>?

    @objc private func pageTurned() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pageIndex = self.currentIndex
            if self.ruler { self.placeRuler() }
        }
    }

    func fitWidth() {
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0, options: [.allowUserInteraction]) {
            self.view.scaleFactor = self.view.scaleFactorForSizeToFit
        }
    }
    func zoom(by f: CGFloat) {
        let fit = view.scaleFactorForSizeToFit
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0, options: [.allowUserInteraction]) {
            self.view.scaleFactor = min(max(self.view.scaleFactor * f, fit * 0.4), fit * 8)
        }
    }

    // MARK: finding words, and the PDF's own contents

    func search(_ text: String) {
        let words = text.trimmingCharacters(in: .whitespaces)
        found = words.count < 2 ? [] : document.findString(words, withOptions: [.caseInsensitive])
        found.forEach { $0.color = UIColor.systemYellow.withAlphaComponent(0.45) }
        view.highlightedSelections = found.isEmpty ? nil : found
        foundAt = 0
        showFound()
    }

    func step(_ by: Int) {
        guard !found.isEmpty else { return }
        foundAt = (foundAt + by + found.count) % found.count
        showFound()
    }

    private func showFound() {
        guard found.indices.contains(foundAt) else { return view.clearSelection() }
        view.setCurrentSelection(found[foundAt], animate: true)
        // with room round it: not against the top edge, nor under the keyboard
        if let page = found[foundAt].pages.first { view.go(to: found[foundAt].bounds(for: page).insetBy(dx: 0, dy: -150), on: page) }
    }

    func endSearch() {
        found = []
        view.highlightedSelections = nil
        view.clearSelection()
    }

    struct Heading: Identifiable {
        let id: Int
        let title: String
        let depth: Int
        let page: Int
    }

    /// The PDF's table of contents, flattened.
    private(set) lazy var contents: [Heading] = {
        var list: [Heading] = []
        func walk(_ node: PDFOutline, _ depth: Int) {
            for i in 0..<node.numberOfChildren {
                guard let child = node.child(at: i), list.count < 2000 else { continue }
                if let page = child.destination?.page {
                    list.append(Heading(id: list.count, title: child.label ?? "Untitled", depth: depth, page: document.index(for: page)))
                }
                walk(child, depth + 1)
            }
        }
        if let root = document.outlineRoot { walk(root, 0) }
        return list
    }()

    // MARK: saving

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            if !Task.isCancelled { self?.autosave() }
        }
    }

    private func autosave() {
        if isDown { scheduleSave() } else { write() }   // never under a stroke being drawn
    }

    private var eachPage: [PDFPage] { (0..<document.pageCount).compactMap { document.page(at: $0) } }

    /// Everything, now: what is being typed too.
    func saveNow() {
        finishText()
        overlays.values.forEach { finalize($0.canvas) }
        write()
    }

    private func write() {
        saveTask?.cancel()
        UserDefaults.standard.set([Double(currentIndex), Double(zoom)], forKey: "place-" + info.id)
        guard structureDirty || itemsDirty || !dirty.isEmpty else { return }
        if structureDirty { store.writePDF(document, id: info.id) }
        for p in dirty {
            if let o = overlays[p] { saved[p] = o.canvas.drawing.strokes.isEmpty ? nil : o.canvas.drawing.dataRepresentation() }
        }
        if structureDirty || !dirty.isEmpty { store.writeDrawings(info.id, eachPage.map { saved[$0] ?? Data() }) }
        if structureDirty || itemsDirty { store.writeItems(info.id, eachPage.map { items[$0] ?? [] }) }
        structureDirty = false
        itemsDirty = false
        dirty.removeAll()
        store.touch(info.id)
    }

    func rename(_ name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, n != info.name else { return }
        store.rename(info.id, to: n)
        info.name = n
    }

    // MARK: pages

    var currentIndex: Int {
        guard let p = view.currentPage else { return 0 }
        return max(0, document.index(for: p))
    }

    /// Add space: a blank page of the notebook's paper after this one.
    func addPage(after at: Int? = nil) {
        let at = at ?? currentIndex
        let size = document.page(at: at)?.shownSize ?? CGSize(width: Paper.width, height: info.paper.pageHeight)
        let page = PaperPDF.blankPage(paper: info.paper, size: size)
        document.insert(page, at: min(at + 1, document.pageCount))
        pagesChanged(go: page)
    }

    /// Is there anything of the user's on this page?
    func written(_ at: Int) -> Bool {
        guard let p = document.page(at: at) else { return false }
        return !(drawing(for: p)?.strokes.isEmpty ?? true) || !(overlays[p]?.items ?? items[p] ?? []).isEmpty
    }

    func deletePage(_ at: Int) {
        guard document.pageCount > 1, let p = document.page(at: at) else { return }
        document.removePage(at: at)
        forget(p)
        pagesChanged(go: document.page(at: min(at, document.pageCount - 1)))
    }

    private func forget(_ p: PDFPage) {
        overlays[p] = nil
        saved[p] = nil
        items[p] = nil
        known[p] = nil
        dirty.remove(p)
        touched.remove(p)
    }

    func duplicatePage(_ at: Int) {
        guard let p = document.page(at: at), let copy = p.copy() as? PDFPage else { return }
        saved[copy] = drawing(for: p)?.dataRepresentation()
        items[copy] = (overlays[p]?.items ?? items[p])?.map { var n = $0; n.id = UUID().uuidString; return n }
        document.insert(copy, at: at + 1)
        pagesChanged(go: copy)
    }

    func movePage(from: Int, to: Int) {
        guard from != to, let p = document.page(at: from) else { return }
        document.removePage(at: from)
        document.insert(p, at: min(max(to, 0), document.pageCount))
        pagesChanged(go: p)
    }

    /// This page's own paper: another template or colour. What is written on it stays. (Notebooks only: on an
    /// imported PDF it would throw the page itself away.)
    func restyle(_ at: Int, template: String? = nil, color: String? = nil) {
        guard info.imported != true, let old = document.page(at: at) else { return }
        var paper = info.paper
        if let color, color != paper.color { paper.line = color == "#111111" ? "#44444c" : paper.line }
        let page = PaperPDF.blankPage(paper: paper, size: old.shownSize, template: template, color: color)
        saved[page] = drawing(for: old)?.dataRepresentation()
        items[page] = overlays[old]?.items ?? items[old]
        document.removePage(at: at)
        forget(old)
        document.insert(page, at: at)
        pagesChanged(go: page)
    }

    /// Moving, copying or deleting pages clears undo.
    private func pagesChanged(go page: PDFPage?) {
        view.history.removeAllActions()
        historyChanged()
        structureDirty = true
        itemsDirty = true
        pageCount = document.pageCount
        view.layoutDocumentView()
        if let page { view.go(to: page) }
        pageIndex = currentIndex
        saveNow()
    }

    func go(to index: Int) {
        if let p = document.page(at: index) { view.go(to: p) }
    }

    private func drawing(for p: PDFPage) -> PKDrawing? {
        if let o = overlays[p] { return o.canvas.drawing }
        if let d = saved[p] { return try? PKDrawing(data: d) }
        return nil
    }

    // MARK: a page as a picture

    /// A page as it looks: the PDF, text and pictures, ink. Into a context whose y grows downwards.
    private func paint(_ p: PDFPage, in rect: CGRect, _ c: CGContext, inkScale: CGFloat) {
        let size = p.shownSize
        c.saveGState()
        c.translateBy(x: rect.minX, y: rect.maxY)
        c.scaleBy(x: rect.width / max(size.width, 1), y: -rect.height / max(size.height, 1))
        p.draw(with: .cropBox, to: c)
        c.restoreGState()
        // text, pictures and ink are on the page's own layer, which is turned as the page is
        let base = p.inkSize
        c.saveGState()
        defer { c.restoreGState() }
        c.translateBy(x: rect.minX, y: rect.minY)
        c.scaleBy(x: rect.width / max(size.width, 1), y: rect.height / max(size.height, 1))
        c.concatenate(p.inkTransform)
        for it in overlays[p]?.items ?? items[p] ?? [] { it.draw(k: base.width / CGFloat(Paper.width), folder: folder) }
        if let d = drawing(for: p), !d.strokes.isEmpty {
            // only the part that has ink is made into a picture
            let area = d.bounds.insetBy(dx: -4, dy: -4).intersection(CGRect(origin: .zero, size: base))
            guard !area.isNull, area.width >= 1, area.height >= 1 else { return }
            EditorModel.image(of: d, from: area, scale: inkScale).draw(in: area)
        }
    }

    /// Ink as it is on paper, whatever the app's theme.
    static func image(of drawing: PKDrawing, from area: CGRect, scale: CGFloat) -> UIImage {
        var image = UIImage()
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent { image = drawing.image(from: area, scale: scale) }
        return image
    }

    private let thumbs = NSCache<NSString, UIImage>()

    /// Changes when the page's picture would.
    func thumbnailKey(_ index: Int) -> String {
        guard let p = document.page(at: index) else { return "-" }
        return "\(ObjectIdentifier(p).hashValue)-\(revision[p] ?? 0)"
    }

    func thumbnail(_ index: Int, width: CGFloat) -> UIImage? {
        guard let p = document.page(at: index) else { return nil }
        let key = "\(thumbnailKey(index))-\(Int(width))" as NSString
        if let hit = thumbs.object(forKey: key) { return hit }
        let box = p.shownSize
        let size = CGSize(width: width, height: width * box.height / max(box.width, 1))
        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            paint(p, in: CGRect(origin: .zero, size: size), ctx.cgContext, inkScale: 2 * size.width / max(box.width, 1))
        }
        thumbs.setObject(image, forKey: key)
        return image
    }

    // MARK: export

    /// The notebook as one flat PDF: the pages with the text, pictures and ink drawn on them. A page at a time,
    /// so that the screen stays alive through a long one.
    func exportPDF(progress: (Int, Int) -> Void = { _, _ in }) async -> URL? {
        saveNow()
        let pages = eachPage
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(Recorder.fileSafe(info.name)).pdf")
        guard !pages.isEmpty, let c = CGContext(url as CFURL, mediaBox: nil, nil) else { return nil }
        for (i, p) in pages.enumerated() {
            progress(i + 1, pages.count)
            var rect = CGRect(origin: .zero, size: p.shownSize)
            let box = Data(bytes: &rect, count: MemoryLayout<CGRect>.size)
            autoreleasepool {
                c.beginPDFPage([kCGPDFContextMediaBox as String: box] as CFDictionary)
                c.saveGState()
                c.translateBy(x: 0, y: rect.height)
                c.scaleBy(x: 1, y: -1)
                UIGraphicsPushContext(c)
                paint(p, in: rect, c, inkScale: 2.5)
                UIGraphicsPopContext()
                c.restoreGState()
                c.endPDFPage()
            }
            if i % 4 == 3 { await Task.yield() }
        }
        c.closePDF()
        return url
    }

    // MARK: the promo cover: EngiKode's title page in front of the note (cover.js, drawn once into a PDF page)

    private var coverSource: PDFDocument?

    func toggleCover() async {
        if hasCover {
            if document.pageCount > 1, let p = document.page(at: 0) {
                document.removePage(at: 0)
                forget(p)
            }
            hasCover = false
        } else {
            guard let fonts = Bundle.main.url(forResource: "cover-fonts", withExtension: "js").flatMap({ try? String(contentsOf: $0, encoding: .utf8) }),
                  let cover = Bundle.main.url(forResource: "cover", withExtension: "js").flatMap({ try? String(contentsOf: $0, encoding: .utf8) }),
                  let js = JSContext() else { return Notice.shared.say("The cover could not be made.") }
            js.evaluateScript(EditorModel.plainScript(fonts))
            js.evaluateScript(EditorModel.plainScript(cover))
            guard let html = js.evaluateScript("doc(false)")?.toString(), html.hasPrefix("<!doctype"),
                  let made = await CoverRenderer.document(html: html, height: 506),
                  let page = made.page(at: 0) else { return Notice.shared.say("The cover could not be made.") }
            coverSource = made   // the page needs its PDF alive
            document.insert(page, at: 0)
            hasCover = true
        }
        UserDefaults.standard.set(hasCover, forKey: "cover-" + info.id)
        pagesChanged(go: document.page(at: 0))
    }

    // MARK: for the simulator check (SelfTest.swift): what otherwise only a Pencil could do

    /// A stroke lands as if the tool in hand had just drawn it; `held`: the shape it was held into.
    func test(stroke: PKStroke, on o: PageOverlay, held: [CGPoint]? = nil) {
        inUse = nil
        usedTool = tool
        shape = held
        o.canvas.drawing = PKDrawing(strokes: o.canvas.drawing.strokes + [stroke])
        finalize(o.canvas)
    }

    func demoShadow() {
        let at = CGPoint(x: view.bounds.midX - 60, y: view.bounds.midY - 60)
        shadow.show(tip: at, azimuth: 0.75, altitude: 0.55, roll: 0.5, lift: 0, onDark: darkPaper)
    }

    /// A web module as a plain script: its imports dropped and its exports made ordinary declarations.
    static func plainScript(_ module: String) -> String {
        module.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            if line.hasPrefix("import ") { return "" }
            if line.hasPrefix("export ") { return String(line.dropFirst(7)) }
            return String(line)
        }.joined(separator: "\n")
    }
}
