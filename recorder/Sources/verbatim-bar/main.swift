import AppKit
import EventKit
import ServiceManagement
import UserNotifications

// Verbatim.app — menu bar front end for `verbatim record`: start/stop, live levels, reminders when a call
// starts (mic in use or a calendar meeting), and a notification when the summary is ready.
// URL scheme: verbatim://start?title=…, verbatim://stop (Shortcuts, Raycast, testing).

private let remindKey = "remindOnCallStart"
private let recordingsDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/verbatim/recordings")

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var jobs: [Job] = []
    private var outputDir = URL(fileURLWithPath: ("~/Projects/verbatim/output" as NSString).expandingTildeInPath)
    private let mic = MicWatcher()
    private let calendar = CalendarWatcher()
    private var micPending: DispatchWorkItem?
    private var lastMicPrompt = Date.distantPast
    private var notificationsAllowed = false
    private var pendingPrompt: (title: String?, text: String, expires: Date)?
    private var tick: Timer?
    private var recordingRow: NSMenuItem?
    private var levelsRow: NSMenuItem?

    private var recording: Job? { jobs.first { $0.isRecording } }
    private var processing: [Job] { jobs.filter { $0.state == .processing } }
    private var remind: Bool {
        get { UserDefaults.standard.object(forKey: remindKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: remindKey) }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        appLog("launched \(Bundle.main.bundlePath)")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        refreshIcon()

        DispatchQueue.global().async {
            let dir = CLI.outputDir()
            DispatchQueue.main.async { self.outputDir = dir; appLog("output_dir \(dir.path)") }
        }
        setUpNotifications()
        mic.onChange = { [weak self] running in self?.micChanged(running) }
        mic.start()
        calendar.onEventStarting = { [weak self] ev in self?.eventStarting(ev) }
        if remind { calendar.start() }

        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.everySecond() }
        RunLoop.main.add(t, forMode: .common)   // keeps running while the menu is open
        tick = t
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard recording != nil || !processing.isEmpty else { return .terminateNow }
        let a = NSAlert()
        a.messageText = recording != nil ? "A recording is running." : "A summary is still being made."
        a.informativeText = "Quitting Verbatim stops the recording (the audio is kept) and leaves processing running in the background without a notification."
        a.addButton(withTitle: "Quit")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() != .alertFirstButtonReturn { return .terminateCancel }
        recording?.stop()
        return .terminateNow
    }

    // MARK: URL scheme

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "verbatim" {
            let action = url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let title = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "title" }?.value
            appLog("url \(url.absoluteString)")
            switch action {
            case "start": startRecording(title: title)
            case "stop": stopRecording()
            case "toggle": recording == nil ? startRecording(title: title) : stopRecording()
            default: break
            }
        }
    }

    // MARK: Recording

    private func startRecording(title: String?) {
        if let r = recording { appLog("already recording (\(r.title))"); return }
        clearPrompt()
        let job = Job(title: title)
        job.onChange = { [weak self] _ in self?.refreshIcon(); self?.refreshLiveRows() }
        job.onFinish = { [weak self] j in self?.jobFinished(j) }
        do {
            try job.start()
            jobs.append(job)
        } catch {
            appLog("start failed: \(error)")
            alert("Couldn't start recording", error.localizedDescription)
        }
        refreshIcon()
    }

    private func stopRecording() {
        recording?.stop()
        refreshIcon()
    }

    private func jobFinished(_ job: Job) {
        jobs.removeAll { $0 === job }
        refreshIcon()
        if job.state == .done, let folder = job.doneFolder {
            let summary = folder.appendingPathComponent("summary.md")
            notify(id: "done-\(job.id)", title: "Summary ready: \(job.title)", body: "Click to open the summary.",
                   info: ["open": FileManager.default.fileExists(atPath: summary.path) ? summary.path : folder.path])
        } else {
            notify(id: "failed-\(job.id)", title: "verbatim failed — see log",
                   body: "\(job.title) (exit \(job.exitCode)). The audio is kept in the recordings folder.",
                   info: ["open": job.logURL.path])
        }
    }

    // MARK: Reminders

    private func micChanged(_ running: Bool) {
        micPending?.cancel()
        guard running, remind, recording == nil else { return }
        // Our own recorder turns the mic on too, and finalizing/processing can still hold it briefly.
        if let last = jobs.compactMap({ $0.stoppedAt }).max(), Date().timeIntervalSince(last) < 20 { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.mic.isRunning, self.recording == nil, self.remind,
                  Date().timeIntervalSince(self.lastMicPrompt) > 600 else { return }
            self.lastMicPrompt = Date()
            self.promptToRecord(title: nil, text: "Looks like a call started — record it?")
        }
        micPending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private func eventStarting(_ ev: EKEvent) {
        guard remind, recording == nil else { return }
        let title = ev.title?.trimmingCharacters(in: .whitespaces).nilIfEmpty ?? "Meeting"
        lastMicPrompt = Date()   // don't double-prompt when the mic comes on a moment later
        promptToRecord(title: title, text: "\(title) is starting — record it?")
    }

    private func promptToRecord(title: String?, text: String) {
        appLog("prompt: \(text)")
        recheckNotifications()
        var info: [String: String] = ["record": "1"]
        if let title { info["title"] = title }
        if notificationsAllowed {
            notify(id: "call-\(UUID())", title: text, body: title == nil ? "Click Record to start Verbatim." : "Click Record to start Verbatim with this title.",
                   info: info, category: "CALL")
        }
        // Always flag it in the menu bar too (notifications may be off, or missed).
        pendingPrompt = (title, text, Date().addingTimeInterval(180))
        refreshIcon()
    }

    private func clearPrompt() {
        pendingPrompt = nil
        refreshIcon()
    }

    // MARK: Notifications

    private func setUpNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let record = UNNotificationAction(identifier: "RECORD", title: "Record", options: [])
        let ignore = UNNotificationAction(identifier: "IGNORE", title: "Not now", options: [])
        center.setNotificationCategories([UNNotificationCategory(identifier: "CALL", actions: [record, ignore], intentIdentifiers: [])])
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            appLog("notifications granted=\(granted) \(error.map { "\($0)" } ?? "")")
            DispatchQueue.main.async { self.notificationsAllowed = granted }
        }
    }

    private func notify(id: String, title: String, body: String, info: [String: String], category: String? = nil) {
        guard notificationsAllowed else {
            appLog("notification (not allowed): \(title)")
            if info["record"] == nil {   // fall back: a short-lived title in the menu bar
                statusItem.button?.title = " " + (title.hasPrefix("Summary") ? "Summary ready" : "verbatim failed")
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.refreshIcon() }
            }
            return
        }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        c.userInfo = info
        if let category { c.categoryIdentifier = category }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil)) { err in
            if let err { appLog("notify failed: \(err)") }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let action = response.actionIdentifier
        DispatchQueue.main.async {
            if info["record"] != nil {
                if action == "RECORD" || action == UNNotificationDefaultActionIdentifier {
                    self.startRecording(title: info["title"] as? String)
                } else {
                    self.clearPrompt()
                }
            } else if let path = info["open"] as? String {
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            }
            completionHandler()
        }
    }

    // MARK: Menu bar

    private func everySecond() {
        if let p = pendingPrompt, p.expires < Date() { pendingPrompt = nil }
        refreshIcon()
        refreshLiveRows()
    }

    private func refreshIcon() {
        guard let button = statusItem?.button else { return }
        let symbol: String
        var tint: NSColor?
        if recording != nil { symbol = "record.circle.fill"; tint = .systemRed }
        else if !processing.isEmpty { symbol = "hourglass" }
        else { symbol = "waveform" }
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "Verbatim")
        if let tint, let img {
            let cfg = NSImage.SymbolConfiguration(paletteColors: [tint])
            button.image = img.withSymbolConfiguration(cfg)
        } else {
            img?.isTemplate = true
            button.image = img
        }
        if let r = recording { button.title = r.state == .recording ? " " + r.elapsed : "" }
        else if pendingPrompt != nil { button.title = " ● Call?" }
        else if !(button.title.hasPrefix(" Summary") || button.title.hasPrefix(" verbatim")) { button.title = "" }
        button.imagePosition = .imageLeading
    }

    private func refreshLiveRows() {
        guard let r = recording else { return }
        recordingRow?.title = r.state == .starting ? "● Starting recorder…" : "● Recording \(r.elapsed)"
        levelsRow?.title = "mic \(shortDB(r.micDB)) dB · call \(shortDB(r.callDB)) dB"
    }

    private func shortDB(_ s: String) -> String {
        guard let v = Double(s) else { return s }
        return String(format: "%.0f", v)
    }

    private func recheckNotifications() {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let ok = s.authorizationStatus == .authorized || s.authorizationStatus == .provisional
            DispatchQueue.main.async { self.notificationsAllowed = ok }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        recheckNotifications()
        menu.removeAllItems()
        recordingRow = nil; levelsRow = nil

        if let p = pendingPrompt {
            menu.addItem(item("Record: \(p.title ?? "this call")", #selector(recordPrompted)))
            menu.addItem(item("Dismiss reminder", #selector(dismissPrompt)))
            menu.addItem(.separator())
        }
        if let r = recording {
            let row = info("")
            let levels = info("")
            recordingRow = row; levelsRow = levels
            if let t = r.requestedTitle { menu.addItem(info(t)) }
            menu.addItem(row)
            menu.addItem(levels)
            refreshLiveRows()
            menu.addItem(item("Stop & Summarize", #selector(stopClicked), key: "s"))
        } else {
            menu.addItem(item("Start Recording", #selector(startClicked), key: "r"))
            menu.addItem(item("Start Recording with Title…", #selector(startWithTitleClicked)))
        }
        for j in processing { menu.addItem(info("Processing: \(j.title)…")) }
        menu.addItem(.separator())

        let recent = NSMenuItem(title: "Recent Summaries", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let summaries = recentSummaries()
        if summaries.isEmpty { sub.addItem(info("No summaries yet")) }
        for s in summaries {
            let mi = item(s.deletingLastPathComponent().lastPathComponent, #selector(openPath(_:)))
            mi.representedObject = s
            sub.addItem(mi)
        }
        sub.addItem(.separator())
        let openOut = item("Open Output Folder", #selector(openPath(_:)))
        openOut.representedObject = outputDir
        sub.addItem(openOut)
        recent.submenu = sub
        menu.addItem(recent)
        menu.addItem(.separator())

        let remindItem = item("Remind me when a call starts", #selector(toggleRemind))
        remindItem.state = remind ? .on : .off
        menu.addItem(remindItem)
        let login = item("Open at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        if !notificationsAllowed {
            menu.addItem(item("Allow Notifications…", #selector(openNotificationSettings)))
        }
        menu.addItem(.separator())
        let openRec = item("Open Recordings Folder", #selector(openPath(_:)))
        openRec.representedObject = recordingsDir
        menu.addItem(openRec)
        let openLogs = item("Open Logs", #selector(openPath(_:)))
        openLogs.representedObject = logDir
        menu.addItem(openLogs)
        menu.addItem(item("Quit Verbatim", #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))
    }

    private func item(_ title: String, _ action: Selector, key: String = "", target: AnyObject? = nil) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: key)
        mi.target = target ?? self
        return mi
    }

    private func info(_ title: String) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        mi.isEnabled = false
        return mi
    }

    private func recentSummaries() -> [URL] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: outputDir, includingPropertiesForKeys: nil) else { return [] }
        let found: [(URL, Date)] = dirs.compactMap { d in
            let s = d.appendingPathComponent("summary.md")
            guard let attrs = try? fm.attributesOfItem(atPath: s.path), let m = attrs[.modificationDate] as? Date else { return nil }
            return (s, m)
        }
        return found.sorted { $0.1 > $1.1 }.prefix(8).map { $0.0 }
    }

    // MARK: Actions

    @objc private func startClicked() { startRecording(title: nil) }
    @objc private func stopClicked() { stopRecording() }
    @objc private func dismissPrompt() { clearPrompt() }

    @objc private func recordPrompted() {
        let title = pendingPrompt?.title
        startRecording(title: title)
    }

    @objc private func startWithTitleClicked() {
        let a = NSAlert()
        a.messageText = "Start recording"
        a.informativeText = "Title for this recording (leave empty to use the calendar event):"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "e.g. Weekly sync with Acme"
        a.accessoryView = field
        a.addButton(withTitle: "Record")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        startRecording(title: field.stringValue)
    }

    @objc private func toggleRemind() {
        remind.toggle()
        if remind { calendar.start() } else { calendar.stop(); clearPrompt() }
    }

    @objc private func toggleLogin() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() } else { try svc.register() }
            appLog("login item status \(svc.status.rawValue)")
            if svc.status == .requiresApproval {
                alert("Approve Verbatim in System Settings", "Open General → Login Items & Extensions and allow Verbatim.")
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch {
            appLog("login item error: \(error)")
            alert("Couldn't change Open at Login", error.localizedDescription)
        }
    }

    @objc private func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=dev.verbatim.bar") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openPath(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        try? FileManager.default.createDirectory(at: url.hasDirectoryPath || url.pathExtension.isEmpty ? url : url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    private func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
