import AVFoundation
import CoreAudio
import Foundation

let usage = """
verbatim-rec: record a call (your mic + the call audio) to a stereo FLAC for verbatim.

usage:
  verbatim-rec record --out <dir> [--title T] [--app <substring>] [--mic <substring>]
                      [--duration SECONDS] [--calendar] [--debug]
  verbatim-rec finalize --out <dir>     convert a crash-left audio.partial.caf to audio.flac
  verbatim-rec devices                  list input devices (* = default)
  verbatim-rec apps                     list processes Core Audio knows (▶ = playing audio now)

record writes <dir>/audio.flac (ch1 = mic, ch2 = call audio) and <dir>/meta.json.
While recording, audio goes to <dir>/audio.partial.caf, which survives crashes; on a clean
stop (Ctrl-C, SIGTERM or --duration) it is converted to audio.flac and removed.
"""

func warn(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
func fail(_ s: String, code: Int32 = 1) -> Never { warn("error: " + s); exit(code) }

// MARK: - argument parsing

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { print(usage); exit(2) }
args.removeFirst()

var opts: [String: String] = [:]
var flags: Set<String> = []
var i = 0
while i < args.count {
    let a = args[i]
    switch a {
    case "--calendar", "--debug": flags.insert(a)
    case "--out", "--title", "--app", "--mic", "--duration":
        guard i + 1 < args.count else { fail("\(a) needs a value", code: 2) }
        opts[a] = args[i + 1]; i += 1
    case "-h", "--help": print(usage); exit(0)
    default: fail("unknown argument \(a)\n\n\(usage)", code: 2)
    }
    i += 1
}

let iso: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.timeZone = .current
    f.formatOptions = [.withInternetDateTime]
    return f
}()

func dbfs(_ sumSquares: Double, _ n: Int) -> String {
    guard n > 0, sumSquares > 0 else { return " -inf" }
    let rms = (sumSquares / Double(n)).squareRoot() / 32768
    return String(format: "%5.1f", 20 * log10(rms))
}

// MARK: - commands

func cmdDevices() {
    let def = defaultInputDeviceID()
    for d in allInputDevices() {
        let mark = d.id == def ? "*" : " "
        print("\(mark) \(d.name)  [\(d.uid)]  \(d.channels)ch  \(Int(d.sampleRate)) Hz")
    }
}

func cmdApps() {
    for p in allAudioProcesses().sorted(by: { ($0.runningOutput ? 0 : 1, $0.name) < ($1.runningOutput ? 0 : 1, $1.name) }) {
        print("\(p.runningOutput ? "▶" : " ") \(p.pid)\t\(p.bundleID.isEmpty ? "-" : p.bundleID)\t\(p.name)")
    }
}

func outDir() -> URL {
    guard let o = opts["--out"] else { fail("--out <dir> is required", code: 2) }
    return URL(fileURLWithPath: (o as NSString).expandingTildeInPath)
}

func cmdFinalize() {
    let dir = outDir()
    let partial = dir.appendingPathComponent("audio.partial.caf")
    let flac = dir.appendingPathComponent("audio.flac")
    guard FileManager.default.fileExists(atPath: partial.path) else { fail("no audio.partial.caf in \(dir.path)") }
    do {
        try convertPartialToFLAC(partial: partial, flac: flac)
        try FileManager.default.removeItem(at: partial)
        let metaURL = dir.appendingPathComponent("meta.json")
        if let data = try? Data(contentsOf: metaURL),
           var meta = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], meta["ended_at"] is NSNull {
            let attrs = try? FileManager.default.attributesOfItem(atPath: flac.path)
            meta["ended_at"] = iso.string(from: (attrs?[.modificationDate] as? Date) ?? Date())
            meta["recovered"] = true
            try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: metaURL)
        }
        print("saved: \(flac.path)")
    } catch {
        fail("could not convert \(partial.path): \(error)")
    }
}

func requestMicAccess() {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: return
    case .notDetermined:
        warn("waiting for you to allow microphone access for verbatim-rec (macOS dialog)…")
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        AVCaptureDevice.requestAccess(for: .audio) { ok = $0; sem.signal() }
        sem.wait()
        if ok { return }
    default: break
    }
    fail("microphone access denied. Allow it for your terminal app in System Settings → Privacy & Security → Microphone, then retry.", code: 3)
}

func cmdRecord() {
    let dir = outDir()
    do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
        fail("cannot create \(dir.path): \(error)")
    }
    let partialURL = dir.appendingPathComponent("audio.partial.caf")
    let flacURL = dir.appendingPathComponent("audio.flac")
    let metaURL = dir.appendingPathComponent("meta.json")
    if FileManager.default.fileExists(atPath: flacURL.path) || FileManager.default.fileExists(atPath: partialURL.path) {
        fail("\(dir.path) already has a recording; use a new --out folder", code: 2)
    }
    var duration: Double? = nil
    if let d = opts["--duration"] {
        guard let v = Double(d), v > 0 else { fail("--duration must be a positive number of seconds", code: 2) }
        duration = v
    }

    requestMicAccess()

    // Mic device
    let devices = allInputDevices()
    let mic: InputDevice
    if let want = opts["--mic"]?.lowercased() {
        guard let m = devices.first(where: { $0.name.lowercased().contains(want) || $0.uid.lowercased().contains(want) }) else {
            fail("no input device matches \(want.debugDescription); see `verbatim-rec devices`", code: 2)
        }
        mic = m
    } else {
        guard let def = defaultInputDeviceID(), let m = devices.first(where: { $0.id == def }) else {
            fail("no default input device (microphone) found", code: 3)
        }
        mic = m
    }
    if mic.name.lowercased().contains("airpods") || mic.uid.lowercased().contains("bluetooth") {
        warn("note: \(mic.name) is a Bluetooth mic; it switches to low-quality call mode. A wired or built-in mic transcribes better.")
    }

    // App filter
    var appName: String? = nil
    var procs: [AudioProcess] = []
    if let want = opts["--app"]?.lowercased() {
        procs = allAudioProcesses().filter { $0.bundleID.lowercased().contains(want) || $0.name.lowercased().contains(want) }
        guard !procs.isEmpty else { fail("no audio process matches \(want.debugDescription); see `verbatim-rec apps`", code: 2) }
        appName = opts["--app"]
    }

    // Calendar
    var title = opts["--title"]
    var calendarEvent: String? = nil
    var attendees: [String] = []
    if flags.contains("--calendar"), let ev = currentCalendarEvent() {
        calendarEvent = ev.title
        attendees = ev.attendees
        if title == nil, !ev.title.isEmpty { title = ev.title }
    }

    let recorder = Recorder(mic: mic, appProcesses: procs)
    let debug = flags.contains("--debug")
    let tty = isatty(STDERR_FILENO) != 0
    let writerQueue = DispatchQueue(label: "verbatim-rec.writer")
    var startedAt = Date()
    var file: PartialCAF? = nil
    var timer: DispatchSourceTimer? = nil
    var micSq = 0.0, callSq = 0.0, levelFrames = 0
    var micPeakEver: Int16 = 0, callPeakEver: Int16 = 0
    var totalFrames = 0
    var lastStatus = Date()
    var stopping = false

    func writeMeta(endedAt: Date?) {
        let meta: [String: Any] = [
            "title": title as Any? ?? NSNull(),
            "started_at": iso.string(from: startedAt),
            "ended_at": endedAt.map { iso.string(from: $0) as Any } ?? NSNull(),
            "app": appName as Any? ?? NSNull(),
            "mic": mic.name,
            "sample_rate": Int(recorder.sampleRate),
            "calendar_event": calendarEvent as Any? ?? NSNull(),
            "attendees": attendees,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: metaURL, options: .atomic)
        }
    }

    func flush() {
        let samples = recorder.drain()
        guard !samples.isEmpty, let file else { return }
        do { try file.write(samples) } catch { warn("write failed: \(error)") }
        var k = 0
        while k + 1 < samples.count {
            let m = Double(samples[k]), c = Double(samples[k + 1])
            micSq += m * m; callSq += c * c
            micPeakEver = max(micPeakEver, samples[k] == .min ? .max : abs(samples[k]))
            callPeakEver = max(callPeakEver, samples[k + 1] == .min ? .max : abs(samples[k + 1]))
            k += 2
        }
        levelFrames += samples.count / 2
        totalFrames += samples.count / 2
    }

    /// Every exit goes through here (on writerQueue): tear down Core Audio first, then finalize files.
    func finish(_ reason: String) {
        recorder.requestAbort()   // unblocks a start() still in progress
        writerQueue.async {
            if stopping { return }
            stopping = true
            timer?.cancel()
            recorder.stop()
            flush()
            if tty && file != nil { warn("") }
            guard let f = file, totalFrames > 0 else {
                try? file?.close()
                try? FileManager.default.removeItem(at: partialURL)
                try? FileManager.default.removeItem(at: metaURL)
                warn("stopped (\(reason)) before any audio was captured; nothing saved.")
                exit(1)
            }
            warn("stopping (\(reason)); writing audio.flac…")
            do {
                try f.close()
                try convertPartialToFLAC(partial: partialURL, flac: flacURL)
                try FileManager.default.removeItem(at: partialURL)
            } catch {
                warn("error: could not finalize FLAC (\(error)); the raw recording is kept at \(partialURL.path)")
                writeMeta(endedAt: Date())
                exit(1)
            }
            writeMeta(endedAt: Date())
            if callPeakEver < 4 {
                warn("warning: the call-audio channel was silent the whole time. If nothing was playing that's fine; "
                    + "otherwise check System Settings → Privacy & Security → Screen & System Audio Recording.")
            }
            if micPeakEver < 4 {
                warn("warning: the microphone channel was silent the whole time (muted mic, wrong --mic, or no mic permission).")
            }
            print("saved: \(flacURL.path)")
            exit(0)
        }
    }

    // Stop requests are honoured from the very start, including while the audio device is starting.
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    signal(SIGHUP, SIG_IGN)
    var sources: [DispatchSourceSignal] = []
    for (sig, name) in [(SIGINT, "Ctrl-C"), (SIGTERM, "SIGTERM"), (SIGHUP, "SIGHUP")] {
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler { finish(name) }
        src.resume()
        sources.append(src)
    }
    let parentWatch = watchParent { finish("launcher exited") }

    warn("starting audio… (first run: macOS asks to allow microphone and system audio recording for verbatim-rec)")
    writerQueue.async {
        let attempts: Int, latency: Double
        do {
            (attempts, latency) = try recorder.start(log: { warn($0) })
        } catch is Recorder.Aborted {
            return   // finish() is already queued behind us
        } catch let e as Recorder.StartTimeout {
            recorder.stop()
            try? FileManager.default.removeItem(at: metaURL)
            warn("error: \(e) (no audio from Core Audio). Microphone/System Audio permissions look fine if earlier "
                + "recordings worked; Core Audio itself is stuck. Close other apps using audio and retry; last resort: "
                + "`sudo killall coreaudiod` (restarts macOS audio, a second of silence).")
            exit(4)
        } catch {
            recorder.stop()
            try? FileManager.default.removeItem(at: metaURL)
            warn("error: could not start recording: \(error). If you denied System Audio Recording, allow it in "
                + "System Settings → Privacy & Security → Screen & System Audio Recording.")
            exit(3)
        }
        if stopping { return }
        startedAt = Date()
        do { file = try PartialCAF(url: partialURL, sampleRate: recorder.sampleRate) } catch {
            recorder.stop(); fail("cannot write \(partialURL.path): \(error)")
        }
        writeMeta(endedAt: nil)
        if debug {
            warn(String(format: "audio started after %.2f s (attempt %d); input streams %@; sample rate %d; tap: %@",
                        latency, attempts, recorder.describeStreams(), Int(recorder.sampleRate),
                        procs.isEmpty ? "all system audio" : procs.map(\.name).joined(separator: ", ")))
        }
        warn("recording to \(dir.path)  (mic: \(mic.name); call audio: \(appName ?? "all system audio")). Ctrl-C to stop.")
        if let duration {
            writerQueue.asyncAfter(deadline: .now() + duration) { finish("duration reached") }
        }
        let t = DispatchSource.makeTimerSource(queue: writerQueue)
        t.schedule(deadline: .now() + 0.25, repeating: 0.25)
        t.setEventHandler {
            if stopping { return }
            flush()
            if Date().timeIntervalSince(lastStatus) >= 1 {
                let secs = Int(Double(totalFrames) / recorder.sampleRate)
                let line = String(format: "● REC %02d:%02d:%02d   mic %@ dBFS   call %@ dBFS",
                                  secs / 3600, (secs / 60) % 60, secs % 60, dbfs(micSq, levelFrames), dbfs(callSq, levelFrames))
                FileHandle.standardError.write(Data((tty ? "\r" + line + "  " : line + "\n").utf8))
                micSq = 0; callSq = 0; levelFrames = 0
                lastStatus = Date()
            }
        }
        timer = t
        t.resume()
    }
    withExtendedLifetime((sources, parentWatch)) { dispatchMain() }
}

switch command {
case "record":
    relaunchAsResponsibleProcessIfNeeded()
    cmdRecord()
case "finalize": cmdFinalize()
case "devices": cmdDevices()
case "apps": cmdApps()
case "-h", "--help", "help": print(usage)
default: fail("unknown command \(command)\n\n\(usage)", code: 2)
}
