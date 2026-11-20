import AVFoundation

struct Recording {
    let url: URL
    let duration: TimeInterval
}

enum RecorderError: LocalizedError {
    case microphoneDenied
    case couldNotStart

    var errorDescription: String? {
        switch self {
        case .microphoneDenied: return L("Нет доступа к микрофону", "No microphone access")
        case .couldNotStart: return L("Не удалось начать запись", "Could not start recording")
        }
    }
}

/// Records the default input device to a compact mono AAC file.
final class Recorder {
    private var recorder: AVAudioRecorder?
    private var startedAt: Date?

    var isRecording: Bool { recorder?.isRecording ?? false }
    /// A session exists even if the system stopped the recorder (device unplugged).
    var hasSession: Bool { recorder != nil }

    var elapsed: TimeInterval {
        guard let startedAt else { return 0 }
        return Date().timeIntervalSince(startedAt)
    }

    static var microphoneStatus: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static func requestMicrophone(_ completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    /// Recordings left in the temporary folder by an earlier run (e.g. a failed transcription).
    static func removeStaleFiles() {
        let directory = FileManager.default.temporaryDirectory
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix("bbvoice-") && file.pathExtension == "m4a" {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func start() throws {
        if Self.microphoneStatus == .denied || Self.microphoneStatus == .restricted {
            throw RecorderError.microphoneDenied
        }
        cancel()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bbvoice-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = true
        guard recorder.record() else {
            try? FileManager.default.removeItem(at: url)
            throw RecorderError.couldNotStart
        }
        self.recorder = recorder
        startedAt = Date()
    }

    /// Stops recording and returns the finished file, or nil if nothing was recording.
    func stop() -> Recording? {
        guard let recorder else { return nil }
        let duration = elapsed
        recorder.stop()
        self.recorder = nil
        startedAt = nil
        return Recording(url: recorder.url, duration: duration)
    }

    func cancel() {
        guard let recorder else { return }
        recorder.stop()
        recorder.deleteRecording()
        self.recorder = nil
        startedAt = nil
    }

    /// Current input level in 0...1.
    func level() -> Float {
        guard let recorder, recorder.isRecording else { return 0 }
        recorder.updateMeters()
        let db = recorder.averagePower(forChannel: 0)
        let minDb: Float = -50
        if db <= minDb { return 0 }
        return min(1, (db - minDb) / -minDb)
    }
}
