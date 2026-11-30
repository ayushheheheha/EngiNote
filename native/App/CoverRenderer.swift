import PDFKit
import UIKit
import WebKit

/// Draws the promo cover (the one thing in the app that is made as a web page: cover.js) into a PDF page.
/// WebKit is used only as the page renderer here, off screen; the text stays sharp (vector).
@MainActor
final class CoverRenderer: NSObject, WKNavigationDelegate {
    private var loaded: CheckedContinuation<Void, Never>?
    private let web: WKWebView
    private let height: CGFloat

    private init(height: CGFloat) {
        self.height = height
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: Paper.width, height: height), configuration: WKWebViewConfiguration())
        super.init()
        web.navigationDelegate = self
    }

    static func document(html: String, height: CGFloat) async -> PDFDocument? {
        await CoverRenderer(height: height).render(html)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish() }
    private func finish() { loaded?.resume(); loaded = nil }

    private func render(_ html: String) async -> PDFDocument? {
        // a web view that is in a window lays itself out properly; this one is invisible
        if let win = UIApplication.window {
            web.alpha = 0.01
            win.insertSubview(web, at: 0)
        }
        defer { web.removeFromSuperview() }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            loaded = c
            web.loadHTMLString(html, baseURL: nil)
        }
        try? await Task.sleep(nanoseconds: 700_000_000)   // pictures and fonts
        let cfg = WKPDFConfiguration()
        cfg.rect = CGRect(x: 0, y: 0, width: Paper.width, height: height)
        guard let data = try? await web.pdf(configuration: cfg) else { return nil }
        return PDFDocument(data: data)
    }
}
