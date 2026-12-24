import AppKit
import PDFKit
import WebKit

/// Lays a book out in a web view that is never shown.
@MainActor final class BookPress: NSObject, WKNavigationDelegate {
    private let scheme = BookScheme(), web: WKWebView
    private var loading: CheckedContinuation<Void, any Error>?

    init(_ book: Book) {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .nonPersistent()
        c.defaultWebpagePreferences.allowsContentJavaScript = false
        scheme.source = book.source
        scheme.types = Dictionary(book.items.compactMap { i in i.media_type.map { (i.path, $0) } }, uniquingKeysWith: { a, _ in a })
        c.setURLSchemeHandler(scheme, forURLScheme: BookScheme.name)
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 500), configuration: c)
        web.appearance = NSAppearance(named: .aqua)
        super.init()
        web.navigationDelegate = self
    }

    func webView(_ v: WKWebView, decidePolicyFor a: WKNavigationAction) async -> WKNavigationActionPolicy { a.request.url?.scheme == BookScheme.name ? .allow : .cancel }
    func webView(_ v: WKWebView, didFinish n: WKNavigation!) { loading?.resume(); loading = nil }
    func webView(_ v: WKWebView, didFail n: WKNavigation!, withError e: any Error) { loading?.resume(throwing: e); loading = nil }
    func webView(_ v: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: any Error) { loading?.resume(throwing: e); loading = nil }
    func webViewWebContentProcessDidTerminate(_ v: WKWebView) { loading?.resume(throwing: URLError(.cannotLoadFromNetwork)); loading = nil }

    func load(_ path: String) async throws {
        guard let url = BookScheme.url(path) else { throw URLError(.badURL) }
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, any Error>) in loading = k; web.load(URLRequest(url: url)) }
        _ = try await web.callAsyncJavaScript("""
            const all = Promise.all([document.fonts.ready, ...[...document.images].map(i => i.decode().catch(() => 0))]);
            document.body && document.body.offsetHeight;
            await Promise.race([all, new Promise(r => setTimeout(r, 8000))]);
            """, contentWorld: .defaultClient)
    }

    /// How many letters of the chapter are set in each size.
    func letters() async throws -> [Double: Int] {
        let r = try await web.callAsyncJavaScript("""
            const out = {}, w = document.createTreeWalker(document.body || document, NodeFilter.SHOW_TEXT);
            while (w.nextNode()) { const n = w.currentNode.data.replace(/\\s/g, '').length; if (!n) continue;
              const s = parseFloat(getComputedStyle(w.currentNode.parentElement).fontSize); out[s] = (out[s] || 0) + n; }
            return JSON.stringify(out);
            """, contentWorld: .defaultClient) as? String ?? "{}"
        let d = try JSONDecoder().decode([String: Int].self, from: Data(r.utf8))
        return Dictionary(d.compactMap { k, v in Double(k).map { ($0, v) } }, uniquingKeysWith: +)
    }

    /// How the loaded chapter lies when its text area has this size. Blank space of `side` is kept left and right for what hangs out of the text.
    func shape(_ area: CGSize, side: Double) async throws -> ChapterShape {
        web.setFrameSize(NSSize(width: 1200, height: area.height.rounded(.down)))
        let r = try await web.callAsyncJavaScript(Self.measure, arguments: ["width": area.width, "tallest": area.height, "side": side], contentWorld: .defaultClient) as? String ?? "{}"
        struct Raw: Decodable { var lines: [[Double]]?, wholes: [[Double]]?, soft: [[Double]]?, broken: Int?, picture: [Double]? }
        let raw = try JSONDecoder().decode(Raw.self, from: Data(r.utf8))
        func spans(_ a: [[Double]]?) -> [Span] { (a ?? []).map { Span(top: $0[0], bottom: $0[1]) } }
        return ChapterShape(lines: spans(raw.lines), wholes: spans(raw.wholes), soft: spans(raw.soft), broken: raw.broken ?? 0,
                            picture: raw.picture.map { CGRect(x: $0[0], y: $0[1], width: $0[2] - $0[0], height: $0[3] - $0[1]) })
    }

    /// Part of the chapter as a PDF of one page.
    func slice(_ r: CGRect) async throws -> Data {
        let c = WKPDFConfiguration()
        c.rect = r
        return try await web.pdf(configuration: c)
    }

    static let measure = """
    const b = document.body; if (!b) return '{}';
    for (let n = 0; n < 100 && innerHeight !== Math.floor(tallest); n++) await new Promise(r => setTimeout(r, 4));      // the new page size arrives a moment later
    let s = document.getElementById('seoga-press');
    if (!s) {
      s = document.createElement('style'); s.id = 'seoga-press';
      const d = document.createElement('style');
      d.textContent = `:where(body) { font-family:AppleMyungjo,"Apple SD Gothic Neo",serif; line-height:1.75; word-break:break-all; text-align:justify; }
        :where(p) { margin:0; text-indent:1em; } :where(h1,h2,h3,h4) { font-weight:400; line-height:1.5; margin:0 0 1.3em; text-align:left; word-break:keep-all; }`;
      const head = document.head || document.documentElement; head.insertBefore(d, head.firstChild); head.appendChild(s);
    }
    s.textContent = `
      html { margin:0!important; padding:0!important; width:${width + 2 * side}px!important; background:#fff!important; }
      body { margin:0!important; box-sizing:border-box!important; width:100%!important; max-width:none!important; min-width:0!important; height:auto!important;
             padding:0 ${side}px!important; border:0!important; position:static!important; float:none!important; columns:auto!important; }
      img, svg, video { max-width:100%!important; max-height:${tallest * 0.9}px!important; object-fit:contain; }
      pre, table { max-width:100%!important; } pre { white-space:pre-wrap!important; overflow-wrap:anywhere; }`;
    // Code with lines too long for the page is set a little smaller, as printed books do, if that keeps them whole.
    for (const p of b.querySelectorAll('pre')) {
      p.style.removeProperty('font-size'); p.style.setProperty('white-space', 'pre', 'important');
      const c = getComputedStyle(p), pad = parseFloat(c.paddingLeft) + parseFloat(c.paddingRight), fit = (p.clientWidth - pad) / (p.scrollWidth - pad);
      p.style.removeProperty('white-space');
      if (fit < 1) p.style.setProperty('font-size', parseFloat(c.fontSize) * Math.max(0.8, fit * 0.99) + 'px', 'important');
    }
    const y0 = scrollY, span = r => [r.top + y0, r.bottom + y0];
    let atoms = [];
    const walk = document.createTreeWalker(b, NodeFilter.SHOW_TEXT), range = document.createRange();
    while (walk.nextNode()) {
      if (!walk.currentNode.data.trim()) continue;
      range.selectNodeContents(walk.currentNode);
      for (const r of range.getClientRects()) if (r.height > 0 && r.width > 0) atoms.push(span(r));
    }
    const words = atoms.map(a => a[0]);
    for (const e of b.querySelectorAll('img, svg, video, hr, tr')) { const r = e.getBoundingClientRect(); if (r.height > 0) atoms.push(span(r)); }
    const merge = () => {
      atoms.sort((p, q) => p[0] - q[0]);
      const out = [];
      for (const a of atoms) { const l = out[out.length - 1]; if (l && a[0] < l[1] - 0.5) l[1] = Math.max(l[1], a[1]); else out.push([...a]); }
      atoms = out;
    };
    merge();
    const inside = (t, u) => { let i = atoms.findIndex(a => a[1] > t + 0.5), j = i; if (i < 0) return null; while (j < atoms.length && atoms[j][0] < u - 0.5) j++; return j > i ? [i, j - 1] : null; };
    // The coloured or framed edge of a box belongs to its first and last line.
    const wholes = [], soft = [];
    for (const e of b.querySelectorAll('*')) {
      if (e.closest('svg') || e.closest('tr') && e.localName !== 'table') continue;
      const c = getComputedStyle(e); if (c.display.startsWith('inline')) continue;
      const framed = !/^rgba\\(.*, 0\\)$|^rgb\\(255, 255, 255\\)$|^transparent$/.test(c.backgroundColor) || ['Top', 'Bottom', 'Left', 'Right'].some(k => parseFloat(c['border' + k + 'Width']) > 0);
      const kept = e.localName === 'pre' || e.localName === 'table' || e.localName === 'figure';
      if (!framed && !kept) continue;
      const [t, u] = span(e.getBoundingClientRect()), at = u > t && inside(t, u); if (!at) continue;
      atoms[at[0]][0] = Math.min(atoms[at[0]][0], t); atoms[at[1]][1] = Math.max(atoms[at[1]][1], u);
      // A background behind much of a page is no box to keep whole; print lets it run on.
      if (at[1] > at[0] && (kept || u - t < tallest / 2)) wholes.push([t, u]);
    }
    merge();
    const text = e => e.textContent.trim(), size = e => parseFloat(getComputedStyle(e).fontSize);
    // A picture and the short line that names it.
    for (const i of b.querySelectorAll('img, svg')) {
      if (i.closest('p') && text(i.closest('p')).length > 0 && i.getBoundingClientRect().height < 3 * size(i.closest('p'))) continue;      // a sign within the text
      let e = i; while (e.parentElement !== b && !text(e.parentElement)) e = e.parentElement;
      const next = e.nextElementSibling; if (!next || !text(next) || text(next).length > 160 || next.querySelector('img')) continue;
      if (size(next) < size(b) || /^[▲△▼◀▶]|^[\\[<(]?\\s*(그림|표|사진|도표|Figure|Fig|Table)/i.test(text(next))) {
        const p = span(i.getBoundingClientRect()), q = span(next.getBoundingClientRect()); if (q[1] > p[0]) wholes.push([p[0], q[1]]);
      }
    }
    for (const h of b.querySelectorAll('h1, h2, h3, h4, h5, h6')) {
      const [t, u] = span(h.getBoundingClientRect()), at = inside(t, u); if (at && at[1] + 2 < atoms.length) soft.push([atoms[at[0]][0], atoms[at[1] + 2][1]]);
    }
    for (const p of b.querySelectorAll('p, li')) {
      const [t, u] = span(p.getBoundingClientRect()), at = inside(t, u); if (!at || at[1] === at[0]) continue;
      if (at[1] - at[0] < 3) soft.push([atoms[at[0]][0], atoms[at[1]][1]]);      // two or three lines cannot be parted well
      else soft.push([atoms[at[0]][0], atoms[at[0] + 1][1]], [atoms[at[1] - 1][0], atoms[at[1]][1]]);
    }
    let broken = 0;
    for (const p of b.querySelectorAll('pre')) {
      const c = getComputedStyle(p), line = parseFloat(c.lineHeight) || 1.2 * parseFloat(c.fontSize);
      const seen = Math.round((p.clientHeight - parseFloat(c.paddingTop) - parseFloat(c.paddingBottom)) / line);
      broken += Math.max(0, seen - p.textContent.replace(/\\n$/, '').split('\\n').length);
    }
    // The space above a chapter's title belongs to its first page.
    if (atoms.length && atoms[0][0] < tallest * 0.6) atoms[0][0] = Math.min(0, atoms[0][0]);
    const top = b.querySelector('img, svg'), r = top && top.getBoundingClientRect();
    const leads = r && r.width > 0 && r.height > tallest / 3 && !words.some(w => w < r.bottom + y0);
    return JSON.stringify({lines: atoms, wholes, soft, broken, picture: leads ? [r.left, r.top + y0, r.right, r.bottom + y0] : null});
    """
}

/// Hands out numbered jobs to several presses at once. The first failure ends all of them.
@MainActor private func share(_ count: Int, among presses: [BookPress], _ work: @escaping @MainActor (BookPress, Int) async throws -> Void) async throws {
    var next = 0, failure: (any Error)?
    let all = presses.map { press in
        Task { @MainActor in
            while failure == nil, next < count {
                let n = next; next += 1
                do { try await work(press, n) } catch { failure = error }
            }
        }
    }
    for t in all { await t.value }
    if let failure { throw failure }
}

/// Where a piece of a chapter goes on its page: scaled, but never larger than the area, and at its top or in its middle.
struct Placed: Codable, Equatable { var file: String, area: [Double], scale: Double?, middle: Bool }

/// Lays a book out in the format that tears the least of it, and leaves in `folder` what the core binds to one PDF:
/// a piece for every page, `plan.json` with their places, and `frame.pdf` with the page numbers and bookmarks.
/// Drawing the pieces into one PDF here would compress every picture and font a second time.
@discardableResult
@MainActor func layPages(_ book: Book, in folder: URL, weighed: ([Fit]) -> Void = { _ in }, progress: @escaping @MainActor (String) -> Void) async throws -> Fit {
    let chapters = book.chapters.filter(\.loaded)
    // Every press is a process of its own.
    let presses = (0..<min(4, max(1, ProcessInfo.processInfo.activeProcessorCount / 2), max(1, chapters.count))).map { _ in BookPress(book) }
    var letters: [Double: Int] = [:], done = 0
    progress("PDF 글자 크기 재는 중")
    try await share(chapters.count, among: presses) { press, n in
        try await press.load(chapters[n].path)
        letters.merge(try await press.letters(), uniquingKeysWith: +)
    }
    // Of the web page's units, how many make the size of the body text.
    let em = letters.max { ($0.value, $0.key) < ($1.value, $1.key) }?.key ?? 16, unit = Format.body / em
    func area(_ f: Format) -> CGSize { CGSize(width: f.text.width / unit, height: f.text.height / unit) }
    func side(_ f: Format) -> Double { f.text.minX / unit }

    var fits = Format.all.map { Fit(format: $0) }, first = Int.max
    try await share(chapters.count, among: presses) { press, n in
        try await press.load(chapters[n].path)
        for i in Format.all.indices {
            let f = Format.all[i], s = try await press.shape(area(f), side: side(f))
            fits[i].add(s, paginate(s, height: area(f).height))
            if !s.lines.isEmpty { first = min(first, n) }
        }
        done += 1; progress("맞는 크기 찾는 중 \(done)/\(chapters.count)")
    }
    weighed(fits)
    guard let best = bestFit(fits), best.pages > 0 else { throw Zip.Failure(errorDescription: "PDF로 만들 본문이 없습니다") }

    let f = best.format, a = area(f), gap = side(f), text = f.text, paper = f.paper
    var placed = [[Placed]](repeating: [], count: chapters.count)
    done = 0
    try await share(chapters.count, among: presses) { press, n in
        try await press.load(chapters[n].path)
        let s = try await press.shape(a, side: gap)
        for (k, p) in paginate(s, height: a.height).pages.enumerated() {
            let cover = n == first && k == 0 ? s.picture.flatMap { p.bottom <= $0.maxY + 2 ? $0 : nil } : nil       // the cover fills its page
            let data = try await press.slice(cover ?? CGRect(x: 0, y: p.top, width: a.width + 2 * gap, height: max(1, p.height))), name = "\(n)-\(k).pdf"
            try data.write(to: folder.appending(path: name))
            placed[n].append(cover != nil ? Placed(file: name, area: [0, 0, paper.width, paper.height], scale: nil, middle: true)
                                          : Placed(file: name, area: [0, text.minY, paper.width, text.maxY], scale: unit, middle: false))
        }
        done += 1; progress("PDF 만드는 중 \(done)/\(chapters.count)")
    }

    let plan = placed.flatMap { $0 }
    var box = paper, starts: [String: Int] = [:], count = 0
    for (c, p) in zip(chapters, placed) where !p.isEmpty { starts[c.path] = count + 1; count += p.count }
    let info = [kCGPDFContextTitle: book.title, kCGPDFContextAuthor: book.creator, kCGPDFContextCreator: "서가"] as CFDictionary
    guard let out = CGContext(folder.appending(path: "frame.pdf") as CFURL, mediaBox: &box, info) else { throw Zip.Failure(errorDescription: "PDF 파일을 쓰지 못했습니다") }
    for (n, p) in plan.enumerated() {
        out.beginPDFPage(nil)
        if !p.middle { number(n + 1, in: f, on: out) }
        out.endPDFPage()
    }
    CGPDFContextSetOutline(out, outline(book, starts) as CFDictionary)
    out.closePDF()
    try JSONEncoder().encode(plan).write(to: folder.appending(path: "plan.json"))
    return best
}

private func number(_ n: Int, in f: Format, on c: CGContext) {
    let t = NSAttributedString(string: "\(n)", attributes: [.font: NSFont.systemFont(ofSize: 8), .foregroundColor: NSColor(white: 0.35, alpha: 1)])
    let l = CTLineCreateWithAttributedString(t), w = CTLineGetTypographicBounds(l, nil, nil, nil)
    c.saveGState(); c.textMatrix = .identity
    c.textPosition = CGPoint(x: (f.paper.width - w) / 2, y: f.text.minY * 0.5)
    CTLineDraw(l, c); c.restoreGState()
}

/// The book's own table of contents, with its levels, as the bookmarks of the PDF.
@MainActor private func outline(_ book: Book, _ starts: [String: Int]) -> [String: Any] {
    final class Entry { var title = "", page = 1, depth = 0, inner: [Entry] = []
        var asOutline: [String: Any] {
            var d: [String: Any] = [kCGPDFOutlineTitle as String: title, kCGPDFOutlineDestination as String: page]
            if !inner.isEmpty { d[kCGPDFOutlineChildren as String] = inner.map(\.asOutline) }
            return d
        }
    }
    let top = Entry(); top.depth = -1
    var path = [top]
    for c in book.chapters where !book.hasContents || c.depth != nil {
        guard let p = starts[c.path] else { continue }
        let e = Entry(); e.title = book.pageName(c); e.page = p; e.depth = c.depth ?? 0
        while let l = path.last, l.depth >= e.depth { path.removeLast() }
        path.last?.inner.append(e); path.append(e)
    }
    return [kCGPDFOutlineChildren as String: top.inner.map(\.asOutline)]
}
