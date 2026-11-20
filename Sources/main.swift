import AppKit

let arguments = CommandLine.arguments

if arguments.contains("--selftest") {
    exit(SelfTest.run() ? 0 : 1)
}

if let index = arguments.firstIndex(of: "--transcribe"), arguments.indices.contains(index + 1) {
    // Diagnostic: send an audio file through the same BB client the app uses.
    let file = URL(fileURLWithPath: arguments[index + 1])
    let transcriber = Transcriber(serverURL: Transcriber.serverURL(override: ""))
    Task {
        do {
            print(try await transcriber.transcribe(file: file, prompt: ""))
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
    dispatchMain()
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
