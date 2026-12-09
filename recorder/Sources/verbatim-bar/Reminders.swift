import CoreAudio
import EventKit
import Foundation

/// Fires `onMicStarted` when the default input device starts being used by any app (a call starting),
/// re-attaching when the default input changes. Reading this property needs no microphone permission.
final class MicWatcher {
    var onChange: ((Bool) -> Void)?
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var runningAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private var defaultAddr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private lazy var runningListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        guard let self else { return }
        self.onChange?(self.isRunning)
    }
    private lazy var defaultListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.attach()
    }

    func start() {
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultAddr, .main, defaultListener)
        attach()
    }

    var isRunning: Bool {
        guard device != kAudioObjectUnknown else { return false }
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let err = AudioObjectGetPropertyData(device, &runningAddr, 0, nil, &size, &running)
        return err == noErr && running != 0
    }

    private func attach() {
        if device != kAudioObjectUnknown {
            AudioObjectRemovePropertyListenerBlock(device, &runningAddr, .main, runningListener)
        }
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defaultAddr, 0, nil, &size, &id)
        device = id
        if device != kAudioObjectUnknown {
            AudioObjectAddPropertyListenerBlock(device, &runningAddr, .main, runningListener)
        }
        appLog("mic watcher: default input \(device), running=\(isRunning)")
        onChange?(isRunning)
    }
}

/// Every minute, looks for calendar events starting now that look like calls (attendees or a video link).
final class CalendarWatcher {
    var onEventStarting: ((EKEvent) -> Void)?
    private let store = EKEventStore()
    private var timer: Timer?
    private var notified = Set<String>()
    private static let videoHosts = ["zoom.us", "meet.google.com", "teams.microsoft.com", "teams.live.com"]

    var authorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    func start() {
        guard timer == nil else { return }
        let status = EKEventStore.authorizationStatus(for: .event)
        if status == .notDetermined {
            store.requestFullAccessToEvents { granted, error in
                appLog("calendar access granted=\(granted) \(error.map { "\($0)" } ?? "")")
                DispatchQueue.main.async { if granted { self.store.reset() } }
            }
        } else {
            appLog("calendar authorization status=\(status.rawValue)")
        }
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.check() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        check()
    }

    func stop() { timer?.invalidate(); timer = nil }

    private func check() {
        guard authorized else { return }
        let now = Date()
        // Starting within the next minute, or started up to 2 minutes ago (covers sleep / timer drift).
        let pred = store.predicateForEvents(withStart: now.addingTimeInterval(-120), end: now.addingTimeInterval(60), calendars: nil)
        for ev in store.events(matching: pred) {
            guard !ev.isAllDay, let start = ev.startDate,
                  start >= now.addingTimeInterval(-120), start <= now.addingTimeInterval(60),
                  Self.looksLikeCall(ev) else { continue }
            let key = "\(ev.calendarItemIdentifier)@\(start.timeIntervalSince1970)"
            if notified.insert(key).inserted {
                let delay = max(0, start.timeIntervalSince(now))
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.onEventStarting?(ev) }
            }
        }
    }

    static func looksLikeCall(_ ev: EKEvent) -> Bool {
        if let a = ev.attendees, !a.isEmpty { return true }
        let text = [ev.url?.absoluteString, ev.notes, ev.location].compactMap { $0 }.joined(separator: " ").lowercased()
        return videoHosts.contains { text.contains($0) }
    }
}
