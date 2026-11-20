import Foundation

/// `BBVoice --selftest`: checks the hotkey logic without touching the keyboard or microphone.
enum SelfTest {
    private static var failures = 0
    private static var checks = 0

    static func run() -> Bool {
        stateMachine()
        modifierDetection()
        hotkeyModel()
        replacements()
        voiceStatus()
        print(failures == 0 ? "selftest: \(checks) checks passed" : "selftest: \(failures) of \(checks) checks FAILED")
        return failures == 0
    }

    private static func expect<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
        checks += 1
        if actual != expected {
            failures += 1
            print("FAIL \(label): got \(actual), expected \(expected)")
        }
    }

    private static func stateMachine() {
        var m = TriggerStateMachine(mode: .hybrid)
        expect(m.press(at: 0), .start, "hybrid hold: press starts")
        expect(m.release(at: 1.0), .stop, "hybrid hold: long release stops")
        expect(m.isRecording, false, "hybrid hold: idle after stop")

        m = TriggerStateMachine(mode: .hybrid)
        expect(m.press(at: 0), .start, "hybrid tap: press starts")
        expect(m.release(at: 0.1), nil, "hybrid tap: short release keeps recording")
        expect(m.isRecording, true, "hybrid tap: hands-free")
        expect(m.press(at: 5), .stop, "hybrid tap: second press stops")
        expect(m.release(at: 5.1), nil, "hybrid tap: second release ignored")
        expect(m.press(at: 6), .start, "hybrid tap: can start again")

        m = TriggerStateMachine(mode: .hybrid)
        _ = m.press(at: 0)
        expect(m.interrupt(), .cancel, "interrupt cancels session started by this press")
        expect(m.release(at: 0.5), nil, "release after interrupt ignored")
        expect(m.isRecording, false, "idle after interrupt")

        m = TriggerStateMachine(mode: .hybrid)
        _ = m.press(at: 0); _ = m.release(at: 0.1)
        expect(m.press(at: 2), .stop, "hands-free stop on press")
        expect(m.interrupt(), nil, "interrupt after stop press does nothing")
        expect(m.release(at: 2.5), nil, "release after interrupted stop press ignored")

        m = TriggerStateMachine(mode: .hybrid)
        _ = m.press(at: 0); _ = m.release(at: 0.1)
        expect(m.escape(), .cancel, "escape cancels hands-free")
        expect(m.escape(), nil, "escape when idle passes through")
        expect(m.press(at: 3), .start, "start after escape")

        m = TriggerStateMachine(mode: .hold)
        expect(m.press(at: 0), .start, "hold: press starts")
        expect(m.release(at: 0.1), .cancel, "hold: accidental tap discarded")
        expect(m.press(at: 1), .start, "hold: press again")
        expect(m.release(at: 1.6), .stop, "hold: release stops")

        m = TriggerStateMachine(mode: .hold)
        _ = m.press(at: 0)
        expect(m.escape(), .cancel, "hold: escape cancels")
        expect(m.release(at: 2), nil, "hold: release after escape ignored")

        m = TriggerStateMachine(mode: .toggle)
        expect(m.press(at: 0), .start, "toggle: press starts")
        expect(m.release(at: 2), nil, "toggle: release ignored")
        expect(m.press(at: 4), .stop, "toggle: press stops")
        expect(m.release(at: 4.1), nil, "toggle: release ignored")

        m = TriggerStateMachine(mode: .toggle)
        expect(m.press(at: 0), .start, "repeat: first press")
        expect(m.press(at: 0.05), nil, "repeat: auto-repeat ignored")

        m = TriggerStateMachine(mode: .hold)
        expect(m.manualToggle(), .start, "menu: starts")
        expect(m.press(at: 1), .stop, "menu session: hotkey press stops")
        expect(m.release(at: 1.5), nil, "menu session: release ignored")

        m = TriggerStateMachine(mode: .hybrid)
        _ = m.press(at: 0)
        m.sessionEnded()
        expect(m.release(at: 2), nil, "release after external end ignored")
        expect(m.press(at: 3), .start, "start after external end")
    }

    private static func modifierDetection() {
        let nonCoalesced: UInt64 = 0x100
        let rightOption = ModifierFlags.option | 0x40 | nonCoalesced
        expect(HotkeyMonitor.onlyThisModifierHeld(flags: rightOption, keyCode: KeyCode.rightOption), true, "right option alone")
        expect(HotkeyMonitor.onlyThisModifierHeld(flags: rightOption | 0x20, keyCode: KeyCode.rightOption), false, "both options")
        expect(HotkeyMonitor.onlyThisModifierHeld(flags: rightOption | ModifierFlags.command | 0x08, keyCode: KeyCode.rightOption), false, "option + command")
        expect(HotkeyMonitor.onlyThisModifierHeld(flags: ModifierFlags.option | nonCoalesced, keyCode: KeyCode.rightOption), true, "no device bits")
        expect(HotkeyMonitor.onlyThisModifierHeld(flags: ModifierFlags.function | nonCoalesced, keyCode: KeyCode.function), true, "fn alone")
        expect(HotkeyMonitor.onlyThisModifierHeld(flags: ModifierFlags.function | ModifierFlags.shift | 0x02, keyCode: KeyCode.function), false, "fn + shift")
        expect(HotkeyMonitor.onlyThisModifierHeld(flags: ModifierFlags.command | 0x10 | ModifierFlags.function, keyCode: KeyCode.rightCommand), true, "right command ignores fn")
        expect(HotkeyMonitor.onlyThisModifierHeld(flags: ModifierFlags.shift | 0x04, keyCode: KeyCode.rightShift), true, "right shift alone")
        expect(KeyCode.genericFlag(KeyCode.function), 0, "fn has no combo flag")
    }

    private static func voiceStatus() {
        func services(_ ready: Bool) -> [[String: Any]] {
            [
                ["id": "bb", "displayName": "bb cloud", "tasks": ["thread-title", "voice"], "automaticRank": 0, "status": ["ready": ready]],
                ["id": "codex", "displayName": "Codex", "tasks": ["voice"], "automaticRank": 1, "status": ["ready": true]],
                ["id": "titles", "displayName": "Titles", "tasks": ["thread-title"], "automaticRank": 2, "status": ["ready": true]],
            ]
        }
        let chosen: [String: Any] = ["selections": ["voice": ["mode": "service", "serviceId": "codex"]], "services": services(true)]
        expect(Transcriber.parseVoiceStatus(chosen), .ready("Codex"), "explicit voice service")
        let automatic: [String: Any] = ["selections": ["voice": ["mode": "automatic"]], "services": services(true)]
        expect(Transcriber.parseVoiceStatus(automatic), .ready("bb cloud"), "automatic picks best ready service")
        let skipNotReady: [String: Any] = ["selections": ["voice": ["mode": "automatic"]], "services": services(false)]
        expect(Transcriber.parseVoiceStatus(skipNotReady), .ready("Codex"), "automatic skips services that are not ready")
        let off: [String: Any] = ["selections": ["voice": ["mode": "off"]], "services": services(true)]
        expect(Transcriber.parseVoiceStatus(off), .off, "voice switched off")
        let none: [String: Any] = ["selections": [:] as [String: Any], "services": [] as [[String: Any]]]
        expect(Transcriber.parseVoiceStatus(none), .noService, "no voice service")
        expect(Transcriber.isLocal("http://127.0.0.1:38886"), true, "loopback address is local")
        expect(Transcriber.isLocal("http://localhost:38886/"), true, "localhost is local")
        expect(Transcriber.isLocal("http://[::1]:38886"), true, "IPv6 loopback is local")
        expect(Transcriber.isLocal("http://192.168.1.5:38886"), false, "LAN address is not local")
        expect(Transcriber.isLocal("https://bb.example.com"), false, "remote host is not local")
        expect(Transcriber.isLocal("http://127.0.0.1.evil.com"), false, "lookalike host is not local")
    }

    private static func replacements() {
        let rules = "Alps два Alps => Alps2Alps\nбб -> BB\nбез разделителя\n => пусто"
        expect(Replacements.rules(rules).count, 2, "replacement rules parsed")
        expect(Replacements.apply(rules, to: "Команда ALPS два ALPS и бб"), "Команда Alps2Alps и BB", "replacements applied case-insensitively")
        expect(Replacements.apply("", to: "без изменений"), "без изменений", "no rules keeps text")
    }

    private static func hotkeyModel() {
        let combo = Hotkey(kind: .combo, keyCode: 49, modifiers: ModifierFlags.control | ModifierFlags.option)
        expect(combo.displayName, "⌃⌥" + L("Пробел", "Space"), "combo name")
        expect(Hotkey.rightOption.displayName, L("Правый ⌥ Option", "Right ⌥ Option"), "modifier name")
        let decoded = try? JSONDecoder().decode(Hotkey.self, from: JSONEncoder().encode(combo))
        expect(decoded, combo, "hotkey round-trips through JSON")
        expect(KeyCode.isStandalone(96), true, "F5 allowed alone")
        expect(KeyCode.isStandalone(0), false, "letter not allowed alone")
        expect(HotkeyMonitor.isAllowedCombo(keyCode: 4, modifiers: ModifierFlags.shift), false, "⇧H would block capitals")
        expect(HotkeyMonitor.isAllowedCombo(keyCode: 4, modifiers: ModifierFlags.option), false, "⌥H would block special characters")
        expect(HotkeyMonitor.isAllowedCombo(keyCode: 2, modifiers: ModifierFlags.command | ModifierFlags.shift), true, "⌘⇧D allowed")
        expect(HotkeyMonitor.isAllowedCombo(keyCode: KeyCode.space, modifiers: ModifierFlags.option), true, "⌥Space allowed")
        expect(HotkeyMonitor.isAllowedCombo(keyCode: KeyCode.space, modifiers: 0), false, "bare Space rejected")
        expect(HotkeyMonitor.isAllowedCombo(keyCode: 96, modifiers: 0), true, "bare F5 allowed")
    }
}
