import PDFKit
import AppKit
import Observation

public struct SavedNotice: Equatable, Sendable {
    public let title: String, body: String, path: String
}

public struct LogLine: Identifiable, Equatable, Sendable {
    public let id: Int, time: String, level: String, feature: String, text: String
    public var isWarning: Bool { level != "INFO" }
    public var message: String { (level == "ERROR" ? "오류: " : level == "WARNING" ? "경고: " : "") + text }
}

public struct SavedFile: Identifiable, Equatable, Sendable {
    public var id: String { url.path }
    public let url: URL, date: Date, size: Int
    /// When the core's report beside it was written, which happens a moment after the book itself.
    var noted = Date.distantPast
}

@MainActor @Observable public final class AppModel {
    public enum Link: Equatable { case off, connecting, on, stopping, failed(String) }
    public struct Gathering: Equatable {
        public var title = "", chapters = 0, chapterTotal: Int?, items = 0, itemTotal: Int?
        public var marks: [Bool] = []
    }

    public private(set) var link = Link.off
    public private(set) var pdf: Bool
    public private(set) var epub: Bool
    public private(set) var gathering: Gathering?
    public private(set) var cover: CGImage?
    public private(set) var log: [LogLine] = []
    public private(set) var files: [SavedFile] = []
    /// The book being gathered, with the pieces received so far.
    public private(set) var live: Book?
    /// Where the core saves the gathered book, and whether every chapter is in it.
    public private(set) var liveOutput: String?
    public private(set) var liveDone = false
    /// Saved since the last connection was made.
    public private(set) var fresh: Set<String> = []
    /// Files that were not in the folder when the app started. Unlike `fresh` these outlast a new connection.
    public private(set) var arrived: Set<String> = []
    /// What was there at the start, by path and by file number, so that renaming an old book does not make it new.
    @ObservationIgnored private var atStart: (paths: Set<String>, numbers: Set<UInt64>)?
    /// Read once per version of a file; reading a large book takes a while.
    public private(set) var details: [String: Book] = [:]
    /// Files and capture folders the user opened from elsewhere, for this run only.
    public private(set) var opened: [Book] = []
    public private(set) var working: String?
    public var noticesOff = false
    /// The PDF book the viewer opened last, until its file arrives. Used for one file only, so no other book can get its title.
    @ObservationIgnored private var opening: (name: BookName, at: ContinuousClock.Instant)?
    /// The core keeps one book per connection; a second one stops saving until the next connection.
    public private(set) var mixedBooks = false

    public private(set) var output: URL
    public private(set) var captures: URL
    @ObservationIgnored public var send: ([String: any Sendable]) -> Void = { _ in }
    @ObservationIgnored public var notify: (SavedNotice) -> Void = { _ in }
    @ObservationIgnored public var written: (String) -> Void = { _ in }
    @ObservationIgnored public var remember: (_ pdf: Bool, _ epub: Bool) -> Void = { _, _ in }
    @ObservationIgnored public var rememberFolders: (_ output: URL, _ captures: URL) -> Void = { _, _ in }
    /// Runs one core command in a process of its own, so it cannot disturb a book being gathered.
    @ObservationIgnored public var runTool: ([String: any Sendable], @escaping @MainActor @Sendable (CoreEvent) -> Void) -> Void = { _, _ in }
    /// How long a partly saved book must stay quiet before it is worth a notice.
    @ObservationIgnored public var quiet: Duration = .seconds(25)
    /// The user asked for a connection and has not taken it back; a viewer restart may then reconnect.
    @ObservationIgnored public private(set) var wantsLink = false
    @ObservationIgnored private var connectAfterStop = false
    @ObservationIgnored private var ack: (pdf: Bool, epub: Bool)?
    @ObservationIgnored private var unanswered = 0
    @ObservationIgnored private var told: [String: Bool] = [:]      // path: told that it is complete
    @ObservationIgnored private var partial: Report?
    @ObservationIgnored private var wait: Task<Void, Never>?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var lineCount = 0

    public init(output: URL, captures: URL, pdf: Bool = true, epub: Bool = true) {
        self.output = output; self.captures = captures; self.pdf = pdf; self.epub = epub
    }

    // MARK: user actions

    public func connect() {
        guard link == .off || isFailed else { return }
        link = .connecting; wantsLink = true; connectAfterStop = false
        gathering = nil; cover = nil; live = nil; liveOutput = nil; liveDone = false; mixedBooks = false; fresh = []; told = [:]; partial = nil; ack = nil; opening = nil
        unanswered = 1
        send(["cmd": "start", "pdf": pdf, "epub": epub, "output": output.path, "captures": captures.path])
    }

    /// Finish this book and start a fresh connection for the next one.
    public func nextBook() {
        guard link == .on else { return }
        send(["cmd": "stop"]); connectAfterStop = true
    }

    public func disconnect() {
        wantsLink = false
        guard link == .on || link == .connecting else { return }
        send(["cmd": "stop"])
    }

    /// The switches are the user's choice. While disconnected they are only remembered for the next connection.
    public func setFeatures(pdf: Bool? = nil, epub: Bool? = nil) {
        self.pdf = pdf ?? self.pdf; self.epub = epub ?? self.epub
        remember(self.pdf, self.epub)
        guard link == .on || link == .connecting else { return }
        unanswered += 1
        send(["cmd": "set_features", "pdf": self.pdf, "epub": self.epub])
    }

    // MARK: events from the core

    public func apply(_ event: CoreEvent) {
        switch event {
        case .state(let state, let message):
            switch state {
            case "starting": link = .connecting
            case "running": link = .on; adopt()
            case "stopping": link = .stopping; unanswered = 0; ack = nil
            case "error":
                link = .failed(message.contains("process-terminated") ? "뷰어가 종료됐습니다. 뷰어를 다시 켜면 자동으로 연결합니다." : message)
                finish()
            case "stopped":
                link = .off; finish()
                if connectAfterStop { connectAfterStop = false; connect() }
            default: break
            }
        case .features(let pdf, let epub):
            unanswered = max(0, unanswered - 1); ack = (pdf, epub); adopt()
        case .structure(let s): show(s)
        case .export(let r): saved(r)
        case .bound: break                                      // answers a command of its own process
        case .pdf(let path, let name, let ok, let message):
            if ok {
                let o = opening.flatMap { ContinuousClock.now - $0.at < .seconds(60) ? $0.name : nil }
                opening = nil
                if let o { BookTag.write(o, to: path) }                 // before anyone reads the file
                if !isNameless(name) || savedFile(URL(filePath: path)).size == 0 { arrivedPDF(path, title: pdfTitle(name)) }
                else if let o, !o.title.isEmpty { arrivedPDF(named(path, o.title), title: o.title) }
                else {
                    fresh.insert(path); reload()
                    Task {                                              // its metadata may state the title
                        let url = URL(filePath: path)
                        let own = await Task.detached(priority: .userInitiated) { PDFDocument(url: url).map { pdfMetadata($0).title } ?? "" }.value
                        arrivedPDF(own.isEmpty ? path : named(path, own), title: own.isEmpty ? pdfTitle(name) : own)
                    }
                }
            } else { note("PDF 저장 실패: \(message)", level: "ERROR", feature: "PDF") }
        case .book(let name): opening = (name, .now); note("PDF 책 열림: \(name.title)", feature: "PDF")
        case .log(let time, let level, let feature, let message):
            if message.contains("서로 다른 목차") { mixedBooks = true }
            note(message, level: level, feature: feature, time: time)
        case .unreadable(let what): note("읽지 못한 신호: \(what)")
        case .ready, .bye: break
        }
    }

    private func arrivedPDF(_ path: String, title: String) {
        fresh.insert(path); reload()
        tell(SavedNotice(title: title, body: "PDF로 저장했습니다", path: path))
    }
    /// The core names PDFs with a number; the file gets the book's title instead. If that fails it keeps its number.
    private func named(_ path: String, _ title: String) -> String {
        do {
            let to = try rename(path, to: title)
            note("파일 이름: \((to as NSString).lastPathComponent)", feature: "PDF")
            return to
        } catch {
            note("파일 이름을 제목으로 바꾸지 못했습니다: \(error.localizedDescription)", level: "WARNING", feature: "PDF")
            return path
        }
    }

    public func coreDied(_ detail: String) {
        guard link != .off else { return }
        link = .failed("추출 부분이 멈췄습니다. 다시 연결해 주세요.")
        note("추출 부분 종료 \(detail.suffix(600))", level: "ERROR")
        finish()
    }

    /// Switches follow the core only while it is connected and has answered every request.
    private func adopt() {
        guard link == .on, unanswered == 0, let ack else { return }
        pdf = ack.pdf; epub = ack.epub
    }

    private func show(_ s: Snapshot) {
        // Opening a book first yields a few tiny records that are not part of it.
        guard s.known_total || s.items.contains(where: \.loaded) else { return }
        // Until the book names itself, the core uses its time-stamped folder name.
        let title = s.title.wholeMatch(of: /\d{8}T\d{6}Z-\w+/) == nil ? s.title : "제목 확인 중"
        let listed = s.known_total ? s.items.filter { $0.expected == true } : s.items
        let chapters = listed.filter { $0.group == "document" && (!s.known_total || $0.order != nil) }.sorted { ($0.order ?? 0) < ($1.order ?? 0) }
        gathering = Gathering(title: title, chapters: chapters.filter(\.loaded).count,
                              chapterTotal: s.known_total ? chapters.count : nil,
                              items: listed.filter(\.loaded).count, itemTotal: s.known_total ? listed.count : nil,
                              marks: s.known_total ? chapters.map(\.loaded) : [])
        if let data = s.cover?.preview { cover = picture(from: data, size: 900) } else if s.cover?.unchanged != true { cover = nil }
        live = captured(s, id: "live", title: title, items: listed, cover: cover)
        live?.isLive = true
    }

    private func saved(_ r: Report) {
        if liveOutput != r.output, let old = liveOutput { fresh.remove(old) }
        liveOutput = r.output; liveDone = r.isComplete; fresh.insert(r.output); reload()
        wait?.cancel()
        if r.isComplete {
            partial = nil
            if told[r.output] != true { told[r.output] = true; tell(notice(r)) }
        } else if told[r.output] == nil {
            partial = r
            wait = Task { [quiet] in
                try? await Task.sleep(for: quiet)
                if !Task.isCancelled { self.tellPartial() }
            }
        }
    }

    /// A book read from its pieces instead of a finished file.
    private func captured(_ s: Snapshot, id: String, title: String, items: [BookItem], cover: CGImage?) -> Book {
        let folder = URL(filePath: s.capture_dir ?? "")
        let files = Dictionary(items.compactMap { i in i.captured_path.map { (i.path, $0) } }, uniquingKeysWith: { a, _ in a })
        var b = Book(id: id, kind: .epub, title: title, creator: s.creator ?? "", items: items, cover: cover, source: .capture(folder, files), capture: folder)
        b.totalKnown = s.known_total
        return b
    }

    private func tellPartial() {
        guard let r = partial else { return }
        partial = nil; told[r.output] = false; tell(notice(r))
    }

    private func finish() { wait?.cancel(); tellPartial() }

    private func notice(_ r: Report) -> SavedNotice {
        let body = if r.isComplete { "EPUB으로 저장했습니다" }
            else if r.chaptersLacking == 0, !r.lacks.isEmpty { "저장했지만 \(r.lacks)가 빠져 있습니다" }
            else if let all = r.expected_documents, all > 0 { "본문 \(all)장 중 \(r.documents)장까지 저장했습니다" }
            else { "본문 \(r.documents)장을 저장했습니다" }
        return SavedNotice(title: r.title ?? URL(filePath: r.output).deletingPathExtension().lastPathComponent, body: body, path: r.output)
    }
    private func tell(_ n: SavedNotice) { note("\(n.title), \(n.body)", feature: n.path.hasSuffix(".pdf") ? "PDF" : "EPUB"); notify(n) }

    public func note(_ text: String, level: String = "INFO", feature: String = "CORE", time: String? = nil) {
        lineCount += 1
        let now = Date.now.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits).locale(Locale(identifier: "en_GB")))
        let line = LogLine(id: lineCount, time: time.flatMap { $0.isEmpty ? nil : $0 } ?? now, level: level, feature: feature, text: text)
        log.append(line); written("\(line.time)  \(line.message)")
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }

    // MARK: taking books off the shelf

    /// What was taken away, so that it can be brought back.
    public struct Removal: Sendable {
        var files: [(from: URL, trash: URL)] = [], closed: [Book] = []
        public var isEmpty: Bool { files.isEmpty && closed.isEmpty }
        public var books: [String] { files.map(\.from.path).filter { !$0.hasSuffix(".report.json") } + closed.map(\.id) }
    }
    /// Moves one file to the Trash and tells where it went.
    @ObservationIgnored var toTrash: (URL) throws -> URL = {
        var there: NSURL?
        try FileManager.default.trashItem(at: $0, resultingItemURL: &there)
        guard let there else { throw CocoaError(.fileNoSuchFile) }
        return there as URL
    }

    /// Saved books go to the Trash together with the core's report. The pieces they were gathered from stay.
    /// Books opened from elsewhere only leave the shelf; their files are not ours to throw away.
    public func remove(_ books: [Book]) -> Removal {
        var out = Removal(), failed: [String] = []
        for b in books where !b.isLive {
            guard let url = b.url, files.contains(where: { $0.id == b.id }) else {
                if opened.contains(where: { $0.id == b.id }) { opened.removeAll { $0.id == b.id }; out.closed.append(b) }
                continue
            }
            do { out.files.append((url, try toTrash(url))) } catch { failed.append("\(b.title): \(error.localizedDescription)"); continue }
            let report = url.deletingPathExtension().appendingPathExtension("report.json")
            if b.kind == .epub, FileManager.default.fileExists(atPath: report.path), let there = try? toTrash(report) { out.files.append((report, there)) }
            fresh.remove(b.id); note("휴지통으로 옮겼습니다: \(url.lastPathComponent)", feature: b.kind.rawValue)
        }
        if !failed.isEmpty { problem = "휴지통으로 옮기지 못했습니다.\n" + failed.joined(separator: "\n") }
        reload()
        return out
    }
    /// Never over a file that has taken the place meanwhile.
    public func restore(_ r: Removal) {
        var failed: [String] = []
        for f in r.files {
            do { try FileManager.default.moveItem(at: f.trash, to: f.from) } catch { failed.append("\(f.from.lastPathComponent): \(error.localizedDescription)") }
        }
        for b in r.closed.reversed() where !opened.contains(where: { $0.id == b.id }) { opened.insert(b, at: 0) }
        if !failed.isEmpty { problem = "휴지통에서 되돌리지 못했습니다.\n" + failed.joined(separator: "\n") }
        reload()
    }

    // MARK: folders and other files

    public func setFolders(output: URL? = nil, captures: URL? = nil) {
        guard canChangeFolders else { return }
        if let output, output.path != self.output.path { atStart = nil }       // another shelf, with its own beginning
        self.output = output ?? self.output; self.captures = captures ?? self.captures
        rememberFolders(self.output, self.captures); reload()
    }
    /// The core keeps the folders it was started with.
    public var canChangeFolders: Bool { link == .off || isFailed }

    /// Shows an EPUB from anywhere. Returns the id of the book to select.
    public func open(epub url: URL) -> String {
        if files.contains(where: { $0.id == url.path }) { return url.path }
        opened.removeAll { $0.id == url.path }
        opened.insert(readBook(savedFile(url)), at: 0)
        return url.path
    }

    public func open(capture url: URL, done: @escaping @MainActor (String) -> Void) {
        guard working == nil else { return }
        working = "수집 폴더 읽는 중"
        runTool(["cmd": "inspect", "path": url.path, "output": output.path]) { [weak self] e in
            guard let self, working != nil else { return }
            switch e {
            case .structure(let s):
                working = nil
                let listed = s.known_total ? s.items.filter { $0.expected == true } : s.items
                guard listed.contains(where: \.loaded) else { note("책으로 읽을 내용이 없는 폴더입니다: \(url.lastPathComponent)", level: "WARNING", feature: "EPUB"); problem = "이 폴더에는 책으로 읽을 내용이 없습니다."; return }
                opened.removeAll { $0.id == url.path }
                opened.insert(captured(s, id: url.path, title: s.title, items: listed, cover: s.cover?.preview.flatMap { picture(from: $0, size: 900) }), at: 0)
                done(url.path)
            default: toolFailed(e)
            }
        }
    }

    /// Builds the EPUB again from the pieces it was gathered from.
    public func rebuild(_ book: Book, done: @escaping @MainActor (String) -> Void) {
        guard working == nil, let capture = book.capture else { return }
        working = "EPUB 만드는 중"
        let folder = book.url?.deletingLastPathComponent() ?? output
        runTool(["cmd": "rebuild", "path": capture.path, "output": folder.path]) { [weak self] e in
            guard let self, working != nil else { return }
            if case .export(let r) = e {
                working = nil; fresh.insert(r.output); reload()
                opened.removeAll { $0.id == book.id }           // the finished file takes its place
                note("EPUB을 만들었습니다: \(URL(filePath: r.output).lastPathComponent)", feature: "EPUB")
                done(r.output)
            } else { toolFailed(e) }
        }
    }

    /// Makes a PDF of a saved EPUB beside it, on pages of the book format that tears the least of it.
    public func makePDF(_ book: Book, done: @escaping @MainActor (String) -> Void) {
        guard working == nil, book.kind == .epub, let from = book.url else { return }
        working = "PDF 만드는 중"
        let folder = FileManager.default.temporaryDirectory.appending(path: "seoga-\(UUID().uuidString)"), draft = folder.appending(path: "book.pdf")
        Task {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let fit = try await layPages(book, in: folder) { self.working = $0 }
                working = "PDF 묶는 중"
                runTool(["cmd": "bind_pdf", "path": folder.path, "output": draft.path]) { e in
                    guard self.working != nil else { return }
                    do {
                        switch e {
                        case .bound: break
                        case .log(_, _, _, let why): throw Zip.Failure(errorDescription: why)
                        default: throw Zip.Failure(errorDescription: "작업이 끝나기 전에 멈췄습니다.")
                        }
                        let to = vacant(from.deletingPathExtension().appendingPathExtension("pdf"))
                        try FileManager.default.moveItem(at: draft, to: to)
                        self.pdfEnded(folder)
                        self.fresh.insert(to.path); self.reload()
                        self.note("PDF를 만들었습니다: \(to.lastPathComponent) (\(fit.format.name), \(fit.pages)쪽)", feature: "PDF")
                        if !self.files.contains(where: { $0.id == to.path }) { self.opened.insert(readBook(self.savedFile(to)), at: 0) }    // a book opened from elsewhere
                        done(to.path)
                    } catch { self.pdfEnded(folder, error) }
                }
            } catch { pdfEnded(folder, error) }
        }
    }
    private func pdfEnded(_ folder: URL, _ error: (any Error)? = nil) {
        try? FileManager.default.removeItem(at: folder)
        working = nil
        guard let error else { return }
        problem = "PDF를 만들지 못했습니다. \(error.localizedDescription)"
        note("PDF를 만들지 못했습니다: \(error.localizedDescription)", level: "ERROR", feature: "PDF")
    }

    private func toolFailed(_ e: CoreEvent) {
        let why: String
        switch e {
        case .log(_, "ERROR", _, let m): why = m
        case .bye, .unreadable: why = "작업이 끝나기 전에 멈췄습니다."
        default: return
        }
        working = nil; problem = why; note(why, level: "ERROR", feature: "EPUB")
    }
    /// Something the user asked for did not work; shown until dismissed.
    public var problem: String?

    /// Saved books, with whatever has been read about each file so far.
    public var saved: [Book] {
        files.map { f in
            if let b = details[f.id], b.date == f.date, b.size == f.size, b.noted == f.noted { return b }
            var b = details[f.id] ?? (f.url.pathExtension.lowercased() == "pdf"
                ? Book(id: f.id, kind: .pdf, title: pdfTitle(f.url.lastPathComponent), url: f.url, source: .pdf(f.url))
                : Book(id: f.id, kind: .epub, title: f.url.deletingPathExtension().lastPathComponent, url: f.url, source: .epub(f.url)))
            b.date = f.date; b.size = f.size
            return b
        }
    }
    public var isGathering: Bool { live != nil && !liveDone && (link == .on || link == .stopping) }

    private func savedFile(_ url: URL) -> SavedFile {
        let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let report = try? url.deletingPathExtension().appendingPathExtension("report.json").resourceValues(forKeys: [.contentModificationDateKey])
        return SavedFile(url: url, date: v?.contentModificationDate ?? .distantPast, size: v?.fileSize ?? 0, noted: report?.contentModificationDate ?? .distantPast)
    }

    private func readDetails() {
        let stale = files.filter { f in details[f.id].map { $0.date != f.date || $0.size != f.size || $0.noted != f.noted } ?? true }
        guard !stale.isEmpty else { return }
        reading?.cancel()
        reading = Task {
            for f in stale {
                if Task.isCancelled { return }
                let b = await Task.detached(priority: .userInitiated) { readBook(f) }.value
                if files.contains(f) { details[f.id] = b }
            }
        }
    }

    public func reload() {
        let listed = try? FileManager.default.contentsOfDirectory(atPath: output.path), names = listed ?? []
        // Built from our own folder path, so ids match the paths the core reports.
        let now = names.filter { !$0.hasPrefix(".") && ["epub", "pdf"].contains(($0 as NSString).pathExtension.lowercased()) }
            .map { savedFile(output.appending(path: $0)) }.sorted { $0.date > $1.date }
        func number(_ f: SavedFile) -> UInt64? { (try? FileManager.default.attributesOfItem(atPath: f.id))?[.systemFileNumber] as? UInt64 }
        if atStart == nil, listed != nil || !FileManager.default.fileExists(atPath: output.path) { atStart = (Set(now.map(\.id)), Set(now.compactMap(number))) }
        if now != files {
            files = now
            if let was = atStart { arrived = Set(now.filter { f in !was.paths.contains(f.id) && !(number(f).map(was.numbers.contains) ?? false) }.map(\.id)) }
        }
        readDetails()
    }

    // MARK: text for the views

    public var isFailed: Bool { if case .failed = link { true } else { false } }
    public var isListening: Bool { link == .on && (pdf || epub) }
    public var linkText: String {
        switch link {
        case .off: "연결 안 됨"
        case .connecting: "연결 중"
        case .on: "뷰어 연결됨"
        case .stopping: "연결 끊는 중"
        case .failed: "연결 오류"
        }
    }
    public var barText: String {
        guard link == .on, let g = gathering else { return "" }
        return g.chapterTotal.map { "\(g.chapters)/\($0)" } ?? "\(g.chapters)장"
    }
}

/// The viewer hands over PDFs without a title, so the core names them by an identifier nobody can recognise.
func pdfTitle(_ name: String) -> String { isNameless(name) ? "PDF 책" : name.hasSuffix(".pdf") ? String(name.dropLast(4)) : name }
/// The core names a PDF by its number when it knows no title.
func isNameless(_ name: String) -> Bool { UUID(uuidString: String(name.prefix(36))) != nil }
/// The same path, or with a number after the name when something is already there. Nothing is ever replaced.
func vacant(_ url: URL) -> URL {
    let folder = url.deletingLastPathComponent(), stem = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
    var to = url, n = 2
    while FileManager.default.fileExists(atPath: to.path) { to = folder.appending(path: "\(stem) (\(n)).\(ext)"); n += 1 }
    return to
}
