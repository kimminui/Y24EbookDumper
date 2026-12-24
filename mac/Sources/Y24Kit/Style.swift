import SwiftUI

/// The greys of the window. Colour is left to the covers.
enum Ink {
    static let side = c(0xeeeeec, 0x28282a), page = c(0xffffff, 0x1b1b1c), pane = c(0xf7f7f6, 0x222223)
    static let line = c(0xdcdcda, 0x3a3a3c), text = c(0x1c1c1e, 0xeeeeef), sub = c(0x626266, 0xa4a4a9)
    static let pick = c(0xdcdcd9, 0x424245), hover = c(0xe9e9e7, 0x343436)
    static let field = c(0xffffff, 0x1b1b1c), fieldLine = c(0xc9c9c6, 0x4c4c4f)
    static let fill = c(0x1c1c1e, 0xe9e9ea), onFill = c(0xffffff, 0x1b1b1c)
    static let bad = c(0xb3261e, 0xff8a80), paper = c(0xe5e5e4, 0x38383a)
    static let edge = Color(nsColor: NSColor(name: nil) { dark($0) ? .white.withAlphaComponent(0.14) : .black.withAlphaComponent(0.16) })

    private static func dark(_ a: NSAppearance) -> Bool { a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    private static func c(_ light: Int, _ night: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { a in
            let v = dark(a) ? night : light
            return NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        })
    }
}

/// A bordered button; `main` is the one filled button of a view.
struct Bordered: ButtonStyle {
    var main = false, wide = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View {
        c.label.lineLimit(1).padding(.horizontal, 12).frame(maxWidth: wide ? .infinity : nil).frame(height: 28)
            .foregroundStyle(main ? Ink.onFill : Ink.text)
            .background(main ? Ink.fill : c.isPressed ? Ink.pick : Ink.field, in: .rect(cornerRadius: 6))
            .overlay { if !main { RoundedRectangle(cornerRadius: 6).strokeBorder(Ink.fieldLine) } }
            .opacity(!enabled ? 0.4 : main && c.isPressed ? 0.8 : 1).contentShape(.rect)
    }
}

/// Text or an icon that shows its shape only under the pointer.
struct Quiet: ButtonStyle {
    var on = false, color = Ink.text, padding: CGFloat = 10
    func makeBody(configuration c: Configuration) -> some View { Face(style: self, c: c) }
    struct Face: View {
        let style: Quiet, c: Configuration
        @State private var over = false
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            c.label.lineLimit(1).foregroundStyle(style.on ? Ink.text : style.color).padding(.horizontal, style.padding).frame(minWidth: 28).frame(height: 28)
                .background(style.on || c.isPressed ? Ink.pick : over && enabled ? Ink.hover : .clear, in: .rect(cornerRadius: 6))
                .opacity(enabled ? 1 : 0.3).contentShape(.rect).onHover { over = $0 }
        }
    }
}

/// A full-width line in a list.
struct Line: ButtonStyle {
    var on = false, radius: CGFloat = 5, hover = Ink.hover
    func makeBody(configuration c: Configuration) -> some View { Face(style: self, c: c) }
    struct Face: View {
        let style: Line, c: Configuration
        @State private var over = false
        var body: some View {
            c.label.background(style.on || c.isPressed ? Ink.pick : over ? style.hover : .clear, in: .rect(cornerRadius: style.radius))
                .contentShape(.rect).onHover { over = $0 }
        }
    }
}

/// A band across the upper left corner of a cover, for a book that came in since the app started.
struct NewBand: View {
    var body: some View {
        Text("NEW").font(.system(size: 9.5, weight: .bold)).tracking(1.2).foregroundStyle(.white)
            .frame(width: 100, height: 16).background(Color(red: 0.70, green: 0.15, blue: 0.12))
            .rotationEffect(.degrees(-45)).offset(x: -29, y: 13)      // its middle lies 21 points in from both edges
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct Check: View {
    let title: String
    @Binding var on: Bool
    init(_ title: String, _ on: Binding<Bool>) { self.title = title; _on = on }
    var body: some View { Toggle(title, isOn: $on).toggleStyle(.checkbox).tint(Ink.sub).lineLimit(1).fixedSize() }
}

/// On the shelf every cover fills this shape. It is enlarged in its own proportions, never stretched; what juts out is cut off.
let coverShape: CGFloat = 0.7

/// A cover whose colour rises from the bottom as the book comes in.
struct CoverImage: View {
    let image: CGImage, loaded: Double
    var mode = ContentMode.fit
    var body: some View {
        let picture = Image(decorative: image, scale: 1).resizable().interpolation(.high)
        Group {
            if loaded >= 1 { picture }
            else {
                ZStack {
                    Ink.paper
                    picture.grayscale(1).opacity(0.3)
                    picture.mask { GeometryReader { g in Rectangle().frame(height: g.size.height * loaded).frame(maxHeight: .infinity, alignment: .bottom) } }
                }
            }
        }.aspectRatio(CGFloat(image.width) / CGFloat(max(1, image.height)), contentMode: mode)
    }
}
