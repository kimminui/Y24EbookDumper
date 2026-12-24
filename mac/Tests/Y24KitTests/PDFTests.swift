import Foundation
import PDFKit
import Testing
@testable import Y24Kit

private func lines(_ n: Int) -> [Span] { (0..<n).map { Span(top: Double($0) * 10, bottom: Double($0) * 10 + 10) } }

@Test func pagesEndWhereNothingIsTorn() {
    // A figure from line 8 to 12 does not fit below the first lines of a ten-line page, so the page ends early.
    let s = ChapterShape(lines: lines(30), wholes: [Span(top: 80, bottom: 120)])
    let p = paginate(s, height: 100)
    #expect(p.cuts == 0 && p.pages.first == Span(top: 0, bottom: 80))
    #expect(p.pages.last?.bottom == 300 && zip(p.pages, p.pages.dropFirst()).allSatisfy { $0.bottom == $1.top })
    #expect(p.pages.allSatisfy { $0.height <= 100 })

    // What is taller than a page has to be torn, but only as often as needed.
    #expect(paginate(ChapterShape(lines: lines(20), wholes: [Span(top: 0, bottom: 200)]), height: 100).cuts == 1)
    // A line taller than a page gets one of its own, and no line is lost.
    let tall = paginate(ChapterShape(lines: [Span(top: 0, bottom: 10), Span(top: 10, bottom: 500), Span(top: 500, bottom: 510)]), height: 100)
    #expect(tall.pages.count == 3 && tall.pages[1].height == 490)
    // A heading is not left alone at the end of a page.
    let headed = paginate(ChapterShape(lines: lines(15), soft: [Span(top: 90, bottom: 120)]), height: 100)
    #expect(headed.pages.first?.bottom == 90)
    #expect(paginate(ChapterShape(), height: 100).pages.isEmpty)
}

@Test func theFormatThatTearsTheLeastIsChosen() {
    func fits(_ torn: [Int]) -> [Fit] { zip(Format.all, torn).map { Fit(format: $0, cuts: $1, pages: 1) } }
    #expect(bestFit(fits([9, 5, 2, 0, 3]))?.format.name == "B5")
    #expect(bestFit(fits([0, 0, 0, 0, 0]))?.format.name == "46판")                 // nothing speaks for more paper
    #expect(bestFit(fits([4, 1, 1, 1, 1]))?.format.name == "A5")
    #expect(Format.all.allSatisfy { (1.3...1.55).contains($0.height / $0.width) })
}

@MainActor @Test func anEpubBecomesAPDFInABookFormat() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "seoga-pdf-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    func page(_ b: String) -> String { "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>x</title></head><body>\(b)</body></html>" }
    let text = (1...60).map { "<p>문단 \($0) " + String(repeating: "가나다라 마바사 ", count: 12) + "</p>" }.joined()
    let files = [
        "META-INF/container.xml": #"<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="O/c.opf"/></rootfiles></container>"#,
        "O/c.opf": """
        <package xmlns="http://www.idpf.org/2007/opf" xmlns:dc="http://purl.org/dc/elements/1.1/"><metadata><dc:title>책 하나</dc:title><dc:creator>쓴이</dc:creator></metadata>
        <manifest><item id="n" href="n.xhtml" media-type="application/xhtml+xml" properties="nav"/><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/><item id="b" href="b.xhtml" media-type="application/xhtml+xml"/></manifest>
        <spine><itemref idref="a"/><itemref idref="b"/></spine></package>
        """,
        "O/n.xhtml": page("<nav><ol><li><a href=\"a.xhtml\">1부</a><ol><li><a href=\"b.xhtml\">1장</a></li></ol></li></ol></nav>"),
        "O/a.xhtml": page("<h1>1부</h1>"),
        // The code is too wide for the smallest formats even when set smaller.
        "O/b.xhtml": page("<h1>1장</h1>\(text)<pre style=\"font:16px Menlo\">\(String(repeating: "x", count: 58))</pre>"),
    ]
    for (path, text) in files {
        let u = dir.appending(path: "in/" + path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
    }
    let from = dir.appending(path: "책 하나.epub"), zip = Process()
    zip.executableURL = URL(filePath: "/usr/bin/zip"); zip.currentDirectoryURL = dir.appending(path: "in"); zip.arguments = ["-qr", from.path, "."]
    try zip.run(); zip.waitUntilExit()

    let m = AppModel(output: dir, captures: dir)
    m.reload()
    var sent: [String] = [], made: [String] = [], all: [Fit] = []
    m.runTool = { c, answer in sent.append(c["cmd"] as! String); answer(.merged) }
    let book = readBook(try #require(m.files.first))
    m.makePDF(book) { made.append($0) }
    #expect(m.working != nil)
    m.makePDF(book) { made.append($0) }                                              // one at a time
    for _ in 0..<300 where m.working != nil { try await Task.sleep(for: .milliseconds(50)) }
    #expect(m.problem == nil && sent == ["merge_fonts"] && made == [dir.appending(path: "책 하나.pdf").path])
    #expect(m.files.count == 2 && m.log.last?.text.contains("쪽") == true)

    let d = try #require(PDFDocument(url: dir.appending(path: "책 하나.pdf"))), whole = (0..<d.pageCount).map { d.page(at: $0)!.string ?? "" }.joined()
    #expect(d.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String == "책 하나")
    for n in 1...60 { #expect(whole.components(separatedBy: "문단 \(n) ").count == 2) }      // nothing lost at the page ends, nothing twice
    let part = d.outlineRoot?.child(at: 0), chapter = part?.child(at: 0)
    #expect(part?.label == "1부" && chapter?.label == "1장" && chapter?.destination?.page.map { d.index(for: $0) } == 1)

    let best = try await writePDF(book, to: dir.appending(path: "b.pdf"), weighed: { all = $0 }) { _ in }
    let size = try #require(d.page(at: 0)).bounds(for: .mediaBox)
    #expect(abs(size.width - best.format.width * 72 / 25.4) < 1 && all.first!.broken > 0 && best.torn == all.map(\.torn).min())
    #expect(vacant(dir.appending(path: "책 하나.pdf")).lastPathComponent == "책 하나 (2).pdf")
}
