import AppKit
import Observation
import PDFKit

/// What the window shows: which shelf, which book, which page.
@MainActor @Observable public final class Shelf {
    public enum Filter: Equatable { case all, epub, pdf, live }
    public enum Sort: String, CaseIterable { case date, title, author }
    let model: AppModel
    /// The order of the shelf. Not reversed, it runs from the newest book, or from the first letter.
    public private(set) var sort: Sort
    public private(set) var isReversed: Bool
    @ObservationIgnored public var rememberSort: (Sort, Bool) -> Void = { _, _ in }
    public private(set) var filter = Filter.all
    public private(set) var selected: String?
    public private(set) var showsPane = false
    /// Several books chosen at once, to share them; empty while only one is selected.
    private(set) var marked: Set<String> = []

    var query = ""
    var lackingOnly = false
    private(set) var openGroups: Set<String> = ["document"]
    private(set) var picked: String?          // the piece chosen in the list; nil = the opening chapter
    private(set) var shownPath: String?       // the chapter or picture chosen for the preview
    var showsInfo = false
    public private(set) var isLarge = false
    private(set) var page = 0
    /// Pages in the shown chapter, for the small and the enlarged view; 0 until that view has laid it out.
    private var smallCount = 0
    private var largeCount = 0
    /// Where in a chapter to land once its pages are counted: 0 is its beginning, 1 its last page.
    @ObservationIgnored private var landing: Double?
    /// Pages side by side in the enlarged view.
    var spread = 1

    var showsFolders = false
    var showsLog = false
    var logFeature = ""
    var logWarningsOnly = false
    @ObservationIgnored var columns = 1
    @ObservationIgnored private var pdf: (id: String, date: Date, document: PDFDocument, outline: [Chapter])?

    public init(model: AppModel, sort: Sort = .date, isReversed: Bool = false) { self.model = model; self.sort = sort; self.isReversed = isReversed }

    // MARK: books

    /// Every book on the shelf, each once: the one being gathered stands in for its own unfinished file.
    /// The newest come first, and those opened from elsewhere before them.
    var books: [Book] {
        let shelf = model.opened.filter { o in !model.files.contains { $0.id == o.id } } + model.saved
        guard model.isGathering, let live = model.live else { return shelf }
        return [live] + shelf.filter { $0.id != model.liveOutput }
    }
    /// The books of the chosen shelf in the chosen order.
    var visible: [Book] {
        switch filter {
        case .all: sorted(books)
        case .epub: sorted(books.filter { $0.kind == .epub })
        case .pdf: sorted(books.filter { $0.kind == .pdf })
        case .live: books.filter(\.isLive)
        }
    }
    /// The book being gathered leads in any order.
    private func sorted(_ l: [Book]) -> [Book] {
        if sort == .date, !isReversed { return l }
        let rest = l.filter { !$0.isLive }
        return l.filter(\.isLive) + (sort == .date ? rest.reversed() : rest.enumerated().sorted { precedes($0, $1) }.map(\.element))
    }
    private func precedes(_ a: (offset: Int, element: Book), _ b: (offset: Int, element: Book)) -> Bool {
        let (x, y) = (a.element, b.element), first: ComparisonResult = isReversed ? .orderedDescending : .orderedAscending
        if sort == .author {
            if x.creator.isEmpty != y.creator.isEmpty { return y.creator.isEmpty }       // unknown authors last, either way
            let r = x.creator.localizedStandardCompare(y.creator)
            if r != .orderedSame { return r == first }
        }
        let r = x.title.localizedStandardCompare(y.title)
        return r == .orderedSame ? a.offset < b.offset : r == (sort == .title ? first : .orderedAscending)
    }
    /// Another order starts from its own beginning.
    func arrange(by s: Sort) { if s != sort { sort = s; isReversed = false; rememberSort(sort, isReversed) } }
    func arrange(reversed r: Bool) { isReversed = r; rememberSort(sort, isReversed) }
    var current: Book? {
        let all = books
        if let b = all.first(where: { $0.id == selected }) { return b }
        // The gathered book turned into a saved one while it was selected.
        return selected == "live" ? all.first { $0.id == model.liveOutput } : nil
    }
    /// The large single cover of the gathering shelf only makes sense while there is such a book.
    var shownFilter: Filter { filter == .live && !model.isGathering ? .all : filter }

    func line(for b: Book) -> String {
        if b.isLive { return b.totalKnown ? "\(b.items.count)개 중 \(b.loadedCount)개 모음" : "\(b.loadedCount)개 모음" }
        if b.url == nil { return "수집 폴더" }
        if sort == .author { return b.creator.isEmpty ? "저자 모름" : b.creator }
        if !b.lacks.isEmpty { return b.lacks + " 빠짐" }
        return day(b.date) + " 저장"        // the same for every book; the author is in the pane
    }

    func show(_ f: Filter) {
        filter = f; marked = []
        if f == .live { select("live") }
        else if let c = current, f != .all, (c.kind == .pdf) != (f == .pdf) { selected = nil; showsPane = false }
    }
    public func select(_ id: String, pane: Bool = true) { marked = []; turnTo(id, pane: pane) }
    private func turnTo(_ id: String, pane: Bool) {
        if selected != id {
            selected = id; picked = nil; shownPath = nil; showsInfo = false; query = ""; lackingOnly = false
            openGroups = ["document"]; begin()
        }
        if pane { showsPane = true }
    }
    /// What a share would send.
    var chosen: [Book] { (marked.isEmpty ? [current].compactMap { $0 } : books.filter { marked.contains($0.id) }).filter { $0.url != nil } }
    /// What a cover takes along when it is dragged or shared by itself: every chosen book if it is one of them.
    func along(_ b: Book) -> [Book] { isChosen(b) ? chosen : b.url == nil ? [] : [b] }
    func isChosen(_ b: Book) -> Bool { marked.isEmpty ? current?.id == b.id : marked.contains(b.id) }

    /// A click on a cover: with ⌘ it adds or takes away one book, with ⇧ everything from the selected book to this one.
    func click(_ b: Book, adding: Bool = false, through: Bool = false) {
        let l = visible.map(\.id)
        guard adding || through, b.url != nil, let now = current, now.url != nil, let to = l.firstIndex(of: b.id) else { return select(b.id) }
        var m = marked.isEmpty ? [now.id] : marked
        if through, let from = l.firstIndex(of: now.id) { m = Set(visible[min(from, to)...max(from, to)].filter { $0.url != nil }.map(\.id)) }
        else if m.remove(b.id) == nil { m.insert(b.id) }
        guard !m.isEmpty else { return }                                        // the last one stays
        marked = m.count > 1 ? m : []
        if !through { if m.contains(b.id) { turnTo(b.id, pane: showsPane) } else if !m.contains(now.id), let next = l.first(where: m.contains) { turnTo(next, pane: showsPane) } }
    }
    func unmark() { marked = [] }

    /// What the delete command takes away. The book being gathered has no file of its own yet.
    public func books(_ ids: [String]) -> [Book] { books.filter { ids.contains($0.id) } }
    public var removable: [Book] { (marked.isEmpty ? [current].compactMap { $0 } : books.filter { marked.contains($0.id) }).filter { !$0.isLive } }
    func removable(with b: Book) -> [Book] { isChosen(b) ? removable : b.isLive ? [] : [b] }
    /// Nothing stays selected afterwards, so that pressing the keys twice does not take the next book as well.
    public func removed(_ ids: [String]) {
        marked.subtract(ids)
        if marked.count < 2 { marked = [] }
        if let s = selected, ids.contains(s) || s == "live" && model.liveOutput.map(ids.contains) == true { selected = nil; isLarge = false }
    }
    public func restored(_ ids: [String]) {
        filter = .all
        if let first = ids.first { select(first, pane: showsPane) }
        if ids.count > 1 { marked = Set(ids) }
    }

    /// From the menu bar or a notice: bring this book up whatever was on screen.
    public func reveal(_ id: String) { filter = .all; isLarge = false; select(id) }

    func togglePane() {
        if current == nil { if let b = visible.first { select(b.id) }; return }
        showsPane.toggle()
    }

    // MARK: pieces

    struct Row: Identifiable { let item: BookItem, number: Int, name: String, depth: Int, lacks: Int; var id: String { item.path } }
    struct Group: Identifiable { let id: String, name: String, rows: [Row], loaded: Int, total: Int, isOpen: Bool }

    func groups(_ b: Book) -> [Group] {
        let q = query.trimmingCharacters(in: .whitespaces), places = b.items.compactMap(\.place?.chapter)
        let short = Dictionary(places.map { ($0, 1) }, uniquingKeysWith: +)            // missing pictures by chapter
        let chapters = Dictionary(b.items.filter { short[$0.path] != nil }.map { ($0.path, b.pageName($0)) }, uniquingKeysWith: { a, _ in a })
        return groupOrder.compactMap { key in
            let listed = b.hasContents, all = !listed ? b.sorted(key) : key == "document" ? b.chapters.filter { $0.depth != nil }
                : key == "unlisted" ? b.chapters.filter { $0.depth == nil } : b.sorted(key)
            guard !all.isEmpty else { return nil }
            let label = listed && key == "document" ? "목차" : groupNames[key] ?? key, same = b.chaptersShareTitles
            var rows = all.enumerated().map { n, i in Row(item: i, number: i.order ?? n + 1, name: i.place.flatMap { chapters[$0.chapter] } ?? rowName(b, i, n, same), depth: i.depth ?? 0, lacks: short[i.path] ?? 0) }
            if !q.isEmpty { rows = rows.filter { r in [r.name, "\(label) \(r.number)", r.item.path, r.item.media_type ?? "", stateName(r.item)].contains { $0.localizedCaseInsensitiveContains(q) } } }
            if lackingOnly { rows = rows.filter { !$0.item.loaded || $0.lacks > 0 } }
            guard !rows.isEmpty else { return nil }
            return Group(id: key, name: label, rows: rows, loaded: all.count(where: \.loaded), total: all.count,
                         isOpen: !q.isEmpty || lackingOnly || openGroups.contains(key))
        }
    }
    // name(of:) sorts on every call, which a list of hundreds would repeat for each row.
    private func rowName(_ b: Book, _ i: BookItem, _ n: Int, _ same: Bool) -> String {
        switch i.group {
        case "document": same ? "본문" : chapterTitle(i)
        case "package", "navigation": b.name(of: i)
        default: "\(groupNames[i.group] ?? "기타") \(n + 1)"
        }
    }
    func toggle(_ group: String) { if openGroups.remove(group) == nil { openGroups.insert(group) } }

    func pick(_ item: BookItem) {
        picked = item.path
        if let p = item.place { shownPath = p.chapter; begin(at: p.at) }            // the page with the gap says more than nothing
        else if item.group == "document" || item.group == "image" { shownPath = item.path; begin() } else { showsInfo = true }
    }
    /// The piece on the preview page.
    func shown(_ b: Book) -> BookItem? { shownPath.flatMap { p in b.items.first { $0.path == p } } ?? b.opening }
    func pickedItem(_ b: Book) -> BookItem? { picked.flatMap { p in b.items.first { $0.path == p } } ?? shown(b) }

    func caption(_ b: Book) -> String {
        if b.kind == .pdf { return b.pages > 0 ? "\(page + 1) / \(b.pages)쪽" : "" }
        guard let i = shown(b) else { return "" }
        let name = b.name(of: i), n = i.order ?? (b.sorted(i.group).firstIndex(of: i) ?? 0) + 1
        if i.group == "image" { return name }
        return name == "본문" || name == "제목 없음" ? "본문 \(n)" : b.hasContents ? name : "\(n)  \(name)"
    }

    // MARK: a PDF's own table of contents

    struct Chapter: Identifiable, Equatable { let id: Int, title: String, depth: Int, page: Int? }

    func outline(_ b: Book) -> [Chapter] { document(b) == nil ? [] : pdf?.outline ?? [] }
    func foundChapters(_ b: Book) -> [Chapter] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? outline(b) : outline(b).filter { $0.title.localizedCaseInsensitiveContains(q) }
    }
    /// The entry the shown page belongs to: the one just clicked, or else the last that begins on or before the page.
    func chapter(_ b: Book) -> Chapter? {
        let all = outline(b)
        if let c = all.first(where: { "\($0.id)" == picked }), c.page == page { return c }
        return all.filter { ($0.page ?? .max) <= page }.max { ($0.page!, $0.id) < ($1.page!, $1.id) }
    }
    func go(to c: Chapter) { if let p = c.page { picked = "\(c.id)"; page = p } }

    // MARK: pages

    var step: Int { isLarge ? spread : 1 }
    private var count: Int { isLarge ? largeCount : smallCount }
    /// Nil while a chapter's pages are still being counted.
    private func total(_ b: Book) -> Int? {
        if b.kind == .pdf { return b.pages }
        guard let i = shown(b), i.loaded, i.group == "document" else { return 1 }
        return count > 0 ? count : nil
    }
    private func begin(at place: Double? = nil) { page = 0; smallCount = 0; largeCount = 0; landing = place }

    func measured(_ n: Int, large: Bool) {
        if large { largeCount = max(1, n) } else { smallCount = max(1, n) }
        guard large == isLarge else { return }
        if let place = landing { page = Int((Double(count) * place).rounded(.down)); landing = nil }
        page = min(page, count - 1) / step * step
    }
    func canTurn(_ d: Int, in b: Book) -> Bool {
        guard let all = total(b) else { return false }
        if d < 0 ? page > 0 : page + step < all { return true }
        return neighbour(d, in: b) != nil
    }
    private func neighbour(_ d: Int, in b: Book) -> BookItem? {
        guard b.kind == .epub, let i = shown(b) else { return nil }
        let l = b.sorted(i.group), n = (l.firstIndex(of: i) ?? 0) + d
        return l.indices.contains(n) ? l[n] : nil
    }
    func turn(_ d: Int) {
        guard let b = current, let all = total(b) else { return }
        let to = page + d * step
        if to >= 0, to < all { page = to; return }
        if d < 0, page > 0 { page = 0; return }
        guard let next = neighbour(d, in: b) else { return }
        picked = next.path; shownPath = next.path; begin(at: d < 0 ? 1 : nil)
    }
    func setLarge(_ on: Bool) {
        guard on != isLarge, !on || (showsPane && current != nil) else { return }
        // Both views cut the chapter into different pages, so keep the place, not the number.
        let place = count > 0 ? Double(page) / Double(count) : 0
        isLarge = on
        if current?.kind == .pdf { page -= page % step }
        else if on { largeCount = 0; page = 0; landing = place }
        else if smallCount > 0 { page = min(smallCount - 1, Int(Double(smallCount) * place + 0.001)) }
    }

    func document(_ b: Book) -> PDFDocument? {
        guard b.kind == .pdf, let url = b.url else { return nil }
        if let p = pdf, p.id == b.id, p.date == b.date { return p.document }
        guard let d = PDFDocument(url: url) else { return nil }
        pdf = (b.id, b.date, d, chapters(of: d))
        return d
    }

    // MARK: keyboard

    /// Returns false for keys the window does not use, which then go on to whatever has the focus.
    public func key(_ code: UInt16) -> Bool {
        switch code {
        case 53:                                                                    // esc
            if isLarge { setLarge(false); return true }
            if !marked.isEmpty { unmark(); return true }
            return false
        case 49: guard current != nil, showsPane else { return false }; setLarge(!isLarge); return true   // space
        case 123, 124, 125, 126:
            if isLarge { if code == 123 { turn(-1) } else if code == 124 { turn(1) }; return true }
            let l = visible
            guard !l.isEmpty else { return false }
            guard let n = l.firstIndex(where: { $0.id == current?.id }) else { select(l[0].id); return true }
            let to = n + [123: -1, 124: 1, 125: columns, 126: -columns][code]!
            if l.indices.contains(to) { select(l[to].id) }
            return true
        default: return false
        }
    }
}

func chapters(of d: PDFDocument) -> [Shelf.Chapter] {
    var out: [Shelf.Chapter] = []
    func walk(_ o: PDFOutline, _ depth: Int) {
        guard depth < 12 else { return }
        for i in 0..<o.numberOfChildren {
            guard out.count < 5000, let c = o.child(at: i) else { return }
            let title = (c.label ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let page = (c.destination ?? (c.action as? PDFActionGoTo)?.destination)?.page.map(d.index(for:))
            out.append(.init(id: out.count, title: title.isEmpty ? "제목 없음" : title, depth: depth, page: page.flatMap { (0..<d.pageCount).contains($0) ? $0 : nil }))
            walk(c, depth + 1)
        }
    }
    if let root = d.outlineRoot { walk(root, 0) }
    return out
}

func stateName(_ i: BookItem) -> String {
    ["loaded": "완료", "loading": "불러오는 중", "pending": "대기", "missing": "누락", "error": "오류"][i.status] ?? "확인 불가"
}
func sizeName(_ n: Int?) -> String {
    guard let n else { return "" }
    return n < 1024 ? "\(n) B" : n < 1_048_576 ? "\(Int((Double(n) / 1024).rounded())) KB" : String(format: "%.1f MB", Double(n) / 1_048_576)
}
func day(_ d: Date) -> String {
    let c = Calendar.current.dateComponents([.year, .month, .day], from: d), now = Calendar.current.component(.year, from: .now)
    return (c.year == now ? "" : "\(c.year ?? 0)년 ") + "\(c.month ?? 0)월 \(c.day ?? 0)일"
}
