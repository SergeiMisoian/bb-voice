import AppKit
import AVFoundation
import Combine
import ServiceManagement
import SwiftUI

enum AppInfo {
    static let repositoryURL = URL(string: "https://github.com/SergeiMisoian/bb-voice")!
    static let bbBundleID = "dev.bb.desktop"

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    static var bundleID: String { Bundle.main.bundleIdentifier ?? "com.sergeimisoian.bbvoice" }

    /// The installed BB desktop app, wherever it lives.
    static var bbAppURL: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bbBundleID) }
}

final class SettingsWindowController {
    private var window: NSWindow?
    private let settings: AppSettings
    private let controller: DictationController

    init(settings: AppSettings, controller: DictationController) {
        self.settings = settings
        self.controller = controller
    }

    func show() {
        if window == nil {
            let view = SettingsView(settings: settings, monitor: controller.monitor)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "BB Voice"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 600, height: 780))
            window.center()
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                self?.controller.monitor.cancelCapture()
                // Give keyboard focus back to the previous app so the next paste lands there.
                NSApp.hide(nil)
            }
            self.window = window
        }
        // A menu-bar app is not allowed to steal activation on macOS 14+, so also force the
        // window above other apps' windows.
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }
}

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    let monitor: HotkeyMonitor

    @State private var capturing = false
    @State private var micStatus = Recorder.microphoneStatus
    @State private var axTrusted = AXIsProcessTrusted()
    @State private var tapRunning = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var voice: BBVoiceStatus?
    @State private var health: String?
    @State private var resetFailed = false
    @State private var ticks = 0

    private let poll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            header
            setupSection
            hotkeySection
            transcriptionSection
            insertionSection
            interfaceSection
            footer
        }
        .formStyle(.grouped)
        .frame(width: 600)
        .frame(minHeight: 700)
        .onReceive(poll) { _ in
            refreshPermissions()
            ticks += 1
            if ticks % 3 == 0 { refreshVoice() }
        }
        .onAppear {
            refreshPermissions()
            refreshVoice()
        }
        .onDisappear { stopCapture() }
    }

    // MARK: - Header and setup

    private var allReady: Bool {
        micStatus == .authorized && axTrusted && tapRunning && voiceReady
    }

    /// Matches Transcriber.serverURL(override:), which ignores a blank address.
    private var overrideIsEmpty: Bool {
        settings.serverOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var voiceReady: Bool {
        if case .ready = voice { return true }
        return false
    }

    private var header: some View {
        Section {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 60, height: 60)
                VStack(alignment: .leading, spacing: 3) {
                    Text("BB Voice").font(.title2.weight(.semibold))
                    Text(L("Диктовка в любом приложении через транскрибатор BB",
                           "Dictation in any app, powered by BB's transcriber"))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if allReady {
                    Label(L("Готово", "Ready"), systemImage: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                        .font(.callout.weight(.medium))
                }
            }
            .padding(.vertical, 4)
            if allReady {
                Text(L("Поставьте курсор в любое поле, зажмите \(settings.hotkey.displayName) и говорите.",
                       "Put the cursor in any text field, hold \(settings.hotkey.displayName) and speak."))
                    .font(.callout)
            }
        }
    }

    private var setupSection: some View {
        Section {
            StatusRow(level: bbLevel, title: "BB", detail: bbDetail) {
                if voice == .notLocal, !overrideIsEmpty {
                    Button(L("Очистить адрес", "Clear address")) {
                        settings.serverOverride = ""
                        refreshVoice()
                    }
                } else if voice != nil, !voiceReady, let bbApp = AppInfo.bbAppURL {
                    Button(L("Открыть BB", "Open BB")) { NSWorkspace.shared.open(bbApp) }
                }
            }
            StatusRow(level: micLevel, title: L("Микрофон", "Microphone"), detail: micDetail) {
                if micStatus == .notDetermined {
                    Button(L("Разрешить", "Allow")) { Recorder.requestMicrophone { _ in refreshPermissions() } }
                } else if micStatus != .authorized {
                    Button(L("Открыть настройки", "Open Settings")) { Permissions.openPrivacyPane("Privacy_Microphone") }
                }
            }
            StatusRow(level: axLevel, title: L("Универсальный доступ", "Accessibility"), detail: axDetail) {
                if !axTrusted {
                    Button(L("Открыть настройки", "Open Settings")) {
                        Permissions.promptAccessibility()
                        Permissions.openPrivacyPane("Privacy_Accessibility")
                    }
                    Button(L("Перезапросить", "Re-request")) { resetFailed = !Permissions.resetAccessibility() }
                        .help(L("Удаляет устаревшую запись BB Voice из списка и запрашивает доступ заново",
                                "Removes the stale BB Voice entry from the list and asks again"))
                }
            }
        } header: {
            Text(L("Готовность", "Setup"))
        }
    }

    private var bbLevel: StatusLevel {
        switch voice {
        case .ready: return .ok
        case .unreachable: return .error
        case nil: return .pending
        default: return .warning
        }
    }

    private var bbDetail: String {
        switch voice {
        case nil:
            return L("Проверяю…", "Checking…")
        case .ready(let name):
            return L("Подключено · распознаёт \(name)", "Connected · transcribing with \(name)")
        case .unreachable:
            return L("BB не запущен. Распознавание идёт через приложение bb — откройте его.",
                     "BB is not running. Transcription goes through the bb app — open it.")
        case .notLocal:
            if overrideIsEmpty {
                return L("BB сообщает не локальный адрес сервера. BB Voice отправляет аудио только в BB на этом Mac.",
                         "BB reports a non-local server address. BB Voice only sends audio to BB on this Mac.")
            }
            return L("В «Дополнительно» указан не локальный адрес. Аудио отправляется только в BB на этом Mac — очистите поле.",
                     "Advanced has a non-local address. Audio is only sent to BB on this Mac — clear the field.")
        case .off:
            return L("Голосовой ввод в BB выключен: BB → Settings → AI services → Voice.",
                     "Voice input is off in BB: BB → Settings → AI services → Voice.")
        case .noService:
            return L("В BB нет сервиса для голоса: войдите в bb cloud или подключите Codex.",
                     "BB has no voice service: sign in to bb cloud or connect Codex.")
        case .notReady(let name):
            return L("\(name) не готов — проверьте вход в BB → Settings → AI services.",
                     "\(name) is not ready — check sign-in under BB → Settings → AI services.")
        case .unknown:
            return L("BB ответил неожиданно — возможно, нужна новая версия BB Voice.",
                     "Unexpected answer from BB — BB Voice may need an update.")
        }
    }

    private var micLevel: StatusLevel {
        switch micStatus {
        case .authorized: return .ok
        case .notDetermined: return .warning
        default: return .error
        }
    }

    private var micDetail: String {
        switch micStatus {
        case .authorized: return L("Разрешено", "Allowed")
        case .notDetermined: return L("Нажмите «Разрешить» и подтвердите запрос macOS.", "Click Allow and confirm the macOS prompt.")
        default: return L("Запрещено в Системных настройках → Конфиденциальность → Микрофон.",
                          "Denied in System Settings → Privacy & Security → Microphone.")
        }
    }

    private var axLevel: StatusLevel {
        if axTrusted && tapRunning { return .ok }
        return axTrusted ? .pending : .error
    }

    private var axDetail: String {
        if axTrusted && tapRunning {
            return L("Разрешено — горячая клавиша работает во всех приложениях", "Allowed — the hotkey works in every app")
        }
        if axTrusted { return L("Включаю перехват клавиши…", "Starting the hotkey…") }
        if resetFailed {
            return L("Не удалось сбросить запись автоматически. Удалите BB Voice из списка кнопкой «−», затем добавьте снова кнопкой «+» (~/Applications/BB Voice.app).",
                     "Could not reset the entry automatically. Remove BB Voice from the list with “−”, then add it again with “+” (~/Applications/BB Voice.app).")
        }
        return L("Нужно, чтобы ловить клавишу в любом приложении и вставлять текст. Включите BB Voice в списке. Если он уже включён, но статус красный (после обновления) — нажмите «Перезапросить».",
                 "Needed to catch the hotkey in any app and to insert text. Turn BB Voice on in the list. If it is already on but this stays red (after an update), click Re-request.")
    }

    // MARK: - Hotkey

    private var hotkeySection: some View {
        Section {
            LabeledContent(L("Клавиша", "Key")) {
                HStack(spacing: 8) {
                    Button(action: toggleCapture) {
                        Text(capturing ? L("Нажмите клавиши… (Esc — отмена)", "Press keys… (Esc to cancel)") : settings.hotkey.displayName)
                            .frame(minWidth: 200)
                    }
                    .controlSize(.large)
                    .disabled(!tapRunning && !capturing)
                    Menu(L("Варианты", "Presets")) {
                        ForEach(Hotkey.modifierPresets, id: \.self) { preset in
                            Button(preset.displayName) {
                                stopCapture()
                                settings.hotkey = preset
                            }
                        }
                    }
                    .fixedSize()
                }
            }
            Picker(L("Режим", "Mode"), selection: $settings.mode) {
                ForEach(TriggerMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            Text(settings.mode.explanation)
                .font(.callout).foregroundStyle(.secondary)
            Text(L("Нажмите кнопку и зажмите нужные клавиши вместе. Для ⌃⌥ нажмите Control и Option, затем отпустите их. Также можно выбрать один модификатор, сочетание с ⌘ или ⌃, F‑клавишу или ⌥Пробел. Esc отменяет запись.",
                   "Click the key button and press the keys together. For ⌃⌥, hold Control and Option, then release them. You can also use a single modifier, a shortcut with ⌘ or ⌃, an F-key or ⌥Space. Esc cancels recording."))
                .font(.caption).foregroundStyle(.secondary)
            if settings.hotkey.kind == .modifier && settings.hotkey.keyCode == KeyCode.function {
                Text(L("Для Fn/🌐: Системные настройки → Клавиатура → «Нажатие клавиши 🌐» → «Ничего не делать», иначе macOS откроет эмодзи или свою диктовку.",
                       "For Fn/🌐: System Settings → Keyboard → “Press 🌐 key to” → “Do Nothing”, otherwise macOS opens emoji or its own dictation."))
                    .font(.caption).foregroundStyle(.orange)
            }
        } header: {
            Text(L("Горячая клавиша", "Hotkey"))
        }
    }

    // MARK: - Transcription

    private var transcriptionSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Словарь и контекст", "Vocabulary and context"))
                TextEditor(text: $settings.prompt)
                    .font(.body)
                    .frame(height: 56)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
                Text(L("Имена и термины, которые нужно писать правильно. Передаётся распознавателю как подсказка; некоторые сервисы её игнорируют.",
                       "Names and terms that should be spelled right. Sent to the transcriber as a hint; some services ignore it."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Автозамены", "Replacements"))
                TextEditor(text: $settings.replacements)
                    .font(.body.monospaced())
                    .frame(height: 56)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
                Text(L("По правилу на строку: «что => на что», без учёта регистра. Например: «би би => BB».",
                       "One rule per line: “from => to”, case-insensitive. For example: “bee bee => BB”."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            DisclosureGroup(L("Дополнительно", "Advanced")) {
                LabeledContent(L("Адрес BB", "BB address")) {
                    TextField(L("Авто: \(Transcriber.serverURL(override: ""))", "Auto: \(Transcriber.serverURL(override: ""))"),
                              text: $settings.serverOverride)
                        .textFieldStyle(.roundedBorder)
                }
                HStack {
                    Button(L("Проверить соединение", "Test connection")) { checkHealth() }
                    if let health { Text(health).font(.callout).foregroundStyle(.secondary) }
                }
            }
        } header: {
            Text(L("Распознавание", "Transcription"))
        }
    }

    private var insertionSection: some View {
        Section {
            Picker(L("Способ", "Method"), selection: $settings.insertMethod) {
                ForEach(InsertMethod.allCases) { method in
                    Text(method.title).tag(method)
                }
            }
            if settings.insertMethod == .paste {
                Toggle(L("Возвращать прежнее содержимое буфера обмена", "Restore the previous clipboard"), isOn: $settings.restoreClipboard)
            }
            Toggle(L("Добавлять пробел после текста", "Add a space after the text"), isOn: $settings.trailingSpace)
        } header: {
            Text(L("Вставка", "Insertion"))
        }
    }

    private var interfaceSection: some View {
        Section {
            Picker(L("Язык", "Language"), selection: $settings.language) {
                ForEach(AppLanguage.allCases) { language in
                    Text(language.title).tag(language)
                }
            }
            Toggle(L("Индикатор записи внизу экрана", "Recording indicator at the bottom of the screen"), isOn: $settings.showOverlay)
            Toggle(L("Звуки начала и конца записи", "Start and stop sounds"), isOn: $settings.playSounds)
            Toggle(L("Запускать при входе в систему", "Open at login"), isOn: Binding(
                get: { launchAtLogin },
                set: { setLaunchAtLogin($0) }
            ))
        } header: {
            Text(L("Интерфейс", "Interface"))
        }
    }

    private var footer: some View {
        Section {
            HStack {
                Text("BB Voice \(AppInfo.version)").foregroundStyle(.secondary)
                Spacer()
                Link("GitHub", destination: AppInfo.repositoryURL)
                Button(L("Журнал", "Log")) { NSWorkspace.shared.open(Log.url) }
                    .buttonStyle(.link)
            }
            .font(.callout)
        }
    }

    // MARK: - Helpers

    private func refreshPermissions() {
        micStatus = Recorder.microphoneStatus
        axTrusted = AXIsProcessTrusted()
        tapRunning = monitor.isRunning
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func refreshVoice() {
        let url = Transcriber.serverURL(override: settings.serverOverride)
        Task {
            let status = await Transcriber(serverURL: url).voiceStatus()
            await MainActor.run { voice = status }
        }
    }

    private func toggleCapture() {
        if capturing {
            stopCapture()
            return
        }
        capturing = true
        monitor.beginCapture { hotkey in
            capturing = false
            if let hotkey { settings.hotkey = hotkey }
        }
    }

    private func stopCapture() {
        monitor.cancelCapture()
        capturing = false
    }

    private func checkHealth() {
        let url = Transcriber.serverURL(override: settings.serverOverride)
        health = L("Проверяю…", "Checking…")
        Task {
            let ok = await Transcriber(serverURL: url).checkHealth()
            await MainActor.run {
                health = ok ? L("BB на связи ✓", "BB is reachable ✓") : L("Нет ответа от \(url)", "No answer from \(url)")
                refreshVoice()
            }
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            Log.write("launch at login change failed: \(error)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}

/// One line of the setup checklist: state icon, title, explanation and fix-it buttons.
enum StatusLevel { case ok, warning, error, pending }

struct StatusRow<Actions: View>: View {
    let level: StatusLevel
    let title: String
    let detail: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            icon.font(.title3).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) { actions() }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var icon: some View {
        switch level {
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .warning: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .error: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case .pending: ProgressView().controlSize(.small)
        }
    }
}

enum Permissions {
    static func promptAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// After a rebuild the old Accessibility entry no longer matches this binary even though its
    /// switch looks on. Removing it lets macOS add a fresh entry for the current build.
    /// Returns false when the entry could not be removed; the user then has to remove it by hand.
    @discardableResult
    static func resetAccessibility() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", "Accessibility", AppInfo.bundleID]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        var succeeded = false
        do {
            try process.run()
            process.waitUntilExit()
            succeeded = process.terminationStatus == 0
            Log.write("accessibility entry reset (status \(process.terminationStatus))")
        } catch {
            Log.write("tccutil failed: \(error)")
        }
        promptAccessibility()
        openPrivacyPane("Privacy_Accessibility")
        return succeeded
    }

    static func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
