import Foundation

/// How the hotkey drives a dictation session.
enum TriggerMode: String, CaseIterable, Codable, Identifiable {
    /// Short tap starts hands-free dictation (tap again to stop); holding records until release.
    case hybrid
    /// Record while the key is held, insert on release.
    case hold
    /// Press to start, press again to stop.
    case toggle

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hybrid: return L("Авто", "Auto")
        case .hold: return L("Удерживать", "Hold")
        case .toggle: return L("Нажал — нажал", "Toggle")
        }
    }

    var explanation: String {
        switch self {
        case .hybrid: return L("Держите клавишу и говорите — отпустили, текст вставился. Короткое нажатие включает режим без рук: нажмите ещё раз, чтобы закончить.", "Hold the key and speak — release to insert. A short tap starts hands-free mode: tap again to finish.")
        case .hold: return L("Запись идёт, пока клавиша зажата. Отпустили — текст вставился.", "Records while the key is held. Release to insert the text.")
        case .toggle: return L("Нажмите один раз, чтобы начать, и ещё раз, чтобы закончить и вставить текст.", "Press once to start, press again to finish and insert the text.")
        }
    }
}

/// A user-assignable trigger: either a lone modifier key (e.g. right Option) or a key combination.
struct Hotkey: Codable, Equatable {
    enum Kind: String, Codable { case modifier, combo }

    var kind: Kind
    var keyCode: UInt16
    /// Only for `.combo`: generic modifier flags (see `ModifierFlags`).
    var modifiers: UInt64 = 0

    static let rightOption = Hotkey(kind: .modifier, keyCode: KeyCode.rightOption)

    static let modifierPresets: [Hotkey] = [
        KeyCode.rightOption, KeyCode.rightCommand, KeyCode.function, KeyCode.rightControl,
        KeyCode.rightShift, KeyCode.leftOption, KeyCode.leftControl,
    ].map { Hotkey(kind: .modifier, keyCode: $0) }

    var displayName: String {
        switch kind {
        case .modifier:
            return KeyCode.modifierName(keyCode)
        case .combo:
            return ModifierFlags.symbols(modifiers) + KeyCode.keyName(keyCode)
        }
    }
}

enum KeyCode {
    static let escape: UInt16 = 53
    static let space: UInt16 = 49
    static let v: UInt16 = 9

    static let rightCommand: UInt16 = 54
    static let leftCommand: UInt16 = 55
    static let leftShift: UInt16 = 56
    static let leftOption: UInt16 = 58
    static let leftControl: UInt16 = 59
    static let rightShift: UInt16 = 60
    static let rightOption: UInt16 = 61
    static let rightControl: UInt16 = 62
    static let function: UInt16 = 63

    /// Device-dependent flag bit that is set while this particular modifier key is down.
    static func deviceMask(_ keyCode: UInt16) -> UInt64? {
        switch keyCode {
        case leftControl: return 0x0000_0001
        case leftShift: return 0x0000_0002
        case rightShift: return 0x0000_0004
        case leftCommand: return 0x0000_0008
        case rightCommand: return 0x0000_0010
        case leftOption: return 0x0000_0020
        case rightOption: return 0x0000_0040
        case rightControl: return 0x0000_2000
        case function: return ModifierFlags.function
        default: return nil
        }
    }

    static func isModifier(_ keyCode: UInt16) -> Bool { deviceMask(keyCode) != nil }

    /// Side-independent flag set while this modifier is down (0 for Fn, which is not a combo modifier).
    static func genericFlag(_ keyCode: UInt16) -> UInt64 {
        switch keyCode {
        case leftOption, rightOption: return ModifierFlags.option
        case leftCommand, rightCommand: return ModifierFlags.command
        case leftControl, rightControl: return ModifierFlags.control
        case leftShift, rightShift: return ModifierFlags.shift
        default: return 0
        }
    }

    static let allModifierDeviceBits: UInt64 = 0x0000_0001 | 0x0000_0002 | 0x0000_0004 | 0x0000_0008
        | 0x0000_0010 | 0x0000_0020 | 0x0000_0040 | 0x0000_2000

    static func modifierName(_ keyCode: UInt16) -> String {
        switch keyCode {
        case rightOption: return L("Правый ⌥ Option", "Right ⌥ Option")
        case leftOption: return L("Левый ⌥ Option", "Left ⌥ Option")
        case rightCommand: return L("Правый ⌘ Command", "Right ⌘ Command")
        case leftCommand: return L("Левый ⌘ Command", "Left ⌘ Command")
        case rightControl: return L("Правый ⌃ Control", "Right ⌃ Control")
        case leftControl: return L("Левый ⌃ Control", "Left ⌃ Control")
        case rightShift: return L("Правый ⇧ Shift", "Right ⇧ Shift")
        case leftShift: return L("Левый ⇧ Shift", "Left ⇧ Shift")
        case function: return "Fn / 🌐"
        default: return L("Клавиша \(keyCode)", "Key \(keyCode)")
        }
    }

    /// Function and navigation keys can be used as a hotkey without modifiers.
    static func isStandalone(_ keyCode: UInt16) -> Bool {
        functionKeys[keyCode] != nil
    }

    static let functionKeys: [UInt16: String] = [
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
        106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
    ]

    static let namedKeys: [UInt16: String] = [
        36: "↩", 48: "⇥", 51: "⌫", 117: "⌦", 53: "Esc",
        123: "←", 124: "→", 125: "↓", 126: "↑", 115: "Home", 119: "End", 116: "PgUp", 121: "PgDn",
        0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I", 38: "J",
        40: "K", 37: "L", 46: "M", 45: "N", 31: "O", 35: "P", 12: "Q", 15: "R", 1: "S", 17: "T",
        32: "U", 9: "V", 13: "W", 7: "X", 16: "Y", 6: "Z",
        29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
        27: "-", 24: "=", 33: "[", 30: "]", 42: "\\", 41: ";", 39: "'", 43: ",", 47: ".", 44: "/", 50: "`",
    ]

    static let keypadKeys: [UInt16: String] = [
        82: "0", 83: "1", 84: "2", 85: "3", 86: "4", 87: "5", 88: "6", 89: "7", 91: "8", 92: "9",
        65: ".", 67: "*", 69: "+", 75: "/", 76: "⌤", 78: "-", 81: "=", 71: "⌧",
    ]

    static func keyName(_ keyCode: UInt16) -> String {
        if keyCode == space { return L("Пробел", "Space") }
        if let key = keypadKeys[keyCode] { return L("Цифр. \(key)", "Keypad \(key)") }
        return functionKeys[keyCode] ?? namedKeys[keyCode] ?? L("Клавиша \(keyCode)", "Key \(keyCode)")
    }
}

/// Generic (side-independent) modifier flags as found in CGEventFlags.
enum ModifierFlags {
    static let shift: UInt64 = 0x0002_0000
    static let control: UInt64 = 0x0004_0000
    static let option: UInt64 = 0x0008_0000
    static let command: UInt64 = 0x0010_0000
    static let function: UInt64 = 0x0080_0000

    /// Modifiers that participate in combo matching. Fn is excluded because macOS sets it
    /// on arrow and function key events.
    static let comboRelevant: UInt64 = shift | control | option | command

    static func symbols(_ flags: UInt64) -> String {
        var s = ""
        if flags & control != 0 { s += "⌃" }
        if flags & option != 0 { s += "⌥" }
        if flags & shift != 0 { s += "⇧" }
        if flags & command != 0 { s += "⌘" }
        return s
    }
}

/// What the dictation controller should do in response to hotkey activity.
enum DictationCommand: Equatable {
    case start
    case stop
    case cancel
}

/// Pure hotkey → dictation state machine. Times are seconds on any monotonic clock.
struct TriggerStateMachine {
    var mode: TriggerMode
    /// In `.hybrid`, a press longer than this is treated as push-to-talk.
    var holdThreshold: TimeInterval = 0.35
    /// In `.hold`, a press shorter than this is treated as accidental and discarded.
    var minimumHold: TimeInterval = 0.2

    private(set) var isRecording = false
    private var keyHeld = false
    private var pressedAt: TimeInterval = 0
    private var startedByCurrentPress = false
    private var ignoreRelease = false

    init(mode: TriggerMode) {
        self.mode = mode
    }

    mutating func press(at time: TimeInterval) -> DictationCommand? {
        guard !keyHeld else { return nil }
        keyHeld = true
        ignoreRelease = false
        pressedAt = time
        if isRecording {
            isRecording = false
            startedByCurrentPress = false
            return .stop
        }
        isRecording = true
        startedByCurrentPress = true
        return .start
    }

    mutating func release(at time: TimeInterval) -> DictationCommand? {
        guard keyHeld else { return nil }
        keyHeld = false
        defer { startedByCurrentPress = false }
        guard !ignoreRelease, isRecording, startedByCurrentPress else { return nil }
        let held = time - pressedAt
        switch mode {
        case .hold:
            isRecording = false
            return held < minimumHold ? .cancel : .stop
        case .toggle:
            return nil
        case .hybrid:
            if held >= holdThreshold {
                isRecording = false
                return .stop
            }
            return nil
        }
    }

    /// Another key was pressed while a lone-modifier hotkey was held: the user is typing a
    /// shortcut such as ⌥+letter, so a session started by this press is discarded.
    mutating func interrupt() -> DictationCommand? {
        guard keyHeld, !ignoreRelease else { return nil }
        ignoreRelease = true
        guard isRecording, startedByCurrentPress else { return nil }
        isRecording = false
        startedByCurrentPress = false
        return .cancel
    }

    mutating func escape() -> DictationCommand? {
        guard isRecording else { return nil }
        isRecording = false
        startedByCurrentPress = false
        ignoreRelease = keyHeld
        return .cancel
    }

    /// The session ended outside of the hotkey (menu, time limit, recorder error).
    mutating func sessionEnded() {
        isRecording = false
        startedByCurrentPress = false
        ignoreRelease = keyHeld
    }

    /// Start or stop from the menu: behaves like a hands-free session.
    mutating func manualToggle() -> DictationCommand {
        if isRecording {
            isRecording = false
            return .stop
        }
        isRecording = true
        startedByCurrentPress = false
        return .start
    }
}
