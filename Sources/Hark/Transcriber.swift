import Foundation

/// Runs Whisper locally through whisper.cpp. A small server process keeps the model loaded
/// for fast dictation; long audio and any server failure fall back to the one-shot CLI.
final class Transcriber {
    static let shared = Transcriber()

    private var server: Process?
    private var port = 0
    private var serverModel = ""
    private let lock = NSLock()

    enum TranscribeError: LocalizedError {
        case missingBinary, missingModel(String), failed(String)
        var errorDescription: String? {
            switch self {
            case .missingBinary: return "whisper-cpp is not installed (brew install whisper-cpp)"
            case .missingModel(let path): return "Model file not found: \(path)"
            case .failed(let why): return why
            }
        }
    }

    static func binary(_ name: String) -> String? {
        ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    var modelExists: Bool { FileManager.default.fileExists(atPath: Settings.shared.modelPath) }
    var isReady: Bool { modelExists && Transcriber.binary("whisper-cli") != nil }

    private var prompt: String {
        let words = Settings.shared.vocabulary
            .split(whereSeparator: { $0 == "\n" || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return words.isEmpty ? "" : "Glossary: " + words.joined(separator: ", ") + "."
    }

    // MARK: public

    /// Blocking. Call from a background queue.
    func transcribe(wav: URL, duration: Double) throws -> String {
        guard modelExists else { throw TranscribeError.missingModel(Settings.shared.modelPath) }
        if Settings.shared.keepWarm, duration <= 600 {
            do {
                try ensureServer()
                return try viaServer(wav: wav, duration: duration)
            } catch {
                Log.write("transcriber: server path failed (\(error.localizedDescription)), using CLI")
                stopServer()
            }
        }
        return try viaCLI(wav: wav)
    }

    /// Loads the model ahead of the first dictation.
    func warmUp() {
        guard Settings.shared.keepWarm, modelExists else { return }
        DispatchQueue.global(qos: .utility).async {
            do { try self.ensureServer() } catch { Log.write("transcriber: warm-up failed: \(error.localizedDescription)") }
        }
    }

    /// Loudest sample in the file (0...32767).
    static func peak(_ wav: URL) -> Int {
        guard let handle = try? FileHandle(forReadingFrom: wav) else { return Int(Int16.max) }
        defer { try? handle.close() }
        handle.seek(toFileOffset: 44)
        var peak = 0
        while true {
            let chunk = handle.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            chunk.withUnsafeBytes { raw in
                for sample in raw.bindMemory(to: Int16.self) {
                    let magnitude = abs(Int(sample))
                    if magnitude > peak { peak = magnitude }
                }
            }
            if peak > 6000 { break }
        }
        return peak
    }

    /// Phrases Whisper invents when it is handed silence or faint room noise.
    private static let phantoms: Set<String> = [
        "thank you", "thanks", "thank you very much", "thanks for watching", "thank you for watching",
        "you", "bye", "bye bye", "okay", "so", "the", "i", "subtitles by the amara org community",
    ]

    /// Transcribes with guards against silence. Returns raw Whisper text ("" when nothing was said).
    func run(wav: URL, duration: Double) throws -> String {
        let peak = Transcriber.peak(wav)
        if peak < 400 { return "" }   // digital or near silence
        let raw = try transcribe(wav: wav, duration: duration)
        if peak < 3000 {
            // Too quiet to be speech into the mic: drop the stock phrases Whisper makes up.
            let bare = TextProcessor.stripArtifacts(raw).lowercased()
                .components(separatedBy: CharacterSet.letters.union(.whitespaces).inverted).joined()
                .trimmingCharacters(in: .whitespaces)
            if Transcriber.phantoms.contains(bare) { return "" }
        }
        return raw
    }

    /// Converts any audio or video file to the 16 kHz mono WAV Whisper wants.
    static func convert(_ input: URL, to output: URL) throws {
        let process = Process()
        if let ffmpeg = binary("ffmpeg") {
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = ["-nostdin", "-y", "-i", input.path, "-vn", "-ac", "1", "-ar", "16000",
                                 "-c:a", "pcm_s16le", "-map_metadata", "-1", "-bitexact", "-f", "wav", output.path]
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
            process.arguments = ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", input.path, output.path]
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0, FileManager.default.fileExists(atPath: output.path) else {
            try? FileManager.default.removeItem(at: output)
            throw TranscribeError.failed("Could not read audio from \(input.lastPathComponent)")
        }
    }

    // MARK: CLI

    private func viaCLI(wav: URL) throws -> String {
        guard let cli = Transcriber.binary("whisper-cli") else { throw TranscribeError.missingBinary }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        var args = ["-m", Settings.shared.modelPath, "-f", wav.path, "-l", Settings.shared.language,
                    "-np", "-nt", "-sns", "-t", "8"]
        if !prompt.isEmpty { args += ["--prompt", prompt] }
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw TranscribeError.failed("whisper-cli exited with code \(process.terminationStatus)")
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: server

    private func ensureServer() throws {
        lock.lock()
        defer { lock.unlock() }
        let model = Settings.shared.modelPath
        if let server, server.isRunning, serverModel == model { return }
        stopServerLocked()
        guard let binary = Transcriber.binary("whisper-server") else { throw TranscribeError.missingBinary }
        port = Transcriber.freePort()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["-m", model, "--host", "127.0.0.1", "--port", "\(port)", "-t", "8", "-sns"]
        process.currentDirectoryURL = Paths.base
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        server = process
        serverModel = model
        try? "\(process.processIdentifier)".write(to: Paths.serverPid, atomically: true, encoding: .utf8)

        // Wait for the model to finish loading.
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            if !process.isRunning { throw TranscribeError.failed("whisper-server quit while loading the model") }
            if (try? request(path: "/", body: nil, contentType: nil, timeout: 2)) != nil {
                Log.write("transcriber: server ready on port \(port)")
                return
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw TranscribeError.failed("whisper-server did not become ready")
    }

    func stopServer() {
        lock.lock()
        stopServerLocked()
        lock.unlock()
    }

    private func stopServerLocked() {
        if let server, server.isRunning { server.terminate() }
        server = nil
        try? FileManager.default.removeItem(at: Paths.serverPid)
    }

    /// A server left behind by a crash would hold the model in memory forever.
    static func killStaleServer() {
        guard let text = try? String(contentsOf: Paths.serverPid, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-p", "\(pid)", "-o", "comm="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        try? ps.run()
        let name = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        ps.waitUntilExit()
        if name.contains("whisper-server") { kill(pid, SIGTERM) }
        try? FileManager.default.removeItem(at: Paths.serverPid)
    }

    private func viaServer(wav: URL, duration: Double) throws -> String {
        let boundary = "hark-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        field("response_format", "json")
        field("temperature", "0.0")
        field("language", Settings.shared.language)
        if !prompt.isEmpty { field("prompt", prompt) }
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(try Data(contentsOf: wav))
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        let data = try request(path: "/inference", body: body,
                               contentType: "multipart/form-data; boundary=\(boundary)",
                               timeout: max(120, duration * 2))
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String else {
            throw TranscribeError.failed("Unexpected reply from whisper-server")
        }
        return text
    }

    private func request(path: String, body: Data?, contentType: String?, timeout: TimeInterval) throws -> Data {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.timeoutInterval = timeout
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        return try Transcriber.send(request)
    }

    /// Synchronous HTTP, for use on background queues only.
    static func send(_ request: URLRequest) throws -> Data {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<Data, Error> = .failure(TranscribeError.failed("no response"))
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = request.timeoutInterval
        config.timeoutIntervalForResource = request.timeoutInterval
        let session = URLSession(configuration: config)
        session.dataTask(with: request) { data, response, error in
            if let error { result = .failure(error) }
            else if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                result = .failure(TranscribeError.failed("HTTP \(http.statusCode)"))
            } else { result = .success(data ?? Data()) }
            semaphore.signal()
        }.resume()
        semaphore.wait()
        session.finishTasksAndInvalidate()
        return try result.get()
    }

    private static func freePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard bound == 0 else { return 18765 }
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}
