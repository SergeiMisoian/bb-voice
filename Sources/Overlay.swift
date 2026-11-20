import AppKit
import SwiftUI

final class OverlayModel: ObservableObject {
    enum Phase: Equatable {
        case recording(handsFree: Bool)
        case transcribing
        case done(String)
        case failed(String)
    }

    @Published var phase: Phase = .transcribing
    @Published var levels: [Float] = Array(repeating: 0, count: 9)
    @Published var elapsed: TimeInterval = 0

    func push(level: Float) {
        levels.removeFirst()
        levels.append(level)
    }
}

/// A small floating pill at the bottom of the screen. Never takes focus, so text still
/// lands in the app the user was typing in.
final class OverlayController {
    let model = OverlayModel()
    private let panel: NSPanel
    private var hideWork: DispatchWorkItem?

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 60),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: OverlayView(model: model))
        host.frame = panel.contentView?.bounds ?? .zero
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
    }

    func show(_ phase: OverlayModel.Phase, autoHideAfter delay: TimeInterval? = nil) {
        hideWork?.cancel()
        let wasRecording: Bool
        if case .recording = model.phase, panel.isVisible { wasRecording = true } else { wasRecording = false }
        if case .recording = phase, !wasRecording {
            model.levels = Array(repeating: 0, count: model.levels.count)
            model.elapsed = 0
        }
        model.phase = phase
        if !wasRecording { position() }
        // The app is hidden after the settings window closes; show the pill without taking focus.
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        panel.orderFrontRegardless()
        if let delay {
            let work = DispatchWorkItem { [weak self] in self?.hide() }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func hide() {
        hideWork?.cancel()
        panel.orderOut(nil)
    }

    private func position() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.minY + 48))
    }
}

private struct OverlayView: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        HStack(spacing: 10) {
            content
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
        .background(Capsule().fill(Color.black.opacity(0.82)))
        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundColor(.white)
        .font(.system(size: 13, weight: .medium))
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .recording(let handsFree):
            Circle().fill(Color.red).frame(width: 9, height: 9)
            HStack(alignment: .center, spacing: 3) {
                ForEach(Array(model.levels.enumerated()), id: \.offset) { _, level in
                    Capsule()
                        .fill(Color.white.opacity(0.9))
                        .frame(width: 3, height: 4 + CGFloat(level) * 18)
                }
            }
            .frame(height: 22)
            .animation(.linear(duration: 0.08), value: model.levels)
            Text(Self.format(model.elapsed)).monospacedDigit().opacity(0.8)
            Text(handsFree ? L("клавиша — стоп · Esc — отмена", "hotkey — stop · Esc — cancel") : L("отпустите — вставить", "release to insert"))
                .font(.system(size: 11)).opacity(0.6)
        case .transcribing:
            ProgressView().controlSize(.small).colorScheme(.dark)
            Text(L("Распознаю…", "Transcribing…"))
        case .done(let message):
            Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
            Text(message).lineLimit(1)
        case .failed(let message):
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.yellow)
            Text(message).lineLimit(2).font(.system(size: 11))
        }
    }

    private static func format(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
