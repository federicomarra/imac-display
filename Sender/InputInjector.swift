import AppKit
import ApplicationServices
import Carbon
import CoreGraphics

/// Replays the iMac's keyboard, mouse and trackpad on the Mac. Needs the Accessibility permission.
final class InputInjector {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var buttonsDown = Set<UInt8>()
    /// Keys and modifiers held on the iMac, released if the connection ends meanwhile.
    private var keysDown = Set<UInt16>()
    private let lock = NSLock()

    /// Command, Shift, Option, Control (left and right), Fn. Caps Lock is a toggle, not held.
    private static let modifierKeys: Set<UInt16> = [54, 55, 56, 58, 59, 60, 61, 62, 63]

    static func isTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }

    func handle(_ event: InputEvent) {
        lock.lock()
        defer { lock.unlock() }
        switch event {
        case let .mouseMove(dx, dy):
            moveMouse(dx: CGFloat(dx), dy: CGFloat(dy))
        case let .mouseButton(button, down, clickCount):
            press(button: button, down: down, clickCount: clickCount)
        case let .scroll(dx, dy, continuous, phase, momentumPhase):
            scroll(dx: dx, dy: dy, continuous: continuous, phase: phase, momentumPhase: momentumPhase)
        case let .key(keyCode, down, flags):
            postKey(keyCode, down: down, flags: CGEventFlags(rawValue: flags))
            if down { keysDown.insert(keyCode) } else { keysDown.remove(keyCode) }
        case let .flagsChanged(keyCode, flags):
            guard let flagsEvent = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true) else { return }
            flagsEvent.type = .flagsChanged
            flagsEvent.flags = CGEventFlags(rawValue: flags)
            flagsEvent.post(tap: .cghidEventTap)
            if Self.modifierKeys.contains(keyCode) {
                if keysDown.contains(keyCode) { keysDown.remove(keyCode) } else { keysDown.insert(keyCode) }
            }
        case let .auxKey(data1, flags):
            // Volume, brightness, media keys: the same system-defined event the Mac's own keys send.
            NSEvent.otherEvent(with: .systemDefined, location: .zero,
                               modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)),
                               timestamp: 0, windowNumber: 0, context: nil,
                               subtype: 8, data1: Int(data1), data2: -1)?
                .cgEvent?.post(tap: .cghidEventTap)
        case let .gesture(gesture):
            perform(gesture)
        }
    }

    /// Releases buttons, keys and modifiers still held, e.g. when the connection drops
    /// mid-drag or while ⌘ is down on the iMac.
    func releaseAll() {
        lock.lock()
        let buttons = buttonsDown
        let keys = keysDown
        lock.unlock()
        for button in buttons {
            handle(.mouseButton(button: button, down: false, clickCount: 1))
        }
        for key in keys {
            if Self.modifierKeys.contains(key) {
                handle(.flagsChanged(keyCode: key, flags: 0))
            } else {
                handle(.key(keyCode: key, down: false, flags: 0))
            }
        }
    }

    // MARK: - Keyboard

    private func postKey(_ keyCode: UInt16, down: Bool, flags: CGEventFlags) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: down) else { return }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    private func tap(_ keyCode: UInt16, flags: CGEventFlags) {
        postKey(keyCode, down: true, flags: flags)
        postKey(keyCode, down: false, flags: flags)
    }

    /// Trackpad gestures become the shortcut for the same action on the Mac.
    private func perform(_ gesture: Gesture) {
        // The system's Spaces / Mission Control shortcuts are stored as arrow keys,
        // which carry the Fn and numeric-pad flags.
        let arrow: CGEventFlags = [.maskControl, .maskSecondaryFn, .maskNumericPad]
        switch gesture {
        case .previousSpace: tap(123, flags: arrow) // ⌃←
        case .nextSpace: tap(124, flags: arrow)     // ⌃→
        case .missionControl: tap(126, flags: arrow) // ⌃↑
        case .appExpose: tap(125, flags: arrow)      // ⌃↓
        case .zoomIn, .zoomOut:
            // ⌘+ / ⌘− depend on the Mac's keyboard layout; the layout APIs need the main thread.
            let character: Character = gesture == .zoomIn ? "+" : "-"
            DispatchQueue.main.async { [self] in
                guard let key = Self.key(for: character) ?? (gesture == .zoomIn ? Self.key(for: "=") : nil) else { return }
                lock.lock()
                tap(key.code, flags: key.shift ? [.maskCommand, .maskShift] : .maskCommand)
                lock.unlock()
            }
        }
    }

    /// The key that types `character` on the Mac's current layout, and whether it needs Shift.
    private static func key(for character: Character) -> (code: UInt16, shift: Bool)? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
        return data.withUnsafeBytes { raw -> (UInt16, Bool)? in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            for shift in [false, true] {
                let modifiers = UInt32(shift ? (shiftKey >> 8) & 0xFF : 0)
                for code in UInt16(0)..<128 {
                    var deadKeys: UInt32 = 0
                    var length = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), modifiers, UInt32(LMGetKbdType()),
                                                OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, 4, &length, &chars)
                    if status == noErr, length == 1, Character(UnicodeScalar(chars[0]) ?? " ") == character {
                        return (code, shift)
                    }
                }
            }
            return nil
        }
    }

    // MARK: - Mouse

    private var cursorLocation: CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    private func moveMouse(dx: CGFloat, dy: CGFloat) {
        let current = cursorLocation
        let target = Self.clampToDisplays(CGPoint(x: current.x + dx, y: current.y + dy))
        let type: CGEventType
        let button: CGMouseButton
        if buttonsDown.contains(0) {
            type = .leftMouseDragged
            button = .left
        } else if buttonsDown.contains(1) {
            type = .rightMouseDragged
            button = .right
        } else if !buttonsDown.isEmpty {
            type = .otherMouseDragged
            button = .center
        } else {
            type = .mouseMoved
            button = .left
        }
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: target, mouseButton: button) else { return }
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
        event.post(tap: .cghidEventTap)
    }

    private func press(button: UInt8, down: Bool, clickCount: UInt8) {
        let type: CGEventType
        let mouseButton: CGMouseButton
        switch button {
        case 0:
            type = down ? .leftMouseDown : .leftMouseUp
            mouseButton = .left
        case 1:
            type = down ? .rightMouseDown : .rightMouseUp
            mouseButton = .right
        default:
            type = down ? .otherMouseDown : .otherMouseUp
            mouseButton = CGMouseButton(rawValue: UInt32(button)) ?? .center
        }
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: cursorLocation, mouseButton: mouseButton) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
        if button >= 2 {
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        }
        event.post(tap: .cghidEventTap)
        if down {
            buttonsDown.insert(button)
        } else {
            buttonsDown.remove(button)
        }
    }

    private func scroll(dx: Float, dy: Float, continuous: Bool, phase: UInt8, momentumPhase: UInt8) {
        let vertical: Int32
        let horizontal: Int32
        if continuous {
            vertical = Int32(dy.rounded())
            horizontal = Int32(dx.rounded())
        } else {
            // Line-based wheels can report fractions; never round a real tick to zero.
            vertical = dy == 0 ? 0 : Int32(dy.rounded(.awayFromZero))
            horizontal = dx == 0 ? 0 : Int32(dx.rounded(.awayFromZero))
        }
        // Trackpad began/ended events often carry no movement but matter for swipes.
        guard vertical != 0 || horizontal != 0 || phase != 0 || momentumPhase != 0,
              let event = CGEvent(scrollWheelEvent2Source: source,
                                  units: continuous ? .pixel : .line,
                                  wheelCount: 2,
                                  wheel1: vertical,
                                  wheel2: horizontal,
                                  wheel3: 0) else { return }
        if continuous {
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        }
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentumPhase))
        event.post(tap: .cghidEventTap)
    }

    /// Keeps the cursor on one of the Mac's screens.
    private static func clampToDisplays(_ point: CGPoint) -> CGPoint {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return point }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return point }
        let frames = displays.prefix(Int(count)).map { CGDisplayBounds($0) }
        if frames.contains(where: { $0.contains(point) }) {
            return point
        }
        var best = point
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for frame in frames {
            let clamped = CGPoint(x: min(max(point.x, frame.minX), frame.maxX - 1),
                                  y: min(max(point.y, frame.minY), frame.maxY - 1))
            let distance = hypot(clamped.x - point.x, clamped.y - point.y)
            if distance < bestDistance {
                bestDistance = distance
                best = clamped
            }
        }
        return best
    }
}
