// STT, speech to text: a hot key starts recording, the same key stops it, and the text lands in the app in front.
// Offline: the only network call is downloading a model the user chose. No logs. History (since brief C): every
// dictation with its audio in one folder, Application Support/STT/History (shared/history.swift), shown in the main
// window (main-window.swift); the small window of before is the Settings window.
//
// Test the whole pipeline without microphone or clipboard: STT.app/Contents/MacOS/STT some.wav (the command line, cli.swift).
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
// field, where macOS gives a tap no key, the Carbon keys of AppWindow (window.swift) stand in.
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
    var pressedAt: TimeInterval?   // uptime
    var starting = false, releasedAt: TimeInterval?   // let go while the recording was still being started
    var window: AppWindow?
    var main: MainWindow?
    var levelTimer: Timer?
    let keepPicker = NSPopUpButton(frame: .zero)
    let picker = NSPopUpButton(frame: .zero)
    let languagePicker = NSPopUpButton(frame: .zero)
    let note = NSTextField(labelWithString: "")
    let stopDownload = NSButton(title: "", target: nil, action: nil)
    var download: Download?
    var downloading: ASRModel?
    var asked = false

    let copied: CopiedWatch   // what the person copies while they speak

    init(pasteboard: NSPasteboard) { self.pasteboard = pasteboard; copied = CopiedWatch(pasteboard) }

    var current: ASRModel? {
        models.first { $0.id == UserDefaults.standard.string(forKey: "model") && $0.isHere }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        Store.shared.start()   // before the window reads its settings: what the person's other devices set comes first
        host = self
        mute.recoverAfterCrash()
        removeRetiredModels()
        // A .part file lives only while the app runs; a crash can leave one behind.
        for m in allModels { try? FileManager.default.removeItem(at: m.path.appendingPathExtension("part")) }
        window = AppWindow(name: "STT", github: "https://github.com/geragarazagh/stt",
                           defaultShortcut: Shortcut(key: kVK_Space, mods: cmdKey | optionKey),
                           defaultCancel: Shortcut(key: kVK_Escape, mods: cmdKey), above: chooserRows(), extra: settingsRows(),
                           showsAtLaunch: false, release: { [weak self] in self?.released(at: $0) }) { [weak self] in self?.pressed(for: self?.takingAmbo, at: $0) }
        window?.onStateChange = { [weak self] in self?.syncTapState() }
        window?.cancelPressed = { [weak self] in
            // As the tap asks (KeyTap): with Pixlift recording too, the press belongs to whichever began last.
            guard let self, self.recording || !self.landings.isEmpty, let c = self.window?.cancelKey, RecordingOrder.shared.isLatest(key: c.key, mods: c.mods) else { return }
            self.cancelByKey()
        }
        RecordingOrder.shared.listen()   // which recording ⌘Esc cancels when Pixlift records too
        if let content = window?.panel.contentView {
            let drop = WindowDrop(frame: content.bounds)
            drop.autoresizingMask = [.width, .height]
            drop.accepts = { [weak self] in self?.current != nil }
            drop.dropped = { [weak self] in self?.transcribeFiles($0) }
            content.addSubview(drop)
        }
        rebuildMenu()
        Words.onChange = { [weak self] in self?.passWords() }
        passWords()
        NotificationCenter.default.addObserver(forName: Store.changedFromCloud, object: nil, queue: .main) { [weak self] n in
            let keys = n.userInfo?["keys"] as? [String] ?? []
            MainActor.assumeIsolated { self?.changedElsewhere(keys) }
        }
        setUpShelf()
        // And every hour: the period runs out for one who does not dictate too.
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in MainActor.assumeIsolated { History.shared.purge(); Shelf.shared.reload() } }.tolerance = 600
        History.shared.purge()   // what the keep setting no longer allows
        let strays = History.shared.takeStrays()
        if strays > 0 {
            report(strays == 1 ? L("A recording without its text was found") : String(format: L("%d recordings without their text were found"), strays),
                   L("In Recently Deleted for 30 days. Recover makes the text again."))
        }
        toRescue = History.shared.waitingForText(History.shared.takeUnfinished(model: current?.id ?? "", language: UserDefaults.standard.string(forKey: "language")))
        Shelf.shared.reload()
        // No model: the Settings window, where the model is chosen. Otherwise the main window, unless STT started in the
        // background (Open at Login) with nothing to say.
        if let m = current {
            load(m)
            if window?.wantedAtLaunch == true { showMain(); demo() }
            #if TESTCOPY
            if ProcessInfo.processInfo.environment["STT_UNSEEN"] != nil { demo() }   // with --background: nothing shows, STT_SNAP draws
            #endif
        } else { window?.show(); demo() }   // demo(): the test copy only
        // The tap is off and nothing is under way that starting again would cut off.
        Access.shared.needed = { [weak self] in self.map { $0.keyTap == nil && $0.idle } ?? false }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(accessChanged), name: Access.changed,
                                                            object: nil, suspensionBehavior: .deliverImmediately)
        tryTap()
        control.toggle = { [weak self] in
            guard let self else { return "STT is not ready." }
            if self.current == nil && !self.recording { return "No model: choose one in the STT window." }
            DispatchQueue.main.async { self.pressed() }   // answered first: an alert it may raise would hold the answer back
            return "ok"
        }
        control.edit = { [weak self] c in
            let r: (ok: Bool, answer: String)
            if c.first == "record", c.count == 2 { return self?.record(c[1]) ?? "STT is not ready." }
            switch (c.first, c.count) {
            case ("add-word", 2): r = Words.add(word: c[1])
            case ("add-pair", 3): r = Words.add(heard: c[1], written: c[2])
            case ("remove-word", 2): r = Words.remove(word: c[1])
            case ("remove-pair", 2): r = Words.remove(heard: c[1])
            default: return "Unknown command."
            }
            guard r.ok else { return r.answer }
            // The dictionary window shows it at once, unless the person is typing there (then once the edit ends).
            self?.dictionary?.reload(elsewhere: true)
            // The window's own note for a model that ignores the list, said to the agent too.
            if c.first == "add-word", self?.current?.id == "parakeet-ultra" {
                return "ok " + r.answer + " (Parakeet, the model in use, takes no word list: only replacements work with it.)"
            }
            return "ok " + r.answer
        }
        control.ambo = { [weak self] fd, pid in if let self { self.connected(fd, pid: pid) } else { close(fd) } }
        control.start()
        launched = true
        // Opened by Finder with files: only the files window, unless there is no model to work with.
        if !openedAtLaunch.isEmpty {
            if current != nil { window?.panel.orderOut(nil) }
            openFiles(openedAtLaunch, from: launchSender)
            openedAtLaunch = []
        }
    }

    // One question at a time: two system dialogs at once land on top of each other.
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
        guard let window else { return nil }
        return KeyTapState(
            shortcut: window.shortcut,
            cancelKey: window.cancelKey,
            canCancel: recording || !landings.isEmpty,
            watchesPaste: recording,
            capturingShortcut: window.recording && window.panel.isKeyWindow
        )
    }

    func syncTapState() {
        guard let state = currentTapState else { return }
        keyTap?.update(state: state)
        // Only with the event tap at work is there a cancel key, its own or, over a password field, the hot key beside it: without
        // Accessibility there is none to tell the others about.
        RecordingOrder.shared.set(cancelKey: state.canCancel && keyTap != nil ? state.cancelKey.map { ($0.key, $0.mods) } : nil)
        window?.holdCancel(state.canCancel && keyTap != nil ? state.cancelKey : nil)
    }

    // Some app's Accessibility changed, perhaps this one's; the answer may lag behind the news. AXIsProcessTrusted can go on
    // saying yes after it was taken away, so the tap is dropped and made anew (tryTap): that only works with the permission.
    // Not during a recording, whose end the tap is waiting for; watchTrust goes on looking then.
    @objc private func accessChanged() {
        Access.shared.changedNow()
        for wait in [0.5, 5] { DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.keyTap != nil, self.idle, self.window?.recording != true else { return }
            self.dropTap()
            self.tryTap()
        } }
    }

    private func dropTap() {
        keyTap?.stop()
        keyTap = nil
        if let w = window { w.tapOwnsKeys = false; _ = w.register(w.shortcut); w.refresh() }
        syncTapState()
    }

    // Accessibility can be granted at any moment after launch, and on macOS 27 this process never learns of it: access.swift.
    private var tapLooking = false
    func tryTap() {
        guard window?.tapOwnsKeys == false, !tapLooking else { return }
        // The check comes first: asking for a tap without the grant can raise a dialog of its own.
        if AXIsProcessTrusted(), let state = currentTapState,
           let tap = KeyTap(state: state, onAction: { [weak self] action in
               MainActor.assumeIsolated { self?.handleTapAction(action) }
           }) {
            keyTap = tap
            UserDefaults.standard.removeObject(forKey: Access.restarted)
            window?.tapOwnsKeys = true
            window?.refresh()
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
        case .pressed(let at):
            pressed(for: takingAmbo, at: at)
        case .released(let at):
            released(at: at)
        case .pasted: if let app = Self.front { copied.pasted(in: app) }
        case .cancel:
            cancelByKey()
        case .recorded(let key, let mods):
            if window?.recording == true, window?.panel.isKeyWindow == true {
                window?.recorded(key: key, mods: mods)
            }
        }
    }

    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if current == nil { window?.show() } else { showMain() }
        return false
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
        // A file being transcribed stops at its next piece: the sync below would otherwise wait for the whole file.
        fileJob?.stop()
        ambo?.close()
        engine.giveUp(); second.giveUp()   // the two minutes are over: its sound is on disk, and the next launch reads it
        engine.queue.sync { engine.release() }
        second.queue.sync { second.release() }
    }

    // MARK: settings

    // Model and language first: a shortcut means nothing without a model, and what is on offer depends on it.
    func chooserRows() -> NSView {
        // The pickers take the same column as the key buttons below them. The line under them shows a download.
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 74))
        func label(_ s: String, _ y: CGFloat) {
            let l = NSTextField(labelWithString: s)
            l.font = .systemFont(ofSize: 13)
            l.frame = NSRect(x: 20, y: y, width: 136, height: 18)
            row.addSubview(l)
        }
        label(L("Model"), 53)
        picker.frame = NSRect(x: 340 - 20 - 160, y: 48, width: 160, height: 26)
        picker.target = self; picker.action = #selector(picked)
        picker.setAccessibilityLabel(L("Model")); languagePicker.setAccessibilityLabel(L("Language")); keepPicker.setAccessibilityLabel(L("History"))
        picker.refusesFirstResponder = true
        row.addSubview(picker)
        label(L("Language"), 23)
        languagePicker.frame = NSRect(x: 340 - 20 - 160, y: 18, width: 160, height: 26)
        languagePicker.target = self; languagePicker.action = #selector(pickedLanguage)
        languagePicker.refusesFirstResponder = true
        row.addSubview(languagePicker)
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.alignment = .right
        note.frame = NSRect(x: 20, y: 0, width: 300, height: 14)
        row.addSubview(note)
        stopDownload.title = L("Cancel")
        stopDownload.bezelStyle = .rounded
        stopDownload.controlSize = .small
        stopDownload.font = .systemFont(ofSize: 11)
        stopDownload.sizeToFit()
        stopDownload.frame.origin = NSPoint(x: 20, y: 0)
        stopDownload.target = self; stopDownload.action = #selector(cancelDownload)
        stopDownload.refusesFirstResponder = true
        stopDownload.isHidden = true
        row.addSubview(stopDownload)
        return row
    }

    // Below Open at Login, in groups with the window's own gap between groups (51 pt from the middle of a group's last row
    // to the middle of the next one's first, as from Language to Recording; 30 pt between rows inside a group), his
    // order 2026-11-10: Pause Media and Mute Sound together, since both act while recording; Paste Text and Copy Text
    // (2026-11-13, his pick of two switches as on the iPhone) together, since both follow recognition, paste first as the
    // key's main job and copy as what it leaves on the clipboard (Superwhisper and Handy order them so too); then the row
    // that transcribes a file, an action and not a setting, with its one switch under it (0.5: subtitles beside the text,
    // a file's own option, so it sits in the file's group); the dictionary as a group of its own.
    // Open at Login (window.swift) sits with its middle 18 pt above this view's top edge, so the rows count down from it.
    func settingsRows() -> NSView {
        let gap: CGFloat = 51, step: CGFloat = 30
        let pause = 18 - gap, mute = pause - step, paste = mute - gap, copy = paste - step, insert = copy - step, file = insert - gap, subtitles = file - step - 2, words = subtitles - gap - 2   // middles
        let history = words - gap
        let height = -history + 14   // the history row's menu is 28 tall and ends at the bottom edge
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: height))
        func label(_ s: String, _ y: CGFloat) {
            let l = NSTextField(labelWithString: s)
            l.font = .systemFont(ofSize: 13)
            l.frame = NSRect(x: 20, y: y, width: 240, height: 18)
            row.addSubview(l)
        }
        func toggle(_ s: String, _ key: String, _ standard: Bool, _ middle: CGFloat) {
            let y = height + middle - 10
            label(s, y + 1)
            let t = NSSwitch()
            t.controlSize = .small
            t.sizeToFit()
            t.frame.origin = NSPoint(x: 340 - 20 - t.frame.width + 5, y: y)   // the switch draws 5 pt inside its frame
            t.identifier = NSUserInterfaceItemIdentifier(key)
            t.state = UserDefaults.standard.object(forKey: key) as? Bool ?? standard ? .on : .off
            t.target = self; t.action = #selector(switched(_:))
            t.refusesFirstResponder = true
            t.setAccessibilityLabel(s)
            row.addSubview(t)
            switches[key] = (t, standard)
        }
        toggle(L("Pause Media"), "pauseMedia", false, pause)
        toggle(L("Mute Sound"), "mute", false, mute)
        toggle(L("Paste Text"), "paste", true, paste)
        toggle(L("Copy Text"), "copyText", true, copy)
        // What is copied during a dictation stands in its text (copied.swift; 2026-12-26).
        toggle(L("Insert Copied Items"), "insertCopied", true, insert)
        toggle(L("Save Subtitles (.srt)"), "subtitles", false, subtitles)
        // Two actions, not settings: a real push button each in the column of the key buttons, their frame and style (his
        // word 2026-11-10: a dashed «Drop Here» well didn't look clickable). A push button is 28 tall against a switch's
        // 20, so the rows next to one sit 2 pt further away than the plain steps.
        func action(_ s: String, _ b: NSButton, _ title: String, _ middle: CGFloat, _ selector: Selector) {
            let y = height + middle - 14
            label(s, y + 5)
            b.title = title
            b.frame = NSRect(x: 340 - 20 - 160, y: y, width: 160, height: 28)
            b.setAccessibilityLabel("\(s), \(title)")
            b.bezelStyle = .rounded
            b.target = self; b.action = selector
            b.refusesFirstResponder = true
            row.addSubview(b)
        }
        // The system's file chooser at once.
        action(L("Transcribe File"), chooseButton, L("Choose File…"), file, #selector(chooseFiles))
        action(L("Dictionary"), wordsButton, L("Edit…"), words, #selector(showDictionary))
        // How much history is kept: a menu in the same column (this Mac's own).
        label(L("History"), height + history - 9)
        keepPicker.frame = NSRect(x: 340 - 20 - 160, y: height + history - 14, width: 160, height: 26)
        keepPicker.target = self; keepPicker.action = #selector(pickedKeep)
        keepPicker.refusesFirstResponder = true
        row.addSubview(keepPicker)
        rebuildKeep()
        return row
    }

    let wordsButton = NSButton(title: "", target: nil, action: nil)
    var dictionary: DictionaryWindow?
    @objc func showDictionary() {
        if dictionary == nil {
            let w = DictionaryWindow()
            w.beside = { [weak self] in self?.window?.panel }
            w.takesWords = { [weak self] in self?.current?.id != "parakeet-ultra" }
            dictionary = w
        }
        dictionary?.show()
    }

    // The engine gets its own copy on its queue, at launch and after every change in the dictionary window.
    func passWords() {
        let all = Words.words, preset = Set(presetWords.map { $0.lowercased() }), pairs = Words.replacements
        let own = all.filter { !preset.contains($0.lowercased()) }, builtIn = all.filter { preset.contains($0.lowercased()) }
        let engine = self.engine
        engine.aheadOfFiles { engine.ownWords = own; engine.builtIn = builtIn; engine.pairs = pairs }
    }

    // Cancelled, nothing else opens; chosen, the files window shows the work.
    @objc func chooseFiles() {
        guard current != nil, let main = NSApp.keyWindow ?? window?.panel else { return }
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        p.allowedContentTypes = [.audiovisualContent]
        p.prompt = L("Transcribe")
        p.beginSheetModal(for: main) { [weak self] r in
            if r == .OK, !p.urls.isEmpty { self?.transcribeFiles(p.urls) }
        }
    }

    var switches: [String: (view: NSSwitch, standard: Bool)] = [:]

    @objc func switched(_ t: NSSwitch) {
        if let key = t.identifier?.rawValue { Store.shared.set(t.state == .on, key) }
    }

    // Values another device of the person's set (store.swift): the window and the engine follow at once.
    func changedElsewhere(_ keys: [String]) {
        for key in keys {
            if let s = switches[key] { s.view.state = isOn(key, s.standard) ? .on : .off }
        }
        if keys.contains("language") { rebuildLanguages() }
        if keys.contains(Keep.key) { rebuildKeep(); History.shared.purge(); Shelf.shared.reload() }
        if keys.contains("words") || keys.contains("replacements") { passWords(); dictionary?.reload(elsewhere: true) }
    }

    func isOn(_ key: String, _ standard: Bool = false) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? standard
    }

    // The list: each model with what a person needs to choose it. Then the folder, and the delete for the one in use.
    func rebuildMenu() {
        chooseButton.isEnabled = current != nil   // with no model there is nothing to transcribe with
        picker.removeAllItems()
        let shown = downloading ?? current
        if shown == nil {
            picker.addItem(withTitle: L("Choose a Model"))
        }
        for m in models {
            picker.addItem(withTitle: m.title)
            picker.lastItem?.representedObject = m.id
            // NSMenuItem.subtitle starts at macOS 14.4; this draws the same on every system.
            let line = [sizeText(m.size), m.isHere ? L("Downloaded") : nil].compactMap { $0 }.joined(separator: " · ")
            let text = NSMutableAttributedString(string: m.title, attributes: [.font: NSFont.menuFont(ofSize: 13)])
            text.append(NSAttributedString(string: "\n" + line, attributes: [.font: NSFont.menuFont(ofSize: 11)]))
            picker.lastItem?.attributedTitle = text
        }
        picker.menu?.addItem(.separator())
        if FileManager.default.fileExists(atPath: modelsFolder.path) {
            picker.addItem(withTitle: L("Show in Finder"))
            picker.lastItem?.action = #selector(showFolder)
            picker.lastItem?.target = self
        }
        for m in models where m.isHere {
            picker.addItem(withTitle: String(format: L("Delete %@…"), m.title))
            picker.lastItem?.identifier = NSUserInterfaceItemIdentifier(m.id)   // not its place: the list may change under an open menu
            picker.lastItem?.action = #selector(deleteModel(_:))
            picker.lastItem?.target = self
        }
        if picker.menu?.items.last?.isSeparatorItem == true { picker.menu?.removeItem(picker.menu!.items.last!) }
        if let shown { picker.selectItem(at: picker.indexOfItem(withRepresentedObject: shown.id)) } else { picker.selectItem(at: 0) }
        // The closed button shows the name alone, not the menu's two lines.
        let cell = picker.cell as? NSPopUpButtonCell
        cell?.usesItemFromMenu = false
        cell?.menuItem = NSMenuItem(title: shown?.title ?? L("Choose a Model"), action: nil, keyEquivalent: "")
        rebuildLanguages()
    }

    // Automatic, then the languages of the model in use by name, in the language of the window. A choice the model can't
    // take stays stored and counts as Automatic, so going back to the other model brings it back.
    func rebuildLanguages() {
        languagePicker.removeAllItems()
        languagePicker.addItem(withTitle: L("Automatic"))
        languagePicker.isEnabled = current?.languages.isEmpty == false
        let locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
        let named: [(code: String, name: String)] = (current?.languages ?? []).compactMap { (code: String) -> (code: String, name: String)? in
            // Whisper's own code for Javanese is jw; the standard one is jv.
            guard let n = locale.localizedString(forLanguageCode: code == "jw" ? "jv" : code) else { return nil }
            return (code, n.prefix(1).uppercased(with: locale) + n.dropFirst())
        }
        for l in named.sorted(by: { $0.name.compare($1.name, locale: locale) == .orderedAscending }) {
            languagePicker.addItem(withTitle: l.name)
            languagePicker.lastItem?.representedObject = l.code
        }
        let chosen = UserDefaults.standard.string(forKey: "language")
        let index = chosen.map { languagePicker.indexOfItem(withRepresentedObject: $0) } ?? -1
        languagePicker.selectItem(at: max(index, 0))
        let code = languagePicker.selectedItem?.representedObject as? String
        let engine = self.engine
        engine.aheadOfFiles { engine.forced = code }
    }

    @objc func pickedLanguage() {
        Store.shared.set(languagePicker.selectedItem?.representedObject as? String, "language")
        rebuildLanguages()
    }

    @objc func picked() {
        guard let id = picker.selectedItem?.representedObject as? String, let m = models.first(where: { $0.id == id }) else { return }
        guard m.id != current?.id || downloading != nil else { return }
        if m.isHere {
            UserDefaults.standard.set(m.id, forKey: "model")
            stopFetching()
            rebuildMenu()
            load(m)
        } else if m.id != downloading?.id {
            confirmDownload(m)
        }
    }

    func alert(_ title: String, _ text: String, _ buttons: [String]) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        for b in buttons { a.addButton(withTitle: b) }
        return a.runModal()
    }

    // The size is the whole point of asking: on mobile internet a gigabyte is a person's money.
    func confirmDownload(_ m: ASRModel) {
        defer { rebuildMenu() }
        let free = (try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? .max
        if free < m.size + 100_000_000 {
            _ = alert(L("Not enough disk space"), String(format: L("%1$@ needs %2$@. Free: %3$@."), m.title, sizeText(m.size), sizeText(free)), ["OK"])
            return
        }
        let answer = alert(String(format: L("Download %@?"), m.title), sizeText(m.size), [L("Download"), L("Cancel")])
        if answer == .alertFirstButtonReturn { fetch(m) }
    }

    func fetch(_ m: ASRModel) {
        stopFetching()
        do { try FileManager.default.createDirectory(at: modelsFolder, withIntermediateDirectories: true) }
        catch { report("STT: \(m.title)", "\(error)"); return }
        downloading = m
        note.stringValue = L("Downloading…")
        stopDownload.isHidden = false
        let d = Download(url: m.url, target: m.path, sha: m.sha256, size: m.size, progress: { [weak self] p in
            DispatchQueue.main.async {
                guard let self, self.downloading?.id == m.id else { return }
                self.note.stringValue = "\(L("Downloading…")) \(Int(p * 100))%"
            }
        }, done: { [weak self] failure in
            DispatchQueue.main.async {
                guard let self, self.downloading?.id == m.id else { return }
                self.download = nil; self.downloading = nil
                self.note.stringValue = ""
                self.stopDownload.isHidden = true
                if let failure {
                    self.rebuildMenu()
                    report("STT: \(m.title)", failure)
                } else {
                    UserDefaults.standard.set(m.id, forKey: "model")
                    self.rebuildMenu()
                    self.load(m)
                }
            }
        })
        download = d
        rebuildMenu()
        d.start()
    }

    func stopFetching() {
        download?.cancel()
        download = nil; downloading = nil
        note.stringValue = ""
        stopDownload.isHidden = true
    }

    @objc func cancelDownload() {
        stopFetching()
        rebuildMenu()
    }

    @objc func showFolder() {
        NSWorkspace.shared.open(modelsFolder)
        rebuildMenu()
    }

    @objc func deleteModel(_ item: NSMenuItem) {
        defer { rebuildMenu() }
        guard let m = models.first(where: { $0.id == item.identifier?.rawValue }) else { return }
        let answer = alert(String(format: L("Delete %@?"), m.title), sizeText(m.size), [L("Delete"), L("Cancel")])
        guard answer == .alertFirstButtonReturn else { return }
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
            report("STT: \(m.title)", "\(error)")
        }
        ambo?.ready()   // the model in use may be the one that went
    }

    // Dictations a crash cut off, already safe in Recently Deleted, get their text now that a model is there, and with it
    // their place in the list. Not pasted: whatever is in front by now is not what they were said into.
    var toRescue: [Recording] = []
    private func rescue() {
        let rs = toRescue; toRescue = []
        for r in rs {
            guard let u = r.audioURL, let id = r.id?.uuidString else { continue }
            let engine = self.engine, model = current?.id
            dictating += 1
            engine.queue.async {
                History.trying(id)
                let result = Result { try engine.transcribe(try readMedia(u)) { _ in engine.letOthersThrough(); return true } }
                if case .failure(Failure.stopped) = result { History.tryLater(id) }   // STT is ending: at the next launch
                DispatchQueue.main.async {
                    self.dictating -= 1
                    switch result {
                    case .success(let text):
                        let done = !text.isEmpty && History.shared.rescued(r, text: text, model: model)
                        if done || text.isEmpty || r.text != nil || r.managedObjectContext == nil { History.tried(id) }
                        if !done, !text.isEmpty, r.text == nil, r.managedObjectContext != nil {    // not written: made again at the next launch
                            History.tryLater(id)
                            self.afterThePaste { report(L("The history could not be written"), L("The text of a recording cut off when STT last ended is made again when it next starts. Its sound is in Recently Deleted.")) }
                        }
                        guard done else { return }
                        Shelf.shared.reload()
                    case .failure(Failure.stopped): break
                    case .failure(Failure.noModel): History.tryLater(id); self.toRescue.append(r)
                    case .failure where r.managedObjectContext == nil: History.tried(id)   // erased meanwhile
                    case .failure(let e): report(L("Transcription failed"), "\(e)\n" + L("The recording was cut off when STT last ended. It is in Recently Deleted."))
                    }
                }
            }
        }
    }

    func load(_ m: ASRModel) {
        dictionary?.refresh()   // its line about Parakeet follows the model
        note.stringValue = L("Loading…")
        let engine = self.engine
        engine.aheadOfFiles {
            do {
                try engine.load(path: m.path.path)
                DispatchQueue.main.async { self.note.stringValue = self.downloading == nil ? "" : self.note.stringValue; self.askPermissions(); self.ambo?.ready(); self.rescue() }
            } catch {
                DispatchQueue.main.async { self.note.stringValue = ""; report("STT: \(m.title)", "\(error)") }
            }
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
        guard current != nil else { window?.show(); return }   // or the words would be lost for want of a model
        switch microphoneAccess() {
        case .authorized: break
        case .notDetermined: AVCaptureDevice.requestAccess(for: .audio) { _ in }; return
        default:
            settingsAlert(L("STT has no access to the microphone."), "Privacy_Microphone")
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
        lostMicrophone = nil; microphoneStill = false; saidStill = false
        recorder.onLost = { [weak self] in
            self?.mute.off()   // or the sound below would not be heard
            NSSound.beep()   // the microphone is gone, so nothing records it
            self?.link?.say(["is": "level", "level": 0])
            self?.lostMicrophone = L("The microphone was disconnected")   // said at the end: an alert now would take the place of the app being dictated into
        }
        do {
            try recorder.start()
            recording = true
            pressedAt = at
            showRecording()
            silenceTimer?.invalidate()
            silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkMicrophone() }
            }
            link = l
            startReadingAhead()
            if let l { tellRecording(l) }
        } catch {
            soundBack()
            report(L("Recording failed"), (error as NSError).domain == "STT" ? error.localizedDescription : "\(error)")
        }
    }

    func released(at: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        defer { if !starting { pressedAt = nil } }
        if starting { releasedAt = at; return }
        if recording, let t = pressedAt, at - t >= holdSeconds { finishByKey() }
    }

    private var lostMicrophone: String?, microphoneStill = false, saidStill = false, stillFor = 0.0

    func soundBack() {
        mute.off()
        media.resume()
    }

    // A microphone that gives nothing is said after 3 seconds, not found out after a long dictation that left no text.
    var silenceTimer: Timer?
    var startedAt: Date { Shelf.shared.started }
    private func checkMicrophone() {
        guard recording else { silenceTimer?.invalidate(); return }
        switch recorder.listening() {
        case .waiting: break
        case .heard:
            // It lived and has given nothing since: the person speaks to a muted headset. Heard once in a recording: some
            // microphones cut every pause to nothing, and some people mute theirs to think. Said at the end too, unless it
            // came back within a minute.
            let still = recorder.still()
            if still >= SilenceWatch.gone, !microphoneStill {
                microphoneStill = true; stillFor = 0
                if !saidStill { saidStill = true; mute.off(); NSSound.beep() }   // muted, it would not be heard
            }
            guard microphoneStill else { break }
            stillFor = max(stillFor, still)
            if stillFor >= 60 { lostMicrophone = String(format: L("No sound came from “%@” for a while"), Recorder.microphoneName()) }
            if still < 1 {
                microphoneStill = false
                if isOn("mute") && !inCall() { mute.on() }
            }
        case .nothing:
            silenceTimer?.invalidate()
            let name = Recorder.microphoneName()   // before the stop, while it is the one in use
            cancel(keep: false)   // there is nothing in it
            handOut("")
            // On the next turn of the run loop: a timer doesn't fire again while its own call runs an alert.
            noSoundAlert(name)
        }
    }

    private func noSoundAlert(_ name: String) { lastLost = true; lostID = nil; afterThisBlock { self.showNoSound(name) } }
    private func showNoSound(_ name: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = String(format: L("No sound from “%@”"), name)
        a.informativeText = L("Nothing was recorded. Check the input device and its input volume in Sound settings.")
        a.addButton(withTitle: L("Open Sound Settings"))
        a.addButton(withTitle: "OK")
        if a.runModal() == .alertFirstButtonReturn, let u = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension?input") {
            NSWorkspace.shared.open(u)
        }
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
        levelTimer?.invalidate()
        Shelf.shared.stopped = Date()   // the clock and the wave end here, whatever is still being read
        settlePhase()
        link?.say(["is": "cancelled"])
        guard keep else { saved?.discard(); return }
        cancelled(pcm, n, m, language, saved: saved)
    }
    // Its text is made after all, for Recently Deleted.
    private func cancelled(_ pcm: [Float], _ n: Int, _ m: ASRModel?, _ language: String?, saved: Unfinished?) {
        guard let kept = throwAway(pcm, m, language, saved: saved), m != nil else { forget(n); return }
        nonisolated(unsafe) let r = kept   // touched on the main thread alone
        let engine = self.engine
        Shelf.shared.busy.insert(kept.objectID)
        engine.queue.async {   // in its turn, and a dictation begun meanwhile goes first
            let text = try? engine.transcribe(pcm, recording: n) { _ in engine.letOthersThrough(); return true }, by = engine.path
            DispatchQueue.main.async {
                Shelf.shared.busy.remove(r.objectID)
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
        if let r = l.kept { Shelf.shared.busy.insert(r.objectID) }
        dictating -= 1
        settlePhase()
    }
    func readTakenBack(_ l: Landing?, text: String?, by: String?, _ m: ASRModel?) {
        guard let r = l?.kept else { return }
        Shelf.shared.busy.remove(r.objectID)
        textForCancelled(r, text, by: by, m)
    }
    // A cancelled dictation's sound into Recently Deleted.
    private func throwAway(_ pcm: [Float], _ m: ASRModel?, _ language: String?, saved: Unfinished?) -> Recording? {
        saved?.cancelled()   // left on disk by a history that takes nothing, it does not come back into the list at the next launch
        let kept = History.shared.addCancelled(samples: pcm, model: m?.id ?? "", language: language)
        History.shared.settle(saved, pcm, kept: kept)
        if kept != nil { Shelf.shared.reload() }
        return kept
    }
    private func textForCancelled(_ r: Recording, _ text: String?, by: String?, _ m: ASRModel?) {
        // Erased meanwhile, or taken back and read: left as it is.
        guard let text, !text.isEmpty, r.managedObjectContext != nil, !r.isDeleted, r.text == nil else { return }
        History.shared.reread(r, text: text, model: models.first { $0.path.path == by }?.id ?? m?.id)
        Shelf.shared.reload()
    }

    // `stt-cli record start | stop | cancel`: what the two keys do, for a script that must know which of them it presses.
    func record(_ what: String) -> String {
        switch what {
        case "start":
            if stopping || starting { return stillEnding }
            if recording { return "Already recording." }
            if current == nil { return "No model: choose one in the STT window." }
            pressed()   // its alerts come after the answer (afterThisBlock)
            return recording ? "ok" : microphoneAccess() == .authorized ? "Recording failed." : "STT has no access to the microphone."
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
    // Nothing recorded, transcribed, downloaded or given back to the clipboard, no file being read: STT may start itself again.
    var idle: Bool {
        !recording && !stopping && dictating == 0 && downloading == nil && restore == nil && fileJob == nil && fileQueue.isEmpty
            && Shelf.shared.busy.isEmpty && ambo?.receiving != true
    }

    // What ambo.swift, the same file in both editions, asks of the app.
    func readingBegan() { dictating += 1 }
    func readingEnded(_ r: Recording?) {
        if r != nil { lastLost = false }
        sayLostMicrophone()
        dictating -= 1
        settlePhase()
        if let r { Shelf.shared.added(r) }
    }
    // The words are not lost with the reading: the sound waits in Recently Deleted. Ambo says that it failed.
    func notRead(_ pcm: [Float], _ m: ASRModel?, _ language: String?, saved: Unfinished?, _ error: Error) {
        lastLost = true
        let kept = History.shared.addCancelled(samples: pcm, model: m?.id ?? "", language: language)
        lostID = kept?.id
        History.shared.settle(saved, pcm, kept: kept)
        if kept != nil { Shelf.shared.reload() }
    }
    var lastLost = false   // a whole dictation gave no text (shared/intents.swift)
    var lostID: UUID?      // its record in Recently Deleted
    // It has its text now and is in the list: it is the last dictation again.
    func found(_ r: Recording) { if lastLost, r.id != nil, r.id == lostID, r.removed == nil, r.text?.isEmpty == false { lastLost = false } }
    // Ambo went while its text was being made: the text is on the clipboard.
    func waits() { if !recording { NSSound(named: "Tink")?.play() } }
    // Whether its sound is kept.
    func noSpeech(_ pcm: [Float], _ m: ASRModel?, _ language: String?) -> Bool {
        lastLost = true
        let kept = History.shared.addCancelled(samples: pcm, model: m?.id ?? "", language: language)
        lostID = kept?.id
        guard kept != nil else { return false }
        Shelf.shared.reload()
        return true
    }

    // A history that takes nothing was found out only by missing it. Once in a run: the next dictations are pasted as this one was.
    private var saidNotKept = false
    func notKept(copy: Bool) {   // `copy`: there is one on disk (none of what came from a phone)
        lastLost = true; lostID = nil
        guard !saidNotKept else { return }
        saidNotKept = true
        afterThePaste { report(L("The history could not be written"), L(copy ? "New dictations are not in the list. What the disk took of their sound is tried again when STT next starts." : "New dictations are not in the list.")) }
    }
    // The ⌘V of a text is on its way for a moment after its delivery: an alert at once took it in its app's place.
    private func afterThePaste(_ f: @escaping @MainActor () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        // Nor over the next recording, or before its text is pasted.
        guard !self.recording, !self.stopping, self.dictating == 0 else { self.afterThePaste(f); return }
        afterThisBlock(f)
    } }
    let alerts = true   // STT names the microphone and opens the setting: Ambo adds no alert of its own

    private var lostCall = false, saidCall: [Recorder.CallMissed: Date] = [:]
    private func sayLostMicrophone() {
        if lostCall, !recording {
            lostCall = false
            afterThePaste { report(L("Nothing was recorded of the other side of the call"), L("If somebody spoke there, allow STT in System Settings > Privacy & Security > Screen & System Audio Recording.")) }
        }
        guard let what = lostMicrophone, !recording else { return }
        lostMicrophone = nil
        afterThePaste { report(what, L("What was said then was not recorded.")) }
    }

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
        levelTimer?.invalidate()
        Shelf.shared.stopped = Date(); Shelf.shared.phase = .transcribing
        link?.say(["is": "reading"])   // at the press, not after the tail: the wave stands still at once
        DispatchQueue.main.asyncAfter(deadline: .now() + tailSeconds) { [self] in
            stopping = false
            silenceTimer?.invalidate()
            // Stopped before the 3 seconds were over (a short phrase with the key held), and not a sound came in it.
            let seconds = Date().timeIntervalSince(Shelf.shared.started)
            let dead = seconds >= 1 && recorder.listening() != .heard, name = dead ? Recorder.microphoneName() : ""
            let goes = landing?.cancelled == true
            stopReadingAhead(forget: dead || recorder.hasCall)   // a call's other side is not in what was read
            let call = recorder.hasCall, copies = copied.take(), pcm = recorder.stop(), saved = writtenDown(pcm, call: call)
            if link == nil { secondDone() }   // loaded for the copies, it goes ten minutes from now
            let m = current, language = UserDefaults.standard.string(forKey: "language")
            soundBack()
            // Each kind once in twelve hours: an alert after every dictation of a call took the app the person was in.
            if let missed = recorder.callMissed, Date().timeIntervalSince(saidCall[missed] ?? .distantPast) > 12 * 3600 { saidCall[missed] = Date(); lostCall = true }
            if dead {
                saved?.discard(); _ = landed(landing)
                handOut("")
                settlePhase()
                // The alert here names the microphone.
                link.map { l in   // the pictures and files are not lost with the voice
                    let left = goes ? [] : l.over(missing(copies, in: l.pid)).said
                    l.say(["is": "cancelled"].merging(left.isEmpty ? [:] : ["copied": left, "marks": 0]) { a, _ in a })
                }
                if !goes { noSoundAlert(name) }
                return
            }
            if goes {
                handOut("")
                settlePhase()
                link?.say(["is": "cancelled"])
                cancelled(pcm, recordingNumber, m, language, saved: saved)
                return
            }
            if let l = link {
                transcribe(pcm, recording: recordingNumber, for: l, id: nil, copies: copies, saved: saved, waiters: takeWaiters(), landing: landing)
            } else { transcribe(pcm, recording: recordingNumber, into: front, copies: missing(copies, in: front), saved: saved, waiters: takeWaiters(), landing: landing) }
        }
    }

    // What the window shows when something has ended: the text of an earlier dictation may land while the next is being said,
    // and the window called that one «not recording» with the microphone on.
    private func settlePhase() {
        guard !recording, !stopping else { return }
        Shelf.shared.phase = dictating > 0 ? .transcribing : .idle
    }

    // The recording is here and in its copy on disk (`saved`), and both go when this ends. If recognition fails it can be
    // tried again; left at that, its sound waits in Recently Deleted.
    func transcribe(_ pcm: [Float], recording: Int, into front: pid_t?, copies: [Copied] = [], saved: Unfinished?, waiters: [(String) -> Void], landing: Landing? = nil) {
        // The model and language that make the text, not those chosen by the time it lands.
        let engine = self.engine, m = current, language = UserDefaults.standard.string(forKey: "language")
        // Ended in STT's own window: it is opened there, but not over a text being corrected when the key was pressed.
        let shown = front == nil && (Shelf.shared.byButton || !Shelf.shared.writing())
        Shelf.shared.byButton = false
        dictating += 1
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
                    Shelf.shared.expected = shown
                    self.handOut(text, to: waiters)
                    // Speech that came back as nothing is not thrown away with it; under 5 s it is a slip of the key.
                    let lost = text.isEmpty && pcm.count >= 5 * 16000 && !self.noSpeech(pcm, m, language)
                    if !text.isEmpty { self.lastLost = false }
                    History.shared.add(text: text, samples: pcm, model: models.first { $0.path.path == by }?.id ?? m?.id ?? "", language: language) { r in
                        // Not taken by the history (a full disk, a damaged store): the copy waits for the next launch.
                        if r != nil || text.isEmpty && !lost || History.shared.keep == .never { saved?.discard() } else { self.notKept(copy: saved != nil) }
                        self.readingEnded(r)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.landed(landing) else { self.readTakenBack(landing, text: nil, by: nil, m); return }   // its sound is kept
                    self.dictating -= 1
                    self.lastLost = true; self.lostID = nil
                    self.settlePhase()
                    self.handOut("", to: waiters)   // a shortcut does not wait for the alert to be answered
                    afterThisBlock {
                    let a = NSAlert()
                    a.messageText = L("Transcription failed")
                    a.informativeText = "\(error)"
                    a.addButton(withTitle: L("Try Again"))
                    a.addButton(withTitle: L("Copy"))
                    a.addButton(withTitle: "OK")
                    NSApp.activate(ignoringOtherApps: true)
                    switch a.runModal() {
                    case .alertFirstButtonReturn:
                        let again = Landing(recording); self.landings.append(again)
                        self.transcribe(pcm, recording: recording, into: front, copies: copies, saved: saved, waiters: [], landing: again); return
                    case .alertSecondButtonReturn:
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("\(L("Transcription failed"))\n\(error)", forType: .string)
                    default: break
                    }
                    let kept = History.shared.addCancelled(samples: pcm, model: m?.id ?? "", language: language)
                    self.lostID = kept?.id
                    History.shared.settle(saved, pcm, kept: kept)
                    if kept != nil { Shelf.shared.reload() }
                    }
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
        return await withCheckedContinuation { (c: CheckedContinuation<Result<String, Error>, Never>) in
            engine.queue.async {
                do {
                    let r = try engine.transcribeTimed(try readMedia(url)) { _ in engine.letOthersThrough(); return !quitting.now }
                    c.resume(returning: .success(paragraphs(r.text, r.cues)))
                } catch { c.resume(returning: .failure(error)) }
            }
        }
    }

    // Files, from the files window or Finder's Open With: each one's text goes into a .txt beside it, and all of it onto
    // the clipboard, never pasted. A dictation made meanwhile goes in between two of its pieces (engine.swift, aheadOfFiles). Files that arrive
    // during a job join its queue.
    final class FileJob: @unchecked Sendable {
        private let lock = NSLock(); private var stopped = false
        func stop() { lock.lock(); stopped = true; lock.unlock() }
        var goOn: Bool { lock.lock(); defer { lock.unlock() }; return !stopped }
    }
    var fileJob: FileJob?
    var fileQueue: [URL] = [], fileCount = 0, written: [URL] = [], texts: [String] = [], failures: [String] = []
    lazy var files: FilesWindow = {
        let w = FilesWindow()
        w.hasModel = { [weak self] in self?.current != nil }
        w.beside = { [weak self] in self?.window?.panel }
        w.start = { [weak self] in self?.transcribeFiles($0) }
        w.cancel = { [weak self] in self?.fileJob?.stop(); self?.fileQueue = [] }
        return w
    }()
    var launched = false, openedAtLaunch: [URL] = [], launchSender: (trusted: Bool, name: String) = (false, "")

    let chooseButton = NSButton(title: "", target: nil, action: nil)

    // Finder's Open With, also at launch: then it comes before applicationDidFinishLaunching, and the job waits for the
    // model to be loaded first, since both go through the engine's one queue in order.
    func application(_ a: NSApplication, open urls: [URL]) {
        let sender = openSender()
        guard launched else { openedAtLaunch += urls; launchSender = sender; return }
        openFiles(urls, from: sender)
    }

    // Who asked: Finder's Open With and a drop on the Dock icon are a person's own hand; anything else (another program
    // through LaunchServices, `open -a STT` included) is asked about first, since the file's text then lands on the
    // clipboard where that program can read it, and STT may be able to read a folder that program can't (security pass
    // 2026-11-10). A sandboxed program is refused by macOS itself before STT hears anything (measured on 26.6).
    func openSender() -> (trusted: Bool, name: String) {
        guard let e = NSAppleEventManager.shared().currentAppleEvent,
              let pid = e.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value, pid > 0 else { return (false, L("another program")) }
        let app = NSRunningApplication(processIdentifier: pid)
        // By its place too, which macOS keeps for itself: any program can call itself Finder.
        if let id = app?.bundleIdentifier, ["com.apple.finder", "com.apple.dock"].contains(id),
           app?.bundleURL?.path.hasPrefix("/System/Library/CoreServices/") == true { return (true, "") }
        var name = [CChar](repeating: 0, count: 256)
        // `open -a STT …` from a terminal has usually exited by now: then no name is left to give.
        return (false, app?.localizedName ?? (proc_name(pid, &name, 256) > 0 ? String(cString: name) : L("another program")))
    }

    func openFiles(_ urls: [URL], from sender: (trusted: Bool, name: String)) {
        if !sender.trusted, current != nil {
            let title = urls.count == 1 ? String(format: L("Transcribe “%@”?"), urls[0].lastPathComponent) : String(format: L("Transcribe %d files?"), urls.count)
            guard alert(title, String(format: L("Asked by %@."), sender.name), [L("Transcribe"), L("Cancel")])
                == .alertFirstButtonReturn else { return }
        }
        files.show()
        if current == nil { window?.show(); return }
        transcribeFiles(urls)
    }

    func transcribeFiles(_ urls: [URL]) {
        guard current != nil, !urls.isEmpty else { return }
        fileQueue += urls
        fileCount += urls.count
        files.show()
        if fileJob == nil { written = []; texts = []; failures = []; nextFile(FileJob()) }
    }

    private func nextFile(_ job: FileJob) {
        guard job.goOn, !fileQueue.isEmpty else { return filesDone() }
        fileJob = job
        let url = fileQueue.removeFirst(), n = fileCount - fileQueue.count, count = fileCount
        let name = url.lastPathComponent
        files.showWork(name, 0, n, count)
        let engine = self.engine, subtitles = isOn("subtitles")
        engine.queue.async {
            var result: Result<(text: String, cues: [Cue]), Error>
            // The folder is opened now, before the file is read, and the texts go into exactly this folder later, even if
            // its path is swapped for a link meanwhile (security pass 2026-11-10: a sender owning the folder could
            // otherwise have STT create files where only STT may write).
            let folder = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC), folderError = errno
            do {
                let pcm = try readMedia(url)
                result = .success(try engine.transcribeTimed(pcm) { done in
                    engine.letOthersThrough()
                    DispatchQueue.main.async { if job.goOn { self.files.showWork(name, done, n, count) } }
                    return job.goOn
                })
            } catch { result = .failure(error) }
            DispatchQueue.main.async {
                defer { if folder >= 0 { close(folder) } }
                switch result {
                case .success(let r) where r.text.isEmpty: self.failures.append("\(name): \(L("No speech found"))")
                case .success(let r):
                    let text = paragraphs(r.text, r.cues)
                    self.texts.append(text)
                    do {
                        guard folder >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: folderError) ?? .EACCES) }
                        self.written.append(try saveBeside(url, in: folder, text, subtitles: subtitles ? srt(r.cues) : nil))
                    } catch {
                        self.failures.append("\(name): \(error.localizedDescription) \(L("The text is on the clipboard."))")
                    }
                case .failure(Failure.stopped): break
                case .failure(Failure.noSound): self.failures.append("\(name): \(L("Can’t read sound from this file"))")
                case .failure(let error): self.failures.append("\(name): \(error.localizedDescription)")
                }
                self.nextFile(job)
            }
        }
    }

    private func filesDone() {
        let stopped = fileJob?.goOn == false
        // Files dropped after Cancel, while the stopped job was still ending, are a new job: they were thrown away with it.
        if stopped, !fileQueue.isEmpty {
            if written.count < texts.count {   // a text whose .txt could not be written is nowhere else
                pasteboard.clearContents()
                pasteboard.setString(texts.joined(separator: "\n\n"), forType: .string); self.copied.own()
            }
            fileJob = nil; fileCount = fileQueue.count; written = []; texts = []; failures = []
            return nextFile(FileJob())
        }
        fileJob = nil; fileQueue = []; fileCount = 0
        // The clipboard gets the text even when the .txt could not be written, so nothing is lost; with Copy Text off only
        // then.
        let copied = !texts.isEmpty && (isOn("copyText", true) || written.count < texts.count)
        if copied {
            pasteboard.clearContents()
            pasteboard.setString(texts.joined(separator: "\n\n"), forType: .string); self.copied.own()
        }
        if !written.isEmpty {
            files.showDone(written, copied: copied)
        } else {
            files.showIdle()
        }
        if !failures.isEmpty && !stopped { report(L("Transcription failed"), failures.joined(separator: "\n")) }
    }

    // `into`: the app in front when the recording ended. Another one is there now: the person went on to something else while
    // the text was being made, and ⌘V would land in it, so the text waits on the clipboard, whatever Copy Text says.
    // STT itself in front (ended with its window's button) names no place: the text goes into the app the person clicks next.
    static var front: pid_t? {
        let p = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return p == ProcessInfo.processInfo.processIdentifier ? nil : p
    }
    @discardableResult func deliver(_ text: String, into: pid_t? = nil) -> Bool {
        guard !text.isEmpty else { return false }
        // Ended by itself (finish): nobody asked for it here. The history has it, or the clipboard.
        if into == Self.nobody {
            if History.shared.keep == .never { copyOut(text, always: true) }
            return true
        }
        let elsewhere = into != nil && Self.front != into
        var copy = isOn("copyText", true) || elsewhere && isOn("paste", true)
        // STT's main window in front (a recording started with its button, or the key pressed over it): ⌘V would land in
        // the open recording's text. The text is in the history (and on the clipboard with Copy Text). Its other windows
        // take the paste like any app's (a word said into the Dictionary window, his case of 2026-11-11).
        let ownWindow = NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            && main?.window != nil && NSApp.keyWindow === main?.window
        let paste = pasteboard == .general && isOn("paste", true) && !ownWindow && !elsewhere
        // No history to find it in either, and not pasted: the one place left.
        if History.shared.keep == .never, !paste { copy = true }
        if copy || paste && !AXIsProcessTrusted() {
            // Without Accessibility the clipboard is the only way out, whatever Copy Text says.
            restore = nil
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            copied.own()
        }
        // It is not where the person looks for it, and nothing shows that: one quiet sound, ⌘V brings it. Not into the next recording.
        if elsewhere, isOn("paste", true), !recording { NSSound(named: "Tink")?.play() }
        guard paste else { return true }
        guard AXIsProcessTrusted() else {
            settingsAlert(L("The text is on the clipboard. Pasting it needs Accessibility."), "Privacy_Accessibility")
            return true
        }
        if !copy { borrowClipboard(text) }
        // 60 ms: an app reading the clipboard straight after the change can still see the old text.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { Self.pressPaste() }
        return true
    }

    // Paste Text without Copy Text: ⌘V needs the text on the clipboard, so it goes there for a moment and what was there
    // before comes back (every item, every type it had). Handy, Superwhisper, VoiceInk and Wispr Flow do this by default.
    // - 2 s before the old contents return (VoiceInk's default): a slow app (a remote desktop, a browser busy with a big
    //   page) reads the clipboard well after ⌘V, and taking the old contents back too early pastes them instead.
    // - Only when nothing changed the clipboard meanwhile: a copy made in those 2 s is the person's and stays.
    // - A dictation inside those 2 s borrows again and keeps the contents saved by the first, not the first's text.
    // - Standard macOS behaviour both ways (the author's decision, 2026-11-19, STT 0.10): the text is an ordinary copy,
    //   with no transient or local-only mark, so clipboard history apps and Universal Clipboard see it as any copy; and
    //   what comes back is exactly what was there, a password manager's concealed item included (its marks come back with
    //   it). The unreleased hardening of 2026-11-18 (transient, currentHostOnly, a concealed item not written back) was
    //   dropped before release for this.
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

    // Copy Text for a text that is not pasted from here: Ambo puts it into its own field, and the rest is as in any app.
    func copyOut(_ text: String, always: Bool = false) {
        guard !text.isEmpty, always || isOn("copyText", true) else { return }
        restore = nil
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        copied.own()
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
        // A film at its last minute and the files after it were thrown away without a word.
        // Not at a log-out or a restart, which would stand waiting for an answer: the file is still there to be read again.
        let quit = NSAppleEventManager.shared().currentAppleEvent, why = quit?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))
        if fileJob?.goOn == true, why == nil {
            let left = fileQueue.count + 1
            guard alert(L("Quit STT?"), left == 1 ? L("A file is still being transcribed.") : String(format: L("%d files are still being transcribed."), left),
                        [L("Quit"), L("Cancel")]) == .alertFirstButtonReturn else { return .terminateCancel }
        }
        dictionary?.wordsEdited()   // a word typed within the last second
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

    func settingsAlert(_ text: String, _ pane: String) { afterThisBlock { self.showSettingsAlert(text, pane) } }
    private func showSettingsAlert(_ text: String, _ pane: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = text
        a.addButton(withTitle: L("Open System Settings"))
        a.addButton(withTitle: "OK")
        if a.runModal() == .alertFirstButtonReturn, let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(u)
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

// name.mp4 gives name.txt, and name.srt with subtitles on; an existing file (or link) is never overwritten or followed, and
// the two keep one name between them (name (2).txt goes with name (2).srt). Written into the folder opened before the read.
func saveBeside(_ source: URL, in folder: Int32, _ text: String, subtitles: String? = nil) throws -> URL {
    let name = source.deletingPathExtension().lastPathComponent
    for n in 1...10_000 {
        let base = n == 1 ? name : "\(name) (\(n))"
        let files = [(base + ".txt", text)] + (subtitles.map { [(base + ".srt", $0)] } ?? [])
        var st = stat()
        if files.contains(where: { fstatat(folder, $0.0, &st, AT_SYMLINK_NOFOLLOW) == 0 }) { continue }
        var made: [String] = []
        do {
            for (file, body) in files { try create(folder, file, body); made.append(file) }
            return source.deletingLastPathComponent().appendingPathComponent(base + ".txt")
        } catch let e as POSIXError where e.code == .EEXIST {
            for f in made { unlinkat(folder, f, 0) }   // taken between the look and the write: the next name
        } catch {
            for f in made { unlinkat(folder, f, 0) }
            throw error
        }
    }
    throw POSIXError(.EEXIST)
}

// A new file only (O_EXCL), never through a link (O_NOFOLLOW), readable by all as a text file is (0644).
private func create(_ folder: Int32, _ name: String, _ body: String) throws {
    let fd = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    let bytes = Array(body.utf8)
    var done = 0
    while done < bytes.count {
        let w = bytes[done...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard w > 0 else {
            let e = errno
            unlinkat(folder, name, 0)   // a cut-off file would pass for the whole text; it is on the clipboard instead
            throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
        }
        done += w
    }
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
        startInBackgroundIfAtLogin()

        // For tests from a terminal only: a copy started as an app (`open -n … --args --pasteboard X`) would send every
        // dictation to a pasteboard of somebody else's choosing (security pass 2026-11-10).
        let pasteboard = args.count > 2 && args[1] == "--pasteboard" && !answersForItself() ? NSPasteboard(name: .init(args[2])) : .general

        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = App(pasteboard: pasteboard)
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            app.run()
        }
    }
}
