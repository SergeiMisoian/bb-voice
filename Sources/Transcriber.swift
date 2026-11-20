import Foundation

enum TranscriberError: LocalizedError {
    case serverUnreachable(String)
    case notLocal(String)
    case server(status: Int, message: String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .serverUnreachable(let url):
            return L("BB не отвечает (\(url)). Запущено ли приложение bb?", "BB is not responding (\(url)). Is the bb app running?")
        case .notLocal(let url):
            return L("Аудио отправляется только в BB на этом Mac, а адрес \(url) — не локальный.", "Audio is only sent to BB on this Mac, and \(url) is not a local address.")
        case .server(let status, let message):
            return L("Ошибка распознавания (\(status)): \(message)", "Transcription failed (\(status)): \(message)")
        case .badResponse:
            return L("Непонятный ответ от BB", "Unexpected response from BB")
        }
    }
}

/// Refuses HTTP redirects so a request can never be forwarded away from the local BB app.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// What BB will use for voice transcription.
enum BBVoiceStatus: Equatable {
    case unreachable
    /// The configured address is not on this Mac; BB Voice refuses to send audio there.
    case notLocal
    /// Voice input is switched off in BB → Settings → AI services.
    case off
    /// No installed BB service can transcribe voice.
    case noService
    case ready(String)
    /// The chosen service exists but is not signed in or not available.
    case notReady(String)
    case unknown
}

/// Sends audio to the running BB server, which transcribes it with the voice service
/// selected in BB → Settings → AI services (the same one the BB chat microphone uses).
struct Transcriber {
    static let defaultServerURL = "http://127.0.0.1:38886"
    static let runtimeFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".bb/bb-app-runtime.json")

    /// An explicit override wins; otherwise the URL the BB desktop app advertises.
    static func serverURL(override: String) -> String {
        let trimmed = override.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed }
        if let data = try? Data(contentsOf: runtimeFile),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let url = json["serverUrl"] as? String, !url.isEmpty {
            return url.hasSuffix("/") ? String(url.dropLast()) : url
        }
        return defaultServerURL
    }

    let serverURL: String

    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)

    /// Recordings never leave this Mac except through the local BB app.
    static func isLocal(_ url: String) -> Bool {
        guard let components = URLComponents(string: url), components.scheme == "http" || components.scheme == "https",
              let host = components.host?.lowercased() else { return false }
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
    }

    /// For the log: what went wrong without any text from the server, which could quote the dictation.
    static func logDescription(_ error: Error) -> String {
        switch error as? TranscriberError {
        case .serverUnreachable?: return "BB unreachable"
        case .notLocal?: return "non-local address refused"
        case .server(let status, _)?: return "BB error \(status)"
        case .badResponse?: return "unexpected response"
        case nil:
            let nsError = error as NSError
            return "\(nsError.domain) \(nsError.code)"
        }
    }

    func transcribe(file: URL, prompt: String) async throws -> String {
        guard Self.isLocal(serverURL) else { throw TranscriberError.notLocal(serverURL) }
        guard let endpoint = URL(string: "\(serverURL)/api/v1/system/voice-transcription") else {
            throw TranscriberError.serverUnreachable(serverURL)
        }
        let audio = try Data(contentsOf: file)
        let boundary = "bbvoice-\(UUID().uuidString)"
        var body = Data()
        func field(_ header: String, _ content: Data) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append(header.data(using: .utf8)!)
            body.append(content)
            body.append("\r\n".data(using: .utf8)!)
        }
        field("Content-Disposition: form-data; name=\"file\"; filename=\"\(file.lastPathComponent)\"\r\nContent-Type: audio/mp4\r\n\r\n", audio)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPrompt.isEmpty {
            field("Content-Disposition: form-data; name=\"prompt\"\r\n\r\n", Data(trimmedPrompt.utf8))
        }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)

        var request = URLRequest(url: endpoint, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.session.upload(for: request, from: body)
        } catch let error as URLError where [.cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet].contains(error.code) {
            throw TranscriberError.serverUnreachable(serverURL)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard (200..<300).contains(status) else {
            throw TranscriberError.server(status: status, message: Self.errorMessage(json: json, data: data))
        }
        guard let text = json?["text"] as? String else { throw TranscriberError.badResponse }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Which BB service will transcribe, read from BB's AI services settings. Free to call.
    func voiceStatus() async -> BBVoiceStatus {
        guard Self.isLocal(serverURL) else { return .notLocal }
        guard let url = URL(string: "\(serverURL)/api/v1/system/ai-services") else { return .unreachable }
        let request = URLRequest(url: url, timeoutInterval: 3)
        guard let (data, response) = try? await Self.session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return .unreachable }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .unknown }
        return Self.parseVoiceStatus(json)
    }

    static func parseVoiceStatus(_ json: [String: Any]) -> BBVoiceStatus {
        let selection = (json["selections"] as? [String: Any])?["voice"] as? [String: Any]
        let mode = selection?["mode"] as? String ?? "automatic"
        if mode == "off" { return .off }
        let services = (json["services"] as? [[String: Any]] ?? [])
            .filter { ($0["tasks"] as? [String])?.contains("voice") == true }
        func name(_ service: [String: Any]) -> String { service["displayName"] as? String ?? service["id"] as? String ?? "?" }
        func ready(_ service: [String: Any]) -> Bool { (service["status"] as? [String: Any])?["ready"] as? Bool ?? false }
        if mode == "service", let id = selection?["serviceId"] as? String {
            guard let chosen = services.first(where: { $0["id"] as? String == id }) else { return .notReady(id) }
            return ready(chosen) ? .ready(name(chosen)) : .notReady(name(chosen))
        }
        let automatic = services
            .filter(ready)
            .sorted { ($0["automaticRank"] as? Int ?? .max) < ($1["automaticRank"] as? Int ?? .max) }
        if let first = automatic.first { return .ready(name(first)) }
        return services.isEmpty ? .noService : .notReady(name(services[0]))
    }

    /// Lightweight reachability check that does not spend transcription quota.
    func checkHealth() async -> Bool {
        guard Self.isLocal(serverURL) else { return false }
        guard let url = URL(string: "\(serverURL)/health") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.httpMethod = "GET"
        guard let (_, response) = try? await Self.session.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    private static func errorMessage(json: [String: Any]?, data: Data) -> String {
        if let message = json?["message"] as? String { return message }
        if let error = json?["error"] as? String { return error }
        if let error = json?["error"] as? [String: Any], let message = error["message"] as? String { return message }
        let raw = String(decoding: data.prefix(300), as: UTF8.self)
        return raw.isEmpty ? L("без описания", "no details") : raw
    }
}
