import AppKit
import CoreGraphics
import Foundation
import TabSwipeCore

/// Low-level `CGEventTap` that intercepts 3-finger trackpad gestures while only `⌘ Command` is held,
/// suppresses macOS Desktop Space switching, and emits tab switch actions.
///
/// The tap is kept disabled whenever no supported browser is frontmost so there is zero overhead
/// in all other applications.
final class GestureEventTap {
    private static let gestureEventTypeRawValue: UInt32 = 29     // NSEvent.EventType.gesture (touch frames)
    private static let dockControlEventTypeRawValue: UInt32 = 30 // Dock fluid Spaces/Mission Control gesture
    private static let swipeEventTypeRawValue: UInt32 = 31       // NSEvent.EventType.swipe

    private let recognizer: SwipeRecognizer
    private let onSwipe: (SwipeAction) -> Void
    private let onLog: ((String) -> Void)?
    private let stateLock = NSLock()

    private var multitouchMonitor: MultitouchMonitor?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isEnabled = false
    private var usingMultitouch = false
    private var isSuppressingGesture = false
    private var lastSuppressedTouchTime: TimeInterval = 0
    private var currentTouchingCount = 0

    init(
        recognizer: SwipeRecognizer = SwipeRecognizer(),
        onLog: ((String) -> Void)? = nil,
        onSwipe: @escaping (SwipeAction) -> Void
    ) {
        self.recognizer = recognizer
        self.onLog = onLog
        self.onSwipe = onSwipe
        self.multitouchMonitor = MultitouchMonitor(onLog: onLog) { [weak self] touches in
            self?.handleMultitouchTouches(touches)
        }
    }

    deinit {
        stop()
    }

    /// Installs the event tap in a disabled state. Returns `false` if Accessibility permission is missing.
    func start() -> Bool {
        guard eventTap == nil else { return true }

        let mask: CGEventMask =
            (1 << Self.gestureEventTypeRawValue) |
            (1 << Self.dockControlEventTypeRawValue) |
            (1 << Self.swipeEventTypeRawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { proxy, type, event, userInfo in
                guard let userInfo = userInfo else {
                    return Unmanaged.passUnretained(event)
                }
                let instance = Unmanaged<GestureEventTap>.fromOpaque(userInfo).takeUnretainedValue()
                return instance.handleEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: refcon
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)

        eventTap = tap
        runLoopSource = source
        setEnabled(false)
        return true
    }

    /// Enables or disables event interception dynamically as browser focus changes.
    /// Automatically recreates the event tap if macOS invalidated the underlying Mach port
    /// (e.g., after a reboot/login transition, sleep/wake, or lock screen).
    func setEnabled(_ enabled: Bool) {
        if !enabled {
            stateLock.lock()
            isEnabled = false
            usingMultitouch = false
            isSuppressingGesture = false
            currentTouchingCount = 0
            recognizer.reset()
            stateLock.unlock()

            // Stop outside stateLock so an in-flight contact callback cannot deadlock.
            multitouchMonitor?.stop()
            if let tap = eventTap, CFMachPortIsValid(tap) {
                CGEvent.tapEnable(tap: tap, enable: false)
            }
            return
        }

        let startedMultitouch = multitouchMonitor?.start() ?? false

        stateLock.lock()
        isEnabled = true
        usingMultitouch = startedMultitouch
        isSuppressingGesture = false
        currentTouchingCount = 0
        recognizer.reset()
        stateLock.unlock()

        if let tap = eventTap, CFMachPortIsValid(tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
            if CGEvent.tapIsEnabled(tap: tap) {
                return
            }
        }

        // Tap was invalidated or refused to re-enable; rebuild it cleanly.
        recreateTap(enabled: true)
    }

    /// Rebuilds the underlying `CGEventTap` and multitouch stream (useful after system wake or screen unlock).
    @discardableResult
    func refresh() -> Bool {
        stateLock.lock()
        let shouldBeEnabled = isEnabled
        stateLock.unlock()
        return recreateTap(enabled: shouldBeEnabled)
    }

    @discardableResult
    private func recreateTap(enabled: Bool) -> Bool {
        stop()
        guard start() else {
            stateLock.lock()
            isEnabled = enabled
            stateLock.unlock()
            onLog?("Failed to recreate CGEventTap.")
            return false
        }
        if enabled {
            setEnabled(true)
        }
        return true
    }

    func stop() {
        setEnabled(false)
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
    }

    private func handleMultitouchTouches(_ touches: [TouchPoint]) {
        let liveFlags = CGEventSource.flagsState(.hidSystemState)
        let commandOnly = isCommandOnly(liveFlags)
        let now = ProcessInfo.processInfo.systemUptime

        stateLock.lock()
        guard isEnabled else {
            stateLock.unlock()
            return
        }

        currentTouchingCount = touches.count

        guard commandOnly else {
            recognizer.reset()
            isSuppressingGesture = false
            stateLock.unlock()
            return
        }

        let result = recognizer.process(touches: touches, commandOnly: true, timestamp: now)
        isSuppressingGesture = result.shouldSuppressSystemGesture
        if result.shouldSuppressSystemGesture {
            lastSuppressedTouchTime = now
        }
        let actions = result.actions
        stateLock.unlock()

        for action in actions {
            onSwipe(action)
        }
    }

    private func handleEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let isTimeout = (type == .tapDisabledByTimeout)
            stateLock.lock()
            let enabled = isEnabled
            stateLock.unlock()

            if isTimeout || enabled {
                let reason = isTimeout ? "timeout" : "userInput"
                onLog?("CGEventTap disabled by \(reason); re-enabling=\(enabled).")
            }
            if enabled, let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        stateLock.lock()
        let enabled = isEnabled
        let multitouchActive = usingMultitouch
        stateLock.unlock()

        guard enabled else {
            return Unmanaged.passUnretained(event)
        }

        // Always read live HID keyboard modifier flags: macOS synthesized Dock/Spaces packets on
        // event type 29 often arrive with event.flags == 0 even while ⌘ is physically held down.
        let liveFlags = CGEventSource.flagsState(.hidSystemState)
        let commandOnly = isCommandOnly(liveFlags)

        if type == .flagsChanged {
            if !commandOnly {
                stateLock.lock()
                recognizer.reset()
                isSuppressingGesture = false
                stateLock.unlock()
            }
            return Unmanaged.passUnretained(event)
        }

        let now = ProcessInfo.processInfo.systemUptime

        if multitouchActive {
            stateLock.lock()
            let suppressing = isSuppressingGesture
            let lastTime = lastSuppressedTouchTime
            let touchCount = currentTouchingCount
            stateLock.unlock()

            let shouldSuppress = commandOnly || suppressing || (now - lastTime) < 0.30

            // Dock fluid gesture events (type 30) drive the live Desktop Space-sliding animation.
            if type.rawValue == Self.dockControlEventTypeRawValue {
                return shouldSuppress ? nil : Unmanaged.passUnretained(event)
            }

            // Legacy 3-finger swipe event: swallow while exact ⌘ is held.
            if type.rawValue == Self.swipeEventTypeRawValue {
                return commandOnly ? nil : Unmanaged.passUnretained(event)
            }

            guard type.rawValue == Self.gestureEventTypeRawValue else {
                return Unmanaged.passUnretained(event)
            }

            // Preserve 2-finger pinch/zoom even while ⌘ is held.
            if touchCount == 2 && !suppressing {
                return Unmanaged.passUnretained(event)
            }

            return shouldSuppress ? nil : Unmanaged.passUnretained(event)
        }

        // Fallback path when MultitouchSupport touch streaming is unavailable.
        // Dock fluid gesture events (type 30) drive the live Desktop Space-sliding animation.
        if type.rawValue == Self.dockControlEventTypeRawValue {
            stateLock.lock()
            let shouldSuppress = commandOnly || isSuppressingGesture || (now - lastSuppressedTouchTime) < 0.30
            stateLock.unlock()
            return shouldSuppress ? nil : Unmanaged.passUnretained(event)
        }

        // Legacy 3-finger swipe event: swallow while exact ⌘ is held.
        if type.rawValue == Self.swipeEventTypeRawValue {
            return commandOnly ? nil : Unmanaged.passUnretained(event)
        }

        guard type.rawValue == Self.gestureEventTypeRawValue else {
            return Unmanaged.passUnretained(event)
        }

        guard let nsEvent = NSEvent(cgEvent: event) else {
            return commandOnly ? nil : Unmanaged.passUnretained(event)
        }

        let allTouches = nsEvent.allTouches()

        // Synthesized Dock/Spaces fluid-gesture packets arrive on event type 29 with no NSTouch
        // payload. Swallow them immediately whenever ⌘ is held (and briefly after) so macOS never
        // starts sliding the desktop Space.
        if allTouches.isEmpty {
            stateLock.lock()
            let shouldSuppress = commandOnly || isSuppressingGesture || (now - lastSuppressedTouchTime) < 0.30
            stateLock.unlock()
            return shouldSuppress ? nil : Unmanaged.passUnretained(event)
        }

        guard commandOnly else {
            stateLock.lock()
            recognizer.reset()
            isSuppressingGesture = false
            stateLock.unlock()
            return Unmanaged.passUnretained(event)
        }

        let touchingPoints = nsEvent.touches(matching: .touching, in: nil).map { touch in
            TouchPoint(x: Double(touch.normalizedPosition.x), y: Double(touch.normalizedPosition.y))
        }

        stateLock.lock()
        let result = recognizer.process(touches: touchingPoints, commandOnly: true, timestamp: now)
        isSuppressingGesture = result.shouldSuppressSystemGesture
        if result.shouldSuppressSystemGesture {
            lastSuppressedTouchTime = now
        }
        let actions = result.actions
        stateLock.unlock()

        for action in actions {
            onSwipe(action)
        }

        return result.shouldSuppressSystemGesture ? nil : Unmanaged.passUnretained(event)
    }

    /// True if either Left or Right ⌘ is held and Shift, Option, and Control are not held.
    private func isCommandOnly(_ flags: CGEventFlags) -> Bool {
        let disallowed: CGEventFlags = [.maskShift, .maskAlternate, .maskControl]
        return flags.contains(.maskCommand) && flags.isDisjoint(with: disallowed)
    }
}
