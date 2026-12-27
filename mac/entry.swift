// STT, speech to text, the CLI edition: a hot key starts recording, the same key stops it, and the text lands in the app
// in front. No window: every setting of the windowed STT (github.com/geragarazagh/stt) is a `stt-cli` command (cli.swift),
// and this file is its entry.swift with the windows cut out; a fix in the shared parts (recorder, key tap, delivery) goes
// into both. Offline: the network is used only for a model the person asked for and for updates. History: every
// dictation with its audio in Application Support/STT/History (shared/history.swift), read and edited by `stt-cli history`.
//
// Test the whole pipeline without microphone or clipboard: stt-cli some.wav (the command line, cli.swift).
//
// Why it is built this way:
// - Engine: transcribe.cpp (MIT, vendor/ and Contents/Frameworks), the one Handy runs on since 2026: one API over
//   Whisper and Parakeet, each model a single .gguf file. A prebuilt framework, so no Xcode is needed.
// - Long speech is cut at pauses into pieces of about 30 s, because most models lose accuracy past 30-40 s in one run,
//   and silence is thrown out, because Whisper invents text on silence («Субтитры сделал...»).
// - The text stays on the clipboard after pasting (Copy Text, on by default): if the paste misses, nothing is lost.
// - Feedback while recording is macOS's own orange microphone dot; nothing of ours appears on screen.
// - No model comes with the app. Each one downloads only after a person agrees to its size, and nothing is asked before
//   that: microphone, then Accessibility, one at a time, once a model is there.

import AppKit
import AVFoundation
import AudioToolbox
import CoreAudio
import Carbon.HIToolbox
import UniformTypeIdentifiers

// MARK: microphone

// Whether STT may use the microphone. The test copy (TEST=1 ./build, the flag TESTCOPY) can be given a recording for one,
// `defaults write com.geragaraza.stt.test testSound FILE` (16 kHz mono wav), so that a dictation is tested whole with nobody
// speaking and no permission asked (tests/ambo-mac). None of it is compiled into the real app.
func microphoneAccess() -> AVAuthorizationStatus {
    #if TESTCOPY
    if UserDefaults.standard.string(forKey: "testSound") != nil { return .authorized }
    #endif
    return AVCaptureDevice.authorizationStatus(for: .audio)
}

// A new engine for every recording: it picks up whatever input device is the system default right now.
// During a call the other side is recorded too (call.swift): from the start when a call is on, or from the moment one
// starts. A call that starts mid-recording reconfigures the microphone and stops the engine; it is started again and the
// recording goes on in the same samples.
final class Recorder {
    private var engine: AVAudioEngine?
    private let lock = NSLock()
    private var samples: [Float] = []
    private var started = Date()
    private var startedUp = ProcessInfo.processInfo.systemUptime   // the same moment on a clock that stands still while the Mac sleeps
    private var other: AnyObject?   // SystemAudio, macOS 14.2+
    private var otherRefused = 0, otherAgain: TimeInterval = 0
    private var lostSince: TimeInterval?, lostSaid = false
    var onLost: (() -> Void)?   // the microphone went away under a recording and none has come in its place
    private var watch: Timer?
    private var changed: NSObjectProtocol?
    var onCall: (() -> Void)?   // a call found while recording, so the sound the person hears is not left muted

    func start() throws {
        lock.lock(); samples = []; silence = SilenceWatch(); lock.unlock()
        otherRefused = 0; otherAgain = 0; lostSince = nil; had = 0; grew = ProcessInfo.processInfo.systemUptime
        started = Date(); startedUp = ProcessInfo.processInfo.systemUptime
        #if TESTCOPY
        if let f = UserDefaults.standard.string(forKey: "testSound") { try play(f); return }
        #endif
        try open()
        listenForCalls()
    }

    #if TESTCOPY
    // The file at the pace it was spoken, silence after its end.
    private func play(_ path: String) throws {
        let f = try AVAudioFile(forReading: URL(fileURLWithPath: path)), t0 = startedUp
        guard f.processingFormat.sampleRate == 16000, let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)) else { throw CocoaError(.fileReadCorruptFile) }
        try f.read(into: b)
        let all = Array(UnsafeBufferPointer(start: b.floatChannelData?[0], count: Int(b.frameLength)))
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            let due = Int((ProcessInfo.processInfo.systemUptime - t0) * 16000)
            self.lock.lock(); defer { self.lock.unlock() }
            let n = self.samples.count
            guard due > n else { return }
            if n < all.count { self.samples += all[n..<min(due, all.count)] }
            if due > self.samples.count { self.samples += [Float](repeating: 0, count: due - self.samples.count) }
        }
        RunLoop.main.add(t, forMode: .common)
        watch = t
    }
    #endif

    private func open() throws {
        let noInput = NSError(domain: "STT", code: 1, userInfo: [NSLocalizedDescriptionKey: L("No microphone is connected.")])
        // A Mac with no microphone at all (a Mac mini or Studio with nothing plugged in): AVAudioEngine raises an exception
        // for its input, which ended the app (found on a test machine with no sound input, 2026-11-10). So it is asked first,
        // and again each time the microphone changed under a recording: the only one may have been unplugged.
        var device = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &device) == noErr, device != kAudioObjectUnknown else { throw noInput }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if var other = notBluetooth(), let unit = input.audioUnit {
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &other, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        let from = input.outputFormat(forBus: 0)
        guard from.sampleRate > 0, from.channelCount > 0, let to = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: from, to: to) else { throw noInput }
        converter.downmix = true   // a microphone a call has reconfigured can come with several channels
        input.installTap(onBus: 0, bufferSize: 2048, format: from) { [weak self] buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16000 / from.sampleRate) + 16
            guard let out = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: capacity) else { return }
            var given = false
            converter.convert(to: out, error: nil) { _, status in
                if given { status.pointee = .noDataNow; return nil }
                given = true; status.pointee = .haveData; return buffer
            }
            guard let self, let c = out.floatChannelData?[0] else { return }
            self.lock.lock(); self.samples.append(contentsOf: UnsafeBufferPointer(start: c, count: Int(out.frameLength))); self.lock.unlock()
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
        changed = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.reopen()
        }
    }

    // The engine stopped because the microphone changed under it (a call began, a device came or went): a new one, the
    // same samples. The time in between is lost, a fraction of a second.
    private func reopen() {
        guard let old = engine, !old.isRunning else { return }
        close()
        openAgain()
    }

    // Tried until it works (listenForCalls asks four times a second): a device still settling refuses the first time, and
    // the recording would go on with nothing coming in.
    private func openAgain() {
        // The sound missed while the microphone was being changed is kept as silence, so what follows stays at its time
        // (the other side of a call is laid at its own time; measured: 0.4-0.9 s each time a call's voice processing
        // starts or ends).
        lock.lock()
        let due = Int((ProcessInfo.processInfo.systemUptime - startedUp) * 16000)
        if samples.count < due { samples += [Float](repeating: 0, count: due - samples.count) }
        silence.begin(at: samples.count)
        lock.unlock()
        do { try open(); lostSince = nil } catch {
            // Every quarter of a second, and the person goes on speaking to nothing: said once, a device that only settles
            // needs less than this.
            let now = ProcessInfo.processInfo.systemUptime
            if lostSince == nil { lostSince = now; lostSaid = false }
            if !lostSaid, now - (lostSince ?? now) >= 2 { lostSaid = true; onLost?() }
        }
        joinCall()
    }

    // Checked four times a second while recording: a call that begins after the key was pressed is recorded from then on,
    // its first words included.
    private func listenForCalls() {
        joinCall()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            // The engine may also have stopped with nothing said of it (reopen asks whether it runs).
            if let self { if self.engine == nil { self.openAgain() } else { self.reopen() } }
            self?.joinCall()
            if #available(macOS 14.2, *) { (self?.other as? SystemAudio)?.drain() }
        }
        RunLoop.main.add(t, forMode: .common)   // an open menu or alert holds the default mode's timers, not the sound
        watch = t
    }

    private func joinCall() {
        guard other == nil, ProcessInfo.processInfo.systemUptime >= otherAgain, #available(macOS 14.2, *), inCall() else { return }
        onCall?()   // before the tap: a call is not left muted because its sound cannot be recorded
        other = try? SystemAudio()
        // Refused: a device still settling is ready in a second, a missing permission is not: asked ever more rarely, up to 10 s.
        if other == nil { otherRefused += 1; otherAgain = ProcessInfo.processInfo.systemUptime + min(0.2 * pow(2, Double(otherRefused)), 10) }
    }

    private func close() {
        if let changed { NotificationCenter.default.removeObserver(changed) }
        changed = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    // Whether the microphone gives any sound (shared/silence.swift). In a call the person's own voice may be missing and the
    // other side is what matters (call.swift), so a call always counts as heard.
    private var silence = SilenceWatch()
    func listening() -> Listening {
        if other != nil { return .heard }
        lock.lock(); defer { lock.unlock() }
        return silence.look(samples, seconds: Date().timeIntervalSince(started))
    }

    // The name of the microphone a recording takes, as System Settings shows it.
    static func microphoneName() -> String {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        if let other = notBluetooth() { device = other }
        else if AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &device) != noErr { return L("the microphone") }
        a.mSelector = kAudioObjectPropertyName
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, &name) == noErr, let name else { return L("the microphone") }
        return name.takeRetainedValue() as String
    }

    // The sound from sample `start` to now, once there are `atLeast` samples of it (engine.swift, readAhead). Never in a
    // call: there the other side is laid over the microphone at the stop, so what is here now is not yet what is read.
    func soFar(from start: Int, atLeast: Int) -> [Float]? {
        guard other == nil else { return nil }
        lock.lock(); defer { lock.unlock() }
        return samples.count - start >= atLeast ? Array(samples[start...]) : nil
    }

    // The microphone's own sound from sample `start` on, for the copy on disk (unfinished.swift).
    func since(_ start: Int) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return samples.count > start ? Array(samples[start...]) : []
    }

    // How loud the last 50 ms were, 0...1 (decibels, -55..-5 dB, as the iPhone's wave), for the running wave.
    func level() -> Float {
        lock.lock(); defer { lock.unlock() }
        let n = min(800, samples.count)
        guard n > 0 else { return 0 }
        var sum: Float = 0
        for x in samples[(samples.count - n)...] { sum += x * x }
        let db = 10 * log10(max(sum / Float(n), 1e-10))
        return max(0, min(1, (db + 55) / 50))
    }

    // The same for every whole 50 ms of the recording from number `first` on: counted by the sound itself, so a late timer
    // neither loses a bar of the wave nor says one twice.
    func levels(from first: Int) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let n = 800, end = samples.count / n
        guard first < end else { return [] }
        return (first..<end).map { i in
            var sum: Float = 0
            for x in samples[(i * n)..<((i + 1) * n)] { sum += x * x }
            return max(0, min(1, (10 * log10(max(sum / Float(n), 1e-10)) + 55) / 50))
        }
    }

    // Whether somebody spoke in the last seconds; in a call always, the other side is not in the microphone's sound.
    func spoken(inLast seconds: Int) -> Bool {
        if other != nil { return true }
        lock.lock(); defer { lock.unlock() }
        return SilenceWatch.speech(in: samples.suffix(seconds * 16000))
    }

    // By the clock, not by the sound: a microphone may stop giving any.
    var seconds: Double { ProcessInfo.processInfo.systemUptime - startedUp }

    // For how long the microphone has given nothing, not even its own noise. In a call it may (listening); while it is away
    // that is said already (onLost). A device whose sound stops coming altogether is counted by the clock.
    private var had = 0, grew: TimeInterval = 0
    func still() -> Double {
        guard other == nil, engine != nil else { return 0 }
        lock.lock(); defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if samples.count != had { had = samples.count; grew = now }
        return silence.still(samples) + (now - grew)
    }

    // The other side of a call is missing from the last recording: `refused`, macOS gave no way to its sound; `silent`, it gave nothing
    // but zeros, as it does without the permission (and when nobody there spoke).
    enum CallMissed { case refused, silent }
    private(set) var callMissed: CallMissed?

    var hasCall: Bool { other != nil }   // before stop(): the other side will be mixed in

    func stop() -> [Float] {
        watch?.invalidate()
        watch = nil
        close()
        lock.lock(); let mic = samples; samples = []; lock.unlock()   // nothing said stays here until the next recording
        callMissed = nil
        guard #available(macOS 14.2, *), let call = other as? SystemAudio else {
            if otherRefused > 2 { callMissed = .refused }
            return mic
        }
        other = nil
        let theirs = call.stop()
        if theirs.count >= 10 * 16000, theirs.allSatisfy({ $0 == 0 }) { callMissed = .silent }
        return mixCall(mic, micStarted: started, theirs, otherStarted: call.started)
    }
}

// A Bluetooth headset as the default input: taking its microphone switches it to the headset profile, which makes
// every sound the person hears thin and mono until the recording ends, and records them at 8-16 kHz. So the Mac's own
// microphone is taken instead, or any other one that isn't Bluetooth; only when there is none the headset is used.
// nil: keep the default.
func notBluetooth() -> AudioDeviceID? {
    func get<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> Bool {
        var a = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr
    }
    func transport(_ d: AudioDeviceID) -> UInt32 { var t: UInt32 = 0; _ = get(d, kAudioDevicePropertyTransportType, &t); return t }
    func bluetooth(_ d: AudioDeviceID) -> Bool { [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(transport(d)) }
    // A microphone a person can speak into: a virtual input (a meeting app's, BlackHole) and STT's own aggregate of a call
    // give silence or somebody else's voice, and a closed lid cuts the built-in one off in hardware.
    let lidClosed: Bool = {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
    }()
    func real(_ d: AudioDeviceID) -> Bool {
        switch transport(d) {
        case kAudioDeviceTransportTypeBuiltIn: return !lidClosed
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeFireWire: return true
        default: return false
        }
    }
    var current = AudioDeviceID(0)
    guard get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, &current), bluetooth(current) else { return nil }
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return nil }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return nil }
    let inputs = ids.filter { d in
        var s = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var n: UInt32 = 0
        return AudioObjectGetPropertyDataSize(d, &s, 0, nil, &n) == noErr && n > 0 && real(d)
    }
    return inputs.first { transport($0) == kAudioDeviceTransportTypeBuiltIn } ?? inputs.first
}

// MARK: hot key

// A session event tap, the way Handy does it. It runs ahead of macOS's own shortcuts: Option-Command-Space belongs
// to macOS by default, and on macOS 26 RegisterEventHotKey never heard it (2026-11-05; on 13.7 and 27.2 it does, 2026-12-24), while the tap takes
// it with nothing switched off in System Settings. It needs Accessibility, which pasting needs anyway. Without it, and over a password
// field, where macOS gives a tap no key, the Carbon keys of Keys (keys.swift) stand in.
//
// Runs on its own dedicated background Thread + CFRunLoop so main-thread work (SwiftUI layout, audio/model startup,
// modal alerts) never stalls system-wide typing or triggers macOS tapDisabledByTimeout (stress matrix #13).
struct KeyTapState: Equatable, Sendable {
    var shortcut: Shortcut
    var cancelKey: Shortcut?
    var canCancel: Bool   // a recording runs, or its text is not given out yet
    var watchesPaste: Bool   // copied.swift: what the person pastes by hand while they speak
    var capturingShortcut: Bool
}

enum KeyTapAction: Sendable {
    case pressed(at: TimeInterval)    // the system's uptime when the key moved, not when the main thread got round to it
    case released(at: TimeInterval)
    case cancel
    case pasted
    case recorded(key: Int, mods: Int)
}

final class KeyTap: @unchecked Sendable {   // immutable Core reference; shared state is guarded by Core.lock
    // Held strongly by the tap thread while its run loop runs, so `userInfo` (passUnretained) stays valid for every
    // callback invocation. KeyTap owns Core and calls stop() in deinit, which wakes and exits the thread (no cycle).
    private final class Core: @unchecked Sendable {   // shared fields guarded by lock; swallow* touched only on the tap thread
        let lock = NSLock()
        var state: KeyTapState
        var started = false
        var stopped = false
        var port: CFMachPort?
        var source: CFRunLoopSource?
        var runLoop: CFRunLoop?
        // Touched only on the tap thread inside handle().
        var swallowUp = -1
        var swallowIsShortcut = false
        let onAction: @Sendable (KeyTapAction) -> Void

        init(state: KeyTapState, onAction: @escaping @Sendable (KeyTapAction) -> Void) {
            self.state = state
            self.onAction = onAction
        }

        func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                lock.lock()
                let active = !stopped
                let p = port
                lock.unlock()
                // Not after Accessibility was taken away: a tap switched on again without it can stop the whole keyboard.
                if active, let p, AXIsProcessTrusted() { CGEvent.tapEnable(tap: p, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            guard type == .keyDown || type == .keyUp else { return Unmanaged.passUnretained(event) }

            let f = event.flags
            var mods = 0
            if f.contains(.maskCommand) { mods |= cmdKey }
            if f.contains(.maskAlternate) { mods |= optionKey }
            if f.contains(.maskControl) { mods |= controlKey }
            if f.contains(.maskShift) { mods |= shiftKey }
            let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let down = type == .keyDown
            let repeated = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

            lock.lock()
            let stoppedNow = stopped
            let s = state
            lock.unlock()
            if stoppedNow { return Unmanaged.passUnretained(event) }

            if !down {
                guard key == swallowUp else { return Unmanaged.passUnretained(event) }
                let wasShortcut = swallowIsShortcut
                swallowUp = -1
                swallowIsShortcut = false
                if wasShortcut { dispatch(.released(at: ProcessInfo.processInfo.systemUptime)) }
                return nil
            }
            // The key held on after ⌥⌘ were let go goes on repeating: a plain Space by then, and it is still the shortcut's.
            if repeated, key == swallowUp { return nil }
            // A fresh press of it: its key-up went by unheard (a password field was active), and is waited for no more, or
            // the key's next ordinary letting go would end a recording.
            if key == swallowUp { swallowUp = -1; swallowIsShortcut = false }
            if s.capturingShortcut {
                swallowUp = key
                swallowIsShortcut = false
                dispatch(.recorded(key: key, mods: mods))
                return nil
            }
            if key == s.shortcut.key && mods == s.shortcut.mods {
                if !repeated { dispatch(.pressed(at: ProcessInfo.processInfo.systemUptime)) }
                swallowUp = key
                swallowIsShortcut = true
                return nil
            }
            // With another app recording too (Pixlift's screen recording, also ⌘Esc), the press is STT's only if
            // STT's recording started last (order.swift); otherwise it goes on to that app.
            if s.canCancel, let c = s.cancelKey, key == c.key && mods == c.mods, RecordingOrder.shared.isLatest(key: key, mods: mods) {
                dispatch(.cancel)
                swallowUp = key
                swallowIsShortcut = false
                return nil
            }
            // ⌘V and ⌥⇧⌘V, and those a clipboard manager presses.
            if s.watchesPaste, key == kVK_ANSI_V, mods & cmdKey != 0, mods & controlKey == 0, !repeated { dispatch(.pasted) }
            return Unmanaged.passUnretained(event)
        }

        private func dispatch(_ action: KeyTapAction) {
            let send = onAction
            DispatchQueue.main.async { send(action) }
        }
    }

    // Subclass Thread instead of Thread { ... }: Foundation's NSThread.init(block:) retains an __NSMallocBlock__
    // that `leaks` flags as a 64-byte root leak while the tap thread stays parked in CFRunLoopRun().
    private final class TapThread: Thread {
        private let core: Core
        private var ready: DispatchSemaphore?

        init(core: Core, ready: DispatchSemaphore) {
            self.core = core
            self.ready = ready
            super.init()
            name = "com.geragaraza.stt.keytap"
            qualityOfService = .userInteractive
        }

        private func signalReady() {
            ready?.signal()
            ready = nil
        }

        override func main() {
            let rl = CFRunLoopGetCurrent()
            let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
            let userInfo = Unmanaged.passUnretained(core).toOpaque()
            guard let port = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, event, info in
                    guard let info else { return Unmanaged.passUnretained(event) }
                    return Unmanaged<Core>.fromOpaque(info).takeUnretainedValue().handle(type: type, event: event)
                },
                userInfo: userInfo
            ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
                signalReady()
                return
            }

            core.lock.lock()
            let alreadyStopped = core.stopped
            if !alreadyStopped {
                core.port = port
                core.source = source
                core.runLoop = rl
                core.started = true
            }
            core.lock.unlock()

            if alreadyStopped {
                CFMachPortInvalidate(port)
                signalReady()
                return
            }

            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            signalReady()

            CFRunLoopRun()

            // Clean teardown on the tap thread once CFRunLoopStop() returns.
            core.lock.lock()
            let p = core.port
            let s = core.source
            core.port = nil
            core.source = nil
            core.runLoop = nil
            core.lock.unlock()

            if let s {
                CFRunLoopRemoveSource(rl, s, .commonModes)
                CFRunLoopSourceInvalidate(s)
            }
            if let p {
                CGEvent.tapEnable(tap: p, enable: false)
                CFMachPortInvalidate(p)
            }
        }
    }

    private let core: Core

    init?(state: KeyTapState, onAction: @escaping @Sendable (KeyTapAction) -> Void) {
        let core = Core(state: state, onAction: onAction)
        self.core = core
        let ready = DispatchSemaphore(value: 0)
        let thread = TapThread(core: core, ready: ready)
        thread.start()
        ready.wait()
        core.lock.lock()
        let ok = core.started
        core.lock.unlock()
        if !ok { return nil }
    }

    func update(state: KeyTapState) {
        core.lock.lock()
        core.state = state
        core.lock.unlock()
    }

    func stop() {
        core.lock.lock()
        core.stopped = true
        let rl = core.runLoop
        let p = core.port
        core.lock.unlock()
        if let p { CGEvent.tapEnable(tap: p, enable: false) }
        if let rl { CFRunLoopStop(rl) }
    }

    deinit { stop() }
}

// MARK: app

// The windowed STT's App with its windows cut out: what the Settings window set comes in through `stt-cli` over the
// control socket (command(_:), below), and what its alerts said goes to report() (keys.swift), read by `stt-cli status`.
@MainActor final class App: NSObject, NSApplicationDelegate, RecordingHost {
    let pasteboard: NSPasteboard
    let engine = Engine()
    let second = Engine()   // reads a dictation for Ambo a second time (ambo.swift)
    var secondLoaded = false, secondIdle: DispatchWorkItem?
    var ambo: AmboLink?     // connected
    weak var link: AmboLink?   // the one this recording is for; nil: the text is pasted
    var amboTimer: Timer?   // says how loud it is
    var numbers = 0         // recordings are numbered for reading ahead
    var leftTimes = 0       // how often Ambo went from under a recording
    let control = Control()
    let recorder = Recorder()
    let mute = Mute()
    let media = Media()
    var recording = false {
        didSet {
            // A later recording than the one whose text is being made: Pixlift is told of a new start (order.swift).
            if recording, !landings.isEmpty { RecordingOrder.shared.set(cancelKey: nil) }
            syncTapState()
        }
    }
    var keyTap: KeyTap?
    var keys: Keys!
    var pressedAt: TimeInterval?   // uptime
    var starting = false, releasedAt: TimeInterval?   // let go while the recording was still being started
    var download: Download?
    var downloading: ASRModel?
    var progress = 0.0
    var loading = false
    var asked = false
    var working = 0   // recognitions running on the engine's queue: an update waits for none (updates.swift)

    let copied: CopiedWatch   // what the person copies while they speak

    init(pasteboard: NSPasteboard) { self.pasteboard = pasteboard; copied = CopiedWatch(pasteboard) }

    var current: ASRModel? {
        models.first { $0.id == UserDefaults.standard.string(forKey: "model") && $0.isHere }
    }

    // What ambo.swift, the same file in both editions, asks of the app.
    func readingBegan() { lastText = "given to Ambo"; working += 1; dictating += 1 }
    func readingEnded(_ r: Recording?) { working -= 1; dictating -= 1 }
    // The words are not lost with the reading: the sound waits in Recently Deleted.
    func notRead(_ pcm: [Float], _ m: ASRModel?, _ language: String?, saved: Unfinished?, _ error: Error) {
        lastText = "no text: the reading failed"; lastLost = true
        let kept = History.shared.addCancelled(samples: pcm, model: m?.id ?? "", language: language)
        History.shared.settle(saved, pcm, kept: kept)
        lostID = kept?.id
        notRead(error, kept)
    }
    // With the way back to its words, when there is one.
    private func notRead(_ error: Error, _ kept: Recording?) {
        report(L("Transcription failed"), "\(error)" + (kept.map { " Its sound is in Recently Deleted: \(cliName) history again \($0.id?.uuidString ?? "")" } ?? ""))
    }
    // Ambo went while its text was being made: the text is on the clipboard.
    func waits() {
        lastText = "on the clipboard (Ambo had gone)"
        if !recording { NSSound(named: "Tink")?.play() }
    }
    let alerts = false   // what goes wrong is in `status`: Ambo says it

    // Nothing is recorded, transcribed or downloaded: the moment a silent update may restart STT.
    var idle: Bool { !recording && !stopping && working == 0 && downloading == nil && !loading && restore == nil && ambo?.receiving != true }

    func applicationDidFinishLaunching(_ n: Notification) {
        Store.shared.start()   // before the settings are read: what the person's other devices set comes first
        host = self
        mute.recoverAfterCrash()
        removeRetiredModels()
        // A .part file lives only while the app runs; a crash can leave one behind.
        for m in allModels { try? FileManager.default.removeItem(at: m.path.appendingPathExtension("part")) }
        keys = Keys(pressed: { [weak self] in self?.pressed(for: self?.takingAmbo, at: $0) }, released: { [weak self] in self?.released(at: $0) })
        if let p = keys.problem { report(p, "") }
        keys.onChange = { [weak self] in self?.syncTapState() }
        keys.cancelPressed = { [weak self] in
            // As the tap asks (KeyTap): with Pixlift recording too, the press belongs to whichever began last.
            guard let self, self.recording || !self.landings.isEmpty, let c = self.keys?.cancelKey, RecordingOrder.shared.isLatest(key: c.key, mods: c.mods) else { return }
            self.cancelByKey()
        }
        RecordingOrder.shared.listen()   // which recording ⌘Esc cancels when Pixlift records too
        Updates.shared.start(idle: { [weak self] in self?.idle ?? true })
        Words.onChange = { [weak self] in self?.passWords() }
        passWords()
        NotificationCenter.default.addObserver(forName: Store.changedFromCloud, object: nil, queue: .main) { [weak self] n in
            let keys = n.userInfo?["keys"] as? [String] ?? []
            MainActor.assumeIsolated { self?.changedElsewhere(keys) }
        }
        // And every hour: the period runs out for one who does not dictate too.
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in MainActor.assumeIsolated { History.shared.purge() } }.tolerance = 600
        History.shared.purge()   // what the keep setting no longer allows
        let strays = History.shared.takeStrays()
        if strays > 0 { report("Recordings without their text were found: \(strays)", "they are in \(cliName) history deleted for 30 days; \(cliName) history recover ID, then history again ID") }
        toRescue = History.shared.waitingForText(History.shared.takeUnfinished(model: current?.id ?? "", language: UserDefaults.standard.string(forKey: "language")))
        if !toRescue.isEmpty {
            report("\(toRescue.count == 1 ? "A dictation was" : "\(toRescue.count) dictations were") cut off when STT last ended",
                   "\(toRescue.count == 1 ? "its text is" : "their texts are") made as soon as a model is loaded, and then in \(cliName) history; until then the sound is in \(cliName) history deleted")
        }
        applyLanguage()
        if let m = current { load(m) }
        // The tap is off and nothing is under way that starting again would cut off.
        Access.shared.needed = { [weak self] in self.map { $0.keyTap == nil && $0.idle } ?? false }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(accessChanged), name: Access.changed,
                                                            object: nil, suspensionBehavior: .deliverImmediately)
        tryTap()
        control.toggle = { [weak self] in
            guard let self else { return "STT is not ready." }
            if self.current == nil && !self.recording { return "No model: choose one of \(cliName) models." }
            if self.stopping { return stillEnding }
            let was = self.recording, before = lastProblem?.time
            self.pressed()
            if was || self.recording { return "ok" }
            return lastProblem.flatMap { $0.time == before ? nil : $0.text } ?? "Not recording."
        }
        control.edit = { [weak self] c in self?.command(c) ?? "STT is not ready." }
        control.ambo = { [weak self] fd, pid in if let self { self.connected(fd, pid: pid) } else { close(fd) } }
        control.start()
    }

    // One question at a time: two system dialogs at once land on top of each other. These are macOS's own dialogs, the
    // only way a person grants them; STT itself shows nothing.
    func askPermissions() {
        // A test copy run on a person's own Mac (tests/ambo) must raise no system dialog there.
        guard !asked, !UserDefaults.standard.bool(forKey: "testAsksNothing") else { return }
        asked = true
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            DispatchQueue.main.async {
                Access.shared.ask()
                self.tryTap()
            }
        }
    }

    private var currentTapState: KeyTapState? {
        guard let keys else { return nil }
        return KeyTapState(shortcut: keys.shortcut, cancelKey: keys.cancelKey, canCancel: recording || !landings.isEmpty, watchesPaste: recording, capturingShortcut: false)
    }

    func syncTapState() {
        guard let state = currentTapState else { return }
        keyTap?.update(state: state)
        // Only with the event tap at work is there a cancel key, its own or, over a password field, the hot key beside it: without
        // Accessibility there is none to tell the others about.
        RecordingOrder.shared.set(cancelKey: state.canCancel && keyTap != nil ? state.cancelKey.map { ($0.key, $0.mods) } : nil)
        keys.holdCancel(state.canCancel && keyTap != nil ? state.cancelKey : nil)
    }

    // Some app's Accessibility changed, perhaps this one's; the answer may lag behind the news. AXIsProcessTrusted can go on
    // saying yes after it was taken away, so the tap is dropped and made anew (tryTap): that only works with the permission.
    // Not during a recording, whose end the tap is waiting for; watchTrust goes on looking then.
    @objc private func accessChanged() {
        Access.shared.changedNow()
        for wait in [0.5, 5] { DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.keyTap != nil, self.idle else { return }
            self.dropTap()
            self.tryTap()
        } }
    }

    private func dropTap() {
        keyTap?.stop()
        keyTap = nil
        keys.tapOwnsKeys = false
        keys.register(keys.shortcut)
        syncTapState()
    }

    // Accessibility can be granted at any moment after launch, and on macOS 27 this process never learns of it: access.swift.
    private var tapLooking = false
    func tryTap() {
        guard keys?.tapOwnsKeys == false, !tapLooking else { return }
        // The check comes first: asking for a tap without the grant can raise a dialog of its own.
        if AXIsProcessTrusted(), let state = currentTapState,
           let tap = KeyTap(state: state, onAction: { [weak self] action in
               MainActor.assumeIsolated { self?.handleTapAction(action) }
           }) {
            keyTap = tap
            UserDefaults.standard.removeObject(forKey: Access.restarted)
            keys.tapOwnsKeys = true
            syncTapState()
            watchTrust()
        } else {
            Access.shared.look()
            tapLooking = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.tapLooking = false; self.tryTap() }
        }
    }

    // It can be taken away while STT runs too (switched off and on in System Settings): the tap is dead or worse then, so the
    // Carbon key comes back and the wait for the grant begins again.
    private func watchTrust() {
        let watched = keyTap
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.keyTap != nil, self.keyTap === watched else { return }   // one watch per tap
            if AXIsProcessTrusted() { self.watchTrust(); return }
            self.dropTap()
            self.tryTap()
        }
    }

    private func handleTapAction(_ action: KeyTapAction) {
        switch action {
        case .pressed(let at): pressed(for: takingAmbo, at: at)
        case .released(let at): released(at: at)
        case .pasted: if let app = Self.front { copied.pasted(in: app) }
        case .cancel: cancelByKey()
        case .recorded: break   // no window records a key here: `stt-cli key` sets it
        }
    }

    // Opened again (a double-click, `open`): it is already running in the background, and there is nothing to show.
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool { false }

    // A file sent by `open -a STT file` or Open With: the CLI edition has no window to show the work or ask who sent it, so
    // files are transcribed by `stt-cli FILE` alone. Answering here keeps AppKit from its own «cannot open» alert.
    func application(_ a: NSApplication, open urls: [URL]) {
        report("Not opened", "files are transcribed with \(cliName) FILE")
    }

    func applicationWillTerminate(_ n: Notification) {
        RecordingOrder.shared.set(cancelKey: nil)
        keyTap?.stop()
        keyTap = nil
        if recording || stopping {
            writtenDown(recorder.stop(), call: true)?.settle(); soundBack()
        }   // found again at the next launch
        control.stop()
        download?.cancel()
        for m in allModels { try? FileManager.default.removeItem(at: m.path.appendingPathExtension("part")) }
        ambo?.close()
        engine.giveUp(); second.giveUp()   // the two minutes are over: its sound is on disk, and the next launch reads it
        engine.queue.sync { engine.release() }
        second.queue.sync { second.release() }
    }

    // MARK: settings (the Settings window's rows, as commands)

    // The engine gets its own copy on its queue, at launch and after every change of the dictionary.
    func passWords() {
        let all = Words.words, preset = Set(presetWords.map { $0.lowercased() }), pairs = Words.replacements
        let own = all.filter { !preset.contains($0.lowercased()) }, builtIn = all.filter { preset.contains($0.lowercased()) }
        let engine = self.engine
        engine.aheadOfFiles { engine.ownWords = own; engine.builtIn = builtIn; engine.pairs = pairs }
    }

    // Values another device of the person's set (store.swift): the engine follows at once.
    func changedElsewhere(_ keys: [String]) {
        if keys.contains("language") { applyLanguage() }
        if keys.contains(Keep.key) { History.shared.purge() }
        if keys.contains("words") || keys.contains("replacements") { passWords() }
    }

    func isOn(_ key: String, _ standard: Bool = false) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? standard
    }

    // The window's language menu listed Automatic and the languages of the model in use; a stored choice the model lacks
    // counts as Automatic and comes back with the other model.
    func applyLanguage() {
        let chosen = UserDefaults.standard.string(forKey: "language")
        let code = chosen.flatMap { c in current?.languages.contains(c) == true ? c : nil }
        let engine = self.engine
        engine.aheadOfFiles { engine.forced = code }
    }

    // The switches of the window, by the names `stt-cli` uses, and their defaults there.
    static let switches: [String: (key: String, standard: Bool)] = [
        "pause-media": ("pauseMedia", false), "mute-sound": ("mute", false), "paste-text": ("paste", true),
        "copy-text": ("copyText", true), "insert-copied": ("insertCopied", true)]

    // A command from stt-cli (cli.swift, Control): "ok …" or the reason it was not done.
    func command(_ c: [String]) -> String {
        switch (c.first ?? "", c.count) {
        case ("add-word", 2), ("add-pair", 3), ("remove-word", 2), ("remove-pair", 2):
            let r: (ok: Bool, answer: String)
            switch c[0] {
            case "add-word": r = Words.add(word: c[1])
            case "add-pair": r = Words.add(heard: c[1], written: c[2])
            case "remove-word": r = Words.remove(word: c[1])
            default: r = Words.remove(heard: c[1])
            }
            guard r.ok else { return r.answer }
            // The window's own note for a model that ignores the list, said to the agent too.
            if c[0] == "add-word", current?.id == "parakeet-ultra" {
                return "ok " + r.answer + " (Parakeet, the model in use, takes no word list: only replacements work with it.)"
            }
            return "ok " + r.answer
        case ("restore-words", 1):
            let missing = Words.missingPreset
            Words.restore()
            return "ok " + (missing.isEmpty ? "No built-in word is missing." : "Restored \(missing.count) built-in word\(missing.count == 1 ? "" : "s").")
        case ("restore-pairs", 1):
            let missing = Words.missingPairs
            Words.restorePairs()
            return "ok " + (missing.isEmpty ? "No built-in replacement is missing." : "Restored \(missing.count) built-in replacement\(missing.count == 1 ? "" : "s").")
        case ("record", 2): return record(c[1])
        case ("state", 1):
            return "ok " + state()
        case ("switch", 3):
            guard let s = App.switches[c[1]], let on = ["on": true, "off": false][c[2]] else { return "Unknown setting." }
            Store.shared.set(on, s.key)
            return "ok \(c[1]): \(on ? "on" : "off")"
        case ("language", 2):
            return setLanguage(c[1])
        case ("key", 2), ("cancel-key", 2):
            guard let s = parseShortcut(c[1]) else { return "Not a key: \(c[1]) (for example opt+cmd+space, cmd+esc, f5)." }
            if let problem = keys.set(s, cancel: c[0] == "cancel-key") { return "\(problem): \(title(s))" }
            // Without the event tap only the recording key is heard (Keys.register).
            return "ok \(c[0]): \(title(s))" + (c[0] == "cancel-key" && !keys.tapOwnsKeys ? " (works once Accessibility is allowed)" : "")
        case ("keep", 3):
            return setKeep(Keep(c[1]), confirmed: c[2] == "yes")
        case ("model", 2):
            return useModel(c[1])
        case ("model-cancel", 1):
            guard let m = downloading else { return "ok Nothing is downloading." }
            stopFetching()
            return "ok Download of \(m.title) cancelled."
        case ("model-delete", 2):
            return deleteModel(c[1])
        case ("history", _) where c.count >= 3:
            return historyCommand(c[1], Array(c[2...]))
        default:
            return "Unknown command."
        }
    }

    // What only the running app knows, for `stt-cli status`: one line of JSON.
    func state() -> String {
        let mic: String
        switch microphoneAccess() {
        case .authorized: mic = "granted"
        case .notDetermined: mic = "not asked"
        default: mic = "denied"
        }
        var d: [String: Any] = [
            "recording": recording || stopping, "busy": !idle || restore != nil, "microphone": mic, "accessibility": AXIsProcessTrusted(),
            "keyHeardBy": keys.tapOwnsKeys ? "event tap" : "Carbon hot key (until Accessibility is granted)",
            "modelLoading": loading, "transcribing": stopping || dictating > 0,
        ]
        if let m = downloading { d["downloading"] = m.id; d["downloadProgress"] = (progress * 100).rounded() / 100 }
        let time = ISO8601DateFormatter()
        if lastLost { d["lastDictationLost"] = true }
        if let lastText { d["lastDictation"] = "\(time.string(from: lastTextAt)) \(lastText)" }
        if let p = lastProblem { d["lastProblem"] = p.text; d["lastProblemAt"] = time.string(from: p.time) }
        if !earlierProblems.isEmpty { d["earlierProblems"] = earlierProblems.map { "\(time.string(from: $0.time)) \($0.text.prefix(300))" } }
        guard let data = try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    func setLanguage(_ code: String) -> String {
        if code == "auto" {
            Store.shared.set(nil, "language")
            applyLanguage()
            return "ok language: auto"
        }
        guard let m = current else { return "No model: the languages depend on it. Choose one of \(cliName) models." }
        guard !m.languages.isEmpty else { return "\(m.title) detects the language itself and takes no choice: only auto." }
        guard m.languages.contains(code) else { return "\(m.title) has no language «\(code)»: \(cliName) language --list" }
        Store.shared.set(code, "language")
        applyLanguage()
        return "ok language: \(code)"
    }

    // A keep that would throw recordings away asked once in the window, with the number; here the command says the number
    // and is given again with --yes.
    func setKeep(_ new: Keep, confirmed: Bool) -> String {
        let gone = History.shared.wouldErase(new)
        if gone > 0 && !confirmed {
            return "This deletes \(gone) recordings and cannot be undone: run again with --yes."
        }
        Store.shared.set(new.string, Keep.key)
        History.shared.purge(now: gone > 0)   // said yes to
        return "ok keep: \(keepWord(new))" + (gone > 0 ? " (\(gone) recordings deleted)" : "")
    }

    // The window's model menu: a downloaded model is used at once; another one downloads first. The window asked
    // «Download Whisper? 886 MB»; the command is the yes, and its answer says the size.
    func useModel(_ name: String) -> String {
        guard let m = modelNamed(name) else { return "No model «\(name)»: \(models.map { $0.title.lowercased() }.joined(separator: ", "))." }
        if m.isHere {
            if m.id != current?.id || downloading != nil {
                UserDefaults.standard.set(m.id, forKey: "model")
                stopFetching()
                load(m)
            }
            return "ok model: \(m.title.lowercased())"
        }
        if downloading?.id == m.id { return "ok downloading: \(m.title.lowercased())" }
        let free = (try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? .max
        if free < m.size + 100_000_000 {
            return "Not enough disk space: \(m.title) needs \(sizeText(m.size)). Free: \(sizeText(free))."
        }
        fetch(m)
        return "ok downloading: \(m.title.lowercased()) (\(sizeText(m.size)))"
    }

    func fetch(_ m: ASRModel) {
        stopFetching()
        do { try FileManager.default.createDirectory(at: modelsFolder, withIntermediateDirectories: true) }
        catch { report("STT: \(m.title)", "\(error)"); return }
        downloading = m
        progress = 0
        let d = Download(url: m.url, target: m.path, sha: m.sha256, size: m.size, progress: { [weak self] p in
            DispatchQueue.main.async {
                guard let self, self.downloading?.id == m.id else { return }
                self.progress = p
            }
        }, done: { [weak self] failure in
            DispatchQueue.main.async {
                guard let self, self.downloading?.id == m.id else { return }
                self.download = nil; self.downloading = nil
                if let failure {
                    report("Download of \(m.title) failed", failure)
                } else {
                    UserDefaults.standard.set(m.id, forKey: "model")
                    self.load(m)
                }
            }
        })
        download = d
        d.start()
    }

    func stopFetching() {
        download?.cancel()
        download = nil; downloading = nil
    }

    func deleteModel(_ name: String) -> String {
        guard let m = modelNamed(name) else { return "No model «\(name)»." }
        guard m.isHere else { return "\(m.title) is not downloaded." }
        if m.id == current?.id, recording || stopping || working > 0 { return "\(m.title) is in use: a text is being made." }
        if m.id == current?.id {
            UserDefaults.standard.removeObject(forKey: "model")
            let engine = self.engine
            engine.aheadOfFiles { engine.unload() }
        }
        do {
            try FileManager.default.removeItem(at: m.path)
            // Nothing of the app stays once the last model is gone.
            for f in [modelsFolder, appFolder] where (try? FileManager.default.contentsOfDirectory(atPath: f.path))?.isEmpty == true {
                try? FileManager.default.removeItem(at: f)
            }
        } catch {
            return "\(m.title): \(error.localizedDescription)"
        }
        applyLanguage()
        ambo?.ready()   // the model in use may be the one that went
        return "ok deleted: \(m.title.lowercased())" + (current == nil ? "; no model is chosen now: \(cliName) models, then \(cliName) model NAME" : "")
    }

    // Dictations a crash cut off, already safe in Recently Deleted, get their text now that a model is there, and with it
    // their place in the list. Not pasted: whatever is in front by now is not what they were said into.
    var toRescue: [Recording] = []
    private func rescue() {
        let rs = toRescue; toRescue = []
        for r in rs {
            guard let u = r.audioURL, let id = r.id?.uuidString else { continue }
            let engine = self.engine, model = current?.id
            working += 1
            engine.queue.async {
                History.trying(id)
                let result = Result { try engine.transcribe(try readMedia(u)) { _ in engine.letOthersThrough(); return true } }
                if case .failure(Failure.stopped) = result { History.tryLater(id) }   // STT is ending: at the next launch
                DispatchQueue.main.async {
                    self.working -= 1
                    switch result {
                    case .success(let text) where !text.isEmpty:
                        defer { if r.text != nil || r.managedObjectContext == nil { History.tried(id) } }
                        guard History.shared.rescued(r, text: text, model: model) else {
                            if r.text == nil, r.managedObjectContext != nil {   // not written: made again at the next launch
                                History.tryLater(id)
                                report("The history could not be written", "a dictation cut off when STT last ended is transcribed again at the next launch; its sound is in \(cliName) history deleted")
                            }
                            return
                        }
                        report("A dictation cut off when STT last ended was transcribed", "it is in \(cliName) history")
                    case .success: History.tried(id); report("No speech found in a dictation cut off when STT last ended", "its sound is in \(cliName) history deleted")
                    case .failure(Failure.stopped): break
                    case .failure(Failure.noModel): History.tryLater(id); self.toRescue.append(r)
                    case .failure(let e): report("A dictation cut off when STT last ended could not be transcribed", "\(e) Its sound is in \(cliName) history deleted: \(cliName) history again \(id)")
                    }
                }
            }
        }
    }

    func load(_ m: ASRModel) {
        loading = true
        applyLanguage()
        let engine = self.engine
        engine.aheadOfFiles {
            do {
                try engine.load(path: m.path.path)
                DispatchQueue.main.async { self.loading = false; self.askPermissions(); self.ambo?.ready(); self.rescue() }
            } catch {
                DispatchQueue.main.async { self.loading = false; report("STT: \(m.title)", "\(error)") }
            }
        }
    }

    // MARK: history (the main window's actions, as commands)

    // By id, or the shortest unique start of one (8 characters at least), in the list or in Recently Deleted.
    func recordings(_ ids: [String]) -> (found: [Recording], problem: String?) {
        let everything = History.shared.all() + History.shared.trash()
        var found: [Recording] = []
        for raw in ids {
            let id = raw.uppercased()
            guard id.count >= 8 else { return ([], "Too short an id: \(raw) (8 characters at least).") }
            let hits = everything.filter { $0.id?.uuidString.hasPrefix(id) == true }
            guard hits.count == 1 else { return ([], hits.isEmpty ? "No recording \(raw)." : "More than one recording starts with \(raw).") }
            if !found.contains(hits[0]) { found.append(hits[0]) }   // named twice, counted once
        }
        return (found, nil)
    }

    func historyCommand(_ verb: String, _ args: [String]) -> String {
        if verb == "erase-deleted" {
            let gone = History.shared.trash()
            guard gone.isEmpty || History.shared.erase(gone) else { return "The history could not be written: nothing was deleted." }
            return "ok Deleted forever: \(gone.count)"
        }
        let ids = verb == "text" || verb == "again" ? [args[0]] : args
        let (rs, problem) = recordings(ids)
        if let problem { return problem }
        switch verb {
        case "delete":
            let here = rs.filter { $0.removed == nil }
            guard History.shared.delete(here) else { return "The history could not be written: nothing was deleted." }
            return "ok Moved to Recently Deleted: \(here.count)" + (here.count < rs.count ? " (\(rs.count - here.count) already there)" : "")
        case "recover":
            let gone = rs.filter { $0.removed != nil }   // one in the list keeps its own period
            guard History.shared.recover(gone) else { return "The history could not be written: nothing was recovered." }
            gone.forEach(found)
            let silent = rs.filter(\.notTranscribed)
            return "ok Recovered: \(gone.count)" + (gone.count < rs.count ? " (\(rs.count - gone.count) not in Recently Deleted)" : "") + (silent.isEmpty ? "" : silent.map { "; not transcribed yet: \(cliName) history again \($0.id?.uuidString ?? "")" }.joined())
        case "erase":
            // As the window: Delete Forever is for Recently Deleted; a recording in the list goes there first.
            if let r = rs.first(where: { $0.removed == nil }) {
                return "\(r.id?.uuidString ?? "") is not in Recently Deleted: \(cliName) history delete it first."
            }
            guard History.shared.erase(rs) else { return "The history could not be written: nothing was deleted." }
            return "ok Deleted forever: \(rs.count)"
        case "text" where args.count == 2:
            guard args[1].unicodeScalars.count <= 400_000 else { return "Longer than 400 000 characters." }   // three hours of speech are about 200 000
            guard History.shared.edit(rs[0], text: args[1]) else { return "The history could not be written: the text is as it was." }
            found(rs[0])
            return "ok Text changed."
        case "again" where args.count == 4:
            // Transcribed by stt-cli in its own process with the model asked for (the window's Transcribe Again); the
            // record takes the text and the model, as the window's again() does.
            guard let m = modelNamed( args[1]) else { return "No model «\(args[1])»." }
            // Corrected by hand while it was being read again: the person's words stay. Compared here, where the text is changed:
            // stt-cli, another process, goes on seeing the text it began with.
            guard digest(rs[0].text) == args[3] else { return "The text was changed meanwhile and stays as it is now." }
            guard History.shared.reread(rs[0], text: args[2], model: m.id) else { return "The history could not be written: the text is as it was." }
            found(rs[0])
            return "ok Transcribed again with \(m.title)."
        default:
            return "Unknown command."
        }
    }

    // MARK: the job

    // A short press starts the recording and the next press ends it. Held longer than this, letting go ends it, so
    // both habits work with no setting. 0.5 s: long enough that an ordinary press never counts as a hold.
    let holdSeconds = 0.5

    func pressed() { pressed(for: takingAmbo) }

    func pressed(for l: AmboLink?, at: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if recording { finishByKey(); return }
        if stopping || starting { return }   // asking what plays runs the run loop, and a second press came in under the first
        // Nothing is shown here, so a press that starts nothing is heard: the person would speak to nobody. Ambo says it itself.
        func refused() { if l == nil { NSSound.beep() } }
        guard current != nil else { refused(); report("No model", "choose one of \(cliName) models"); return }
        switch microphoneAccess() {
        case .authorized: break
        case .notDetermined: AVCaptureDevice.requestAccess(for: .audio) { _ in }; return
        default:
            refused()
            report("STT has no access to the microphone", "System Settings > Privacy & Security > Microphone")
            return
        }
        // In a call STT touches no sound at all (call.swift): no mute, no pause, so the call goes on as it was.
        starting = true; releasedAt = nil
        defer {
            starting = false
            if let r = releasedAt { releasedAt = nil; released(at: r) }
        }
        let call = inCall()
        if isOn("pauseMedia") && !call { media.stop() }
        if isOn("mute") && !call { mute.on() }
        recorder.onCall = { [weak self] in self?.mute.off(); self?.media.forget() }
        recorder.onLost = { [weak self] in
            self?.mute.off()   // or the sound below would not be heard
            NSSound.beep()   // the microphone is gone, so nothing records it
            self?.link?.say(["is": "level", "level": 0])
            report("The microphone is gone", "what is said now is not recorded; STT goes on as soon as one is connected")
        }
        do {
            try recorder.start()
            recording = true
            pressedAt = at; startedAt = Date(); microphoneStill = false; saidStill = false
            silenceTimer?.invalidate()
            silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkMicrophone() }
            }
            link = l
            startReadingAhead()
            if let l { tellRecording(l) }
        } catch {
            soundBack()
            refused()
            report(L("Recording failed"), (error as NSError).domain == "STT" ? error.localizedDescription : "\(error)")
        }
    }

    func released(at: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        defer { if !starting { pressedAt = nil } }
        if starting { releasedAt = at; return }
        if recording, let t = pressedAt, at - t >= holdSeconds { finishByKey() }
    }

    func soundBack() {
        mute.off()
        media.resume()
    }

    // A microphone that gives nothing is said after 3 seconds, not found out after a long dictation that left no text.
    var silenceTimer: Timer?, startedAt = Date(), microphoneStill = false, saidStill = false
    private func checkMicrophone() {
        guard recording else { silenceTimer?.invalidate(); return }
        switch recorder.listening() {
        case .waiting: break
        case .heard:
            // It lived and has given nothing since: the person speaks to a muted headset. Heard once in a recording: some
            // microphones cut every pause to nothing, and some people mute theirs to think.
            let still = recorder.still()
            if still >= SilenceWatch.gone, !microphoneStill {
                microphoneStill = true
                if !saidStill { saidStill = true; mute.off(); NSSound.beep() }   // muted, it would not be heard
                report("No sound from “\(Recorder.microphoneName())”", "nothing has come for \(Int(SilenceWatch.gone)) seconds; STT goes on listening")
            } else if still < 1, microphoneStill {
                microphoneStill = false
                if isOn("mute") && !inCall() { mute.on() }
            }
        case .nothing:
            silenceTimer?.invalidate()
            let name = Recorder.microphoneName()   // before the stop, while it is the one in use
            cancel(keep: false)   // there is nothing in it
            noSound(name)
        }
    }

    // No window here to say it in: the alert sound is heard at once, the words are in `status`.
    private func noSound(_ name: String, _ copies: [Copied] = []) {
        handOut("")
        lastText = "no text: no sound came from “\(name)”"; lastLost = true; lostID = nil
        if let l = link {
            var d: [String: Any] = ["is": "failed", "why": "no sound", "microphone": name, "take": recordingNumber]
            let left = l.over(missing(copies, in: l.pid)).said   // the pictures and files are not lost with the voice
            if !left.isEmpty { d["copied"] = left; d["marks"] = 0 }
            l.say(d)
        } else { NSSound.beep() }
        report("No sound from “\(name)”", "nothing was recorded: check the input device and its input volume in Sound settings")
    }

    // The longest recording, as from a phone (ambo.swift): a key pressed by accident would otherwise record the room until the
    // next press and paste hours of it into whatever was in front then. It ends by itself and its text goes into the history.
    static let mostSeconds = 3.0 * 3600
    static let nobody: pid_t = -1   // where such a text goes: into no app

    // Every 2 s of a recording: with more than a piece of new sound (30 s), the engine reads what is settled of it while
    // the person goes on (engine.swift, readAhead). A short dictation never gets here. One look at a time, and at least
    // 5 s of new sound between two.
    var recordingNumber = 0, readTo = 0, lookedAt = 0, looking = false, secondTo = 0, secondLooking = false
    var aheadTimer: Timer?

    // The copy on disk of the dictation being said (shared/unfinished.swift), and how much of the sound it has.
    var unfinished: Unfinished?, unfinishedTo = 0
    private func writeDown() {
        guard recording, let u = unfinished else { return }
        let more = recorder.since(unfinishedTo)
        unfinishedTo += more.count
        u.append(more)
    }
    // The recording has ended: the whole of it, until its text is made.
    private func writtenDown(_ pcm: [Float], call: Bool) -> Unfinished? {
        let u = unfinished
        unfinished = nil
        if call { u?.replace(pcm) } else if pcm.count > unfinishedTo { u?.append(Array(pcm[unfinishedTo...])) }
        return u
    }

    func startReadingAhead() {
        recordingNumber = nextNumber(); readTo = 0; lookedAt = 0; looking = false; secondTo = 0; secondLooking = false
        if link != nil { readySecond() }
        if isOn("insertCopied", true) {
            copied.start { [weak self] in
                self?.readySecond()   // its word times will be wanted
                return self?.recorder.seconds ?? 0
            }
        }
        aheadTimer?.invalidate()
        unfinished = History.shared.keep == .never ? nil : Unfinished(); unfinishedTo = 0
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.writeDown(); self.readAhead()
                if self.recording, self.recorder.seconds >= Self.mostSeconds { self.finish(byItself: L("The recording was ended after 3 hours")) }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        aheadTimer = t
    }

    private func readAhead() {
        guard recording else { return }
        let n = recordingNumber
        if !looking, let more = recorder.soFar(from: readTo, atLeast: max(30 * 16000, lookedAt - readTo + 5 * 16000)) {
            looking = true
            lookedAt = readTo + more.count
            look(engine, n, from: readTo, more) { self.readTo = $0; self.looking = false }
        }
        if link != nil, secondLoaded, !secondLooking, let more = recorder.soFar(from: secondTo, atLeast: 30 * 16000) {
            secondLooking = true
            look(second, n, from: secondTo, more) { self.secondTo = $0; self.secondLooking = false }
        }
    }

    private func look(_ e: Engine, _ n: Int, from: Int, _ more: [Float], then: @escaping (Int) -> Void) {
        e.aheadOfFiles {
            let next = e.readAhead(n, from: from, more)
            DispatchQueue.main.async { if self.recordingNumber == n { then(next) } }
        }
    }

    func stopReadingAhead(forget: Bool) {
        aheadTimer?.invalidate(); aheadTimer = nil
        if forget { self.forget(recordingNumber) }
    }

    // The cancel key: never pasted and never copied, whatever was in front, and not erased on the spot either (his word 2026-12-24). It goes
    // to Recently Deleted as anything else thrown away, its sound at once and its text as soon as it is read (history.swift, addCancelled).
    func cancel(keep: Bool = true) {
        guard recording else { return }
        _ = copied.take()
        if link == nil { secondDone() }
        recording = false
        let n = recordingNumber, call = recorder.hasCall, m = current, language = UserDefaults.standard.string(forKey: "language")
        stopReadingAhead(forget: !keep || call)   // a call's other side is not in what was read
        let pcm = recorder.stop(), saved = writtenDown(pcm, call: call)
        soundBack()
        link?.say(["is": "cancelled"])
        guard keep else { saved?.discard(); return }
        cancelled(pcm, n, m, language, saved: saved)
    }
    // Its text is made after all, for Recently Deleted.
    private func cancelled(_ pcm: [Float], _ n: Int, _ m: ASRModel?, _ language: String?, saved: Unfinished?) {
        guard let kept = throwAway(pcm, m, language, saved: saved), m != nil else { forget(n); return }
        nonisolated(unsafe) let r = kept   // touched on the main thread alone
        let engine = self.engine
        working += 1
        engine.queue.async {   // in its turn, and a dictation begun meanwhile goes first
            let text = try? engine.transcribe(pcm, recording: n) { _ in engine.letOthersThrough(); return true }, by = engine.path
            DispatchQueue.main.async {
                self.working -= 1
                self.forget(n)
                self.textForCancelled(r, text, by: by, m)
            }
        }
    }

    // From the press that ends a dictation until its text is given out the cancel key still takes it back (his word 2026-12-24): nothing
    // is pasted or copied, and it goes where any cancelled one goes. The one said last first. Not one that ended by itself: its text
    // goes into no app, and the person presses that key for something else.
    final class Landing {
        let number: Int
        var cancelled = false, kept: Recording?
        var takeBack: (() -> Void)?   // nil while the last word is still being recorded: the end of that looks at `cancelled`
        init(_ number: Int) { self.number = number }
    }
    var landings: [Landing] = [] { didSet { syncTapState() } }
    @discardableResult func cancelByKey() -> Bool {
        if recording { cancel(); return true }
        guard let l = landings.popLast() else { return false }
        l.cancelled = true
        l.takeBack?()
        return true
    }
    // Its text is there, or the failure: false, it was taken back meanwhile.
    func landed(_ l: Landing?) -> Bool {
        guard let l else { return true }
        landings.removeAll { $0 === l }
        return !l.cancelled
    }
    // Taken back while its text is being made: the sound goes at once, the text follows when the reading is over (readTakenBack).
    func takenBack(_ l: Landing, _ pcm: [Float], _ m: ASRModel?, _ language: String?, saved: Unfinished?) {
        l.kept = throwAway(pcm, m, language, saved: saved)
        dictating -= 1   // `working` goes on until the reading ends
        let lost = lastLost; lastText = "cancelled"; lastLost = lost
    }
    func readTakenBack(_ l: Landing?, text: String?, by: String?, _ m: ASRModel?) {
        working -= 1
        guard let r = l?.kept else { return }
        textForCancelled(r, text, by: by, m)
    }
    // A cancelled dictation's sound into Recently Deleted.
    private func throwAway(_ pcm: [Float], _ m: ASRModel?, _ language: String?, saved: Unfinished?) -> Recording? {
        saved?.cancelled()   // left on disk by a history that takes nothing, it does not come back into the list at the next launch
        let kept = History.shared.addCancelled(samples: pcm, model: m?.id ?? "", language: language)
        History.shared.settle(saved, pcm, kept: kept)
        return kept
    }
    private func textForCancelled(_ r: Recording, _ text: String?, by: String?, _ m: ASRModel?) {
        // Erased meanwhile, or taken back and read: left as it is.
        guard let text, !text.isEmpty, r.managedObjectContext != nil, !r.isDeleted, r.text == nil else { return }
        History.shared.reread(r, text: text, model: models.first { $0.path.path == by }?.id ?? m?.id)
    }

    // `stt-cli record start | stop | cancel`: what the two keys do, for a script that must know which of them it presses.
    func record(_ what: String) -> String {
        switch what {
        case "start":
            if stopping || starting { return stillEnding }
            if recording { return "Already recording." }
            return control.toggle()
        case "stop":
            guard recording else { return "Nothing is being recorded." }
            finishByKey()
            return "ok"
        case "cancel": return cancelByKey() ? "ok" : "Nothing to cancel."
        default: return "Unknown command."
        }
    }

    // The last word often ends as the key goes down, and the sound of it reaches the recorder a little later: 0.3 s more
    // keeps it (the silence after it is cut by the voice detector anyway). Sound and media come back after that, so the
    // tail doesn't record them. A press during the tail is ignored.
    let tailSeconds = 0.3
    var stopping = false
    // `byItself`: nobody pressed the key, and this says why. Heard and said now, not once the text is made: the person may
    // still be speaking.
    func finish(byItself why: String? = nil) {
        let front = why != nil ? Self.nobody : Self.front   // at the press: where the person wants the text
        if let why {
            mute.off()
            NSSound.beep()
            report(why, L(History.shared.keep == .never ? "Its text will be on the clipboard." : "Its text will be in the history."))
        }
        let landing = why == nil ? Landing(recordingNumber) : nil
        if let landing { landings.append(landing) }   // before `recording` falls: the key stays held, and this recording's start with it
        recording = false
        stopping = true
        link?.say(["is": "reading"])   // at the press, not after the tail: the wave stands still at once
        DispatchQueue.main.asyncAfter(deadline: .now() + tailSeconds) { [self] in
            stopping = false
            silenceTimer?.invalidate()
            // Stopped before the 3 seconds were over (a short phrase with the key held), and not a sound came in it.
            let dead = Date().timeIntervalSince(startedAt) >= 1 && recorder.listening() != .heard, name = dead ? Recorder.microphoneName() : ""
            let goes = landing?.cancelled == true
            stopReadingAhead(forget: dead || recorder.hasCall)   // a call's other side is not in what was read
            let call = recorder.hasCall, copies = copied.take(), pcm = recorder.stop(), saved = writtenDown(pcm, call: call)
            if link == nil { secondDone() }   // loaded for the copies, it goes ten minutes from now
            let m = current, language = UserDefaults.standard.string(forKey: "language")
            soundBack()
            switch recorder.callMissed {
            case .refused: report("The other side of the call was not recorded", "allow STT in System Settings > Privacy & Security > Screen & System Audio Recording")
            case .silent: report("Nothing came from the other side of the call", "if somebody spoke there, allow STT in System Settings > Privacy & Security > Screen & System Audio Recording")
            case nil: break
            }
            if dead {
                saved?.discard(); _ = landed(landing)
                if goes { handOut(""); link?.say(["is": "cancelled"]) } else { noSound(name, copies) }
                return
            }
            if goes {
                handOut("")
                link?.say(["is": "cancelled"])
                cancelled(pcm, recordingNumber, m, language, saved: saved)
                return
            }
            if let l = link {
                transcribe(pcm, recording: recordingNumber, for: l, id: nil, copies: copies, saved: saved, waiters: takeWaiters(), landing: landing)
            } else { transcribe(pcm, recording: recordingNumber, into: front, copies: missing(copies, in: front), saved: saved, waiters: takeWaiters(), landing: landing) }
        }
    }

    // Whether its sound is kept.
    func noSpeech(_ pcm: [Float], _ m: ASRModel?, _ language: String?) -> Bool {
        let r = History.shared.addCancelled(samples: pcm, model: m?.id ?? "", language: language), kept = r != nil
        lastText = "no text: no speech was found"; lastLost = true; lostID = r?.id
        report("No speech found", kept ? "the sound is in Recently Deleted: \(cliName) history deleted" : "")
        return kept
    }

    // A history that takes nothing was found out only by missing it.
    // `copy`: there is one on disk (none of what came from a phone).
    func notKept(copy: Bool) {
        lastText = (lastText ?? "no text") + ", not in the history"; lastLost = true; lostID = nil
        report("The history could not be written", "the text is not in it" + (copy ? "; what the disk took of its sound is in \(unfinishedFolder.path) and tried again at the next launch" : ""))
    }

    // The recording is here and in its copy on disk (`saved`), and both go when this ends.
    func transcribe(_ pcm: [Float], recording: Int, into front: pid_t?, copies: [Copied] = [], saved: Unfinished?, waiters: [(String) -> Void], landing: Landing? = nil) {
        // The model and language that make the text, not those chosen by the time it lands.
        let engine = self.engine, m = current, language = UserDefaults.standard.string(forKey: "language")
        working += 1; dictating += 1
        landing?.takeBack = { [weak landing] in
            guard let landing else { return }
            self.handOut("", to: waiters)
            self.takenBack(landing, pcm, m, language, saved: saved)
        }
        nonisolated(unsafe) let landing = landing   // touched on the main thread alone
        // The other model's word times, for the places of what was copied: a tenth of the time this reading takes.
        let times = DispatchGroup(), second = self.second
        nonisolated(unsafe) var words: [TimedWord] = []   // written before the group ends, read after it
        if !copies.isEmpty, secondLoaded { second.queue.async(group: times) { if (try? second.transcribe(pcm, recording: recording)) != nil { words = second.words } } }
        engine.aheadOfFiles {
            do {
                let said = try engine.transcribeSurely(pcm, recording: recording, model: m?.path.path), by = engine.path
                times.wait()
                let text = inserted(copies, in: said, words: words.isEmpty ? engine.words : words)
                DispatchQueue.main.async {
                    guard self.landed(landing) else { self.readTakenBack(landing, text: text, by: by, m); return }
                    self.deliver(text, into: front)
                    self.handOut(text, to: waiters)
                    // Speech that came back as nothing is not thrown away with it; under 5 s it is a slip of the key.
                    if text.isEmpty { let was = self.lastLost; self.lastText = "no text: no speech was found"; self.lastLost = was }   // under 5 s, a slip of the key: it says nothing of the one before
                    var lost = false
                    if text.isEmpty, pcm.count >= 5 * 16000 {
                        lost = !self.noSpeech(pcm, m, language)
                        if !self.recording { NSSound.beep() }   // as a failed reading: the person waits for a text that does not come
                    }
                    History.shared.add(text: text, samples: pcm, model: models.first { $0.path.path == by }?.id ?? m?.id ?? "", language: language) { r in
                        // Not taken by the history (a full disk, a damaged store): the copy waits for the next launch.
                        if r != nil || text.isEmpty && !lost || History.shared.keep == .never { saved?.discard() } else { self.notKept(copy: saved != nil) }
                        self.working -= 1; self.dictating -= 1
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.landed(landing) else { self.readTakenBack(landing, text: nil, by: nil, m); return }   // its sound is kept
                    self.working -= 1; self.dictating -= 1
                    self.lastText = "no text: the reading failed"; self.lastLost = true
                    self.handOut("", to: waiters)
                    // The words are not lost with the reading: the sound waits in Recently Deleted.
                    let kept = History.shared.addCancelled(samples: pcm, model: m?.id ?? "", language: language)
                    History.shared.settle(saved, pcm, kept: kept)
                    self.lostID = kept?.id
                    if !self.recording { NSSound.beep() }   // not into the next one
                    self.notRead(error, kept)
                }
            }
        }
    }

    // MARK: Shortcuts (shared/intents.swift)

    // What a Stop Recording action waits for: the text of the recording it stopped.
    var textWaiters: [(String) -> Void] = []
    func handOut(_ text: String) { handOut(text, to: takeWaiters()) }
    // Taken when their recording ends: the text of an earlier one, still being made, is not theirs.
    func takeWaiters() -> [(String) -> Void] { defer { textWaiters = [] }; return textWaiters }
    func handOut(_ text: String, to w: [(String) -> Void]) { for f in w { f(text) } }

    var isRecording: Bool { recording || stopping }
    var isStopping: Bool { stopping }
    var isMakingText: Bool { stopping || dictating > 0 }

    // As a press of the key, when nothing is recording yet. nil: recording.
    func startFromOutside() -> LocalizedStringResource? {
        if recording || stopping { return nil }
        guard current != nil else { return "No model chosen" }
        guard microphoneAccess() == .authorized else { return "STT has no access to the microphone." }
        pressed()
        return recording ? nil : "Recording failed"
    }

    func stopFromOutside() async -> String {
        guard recording || stopping else { return "" }
        return await withCheckedContinuation { (c: CheckedContinuation<String, Never>) in
            textWaiters.append { c.resume(returning: $0) }
            if recording { finishByKey() }   // where the person is now, as by the key: begun in Ambo and ended in Mail, it is Mail's
        }
    }

    func transcribeForShortcut(_ url: URL) async -> Result<String, Error> {
        guard current != nil else { return .failure(Failure.noModel) }
        let engine = self.engine, quitting = self.quitting
        // A recognition like any other: a found update waits for it (idle), and does not quit the app under it.
        working += 1
        defer { working -= 1 }
        return await withCheckedContinuation { (c: CheckedContinuation<Result<String, Error>, Never>) in
            engine.queue.async {
                do {
                    let r = try engine.transcribeTimed(try readMedia(url)) { _ in engine.letOthersThrough(); return !quitting.now }
                    c.resume(returning: .success(paragraphs(r.text, r.cues)))
                } catch { c.resume(returning: .failure(error)) }
            }
        }
    }

    // Copy Text for a text that is not pasted from here: Ambo puts it into its own field, and the rest is as in any app.
    func copyOut(_ text: String, always: Bool = false) {
        guard !text.isEmpty, always || isOn("copyText", true) else { return }
        restore = nil
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        copied.own()
    }

    // `into`: the app in front when the recording ended. Another one is there now: the person went on to something else while
    // the text was being made, and ⌘V would land in it, so the text waits on the clipboard, whatever Copy Text says.
    // STT itself in front (ended with its window's button) names no place: the text goes into the app the person clicks next.
    static var front: pid_t? {
        let p = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return p == ProcessInfo.processInfo.processIdentifier ? nil : p
    }
    private var lastTextAt = Date()
    var lastLost = false   // a whole dictation gave no text (shared/intents.swift)
    var lostID: UUID?      // its record in Recently Deleted
    // It has its text now and is in the list: it is the last dictation again.
    func found(_ r: Recording) { if lastLost, r.id != nil, r.id == lostID, r.removed == nil, r.text?.isEmpty == false { lastLost = false } }
    var lastText: String? { didSet { lastTextAt = Date(); lastLost = false } }   // where the last dictation's text went, for `status`: nothing on the screen says it
    @discardableResult func deliver(_ text: String, into: pid_t? = nil) -> Bool {
        guard !text.isEmpty else { return false }
        // Ended by itself (finish): nobody asked for it here. The history has it, or the clipboard.
        if into == Self.nobody {
            lastText = History.shared.keep == .never ? "on the clipboard (the recording ended by itself)" : "in the history only (the recording ended by itself)"
            if History.shared.keep == .never { copyOut(text, always: true) }
            return true
        }
        let elsewhere = into != nil && Self.front != into
        let paste = pasteboard == .general && isOn("paste", true) && !elsewhere
        // Neither pasted nor in the history: the one place left.
        let copy = isOn("copyText", true) || elsewhere && isOn("paste", true) || History.shared.keep == .never && !paste
        if copy || paste && !AXIsProcessTrusted() {
            // Without Accessibility the clipboard is the only way out, whatever Copy Text says.
            restore = nil
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            copied.own()
        }
        lastText = paste && AXIsProcessTrusted() ? "pasted" : (copy || paste ? "on the clipboard" : "in the history only")
            + (elsewhere ? " (another app had come to the front)" : "")
        // It is not where the person looks for it, and nothing shows that: one quiet sound, ⌘V brings it. Not into the next recording.
        if elsewhere, isOn("paste", true), !recording { NSSound(named: "Tink")?.play() }
        guard paste else { return true }
        guard AXIsProcessTrusted() else {
            report("The text is on the clipboard", "pasting it needs Accessibility: System Settings > Privacy & Security > Accessibility")
            return true
        }
        if !copy { borrowClipboard(text) }
        // 60 ms: an app reading the clipboard straight after the change can still see the old text.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { Self.pressPaste() }
        return true
    }

    // Paste Text without Copy Text: ⌘V needs the text on the clipboard, so it goes there for a moment and what was there
    // before comes back (every item, every type it had), 2 s later, unless the clipboard changed meanwhile. The reasons:
    // the windowed STT's entry.swift (borrowClipboard), the same code.
    var restore: (items: [NSPasteboardItem], count: Int)?

    func borrowClipboard(_ text: String) {
        let kept = restore.flatMap { $0.count == pasteboard.changeCount ? $0.items : nil }   // a copy made since is the person's
        let saved = kept ?? (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
        // Something is there and none of it could be read (macOS 15.4+ lets a person refuse it): there is nothing to bring
        // back, and the text stays rather than an empty clipboard.
        let unread = pasteboard.types?.isEmpty == false && saved.allSatisfy(\.types.isEmpty)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let count = pasteboard.changeCount
        copied.own()
        if unread { return }
        restore = (saved, count)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
            guard let r = restore, r.count == count else { return }
            restore = nil
            guard pasteboard.changeCount == count else { return }
            pasteboard.clearContents()
            if !r.items.isEmpty { pasteboard.writeObjects(r.items) }
            copied.own()
        }
    }

    // MARK: quitting

    // Quit, a log-out or an update in the middle of a dictation: what was said is written first. At most two minutes, and
    // a file being transcribed is not waited for.
    var dictating = 0   // dictations whose text is being made
    // A shortcut's file is read between pieces only while STT stays: quitting waited for the whole of it.
    final class Flag: @unchecked Sendable { private let lock = NSLock(); private var on = false
        var now: Bool { get { lock.lock(); defer { lock.unlock() }; return on } set { lock.lock(); on = newValue; lock.unlock() } } }
    let quitting = Flag()
    func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply {
        quitting.now = true
        if recording { finish() }   // not as by the key: «stt-cli stop» in a terminal is no place for words said to Ambo
        func done() -> Bool { !stopping && dictating == 0 && restore == nil }
        guard !done() else { return .terminateNow }
        let end = Date().addingTimeInterval(120)
        let t = Timer(timeInterval: 0.2, repeats: true) { t in
            MainActor.assumeIsolated {
                guard done() || Date() > end else { return }
                t.invalidate()
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        return .terminateLater
    }

    static func pressPaste() {
        let src = CGEventSource(stateID: .hidSystemState)
        let v = CGKeyCode(keyCode(of: "v", withCommand: true))
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: down)
            e?.flags = .maskCommand
            e?.post(tap: .cghidEventTap)
        }
    }
}

// MARK: start

// The physical key that types this letter in the person's Latin layout: the V of Cmd-V is elsewhere on Dvorak. Under a
// non-Latin layout such as Russian, macOS itself maps Command shortcuts through the Latin one, so that is the one to read.
private let keypad: Set<Int> = [65, 67, 69, 71, 75, 76, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92]   // a MacBook has none of these
func keyCode(of letter: String, in layout: TISInputSource? = nil, withCommand: Bool = false) -> Int {
    guard let source = layout ?? TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
          let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return kVK_ANSI_V }
    let data = unsafeBitCast(raw, to: CFData.self)
    let keys = unsafeBitCast(CFDataGetBytePtr(data), to: UnsafePointer<UCKeyboardLayout>.self)
    // For ⌘V with ⌘ held first: «Dvorak - QWERTY ⌘» has its V elsewhere then. The main keys, then the digits French has under Shift.
    for mods in (withCommand ? [UInt32(cmdKey >> 8)] : []) + [0, UInt32(shiftKey >> 8)] {
    for key in 0..<128 where !keypad.contains(key) {
        var dead: UInt32 = 0, count = 0
        var chars = [UniChar](repeating: 0, count: 4)
        UCKeyTranslate(keys, UInt16(key), UInt16(kUCKeyActionDown), mods, UInt32(LMGetKbdType()),
                       OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &count, &chars)
        if String(utf16CodeUnits: chars, count: count) == letter { return key }
    }
    }
    return kVK_ANSI_V
}

@main struct Main {
    static func main() {
        // ggml keeps a thread that wakes 200 times a second for as long as the Metal device lives (macOS 15+), idle or not.
        setenv("GGML_METAL_NO_RESIDENCY", "1", 1)
        Transcribe.disableLogging()
        let args = CommandLine.arguments
        if args.dropFirst() == ["--has-access"] { exit(AXIsProcessTrusted() ? 0 : 1) }   // access.swift; before the commands, which refuse it
        // The command line (cli.swift) exits when it is one; the app goes on otherwise.
        _ = MainActor.assumeIsolated { runCommandLine(args) }

        // For tests from a terminal only: a copy started as an app (`open -n … --args --pasteboard X`) would send every
        // dictation to a pasteboard of somebody else's choosing (security pass 2026-11-10).
        let pasteboard = args.count > 2 && args[1] == "--pasteboard" && !answersForItself() ? NSPasteboard(name: .init(args[2])) : .general
        // The app proper (launched as an app or by launchd), not a test run from a terminal: one watched copy (cli.swift).
        if answersForItself() { MainActor.assumeIsolated { joinLoginJob() } }

        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = App(pasteboard: pasteboard)
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            app.run()
        }
    }
}
