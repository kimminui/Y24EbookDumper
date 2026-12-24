import PDFKit
import AppKit
import Foundation
import Testing
@testable import Y24Kit

/// Writes a ZIP with uncompressed or deflated members through the system's own tool.
private func epub(_ files: [String: String], in dir: URL, name: String = "가.epub") throws -> URL {
    let root = dir.appending(path: UUID().uuidString)
    for (path, text) in files {
        let u = root.appending(path: path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
    }
    let out = dir.appending(path: name), p = Process()
    p.executableURL = URL(filePath: "/usr/bin/zip"); p.currentDirectoryURL = root; p.arguments = ["-qr", out.path, "."]
    try p.run(); p.waitUntilExit()
    return out
}
private func folder() throws -> URL {
    let u = FileManager.default.temporaryDirectory.appending(path: "seoga-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
private let container = #"<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>"#
private let long = String(repeating: "글자 ", count: 2000)
private let files = [
    "mimetype": "application/epub+zip", "META-INF/container.xml": container,
    "OEBPS/content.opf": """
    <package xmlns="http://www.idpf.org/2007/opf" xmlns:dc="http://purl.org/dc/elements/1.1/"><metadata><dc:title>가 나</dc:title><dc:creator>다</dc:creator><meta name="cover" content="c"/></metadata>
    <manifest><item id="n" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/><item id="a" href="Text/a%20b.xhtml" media-type="application/xhtml+xml"/>
    <item id="b" href="Text/b.xhtml" media-type="application/xhtml+xml"/><item id="x" href="Text/x.xhtml" media-type="application/xhtml+xml"/><item id="c" href="Images/c.jpg" media-type="image/jpeg"/></manifest>
    <spine><itemref idref="b"/><itemref idref="a"/><itemref idref="x"/></spine></package>
    """,
    "OEBPS/nav.xhtml": #"<html xmlns="http://www.w3.org/1999/xhtml"><body><nav><ol><li><a href="Text/b.xhtml">본문 1</a></li><li><a href="Text/a%20b.xhtml#p">첫 <b>장</b></a></li></ol></nav></body></html>"#,
    "OEBPS/Text/a b.xhtml": long, "OEBPS/Text/b.xhtml": "짧다", "OEBPS/Images/c.jpg": "no picture",
]

@Test func anEpubIsReadInItsOwnOrderWithItsOwnTitles() throws {
    let dir = try folder(), url = try epub(files, in: dir)
    let b = readBook(SavedFile(url: url, date: .now, size: 1))
    #expect(b.title == "가 나" && b.creator == "다" && b.problem == nil && b.cover == nil)
    #expect(b.chapters.map(\.path) == ["OEBPS/Text/b.xhtml", "OEBPS/Text/a b.xhtml", "OEBPS/Text/x.xhtml"])
    #expect(b.chapters.map { b.name(of: $0) } == ["제목 없음", "첫 장", "제목 없음"])
    #expect(b.chapters.map(\.status) == ["loaded", "loaded", "missing"])
    #expect(b.opening?.path == "OEBPS/Text/a b.xhtml")
    #expect(try b.source.data("OEBPS/Text/a b.xhtml") == Data(long.utf8))
}

@MainActor @Test func chaptersKeepTheirPlaceInTheContents() throws {
    func link(_ n: Int, _ t: String, _ inside: String = "") -> String { "<li><a href=\"\(n).xhtml\">\(t)</a>\(inside.isEmpty ? "" : "<ol>\(inside)</ol>")</li>" }
    let count = 8, toc = link(2, "1부", link(3, "1장", link(4, "1.1") + link(6, "1.2"))) + "<li><span>2부</span><ol>\(link(7, "2장"))</ol></li>" + link(8, "부록")
    let points = "<navPoint><navLabel><text>1부</text></navLabel><content src=\"2.xhtml\"/><navPoint><navLabel><text>1장</text></navLabel><content src=\"3.xhtml\"/></navPoint></navPoint>"
    func book(_ contents: [String: String], _ item: String) throws -> Book {
        var f = ["mimetype": "application/epub+zip", "META-INF/container.xml": container, "OEBPS/content.opf": """
            <package xmlns="http://www.idpf.org/2007/opf"><metadata/><manifest>\(item)\((1...count).map { "<item id=\"i\($0)\" href=\"\($0).xhtml\" media-type=\"application/xhtml+xml\"/>" }.joined())</manifest>
            <spine>\((1...count).map { "<itemref idref=\"i\($0)\"/>" }.joined())</spine></package>
            """]
        for n in 1...count { f["OEBPS/\(n).xhtml"] = "글" }
        return readBook(SavedFile(url: try epub(f.merging(contents) { $1 }, in: try folder()), date: .now, size: 1))
    }
    let b = try book(["OEBPS/nav.xhtml": "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><nav><ol>\(toc)</ol></nav></body></html>"], #"<item id="n" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>"#)
    #expect(b.chapters.map(\.depth) == [nil, 0, 1, 2, nil, 2, 1, 0] && !b.chaptersShareTitles)
    let s = Shelf(model: AppModel(output: URL(filePath: "/nowhere"), captures: URL(filePath: "/nowhere")))
    #expect(s.groups(b).prefix(2).map(\.name) == ["목차", "목차에 없는 쪽"] && s.groups(b)[0].isOpen && !s.groups(b)[1].isOpen)
    #expect(s.groups(b)[0].rows.map(\.name) == ["1부", "1장", "1.1", "1.2", "2장", "부록"] && s.groups(b)[0].rows.map(\.depth) == [0, 1, 2, 2, 1, 0])
    #expect(s.groups(b)[1].rows.map(\.number) == [1, 5])
    #expect(b.entry(of: b.chapters[4])?.label == "1.1" && b.entry(of: b.chapters[0]) == nil && b.entry(of: b.chapters[5])?.label == "1.2")
    #expect(b.opening?.label == "1부")
    s.query = "1.2"; #expect(s.groups(b).first?.rows.map(\.depth) == [2])
    let old = try book(["OEBPS/toc.ncx": "<ncx><navMap>\(points)</navMap></ncx>"], #"<item id="n" href="toc.ncx" media-type="application/x-dtbncx+xml"/>"#)
    #expect(old.chapters.prefix(3).map(\.depth) == [nil, 0, 1])

    // Files of earlier versions list every page, and landmarks and page numbers are no contents.
    let flat = "<nav><ol>\(link(1, "본문 1"))\(link(2, "본문 2"))\(link(3, "첫 장"))</ol></nav><nav xmlns:epub=\"http://www.idpf.org/2007/ops\" epub:type=\"landmarks\"><ol>\(link(4, "표지"))</ol></nav>"
    let early = try book(["OEBPS/nav.xhtml": "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body>\(flat)</body></html>"], #"<item id="n" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>"#)
    s.query = ""; #expect(s.groups(early)[0].rows.map(\.name) == ["첫 장"] && s.groups(early)[1].rows.count == 7)
    #expect(s.groups(early)[1].rows.map(\.number) == [1, 2, 4, 5, 6, 7, 8])
}

@MainActor @Test func aBookShortOfPicturesDoesNotLookWhole() async throws {
    let dir = try folder(), url = try epub(files.filter { $0.key != "OEBPS/content.opf" }.merging(["OEBPS/content.opf": files["OEBPS/content.opf"]!
        .replacingOccurrences(of: #"<item id="x" href="Text/x.xhtml" media-type="application/xhtml+xml"/>"#, with: "").replacingOccurrences(of: #"<itemref idref="x"/>"#, with: "")]) { $1 }, in: dir)
    func note(_ documents: Int, _ expected: String, _ links: [String], contents: [String] = []) throws {
        let refs = links.map { #"{"source":"r","reference":"\#($0)"}"# }.joined(separator: ","), nav = contents.map { "\"\($0)\"" }.joined(separator: ",")
        try Data(#"{"output":"\#(url.path)","title":"가","documents":\#(documents),"expected_documents":\#(expected),"missing_spine":[],"missing_references":[\#(refs)],"missing_navigation":[\#(nav)]}"#.utf8)
            .write(to: dir.appending(path: "가.report.json"))
    }
    let read = { readBook(SavedFile(url: url, date: .now, size: 1)) }, s = Shelf(model: AppModel(output: dir, captures: dir))
    #expect(read().lacks == "" && read().filled == 1)                                   // nothing is known about it
    try note(2, "2", ["../Fonts/a.ttf"])
    #expect(read().lacks == "" && read().filled == 1 && s.line(for: read()).hasSuffix("저장"))   // a font is listed, but the book reads whole without it
    #expect(read().sorted("font").map(\.status) == ["missing"])
    try note(2, "2", ["../Images/a%20b.jpg", "../Images/a b.jpg#x", "../Images/c.png", "../Styles/s.css", "../Styles/s.css", "../Text/z.xhtml#n"])
    var b = read()
    #expect(b.lacks == "이미지 2개, 스타일 1개" && b.filled < 0.93 && s.line(for: b) == "이미지 2개, 스타일 1개 빠짐")
    #expect(b.sorted("image").filter { !$0.loaded }.map(\.path) == ["Images/a b.jpg", "Images/c.png"])
    b.isLive = true; #expect(s.line(for: b).hasSuffix("모음"))
    try note(2, "5", []); #expect(read().lacks == "본문 3장")
    try note(2, "null", ["../Text/z.xhtml#n"], contents: ["Text/z.xhtml", "Text/y.xhtml"]); #expect(read().lacks == "본문 2장")

    // The report is written after the book; one that changes later must be noticed although the book did not.
    let m = s.model
    func settled(_ want: String) async throws -> Bool {
        for _ in 0..<100 { m.reload(); try await Task.sleep(for: .milliseconds(20)); if m.saved.first?.items.isEmpty == false, m.saved.first?.lacks == want { return true } }
        return false
    }
    #expect(try await settled("본문 2장"))
    try note(2, "2", ["../Images/c.png"]); #expect(try await settled("이미지 1개"))
}

@MainActor @Test func whatIsMissingIsShownWhereItBelongs() throws {
    let dir = try folder(), page = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>제목</title></head><body><p>\(String(repeating: "가 ", count: 100))</p><span>[이미지 미수집]</span><p>\(String(repeating: "나", count: 291))</p>"
    var f = files; f["OEBPS/Text/a b.xhtml"] = page + "<span>[이미지 미수집]</span></body></html>"
    f["OEBPS/content.opf"] = f["OEBPS/content.opf"]!.replacingOccurrences(of: #"<item id="x" href="Text/x.xhtml" media-type="application/xhtml+xml"/>"#, with: "").replacingOccurrences(of: #"<itemref idref="x"/>"#, with: "")
    let url = try epub(f, in: dir)
    try Data(#"""
    {"output":"","title":"가","documents":2,"expected_documents":5,"missing_spine":[],
     "missing_references":[{"source":"r/1","reference":"../Images/p.jpg"},{"source":"r/1","reference":"../Images/q.jpg"},{"source":"r/9","reference":"../Images/z.jpg"}],
     "inferred_mappings":[{"target":"Text/a b.xhtml","capture_source":"r/1"},{"target":"Images/c.jpg"}],
     "missing_chapters":[{"path":"Text/m.xhtml","before":"Text/a b.xhtml","label":"빠진 장","depth":1},{"path":"Text/n.xhtml","before":null,"label":"끝 장","depth":0}]}
    """#.utf8).write(to: dir.appending(path: "가.report.json"))
    let b = readBook(SavedFile(url: url, date: .now, size: 1)), s = Shelf(model: AppModel(output: dir, captures: dir))
    #expect(b.chapters.map(\.path) == ["OEBPS/Text/b.xhtml", "Text/m.xhtml", "OEBPS/Text/a b.xhtml", "Text/n.xhtml"] && b.chapters.map(\.order) == [1, 2, 3, 4])
    #expect(b.lacks == "본문 3장, 이미지 3개" && b.chaptersLacking == 1)                    // two by name, one the core could not name
    #expect(s.groups(b)[0].rows.map(\.name) == ["빠진 장", "첫 장", "끝 장"] && s.groups(b)[0].rows.map(\.lacks) == [0, 2, 0])
    let pictures = b.sorted("image").filter { !$0.loaded }
    #expect(pictures.map(\.place?.chapter) == ["OEBPS/Text/a b.xhtml", "OEBPS/Text/a b.xhtml", nil])
    #expect(pictures.prefix(2).map { whereabouts($0.place?.at ?? 0) } == ["25% 지점", "98% 지점"])
    s.lackingOnly = true
    #expect(s.groups(b).map { $0.rows.map(\.name) } == [["빠진 장", "첫 장", "끝 장"], ["첫 장", "첫 장", "이미지 3"]])
    s.pick(pictures[0]); #expect(s.shown(b)?.path == "OEBPS/Text/a b.xhtml" && s.pickedItem(b)?.path == "Images/p.jpg")
    s.measured(8, large: false); #expect(s.page == 1 || s.page == 2)
    s.pick(pictures[2]); #expect(s.shown(b)?.path == "Images/z.jpg")
}

@MainActor @Test func deletedBooksGoToTheTrashAndComeBack() async throws {
    let dir = try folder(), bin = try folder(), other = try folder(), fm = FileManager.default
    for n in ["가", "나", "다"] { _ = try epub(files, in: dir, name: n + ".epub"); try Data("{}".utf8).write(to: dir.appending(path: n + ".report.json")) }
    try Data("x".utf8).write(to: dir.appending(path: "나.pdf"))
    let m = AppModel(output: dir, captures: dir), s = Shelf(model: m, sort: .title)
    m.toTrash = { u in
        if u.lastPathComponent == "다.epub" { throw CocoaError(.fileWriteNoPermission) }
        let to = bin.appending(path: UUID().uuidString); try fm.moveItem(at: u, to: to); return to
    }
    m.reload()
    func names() -> [String] { ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }.map(\.precomposedStringWithCanonicalMapping).sorted() }
    let all = names(), id = { (n: String) in m.files.first { $0.url.lastPathComponent == n }!.id }
    let ga = id("가.epub"), pdf = id("나.pdf"), da = id("다.epub")

    #expect(s.removable.isEmpty && m.remove([]).isEmpty)
    s.select(pdf); let one = m.remove(s.removable); s.removed(one.books)
    #expect(names() == all.filter { $0 != "나.pdf" } && s.current == nil && s.removable.isEmpty)          // the report is the EPUB's
    m.restore(one); s.restored(one.books); #expect(names() == all && s.current?.id == pdf)

    s.select(ga); s.click(s.books.first { $0.id == da }!, adding: true)
    #expect(s.removable.count == 2 && s.removable(with: s.books.first { $0.id == pdf }!).map(\.id) == [pdf])
    let two = m.remove(s.removable); s.removed(two.books)
    #expect(two.books == [ga] && names() == all.filter { !$0.hasPrefix("가") } && m.problem?.contains("휴지통으로") == true)

    // Something new under the old name stays.
    m.problem = nil; try Data("new".utf8).write(to: dir.appending(path: "가.epub")); m.restore(two)
    #expect(m.problem != nil); #expect(try Data(contentsOf: dir.appending(path: "가.epub")) == Data("new".utf8))

    // A file from elsewhere is only taken off the shelf.
    let far = try epub(files, in: other), opened = m.open(epub: far)
    s.select(opened); let closed = m.remove(s.removable); s.removed(closed.books)
    #expect(fm.fileExists(atPath: far.path) && m.opened.isEmpty)
    m.restore(closed); #expect(m.opened.map(\.id) == [opened])
}

@MainActor @Test func theBookBeingGatheredCannotBeDeleted() {
    let (m, s) = gathering()
    m.apply(snapshot(2, of: 5)); s.show(.live)
    #expect(s.current?.isLive == true && s.removable.isEmpty && s.removable(with: s.books[0]).isEmpty && m.remove(s.books).isEmpty && m.live != nil)
}

@Test func aDamagedFileIsAProblemNotACrash() throws {
    let dir = try folder(), whole = try Data(contentsOf: try epub(files, in: dir))
    let url = dir.appending(path: "나.epub")
    for n in stride(from: 0, to: whole.count, by: 97) {
        try whole.prefix(n).write(to: url)
        #expect(readBook(SavedFile(url: url, date: .now, size: n)).problem != nil)
        // Any byte may be wrong as well; whatever comes out, it must not trap.
        var bent = whole; bent[n] ^= 0xff
        if let z = try? Zip(data: bent) { for name in z.names { _ = try? z.data(name) } }
    }
}

@Test func linksStayInsideTheBook() {
    #expect(resolve("../Images/a%20b.jpg#x", from: "OEBPS/Text/1.xhtml") == "OEBPS/Images/a b.jpg")
    #expect(resolve("../../../etc/passwd", from: "OEBPS/Text/1.xhtml") == nil)
    #expect(resolve("https://example.com/a", from: "a") == nil && resolve("#here", from: "a") == nil)
}

@MainActor private func gathering() -> (AppModel, Shelf) {
    let m = AppModel(output: URL(filePath: "/nowhere/out"), captures: URL(filePath: "/nowhere/cap")), s = Shelf(model: m)
    m.connect(); m.apply(.state("running", message: ""))
    return (m, s)
}
private func snapshot(_ loaded: Int, of total: Int) -> CoreEvent {
    let items = (1...total).map { #"{"path":"\#($0).xhtml","status":"\#($0 <= loaded ? "loaded" : "pending")","group":"document","expected":true,"order":\#($0),"label":"\#($0)장","captured_path":\#($0 <= loaded ? "\"r/\($0).bin\"" : "null")}"# }
    return decodeEvent(Data(#"{"type":"structure","snapshot":{"title":"가","creator":"나","capture_dir":"/c","known_total":true,"cover":null,"items":[\#(items.joined(separator: ","))]}}"#.utf8))
}
private func export(_ got: Int, of total: Int) -> CoreEvent {
    decodeEvent(Data(#"{"type":"export","report":{"output":"/nowhere/out/a.epub","title":"가","documents":\#(got),"expected_documents":\#(total),"missing_spine":[]}}"#.utf8))
}

@MainActor @Test func theGatheredBookLeadsTheShelfUntilItIsWhole() {
    let (m, s) = gathering()
    #expect(s.books.isEmpty)
    m.apply(snapshot(2, of: 5)); s.show(.live)
    #expect(s.books.map(\.id) == ["live"] && s.shownFilter == .live && s.line(for: s.books[0]) == "5개 중 2개 모음")
    #expect(s.current?.opening?.path == "2.xhtml")            // the newest chapter
    #expect(s.current?.source == .capture(URL(filePath: "/c"), ["1.xhtml": "r/1.bin", "2.xhtml": "r/2.bin"]))
    m.apply(snapshot(5, of: 5)); m.apply(export(5, of: 5))
    #expect(!m.isGathering && s.shownFilter == .all && s.books.isEmpty)
}

@MainActor @Test func pagesRunOnIntoTheNextChapterAndBack() {
    let (m, s) = gathering()
    m.apply(snapshot(3, of: 3)); s.select("live")
    s.pick(s.current!.chapters[0])
    s.turn(1); #expect(s.shown(s.current!)?.path == "1.xhtml" && s.page == 0)     // not counted yet
    s.measured(3, large: false)
    s.turn(1); s.turn(1); #expect(s.page == 2)
    s.turn(1); #expect(s.shown(s.current!)?.path == "2.xhtml" && s.page == 0)
    s.measured(4, large: false)
    s.turn(-1); s.measured(3, large: false); #expect(s.shown(s.current!)?.path == "1.xhtml" && s.page == 2)
    #expect(s.canTurn(-1, in: s.current!) && s.canTurn(1, in: s.current!))
}

@MainActor @Test func enlargingKeepsThePlaceInTheChapter() {
    let (m, s) = gathering()
    m.apply(snapshot(3, of: 3)); s.select("live"); s.pick(s.current!.chapters[1]); s.measured(20, large: false)
    for _ in 0..<10 { s.turn(1) }
    s.setLarge(true); s.spread = 2; s.measured(8, large: true); #expect(s.page == 4)
    s.turn(1); #expect(s.page == 6); s.turn(1); #expect(s.shown(s.current!)?.path == "3.xhtml")
    s.measured(2, large: true); s.turn(-1); s.measured(20, large: false); s.measured(8, large: true); #expect(s.page == 6)
    s.setLarge(false); #expect(s.page == 15)
    for _ in 0..<4 { s.turn(1) }
    #expect(s.page == 19 && s.shown(s.current!)?.path == "2.xhtml")
}

@MainActor @Test func searchAndTheLackingFilter() {
    let (m, s) = gathering()
    m.apply(snapshot(2, of: 12)); s.select("live")
    let b = s.current!
    s.query = "12장"; #expect(s.groups(b).flatMap(\.rows).map(\.number) == [12])
    s.query = ""; s.lackingOnly = true; #expect(s.groups(b).first?.rows.count == 10 && s.groups(b).first?.loaded == 2)
    s.query = "없는 말"; #expect(s.groups(b).isEmpty)
}

@MainActor @Test func arrowsMoveAcrossTheShelf() throws {
    let dir = try folder()
    for (n, name) in ["a", "b", "c", "d"].enumerated() {
        let u = dir.appending(path: name + ".pdf"); try Data("x".utf8).write(to: u)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1000 - n))], ofItemAtPath: u.path)
    }
    let m = AppModel(output: dir, captures: dir), s = Shelf(model: m)
    m.reload(); s.columns = 2
    #expect(s.key(124) && s.current?.title == "a")
    #expect(s.key(125) && s.current?.title == "c")
    #expect(s.key(125) && s.current?.title == "c")
    #expect(s.key(124) && s.current?.title == "d")
    #expect(s.key(49) && s.isLarge && s.key(53) && !s.isLarge && !s.key(53))
}

@MainActor @Test func rebuildingReportsItsResultOrItsFailure() {
    let m = AppModel(output: URL(filePath: "/nowhere/out"), captures: URL(filePath: "/nowhere/cap"))
    var answer: (@MainActor @Sendable (CoreEvent) -> Void)?, sent: [String] = [], got: [String] = []
    m.runTool = { sent.append($0["cmd"] as! String); answer = $1 }
    let b = Book(id: "x", kind: .epub, title: "가", source: .capture(URL(filePath: "/c"), [:]), capture: URL(filePath: "/c"))
    m.rebuild(b) { got.append($0) }; m.rebuild(b) { got.append($0) }
    #expect(sent == ["rebuild"] && m.working != nil)
    answer?(export(5, of: 5)); #expect(got == ["/nowhere/out/a.epub"] && m.working == nil)
    m.rebuild(b) { got.append($0) }
    answer?(.log(time: "", level: "ERROR", feature: "EPUB", message: "작업 실패")); #expect(m.problem == "작업 실패" && m.working == nil)
}

@MainActor @Test func foldersChangeOnlyWhileDisconnected() {
    let (m, _) = gathering()
    m.setFolders(output: URL(filePath: "/other")); #expect(m.output.path == "/nowhere/out")
    m.apply(.state("stopped", message: "")); m.setFolders(output: URL(filePath: "/other")); #expect(m.output.path == "/other")
}

@Test func scrollingTurnsPages() {
    var w = Wheel()
    // a notched wheel: one page a notch, but a fast spin is held back
    #expect(w.feed(dx: 0, dy: -1, precise: false, phase: .none, at: 0) == 1)
    #expect(w.feed(dx: 0, dy: -4, precise: false, phase: .none, at: 0.02) == 0)
    #expect(w.feed(dx: 0, dy: 1, precise: false, phase: .none, at: 0.5) == -1)
    // a trackpad: a short swipe with its glide is one page
    var turns = w.feed(dx: 0, dy: -4, precise: true, phase: .began, at: 1)
    for n in 1...12 { turns += w.feed(dx: 1, dy: -10, precise: true, phase: .moved, at: 1 + Double(n) * 0.01) }
    turns += w.feed(dx: 0, dy: 0, precise: true, phase: .ended, at: 1.2)
    for n in 1...40 { turns += w.feed(dx: 0, dy: -30, precise: true, phase: .none, coasting: true, at: 1.2 + Double(n) * 0.01) }
    #expect(turns == 1)
    // sideways, and back
    _ = w.feed(dx: -5, dy: 0, precise: true, phase: .began, at: 3)
    #expect(w.feed(dx: -30, dy: 2, precise: true, phase: .moved, at: 3.01) == 1)
    #expect(w.feed(dx: 40, dy: 2, precise: true, phase: .moved, at: 3.02) == -1)
}

@MainActor @Test func onlyBooksSinceTheStartAreNew() throws {
    let dir = try folder(), files = FileManager.default
    func write(_ n: String) throws -> String { let u = dir.appending(path: n); try Data(n.utf8).write(to: u); return u.path }
    let old = try write("old.pdf"), m = AppModel(output: dir, captures: dir)
    m.reload(); #expect(m.saved.map(\.id) == [old] && m.arrived.isEmpty)
    let new = try write("new.pdf")
    m.reload(); #expect(m.arrived == [new])
    m.connect(); m.apply(.state("running", message: "")); m.reload(); #expect(m.arrived == [new])     // a new connection does not end it
    let renamed = dir.appending(path: "renamed.pdf").path
    try files.moveItem(atPath: old, toPath: renamed); m.reload(); #expect(m.saved.count == 2 && m.arrived == [new])
    let next = AppModel(output: dir, captures: dir); next.reload(); #expect(next.saved.count == 2 && next.arrived.isEmpty)
    // another folder starts afresh
    let other = try folder(); try Data("x".utf8).write(to: other.appending(path: "there.pdf"))
    next.setFolders(output: other); #expect(next.saved.count == 1 && next.arrived.isEmpty)
}

private func pdf(_ u: URL, info: [CFString: String] = [:], xmp: String? = nil) throws {
    var box = CGRect(x: 0, y: 0, width: 400, height: 600)
    let c = try #require(CGContext(u as CFURL, mediaBox: &box, info as CFDictionary))
    if let xmp { c.addDocumentMetadata(Data(xmp.utf8) as CFData) }
    c.beginPDFPage(nil)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
    ("쪽에 적힌 제목" as NSString).draw(at: NSPoint(x: 40, y: 500))
    c.endPDFPage(); c.closePDF(); NSGraphicsContext.current = nil
}
private let nameless = "0191ca2c-15fe-4890-b53f-fdd97be59a29.pdf"

@MainActor @Test func aPDFIsNamedByItsMetadataOnly() throws {
    func read(_ name: String = nameless, info: [CFString: String] = [:], xmp: String? = nil) throws -> [String] {
        let u = try folder().appending(path: name); try pdf(u, info: info, xmp: xmp)
        let b = readBook(SavedFile(url: u, date: .now, size: 1)); return [b.title, b.creator]
    }
    #expect(try read(info: [kCGPDFContextTitle: "가상 문학", kCGPDFContextAuthor: "최사아"]) == ["가상 문학", "최사아"])
    let x = #"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title><rdf:Alt><rdf:li xml:lang="x-default">가상 수학</rdf:li></rdf:Alt></dc:title><dc:creator><rdf:Seq><rdf:li>김가나</rdf:li><rdf:li>박마바</rdf:li></rdf:Seq></dc:creator></rdf:Description></rdf:RDF></x:xmpmeta>"#
    #expect(try read(xmp: x) == ["가상 수학", "김가나, 박마바"])
    #expect(try read() == ["PDF 책", ""])                                     // the page is not read
    #expect(try read(info: [kCGPDFContextTitle: "본문_최종.indd", kCGPDFContextAuthor: "User"]) == ["PDF 책", ""])
    #expect(try read("내 책.pdf", info: [kCGPDFContextTitle: "가상 문학"]) == ["내 책", ""])       // a name someone gave the file stays
}

@MainActor @Test func theNoticeOfAPDFCarriesItsTitle() async throws {
    let u = try folder().appending(path: nameless); try pdf(u, info: [kCGPDFContextTitle: "가상 문학"])
    let m = AppModel(output: u.deletingLastPathComponent(), captures: u.deletingLastPathComponent())
    var told: [SavedNotice] = []; m.notify = { told.append($0) }
    m.apply(decodeEvent(try JSONSerialization.data(withJSONObject: ["type": "pdf", "status": "saved", "path": u.path, "name": u.lastPathComponent])))
    for _ in 0..<100 where told.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    #expect(told.map(\.title) == ["가상 문학"])
}

@MainActor @Test func aSavedPDFIsFiledUnderItsTitle() async throws {
    let dir = try folder(), m = AppModel(output: dir, captures: dir); m.reload()
    var told: [String] = []; m.notify = { told.append($0.title) }
    func event(_ e: [String: String]) throws { m.apply(decodeEvent(try JSONSerialization.data(withJSONObject: e))) }
    func book(_ t: String, _ a: String = "") throws { try event(["type": "book", "title": t, "author": a]) }
    var id = 0
    func save(info: String? = nil, as given: String? = nil) async throws -> Set<String> {
        id += 1
        let u = dir.appending(path: given ?? "0191ca2c-15fe-4890-b53f-fdd97be59a\(10 + id).pdf"), n = told.count, before = Set(m.files.map(\.url.lastPathComponent))
        try pdf(u, info: info.map { [kCGPDFContextTitle: $0] } ?? [:])
        try event(["type": "pdf", "status": "saved", "path": u.path, "name": u.lastPathComponent])
        for _ in 0..<200 where told.count == n || m.files.contains(where: { m.details[$0.id] == nil }) { try await Task.sleep(for: .milliseconds(10)) }
        return Set(m.files.map(\.url.lastPathComponent)).subtracting(before)
    }
    func shown(_ name: String) -> [String] { m.saved.filter { $0.url?.lastPathComponent == name }.flatMap { [$0.title, $0.creator] } }

    try book(" 가상/공학: 2판 ", "최사아")
    #expect(try await save(info: "본문 최종") == ["가상-공학- 2판.pdf"] && shown("가상-공학- 2판.pdf") == ["가상/공학: 2판", "최사아"])
    let first = try Data(contentsOf: dir.appending(path: "가상-공학- 2판.pdf"))
    try book("가상/공학: 2판"); #expect(try await save() == ["가상-공학- 2판 (2).pdf"] && shown("가상-공학- 2판 (2).pdf")[0] == "가상/공학: 2판")
    #expect(try Data(contentsOf: dir.appending(path: "가상-공학- 2판.pdf")) == first)                         // never replaced
    #expect(try await save(info: "메타 제목") == ["메타 제목.pdf"])                                               // no record of the viewer's, not the last book's
    #expect(try await save() == ["0191ca2c-15fe-4890-b53f-fdd97be59a14.pdf"])                                // nothing known: as it came
    try book("가"); try book("나"); #expect(try await save() == ["나.pdf"])                                    // the one opened last
    #expect(told == ["가상/공학: 2판", "가상/공학: 2판", "메타 제목", "PDF 책", "나"])
    #expect(m.arrived.count == 5 && m.arrived == Set(m.files.map(\.id)))                                     // all marked NEW

    let mine = dir.appending(path: "내 책.pdf"); try FileManager.default.moveItem(at: dir.appending(path: "가상-공학- 2판.pdf"), to: mine)
    let b = readBook(SavedFile(url: mine, date: .now, size: 1)); #expect(b.title == "내 책" && b.creator == "최사아")   // a name of one's own wins
    #expect(fileName(for: "...") == nil && fileName(for: String(repeating: "가", count: 300))!.utf8.count <= 200)
}

@MainActor @Test func severalBooksAreChosenAndSharedUnderTheirTitles() throws {
    let dir = try folder(), names = ["0191ca2c-15fe-4890-b53f-fdd97be59a11.pdf", "0191ca2c-15fe-4890-b53f-fdd97be59a12.pdf", "내 책.pdf", "0191ca2c-15fe-4890-b53f-fdd97be59a13.pdf"]
    for (n, name) in names.enumerated() {
        let u = dir.appending(path: name); try pdf(u)
        if n < 2 { BookTag.write(BookName(title: "가상/공학: 1", author: ""), to: u.path) }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1e9 - Double(n))], ofItemAtPath: u.path)
    }
    let m = AppModel(output: dir, captures: dir), s = Shelf(model: m); m.reload()
    let b = s.visible; #expect(b.map { $0.url!.lastPathComponent } == names && s.chosen.isEmpty)
    s.click(b[1]); #expect(s.chosen.map(\.id) == [b[1].id] && s.marked.isEmpty)
    s.click(b[3], adding: true); #expect(s.chosen.map(\.id) == [b[1].id, b[3].id] && s.current?.id == b[3].id)
    s.click(b[3], adding: true); #expect(s.chosen.map(\.id) == [b[1].id] && s.marked.isEmpty && s.current?.id == b[1].id)
    s.click(b[1], adding: true); #expect(s.chosen.map(\.id) == [b[1].id])                  // the last one stays
    s.click(b[3], through: true); #expect(s.chosen.map(\.id) == b[1...3].map(\.id))
    #expect(s.key(53) && s.chosen.count == 1 && !s.key(53))                               // esc
    s.click(b[0], through: true); s.click(b[2]); #expect(s.chosen.map(\.id) == [b[2].id])   // a plain click starts over

    let out = try folder(), read = names.map { readBook(SavedFile(url: dir.appending(path: $0), date: .now, size: 1)) }
    let sent = try shareFiles(read, in: out)
    #expect(sent.map(\.lastPathComponent) == ["가상-공학- 1.pdf", "가상-공학- 1 (2).pdf", "내 책.pdf", names[3]] && sent[2] == read[2].url)
    #expect(try Data(contentsOf: sent[0]) == Data(contentsOf: read[0].url!) && FileManager.default.fileExists(atPath: read[0].url!.path))
}

@MainActor @Test func aDraggedCoverTakesTheChosenBooksAlong() throws {
    let dir = try folder()
    for (n, name) in ["a", "b", "c"].enumerated() {
        let u = dir.appending(path: name + ".pdf"); try pdf(u)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1e9 - Double(n))], ofItemAtPath: u.path)
    }
    let m = AppModel(output: dir, captures: dir), s = Shelf(model: m); m.reload()
    let b = s.visible
    #expect(s.along(b[1]).map(\.title) == ["b"] && s.selected == nil)
    s.click(b[0]); s.click(b[2], adding: true)
    #expect(s.along(b[2]).map(\.title) == ["a", "c"] && s.along(b[1]).map(\.title) == ["b"] && s.chosen.count == 2)
    var unsaved = b[0]; unsaved.id = "live"; unsaved.url = nil; #expect(s.along(unsaved).isEmpty)         // no file to give yet
    #expect(dragImage(readBook(m.files[0])).size.width == 84 && dragImage(b[1]).size.width == 64)              // the cover, or the icon until it is read
    #expect(openable([dir, dir.appending(path: "책.EPUB"), m.files[0].url]).count == 2)                         // folders and EPUBs, not PDFs
}

@MainActor @Test func theShelfIsSortedAsChosen() async throws {
    let dir = try folder()
    for (n, (title, author)) in [("나무 10권", "김가람"), ("가을", ""), ("나무 2권", "김가람"), ("다람쥐", "가나다")].enumerated() {
        let u = dir.appending(path: title + ".pdf"); try pdf(u); BookTag.write(BookName(title: title, author: author), to: u.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1e9 - Double(n))], ofItemAtPath: u.path)
    }
    let m = AppModel(output: dir, captures: dir), s = Shelf(model: m); m.reload()
    for _ in 0..<200 where m.details.count < 4 { try await Task.sleep(for: .milliseconds(10)) }
    var kept: [String] = []; s.rememberSort = { kept.append("\($0.rawValue) \($1)") }
    func order() -> [String] { s.visible.map(\.title) }
    #expect(order() == ["나무 10권", "가을", "나무 2권", "다람쥐"])
    s.arrange(reversed: true); #expect(order() == ["다람쥐", "나무 2권", "가을", "나무 10권"])
    s.arrange(by: .title); #expect(!s.isReversed && order() == ["가을", "나무 2권", "나무 10권", "다람쥐"])       // 2 before 10
    s.arrange(reversed: true); #expect(order() == ["다람쥐", "나무 10권", "나무 2권", "가을"])
    s.arrange(by: .author); #expect(order() == ["다람쥐", "나무 2권", "나무 10권", "가을"] && s.line(for: s.visible[0]) == "가나다")
    s.arrange(reversed: true); #expect(order() == ["나무 2권", "나무 10권", "다람쥐", "가을"])                    // no author: still last
    #expect(kept == ["date true", "title false", "title true", "author false", "author true"])
    s.click(s.visible[0]); s.click(s.visible[2], through: true); #expect(Set(s.chosen.map(\.title)) == ["나무 2권", "나무 10권", "다람쥐"])
    m.connect(); m.apply(.state("running", message: "")); m.apply(snapshot(1, of: 3)); #expect(s.visible.map(\.id).first == "live")
}

@MainActor @Test func aPDFShowsItsOwnContents() throws {
    let dir = try folder(), u = dir.appending(path: "내 책.pdf"), d = PDFDocument()
    for n in 0..<6 { let i = NSImage(size: NSSize(width: 40, height: 60)); i.lockFocus(); NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 40, height: 60).fill(); i.unlockFocus(); d.insert(try #require(PDFPage(image: i)), at: n) }
    let root = PDFOutline()
    func add(_ t: String, _ page: Int?, to o: PDFOutline) -> PDFOutline {
        let c = PDFOutline(); c.label = t; if let page { c.destination = PDFDestination(page: d.page(at: page)!, at: .zero) }
        o.insertChild(c, at: o.numberOfChildren); return c
    }
    let one = add("1장\n 처음", 1, to: root); _ = add("1.1 가", 1, to: one); _ = add("1.2 나", 3, to: one); _ = add("부록", nil, to: root); _ = add("2장", 4, to: root)
    d.outlineRoot = root; #expect(d.write(to: u))
    let m = AppModel(output: dir, captures: dir), s = Shelf(model: m); m.reload()
    let b = readBook(m.files[0]); s.select(b.id)
    let l = s.outline(b)
    #expect(l.map(\.title) == ["1장 처음", "1.1 가", "1.2 나", "부록", "2장"] && l.map(\.depth) == [0, 1, 1, 0, 0] && l.map(\.page) == [1, 1, 3, nil, 4])
    #expect(s.chapter(b) == nil)                                                            // the cover comes before the first entry
    s.go(to: l[0]); #expect(s.page == 1 && s.chapter(b)?.id == 0)                           // the one clicked, though 1.1 starts there too
    s.go(to: l[2]); #expect(s.page == 3 && s.chapter(b)?.id == 2)
    s.go(to: l[3]); #expect(s.page == 3)                                                    // leads nowhere
    s.query = "1."; #expect(s.foundChapters(b).map(\.id) == [1, 2])
    let plain = dir.appending(path: "목차 없음.pdf"); try pdf(plain)
    #expect(s.outline(readBook(SavedFile(url: plain, date: .now, size: 1))).isEmpty)
}
