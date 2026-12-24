import PDFKit
import SwiftUI

/// Everything about one book: what it is, its pages, its pieces.
struct Pane: View {
    let book: Book, model: AppModel
    @Bindable var shelf: Shelf
    let act: Actions

    var body: some View {
        GeometryReader { g in content(leaf: shelf.showsInfo ? 216 : min(330, max(216, g.size.height * 0.43))) }.background(Ink.pane)
    }

    func content(leaf: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text(book.title).font(.system(size: 17, weight: .semibold)).lineLimit(3).textSelection(.enabled)
                if !facts.isEmpty { Text(facts).foregroundStyle(Ink.sub).padding(.top, 2).lineLimit(2) }
                if !book.isLive, !book.lacks.isEmpty {
                    Text("덜 받은 책입니다. 빠진 것: \(book.lacks)").fontWeight(.medium).padding(.top, 6).fixedSize(horizontal: false, vertical: true)
                    Text("채우려면 뷰어를 연결한 뒤 책을 닫았다가 다시 열어 주세요. 이미지는 책을 열 때 한꺼번에 들어옵니다.").font(.system(size: 12)).foregroundStyle(Ink.sub).padding(.top, 1).fixedSize(horizontal: false, vertical: true)
                }
                if !book.isLive { buttons.padding(.top, 14) }
            }.padding(.horizontal, 20).padding(.top, 18)

            if let p = book.problem {
                Text(p).foregroundStyle(Ink.bad).padding(20); Spacer()
            } else if book.kind == .pdf, !shelf.outline(book).isEmpty {
                Leaf(book: book, shelf: shelf, large: false).frame(maxWidth: .infinity).frame(height: leaf).padding(.horizontal, 20).padding(.top, 16)
                turner
                Rectangle().fill(Ink.line).frame(height: 1)
                find.padding(.horizontal, 20).padding(.vertical, 8)
                Contents(book: book, shelf: shelf)
            } else if book.kind == .pdf {
                Leaf(book: book, shelf: shelf, large: false).padding(.horizontal, 20).padding(.top, 16)
                turner.padding(.bottom, 8)
                Spacer(minLength: 0)
            } else if book.items.isEmpty {
                Text("책을 읽는 중").foregroundStyle(Ink.sub).padding(20); Spacer()
            } else {
                Leaf(book: book, shelf: shelf, large: false).frame(height: leaf)
                    .padding(.horizontal, 20).padding(.top, 16)
                turner
                Rectangle().fill(Ink.line).frame(height: 1)
                find.padding(.horizontal, 20).padding(.vertical, 8)
                Parts(book: book, shelf: shelf)
                if shelf.showsInfo, let i = shelf.pickedItem(book) { Info(book: book, item: i) }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    var facts: String {
        var f = [book.creator]
        if book.url != nil {
            f.append("\(book.kind.rawValue) \(sizeName(book.size))")
            f.append(day(book.date) + " 저장")
        } else if !book.isLive { f.append("수집 폴더") }
        return f.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    var buttons: some View {
        HStack(spacing: 8) {
            if let u = book.url {
                Button("열기") { act.open(u) }.buttonStyle(Bordered(main: model.fresh.contains(book.id)))
                Button("Finder") { act.reveal(u) }.help("Finder에서 보기")
            } else if let c = book.capture { Button("Finder") { act.reveal(c) }.help("Finder에서 보기") }
            if book.capture != nil {
                Button(book.url == nil ? "EPUB 만들기" : "다시 만들기") { model.rebuild(book) { shelf.reveal($0) } }.disabled(model.working != nil)
                    .help("모아 둔 수집 폴더로 EPUB을 만듭니다")
            }
            if book.kind == .epub, book.url != nil {
                Button("PDF 만들기") { model.makePDF(book) { shelf.reveal($0) } }.disabled(model.working != nil)
                    .help("책 판형 가운데 그림과 코드가 가장 적게 잘리는 크기로 PDF를 만듭니다")
            }
        }.buttonStyle(Bordered())
    }

    var turner: some View {
        HStack(spacing: 2) {
            Arrow(-1, book, shelf); Arrow(1, book, shelf)
            Text(shelf.caption(book)).lineLimit(1).monospacedDigit().padding(.horizontal, 4)
            Spacer(minLength: 4)
            if book.kind == .epub { Button("정보") { shelf.showsInfo.toggle() }.buttonStyle(Quiet(on: shelf.showsInfo, color: Ink.sub, padding: 8)) }
            Button("크게") { shelf.setLarge(true) }.buttonStyle(Quiet(color: Ink.sub, padding: 8)).help("크게 보기 (스페이스)")
        }.padding(.horizontal, 12).frame(height: 38)
    }

    var find: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Ink.sub)
                TextField(book.kind == .pdf ? "목차 검색" : "구성 검색", text: $shelf.query).textFieldStyle(.plain)
                if !shelf.query.isEmpty {
                    Button { shelf.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Ink.sub) }.buttonStyle(.plain).accessibilityLabel("검색 지우기")
                }
            }.padding(.horizontal, 8).frame(height: 28).background(Ink.field, in: .rect(cornerRadius: 6)).overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Ink.fieldLine) }
            if book.loadedCount < book.items.count { Check(book.isLive ? "미확보만" : "빠진 것만", $shelf.lackingOnly) }
        }
    }
}

struct Arrow: View {
    let d: Int, book: Book, shelf: Shelf
    init(_ d: Int, _ book: Book, _ shelf: Shelf) { self.d = d; self.book = book; self.shelf = shelf }
    var body: some View {
        Button { shelf.turn(d) } label: { Image(systemName: d < 0 ? "chevron.left" : "chevron.right").font(.system(size: 12, weight: .medium)) }
            .buttonStyle(Quiet(padding: 0)).disabled(!shelf.canTurn(d, in: book)).accessibilityLabel(d < 0 ? "이전 쪽" : "다음 쪽")
    }
}

/// The page itself. A click on its left or right half turns it, and so does scrolling over it.
struct Leaf: View {
    let book: Book, shelf: Shelf, large: Bool
    var body: some View {
        page.overlay {
            HStack(spacing: 0) { half(-1); half(1) }
        }.overlay { WheelArea(isOn: large == shelf.isLarge) { shelf.turn($0) }.accessibilityHidden(true) }
    }
    func half(_ d: Int) -> some View {
        Color.clear.contentShape(.rect)
            .onTapGesture(count: 2) { if !large { shelf.setLarge(true) } }
            .onTapGesture { shelf.turn(d) }
            .accessibilityHidden(true)
    }

    @ViewBuilder var page: some View {
        if book.kind == .pdf {
            if let d = shelf.document(book), let first = d.page(at: shelf.page) {
                let second = large && shelf.spread == 2 ? d.page(at: shelf.page + 1) : nil
                HStack(spacing: 2) { sheet(first); if let second { sheet(second) } }
                    .frame(maxWidth: .infinity, maxHeight: large ? .infinity : nil).padding(large ? 16 : 0).background(large ? Ink.paper : .clear)
            } else { note("PDF를 읽지 못했습니다") }
        } else if let i = shelf.shown(book) {
            if !i.loaded { note(i.status == "loading" ? "불러오는 중" : i.status == "missing" ? "파일에 없는 부분입니다" : "아직 받지 않았습니다", i.status == "pending" ? "뷰어에서 이 부분을 펼치면 들어옵니다" : "") }
            else if i.group == "image" { Picture(book: book, item: i).padding(large ? 16 : 0).frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.paper).overlay { edge } }
            else {
                ZStack {
                    Color.white
                    ChapterView(book: book, item: i, page: shelf.page, columns: large ? shelf.spread : 1, zoom: large ? 1 : 0.8,
                                inset: large ? CGSize(width: 52, height: 44) : CGSize(width: 26, height: 24)) { shelf.measured($0, large: large) }
                    if large, shelf.spread == 2 { Color.black.opacity(0.12).frame(width: 1) }
                }.clipped().overlay { edge }
            }
        } else { note(book.isLive ? "아직 본문을 받지 않았습니다" : "본문이 없습니다") }
    }
    @ViewBuilder var edge: some View { if !large { Rectangle().strokeBorder(Ink.edge) } }
    func sheet(_ p: PDFPage) -> some View { PDFPageView(page: p).aspectRatio(pageSize(p), contentMode: .fit).overlay { Rectangle().strokeBorder(Ink.edge) } }
    func note(_ t: String, _ more: String = "") -> some View {
        VStack(spacing: 4) { Text(t).fontWeight(.semibold); if !more.isEmpty { Text(more).font(.system(size: 12)).foregroundStyle(Color(white: 0.4)) } }
            .foregroundStyle(Color(white: 0.1)).multilineTextAlignment(.center).padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(.white).overlay { edge }
    }
}

struct Picture: View {
    let book: Book, item: BookItem
    @State private var image: CGImage?
    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 2).resizable().interpolation(.high).aspectRatio(contentMode: .fit).frame(maxWidth: CGFloat(image.width), maxHeight: CGFloat(image.height)) }
            else { Color.clear }
        }.task(id: book.id + item.path) {
            image = nil
            let source = book.source, path = item.path
            image = await Task.detached { (try? source.data(path)).flatMap { picture(from: $0, size: 1800) } }.value
        }
    }
}

// MARK: pieces

struct Parts: View {
    let book: Book, shelf: Shelf
    var body: some View {
        let groups = shelf.groups(book), picked = shelf.pickedItem(book), nested = book.items.contains { ($0.depth ?? 0) > 0 }
        // A page between two entries is shown under the one before it, unless its own row is in sight.
        let on = groups.contains { $0.id == "unlisted" && $0.isOpen } ? picked?.path : picked.flatMap(book.entry)?.path
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if groups.isEmpty { Text("맞는 항목이 없습니다").foregroundStyle(Ink.sub).padding(.horizontal, 10).padding(.vertical, 14) }
                    ForEach(groups) { g in
                        Button { shelf.toggle(g.id) } label: {
                            HStack(spacing: 0) {
                                Image(systemName: g.isOpen ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Ink.sub).frame(width: 26, alignment: .leading)
                                Text(g.name).fontWeight(.semibold)
                                Spacer()
                                Text(g.loaded == g.total ? "\(g.total)" : "\(g.loaded) / \(g.total)").foregroundStyle(Ink.sub).monospacedDigit()
                            }.padding(.horizontal, 10).frame(height: 30)
                        }.buttonStyle(Line())
                        if g.isOpen {
                            if g.id == "document", book.chaptersShareTitles { numbers(g.rows, on) }
                            else { ForEach(g.rows) { row($0, on == $0.id, numbered: g.id == "unlisted" || g.id == "document" && !book.hasContents, nested: nested && g.id == "document").id($0.id) } }
                        }
                    }
                }.padding(.horizontal, 10).padding(.bottom, 16)
            }
            .onChange(of: on, initial: true) { _, id in if let id { scroll.scrollTo(id) } }
            .onChange(of: shelf.showsInfo) { Task { if let on { scroll.scrollTo(on) } } }     // after the list has shrunk
        }.frame(maxHeight: .infinity)
    }

    func row(_ r: Shelf.Row, _ on: Bool, numbered: Bool, nested: Bool) -> some View {
        let s = r.item.status, quiet = s == "pending" && !on, bad = !["loaded", "loading", "pending"].contains(s)
        return Button { shelf.pick(r.item) } label: {
            HStack(spacing: 0) {
                Text(numbered ? "\(r.number)" : "").font(.system(size: 12)).foregroundStyle(on ? Ink.text : Ink.sub).monospacedDigit().frame(width: 26, alignment: .leading)
                Text(r.name).fontWeight(nested && r.item.depth == 0 ? .semibold : .regular).lineLimit(1).padding(.leading, CGFloat(min(r.depth, 4)) * 14).foregroundStyle(quiet ? Ink.sub : Ink.text)
                Spacer(minLength: 8)
                Text(r.lacks > 0 ? "이미지 \(r.lacks)개 빠짐" : r.item.loaded ? sizeName(r.item.size) : r.item.place?.at.map(whereabouts) ?? stateName(r.item))
                    .fixedSize().font(.system(size: 12)).foregroundStyle(bad || r.lacks > 0 ? Ink.bad : on || s == "loading" ? Ink.text : Ink.sub).monospacedDigit()
            }.padding(.horizontal, 10).frame(height: 26)
        }.buttonStyle(Line(on: on)).accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Chapters that all carry the same title are only told apart by number.
    func numbers(_ rows: [Shelf.Row], _ on: String?) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 10), spacing: 0) {
            ForEach(rows) { r in
                Button { shelf.pick(r.item) } label: {
                    Text("\(r.number)").font(.system(size: 12)).monospacedDigit().foregroundStyle(r.item.loaded || on == r.id ? Ink.text : Ink.sub)
                        .frame(maxWidth: .infinity).frame(height: 25).overlay { if !r.item.loaded { RoundedRectangle(cornerRadius: 5).strokeBorder(Ink.line) } }
                }.buttonStyle(Line(on: on == r.id)).help("본문 \(r.number), \(stateName(r.item))").accessibilityLabel("본문 \(r.number), \(stateName(r.item))").id(r.id)
            }
        }.padding(.horizontal, 4).padding(.bottom, 8)
    }
}

/// A PDF's table of contents. A click goes to the page.
struct Contents: View {
    let book: Book, shelf: Shelf
    var body: some View {
        let list = shelf.foundChapters(book), on = shelf.chapter(book)?.id
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if list.isEmpty { Text("맞는 항목이 없습니다").foregroundStyle(Ink.sub).padding(.horizontal, 10).padding(.vertical, 14) }
                    ForEach(list) { c in
                        Button { shelf.go(to: c) } label: {
                            HStack(spacing: 8) {
                                Text(c.title).fontWeight(c.depth == 0 ? .semibold : .regular).lineLimit(1)
                                Spacer(minLength: 0)
                                if let p = c.page { Text("\(p + 1)").font(.system(size: 12)).foregroundStyle(on == c.id ? Ink.text : Ink.sub).monospacedDigit() }
                            }.padding(.leading, 10 + CGFloat(min(c.depth, 4)) * 14).padding(.trailing, 10).frame(height: c.depth == 0 ? 30 : 26)
                        }.buttonStyle(Line(on: on == c.id)).disabled(c.page == nil).help(c.title).accessibilityAddTraits(on == c.id ? .isSelected : []).id(c.id)
                    }
                }.padding(.horizontal, 10).padding(.bottom, 16)
            }.onChange(of: on, initial: true) { _, id in if let id { scroll.scrollTo(id) } }
        }.frame(maxHeight: .infinity)
    }
}

func whereabouts(_ at: Double) -> String { "\(Int((at * 100).rounded()))% 지점" }

struct Info: View {
    let book: Book, item: BookItem
    @State private var copied = false
    var body: some View {
        let name = item.group == "document" ? book.pageName(item) : book.name(of: item)
        let rows = [("상태", stateName(item)), ("파일", item.path), ("형식", item.media_type ?? "확인 불가")]
            + (item.place.map { p in [("위치", (book.chapters.first { $0.path == p.chapter }.map(book.pageName) ?? "") + (p.at.map { ", " + whereabouts($0) } ?? ""))] } ?? []) + (item.size.map { [("크기", sizeName($0))] } ?? []) + (item.order.map { [("순서", "\($0)번째")] } ?? [])
        VStack(alignment: .leading, spacing: 8) {
            Rectangle().fill(Ink.line).frame(height: 1).padding(.horizontal, -20)
            HStack {
                Text(name).fontWeight(.semibold).lineLimit(1); Spacer()
                Button(copied ? "복사됨" : "복사") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(([name] + rows.map { "\($0.0): \($0.1)" }).joined(separator: "\n"), forType: .string)
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(1.2)); copied = false }
                }.buttonStyle(Quiet(padding: 8)).font(.system(size: 12)).padding(.trailing, -8)
            }
            Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 3) {
                ForEach(rows, id: \.0) { k, v in GridRow { Text(k).foregroundStyle(Ink.sub); Text(v).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) } }
            }.font(.system(size: 12))
        }.padding(.horizontal, 20).padding(.bottom, 16)
    }
}

// MARK: enlarged

struct Large: View {
    let book: Book, shelf: Shelf, room: CGSize
    var body: some View {
        let w = min(940, room.width - 48), h = min(720, room.height - 40)
        ZStack {
            Color.black.opacity(0.42).contentShape(.rect).onTapGesture { shelf.setLarge(false) }
            VStack(spacing: 0) {
                HStack {
                    Text(book.title).fontWeight(.semibold).lineLimit(1); Spacer()
                    Button { shelf.setLarge(false) } label: { Image(systemName: "xmark").font(.system(size: 12, weight: .medium)) }.buttonStyle(Quiet(padding: 0)).accessibilityLabel("닫기")
                }.padding(.leading, 20).padding(.trailing, 8).frame(height: 44)
                Rectangle().fill(Ink.line).frame(height: 1)
                Leaf(book: book, shelf: shelf, large: true).frame(maxHeight: .infinity)
                Rectangle().fill(Ink.line).frame(height: 1)
                HStack { Arrow(-1, book, shelf); Spacer(); Text(shelf.caption(book)).lineLimit(1).monospacedDigit(); Spacer(); Arrow(1, book, shelf) }.padding(.horizontal, 14).frame(height: 46)
            }.frame(width: w, height: h).background(Ink.pane).clipShape(.rect(cornerRadius: 10)).overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.fieldLine) }
        }.onChange(of: w > 720, initial: true) { _, wide in shelf.spread = wide ? 2 : 1 }
    }
}
