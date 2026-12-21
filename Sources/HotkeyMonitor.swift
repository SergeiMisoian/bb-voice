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
    private var heldKeys = Set<UInt16>()
    private var captureCandidate: Hotkey?
    private var tapCaptureGeneration = 0
    private var captureCompleted = false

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
        // Clicks are watched only to notice shortcuts such as ⌘-click while modifiers are held.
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
            self?.deliverCapture(nil, generation: generation)
        }
    }

    func cancelCapture() {
        deliverCapture(nil, generation: nil)
    }

    // Only take the handler on the main thread, so a cancellation or a new
    // assignment can still supersede a result queued by the tap.
    private func deliverCapture(_ hotkey: Hotkey?, generation: Int?) {
        let handler: ((Hotkey?) -> Void)? = locked {
            if let generation, generation != captureGeneration { return nil }
            let h = captureHandler
            captureHandler = nil
            return h
        }
        handler?(hotkey)
    }

    // MARK: - Event handling (tap thread)

    /// The self-test replays local events on a monitor without a running tap.
    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        let now = ProcessInfo.processInfo.systemUptime

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
                Log.write("event tap re-enabled after \(type == .tapDisabledByTimeout ? "timeout" : "user input")")
            }
            resetHeldKeys(at: now)
            return pass
        }
        if event.getIntegerValueField(.eventSourceUserData) == Inserter.syntheticEventMarker {
            return pass
        }

        let (hotkey, escapeActive, captureID) = locked {
            (sharedHotkey, self.escapeActive, captureHandler == nil ? nil : captureGeneration)
        }
        if hotkey != tapHotkey {
            tapHotkey = hotkey
            modifierHeld = false
            comboHeld = false
            heldKeys.removeAll()
        }

        let isKeyboard = type == .keyDown || type == .keyUp || type == .flagsChanged
        if !isKeyboard {
            // A click while the modifiers are held is a shortcut (⌘-click, ⇧-click).
            if modifierHeld { emit { $0.onInterrupt(now) } }
            return pass
        }

        let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags.rawValue

        if let captureID {
            if tapCaptureGeneration != captureID {
                tapCaptureGeneration = captureID
                captureCompleted = false
                resetHeldKeys(at: now)
            }
            if !captureCompleted {
                return handleCapture(type: type, keyCode: keyCode, flags: flags, event: event)
            }
        }

        let isComboEscape = hotkey.kind == .combo && hotkey.keyCode == KeyCode.escape
        // Ignore the hotkey's own modifiers so Escape can cancel without releasing them first.
        let ownFlags = modifierHeld ? hotkey.modifierFlags : 0
        if type == .keyDown, keyCode == KeyCode.escape, !isComboEscape,
           flags & ModifierFlags.comboRelevant & ~ownFlags == 0, escapeActive {
            emit { $0.onEscape() }
            return nil
        }

        switch hotkey.kind {
        case .modifier, .modifierChord:
            return handleModifierHotkey(hotkey, type: type, keyCode: keyCode, flags: flags, now: now, event: event)
        case .combo:
            return handleComboHotkey(hotkey, type: type, keyCode: keyCode, flags: flags, now: now, event: event)
        }
    }

    // The tap can miss releases during a timeout or shortcut assignment.
    // A synthetic release alone would turn a short press into hands-free dictation.
    private func resetHeldKeys(at now: TimeInterval) {
        captureCandidate = nil
        heldKeys.removeAll()
        if modifierHeld || comboHeld {
            modifierHeld = false
            comboHeld = false
            emit {
                $0.onInterrupt(now)
                $0.onRelease(now)
            }
        }
    }

    private func handleModifierHotkey(_ hotkey: Hotkey, type: CGEventType, keyCode: UInt16, flags: UInt64, now: TimeInterval, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        // A key may already be held when the last modifier goes down.
        if hotkey.kind == .modifierChord {
            if type == .keyDown { heldKeys.insert(keyCode) }
            if type == .keyUp { heldKeys.remove(keyCode) }
        }
        if type == .flagsChanged {
            let change = ModifierChange(keyCode: keyCode, flags: flags)
            if modifierHeld && change.releases(hotkey) {
                modifierHeld = false
                emit { $0.onRelease(now) }
                return pass
            }
            if hotkey.includesModifier(keyCode) {
                if !modifierHeld && change.pressedHotkey == hotkey && !otherKeysHeld {
                    modifierHeld = true
                    emit { $0.onPress(now) }
                }
                return pass
            }
        }

        if modifierHeld && (type == .keyDown || type == .flagsChanged) {
            emit { $0.onInterrupt(now) }
        }
        return pass
    }

    private var otherKeysHeld: Bool {
        // Secure input can hide a key-up. Recheck only the keys that still
        // appear down when a chord is about to trigger.
        if tap != nil && !heldKeys.isEmpty {
            heldKeys = heldKeys.filter { CGEventSource.keyState(.combinedSessionState, key: $0) }
        }
        return !heldKeys.isEmpty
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
            // Wait for the first release. A regular key may still turn ⌃⌥ into e.g. ⌃⌥D.
            let change = ModifierChange(keyCode: keyCode, flags: flags)
            if change.isDown {
                captureCandidate = change.pressedHotkey
            } else if let candidate = captureCandidate, change.releases(candidate) {
                finishCapture(candidate)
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
        captureCompleted = true
        let generation = tapCaptureGeneration
        DispatchQueue.main.async { [weak self] in
            self?.deliverCapture(hotkey, generation: generation)
        }
    }

    /// Keep the tap callback fast: all reactions run on the main thread after it returns.
    private func emit(_ action: @escaping (HotkeyMonitor) -> Void) {
        let source = tapHotkey
        DispatchQueue.main.async { [weak self] in
            // Changing the hotkey resets the controller and discards old releases.
            guard let self, self.hotkey == source else { return }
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

/// One flagsChanged event. Assignment and live matching must agree on which edge
/// completes a shortcut, including when the user presses the keys in reverse order.
struct ModifierChange {
    let keyCode: UInt16
    let flags: UInt64

    var isDown: Bool {
        guard let mask = KeyCode.deviceMask(keyCode) else { return false }
        if flags & mask != 0 { return true }
        // A remapped key may report only its generic flag alongside a physical key.
        let generic = KeyCode.genericFlag(keyCode)
        return flags & generic != 0 && flags & (KeyCode.sideBitsByFlag[generic] ?? 0) == 0
    }

    var pressedHotkey: Hotkey? {
        guard isDown else { return nil }
        if HotkeyMonitor.onlyThisModifierHeld(flags: flags, keyCode: keyCode) {
            return Hotkey(kind: .modifier, keyCode: keyCode)
        }
        let modifiers = flags & ModifierFlags.comboRelevant
        guard flags & ModifierFlags.function == 0, modifiers.nonzeroBitCount >= 2 else { return nil }
        return .modifierChord(modifiers)
    }

    func releases(_ hotkey: Hotkey) -> Bool {
        if hotkey.kind == .modifier && keyCode == hotkey.keyCode { return !isDown }
        // Either side keeps a chord active. Without side bits, the last release
        // also clears a single modifier whose own release was ambiguous.
        let generic = KeyCode.genericFlag(keyCode)
        return hotkey.modifierFlags & generic != 0 && flags & generic == 0
    }
}
