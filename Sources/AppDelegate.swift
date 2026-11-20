import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = AppSettings()
    private var controller: DictationController!
    private var settingsWindow: SettingsWindowController!
    private var statusItem: NSStatusItem!
    private var tapRetryTimer: Timer?

    private static let welcomeShownKey = "welcomeShown"

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A second copy (for example one started from ./build) would fight over the hotkey and
        // the temporary files.
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: AppInfo.bundleID)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if !others.isEmpty {
            Log.write("another instance is running; quitting")
            NSApp.terminate(nil)
            return
        }
        Log.write("launched, version \(AppInfo.version)")
        controller = DictationController(settings: settings)
        settingsWindow = SettingsWindowController(settings: settings, controller: controller)
        controller.onStatusChange = { [weak self] in self?.updateIcon() }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        Recorder.removeStaleFiles()

        let firstLaunch = !UserDefaults.standard.bool(forKey: Self.welcomeShownKey)
        UserDefaults.standard.set(true, forKey: Self.welcomeShownKey)

        let tapStarted = controller.monitor.start()
        updateIcon()
        if tapStarted {
            if firstLaunch { settingsWindow.show() }
            return
        }
        Permissions.promptAccessibility()
        settingsWindow.show()
        tapRetryTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            guard let self, self.controller.monitor.start() else { return }
            timer.invalidate()
            self.tapRetryTimer = nil
            self.updateIcon()
            self.announceIfReady()
        }
    }

    /// "Ready" only when dictation would really work: microphone allowed and BB can transcribe.
    private func announceIfReady() {
        guard Recorder.microphoneStatus == .authorized else { return }
        let url = Transcriber.serverURL(override: settings.serverOverride)
        Task {
            let status = await Transcriber(serverURL: url).voiceStatus()
            await MainActor.run {
                if case .ready = status { self.controller.announceReady() }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Inserter.restorePendingClipboard()
        controller?.cleanUpOnQuit()
    }

    /// Launching the app again (Spotlight, Finder) opens the settings: the menu bar icon can be
    /// hidden behind the notch when the menu bar is crowded.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        settingsWindow.show()
        return true
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        let symbol: String
        var tint: NSColor?
        switch controller.status {
        case .recording:
            symbol = "mic.fill"
            tint = .systemRed
        case .transcribing:
            symbol = "waveform"
        case .idle:
            symbol = controller.monitor.isRunning ? "mic" : "mic.slash"
        }
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "BB Voice")
        button.image?.isTemplate = true
        button.contentTintColor = tint
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header: String
        if !controller.monitor.isRunning {
            header = L("Нужен «Универсальный доступ» — откройте настройки", "Accessibility access needed — open Settings")
        } else {
            header = "\(settings.hotkey.displayName) · \(settings.mode.title)"
        }
        let headerItem = NSMenuItem(title: header, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
        menu.addItem(.separator())

        let recording = controller.status == .recording
        menu.addItem(item(recording ? L("Остановить и вставить", "Stop and insert") : L("Начать диктовку", "Start dictation"),
                          #selector(toggleDictation)))
        if controller.failedRecording != nil {
            menu.addItem(item(L("Повторить распознавание", "Retry transcription"), #selector(retry)))
        }

        let historyItem = NSMenuItem(title: L("История", "History"), action: nil, keyEquivalent: "")
        let historyMenu = NSMenu()
        if settings.history.isEmpty {
            let empty = NSMenuItem(title: L("Пока пусто", "Nothing yet"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            historyMenu.addItem(empty)
        } else {
            for (index, text) in settings.history.enumerated() {
                let title = text.count > 70 ? String(text.prefix(70)) + "…" : text
                let entry = item(title, #selector(copyHistory(_:)))
                entry.tag = index
                entry.toolTip = L("Нажмите, чтобы скопировать", "Click to copy")
                historyMenu.addItem(entry)
            }
            historyMenu.addItem(.separator())
            historyMenu.addItem(item(L("Очистить историю", "Clear history"), #selector(clearHistory)))
        }
        historyItem.submenu = historyMenu
        menu.addItem(historyItem)

        menu.addItem(.separator())
        menu.addItem(item(L("Настройки…", "Settings…"), #selector(openSettings), key: ","))
        menu.addItem(item(L("Журнал", "Log"), #selector(openLog)))
        menu.addItem(item(L("BB Voice на GitHub", "BB Voice on GitHub"), #selector(openRepository)))
        menu.addItem(.separator())
        menu.addItem(item(L("Выйти из BB Voice", "Quit BB Voice"), #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func toggleDictation() { controller.toggleFromMenu() }
    @objc private func retry() { controller.retryFailed() }
    @objc private func openSettings() { settingsWindow.show() }
    @objc private func openLog() { NSWorkspace.shared.open(Log.url) }
    @objc private func openRepository() { NSWorkspace.shared.open(AppInfo.repositoryURL) }
    @objc private func clearHistory() { settings.history = [] }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func copyHistory(_ sender: NSMenuItem) {
        guard settings.history.indices.contains(sender.tag) else { return }
        Inserter.copyToClipboard(settings.history[sender.tag])
    }
}
