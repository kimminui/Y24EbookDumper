import PDFKit
import SwiftUI
import WebKit

/// Serves one book's pieces to the web view. Nothing else is reachable from there.
final class BookScheme: NSObject, WKURLSchemeHandler {
    static let name = "seoga-book"
    var source: BookSource?
    var types: [String: String] = [:]
    private var running: Set<ObjectIdentifier> = []

    static func url(_ path: String) -> URL? {
        var c = URLComponents(); c.scheme = name; c.host = "book"; c.path = "/" + path
        return c.url
    }

    func webView(_ v: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let source else { task.didFailWithError(URLError(.badURL)); return }
        let path = String(url.path(percentEncoded: false).dropFirst()), type = types[path] ?? mediaType(path)
        let id = ObjectIdentifier(task)
        running.insert(id)
        nonisolated(unsafe) let task = task
        Task { @MainActor in
            let data = await Task.detached { try? source.data(path) }.value
            guard running.remove(id) != nil else { return }      // cancelled meanwhile
            guard let data else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
            // The page may use its own styles, pictures and fonts, but run nothing and reach no network.
            let rules = "default-src 'none'; img-src \(Self.name): data:; style-src \(Self.name): 'unsafe-inline'; font-src \(Self.name): data:"
            guard let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": type.hasPrefix("text/") || type.hasSuffix("xhtml+xml") ? type + "; charset=utf-8" : type,
                "Content-Length": "\(data.count)", "Content-Security-Policy": rules]) else { return }
            task.didReceive(r); task.didReceive(data); task.didFinish()
        }
    }
    func webView(_ v: WKWebView, stop task: any WKURLSchemeTask) { running.remove(ObjectIdentifier(task)) }
}

/// A web view that only displays: clicks belong to the page-turning area above it.
final class PageWebView: WKWebView {
    var resized: () -> Void = {}
    override func hitTest(_ p: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }
    override func setFrameSize(_ s: NSSize) { let old = frame.size; super.setFrameSize(s); if old != s { resized() } }
}

/// One chapter in the book's own type and layout, cut into pages.
struct ChapterView: NSViewRepresentable {
    let book: Book, item: BookItem, page: Int, columns: Int, zoom: CGFloat, inset: CGSize
    let measured: (Int) -> Void

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let scheme = BookScheme()
        var now: ChapterView?
        var key = "", laidOut = "", ready = false
        weak var web: PageWebView?
        private var pending: Task<Void, Never>?

        func webView(_ v: WKWebView, decidePolicyFor a: WKNavigationAction) async -> WKNavigationActionPolicy {
            a.request.url?.scheme == BookScheme.name ? .allow : .cancel
        }
        func webView(_ v: WKWebView, didFinish n: WKNavigation!) { ready = true; laidOut = ""; layout() }

        func layout(after delay: Duration = .zero) {
            pending?.cancel()
            pending = Task {
                if delay != .zero { try? await Task.sleep(for: delay) }
                guard !Task.isCancelled, ready, let web, let now, web.bounds.width > 20 else { return }
                let want = "\(key) \(now.columns) \(web.bounds.size)", loaded = key
                if laidOut != want {
                    let r = try? await web.callAsyncJavaScript(Self.paging, arguments: ["cols": now.columns, "padX": now.inset.width, "padY": now.inset.height], contentWorld: .defaultClient)
                    guard !Task.isCancelled, loaded == key else { return }
                    laidOut = want
                    now.measured((r as? NSNumber)?.intValue ?? 1)
                }
                move()
                web.alphaValue = 1
            }
        }
        func move() {
            guard ready, let web, let now else { return }
            web.evaluateJavaScript("document.body&&(document.body.style.transform='translateX('+(-\(now.page)*innerWidth/\(now.columns))+'px)')", in: nil, in: .defaultClient)
        }

        /// Lays the chapter out in columns as wide as a page, and counts them.
        static let paging = """
        const b = document.body; if (!b) return 1;
        let s = document.getElementById('seoga-pages');
        if (!s) { s = document.createElement('style'); s.id = 'seoga-pages'; (document.head || document.documentElement).appendChild(s); }
        // Defaults for books whose style sheet never arrived; anything the book says itself wins.
        if (!document.getElementById('seoga-base')) {
          const d = document.createElement('style'); d.id = 'seoga-base';
          d.textContent = `:where(body) { font-family:AppleMyungjo,"Apple SD Gothic Neo",serif; line-height:1.75; word-break:break-all; text-align:justify; }
            :where(p) { margin:0; text-indent:1em; } :where(h1,h2,h3,h4) { font-weight:400; line-height:1.5; margin:0 0 1.3em; text-align:left; word-break:keep-all; }`;
          const head = document.head || document.documentElement; head.insertBefore(d, head.firstChild);
        }
        // A picture among text shares the page with it; a picture alone may fill the page.
        const tall = (innerHeight - 2 * padY) * (b.textContent.trim().length > 200 ? 0.5 : 1);
        s.textContent = `
          html { margin:0!important; padding:0!important; width:100vw!important; height:100vh!important; overflow:hidden!important; background:#fff!important; }
          body { margin:0!important; box-sizing:border-box!important; width:100vw!important; max-width:none!important; min-width:0!important;
                 height:100vh!important; max-height:none!important; padding:${padY}px ${padX}px!important; border:0!important; position:static!important; float:none!important;
                 columns:${cols} auto!important; column-gap:${2 * padX}px!important; column-fill:auto!important; column-rule:0!important; overflow:visible!important; }
          img, svg, video { max-width:100%!important; max-height:${tall}px!important; object-fit:contain; break-inside:avoid; }
          pre, table { max-width:100%!important; white-space:normal; overflow-wrap:anywhere; }`;
        b.style.transform = 'none';
        await Promise.race([document.fonts.ready, new Promise(r => setTimeout(r, 1500))]);
        const step = innerWidth / cols;
        return Math.max(1, Math.ceil(Math.max(b.scrollWidth, document.documentElement.scrollWidth) / step - 0.05));
        """
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PageWebView {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .nonPersistent()
        c.defaultWebpagePreferences.allowsContentJavaScript = false
        c.setURLSchemeHandler(context.coordinator.scheme, forURLScheme: BookScheme.name)
        let v = PageWebView(frame: .zero, configuration: c)
        v.appearance = NSAppearance(named: .aqua)           // paper stays white in dark mode
        v.navigationDelegate = context.coordinator
        v.alphaValue = 0
        context.coordinator.web = v
        v.resized = { [weak c = context.coordinator] in c?.layout(after: .milliseconds(60)) }
        return v
    }

    func updateNSView(_ v: PageWebView, context: Context) {
        let c = context.coordinator, was = c.now
        c.now = self
        v.pageZoom = zoom
        let key = "\(book.id) \(book.date.timeIntervalSince1970) \(item.path) \(item.captured_path ?? "")"
        if key != c.key {
            c.key = key; c.ready = false
            c.scheme.source = book.source
            c.scheme.types = Dictionary(book.items.compactMap { i in i.media_type.map { (i.path, $0) } }, uniquingKeysWith: { a, _ in a })
            v.alphaValue = 0
            if let url = BookScheme.url(item.path) { v.load(URLRequest(url: url)) }
        } else if was?.columns != columns { c.layout() }
        else if was?.page != page { c.move() }
    }
}

/// Draws a PDF page directly, so it is sharp at any size.
struct PDFPageView: NSViewRepresentable {
    let page: PDFPage
    final class Canvas: NSView {
        var page: PDFPage? { didSet { if page !== oldValue { needsDisplay = true } } }
        override func hitTest(_ p: NSPoint) -> NSView? { nil }
        override func draw(_ r: NSRect) {
            guard let page, let c = NSGraphicsContext.current?.cgContext else { return }
            NSColor.white.setFill(); bounds.fill()
            let s = pageSize(page)
            guard s.width > 0, s.height > 0 else { return }
            c.interpolationQuality = .high
            c.scaleBy(x: bounds.width / s.width, y: bounds.height / s.height)
            page.draw(with: .cropBox, to: c)
        }
        override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); needsDisplay = true }
    }
    func makeNSView(context: Context) -> Canvas { Canvas() }
    func updateNSView(_ v: Canvas, context: Context) { v.page = page }
}
func pageSize(_ p: PDFPage) -> CGSize {
    let b = p.bounds(for: .cropBox)
    return p.rotation % 180 == 0 ? b.size : CGSize(width: b.height, height: b.width)
}
