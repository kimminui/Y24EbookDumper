import AppKit
import SwiftUI

/// Lies over a cover so that it can be dragged out of the window as a file, the way Finder does it. SwiftUI's own drag
/// carries one file only and a button swallows it, so the left mouse button is handled here: a press that does not move is still a click.
struct DragArea: NSViewRepresentable {
    let books: () -> [Book], click: (NSEvent.ModifierFlags) -> Void, failed: (Error) -> Void

    final class Area: NSView, NSDraggingSource {
        var books: () -> [Book] = { [] }, click: (NSEvent.ModifierFlags) -> Void = { _ in }, failed: (Error) -> Void = { _ in }
        private var press: NSEvent?

        /// Everything but a plain left press, such as the context menu, belongs to the views below.
        override func hitTest(_ p: NSPoint) -> NSView? {
            guard let e = NSApp.currentEvent, e.type == .leftMouseDown, !e.modifierFlags.contains(.control) else { return nil }
            return super.hitTest(p)
        }
        override var mouseDownCanMoveWindow: Bool { false }
        // A book can be taken from a window in the background without bringing it in front of where it should go.
        override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
        override func shouldDelayWindowOrdering(for e: NSEvent) -> Bool { true }

        override func mouseDown(with e: NSEvent) { press = e }
        override func mouseUp(with e: NSEvent) {
            guard let press else { return }
            self.press = nil
            if window?.isKeyWindow == false { NSApp.activate(); window?.makeKeyAndOrderFront(nil) }       // the ordering put off above
            guard bounds.contains(convert(e.locationInWindow, from: nil)) else { return }
            window?.makeFirstResponder(nil)         // out of a search field, so that the keys work the book again
            click(press.modifierFlags)
        }
        override func mouseDragged(with e: NSEvent) {
            guard let press, hypot(e.locationInWindow.x - press.locationInWindow.x, e.locationInWindow.y - press.locationInWindow.y) >= 4 else { return }
            self.press = nil
            let taken = books()
            guard !taken.isEmpty else { return }
            do {
                let at = convert(press.locationInWindow, from: nil)
                let items = zip(try shareFiles(taken), taken).map { url, book in
                    let item = NSDraggingItem(pasteboardWriter: url as NSURL), image = dragImage(book)
                    item.setDraggingFrame(NSRect(x: at.x - image.size.width / 2, y: at.y - image.size.height / 2, width: image.size.width, height: image.size.height), contents: image)
                    return item
                }
                beginDraggingSession(with: items, event: press, source: self).draggingFormation = .pile
            } catch { failed(error) }
        }
        /// Only ever a copy: Finder would otherwise move the file off the shelf. Inside the app there is nowhere to drop it.
        func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation { c == .outsideApplication ? .copy : [] }
        func ignoreModifierKeys(for s: NSDraggingSession) -> Bool { true }
    }
    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ v: Area, context: Context) { v.books = books; v.click = click; v.failed = failed }
}

/// The cover as it looks on the shelf, small enough to see where it is going; without one, the file's icon.
@MainActor func dragImage(_ b: Book) -> NSImage {
    guard let c = b.cover else {
        let icon = b.url.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSImage()
        icon.size = NSSize(width: 64, height: 64); return icon
    }
    return NSImage(size: NSSize(width: 84, height: 84 / coverShape), flipped: false) { r in
        let k = max(r.width / CGFloat(c.width), r.height / CGFloat(c.height)), w = CGFloat(c.width) * k, h = CGFloat(c.height) * k
        NSBezierPath(rect: r).addClip()
        NSGraphicsContext.current?.imageInterpolation = .high
        NSGraphicsContext.current?.cgContext.draw(c, in: CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h))
        NSColor.black.withAlphaComponent(0.16).setStroke(); NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5)).stroke()
        return true
    }
}

/// Lies over the whole window and takes what the Dock icon takes: EPUB files and capture folders. Clicks pass through.
struct DropArea: NSViewRepresentable {
    let over: (Bool) -> Void, drop: ([URL]) -> Void

    final class Area: NSView {
        var over: (Bool) -> Void = { _ in }, drop: ([URL]) -> Void = { _ in }
        private var accepts = false
        override init(frame: NSRect) { super.init(frame: frame); registerForDraggedTypes([.fileURL]) }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ p: NSPoint) -> NSView? { nil }

        private func files(_ i: any NSDraggingInfo) -> [URL] {
            guard i.draggingSourceOperationMask.contains(.copy) else { return [] }        // a book from this very shelf
            return openable(i.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
        }
        override func draggingEntered(_ i: any NSDraggingInfo) -> NSDragOperation { accepts = !files(i).isEmpty; over(accepts); return draggingUpdated(i) }
        override func draggingUpdated(_ i: any NSDraggingInfo) -> NSDragOperation { accepts ? .copy : [] }
        override func draggingExited(_ i: (any NSDraggingInfo)?) { over(false) }
        override func draggingEnded(_ i: any NSDraggingInfo) { over(false) }
        override func performDragOperation(_ i: any NSDraggingInfo) -> Bool {
            let urls = files(i)
            Task { drop(urls) }                    // Finder waits for the drop to end; reading a large book takes a while
            return !urls.isEmpty
        }
    }
    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ v: Area, context: Context) { v.over = over; v.drop = drop }
}

public func isFolder(_ u: URL) -> Bool { (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? u.hasDirectoryPath }
func openable(_ urls: [URL]) -> [URL] { urls.filter { isFolder($0) || $0.pathExtension.lowercased() == "epub" } }
