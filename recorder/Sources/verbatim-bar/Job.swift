import Darwin
import Foundation

let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/verbatim")

/// Appends a line to ~/Library/Logs/verbatim/app.log (the app's own diagnostics).
func appLog(_ message: String) {
    try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    let url = logDir.appendingPathComponent("app.log")
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// The `verbatim` CLI: ~/.local/bin/verbatim, else whatever `which` finds on an extended PATH.
enum CLI {
    static let extraPath = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"].map { ($0 as NSString).expandingTildeInPath }

    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (extraPath + [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]).joined(separator: ":")
        env["PYTHONUNBUFFERED"] = "1"   // stream "Done:" etc. into the log as it happens
        return env
    }

    static var executable: URL? {
        let local = URL(fileURLWithPath: ("~/.local/bin/verbatim" as NSString).expandingTildeInPath)
        if FileManager.default.isExecutableFile(atPath: local.path) { return local }
        for dir in (environment["PATH"] ?? "").split(separator: ":") {
            let p = URL(fileURLWithPath: String(dir)).appendingPathComponent("verbatim")
            if FileManager.default.isExecutableFile(atPath: p.path) { return p }
        }
        return nil
    }

    /// output_dir from `verbatim config` (line `  output_dir = '/path'`).
    static func outputDir() -> URL {
        let fallback = URL(fileURLWithPath: ("~/Projects/verbatim/output" as NSString).expandingTildeInPath)
        guard let exe = executable else { return fallback }
        let p = Process()
        p.executableURL = exe
        p.arguments = ["config"]
        p.environment = environment
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return fallback }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("output_dir"), let eq = t.firstIndex(of: "=") else { continue }
            var v = t[t.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if v.count >= 2, let f = v.first, f == "'" || f == "\"" { v = String(v.dropFirst().dropLast()) }
            if !v.isEmpty { return URL(fileURLWithPath: (v as NSString).expandingTildeInPath) }
        }
        return fallback
    }
}

/// One `verbatim record` run: recording → processing (transcribe + summarize) → done / failed.
final class Job {
    enum State { case starting, recording, processing, done, failed }

    let id = UUID()
    let requestedTitle: String?
    let logURL: URL
    let started = Date()
    private(set) var state: State = .starting
    private(set) var elapsed = "00:00:00"
    private(set) var micDB = "–", callDB = "–"
    private(set) var savedTitle: String?
    private(set) var doneFolder: URL?
    private(set) var recordingFolder: URL?
    private(set) var exitCode: Int32 = 0
    private(set) var stoppedAt: Date?

    var onChange: ((Job) -> Void)?
    var onFinish: ((Job) -> Void)?

    private let process = Process()
    private var logHandle: FileHandle?
    private var activity: NSObjectProtocol?   // keeps App Nap from throttling us (and the child) while a job runs
    private var buffer = ""

    var title: String { savedTitle ?? requestedTitle ?? "Recording" }
    var isRecording: Bool { state == .starting || state == .recording }

    init(title: String?) {
        requestedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        logURL = logDir.appendingPathComponent("\(stamp.string(from: Date())).log")
    }

    func start() throws {
        guard let exe = CLI.executable else {
            throw NSError(domain: "verbatim", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "The verbatim command was not found. Install it with `uv tool install --editable .` in the verbatim repo."])
        }
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        logHandle = try FileHandle(forWritingTo: logURL)

        var args = ["record"]
        if let t = requestedTitle { args += ["--title", t] }
        process.executableURL = exe
        process.arguments = args
        process.environment = CLI.environment
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        process.qualityOfService = .userInitiated
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                         reason: "verbatim recording / summarizing")
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            DispatchQueue.main.async { self?.consume(data) }
        }
        process.terminationHandler = { [weak self] p in
            DispatchQueue.main.async { self?.finished(p.terminationStatus) }
        }
        try process.run()
        // Own process group, so nothing aimed at the app's group (or a terminal) reaches the recording.
        setpgid(process.processIdentifier, process.processIdentifier)
        appLog("started pid \(process.processIdentifier) \(exe.path) \(args) → \(logURL.path)")
    }

    /// Stop recording: SIGINT to python only; it forwards to the recorder, finalizes, then processes.
    func stop() {
        guard isRecording, process.isRunning else { return }
        kill(process.processIdentifier, SIGINT)
        stoppedAt = Date()
        state = .processing
        appLog("SIGINT → pid \(process.processIdentifier)")
        onChange?(self)
    }

    private func consume(_ data: Data) {
        logHandle?.write(data)
        buffer += String(decoding: data, as: UTF8.self)
        while let r = buffer.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            let line = String(buffer[..<r]).trimmingCharacters(in: .whitespaces)
            buffer = String(buffer[buffer.index(after: r)...])
            if !line.isEmpty { parse(line) }
        }
        if buffer.contains("● REC") && buffer.contains("call") && buffer.hasSuffix("dBFS") { parse(buffer) }
    }

    private func parse(_ line: String) {
        if let r = line.range(of: "● REC ") {
            // ● REC 00:01:23   mic -30.1 dBFS   call -18.2 dBFS
            let parts = line[r.upperBound...].split(separator: " ", omittingEmptySubsequences: true)
            if parts.count >= 1 { elapsed = String(parts[0]) }
            if let i = parts.firstIndex(of: "mic"), i + 1 < parts.count { micDB = String(parts[i + 1]) }
            if let i = parts.firstIndex(of: "call"), i + 1 < parts.count { callDB = String(parts[i + 1]) }
            if state == .starting { state = .recording }
        } else if line.hasPrefix("Recording to ") {
            let rest = line.dropFirst("Recording to ".count)
            let path = rest.components(separatedBy: " — ").first ?? String(rest)
            recordingFolder = URL(fileURLWithPath: path)
        } else if line.hasPrefix("Saved "), let open = line.range(of: " (", options: .backwards), line.hasSuffix(").") {
            savedTitle = String(line[open.upperBound..<line.index(line.endIndex, offsetBy: -2)])
            if state != .processing { stoppedAt = Date(); state = .processing }   // e.g. recorder stopped by itself
        } else if line.hasPrefix("Done: ") {
            doneFolder = URL(fileURLWithPath: String(line.dropFirst("Done: ".count)))
        } else {
            return
        }
        onChange?(self)
    }

    private func finished(_ status: Int32) {
        if !buffer.isEmpty { parse(buffer.trimmingCharacters(in: .whitespaces)); buffer = "" }
        exitCode = status
        state = (status == 0 && doneFolder != nil) ? .done : .failed
        try? logHandle?.close()
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        appLog("pid \(process.processIdentifier) exited \(status) → \(state)")
        onChange?(self)
        onFinish?(self)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
