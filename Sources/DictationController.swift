import AppKit
import Carbon.HIToolbox
import Combine

/// Hotkey → record → BB transcription → insert into the focused app.
final class DictationController {
    enum Status { case idle, recording, transcribing }

    static let maxDuration: TimeInterval = 10 * 60
    static let minDuration: TimeInterval = 0.2
    /// Modifier-only hotkeys can also be part of ordinary shortcuts (⌃⌥D, ⌘-click). The
    /// microphone starts a moment after the press and the sound/indicator later still, so such
    /// shortcuts cancel the session before anything is heard or seen.
    static let modifierStartDelay: TimeInterval = 0.15
    static let modifierFeedbackDelay: TimeInterval = 0.3
    /// A recording interrupted by another key after this long is kept for retry, not discarded.
    static let keepInterruptedAfter: TimeInterval = 1.0

    let settings: AppSettings
    let monitor: HotkeyMonitor
    private let recorder = Recorder()
    private let overlay = OverlayController()
    private var machine: TriggerStateMachine
    private var meterTimer: Timer?
    private var pendingStart: DispatchWorkItem?
    private var pendingFeedback: DispatchWorkItem?
    private var feedbackShown = false
    /// The current session continues without holding the key (tap in Авто, toggle, menu).
    private var handsFree = false
    /// In-flight transcriptions, keyed by session number.
    private var tasks: [Int: Task<Void, Never>] = [:]
    private var nextSession = 0
    /// Results are inserted in the order the sessions were recorded, even if a later
    /// transcription comes back first.
    private var nextToDeliver = 0
    private var results: [Int: Outcome] = [:]
    /// Audio files of in-flight transcriptions, deleted on quit.
    private var inFlightFiles: [Int: URL] = [:]

    private enum Outcome {
        case text(String, target: pid_t?)
        case skip
    }
    private var cancellables: Set<AnyCancellable> = []

    /// Kept after a failed or interrupted transcription so it can be retried from the menu.
    private(set) var failedRecording: Recording?

    var onStatusChange: () -> Void = {}

    var status: Status {
        if recorder.hasSession || pendingStart != nil { return .recording }
        if !tasks.isEmpty { return .transcribing }
        return .idle
    }

    /// The overlay belongs to the session being recorded, if any.
    private var overlayFree: Bool { status != .recording }

    init(settings: AppSettings) {
        self.settings = settings
        monitor = HotkeyMonitor(hotkey: settings.hotkey)
        machine = TriggerStateMachine(mode: settings.mode)

        monitor.onPress = { [weak self] time in self?.hotkeyPressed(at: time) }
        monitor.onRelease = { [weak self] time in self?.hotkeyReleased(at: time) }
        monitor.onInterrupt = { [weak self] _ in self?.hotkeyInterrupted() }
        monitor.onEscape = { [weak self] in self?.escapePressed() }
        Inserter.onWorkChange = { [weak self] in self?.statusChanged() }

        settings.$hotkey.dropFirst().sink { [weak self] hotkey in
            self?.monitor.setHotkey(hotkey)
            self?.resetMachine()
        }.store(in: &cancellables)
        settings.$mode.dropFirst().sink { [weak self] mode in
            self?.machine.mode = mode
        }.store(in: &cancellables)
    }

    private func statusChanged() {
        monitor.setEscapeActive(machine.isRecording || status != .idle || Inserter.hasCancellableWork)
        onStatusChange()
    }

    // MARK: - Hotkey events

    private func hotkeyPressed(at time: TimeInterval) {
        let kind = settings.hotkey.kind
        apply(machine.press(at: time, deferStop: kind == .modifierChord), delayedStart: kind != .combo)
    }

    private func hotkeyReleased(at time: TimeInterval) {
        // A cancel on release is an accidental short tap in hold mode: discard it silently.
        apply(machine.release(at: time), quietCancel: true)
        if machine.isRecording, status == .recording {
            enterHandsFree()
        }
    }

    private func hotkeyInterrupted() {
        guard machine.interrupt() == .cancel else { return }
        if recorder.elapsed >= Self.keepInterruptedAfter {
            keepInterruptedRecording()
        } else {
            cancelRecording(quiet: true)
        }
        statusChanged()
    }

    private func escapePressed() {
        if let command = machine.escape() {
            apply(command)
            return
        }
        guard !tasks.isEmpty || Inserter.hasCancellableWork else { return }
        // Escape discards everything not inserted yet: transcriptions, results waiting in line,
        // queued insertions and text still being typed.
        Inserter.cancelAll()
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        results.removeAll()
        nextToDeliver = nextSession
        Log.write("transcription cancelled")
        if overlayFree { overlay.show(.failed(L("Отменено", "Cancelled")), autoHideAfter: 0.8) }
        statusChanged()
    }

    /// Brief confirmation once the hotkey starts working (after Accessibility access is granted).
    func announceReady() {
        guard status == .idle else { return }
        overlay.show(.done(L("BB Voice готов · \(settings.hotkey.displayName)", "BB Voice is ready · \(settings.hotkey.displayName)")), autoHideAfter: 2.5)
    }

    /// Start/stop from the menu bar.
    func toggleFromMenu() {
        apply(machine.manualToggle())
        if machine.isRecording { enterHandsFree() }
    }

    func resetMachine() {
        if status == .recording { cancelRecording(quiet: true) }
        machine = TriggerStateMachine(mode: settings.mode)
        statusChanged()
    }

    private func apply(_ command: DictationCommand?, quietCancel: Bool = false, delayedStart: Bool = false) {
        switch command {
        case .start: startRecording(delayed: delayedStart)
        case .stop: stopRecording()
        case .cancel: cancelRecording(quiet: quietCancel)
        case nil: return
        }
        statusChanged()
    }

    private func enterHandsFree() {
        handsFree = true
        if feedbackShown, settings.showOverlay { overlay.show(.recording(handsFree: true)) }
    }

    // MARK: - Recording

    private func startRecording(delayed: Bool) {
        switch Recorder.microphoneStatus {
        case .notDetermined:
            machine.sessionEnded()
            Recorder.requestMicrophone { _ in }
            overlay.show(.failed(L("Разрешите доступ к микрофону и нажмите ещё раз", "Allow microphone access, then press again")), autoHideAfter: 4)
            return
        case .denied, .restricted:
            machine.sessionEnded()
            overlay.show(.failed(L("Нет доступа к микрофону — см. настройки BB Voice", "No microphone access — see BB Voice settings")), autoHideAfter: 4)
            return
        default:
            break
        }
        if IsSecureEventInputEnabled() {
            // Password fields and "Secure Keyboard Entry" hide keystrokes from the hotkey tap.
            machine.sessionEnded()
            overlay.show(.failed(L("Включён защищённый ввод (поле пароля) — диктовка недоступна", "Secure input is on (password field) — dictation unavailable")), autoHideAfter: 3)
            return
        }

        handsFree = settings.mode == .toggle
        feedbackShown = false
        let feedback = DispatchWorkItem { [weak self] in self?.showStartFeedback() }
        pendingFeedback = feedback

        if delayed {
            let start = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingStart = nil
                self.beginRecorder()
            }
            pendingStart = start
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.modifierStartDelay, execute: start)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.modifierFeedbackDelay, execute: feedback)
        } else {
            beginRecorder()
            if recorder.hasSession { feedback.perform() }
        }
    }

    private func beginRecorder() {
        do {
            try recorder.start()
        } catch {
            machine.sessionEnded()
            pendingFeedback?.cancel()
            pendingFeedback = nil
            Log.write("recorder start failed: \(error)")
            overlay.show(.failed(error.localizedDescription), autoHideAfter: 4)
            statusChanged()
            return
        }
        Log.write("recording started")
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.meterTick()
        }
        statusChanged()
    }

    private func showStartFeedback() {
        pendingFeedback = nil
        guard recorder.hasSession else { return }
        feedbackShown = true
        if settings.playSounds { Sound.start.play() }
        if settings.showOverlay { overlay.show(.recording(handsFree: handsFree)) }
    }

    private func meterTick() {
        if recorder.hasSession && !recorder.isRecording {
            // The system stopped the recorder (input device removed, audio error).
            Log.write("recorder stopped unexpectedly")
            machine.sessionEnded()
            stopRecording()
            statusChanged()
            return
        }
        overlay.model.push(level: recorder.level())
        overlay.model.elapsed = recorder.elapsed
        if recorder.elapsed >= Self.maxDuration {
            machine.sessionEnded()
            stopRecording()
            statusChanged()
        }
    }

    private func clearPending() {
        pendingStart?.cancel()
        pendingStart = nil
        pendingFeedback?.cancel()
        pendingFeedback = nil
        meterTimer?.invalidate()
        meterTimer = nil
    }

    private func stopRecording() {
        let hadFeedback = feedbackShown
        feedbackShown = false
        clearPending()
        guard let recording = recorder.stop() else {
            hideOverlayAfterSession(hadFeedback: hadFeedback)
            return
        }
        if settings.playSounds && hadFeedback { Sound.stop.play() }
        Log.write(String(format: "recording stopped, %.1fs", recording.duration))
        if recording.duration < Self.minDuration {
            try? FileManager.default.removeItem(at: recording.url)
            if settings.showOverlay {
                overlay.show(.failed(L("Слишком коротко — держите клавишу чуть дольше", "Too short — hold the key a little longer")), autoHideAfter: 1.5)
            } else {
                hideOverlayAfterSession(hadFeedback: hadFeedback)
            }
            return
        }
        // The text goes to the app the user was in when they finished speaking.
        transcribe(recording, target: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }

    /// A session ended without inserting anything. Its own indicator goes away, and so does a
    /// "Распознаю…" left over from an earlier session that finished while this one was starting.
    private func hideOverlayAfterSession(hadFeedback: Bool) {
        if hadFeedback || (tasks.isEmpty && overlay.model.phase == .transcribing) {
            overlay.hide()
        }
    }

    private func cancelRecording(quiet: Bool) {
        let hadFeedback = feedbackShown
        feedbackShown = false
        clearPending()
        if recorder.hasSession {
            recorder.cancel()
            Log.write("recording cancelled\(quiet ? " (quiet)" : "")")
        }
        guard hadFeedback else {
            hideOverlayAfterSession(hadFeedback: false)
            return
        }
        if quiet || !settings.showOverlay {
            overlay.hide()
        } else {
            overlay.show(.failed(L("Отменено", "Cancelled")), autoHideAfter: 0.8)
        }
    }

    /// Another key interrupted a long push-to-talk: do not paste, but do not lose the speech.
    private func keepInterruptedRecording() {
        feedbackShown = false
        clearPending()
        guard let recording = recorder.stop() else { return }
        Log.write(String(format: "recording interrupted by another key, kept %.1fs", recording.duration))
        keepForRetry(recording)
        overlay.show(.failed(L("Прервано другой клавишей — «Повторить распознавание» в меню", "Interrupted by another key — use “Retry transcription” in the menu")), autoHideAfter: 4)
    }

    private func keepForRetry(_ recording: Recording) {
        if let previous = failedRecording, previous.url != recording.url {
            try? FileManager.default.removeItem(at: previous.url)
        }
        failedRecording = recording
    }

    // MARK: - Transcription

    func retryFailed() {
        guard let recording = failedRecording else { return }
        failedRecording = nil
        transcribe(recording, target: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }

    /// Deletes audio that is no longer needed when the app quits.
    func cleanUpOnQuit() {
        if let failedRecording { try? FileManager.default.removeItem(at: failedRecording.url) }
        for url in inFlightFiles.values { try? FileManager.default.removeItem(at: url) }
        recorder.cancel()
    }

    private func transcribe(_ recording: Recording, target: pid_t?) {
        let id = nextSession
        nextSession += 1
        inFlightFiles[id] = recording.url
        if settings.showOverlay && overlayFree { overlay.show(.transcribing) }

        let transcriber = Transcriber(serverURL: Transcriber.serverURL(override: settings.serverOverride))
        let prompt = settings.prompt
        let started = Date()
        tasks[id] = Task {
            do {
                let text = try await transcriber.transcribe(file: recording.url, prompt: prompt)
                await MainActor.run {
                    Log.write(String(format: "transcribed %d chars in %.2fs", text.count, Date().timeIntervalSince(started)))
                    try? FileManager.default.removeItem(at: recording.url)
                    self.inFlightFiles[id] = nil
                    self.finish(id: id, text: text, target: target)
                }
            } catch {
                let cancelled = Task.isCancelled
                await MainActor.run {
                    self.inFlightFiles[id] = nil
                    if cancelled {
                        try? FileManager.default.removeItem(at: recording.url)
                        return
                    }
                    Log.write("transcription failed: \(Transcriber.logDescription(error))")
                    self.fail(id: id, recording: recording, error: error)
                }
            }
        }
        statusChanged()
    }

    private func finish(id: Int, text: String, target: pid_t?) {
        guard tasks.removeValue(forKey: id) != nil else { return } // cancelled with Escape
        results[id] = .text(text, target: target)
        deliverResults()
        statusChanged()
    }

    /// Inserts finished results in recording order. Results that are ready together and go to the
    /// same app are joined into one insertion, so two ⌘V in a row cannot race on the clipboard.
    private func deliverResults() {
        var batch: [String] = []
        var batchTarget: pid_t?
        func flush() {
            if !batch.isEmpty { insert(batch.joined(separator: " "), target: batchTarget) }
            batch = []
        }
        while let outcome = results.removeValue(forKey: nextToDeliver) {
            nextToDeliver += 1
            guard case .text(let transcript, let target) = outcome else { continue }
            let text = Replacements.apply(settings.replacements, to: transcript)
            guard !text.isEmpty else {
                if overlayFree { overlay.show(.failed(L("Ничего не распознано", "Nothing recognized")), autoHideAfter: 1.5) }
                continue
            }
            settings.remember(text)
            if !batch.isEmpty && target != batchTarget { flush() }
            batch.append(text)
            batchTarget = target
        }
        flush()
    }

    private func insert(_ text: String, target: pid_t?) {
        // Without Accessibility access keys cannot be sent: a nil target makes the queue copy instead.
        let canInsert = AXIsProcessTrusted()
        // The text only goes to the app the user dictated into; otherwise it is copied.
        Inserter.insert(
            settings.trailingSpace ? text + " " : text,
            method: settings.insertMethod,
            restoreClipboard: settings.restoreClipboard,
            target: canInsert ? target : nil
        ) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .cancelled:
                Log.write("typing stopped with Escape")
            case .inserted:
                guard self.overlayFree, self.tasks.isEmpty else { return }
                if self.settings.showOverlay {
                    self.overlay.show(.done(L("Вставлено", "Inserted")), autoHideAfter: 0.7)
                } else {
                    self.overlay.hide()
                }
            case .copied:
                Log.write(canInsert ? "target app not in front; text copied instead" : "no accessibility access; text copied")
                if self.overlayFree {
                    let message = canInsert
                        ? L("Вы переключили приложение — текст скопирован в буфер", "You switched apps — the text was copied instead")
                        : L("Текст в буфере — разрешите «Универсальный доступ» для автовставки", "Text copied — allow Accessibility access to paste automatically")
                    self.overlay.show(.failed(message), autoHideAfter: canInsert ? 3 : 5)
                } else {
                    // A new recording owns the indicator; still let the user know.
                    Sound.error.play()
                }
            }
        }
    }

    private func fail(id: Int, recording: Recording, error: Error) {
        guard tasks.removeValue(forKey: id) != nil else {
            try? FileManager.default.removeItem(at: recording.url)
            return
        }
        results[id] = .skip
        deliverResults()
        defer { statusChanged() }
        keepForRetry(recording)
        if settings.playSounds { Sound.error.play() }
        if overlayFree { overlay.show(.failed(error.localizedDescription), autoHideAfter: 5) }
    }
}

enum Sound {
    case start, stop, error

    func play() {
        let name: String
        switch self {
        case .start: name = "Tink"
        case .stop: name = "Pop"
        case .error: name = "Basso"
        }
        NSSound(named: NSSound.Name(name))?.play()
    }
}
