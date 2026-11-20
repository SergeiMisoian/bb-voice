import AppKit
import CoreGraphics

/// Watches the keyboard system-wide through a CGEvent tap (requires Accessibility access).
///
/// The tap runs on its own thread so that slow work on the main thread (starting the
/// microphone, pasting) never delays the user's typing or the timing of key releases.
/// Callbacks are delivered on the main thread with the time the event was seen.
final class HotkeyMonitor {
    var onPress: (TimeInterval) -> Void = { _ in }
    var onRelease: (TimeInterval) -> Void = { _ in }
    var onInterrupt: (TimeInterval) -> Void = { _ in }
    /// Called after the tap swallowed a plain Escape because dictation was active.
    var onEscape: () -> Void = {}

    private let lock = NSLock()
    // Shared between the main thread and the tap thread: guarded by `lock`.
    private var sharedHotkey: Hotkey
    private var escapeActive = false
    private var captureHandler: ((Hotkey?) -> Void)?
    private var captureGeneration = 0

    // Tap thread only.
    private var tap: CFMachPort?
    private var tapHotkey: Hotkey?
    private var modifierHeld = false
    private var comboHeld = false
    private var captureCandidate: UInt16?

    private(set) var isRunning = false

    init(hotkey: Hotkey) {
        sharedHotkey = hotkey
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var hotkey: Hotkey { locked { sharedHotkey } }

    /// Returns false when the tap could not be created (no Accessibility permission yet).
    @discardableResult
    func start() -> Bool {
        if isRunning { return true }
        var mask: CGEventMask = 0
        // Clicks are watched only to notice ⌘-click / ⇧-click while a lone-modifier hotkey is held.
        // Scrolling is not: trackpad momentum keeps sending scroll events after the fingers lift.
        for type: CGEventType in [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown] {
            mask |= 1 << CGEventMask(type.rawValue)
        }
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            return monitor.handle(type: type, event: event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
        }
        thread.name = "BBVoice.hotkeys"
        thread.qualityOfService = .userInteractive
        thread.start()
        isRunning = true
        Log.write("event tap started")
        return true
    }

    func setHotkey(_ hotkey: Hotkey) {
        locked { sharedHotkey = hotkey }
    }

    /// While true, a plain Escape press is swallowed and reported through `onEscape`.
    func setEscapeActive(_ active: Bool) {
        locked { escapeActive = active }
    }

    /// The next key press is reported to `handler` instead of triggering dictation.
    /// `nil` means the capture was cancelled (Escape, timeout, window closed).
    func beginCapture(timeout: TimeInterval = 15, _ handler: @escaping (Hotkey?) -> Void) {
        let generation: Int = locked {
            captureHandler = handler
            captureGeneration += 1
            return captureGeneration
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self else { return }
            let stale = self.locked { self.captureGeneration == generation && self.captureHandler != nil }
            if stale { self.cancelCapture() }
        }
    }

    func cancelCapture() {
        let handler: ((Hotkey?) -> Void)? = locked {
            let h = captureHandler
            captureHandler = nil
            return h
        }
        handler?(nil)
    }

    // MARK: - Event handling (tap thread)

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        let now = ProcessInfo.processInfo.systemUptime

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            Log.write("event tap re-enabled after \(type == .tapDisabledByTimeout ? "timeout" : "user input")")
            // A key release may have been missed while the tap was disabled.
            if modifierHeld || comboHeld {
                modifierHeld = false
                comboHeld = false
                emit { $0.onRelease(now) }
            }
            return pass
        }
        if event.getIntegerValueField(.eventSourceUserData) == Inserter.syntheticEventMarker {
            return pass
        }

        let (hotkey, escapeActive, capturing) = locked { (sharedHotkey, self.escapeActive, captureHandler != nil) }
        if hotkey != tapHotkey {
            tapHotkey = hotkey
            modifierHeld = false
            comboHeld = false
        }

        let isKeyboard = type == .keyDown || type == .keyUp || type == .flagsChanged
        if !isKeyboard {
            // A click while a lone modifier is held is a shortcut (⌘-click, ⇧-click), not dictation.
            if modifierHeld { emit { $0.onInterrupt(now) } }
            return pass
        }

        let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags.rawValue

        if capturing {
            return handleCapture(type: type, keyCode: keyCode, flags: flags, event: event)
        }

        let isComboEscape = hotkey.kind == .combo && hotkey.keyCode == KeyCode.escape
        // The held hotkey modifier itself does not make Escape a shortcut.
        let ownFlag = hotkey.kind == .modifier && modifierHeld ? KeyCode.genericFlag(hotkey.keyCode) : 0
        if type == .keyDown, keyCode == KeyCode.escape, !isComboEscape,
           flags & ModifierFlags.comboRelevant & ~ownFlag == 0, escapeActive {
            emit { $0.onEscape() }
            return nil
        }

        switch hotkey.kind {
        case .modifier:
            return handleModifierHotkey(hotkey, type: type, keyCode: keyCode, flags: flags, now: now, event: event)
        case .combo:
            return handleComboHotkey(hotkey, type: type, keyCode: keyCode, flags: flags, now: now, event: event)
        }
    }

    private func handleModifierHotkey(_ hotkey: Hotkey, type: CGEventType, keyCode: UInt16, flags: UInt64, now: TimeInterval, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        guard let targetMask = KeyCode.deviceMask(hotkey.keyCode) else { return pass }

        if type == .flagsChanged && keyCode == hotkey.keyCode {
            let isDown = flags & targetMask != 0
            if isDown && !modifierHeld {
                if Self.onlyThisModifierHeld(flags: flags, keyCode: hotkey.keyCode) {
                    modifierHeld = true
                    emit { $0.onPress(now) }
                }
            } else if !isDown && modifierHeld {
                modifierHeld = false
                emit { $0.onRelease(now) }
            }
            return pass
        }

        if modifierHeld && (type == .keyDown || type == .flagsChanged) {
            emit { $0.onInterrupt(now) }
        }
        return pass
    }

    private func handleComboHotkey(_ hotkey: Hotkey, type: CGEventType, keyCode: UInt16, flags: UInt64, now: TimeInterval, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        guard keyCode == hotkey.keyCode, type == .keyDown || type == .keyUp else { return pass }
        if type == .keyDown {
            if comboHeld { return nil } // auto-repeat
            if flags & ModifierFlags.comboRelevant == hotkey.modifiers {
                comboHeld = true
                emit { $0.onPress(now) }
                return nil
            }
            return pass
        }
        if comboHeld {
            comboHeld = false
            emit { $0.onRelease(now) }
            return nil
        }
        return pass
    }

    private func handleCapture(type: CGEventType, keyCode: UInt16, flags: UInt64, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .flagsChanged:
            guard let mask = KeyCode.deviceMask(keyCode) else { return Unmanaged.passUnretained(event) }
            if flags & mask != 0 {
                captureCandidate = Self.onlyThisModifierHeld(flags: flags, keyCode: keyCode) ? keyCode : nil
            } else if captureCandidate == keyCode {
                finishCapture(Hotkey(kind: .modifier, keyCode: keyCode))
            }
            return Unmanaged.passUnretained(event)
        case .keyDown:
            captureCandidate = nil
            let modifiers = flags & ModifierFlags.comboRelevant
            if keyCode == KeyCode.escape && modifiers == 0 {
                finishCapture(nil)
                return nil
            }
            guard Self.isAllowedCombo(keyCode: keyCode, modifiers: modifiers) else {
                DispatchQueue.main.async { NSSound.beep() }
                return nil
            }
            finishCapture(Hotkey(kind: .combo, keyCode: keyCode, modifiers: modifiers))
            return nil
        case .keyUp:
            return nil
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func finishCapture(_ hotkey: Hotkey?) {
        captureCandidate = nil
        let handler: ((Hotkey?) -> Void)? = locked {
            let h = captureHandler
            captureHandler = nil
            return h
        }
        DispatchQueue.main.async { handler?(hotkey) }
    }

    /// Keep the tap callback fast: all reactions run on the main thread after it returns.
    private func emit(_ action: @escaping (HotkeyMonitor) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            action(self)
        }
    }

    /// A combo may not swallow ordinary typing: ⇧+letter or ⌥+letter would block capitals
    /// and special characters everywhere.
    static func isAllowedCombo(keyCode: UInt16, modifiers: UInt64) -> Bool {
        if KeyCode.isStandalone(keyCode) { return true }
        if modifiers & (ModifierFlags.command | ModifierFlags.control) != 0 { return true }
        return keyCode == KeyCode.space && modifiers != 0
    }

    /// True when the given modifier is down and no other modifier key is.
    static func onlyThisModifierHeld(flags: UInt64, keyCode: UInt16) -> Bool {
        guard let own = KeyCode.deviceMask(keyCode) else { return false }
        let otherDeviceBits = KeyCode.allModifierDeviceBits & ~own
        if flags & otherDeviceBits != 0 { return false }
        // Some keyboards do not report device bits; also check the generic flags.
        return flags & ModifierFlags.comboRelevant & ~KeyCode.genericFlag(keyCode) == 0
    }
}
