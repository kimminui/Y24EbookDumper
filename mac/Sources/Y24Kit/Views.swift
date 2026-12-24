import SwiftUI

struct NoticesOff: View {
    let model: AppModel
    var body: some View {
        if model.noticesOff {
            HStack {
                Text("알림이 꺼져 있습니다").foregroundStyle(.secondary)
                Spacer()
                Button("켜기…") { Notifier.openSettings() }
            }
        }
    }
}

struct Switches: View {
    let model: AppModel
    var body: some View {
        VStack(spacing: 8) {
            row("EPUB 감지", Binding(get: { model.epub }, set: { model.setFeatures(epub: $0) }))
            row("PDF 감지", Binding(get: { model.pdf }, set: { model.setFeatures(pdf: $0) }))
        }
    }
    func row(_ name: String, _ on: Binding<Bool>) -> some View {
        HStack { Text(name); Spacer(); Toggle(name, isOn: on).labelsHidden().toggleStyle(.switch).controlSize(.small).tint(.secondary) }
    }
}

struct LinkRow: View {
    let model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(model.linkText)
                Spacer()
                switch model.link {
                case .on: Button("연결 끊기") { model.disconnect() }.buttonStyle(.borderless).foregroundStyle(.secondary)
                case .connecting, .stopping: ProgressView().controlSize(.small)
                case .off: Button("뷰어 연결") { model.connect() }
                case .failed: Button("다시 연결") { model.connect() }
                }
            }.frame(height: 24)
            if case .failed(let why) = model.link {
                Text(why).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The book being gathered, for the menu bar panel.
struct BookRow: View {
    let model: AppModel
    let show: (String) -> Void
    var body: some View {
        if model.mixedBooks || (model.liveDone && model.link == .on) { NextBook(model: model) }
        else if model.isGathering, let g = model.gathering {
            Button { show("live") } label: {
                HStack(alignment: .top, spacing: 12) {
                    Group {
                        if let c = model.cover { CoverImage(image: c, loaded: 1) }
                        else { Rectangle().fill(.quaternary).aspectRatio(0.68, contentMode: .fit) }
                    }.frame(width: 46).border(.separator)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(g.title).fontWeight(.semibold).lineLimit(2)
                        // Without the book's own list the total is unknown, so no fraction is claimed.
                        Text(!model.epub ? "EPUB 감지가 꺼져 있습니다" : g.chapterTotal.map { "본문 \($0)장 중 \(g.chapters)장" } ?? "본문 \(g.chapters)장 받음").foregroundStyle(.secondary)
                        if !g.marks.isEmpty { Marks(marks: g.marks).frame(height: 6) }
                        Text(g.itemTotal.map { "이미지 등 전체 \($0)개 중 \(g.items)개" } ?? "이미지 등 전체 \(g.items)개 받음").foregroundStyle(.secondary)
                    }.font(.callout).monospacedDigit()
                }.contentShape(.rect)
            }.buttonStyle(.plain)
        } else {
            Text(model.link == .on ? "책 기다리는 중" : "연결하면 감지를 시작합니다").foregroundStyle(.secondary)
        }
    }
}

/// The core keeps one book per connection, so the next one needs a fresh start.
struct NextBook: View {
    let model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.mixedBooks ? "다른 책이 함께 들어와 저장을 멈췄습니다. 새로 시작한 뒤 책을 다시 열어 주세요."
                 : "\(model.live?.title ?? "책") 저장을 마쳤습니다. 다른 EPUB은 새로 시작한 뒤 열어 주세요.")
                .fixedSize(horizontal: false, vertical: true)
            Button("새로 시작") { model.nextBook() }
        }
    }
}

/// One mark per chapter while they fit; a plain bar for books with many chapters.
struct Marks: View {
    let marks: [Bool]
    var body: some View {
        Canvas { c, size in
            let n = marks.count, gap: CGFloat = size.width / CGFloat(n) >= 5 ? 2 : 0
            let w = (size.width - gap * CGFloat(n - 1)) / CGFloat(n)
            var i = 0
            while i < n {
                var end = i + 1                    // without gaps, equal neighbours are one piece
                if gap == 0 { while end < n, marks[end] == marks[i] { end += 1 } }
                let x = CGFloat(i) * (w + gap)
                c.fill(Path(CGRect(x: x, y: 0, width: CGFloat(end - i) * (w + gap) - gap, height: size.height)),
                       with: marks[i] ? .style(.primary) : .style(.quaternary))
                i = end
            }
        }.accessibilityLabel("받은 장 \(marks.filter { $0 }.count) / \(marks.count)")
    }
}

public struct PanelView: View {
    let model: AppModel
    let open: () -> Void, show: (String) -> Void, quit: () -> Void
    public init(model: AppModel, open: @escaping () -> Void, show: @escaping (String) -> Void, quit: @escaping () -> Void) {
        self.model = model; self.open = open; self.show = show; self.quit = quit
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LinkRow(model: model)
            Switches(model: model)
            NoticesOff(model: model)
            Divider()
            BookRow(model: model, show: show)
            Divider()
            HStack { Button("창 열기", action: open); Spacer(); Button("종료", action: quit).buttonStyle(.borderless).foregroundStyle(.secondary) }
        }.padding(16).frame(width: 300).background(Color(nsColor: .windowBackgroundColor))
    }
}
