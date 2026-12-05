import AppKit
import Foundation

/// Captures trackpad and keyboard events on macOS while the reader is open:
/// - `.keyDown`: reliable focus-independent keyboard navigation (ignores keys while typing in a TextField)
/// - `.pressure` (stage >= 2): Force Touch single-finger deep press to return home
/// - `.magnify`: two-finger pinch-to-zoom (locks out scroll drift while pinching)
/// - `.scrollWheel` at 100% zoom: horizontal two-finger swipe for instant (animation-free) page turns
/// - `.scrollWheel` when zoomed in (> 100%): smooth two-finger panning without ScrollView origin jump
@MainActor
final class TrackpadSwipeMonitor: ObservableObject {
    var isSwipeEnabled: Bool = true
    var isPanEnabled: Bool = false
    var onSwipeLeft: (() -> Void)?
    var onSwipeRight: (() -> Void)?
    var onMagnify: ((CGFloat) -> Void)?
    var onPan: ((CGSize) -> Void)?
    var onForceClick: (() -> Void)?

    // Focus-independent keyboard callbacks
    var onKeyLeft: (() -> Void)?
    var onKeyRight: (() -> Void)?
    var onKeySpace: (() -> Void)?
    var onKeyEscape: (() -> Void)?
    var onKeyZoomIn: (() -> Void)?
    var onKeyZoomOut: (() -> Void)?
    var onKeyZoomReset: (() -> Void)?
    var onKeyToggleThumbs: (() -> Void)?

    private var monitor: Any?
    private var accumulatedX: CGFloat = 0
    private var triggeredInGesture: Bool = false
    private var consumedHorizontalGesture: Bool = false
    private var isMagnifying: Bool = false
    private var lastMagnifyTime: CFAbsoluteTime = 0
    private var triggeredForceClick: Bool = false
    private let swipeThreshold: CGFloat = 36

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .pressure, .keyDown]) { [weak self] event in
            guard let self else { return event }
            switch event.type {
            case .keyDown:
                return self.handleKeyDownEvent(event)
            case .magnify:
                return self.handleMagnifyEvent(event)
            case .pressure:
                return self.handlePressureEvent(event)
            default:
                return self.handleScrollEvent(event)
            }
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        resetGesture()
    }

    private func resetGesture() {
        accumulatedX = 0
        triggeredInGesture = false
        consumedHorizontalGesture = false
        isMagnifying = false
        triggeredForceClick = false
    }

    private func handleKeyDownEvent(_ event: NSEvent) -> NSEvent? {
        // Do not intercept shortcuts with Command / Control / Option modifiers
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        if !mods.isEmpty {
            return event
        }

        // Do not intercept keys while the user is typing in a TextField (e.g. ToC or Stamp editor)
        if NSApp.keyWindow?.firstResponder is NSTextView {
            return event
        }

        // Check special key codes first (Left = 123, Right = 124, Space = 49, Escape = 53)
        switch event.keyCode {
        case 123: // Left Arrow
            onKeyLeft?()
            return nil
        case 124: // Right Arrow
            onKeyRight?()
            return nil
        case 49: // Space
            onKeySpace?()
            return nil
        case 53: // Escape
            onKeyEscape?()
            return nil
        default:
            break
        }

        guard let chars = event.charactersIgnoringModifiers?.lowercased() else {
            return event
        }
        switch chars {
        case "a":
            onKeyLeft?()
            return nil
        case "d":
            onKeyRight?()
            return nil
        case "+", "=":
            onKeyZoomIn?()
            return nil
        case "-":
            onKeyZoomOut?()
            return nil
        case "0":
            onKeyZoomReset?()
            return nil
        case "t":
            onKeyToggleThumbs?()
            return nil
        default:
            return event
        }
    }

    private func handlePressureEvent(_ event: NSEvent) -> NSEvent? {
        if event.stage >= 2 {
            if !triggeredForceClick {
                triggeredForceClick = true
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
                onForceClick?()
            }
            return nil
        } else {
            triggeredForceClick = false
            return event
        }
    }

    private func handleMagnifyEvent(_ event: NSEvent) -> NSEvent? {
        lastMagnifyTime = CFAbsoluteTimeGetCurrent()
        if event.phase.contains(.began) || event.phase.contains(.changed) {
            isMagnifying = true
        }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            isMagnifying = false
        }
        onMagnify?(event.magnification)
        return nil
    }

    private func handleScrollEvent(_ event: NSEvent) -> NSEvent? {
        // Swallow stray scroll deltas during or immediately after a pinch gesture so the image never shifts
        if isMagnifying || (CFAbsoluteTimeGetCurrent() - lastMagnifyTime) < 0.16 {
            return nil
        }

        // When zoomed in on single/double page, pan directly via offset instead of ScrollView
        if isPanEnabled {
            guard event.hasPreciseScrollingDeltas else { return event }
            onPan?(CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
            return nil
        }

        guard isSwipeEnabled, event.hasPreciseScrollingDeltas else {
            return event
        }

        // Ignore inertial momentum tail so a single flick never turns multiple pages
        if !event.momentumPhase.isEmpty {
            if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                consumedHorizontalGesture = false
            }
            return consumedHorizontalGesture ? nil : event
        }

        if event.phase.contains(.began) {
            resetGesture()
        }

        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY

        if abs(dx) > abs(dy) && abs(dx) > 0.5 {
            consumedHorizontalGesture = true
            if !triggeredInGesture {
                accumulatedX += dx
                if accumulatedX <= -swipeThreshold {
                    triggeredInGesture = true
                    onSwipeLeft?()
                } else if accumulatedX >= swipeThreshold {
                    triggeredInGesture = true
                    onSwipeRight?()
                }
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                accumulatedX = 0
                triggeredInGesture = false
            }
            // Swallow horizontal scroll to prevent any bounce animation
            return nil
        }

        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            resetGesture()
        }

        return event
    }
}
