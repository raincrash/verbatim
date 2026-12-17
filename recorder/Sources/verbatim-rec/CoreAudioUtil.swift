import AppKit
import CoreAudio
import Foundation

struct CAError: Error, CustomStringConvertible {
    let what: String
    let status: OSStatus
    var description: String { "\(what) failed (OSStatus \(status) \(fourCC(status)))" }
}

func fourCC(_ s: OSStatus) -> String {
    let n = UInt32(bitPattern: s)
    let bytes = [24, 16, 8, 0].map { UInt8((n >> UInt32($0)) & 0xFF) }
    guard bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) else { return "" }
    return "'" + String(bytes: bytes, encoding: .ascii)! + "'"
}

func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw CAError(what: what, status: status) }
}

func address(_ selector: AudioObjectPropertySelector,
             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
             _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
}

func getValue<T: BitwiseCopyable>(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector,
                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, default def: T) throws -> T {
    var addr = address(selector, scope)
    var value = def
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutableBytes(of: &value) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0.baseAddress!) }
    try check(status, "get property \(fourCC(OSStatus(bitPattern: selector)))")
    return value
}

func getArray<T: BitwiseCopyable>(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector,
                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, zero: T) throws -> [T] {
    var addr = address(selector, scope)
    var size: UInt32 = 0
    try check(AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &size), "get property size")
    let count = Int(size) / MemoryLayout<T>.stride
    if count == 0 { return [] }
    var items = [T](repeating: zero, count: count)
    let status = items.withUnsafeMutableBytes { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0.baseAddress!) }
    try check(status, "get property array")
    return items
}

func getString(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector,
               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String? {
    var addr = address(selector, scope)
    var ref: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = withUnsafeMutablePointer(to: &ref) {
        AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0)
    }
    guard status == noErr, let ref else { return nil }
    return ref.takeRetainedValue() as String
}

// MARK: - Devices

struct InputDevice {
    let id: AudioObjectID
    let name: String
    let uid: String
    let channels: Int
    let sampleRate: Double
}

func inputChannelCount(_ dev: AudioObjectID) -> Int {
    var addr = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, raw) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return list.reduce(0) { $0 + Int($1.mNumberChannels) }
}

func allInputDevices() -> [InputDevice] {
    let ids = (try? getArray(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, zero: AudioObjectID(0))) ?? []
    return ids.compactMap { id in
        let ch = inputChannelCount(id)
        guard ch > 0, let uid = getString(id, kAudioDevicePropertyDeviceUID) else { return nil }
        let name = getString(id, kAudioObjectPropertyName) ?? uid
        let rate = (try? getValue(id, kAudioDevicePropertyNominalSampleRate, default: Float64(0))) ?? 0
        return InputDevice(id: id, name: name, uid: uid, channels: ch, sampleRate: rate)
    }
}

func defaultInputDeviceID() -> AudioObjectID? {
    let id = try? getValue(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, default: AudioObjectID(0))
    return (id ?? 0) == 0 ? nil : id
}

// MARK: - Processes (for --app and `apps`)

struct AudioProcess {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String
    let name: String
    let runningOutput: Bool
}

func allAudioProcesses() -> [AudioProcess] {
    let ids = (try? getArray(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, zero: AudioObjectID(0))) ?? []
    return ids.map { id in
        let pid = (try? getValue(id, kAudioProcessPropertyPID, default: pid_t(-1))) ?? -1
        let bundle = getString(id, kAudioProcessPropertyBundleID) ?? ""
        let running = ((try? getValue(id, kAudioProcessPropertyIsRunningOutput, default: UInt32(0))) ?? 0) != 0
        var name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? ""
        if name.isEmpty {
            var buf = [CChar](repeating: 0, count: 1024)
            if proc_name(pid, &buf, UInt32(buf.count)) > 0 { name = String(cString: buf) }
        }
        return AudioProcess(objectID: id, pid: pid, bundleID: bundle, name: name, runningOutput: running)
    }
}
