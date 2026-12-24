import PDFKit
import SwiftUI

/// What the window asks the system to do.
@MainActor public struct Actions {
    public var open: (URL) -> Void, reveal: (URL) -> Void
    public var openEpub: () -> Void, openCapture: () -> Void
    public var changeOutput: () -> Void, changeCaptures: () -> Void
    public var share: ([Book]) -> Void, drop: ([URL]) -> Void, remove: ([Book]) -> Void
    public init(open: @escaping (URL) -> Void, reveal: @escaping (URL) -> Void, openEpub: @escaping () -> Void, openCapture: @escaping () -> Void,
                changeOutput: @escaping () -> Void, changeCaptures: @escaping () -> Void, share: @escaping ([Book]) -> Void, drop: @escaping ([URL]) -> Void,
                remove: @escaping ([Book]) -> Void) {
        self.open = open; self.reveal = reveal; self.openEpub = openEpub; self.openCapture = openCapture
        self.changeOutput = changeOutput; self.changeCaptures = changeCaptures; self.share = share; self.drop = drop; self.remove = remove
    }
}

let barHeight: CGFloat = 52

public struct MainView: View {
    @Bindable var model: AppModel
    @Bindable var shelf: Shelf
    let act: Actions
    /// Files that can be opened are being held over the window.
    @State private var isDropTarget = false
    public init(model: AppModel, shelf: Shelf, act: Actions) { self.model = model; self.shelf = shelf; self.act = act }

    public var body: some View {
        GeometryReader { g in
            let narrow = g.size.width < 980
            HStack(spacing: 0) {
                Sidebar(model: model, shelf: shelf).frame(width: narrow ? 184 : 208)
                Rectangle().fill(Ink.line).frame(width: 1)
                VStack(spacing: 0) {
                    TopBar(model: model, shelf: shelf, act: act)
                    Rectangle().fill(Ink.line).frame(height: 1)
                    HStack(spacing: 0) {
                        Shelves(model: model, shelf: shelf, act: act, pad: narrow ? 20 : 28)
                        if shelf.showsPane, let b = shelf.current {
                            Rectangle().fill(Ink.line).frame(width: 1)
                            Pane(book: b, model: model, shelf: shelf, act: act).frame(width: narrow ? 316 : 364)
                        }
                    }
                }
            }
            .overlay {
                if shelf.isLarge, let b = shelf.current { Large(book: b, shelf: shelf, room: g.size) }
            }
            .overlay { if isDropTarget { RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.text, lineWidth: 3).allowsHitTesting(false) } }
            .overlay { DropArea(over: { isDropTarget = $0 }, drop: act.drop).accessibilityHidden(true) }
        }
        .font(.system(size: 13)).foregroundStyle(Ink.text).background(Ink.page)
        .ignoresSafeArea()
        .alert("작업을 마치지 못했습니다", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })) {
            Button("확인") {}
        } message: { Text(model.problem ?? "") }
    }
}

// MARK: left

struct Sidebar: View {
    let model: AppModel, shelf: Shelf
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: barHeight)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    head("서가")
                    let all = shelf.books, pdfs = all.count { $0.kind == .pdf }
                    row("전체", all.count, .all); row("EPUB", all.count - pdfs, .epub); row("PDF", pdfs, .pdf)
                    if model.link == .on || model.link == .stopping { gathering.padding(.top, 22) }
                }.padding(.horizontal, 10).padding(.top, 4)
            }
            Rectangle().fill(Ink.line).frame(height: 1)
            foot.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 14)
        }.background(Ink.side)
    }

    func head(_ t: String) -> some View { Text(t).font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.sub).padding(.horizontal, 10).padding(.bottom, 4) }

    func row(_ name: String, _ count: Int, _ f: Shelf.Filter) -> some View {
        Button { shelf.show(f) } label: {
            HStack { Text(name); Spacer(); Text("\(count)").foregroundStyle(Ink.sub).monospacedDigit() }.padding(.horizontal, 10).frame(height: 28)
        }.buttonStyle(Line(on: shelf.shownFilter == f, radius: 6, hover: Ink.hover)).accessibilityAddTraits(shelf.shownFilter == f ? .isSelected : [])
    }

    @ViewBuilder var gathering: some View {
        VStack(alignment: .leading, spacing: 0) {
            head("모으는 책")
            if model.mixedBooks || model.liveDone { NextBook(model: model).buttonStyle(Bordered()).foregroundStyle(Ink.sub).padding(.horizontal, 10).padding(.top, 2) }
            else if let b = model.live {
                Button { shelf.show(.live) } label: {
                    HStack(spacing: 10) {
                        if let c = b.cover { CoverImage(image: c, loaded: b.progress).frame(width: 26).border(Ink.edge) }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(b.title).lineLimit(2)
                            if !model.epub { Text("EPUB 감지 꺼짐").font(.system(size: 12)).foregroundStyle(Ink.sub) }
                        }
                        Spacer(minLength: 0)
                    }.padding(.horizontal, 10).padding(.vertical, 6)
                }.buttonStyle(Line(on: shelf.shownFilter == .live, radius: 6))
            } else { Text("책 기다리는 중").foregroundStyle(Ink.sub).padding(.horizontal, 10).padding(.vertical, 4) }
        }
    }

    var foot: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(model.linkText).foregroundStyle(model.isFailed ? Ink.bad : Ink.text)
                Spacer()
                switch model.link {
                case .on: Button("연결 끊기") { model.disconnect() }.buttonStyle(Quiet(color: Ink.sub)).padding(.trailing, -10)
                case .connecting: Button("취소") { model.disconnect() }.buttonStyle(Quiet(color: Ink.sub)).padding(.trailing, -10)
                default: EmptyView()
                }
            }.frame(height: 28)
            if case .failed(let why) = model.link {
                Text(why).font(.system(size: 12)).foregroundStyle(Ink.sub).fixedSize(horizontal: false, vertical: true).padding(.bottom, 4)
            }
            if model.link == .off || model.isFailed {
                Button(model.isFailed ? "다시 연결" : "뷰어 연결") { model.connect() }.buttonStyle(Bordered(main: true, wide: true)).padding(.top, 6).padding(.bottom, 8)
            }
            Switches(model: model).padding(.top, 5)
            if model.noticesOff { NoticesOff(model: model).buttonStyle(Quiet(color: Ink.text)).padding(.trailing, -10).padding(.top, 5) }
        }
    }
}

extension Book { var progress: Double { items.isEmpty ? 1 : Double(loadedCount) / Double(items.count) } }

// MARK: top

struct TopBar: View {
    let model: AppModel
    @Bindable var shelf: Shelf
    let act: Actions
    var body: some View {
        HStack(spacing: 2) {
            Text(!shelf.marked.isEmpty ? "\(shelf.chosen.count)권 선택됨" : ["전체", "EPUB", "PDF", "모으는 책"][[Shelf.Filter.all, .epub, .pdf, .live].firstIndex(of: shelf.shownFilter)!])
                .font(.system(size: 15, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 12)
            if let w = model.working { ProgressView().controlSize(.small); Text(w).foregroundStyle(Ink.sub).padding(.horizontal, 6).lineLimit(1) }
            Menu {
                Picker("정렬 기준", selection: Binding(get: { shelf.sort }, set: { shelf.arrange(by: $0) })) {
                    Text("저장한 날").tag(Shelf.Sort.date); Text("제목").tag(Shelf.Sort.title); Text("저자").tag(Shelf.Sort.author)
                }
                Picker("순서", selection: Binding(get: { shelf.isReversed }, set: { shelf.arrange(reversed: $0) })) {
                    Text(shelf.sort == .date ? "최근 것부터" : "가나다순").tag(false); Text(shelf.sort == .date ? "오래된 것부터" : "가나다 역순").tag(true)
                }
            } label: { arrow("정렬") }
                .pickerStyle(.inline).menuStyle(.button).menuIndicator(.hidden).buttonStyle(Quiet()).fixedSize().disabled(shelf.shownFilter == .live)
            Menu {
                Button("EPUB 파일 열기…", action: act.openEpub)
                Button("수집 폴더 열기…", action: act.openCapture).disabled(model.working != nil)
            } label: { arrow("기존 데이터 열기") }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(Quiet()).fixedSize()
            Button { shelf.showsFolders.toggle() } label: { arrow("폴더") }.buttonStyle(Quiet(on: shelf.showsFolders))
                .popover(isPresented: $shelf.showsFolders, arrowEdge: .bottom) { Folders(model: model, act: act) }
            Button { shelf.showsLog.toggle() } label: { arrow("작업 기록") }.buttonStyle(Quiet(on: shelf.showsLog))
                .popover(isPresented: $shelf.showsLog, arrowEdge: .bottom) { LogList(model: model, shelf: shelf) }
            Button { act.share(shelf.chosen) } label: { Image(systemName: "square.and.arrow.up") }.buttonStyle(Quiet()).disabled(shelf.chosen.isEmpty)
                .help("선택한 책 공유 (⌘을 누른 채 표지를 누르면 여러 권을 고릅니다)").accessibilityLabel("공유")
            Button { act.remove(shelf.removable) } label: { Image(systemName: "trash") }.buttonStyle(Quiet()).disabled(shelf.removable.isEmpty || shelf.isLarge)
                .help("선택한 책을 휴지통으로 이동 (⌘⌫ 또는 ⌘D)").accessibilityLabel("휴지통으로 이동")
            Button { shelf.togglePane() } label: { Image(systemName: "sidebar.right") }
                .buttonStyle(Quiet(on: shelf.showsPane && shelf.current != nil)).help("책 정보").accessibilityLabel("책 정보")
        }.padding(.leading, 28).padding(.trailing, 14).frame(height: barHeight)
    }
    func arrow(_ t: String) -> some View { HStack(spacing: 5) { Text(t); Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)) }.fixedSize() }
}

struct Folders: View {
    let model: AppModel, act: Actions
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            part("저장 폴더", model.output, act.changeOutput)
            Divider().padding(.vertical, 16)
            part("수집 폴더", model.captures, act.changeCaptures)
            if !model.canChangeFolders { Text("폴더는 뷰어 연결을 끊은 뒤에 바꿀 수 있습니다.").font(.system(size: 12)).foregroundStyle(Ink.sub).padding(.top, 14) }
        }.padding(18).frame(width: 380).font(.system(size: 13)).foregroundStyle(Ink.text)
    }
    func part(_ name: String, _ url: URL, _ change: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).fontWeight(.semibold)
            Text(url.path).font(.system(size: 12)).foregroundStyle(Ink.sub).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            HStack { Button("변경…", action: change).disabled(!model.canChangeFolders); Button("열기") { act.open(url) } }.buttonStyle(Bordered()).padding(.top, 8)
        }
    }
}

struct LogList: View {
    let model: AppModel
    @Bindable var shelf: Shelf
    var body: some View {
        let lines = model.log.filter { (shelf.logFeature.isEmpty || $0.feature == shelf.logFeature) && (!shelf.logWarningsOnly || $0.isWarning) }
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach([("전체", ""), ("연결", "CORE"), ("EPUB", "EPUB"), ("PDF", "PDF")], id: \.1) { name, key in
                    Button(name) { shelf.logFeature = key }.buttonStyle(Quiet(on: shelf.logFeature == key))
                }
                Spacer()
                Check("경고만", $shelf.logWarningsOnly).padding(.trailing, 6)
            }.padding(8)
            Divider()
            if lines.isEmpty { Text("기록 없음").foregroundStyle(Ink.sub).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(lines.reversed()) { l in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(l.time).foregroundStyle(Ink.sub).monospacedDigit()
                                Text(l.message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }.font(.system(size: 12))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18).padding(.vertical, 12)
                }
            }
        }.frame(width: 460, height: 340).font(.system(size: 13)).foregroundStyle(Ink.text)
    }
}

// MARK: covers

struct Shelves: View {
    let model: AppModel, shelf: Shelf, act: Actions, pad: CGFloat
    private let gap: CGFloat = 32, least: CGFloat = 148
    var body: some View {
        GeometryReader { g in
            let books = shelf.visible, single = shelf.shownFilter == .live
            let n = max(g.size.width >= 280 ? 2 : 1, Int((g.size.width - 2 * pad + gap) / (least + gap)))   // never one giant cover
            if single, let b = books.first {
                VStack(spacing: 14) {
                    cover(b).frame(maxWidth: 300, maxHeight: max(120, g.size.height - 120))
                    VStack(spacing: 2) { Text(b.title).font(.system(size: 15, weight: .medium)); Text(shelf.line(for: b)).monospacedDigit() }.lineLimit(1)
                }.padding(pad).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if books.isEmpty {
                VStack(spacing: 4) {
                    Text(shelf.shownFilter == .all ? "아직 저장한 책이 없습니다" : "이 형식으로 저장한 책이 없습니다").fontWeight(.medium)
                    Text("뷰어를 연결하고 책을 열면 여기에 저장됩니다").foregroundStyle(Ink.sub)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: gap, alignment: .top), count: n), spacing: 30) {
                            ForEach(books) { tile($0) }
                        }.padding(.horizontal, pad).padding(.top, 26).padding(.bottom, 32)
                    }
                    .onChange(of: shelf.selected) { _, id in if let id { withAnimation(.easeOut(duration: 0.15)) { scroll.scrollTo(id) } } }
                    .onChange(of: n, initial: true) { shelf.columns = n }
                }
            }
        }
    }

    func tile(_ b: Book) -> some View {
        let on = shelf.isChosen(b), new = model.arrived.contains(b.id), short = !b.lacks.isEmpty && shelf.sort != .author
        let click = { (k: NSEvent.ModifierFlags) in shelf.click(b, adding: k.contains(.command), through: k.contains(.shift)) }
        return Button { click(NSEvent.modifierFlags.union(NSApp.currentEvent?.modifierFlags ?? [])) } label: {
            VStack(alignment: .leading, spacing: 0) {
                Ink.paper.aspectRatio(coverShape, contentMode: .fit)
                    .overlay {
                        if let c = b.cover { CoverImage(image: c, loaded: b.filled, mode: .fill) }
                        else { blank(b) }
                    }
                    .overlay(alignment: .topLeading) { if new { NewBand() } }.clipped()
                    .overlay { Rectangle().strokeBorder(Ink.edge) }
                    .overlay { if on { Rectangle().strokeBorder(Ink.text, lineWidth: 2).padding(-5) } }
                    .padding(.bottom, 12)
                Text(b.title).fontWeight(.medium).lineLimit(1)
                Text(shelf.line(for: b)).font(.system(size: 12, weight: b.isLive || short ? .medium : .regular)).foregroundStyle(b.isLive || short ? Ink.text : Ink.sub).monospacedDigit().lineLimit(1).padding(.top, 1)
            }.contentShape(.rect)
        }
        .buttonStyle(.plain)
        .overlay { DragArea(books: { shelf.along(b) }, click: click) { model.problem = "끌어 놓을 파일을 준비하지 못했습니다: \($0.localizedDescription)" }.accessibilityHidden(true) }
        .id(b.id).help(b.title)
        .accessibilityLabel("\(new ? "새 책, " : "")\(b.title), \(b.kind.rawValue), \(shelf.line(for: b))").accessibilityAddTraits(on ? .isSelected : [])
        .contextMenu {
            if let u = b.url {
                Button("열기") { act.open(u) }; Button("Finder에서 보기") { act.reveal(u) }
                let all = shelf.along(b)
                Button(all.count > 1 ? "\(all.count)권 공유…" : "공유…") { act.share(all) }
            }
            if !b.isLive, b.capture != nil { Button(b.url == nil ? "EPUB 만들기" : "EPUB 다시 만들기") { model.rebuild(b) { shelf.reveal($0) } }.disabled(model.working != nil) }
            if b.kind == .epub, b.url != nil { Button("PDF 만들기") { model.makePDF(b) { shelf.reveal($0) } }.disabled(model.working != nil) }
            let gone = shelf.removable(with: b)
            if !gone.isEmpty {
                Divider()
                Button(!model.files.contains { $0.id == b.id } ? "책장에서 빼기" : gone.count > 1 ? "\(gone.count)권 휴지통으로 이동" : "휴지통으로 이동") { act.remove(gone) }
            }
        }
    }

    @ViewBuilder func cover(_ b: Book) -> some View {
        if let c = b.cover { CoverImage(image: c, loaded: b.filled).overlay { Rectangle().strokeBorder(Ink.edge) } }
        else { blank(b).background(Ink.paper).overlay { Rectangle().strokeBorder(Ink.edge) }.aspectRatio(coverShape, contentMode: .fit) }
    }
    /// Stands in for a cover that has not come or does not exist.
    func blank(_ b: Book) -> some View {
        VStack(alignment: .leading) {
            Text(b.title).font(.system(size: 17, weight: .semibold)).lineLimit(5)
            Spacer(minLength: 0)
            Text(b.kind.rawValue).font(.system(size: 12))
        }.multilineTextAlignment(.leading).padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}
