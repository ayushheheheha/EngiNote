import PDFKit
import UIKit

extension UIColor {
    /// "#rrggbb" (anything else is black).
    convenience init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        var v: UInt64 = 0
        if s.count == 6, Scanner(string: s).scanHexInt64(&v) {
            self.init(red: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        } else {
            self.init(white: 0, alpha: 1)
        }
    }
}

/// Paper as PDF pages: every notebook is a PDF underneath, so PDFKit gives scrolling, zoom and thumbnails.
enum PaperPDF {
    static func document(paper: Paper, pages: Int) -> PDFDocument {
        let size = CGSize(width: Paper.width, height: paper.pageHeight)
        let rect = CGRect(origin: .zero, size: size)
        let data = UIGraphicsPDFRenderer(bounds: rect).pdfData { ctx in
            for _ in 0..<pages {
                ctx.beginPage()
                draw(paper, template: paper.template, color: paper.color, in: rect, ctx.cgContext)
            }
        }
        return PDFDocument(data: data) ?? PDFDocument()
    }

    /// One new page of this paper, in the size given.
    static func blankPage(paper: Paper, size: CGSize, template: String? = nil, color: String? = nil) -> PDFPage {
        let rect = CGRect(origin: .zero, size: size)
        let data = UIGraphicsPDFRenderer(bounds: rect).pdfData { ctx in
            ctx.beginPage()
            draw(paper, template: template ?? paper.template, color: color ?? paper.color, in: rect, ctx.cgContext)
        }
        guard let doc = PDFDocument(data: data), let page = doc.page(at: 0) else { return PDFPage() }
        keep.append(doc)
        return page
    }

    /// A page drawn from a PDF is empty once that PDF is gone (seen in the simulator: an added page came out
    /// blank, and was saved blank). So the one-page PDFs made here are kept while the app runs; they are tiny.
    private static var keep: [PDFDocument] = []

    static func draw(_ p: Paper, template: String, color: String, in rect: CGRect, _ c: CGContext) {
        UIColor(hex: color).setFill()
        c.fill(rect)
        let w = rect.width, h = rect.height
        let k = w / CGFloat(Paper.width)
        let s = CGFloat(8 * (p.spacing + 1)) * k
        let line = UIColor(hex: p.line).cgColor
        c.setStrokeColor(line)
        c.setFillColor(line)
        c.setLineWidth(max(0.5, k))
        func hline(_ y: CGFloat) { c.move(to: CGPoint(x: 0, y: y)); c.addLine(to: CGPoint(x: w, y: y)); c.strokePath() }
        func vline(_ x: CGFloat) { c.move(to: CGPoint(x: x, y: 0)); c.addLine(to: CGPoint(x: x, y: h)); c.strokePath() }
        func rules() { var y = s; while y < h { hline(y); y += s } }
        switch template {
        case "rule":
            rules()
        case "grid":
            rules()
            var i: CGFloat = 0
            while w / 2 + i * s < w {
                vline(w / 2 + i * s)
                if i > 0 { vline(w / 2 - i * s) }
                i += 1
            }
        case "dot":
            var y = s / 2
            while y < h {
                var i: CGFloat = 0
                while w / 2 + i * s < w {
                    let xs: [CGFloat] = i == 0 ? [w / 2] : [w / 2 + i * s, w / 2 - i * s]
                    for x in xs {
                        c.fillEllipse(in: CGRect(x: x - 1.5 * k, y: y - 1.5 * k, width: 3 * k, height: 3 * k))
                    }
                    i += 1
                }
                y += s
            }
        case "cornell":
            rules()
            vline(w * 0.28)
            hline(h * 0.86)
        case "planner":
            for q in 1..<4 { hline(h * CGFloat(q) / 4) }
            vline(w / 2)
        default:
            break
        }
    }
}

extension PDFPage {
    /// The size the page is shown at: its crop box, turned as the page is turned.
    var shownSize: CGSize {
        let b = bounds(for: .cropBox).size
        return rotation % 180 == 0 ? b : CGSize(width: b.height, height: b.width)
    }

    /// The size of the layer the ink and items are on (PageOverlay): the PDF view lays it out as the page is
    /// *before* it is turned, and turns it with the page.
    var inkSize: CGSize { bounds(for: .cropBox).size }

    /// From that layer to the page as shown (both with y downwards).
    var inkTransform: CGAffineTransform {
        let s = inkSize
        switch ((rotation % 360) + 360) % 360 {
        case 90: return CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: s.height, ty: 0)
        case 180: return CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: s.width, ty: s.height)
        case 270: return CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: s.width)
        default: return .identity
        }
    }
}
