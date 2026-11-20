import Foundation

/// User preferences, persisted in UserDefaults.
final class AppSettings: ObservableObject {
    private let defaults = UserDefaults.standard

    @Published var hotkey: Hotkey { didSet { save(hotkey, "hotkey") } }
    @Published var mode: TriggerMode { didSet { defaults.set(mode.rawValue, forKey: "mode") } }
    @Published var insertMethod: InsertMethod { didSet { defaults.set(insertMethod.rawValue, forKey: "insertMethod") } }
    @Published var restoreClipboard: Bool { didSet { defaults.set(restoreClipboard, forKey: "restoreClipboard") } }
    @Published var trailingSpace: Bool { didSet { defaults.set(trailingSpace, forKey: "trailingSpace") } }
    @Published var playSounds: Bool { didSet { defaults.set(playSounds, forKey: "playSounds") } }
    @Published var showOverlay: Bool { didSet { defaults.set(showOverlay, forKey: "showOverlay") } }
    @Published var prompt: String { didSet { defaults.set(prompt, forKey: "prompt") } }
    @Published var serverOverride: String { didSet { defaults.set(serverOverride, forKey: "serverOverride") } }
    @Published var replacements: String { didSet { defaults.set(replacements, forKey: "replacements") } }
    @Published var history: [String] { didSet { defaults.set(history, forKey: "history") } }
    @Published var language: AppLanguage { didSet { defaults.set(language.rawValue, forKey: L10n.languageKey) } }

    static let historyLimit = 20

    init() {
        hotkey = Self.load("hotkey") ?? .rightOption
        mode = TriggerMode(rawValue: defaults.string(forKey: "mode") ?? "") ?? .hybrid
        insertMethod = InsertMethod(rawValue: defaults.string(forKey: "insertMethod") ?? "") ?? .paste
        restoreClipboard = defaults.object(forKey: "restoreClipboard") as? Bool ?? true
        trailingSpace = defaults.object(forKey: "trailingSpace") as? Bool ?? true
        playSounds = defaults.object(forKey: "playSounds") as? Bool ?? true
        showOverlay = defaults.object(forKey: "showOverlay") as? Bool ?? true
        prompt = defaults.string(forKey: "prompt") ?? ""
        serverOverride = defaults.string(forKey: "serverOverride") ?? ""
        replacements = defaults.string(forKey: "replacements") ?? ""
        history = defaults.stringArray(forKey: "history") ?? []
        language = AppLanguage(rawValue: defaults.string(forKey: L10n.languageKey) ?? "") ?? .system
    }

    func remember(_ text: String) {
        history.insert(text, at: 0)
        if history.count > Self.historyLimit { history.removeLast(history.count - Self.historyLimit) }
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        defaults.set(try? JSONEncoder().encode(value), forKey: key)
    }

    private static func load<T: Decodable>(_ key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/BBVoice.log")

    private static let queue = DispatchQueue(label: "bbvoice.log")
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Never pass transcript text here; only events and sizes.
    static func write(_ message: String) {
        let line = "\(formatter.string(from: Date())) \(message)\n"
        queue.async {
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}

/// User word fixes applied to every transcript, one rule per line: `что => на что`.
enum Replacements {
    static let separators = ["=>", "->", "→"]

    static func rules(_ source: String) -> [(from: String, to: String)] {
        source.split(whereSeparator: \.isNewline).compactMap { line in
            for separator in separators {
                guard let range = line.range(of: separator) else { continue }
                let from = line[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                let to = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
                return from.isEmpty ? nil : (from, to)
            }
            return nil
        }
    }

    static func apply(_ source: String, to text: String) -> String {
        rules(source).reduce(text) { result, rule in
            result.replacingOccurrences(of: rule.from, with: rule.to, options: .caseInsensitive)
        }
    }
}
