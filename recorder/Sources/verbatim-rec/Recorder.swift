import AVFoundation
import CoreAudio
import Foundation
import os

/// Thread-safe sample buffer: the real-time IO callback appends interleaved stereo Int16 frames,
/// the writer thread swaps the buffer out. The lock is held only for a memcpy-sized append/swap.
final class FrameQueue: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var pending: [Int16]
    private var spare: [Int16]

    init(capacityFrames: Int) {
        pending = []; pending.reserveCapacity(capacityFrames * 2)
        spare = []; spare.reserveCapacity(capacityFrames * 2)
    }

    private var received = 0

    func append(_ ptr: UnsafePointer<Int16>, count: Int) {
        os_unfair_lock_lock(&lock)
        pending.append(contentsOf: UnsafeBufferPointer(start: ptr, count: count))
        received += count / 2
        os_unfair_lock_unlock(&lock)
    }

    /// Frames delivered by the IO callback so far (any thread).
    var framesReceived: Int {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return received
    }

    func reset() {
        os_unfair_lock_lock(&lock)
        pending.removeAll(keepingCapacity: true); received = 0
        os_unfair_lock_unlock(&lock)
    }

    /// Returns everything queued so far (interleaved mic, call).
    func drain() -> [Int16] {
        os_unfair_lock_lock(&lock)
        swap(&pending, &spare)
        os_unfair_lock_unlock(&lock)
        let out = spare
        spare.removeAll(keepingCapacity: true)
        return out
    }
}

/// Crash-safe PCM file: CAF with data-chunk size -1 ("runs to end of file"), so a file cut off by a
/// crash or kill -9 is still a valid CAF that ffmpeg/afconvert can read.
final class PartialCAF: @unchecked Sendable {
    static let headerSize: UInt64 = 68
    let url: URL
    private let handle: FileHandle

    init(url: URL, sampleRate: Double) throws {
        self.url = url
        var h = Data()
        func be<T: FixedWidthInteger>(_ v: T) { var x = v.bigEndian; h.append(Data(bytes: &x, count: MemoryLayout<T>.size)) }
        h.append(contentsOf: Array("caff".utf8)); be(UInt16(1)); be(UInt16(0))
        h.append(contentsOf: Array("desc".utf8)); be(Int64(32))
        be(sampleRate.bitPattern)                    // mSampleRate (Float64)
        h.append(contentsOf: Array("lpcm".utf8))     // mFormatID
        be(UInt32(2))                                // kCAFLinearPCMFormatFlagIsLittleEndian (signed int)
        be(UInt32(4)); be(UInt32(1)); be(UInt32(2)); be(UInt32(16))
        h.append(contentsOf: Array("data".utf8)); be(Int64(-1)); be(UInt32(0))
        precondition(UInt64(h.count) == PartialCAF.headerSize)
        FileManager.default.createFile(atPath: url.path, contents: h)
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    func write(_ samples: [Int16]) throws {
        guard !samples.isEmpty else { return }
        try samples.withUnsafeBytes { try handle.write(contentsOf: Data($0)) }
    }

    func close() throws {
        try handle.synchronize()
        try handle.close()
    }
}

/// Convert a (possibly crash-truncated) partial CAF to stereo 16-bit FLAC.
func convertPartialToFLAC(partial: URL, flac: URL) throws {
    let attrs = try FileManager.default.attributesOfItem(atPath: partial.path)
    let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    let data = try Data(contentsOf: partial, options: .alwaysMapped)
    guard data.count >= Int(PartialCAF.headerSize), data.prefix(4) == Data("caff".utf8) else {
        throw CAError(what: "reading \(partial.lastPathComponent)", status: -1)
    }
    // sample rate lives right after "desc" + size (offset 8 + 12)
    let rateBits = data.subdata(in: 20..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.bigEndian
    let sampleRate = Double(bitPattern: rateBits)
    let frames = Int((size - PartialCAF.headerSize) / 4)

    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatFLAC,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 16,
    ]
    try? FileManager.default.removeItem(at: flac)
    let out = try AVAudioFile(forWriting: flac, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true)
    let format = out.processingFormat
    let chunk = 65_536
    var done = 0
    while done < frames {
        let n = min(chunk, frames - done)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { break }
        buf.frameLength = AVAudioFrameCount(n)
        let start = Int(PartialCAF.headerSize) + done * 4
        data.withUnsafeBytes { raw in
            let src = raw.baseAddress!.advanced(by: start)
            if format.isInterleaved {
                memcpy(buf.int16ChannelData![0], src, n * 4)
            } else {
                let s = src.assumingMemoryBound(to: Int16.self)
                for i in 0..<n {
                    buf.int16ChannelData![0][i] = s[2 * i]
                    buf.int16ChannelData![1][i] = s[2 * i + 1]
                }
            }
        }
        try out.write(from: buf)
        done += n
    }
}

/// Mic + system/app audio via a Core Audio process tap and a private aggregate device.
final class Recorder: @unchecked Sendable {
    let mic: InputDevice
    let appProcesses: [AudioProcess]   // empty = all system audio
    private(set) var sampleRate: Double = 48_000

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = FrameQueue(capacityFrames: 48_000 * 5)
    private var scratch = [Int16](repeating: 0, count: 2 * 16_384)
    /// Diagnostics, written only by the IO thread.
    private(set) var callbacks = 0
    private let stopLock = NSLock()
    private(set) var lastLayout = ""

    init(mic: InputDevice, appProcesses: [AudioProcess]) {
        self.mic = mic
        self.appProcesses = appProcesses
    }

    private var abortLock = os_unfair_lock()
    private var aborted = false
    /// Ask a running `start()` to give up (thread-safe; called from signal handlers).
    func requestAbort() { os_unfair_lock_lock(&abortLock); aborted = true; os_unfair_lock_unlock(&abortLock) }
    var abortRequested: Bool { os_unfair_lock_lock(&abortLock); defer { os_unfair_lock_unlock(&abortLock) }; return aborted }

    struct StartTimeout: Error, CustomStringConvertible {
        let attempts: Int
        var description: String { "the audio device did not start after \(attempts) attempts" }
    }
    struct Aborted: Error {}

    /// Build tap + aggregate and start IO; if no audio arrives within `watchdog` seconds, tear everything down
    /// and rebuild (Core Audio occasionally leaves a fresh aggregate idle). Returns (attempts, seconds to first audio).
    @discardableResult
    func start(maxAttempts: Int = 5, watchdog: Double = 3, log: (String) -> Void = { _ in }) throws -> (Int, Double) {
        let t0 = Date()
        for attempt in 1...maxAttempts {
            if abortRequested { throw Aborted() }
            queue.reset()
            do { try startOnce() } catch {
                stop()
                if attempt == maxAttempts { throw error }
                log("attempt \(attempt): \(error); retrying")
                Thread.sleep(forTimeInterval: 0.25 * Double(attempt))
                continue
            }
            let deadline = Date().addingTimeInterval(watchdog)
            while Date() < deadline {
                if queue.framesReceived > 0 { return (attempt, Date().timeIntervalSince(t0)) }
                if abortRequested { stop(); throw Aborted() }
                Thread.sleep(forTimeInterval: 0.02)
            }
            log("attempt \(attempt): no audio after \(Int(watchdog)) s (\(callbacks) callbacks); rebuilding the audio device")
            stop()
            Thread.sleep(forTimeInterval: 0.25 * Double(attempt))
        }
        throw StartTimeout(attempts: maxAttempts)
    }

    private func startOnce() throws {
        callbacks = 0
        let desc: CATapDescription
        if appProcesses.isEmpty {
            desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        } else {
            desc = CATapDescription(stereoMixdownOfProcesses: appProcesses.map(\.objectID))
        }
        desc.name = "verbatim-rec call audio"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(desc, &tapID), "creating the system-audio tap")
        let tapUID = desc.uuid.uuidString

        // One clock: the mic is the main sub-device; the tap is drift-compensated against it. (Clocking from the
        // output device made start-up wait on the speaker driver's delayed stop.)
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "verbatim-rec",
            kAudioAggregateDeviceUIDKey: "dev.verbatim.recorder.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: mic.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // Auto-start must stay off: with it on, the aggregate waits for the shared speaker-tap engine to
            // "start after waiting for writers", which after the output device's delayed stop can take ~55 s
            // or never happen (0 IO callbacks until coreaudiod restarts). Our own IOProc starts the tap.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: mic.uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: tapUID]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggregateID), "creating the aggregate device")
        // Wait (briefly) until the new device is alive and exposes mic + tap input channels.
        let want = mic.channels + 2
        let ready = Date().addingTimeInterval(1)
        while Date() < ready {
            let alive = ((try? getValue(aggregateID, kAudioDevicePropertyDeviceIsAlive, default: UInt32(0))) ?? 0) != 0
            if alive && inputChannelCount(aggregateID) >= want { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        sampleRate = (try? getValue(aggregateID, kAudioDevicePropertyNominalSampleRate, default: Float64(0))) ?? 0
        if sampleRate <= 0 { sampleRate = mic.sampleRate > 0 ? mic.sampleRate : 48_000 }

        let micChannels = mic.channels
        let queue = self.queue
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { [unowned self] _, inInputData, _, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            self.callbacks += 1
            if self.callbacks <= 3 {
                self.lastLayout = list.map { "\($0.mNumberChannels)ch/\($0.mDataByteSize)B/\($0.mData == nil ? "nil" : "ok")" }.joined(separator: " + ")
            }
            // Flatten channels across buffers: the aggregate lists the mic's channels first, then the tap's.
            var micPtr: UnsafePointer<Float>? = nil, micStride = 1, micFrames = 0
            var tapL: UnsafePointer<Float>? = nil, tapLStride = 1
            var tapR: UnsafePointer<Float>? = nil, tapRStride = 1
            var tapFrames = 0
            var channelIndex = 0
            for buf in list {
                let nch = Int(buf.mNumberChannels)
                guard nch > 0 else { continue }
                let f = buf.mData == nil ? 0 : Int(buf.mDataByteSize) / (4 * nch)
                let base = buf.mData?.assumingMemoryBound(to: Float.self)
                for c in 0..<nch {
                    let p = base.map { UnsafePointer($0.advanced(by: c)) }
                    if channelIndex == 0 { micPtr = p; micStride = nch; micFrames = f }
                    else if channelIndex == micChannels { tapL = p; tapLStride = nch; tapFrames = f }
                    else if channelIndex == micChannels + 1 { tapR = p; tapRStride = nch }
                    channelIndex += 1
                }
            }
            // The mic drives the timeline; a silent/idle tap may deliver fewer (or zero) frames -> pad with silence.
            var frames = micFrames > 0 ? micFrames : tapFrames
            if frames == 0 { return }
            if tapFrames == 0 { tapL = nil; tapR = nil }
            frames = min(frames, self.scratch.count / 2)
            @inline(__always) func i16(_ x: Float) -> Int16 { Int16(max(-1, min(1, x)) * 32767) }
            self.scratch.withUnsafeMutableBufferPointer { out in
                for i in 0..<frames {
                    let m = (i < micFrames ? micPtr.map { $0[i * micStride] } : nil) ?? 0
                    var call: Float = 0
                    if let l = tapL, i < tapFrames {
                        call = l[i * tapLStride]
                        if let r = tapR { call = 0.5 * (call + r[i * tapRStride]) }
                    }
                    out[2 * i] = i16(m)
                    out[2 * i + 1] = i16(call)
                }
                queue.append(out.baseAddress!, count: frames * 2)
            }
        }, "creating the IO callback")
        try check(AudioDeviceStart(aggregateID, procID), "starting audio IO")
    }

    func drain() -> [Int16] { queue.drain() }

    /// Tear down in order: stop IO → destroy IOProc → destroy aggregate → destroy tap. Safe to call repeatedly.
    func stop() {
        stopLock.lock(); defer { stopLock.unlock() }
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            self.procID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    /// Diagnostic: input stream layout of the aggregate device.
    func describeStreams() -> String {
        var addr = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(aggregateID, &addr, 0, nil, &size) == noErr, size > 0 else { return "?" }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(aggregateID, &addr, 0, nil, &size, raw) == noErr else { return "?" }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.map { "\($0.mNumberChannels)ch" }.joined(separator: " + ")
    }
}
