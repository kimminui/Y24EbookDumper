import AppKit
import SwiftUI

/// Turns wheel and trackpad movement into page turns.
struct Wheel {
    enum Phase { case none, began, moved, ended }
    private var sum = 0.0, way = 0.0, turned = false, last = -10.0

    /// Returns 1 for the next page, -1 for the one before, 0 for nothing yet. Distances are as macOS gives them: negative is onward.
    mutating func feed(dx: Double, dy: Double, precise: Bool, phase: Phase, coasting: Bool = false, at time: Double) -> Int {
        if coasting { return 0 }                                  // the glide after the fingers left must not turn more pages
        if phase == .began || (phase == .none && time - last > 0.25) { sum = 0; turned = false }
        if phase == .ended { sum = 0; turned = false; last = time; return 0 }
        let d = abs(dx) > abs(dy) ? dx : dy
        guard d != 0 else { return 0 }
        if !precise {                                             // a notched wheel: a page for each notch, at a readable pace
            guard time - last >= 0.09 else { return 0 }
            last = time; return d < 0 ? 1 : -1
        }
        last = time
        if way * d < 0 { sum = 0; turned = false }                // changed direction
        way = d
        sum += d
        guard abs(sum) >= (turned ? 160 : 24) else { return 0 }   // a short swipe is one page, a long one goes on
        sum = 0; turned = true
        return d < 0 ? 1 : -1
    }
}

/// Lies over a page and hands scrolling on it to `turn`. Clicks pass through.
struct WheelArea: NSViewRepresentable {
    let isOn: Bool, turn: (Int) -> Void

    final class Area: NSView {
        var isOn = false, turn: (Int) -> Void = { _ in }
        private var wheel = Wheel(), monitor: Any?
        override func hitTest(_ p: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stop() }
            else if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
                    nonisolated(unsafe) let e = e
                    return MainActor.assumeIsolated { self?.takes(e) ?? false } ? nil : e
                }
            }
        }
        func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
        private func takes(_ e: NSEvent) -> Bool {
            guard isOn, let window, e.window === window, window.attachedSheet == nil, bounds.contains(convert(e.locationInWindow, from: nil)) else { return false }
            let phase: Wheel.Phase = e.phase.contains(.began) ? .began : !e.phase.isDisjoint(with: [.ended, .cancelled]) ? .ended : e.phase.isEmpty ? .none : .moved
            let d = wheel.feed(dx: e.scrollingDeltaX, dy: e.scrollingDeltaY, precise: e.hasPreciseScrollingDeltas, phase: phase, coasting: !e.momentumPhase.isEmpty, at: e.timestamp)
            if d != 0 { turn(d) }
            return true
        }
    }
    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ v: Area, context: Context) { v.isOn = isOn; v.turn = turn }
    static func dismantleNSView(_ v: Area, coordinator: ()) { v.stop() }
}
