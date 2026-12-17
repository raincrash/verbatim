import Darwin
import Foundation

/// macOS asks the *responsible* app (Terminal, iTerm, an IDE…) for microphone / system-audio permission, not
/// this binary, and refuses system audio outright if that app has no NSAudioCaptureUsageDescription. So `record`
/// re-launches itself with responsibility disclaimed: macOS then shows its own prompt for "verbatim-rec"
/// (using the usage strings embedded in this binary) and remembers the answer for it. Consent is unchanged —
/// the user still has to click Allow.
private typealias DisclaimFn = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32

func relaunchAsResponsibleProcessIfNeeded() {
    let env = ProcessInfo.processInfo.environment
    if env["VERBATIM_REC_CHILD"] != nil { return }
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") else { return }
    let disclaim = unsafeBitCast(sym, to: DisclaimFn.self)

    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    guard disclaim(&attr, 1) == 0 else { return }

    var exe = [CChar](repeating: 0, count: Int(PATH_MAX))
    var size = UInt32(exe.count)
    guard _NSGetExecutablePath(&exe, &size) == 0 else { return }

    let argv = CommandLine.arguments.map { strdup($0) } + [nil]
    var envp = env.map { strdup("\($0.key)=\($0.value)") }
    envp.append(strdup("VERBATIM_REC_CHILD=\(getpid())"))
    envp.append(nil)
    defer { argv.forEach { free($0) }; envp.forEach { free($0) } }

    var pid: pid_t = 0
    guard posix_spawn(&pid, exe, nil, &attr, argv, envp) == 0 else { return }   // fall back to running in-process

    // Forward stop signals to the child; it finalizes the file and exits.
    for sig in [SIGINT, SIGTERM, SIGHUP] { signal(sig, SIG_IGN) }
    var sources: [DispatchSourceSignal] = []
    for sig in [SIGINT, SIGTERM, SIGHUP] {
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler { kill(pid, sig == SIGHUP ? SIGTERM : sig) }
        src.resume()
        sources.append(src)
    }
    DispatchQueue.global().async {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        exit(code)
    }
    withExtendedLifetime(sources) { dispatchMain() }
}

/// In the child: if the launcher dies (e.g. kill -9), stop cleanly instead of recording forever.
func watchParent(onExit: @escaping () -> Void) -> DispatchSourceProcess? {
    guard let s = ProcessInfo.processInfo.environment["VERBATIM_REC_CHILD"], let ppid = pid_t(s) else { return nil }
    let src = DispatchSource.makeProcessSource(identifier: ppid, eventMask: .exit, queue: .main)
    src.setEventHandler(handler: onExit)
    src.resume()
    if getppid() != ppid { onExit() }
    return src
}
