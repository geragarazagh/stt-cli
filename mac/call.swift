// Calls: while another app is in a call, STT records what the Mac plays (the other side of the call) along with the
// microphone, so a dictation started during a call (FaceTime, Phone through the iPhone, Telegram, any app) has both sides.
// The same file is in both editions (geragarazagh/stt and geragarazagh/stt-cli).
//
// Why it is built this way (measured 2026-12-09 on macOS 27.2):
// - A FaceTime or Phone call on the Mac turns on Apple's voice processing for the microphone, and every plain client of
//   the microphone, STT's recorder included, then gets silence (-90 dBFS) or no buffers at all. Only a client with voice
//   processing of its own hears the person, and switching that on would silence the microphone of every app that does its
//   own echo cancelling (Telegram Desktop): its caller would stop hearing the person. Nothing in Core Audio says whether a
//   call has already switched it on, so STT never switches it on. In such calls the person's own voice may be missing;
//   what the other side says is there (the decision of STT's author: what matters is the other side).
// - The other side comes from a Core Audio process tap of everything the Mac plays except STT (Apple's way since macOS
//   14.2). It asks once for «System Audio Recording Only»; the text is NSAudioCaptureUsageDescription in Info.plist.
// - A call is an app that uses the microphone and plays sound at the same time (Core Audio's per-process state, macOS
//   14.2). A screen recorder with a microphone plays nothing and is not a call. Outside a call nothing changes: the tap
//   is not made and dictation records only the microphone, exactly as before.

import AVFoundation
import CoreAudio
import Foundation

private func value<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
    var a = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var v = initial, size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(object, &a, 0, nil, &size, &v) == noErr ? v : nil
}

// Another app is using the microphone and playing sound at once: a call. False before macOS 14.2.
func inCall() -> Bool {
    guard #available(macOS 14.2, *) else { return false }
    let system = AudioObjectID(kAudioObjectSystemObject)
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr, size > 0 else { return false }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return false }
    let me = getpid()
    return ids.contains { p in
        value(p, kAudioProcessPropertyPID, pid_t(0)) != me
            && value(p, kAudioProcessPropertyIsRunningInput, UInt32(0)) == 1
            && value(p, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1
    }
}

// What the Mac plays, except STT, as 16 kHz mono, from the moment it is made until stop().
@available(macOS 14.2, *)
final class SystemAudio {
    let started = Date()
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private let lock = NSLock()
    private var mono: [Float] = []   // at the tap's own rate, until drain() takes it off the audio thread
    private var rate = 48000.0
    private var converted: [Float] = []   // 16 kHz: an hour's call is 230 MB, as the microphone's, not three times that
    private var converter: AVAudioConverter?
    private var from: AVAudioFormat?

    init() throws {
        let failed = { (step: String, s: OSStatus) in NSError(domain: "STT.call", code: Int(s), userInfo: [NSLocalizedDescriptionKey: "System audio: \(step) failed (\(s))"]) }
        var me = AudioObjectID(kAudioObjectUnknown), pid = getpid(), size = UInt32(MemoryLayout<AudioObjectID>.size)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &me)
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: me == kAudioObjectUnknown ? [] : [me])
        description.isPrivate = true
        description.muteBehavior = .unmuted   // the person keeps hearing the call
        var s = AudioHardwareCreateProcessTap(description, &tap)
        guard s == noErr else { throw failed("tap", s) }
        var asbd = AudioStreamBasicDescription()
        if let f = value(tap, kAudioTapPropertyFormat, asbd) { asbd = f }
        rate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48000
        from = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
        if let from, let to = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false) {
            converter = AVAudioConverter(from: from, to: to)
        }
        let interleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "STT system audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        s = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device)
        guard s == noErr else { close(); throw failed("device", s) }
        // Float32, as a tap always delivers; the channels are averaged into one.
        s = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { [weak self] _, input, _, _, _ in
            guard let self else { return }
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            self.lock.lock(); defer { self.lock.unlock() }
            if interleaved, let b = list.first, let p = b.mData?.assumingMemoryBound(to: Float.self) {
                let frames = Int(b.mDataByteSize) / 4 / channels
                for i in 0..<frames {
                    var x: Float = 0
                    for c in 0..<channels { x += p[i * channels + c] }
                    self.mono.append(x / Float(channels))
                }
            } else if !interleaved {
                let planes = list.compactMap { $0.mData?.assumingMemoryBound(to: Float.self) }
                guard let first = list.first, !planes.isEmpty else { return }
                let frames = Int(first.mDataByteSize) / 4
                for i in 0..<frames {
                    var x: Float = 0
                    for p in planes { x += p[i] }
                    self.mono.append(x / Float(planes.count))
                }
            }
        }
        guard s == noErr else { close(); throw failed("reader", s) }
        s = AudioDeviceStart(device, proc)
        guard s == noErr else { close(); throw failed("start", s) }
    }

    private func close() {
        if let proc {
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
        }
        proc = nil
        if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        device = kAudioObjectUnknown
        tap = kAudioObjectUnknown
    }

    // What has come since the last call, resampled to 16 kHz with one converter, so the pieces join without a seam.
    // Called four times a second while recording (Recorder) and once more at the end.
    func drain(last: Bool = false) {
        lock.lock(); let raw = mono; mono.removeAll(keepingCapacity: true); lock.unlock()
        guard let converter, let from, !raw.isEmpty || last else { return }
        var input: AVAudioPCMBuffer?
        if !raw.isEmpty, let b = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: AVAudioFrameCount(raw.count)), let into = b.floatChannelData?[0] {
            b.frameLength = AVAudioFrameCount(raw.count)
            for (i, v) in raw.enumerated() { into[i] = v }
            input = b
        }
        guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: AVAudioFrameCount(Double(raw.count) * 16000 / rate) + 1024) else { return }
        var given = false
        _ = converter.convert(to: out, error: nil) { _, status in
            if !given, let input { given = true; status.pointee = .haveData; return input }
            status.pointee = last ? .endOfStream : .noDataNow
            return nil
        }
        if let c = out.floatChannelData?[0] { converted.append(contentsOf: UnsafeBufferPointer(start: c, count: Int(out.frameLength))) }
    }

    func stop() -> [Float] {
        close()
        drain(last: true)
        defer { converted = [] }
        return converted
    }
}

// The microphone and the other side laid on one track: each starts where it started in time, the sum kept in -1...1.
func mixCall(_ mic: [Float], micStarted: Date, _ other: [Float], otherStarted: Date) -> [Float] {
    guard !other.isEmpty else { return mic }
    let offset = max(0, Int(otherStarted.timeIntervalSince(micStarted) * 16000))
    var out = mic
    if out.count < offset + other.count { out += [Float](repeating: 0, count: offset + other.count - out.count) }
    for i in 0..<other.count { out[offset + i] = max(-1, min(1, out[offset + i] + other[i])) }
    return out
}
