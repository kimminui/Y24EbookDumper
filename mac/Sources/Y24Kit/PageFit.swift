import Foundation

/// A stretch of a chapter from top to bottom, in the units of the web page.
struct Span: Equatable, Sendable {
    var top: Double, bottom: Double
    var height: Double { bottom - top }
}

/// How one chapter lies at one width: where it may be cut, and what should stay in one piece.
struct ChapterShape: Sendable, Equatable {
    /// Lines of text, pictures and table rows from top to bottom. They never overlap, and none is ever cut.
    var lines: [Span] = []
    /// Code, tables, boxes, and pictures with their captions: cut only when there is no other way.
    var wholes: [Span] = []
    /// Places where a cut is allowed but ugly: below a heading, or beside the single line of a paragraph.
    var soft: [Span] = []
    /// Lines of code that had to be broken because the page is too narrow.
    var broken = 0
    /// The large picture the chapter begins with, if it does.
    var picture: CGRect?
}

struct Paging: Equatable, Sendable {
    /// The part of the chapter on each page.
    var pages: [Span] = []
    /// How often a page ends inside something that should have stayed whole.
    var cuts = 0
    /// Space left empty at the ends of pages, in pages. The last page of a chapter does not count.
    var blank = 0.0
}

/// Divides a chapter into pages so that as little as possible is cut; among equals, so that the pages are filled evenly.
/// Every way of ending a page is weighed, from the first line to the last, so a page may end early to save a figure further on.
func paginate(_ s: ChapterShape, height: Double) -> Paging {
    let l = s.lines, n = l.count
    guard n > 0, height > 0 else { return Paging() }
    // What ending a page before line j costs.
    func crossed(_ spans: [Span]) -> [Int] {
        var out = [Int](repeating: 0, count: n + 1)
        for w in spans {
            var j = first(l) { $0.top >= w.top - 0.5 } + 1
            while j < n, l[j].bottom <= w.bottom + 0.5 { out[j] += 1; j += 1 }
        }
        return out
    }
    let cut = crossed(s.wholes), ugly = crossed(s.soft)
    var best = [Double](repeating: .infinity, count: n + 1), from = [Int](repeating: 0, count: n + 1)
    best[0] = 0
    for i in 0..<n where best[i] < .infinity {
        var j = i + 1
        repeat {                                                        // a line taller than a page still gets one
            let empty = j == n ? 0 : max(0, 1 - (l[j - 1].bottom - l[i].top) / height)
            let cost = best[i] + (j == n ? 0 : 10 * Double(cut[j]) + 0.5 * Double(ugly[j])) + empty * empty + 0.01
            if cost < best[j] { best[j] = cost; from[j] = i }
            j += 1
        } while j <= n && l[j - 1].bottom - l[i].top <= height + 0.5
    }
    var out = Paging(), j = n
    while j > 0 {
        let i = from[j]
        out.pages.append(Span(top: l[i].top, bottom: l[j - 1].bottom))
        if j < n { out.cuts += cut[j] > 0 ? 1 : 0; out.blank += max(0, 1 - (l[j - 1].bottom - l[i].top) / height) }
        j = i
    }
    out.pages.reverse()
    return out
}

private func first(_ l: [Span], _ test: (Span) -> Bool) -> Int {
    var lo = 0, hi = l.count
    while lo < hi { let m = (lo + hi) / 2; if test(l[m]) { hi = m } else { lo = m + 1 } }
    return lo
}

/// The sizes books are really printed in, smallest first, in millimetres.
struct Format: Equatable, Sendable {
    var name: String, width: Double, height: Double
    static let all = [Format(name: "46판", width: 128, height: 188), Format(name: "A5", width: 148, height: 210), Format(name: "신국판", width: 152, height: 225),
                      Format(name: "B5", width: 176, height: 250), Format(name: "46배판", width: 188, height: 257)]
    /// Body text is set in this many points, as in print; everything else keeps its proportion to it.
    static let body = 10.0
    /// The page and the part of it that holds text, in points from the bottom left.
    var paper: CGRect { CGRect(x: 0, y: 0, width: width * 72 / 25.4, height: height * 72 / 25.4) }
    var text: CGRect { CGRect(x: paper.width * 0.12, y: paper.height * 0.105, width: paper.width * 0.76, height: paper.height * 0.81) }
}

/// What a book would look like in one format.
struct Fit: Equatable, Sendable {
    var format: Format
    /// Figures, tables and code torn across pages, and lines of code torn across lines.
    var cuts = 0, broken = 0
    var pages = 0, blank = 0.0
    var torn: Int { cuts + broken }

    mutating func add(_ s: ChapterShape, _ p: Paging) { cuts += p.cuts; broken += s.broken; pages += p.pages.count; blank += p.blank }
}

/// The format that tears the least; among equals the smallest.
func bestFit(_ fits: [Fit]) -> Fit? {
    fits.min { ($0.torn, $0.format.width * $0.format.height) < ($1.torn, $1.format.width * $1.format.height) }
}
