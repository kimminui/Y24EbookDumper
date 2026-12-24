import AppKit
import ImageIO
import PDFKit

/// Where a book's pieces are read from.
public enum BookSource: Sendable, Equatable {
    case epub(URL), pdf(URL)
    /// Pieces still being gathered: path inside the book → file in the capture folder.
    case capture(URL, [String: String])

    func data(_ path: String) throws -> Data {
        switch self {
        case .epub(let url): return try Zip(url).data(path)
        case .pdf(let url): return try Data(contentsOf: url, options: .mappedIfSafe)
        case .capture(let folder, let files):
            guard let file = files[path] else { throw Zip.Failure(errorDescription: "아직 받지 않은 파일입니다") }
            return try Data(contentsOf: folder.appending(path: file))
        }
    }
}

public struct Book: Identifiable, Sendable, Equatable {
    public enum Kind: String, Sendable { case epub = "EPUB", pdf = "PDF" }
    public var id: String
    public var kind: Kind
    public var title: String
    public var creator = ""
    /// The saved file; nil while the book exists only as gathered pieces.
    public var url: URL?
    public var date = Date.distantPast
    public var size = 0
    public var items: [BookItem] = []
    public var cover: CGImage?
    public var pages = 0
    public var source: BookSource
    /// The folder this book was gathered in, needed to build it again.
    public var capture: URL?
    /// Chapters the core knows of that are not in the saved file.
    public var chaptersLacking = 0
    /// When the core last wrote what it knows about the file.
    var noted = Date.distantPast
    public var problem: String?
    public var isLive = false
    /// Whether the book's own list has arrived. Before that, how much is still to come is unknown.
    public var totalKnown = true

    public static func == (a: Book, b: Book) -> Bool {
        a.id == b.id && a.title == b.title && a.creator == b.creator && a.date == b.date && a.size == b.size
            && a.items == b.items && a.cover === b.cover && a.pages == b.pages && a.source == b.source && a.isLive == b.isLive && a.chaptersLacking == b.chaptersLacking && a.noted == b.noted && a.totalKnown == b.totalKnown
    }

    public var chapters: [BookItem] { sorted("document") }
    public var loadedCount: Int { items.count(where: \.loaded) }

    /// What is not in the book although it belongs there; empty for a whole book, and when nothing is known to be missing.
    public var lacks: String {
        func count(_ group: String) -> Int { items.count { $0.group == group && !$0.loaded } }
        return lackText(chapters: chaptersLacking + count("document"), images: count("image"), styles: count("stylesheet"))
    }
    /// How much of the cover is coloured in.
    var filled: Double {
        if isLive { return progress }
        if lacks.isEmpty { return 1 }
        let parts = items.filter { ["document", "image", "stylesheet"].contains($0.group) }
        return min(0.92, Double(parts.count(where: \.loaded)) / Double(max(1, parts.count + chaptersLacking)))     // one missing piece must show as well
    }

    public func sorted(_ group: String) -> [BookItem] {
        items.filter { $0.group == group }.sorted {
            let a = $0.order ?? .max, b = $1.order ?? .max
            return a == b ? $0.path.localizedStandardCompare($1.path) == .orderedAscending : a < b
        }
    }

    /// Whether the book has a table of contents that tells its chapters from the pages between them.
    public var hasContents: Bool { items.contains { $0.group == "document" && $0.depth != nil } }
    /// The entry of the contents a page belongs to: its own, or else the last one before it.
    func entry(of item: BookItem) -> BookItem? {
        guard item.group == "document", item.depth == nil, hasContents else { return item }
        return chapters.prefix { $0.path != item.path }.last { $0.depth != nil }
    }

    /// Some books give every chapter the same title, which is then no help in telling them apart.
    public var chaptersShareTitles: Bool {
        let all = items.filter { $0.group == "document" }, c = hasContents ? all.filter { $0.depth != nil } : all
        if c.contains(where: { ($0.depth ?? 0) > 0 }) { return false }              // a grid of numbers would hide the parts and chapters
        return c.count > 5 && Set(c.map { $0.label ?? "" }).count * 2 < c.count
    }

    public func name(of item: BookItem) -> String {
        let place = { (sorted(item.group).firstIndex(of: item) ?? 0) + 1 }
        switch item.group {
        case "document":
            return chaptersShareTitles ? "본문" : chapterTitle(item)
        case "package": return (item.path as NSString).lastPathComponent
        case "navigation": return "목차 파일"
        default: return "\(groupNames[item.group] ?? "기타") \(place())"
        }
    }

    /// A page's title, or its number when it has none.
    func pageName(_ i: BookItem) -> String {
        let n = name(of: i)
        return n == "본문" || n == "제목 없음" ? "본문 \(i.order ?? 0)" : n
    }

    /// The chapter a preview opens with: past the cover and title pages, or the newest while gathering.
    public var opening: BookItem? {
        let c = chapters
        if isLive { return c.last(where: \.loaded) ?? c.first }
        let l = hasContents ? c.filter { $0.depth != nil } : c
        return l.first { ($0.size ?? 0) > 4000 && $0.loaded } ?? l.first(where: \.loaded) ?? c.first(where: \.loaded) ?? c.first
    }
}

/// The core numbers chapters it found no title for; that number says nothing the list does not.
func chapterTitle(_ item: BookItem) -> String {
    let label = (item.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return label.isEmpty || label.wholeMatch(of: /본문 \d+/) != nil ? "제목 없음" : label
}

let groupOrder = ["document", "unlisted", "image", "stylesheet", "font", "navigation", "package", "unmapped", "other"]
let groupNames = ["document": "본문", "image": "이미지", "stylesheet": "스타일", "font": "글꼴", "unlisted": "목차에 없는 쪽", "navigation": "목차 파일", "package": "패키지", "unmapped": "미확인", "other": "기타"]

// MARK: reading saved files

/// Everything shown about a saved file. Slow for large books, so call it off the main thread.
func readBook(_ file: SavedFile) -> Book {
    let stem = file.url.deletingPathExtension().lastPathComponent
    if file.url.pathExtension.lowercased() == "pdf" {
        var b = Book(id: file.id, kind: .pdf, title: pdfTitle(file.url.lastPathComponent), url: file.url, date: file.date, size: file.size, source: .pdf(file.url))
        b.noted = file.noted
        guard let d = PDFDocument(url: file.url) else { b.problem = "PDF를 읽지 못했습니다"; return b }
        b.pages = d.pageCount
        let own = pdfMetadata(d), viewer = BookTag.read(file.id)            // the store's record is made for readers, the file's often is not
        b.creator = viewer.author.isEmpty ? own.author : viewer.author
        let title = viewer.title.isEmpty ? own.title : viewer.title
        // A name someone else gave the file stays; one made from the title gives way to the title itself.
        if !title.isEmpty, isNameless(file.url.lastPathComponent) || isNamed(file.url, for: title) { b.title = title }
        if let p = d.page(at: 0) { b.cover = picture(of: p, height: 900) }
        return b
    }
    var b = Book(id: file.id, kind: .epub, title: stem, url: file.url, date: file.date, size: file.size, source: .epub(file.url))
    b.noted = file.noted
    do {
        let zip = try Zip(file.url), e = try epubContents(zip)
        if !e.title.isEmpty { b.title = e.title }
        b.creator = e.creator; b.items = e.items
        if let c = e.cover, let data = try? zip.data(c) { b.cover = picture(from: data, size: 900) }
    } catch { b.problem = error.localizedDescription }
    let report = file.url.deletingPathExtension().appendingPathExtension("report.json")
    if let data = try? Data(contentsOf: report), let r = try? JSONDecoder().decode(Report.self, from: data) {
        if let c = r.capture, FileManager.default.fileExists(atPath: c) { b.capture = URL(filePath: c) }
        addMissing(r, to: &b)
    }
    return b
}

/// Lists what the core found missing among the pieces, each in the place it would have.
private func addMissing(_ r: Report, to b: inout Book) {
    let paths = b.items.filter { $0.group == "document" }.map(\.path)
    func own(_ target: String) -> String? { paths.first { $0 == target || $0.hasSuffix("/" + target) } }

    let lost = r.missing_chapters ?? []
    b.chaptersLacking = max(0, r.chaptersLacking - lost.count)
    if !lost.isEmpty {
        var order = b.chapters.filter { $0.order != nil }
        for c in lost {
            let next = c.before.flatMap(own).flatMap { p in order.firstIndex { $0.path == p } } ?? order.endIndex
            order.insert(BookItem(path: c.path, status: "missing", group: "document", expected: true, label: c.label, media_type: mediaType(c.path), depth: c.depth), at: next)
        }
        for n in order.indices { order[n].order = n + 1 }
        let placed = Set(order.map(\.path))
        b.items = order + b.items.filter { !placed.contains($0.path) }
    }

    var places: [String: BookItem.Place] = [:]
    for (target, files) in r.picturesMissing {
        guard let chapter = own(target) else { continue }
        // The core leaves a note where each of them belongs.
        let text = (try? b.source.data(chapter)).map { String(decoding: $0, as: UTF8.self).replacing(/<head[\s\S]*?<\/head>|<[^>]*>|\s+/, with: "") } ?? ""
        let gaps = text.ranges(of: "[이미지미수집]").map { Double(text.distance(from: text.startIndex, to: $0.lowerBound)) / Double(text.count) }
        for (n, f) in files.enumerated() where places[f] == nil { places[f] = .init(chapter: chapter, at: gaps.count == files.count ? gaps[n] : nil) }
    }
    b.items += r.missingFiles.map { BookItem(path: $0, status: "missing", group: mediaGroup(mediaType($0)), expected: true, media_type: mediaType($0), place: places[$0]) }
}

struct EpubContents { var title = "", creator = "", cover: String?, items: [BookItem] = [] }

func epubContents(_ zip: Zip) throws -> EpubContents {
    func xml(_ name: String) throws -> XMLDocument { try XMLDocument(data: try zip.data(name), options: .nodeLoadExternalEntitiesNever) }
    func nodes(_ n: XMLNode, _ path: String) -> [XMLElement] { ((try? n.nodes(forXPath: path)) ?? []).compactMap { $0 as? XMLElement } }
    func value(_ e: XMLElement, _ key: String) -> String { e.attribute(forName: key)?.stringValue ?? "" }

    guard let opf = nodes(try xml("META-INF/container.xml"), "//*[local-name()='rootfile']").map({ value($0, "full-path") }).first
    else { throw Zip.Failure(errorDescription: "EPUB 안에 책 정보가 없습니다") }
    let package = try xml(opf)
    var out = EpubContents(), byID: [String: String] = [:], media: [String: String] = [:], properties: [String: String] = [:]
    out.title = nodes(package, "//*[local-name()='metadata']/*[local-name()='title']").first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    out.creator = nodes(package, "//*[local-name()='metadata']/*[local-name()='creator']").first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    for n in nodes(package, "//*[local-name()='manifest']/*[local-name()='item']") {
        guard let path = resolve(value(n, "href"), from: opf) else { continue }
        byID[value(n, "id")] = path; media[path] = value(n, "media-type"); properties[path] = value(n, "properties")
    }
    let coverID = nodes(package, "//*[local-name()='meta'][@name='cover']").map { value($0, "content") }.first
    out.cover = properties.first { $0.value.split(separator: " ").contains("cover-image") }?.key ?? coverID.flatMap { byID[$0] }
    var order: [String: Int] = [:]
    for (n, ref) in nodes(package, "//*[local-name()='spine']/*[local-name()='itemref']").enumerated() {
        if let p = byID[value(ref, "idref")], order[p] == nil { order[p] = n + 1 }
    }

    var labels: [String: String] = [:], depths: [String: Int] = [:]
    func name(_ text: String?, _ href: String, _ entry: XMLElement, within level: String, in file: String) {
        let t = (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !t.isEmpty, let p = resolve(href, from: file), labels[p] == nil { labels[p] = t; depths[p] = nodes(entry, "ancestor::*[local-name()='\(level)']").count }
    }
    if let nav = properties.first(where: { $0.value.split(separator: " ").contains("nav") })?.key, let d = try? xml(nav) {
        for a in nodes(d, "//*[local-name()='nav']//*[local-name()='a'][@href]") {
            let kind = nodes(a, "ancestor::*[local-name()='nav'][1]").first?.attributes?.first { $0.localName == "type" }?.stringValue ?? "toc"
            guard kind.contains("toc"), let li = nodes(a, "ancestor::*[local-name()='li'][1]").first else { continue }
            name(a.stringValue, value(a, "href"), li, within: "li", in: nav)
        }
        // Earlier versions of the core listed every page, those without an entry under a number or the book's title.
        let titled = labels.count { $0.value == out.title }                 // one chapter may well be named like the book
        for (p, l) in labels where l.wholeMatch(of: /본문 \d+/) != nil || titled > 1 && l == out.title { depths[p] = nil }
    }
    if labels.isEmpty, let ncx = media.first(where: { $0.value == "application/x-dtbncx+xml" })?.key, let d = try? xml(ncx) {
        for p in nodes(d, "//*[local-name()='navPoint']") {
            name(nodes(p, "*[local-name()='navLabel']/*[local-name()='text']").first?.stringValue, nodes(p, "*[local-name()='content']").first.map { value($0, "src") } ?? "", p, within: "navPoint", in: ncx)
        }
    }

    out.items = (zip.names + media.keys.filter { zip.entries[$0] == nil }.sorted()).map { path in
        let type = media[path] ?? mediaType(path), entry = zip.entries[path]
        let group = path == "mimetype" || path.hasPrefix("META-INF/") || path == opf ? "package"
            : (properties[path] ?? "").split(separator: " ").contains("nav") ? "navigation" : mediaGroup(type)
        return BookItem(path: path, status: entry == nil ? "missing" : "loaded", group: group, expected: true, order: order[path],
                        size: entry?.size, label: labels[path], media_type: type, captured_path: nil, depth: depths[path])
    }
    return out
}

/// The path a link inside a book points to; nil for web addresses and paths that leave the book.
func resolve(_ href: String, from file: String) -> String? {
    let bare = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
    guard !bare.isEmpty, !bare.contains(":"), let clean = bare.removingPercentEncoding else { return nil }
    var parts = clean.hasPrefix("/") ? [] : file.split(separator: "/").dropLast().map(String.init)
    for p in clean.split(separator: "/") {
        if p == ".." { if parts.isEmpty { return nil }; parts.removeLast() } else if p != "." { parts.append(String(p)) }
    }
    return parts.joined(separator: "/")
}

func mediaType(_ path: String) -> String {
    switch (path as NSString).pathExtension.lowercased() {
    case "xhtml", "html", "htm": "application/xhtml+xml"
    case "css": "text/css"
    case "jpg", "jpeg": "image/jpeg"
    case "png": "image/png"
    case "gif": "image/gif"
    case "svg": "image/svg+xml"
    case "ttf": "font/ttf"
    case "otf": "font/otf"
    case "ncx": "application/x-dtbncx+xml"
    case "opf": "application/oebps-package+xml"
    case "xml": "application/xml"
    default: "application/octet-stream"
    }
}

func mediaGroup(_ type: String) -> String {
    switch type {
    case "application/xhtml+xml", "text/html": "document"
    case "text/css": "stylesheet"
    case "application/x-dtbncx+xml": "navigation"
    case "application/oebps-package+xml": "package"
    default: type.hasPrefix("image/") ? "image" : type.contains("font") ? "font" : "other"
    }
}

func picture(from data: Data, size: Int) -> CGImage? {
    guard let s = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                      kCGImageSourceThumbnailMaxPixelSize: size, kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
}

func picture(of page: PDFPage, height: CGFloat) -> CGImage? {
    let b = page.bounds(for: .cropBox)
    guard b.height > 0, b.width > 0 else { return nil }
    let turned = page.rotation % 180 != 0, w = turned ? b.height : b.width, h = turned ? b.width : b.height
    let image = page.thumbnail(of: CGSize(width: height * w / h, height: height), for: .cropBox)
    return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
}
