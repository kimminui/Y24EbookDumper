import Foundation

/// Only what the UI needs; unknown keys are ignored.
public struct BookItem: Decodable, Sendable, Equatable {
    public let path: String, status: String, group: String
    /// Whether the book's own list names it, and its place in the reading order. Pieces that arrived
    /// but could not be matched to that list have neither.
    public var expected: Bool?, order: Int?
    public var size: Int?, label: String?, media_type: String?
    /// The gathered file holding this piece, relative to the capture folder.
    public var captured_path: String?
    /// How deep the table of contents places it, 0 at the top; nil when it is not listed there.
    public var depth: Int?
    /// For a picture that is missing: the chapter it belongs in, and how far into it, from 0 to 1.
    struct Place: Decodable, Sendable, Equatable { let chapter: String; var at: Double? }
    var place: Place?
    public var loaded: Bool { status == "loaded" }
}

public struct Snapshot: Decodable, Sendable {
    public struct Cover: Decodable, Sendable { public let preview: Data?; public let unchanged: Bool? }
    public let title: String
    public let known_total: Bool
    public let creator: String?, capture_dir: String?
    public let items: [BookItem]
    public let cover: Cover?
}

public struct Report: Decodable, Sendable {
    public let output: String
    public let title: String?
    public let documents: Int
    public let expected_documents: Int?
    public let missing_spine: [String]?
    public let capture: String?
    /// Links in the book, and entries of its contents, for which nothing was received.
    struct Reference: Decodable, Sendable { let reference: String, source: String? }
    let missing_references: [Reference]?, missing_navigation: [String]?
    /// Chapters that are missing, each with the chapter it comes before.
    struct Chapter: Decodable, Sendable { let path: String, before: String?, label: String?, depth: Int? }
    let missing_chapters: [Chapter]?
    /// Which received file became which file of the book.
    struct Mapping: Decodable, Sendable { let target: String, capture_source: String? }
    let inferred_mappings: [Mapping]?

    /// The core saves again whenever more of the book arrives, so a save is not proof of a whole book.
    public var isComplete: Bool {
        guard let expected = expected_documents, expected > 0 else { return false }
        return lacks.isEmpty && (missing_spine ?? []).isEmpty
    }

    /// The files the saved book refers to but does not have, each once. Chapters are counted, not listed:
    /// a link does not tell whether its chapter came without being recognised.
    var missingFiles: [String] { unique((missing_references ?? []).map(\.reference)).filter { mediaGroup(mediaType($0)) != "document" } }
    var chaptersLacking: Int {
        if let n = expected_documents { return max(0, n - documents, missing_chapters?.count ?? 0) }
        return unique((missing_references ?? []).map(\.reference) + (missing_navigation ?? [])).count { mediaGroup(mediaType($0)) == "document" }
    }
    var lacks: String {
        let files = missingFiles.map { mediaGroup(mediaType($0)) }
        return lackText(chapters: chaptersLacking, images: files.count { $0 == "image" }, styles: files.count { $0 == "stylesheet" })
    }

    private func plain(_ link: String) -> String {
        let bare = String(link.prefix { $0 != "#" })
        return (bare.removingPercentEncoding ?? bare).split(separator: "/").filter { $0 != ".." && $0 != "." }.joined(separator: "/")
    }
    private func unique(_ links: [String]) -> [String] {
        var seen: Set<String> = []
        return links.map(plain).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// The missing pictures of each chapter in the order they stand there, by the chapter's path in the book.
    var picturesMissing: [String: [String]] {
        let made = Dictionary((inferred_mappings ?? []).compactMap { m in m.capture_source.map { ($0, m.target) } }, uniquingKeysWith: { a, _ in a })
        var out: [String: [String]] = [:]
        for r in missing_references ?? [] {
            let file = plain(r.reference)
            if mediaGroup(mediaType(file)) == "image", let c = r.source.flatMap({ made[$0] }) { out[c, default: []].append(file) }
        }
        return out
    }
}

/// What a book is short of; empty when nothing is. Fonts do not count: without them the book still reads whole.
func lackText(chapters: Int, images: Int, styles: Int) -> String {
    [chapters > 0 ? "본문 \(chapters)장" : "", images > 0 ? "이미지 \(images)개" : "", styles > 0 ? "스타일 \(styles)개" : ""].filter { !$0.isEmpty }.joined(separator: ", ")
}

public enum CoreEvent: Sendable {
    case ready
    case state(String, message: String)
    case features(pdf: Bool, epub: Bool)
    case structure(Snapshot)
    case export(Report)
    case pdf(path: String, name: String, saved: Bool, message: String)
    /// The viewer is about to show this PDF book.
    case book(BookName)
    /// The pages of a PDF were bound to one file.
    case bound
    case log(time: String, level: String, feature: String, message: String)
    case bye(clean: Bool)
    case unreadable(String)
}

private struct Envelope: Decodable {
    let type: String
    var state: String?, message: String?, pdf_enabled: Bool?, epub_enabled: Bool?
    var snapshot: Snapshot?, report: Report?
    var path: String?, name: String?, status: String?
    var title: String?, author: String?
    var time: String?, level: String?, feature: String?, clean: Bool?
}

public func decodeEvent(_ line: Data) -> CoreEvent {
    let e: Envelope
    do { e = try JSONDecoder().decode(Envelope.self, from: line) } catch { return .unreadable("\(line.count) bytes: \(error)") }
    switch e.type {
    case "ready": return .ready
    case "state": return .state(e.state ?? "", message: e.message ?? "")
    case "features": return .features(pdf: e.pdf_enabled ?? false, epub: e.epub_enabled ?? false)
    case "structure": if let s = e.snapshot { return .structure(s) }
    case "export": if let r = e.report { return .export(r) }
    case "pdf": return .pdf(path: e.path ?? "", name: e.name ?? "", saved: e.status == "saved", message: e.message ?? "")
    case "book": return .book(BookName(title: e.title ?? "", author: e.author ?? ""))
    case "bound": return .bound
    case "log": return .log(time: e.time ?? "", level: e.level ?? "INFO", feature: e.feature ?? "", message: e.message ?? "")
    case "bye": return .bye(clean: e.clean ?? false)
    default: break
    }
    return .unreadable(e.type + ": " + (e.message ?? ""))
}

/// Joins arbitrary pipe chunks into whole lines.
public struct LineBuffer: Sendable {
    private var data = Data()
    public init() {}
    public mutating func feed(_ chunk: Data) -> [Data] {
        data.append(chunk)
        var lines: [Data] = [], start = data.startIndex
        while let end = data[start...].firstIndex(of: 10) { lines.append(Data(data[start..<end])); start = end + 1 }
        if start != data.startIndex { data = Data(data[start...]) }
        return lines
    }
}
