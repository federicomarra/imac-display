import AppKit
import ApplicationServices

/// Captures the iMac's keyboard, mouse and trackpad and forwards them to the Mac for the
/// whole connection; they return to the iMac only when the connection ends.
///
/// While connected, the iMac's own system shortcuts (⌘Tab, ⌘Space, Mission Control,
/// screenshots, ⌥⌘Esc…) are suspended with a private WindowServer call, and an event tap
/// takes every event, special keys and gestures included, so none of them acts on the
/// iMac. The tap needs the Accessibility permission; without it the app falls back to
/// a local monitor (shortcuts still arrive, special keys and 3–4 finger swipes don't).
/// The mouse is decoupled from the iMac cursor so relative motion can move the Mac's
/// cursor across all of its screens.
final class InputCapture {
    var onEvent: ((InputEvent) -> Void)?

    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var monitor: Any?
    private(set) var isForwarding = false

    /// Pinch in progress (sum of magnification since the last zoom step).
    private var magnification: CGFloat = 0
    /// 3–4 finger swipe in progress: motion (1 horizontal, 2 vertical) and last progress.
    private var swipeMotion: Int64 = 0
    private var swipeProgress: Double = 0

    private let fallbackMask: NSEvent.EventTypeMask = [
        .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged,
        .scrollWheel, .keyDown, .keyUp, .flagsChanged, .magnify,
    ]

    // MARK: - Permission and system shortcuts

    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Asks for Accessibility; call before any connection, while the iMac can still click.
    static func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    private typealias MainConnection = @convention(c) () -> Int32
    private typealias SetHotKeyMode = @convention(c) (Int32, Int32) -> Int32

    /// Suspends or restores the iMac's system shortcuts (private, looked up at run time so
    /// a future macOS without it just keeps the shortcuts on the iMac).
    static func setSystemShortcuts(enabled: Bool) {
        guard let main = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSMainConnectionID"),
              let set = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSSetGlobalHotKeyOperatingMode") else { return }
        let connection = unsafeBitCast(main, to: MainConnection.self)()
        // 0 = enable, 1 = disable all global hot keys.
        _ = unsafeBitCast(set, to: SetHotKeyMode.self)(connection, enabled ? 0 : 1)
    }

    // MARK: - Start / stop

    func start() {
        guard !isForwarding else { return }
        isForwarding = true
        Self.setSystemShortcuts(enabled: false)
        if !startTap() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: fallbackMask) { [weak self] event in
                self?.forward(event)
                return nil
            }
        }
        CGAssociateMouseAndMouseCursorPosition(0)
        NSCursor.hide()
    }

    func stop() {
        guard isForwarding else { return }
        isForwarding = false
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
            CFMachPortInvalidate(tap)
        }
        tap = nil
        tapSource = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        Self.setSystemShortcuts(enabled: true)
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
    }

    private func startTap() -> Bool {
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: CGEventMask.max, callback: Self.callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        tapSource = source
        return true
    }

    private static let callback: CGEventTapCallBack = { _, type, event, info in
        guard let info else { return Unmanaged.passUnretained(event) }
        return Unmanaged<InputCapture>.fromOpaque(info).takeUnretainedValue().tapped(type, event)
    }

    /// Everything is swallowed while connected: nothing reaches the iMac.
    private func tapped(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard isForwarding else { return Unmanaged.passUnretained(event) }
        if type.rawValue == 30, event.getIntegerValueField(Self.field(110)) == Self.dockSwipeType {
            dockSwipe(event)
        } else if let nsEvent = NSEvent(cgEvent: event) {
            forward(nsEvent)
        }
        return nil
    }

    // MARK: - Gestures

    // Private gesture-event fields, as reverse engineered by Mac Mouse Fix.
    private static let dockSwipeType: Int64 = 23  // field 110: kIOHIDEventTypeDockSwipe
    private static func field(_ number: UInt32) -> CGEventField { unsafeBitCast(number, to: CGEventField.self) }

    /// 3–4 finger swipes: decided when the gesture ends, like the Dock does.
    private func dockSwipe(_ event: CGEvent) {
        let phase = event.getIntegerValueField(Self.field(132))  // 1 began, 2 changed, 4 ended, 8 cancelled
        let motion = event.getIntegerValueField(Self.field(123)) // 1 horizontal, 2 vertical
        let progress = event.getDoubleValueField(Self.field(124))
        if phase == 1 {
            swipeMotion = motion
            swipeProgress = 0
        }
        if progress != 0 { swipeProgress = progress }
        guard phase == 4 else { return }
        NSLog("iMacDisplay Receiver: dock swipe motion=%lld progress=%.3f", swipeMotion, swipeProgress)
        // ponytail: direction signs from the Dock's usual convention; flip here if the
        // first test on the iMac shows them reversed.
        guard abs(swipeProgress) >= 0.05 else { return }
        switch swipeMotion {
        case 1: onEvent?(.gesture(swipeProgress < 0 ? .nextSpace : .previousSpace))
        case 2: onEvent?(.gesture(swipeProgress < 0 ? .missionControl : .appExpose))
        default: break
        }
    }

    // MARK: - Conversion

    private func forward(_ event: NSEvent) {
        let flags = UInt64(event.modifierFlags.rawValue)
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if event.deltaX != 0 || event.deltaY != 0 {
                onEvent?(.mouseMove(dx: Float(event.deltaX), dy: Float(event.deltaY)))
            }
        case .leftMouseDown, .leftMouseUp:
            onEvent?(.mouseButton(button: 0, down: event.type == .leftMouseDown,
                                  clickCount: UInt8(clamping: event.clickCount)))
        case .rightMouseDown, .rightMouseUp:
            onEvent?(.mouseButton(button: 1, down: event.type == .rightMouseDown,
                                  clickCount: UInt8(clamping: event.clickCount)))
        case .otherMouseDown, .otherMouseUp:
            onEvent?(.mouseButton(button: UInt8(clamping: max(2, event.buttonNumber)),
                                  down: event.type == .otherMouseDown,
                                  clickCount: UInt8(clamping: event.clickCount)))
        case .scrollWheel:
            let cgEvent = event.cgEvent
            onEvent?(.scroll(dx: Float(event.scrollingDeltaX), dy: Float(event.scrollingDeltaY),
                             continuous: event.hasPreciseScrollingDeltas,
                             phase: UInt8(clamping: cgEvent?.getIntegerValueField(.scrollWheelEventScrollPhase) ?? 0),
                             momentumPhase: UInt8(clamping: cgEvent?.getIntegerValueField(.scrollWheelEventMomentumPhase) ?? 0)))
        case .keyDown, .keyUp:
            onEvent?(.key(keyCode: event.keyCode, down: event.type == .keyDown, flags: flags))
        case .flagsChanged:
            onEvent?(.flagsChanged(keyCode: event.keyCode, flags: flags))
        case .systemDefined where event.subtype.rawValue == 8:
            // Volume, brightness, play/pause…: for the Mac, like the rest of the keyboard.
            onEvent?(.auxKey(data1: Int32(truncatingIfNeeded: event.data1), flags: flags))
        case .magnify:
            if event.phase == .began { magnification = 0 }
            magnification += event.magnification
            // ponytail: 0.25 of pinch per zoom step; tune if zooming feels too fast or slow.
            if abs(magnification) >= 0.25 {
                onEvent?(.gesture(magnification > 0 ? .zoomIn : .zoomOut))
                magnification = 0
            }
        default:
            break // other gestures and system events: swallowed, nothing on the iMac
        }
    }
}
