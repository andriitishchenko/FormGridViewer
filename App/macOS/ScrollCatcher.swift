import AppKit
import SwiftUI

/// Tells about scrolling and pinching over its area, which SwiftUI gestures do not report on a Mac.
struct ScrollCatcher: NSViewRepresentable {
    enum Move {
        case pan(CGSize)
        case magnify(Double, at: CGPoint)
    }

    /// Returns whether the move was used.
    let onMove: @MainActor (Move) -> Bool

    final class CatcherView: NSView {
        var onMove: (@MainActor (Move) -> Bool)?
        private var monitor: Any?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
                MainActor.assumeIsolated { self?.handle(event) == true } ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, window.attachedSheet == nil else { return false }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point), let onMove else { return false }
            if event.type == .magnify { return onMove(.magnify(1 + event.magnification, at: point)) }
            // A wheel turns in steps and only one way, so it enlarges; two fingers move the picture.
            if !event.hasPreciseScrollingDeltas || event.modifierFlags.contains(.command) {
                let step = event.hasPreciseScrollingDeltas ? 0.01 : 0.1
                return onMove(.magnify(exp(event.scrollingDeltaY * step), at: point))
            }
            return onMove(.pan(CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY)))
        }
    }

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onMove = onMove
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) { view.onMove = onMove }

    static func dismantleNSView(_ view: CatcherView, coordinator: ()) { view.stop() }
}
