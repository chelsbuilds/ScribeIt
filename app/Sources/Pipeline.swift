import Foundation

/// Runs the Python helper (process.py via uv): transcription and voice enrollment.
enum Pipeline {
    struct Output { var transcript: String; var duration: Double }

    static func uvPath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/uv", "/opt/homebrew/bin/uv", "/usr/local/bin/uv"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Run process.py with arguments. Returns exit status, stdout, and the tail of stderr.
    private static func run(_ args: [String], onStage: @escaping @Sendable (String) -> Void) async throws -> (Int32, Data, String) {
        guard let uv = uvPath() else { throw err("uv not found. Install it with: brew install uv") }
        guard let script = Bundle.main.url(forResource: "process", withExtension: "py") else {
            throw err("process.py missing from the app bundle.")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: uv)
        p.arguments = ["run", "--script", script.path] + args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        env["TOKENIZERS_PARALLELISM"] = "false"
        p.environment = env
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        let tail = Tail()
        errPipe.fileHandleForReading.readabilityHandler = { h in
            tail.append(h.availableData)
            if let s = tail.lastStage() { onStage(s) }
        }
        let out = Collector()
        outPipe.fileHandleForReading.readabilityHandler = { h in out.append(h.availableData) }

        let status: Int32 = await withCheckedContinuation { cont in
            p.terminationHandler = { cont.resume(returning: $0.terminationStatus) }
            do { try p.run() } catch { tail.append(Data("\(error)".utf8)); cont.resume(returning: -1) }
        }
        errPipe.fileHandleForReading.readabilityHandler = nil
        outPipe.fileHandleForReading.readabilityHandler = nil
        out.append(outPipe.fileHandleForReading.readDataToEndOfFile())
        return (status, out.data, tail.last(600))
    }

    static func transcribe(dir: URL, config: Config, onStage: @escaping @Sendable (String) -> Void = { _ in }) async throws -> Output {
        var args = [dir.path, "--model", config.model, "--mode", config.mode]
        if let l = config.language, !l.isEmpty { args += ["--language", l] }
        let (status, _, errTail) = try await run(args, onStage: onStage)
        let resultURL = dir.appendingPathComponent("result.json")
        guard status == 0, let data = try? Data(contentsOf: resultURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw err("Transcription failed. " + errTail)
        }
        return Output(transcript: (obj["transcript"] as? String) ?? "", duration: (obj["duration"] as? Double) ?? 0)
    }

    /// Build the voice profile from a recording of the user reading the passage.
    static func enroll(file: URL, onStage: @escaping @Sendable (String) -> Void = { _ in }) async throws -> (ok: Bool, message: String) {
        let (status, out, errTail) = try await run(["--enroll", file.path], onStage: onStage)
        let line = String(decoding: out, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? ""
        guard status == 0, let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            throw err("Couldn't learn your voice. " + errTail)
        }
        return ((obj["ok"] as? Bool) ?? false, (obj["message"] as? String) ?? "")
    }

    private static func err(_ m: String) -> NSError {
        NSError(domain: "Transcribe", code: 2, userInfo: [NSLocalizedDescriptionKey: m])
    }

    private final class Collector: @unchecked Sendable {
        private(set) var data = Data(); private let lock = NSLock()
        func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    }

    private final class Tail: @unchecked Sendable {
        private var buf = Data(); private let lock = NSLock()
        private var lastSent = ""
        func append(_ d: Data) { lock.lock(); buf.append(d); if buf.count > 8000 { buf = buf.suffix(8000) }; lock.unlock() }
        func lastStage() -> String? {
            lock.lock(); defer { lock.unlock() }
            let s = String(decoding: buf, as: UTF8.self)
            guard let r = s.range(of: "STAGE:", options: .backwards) else { return nil }
            let line = s[r.upperBound...].prefix { $0 != "\n" }.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, line != lastSent, s[r.upperBound...].contains("\n") else { return nil }
            lastSent = line
            return line
        }
        func last(_ n: Int) -> String {
            lock.lock(); defer { lock.unlock() }
            let s = String(decoding: buf, as: UTF8.self)
            return String(s.suffix(n)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
