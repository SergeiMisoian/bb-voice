import AppKit
import CoreGraphics

enum InsertMethod: String, CaseIterable, Identifiable {
    case paste
    case type

    var id: String { rawValue }

    var title: String {
        switch self {
        case .paste: return L("Вставить через буфер (⌘V)", "Paste via clipboard (⌘V)")
        case .type: return L("Напечатать посимвольно", "Type character by character")
        }
    }
}

/// Puts text into whatever field currently has keyboard focus, in any app.
/// Synthesizing key events requires Accessibility access.
enum Inserter {
    /// Tags our own synthetic events so the hotkey monitor ignores them.
    static let syntheticEventMarker: Int64 = 0x4242_5643

    enum Outcome {
        case inserted
        /// The target app was not in front (or `target` was nil): the text is on the clipboard.
        case copied
        /// Escape stopped typing part-way.
        case cancelled
    }

    private struct Job {
        let text: String
        let method: InsertMethod
        let restoreClipboard: Bool
        let target: pid_t?
        let completion: (Outcome) -> Void
    }

    /// Insertions run one at a time, so typed phrases never interleave and two pastes never
    /// race on the clipboard.
    private static var queue: [Job] = []
    private static var busy = false

    /// Time for the target app to read the clipboard after ⌘V before the next job may change it.
    private static let pasteSettleTime: TimeInterval = 0.3

    /// Inserts into `target` only while it is the frontmost app; otherwise copies the text.
    static func insert(_ text: String, method: InsertMethod, restoreClipboard: Bool, target: pid_t?,
                       completion: @escaping (Outcome) -> Void) {
        queue.append(Job(text: text, method: method, restoreClipboard: restoreClipboard, target: target, completion: completion))
        runNext()
        onWorkChange()
    }

    private static var isTyping = false
    private static var typingCancelled = false

    /// Called whenever queued or in-progress typing starts or ends (keeps Escape armed meanwhile).
    static var onWorkChange: () -> Void = {}

    /// Work that Escape can still stop: queued insertions or text being typed. A finished paste
    /// is not included, so Escape is not swallowed right after a normal dictation.
    static var hasCancellableWork: Bool { isTyping || !queue.isEmpty }

    /// Escape: drops queued insertions and stops typing after the current chunk.
    static func cancelAll() {
        queue.removeAll()
        if isTyping { typingCancelled = true }
        onWorkChange()
    }

    private static func runNext() {
        guard !busy, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        busy = true
        func finish(_ outcome: Outcome, after delay: TimeInterval = 0) {
            job.completion(outcome)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                busy = false
                runNext()
                onWorkChange()
            }
        }
        guard let target = job.target, isFrontmost(target) else {
            copyToClipboard(job.text)
            finish(.copied, after: pasteSettleTime)
            return
        }
        switch job.method {
        case .paste:
            let pasted = paste(job.text, restoreClipboard: job.restoreClipboard, target: target)
            finish(pasted ? .inserted : .copied, after: pasteSettleTime)
        case .type:
            isTyping = true
            typingCancelled = false
            type(Array(job.text.utf16)[...], target: target) { outcome in
                isTyping = false
                typingCancelled = false
                onWorkChange() // disarm Escape right away, not after the next main-loop turn
                finish(outcome)
            }
        }
    }

    static func isFrontmost(_ pid: pid_t) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    static func copyToClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// The user's clipboard waiting to be put back after our paste. A second paste before
    /// the restore reuses it instead of snapshotting our own transcript.
    private static var pendingRestore: (items: [NSPasteboardItem], changeCount: Int, work: DispatchWorkItem)?

    /// Slow apps (Electron, remote desktops) may read the clipboard well after ⌘V.
    private static let restoreDelay: TimeInterval = 1.5

    /// Puts the user's clipboard back right away (on quit) instead of waiting for the timer.
    static func restorePendingClipboard() {
        guard let pending = pendingRestore else { return }
        // Run it now, then cancel the timer (a cancelled work item would not run at all).
        pending.work.perform()
        pending.work.cancel()
    }

    /// Returns false when the target app lost focus before ⌘V: the text then stays on the clipboard.
    private static func paste(_ text: String, restoreClipboard: Bool, target: pid_t) -> Bool {
        let pasteboard = NSPasteboard.general
        var saved: [NSPasteboardItem] = []
        if let pending = pendingRestore {
            pending.work.cancel()
            pendingRestore = nil
            // Our previous transcript is still on the clipboard: keep the user's original.
            if pending.changeCount == pasteboard.changeCount { saved = pending.items }
            else if restoreClipboard { saved = snapshot(pasteboard) }
        } else if restoreClipboard {
            saved = snapshot(pasteboard)
        }

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if restoreClipboard {
            // Convention honoured by clipboard managers: do not record this entry.
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        }
        pasteboard.writeObjects([item])
        let ourChangeCount = pasteboard.changeCount

        // Check again right before ⌘V: copying the clipboard above can take a moment.
        guard isFrontmost(target) else { return false }
        postKey(KeyCode.v, flags: .maskCommand)

        guard restoreClipboard else { return true }
        let work = DispatchWorkItem {
            pendingRestore = nil
            // Leave the clipboard alone if something else wrote to it meanwhile.
            guard pasteboard.changeCount == ourChangeCount else { return }
            pasteboard.clearContents()
            if !saved.isEmpty { pasteboard.writeObjects(saved) }
        }
        pendingRestore = (saved, ourChangeCount, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay, execute: work)
        return true
    }

    /// Types one chunk per main-loop turn, so app switches are noticed between chunks and the
    /// rest of the text is copied instead of being typed into another app.
    private static func type(_ units: ArraySlice<UInt16>, target: pid_t, completion: @escaping (Outcome) -> Void) {
        guard !typingCancelled else {
            completion(.cancelled)
            return
        }
        guard !units.isEmpty else {
            completion(.inserted)
            return
        }
        guard isFrontmost(target) else {
            copyToClipboard(String(decoding: units, as: UTF16.self))
            completion(.copied)
            return
        }
        var end = min(units.startIndex + 16, units.endIndex)
        // Do not split a surrogate pair between two events.
        if end < units.endIndex, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
        var chunk = Array(units[units.startIndex..<end])
        let source = CGEventSource(stateID: .privateState)
        for keyDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else { continue }
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            event.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
            event.post(tap: .cghidEventTap)
        }
        let rest = units[end...]
        guard !rest.isEmpty else {
            completion(.inserted)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.004) {
            type(rest, target: target, completion: completion)
        }
    }

    private static func postKey(_ keyCode: UInt16, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .privateState)
        for keyDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown) else { continue }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
            event.post(tap: .cghidEventTap)
        }
    }

    private static func snapshot(_ pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).map { original in
            let copy = NSPasteboardItem()
            for type in original.types {
                if let data = original.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
    }
}
