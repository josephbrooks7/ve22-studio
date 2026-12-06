import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation
import AppKit
import SwiftUI
import os

// Live mode: one button that sets everything for performing into a mixer or DI box, and puts it all back
// when pressed again (or after a quit or a crash during Live). The testable parts — output names, saved
// state, the volume lock, the gate, test tone and limiter — are in LiveSafety.swift.
//
// Also the background recorder: the dry mic and the processed vocal as two 32-bit float WAV files while
// you perform, without touching the live output.

// MARK: - Core Audio

/// The Mac's volume and mute for an output device: Audio Hardware Services' main volume (the menu bar
/// slider and the volume keys), else the device's own volume on the whole device or each channel.
final class CoreAudioVolume: LiveVolumeControl {
    private static let virtualMain = AudioObjectPropertyAddress(mSelector: 0x766D7663 /* 'vmvc' */,
                                                                mScope: kAudioObjectPropertyScopeOutput,
                                                                mElement: kAudioObjectPropertyElementMain)

    private func device(_ uid: String) -> AudioDeviceID? { AudioDevices.all().first { $0.uid == uid }?.id }

    static func channelVolumes(_ id: AudioDeviceID) -> [AudioObjectPropertyAddress] {
        [kAudioObjectPropertyElementMain, 1, 2].map {
            AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: $0)
        }.filter { addr in var a = addr; return AudioObjectHasProperty(id, &a) }
    }

    func volume(_ uid: String) -> Float? {
        guard let id = device(uid) else { return nil }
        var vm = Self.virtualMain
        if AudioHardwareServiceHasProperty(id, &vm) {
            var value = Float32(0)
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioHardwareServiceGetPropertyData(id, &vm, 0, nil, &size, &value) == noErr { return value }
        }
        guard var addr = Self.channelVolumes(id).first else { return nil }
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    func canSetVolume(_ uid: String) -> Bool {
        guard let id = device(uid) else { return false }
        var vm = Self.virtualMain
        var settable: DarwinBoolean = false
        if AudioHardwareServiceHasProperty(id, &vm), AudioHardwareServiceIsPropertySettable(id, &vm, &settable) == noErr, settable.boolValue { return true }
        return Self.channelVolumes(id).contains { addr in
            var a = addr
            var s: DarwinBoolean = false
            return AudioObjectIsPropertySettable(id, &a, &s) == noErr && s.boolValue
        }
    }

    func setVolume(_ uid: String, _ v: Float) -> Bool {
        guard let id = device(uid) else { return false }
        var value = Float32(max(0, min(1, v)))
        var vm = Self.virtualMain
        var settable: DarwinBoolean = false
        if AudioHardwareServiceHasProperty(id, &vm), AudioHardwareServiceIsPropertySettable(id, &vm, &settable) == noErr, settable.boolValue,
           AudioHardwareServiceSetPropertyData(id, &vm, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr {
            return true
        }
        var changed = false
        for var addr in Self.channelVolumes(id) {
            var s: DarwinBoolean = false
            guard AudioObjectIsPropertySettable(id, &addr, &s) == noErr, s.boolValue else { continue }
            if AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr { changed = true }
        }
        return changed
    }

    private static func muteAddress(_ id: AudioDeviceID) -> AudioObjectPropertyAddress? {
        for element in [kAudioObjectPropertyElementMain, 1] {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
            if AudioObjectHasProperty(id, &addr) { return addr }
        }
        return nil
    }

    func muted(_ uid: String) -> Bool? {
        guard let id = device(uid), var addr = Self.muteAddress(id) else { return nil }
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr ? value != 0 : nil
    }

    func setMuted(_ uid: String, _ on: Bool) -> Bool {
        guard let id = device(uid), var addr = Self.muteAddress(id) else { return false }
        var s: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(id, &addr, &s) == noErr, s.boolValue else { return false }
        var value = UInt32(on ? 1 : 0)
        return AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }
}

enum LiveDevices {
    /// The name the driver gives an output channel ("MON L", "HP 1 R"…), counted from 1.
    static func channelName(_ id: AudioDeviceID, _ channel: Int) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyElementName, mScope: kAudioObjectPropertyScopeOutput,
                                              mElement: AudioObjectPropertyElement(channel))
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr, let value = name?.takeRetainedValue() as String?,
              !value.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return value
    }

    private static func dataSourceAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }

    /// The Mac's headphone jack: Intel Macs have one "Built-in Output" whose data source is the speakers or
    /// the headphones; Apple silicon Macs show a separate headphones device while something is plugged in.
    static func isJack(_ d: AudioDevice) -> Bool {
        guard AudioDevices.isBuiltIn(d.id), d.outputChannels > 0 else { return false }
        var addr = dataSourceAddress()
        return AudioObjectHasProperty(d.id, &addr) || d.name.lowercased().contains("headphone")
    }

    /// A cable is in the jack ('hdpn'), for a device that reports it; true for anything else.
    static func jackPlugged(_ id: AudioDeviceID) -> Bool {
        var addr = dataSourceAddress()
        guard AudioObjectHasProperty(id, &addr) else { return true }
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return true }
        return value == 0x6864706E // 'hdpn'
    }

    /// Software devices (Pro Tools Audio Bridge, Loopback, BlackHole) and aggregates have no jack to plug a
    /// cable into, so Live doesn't offer them.
    static func isVirtual(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return false }
        return value == kAudioDeviceTransportTypeVirtual || value == kAudioDeviceTransportTypeAggregate || value == kAudioDeviceTransportTypeAutoAggregate
    }

    /// Everything Live can send to, in plain names. The pedal and the Mac's speakers are never offered.
    static func outputs(_ devices: [AudioDevice]) -> [LiveOutput] {
        var list: [LiveOutput] = []
        for d in devices where d.outputChannels > 0 && !d.isVE22 && DeviceWatch.isAlive(d.id) && !isVirtual(d.id) {
            if AudioDevices.isBuiltIn(d.id) {
                if isJack(d) { list.append(LiveOutput.describe(deviceName: d.name, deviceUID: d.uid, builtInJack: true, pair: 0, channelNames: [])) }
                continue
            }
            for pair in 0..<max(1, d.outputChannels / 2) {
                let names = [channelName(d.id, pair * 2 + 1), channelName(d.id, pair * 2 + 2)].compactMap { $0 }
                list.append(LiveOutput.describe(deviceName: d.name, deviceUID: d.uid, builtInJack: false, pair: pair, channelNames: names))
            }
        }
        return LiveOutput.distinct(list)
    }
}

/// Listens to the Live output's volume, mute and jack while Live is on.
final class LiveWatch {
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    func watch(_ id: AudioDeviceID, onVolume: @escaping () -> Void, onJack: @escaping () -> Void) {
        stop()
        var targets: [(AudioObjectPropertyAddress, () -> Void)] = CoreAudioVolume.channelVolumes(id).map { ($0, onVolume) }
        for (selector, action) in [(kAudioDevicePropertyMute, onVolume), (kAudioDevicePropertyDataSource, onJack)] {
            targets.append((AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain), action))
        }
        for (address, action) in targets {
            var a = address
            guard AudioObjectHasProperty(id, &a) else { continue }
            let block: AudioObjectPropertyListenerBlock = { _, _ in action() }
            if AudioObjectAddPropertyListenerBlock(id, &a, DispatchQueue.main, block) == noErr { listeners.append((id, a, block)) }
        }
    }

    func stop() {
        for (id, address, block) in listeners {
            var a = address
            AudioObjectRemovePropertyListenerBlock(id, &a, DispatchQueue.main, block)
        }
        listeners = []
    }

    deinit { stop() }
}

// MARK: - Background recorder

/// Records while you perform: the dry mic (right after input gain, before noise removal, plug-ins and the
/// pedal) and the processed vocal (after the chain, before the master fader and Live's level), each as a
/// 32-bit float stereo WAV — a float file keeps the app's headroom above 0 dBFS (it can't undo clipping that happened before the app — preamp or converter) and the live
/// level never changes it. The audio thread only copies into a lock-free buffer (one writer, one reader:
/// neither ever waits for the other); a background queue writes the files.
final class TakeRecorder {
    final class Stream {
        let capacity: Int
        let left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>
        /// [0] frames written by the audio thread, [1] frames taken by the file writer. Each side only
        /// changes its own counter; a memory barrier orders the samples before the counter.
        private let counters: UnsafeMutablePointer<Int>
        /// Frames skipped because the disk fell 20 s behind.
        private(set) var dropped = 0
        /// Sample rate of the running audio path (set when it starts).
        var rate: Double = 0
        // Writer side.
        var file: AVAudioFile?
        var fileRate: Double = 0
        var frames: Int64 = 0
        var peak: Float = 0
        var urls: [URL] = []

        init(seconds: Double = 20, maxRate: Double = 96000) {
            capacity = Int(seconds * maxRate)
            left = .allocate(capacity: capacity); left.initialize(repeating: 0, count: capacity)
            right = .allocate(capacity: capacity); right.initialize(repeating: 0, count: capacity)
            counters = .allocate(capacity: 2); counters.initialize(repeating: 0, count: 2)
        }

        deinit { left.deallocate(); right.deallocate(); counters.deallocate() }

        /// Audio thread: copy in, or count the block as dropped when the buffer is full. Never waits.
        func push(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) {
            let written = counters[0]
            OSMemoryBarrier()
            let read = counters[1]
            guard n <= capacity - (written - read) else { dropped += n; return }
            for i in 0..<n {
                let k = (written + i) % capacity
                left[k] = l[i]; right[k] = r[i]
            }
            OSMemoryBarrier()
            counters[0] = written + n
        }

        /// Writer: up to `max` frames into the buffer.
        func pull(into buffer: AVAudioPCMBuffer) -> Int {
            guard let ch = buffer.floatChannelData else { return 0 }
            let written = counters[0]
            OSMemoryBarrier()
            let read = counters[1]
            let n = min(written - read, Int(buffer.frameCapacity))
            for i in 0..<n {
                let k = (read + i) % capacity
                ch[0][i] = left[k]; ch[1][i] = right[k]
            }
            OSMemoryBarrier()
            counters[1] = read + n
            buffer.frameLength = AVAudioFrameCount(n)
            return n
        }

        /// Writer side, while not recording: forget anything left over.
        func clear() {
            OSMemoryBarrier()
            counters[1] = counters[0]
            dropped = 0
        }
    }

    let dryStream = Stream(), wetStream = Stream()
    private let flag = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private let queue = DispatchQueue(label: "VE22 recorder", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var base: URL?
    private(set) var started: Date?
    var isRecording: Bool { flag.pointee > 0.5 }
    /// Set on the writer queue when a file can't be written (disk full…).
    private(set) var failure: String?

    init() { flag.initialize(to: 0) }
    deinit { flag.deallocate() }

    // Audio thread.
    /// The same two points also feed Send to DAW (REC takes the processed side, MON the dry).
    private let daw = DAWSend.shared
    /// Made here, on the main thread, so the audio thread never builds it.
    private let aux = AuxRack.shared
    func dry(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) { daw.dry(l, r, n); if flag.pointee > 0.5 { dryStream.push(l, r, n) } }
    func wet(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) { daw.wet(l, r, n); if flag.pointee > 0.5 { wetStream.push(l, r, n) } }

    /// The running path's rates (the pedal path's processed side runs at the pedal's rate). A change while
    /// recording starts new files ("… (2).wav") at the next write.
    func configure(dry: Double, wet: Double) { dryStream.rate = dry; wetStream.rate = wet; daw.rates(dry: dry, wet: wet); AuxRack.shared.start(rate: wet) }

    /// Starts recording into `folder`: "<date> Dry.wav" and "<date> Processed.wav".
    func start(folder: URL) {
        guard !isRecording else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        base = folder.appendingPathComponent(stamp.string(from: Date()))
        failure = nil
        for s in [dryStream, wetStream] { s.clear(); s.file = nil; s.fileRate = 0; s.frames = 0; s.peak = 0; s.urls = [] }
        started = Date()
        flag.pointee = 1
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.2, repeating: 0.2)
        t.setEventHandler { [weak self] in self?.drain() }
        t.resume()
        timer = t
    }

    /// Stops, writes what's left and closes the files. Returns the files written.
    @discardableResult
    func stop() -> [URL] {
        guard isRecording else { return [] }
        flag.pointee = 0
        timer?.cancel(); timer = nil
        queue.sync { drain(); for s in [dryStream, wetStream] { s.file = nil } }
        started = nil
        return dryStream.urls + wetStream.urls
    }

    /// Loudest sample since the last look, dry and processed (writer side), and frames dropped.
    func takePeaks() -> (dry: Float, wet: Float, dropped: Int) {
        queue.sync {
            defer { dryStream.peak = 0; wetStream.peak = 0 }
            return (dryStream.peak, wetStream.peak, dryStream.dropped + wetStream.dropped)
        }
    }

    private func drain() {
        for (s, name) in [(dryStream, "Dry"), (wetStream, "Processed")] {
            guard s.rate > 0, let base = base else { continue }
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: s.rate, channels: 2, interleaved: false),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(s.rate)) else { continue }
            if s.file == nil || s.fileRate != s.rate {
                s.file = nil
                let part = s.urls.count + 1
                let url = URL(fileURLWithPath: base.path + " \(name)" + (part > 1 ? " (\(part))" : "") + ".wav")
                let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: s.rate, AVNumberOfChannelsKey: 2,
                                               AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
                                               AVLinearPCMIsNonInterleaved: false]
                do {
                    s.file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
                    s.fileRate = s.rate
                    s.urls.append(url)
                } catch {
                    failure = "Couldn't create \(url.lastPathComponent): \(error.localizedDescription)"
                    continue
                }
            }
            while s.pull(into: buffer) > 0 {
                if let ch = buffer.floatChannelData {
                    for i in 0..<Int(buffer.frameLength) { s.peak = max(s.peak, abs(ch[0][i]), abs(ch[1][i])) }
                }
                do { try s.file?.write(from: buffer); s.frames += Int64(buffer.frameLength) } catch {
                    failure = "Recording stopped writing: \(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - Live and recording in the app

/// What the Live panel shows.
struct LiveUI {
    var on = false
    var output: LiveOutput?
    var picking = false
    /// Red: the output is gone or the jack is empty (Live is muted until it's back).
    var warning: String?
    /// One-time or passing notes: the monitor-knob tip, "Volume locked while Live", the buffer step-up.
    var note: String?
    var toast: String?
    var meter: Float = 0
    var limiting = false
    var toneOn = false
    var lockedVolume: Float?
    var started = Date.distantPast
}

/// What the Record panel shows.
struct RecordingUI {
    var on = false
    var started: Date?
    var dryPeak: Float = 0
    var wetPeak: Float = 0
    var dropped = 0
    var message: String?
    /// The last take's files, for "Show in Finder".
    var lastFiles: [URL] = []
}

extension Studio {
    /// Test runs record into a temporary folder, never the user's Recordings.
    var recordingsFolder: URL {
        Self.silentTests ? FileManager.default.temporaryDirectory.appendingPathComponent("ve22-livetest-recordings")
                         : folder.appendingPathComponent("Recordings")
    }

    /// Outputs Live can use right now.
    var liveOutputs: [LiveOutput] { LiveDevices.outputs(audioDevices.isEmpty ? AudioDevices.all() : audioDevices) }

    /// Outputs chosen before, most recent first (one per device).
    private var rememberedLiveOutputs: [LiveOutput] {
        (UserDefaults.standard.data(forKey: "VE22LiveOutputs")).flatMap { try? JSONDecoder().decode([LiveOutput].self, from: $0) } ?? []
    }

    private func rememberLiveOutput(_ o: LiveOutput) {
        let list = [o] + rememberedLiveOutputs.filter { $0.deviceUID != o.deviceUID }
        if let data = try? JSONEncoder().encode(Array(list.prefix(12))) { UserDefaults.standard.set(data, forKey: "VE22LiveOutputs") }
    }

    /// The Live button.
    func pressLive() {
        if live.on { stopLive(); return }
        let available = liveOutputs
        let remembered = rememberedLiveOutputs
        // The most recent choice whose device is here; the pair is matched by device and pair number.
        if let o = remembered.first(where: { r in available.contains { $0.deviceUID == r.deviceUID && $0.pair == r.pair } }) {
            startLive(available.first { $0.deviceUID == o.deviceUID && $0.pair == o.pair } ?? o)
        } else if !remembered.isEmpty, let jack = available.first(where: { $0.kind == .jack }) {
            startLive(jack, note: "\(remembered[0].name) isn't connected, so Live uses the MacBook headphone jack.")
        } else if !remembered.isEmpty, remembered[0].kind == .jack {
            startLive(remembered[0])   // the jack's device appears when something is plugged in (Apple silicon)
        } else {
            live.picking = true
        }
    }

    /// From the picker: remembered for next time; switches over at once while Live is on.
    func chooseLiveOutput(_ o: LiveOutput) {
        live.picking = false
        rememberLiveOutput(o)
        if live.on {
            router.output.gateOpen = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [self] in applyLive(o) }
        } else {
            startLive(o)
        }
    }

    func startLive(_ o: LiveOutput, note: String? = nil) {
        guard !live.on else { return }
        let volume = CoreAudioVolume()
        let settable = volume.canSetVolume(o.deviceUID)
        // Everything Live changes is saved first, so Live off, a quit or a crash can put it back.
        LiveStore.save(LiveSaved(wasRunning: audioRunning, monitorUID: monitorUID, monitorPair: monitorPair, bufferFrames: bufferChoice,
                                 masterDB: masterDB, trimDB: outputTrimDB, masterMuted: masterMuted, monoCheck: monoCheck,
                                 limiterOn: limiterOn, limiterCeilingDB: limiterCeilingDB, outputUID: o.deviceUID,
                                 outputVolume: settable ? volume.volume(o.deviceUID) : nil,
                                 outputMuted: settable ? volume.muted(o.deviceUID) : nil), .standard)
        live = LiveUI()
        live.on = true
        live.output = o
        live.note = note
        record("Live on: \(o.name)")
        // Muted first (50 ms fade), then everything changes, then a 200 ms ramp from silence.
        router.output.gateRiseSeconds = 0.2
        router.output.startsSilent = true
        router.output.gateOpen = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [self] in applyLive(o) }
    }

    /// Routes to the output and sets Live's levels; the gate opens (ramping up) once the audio runs.
    private func applyLive(_ o: LiveOutput) {
        guard live.on else { return }
        refreshDevices()
        live.output = o
        router.output.toneOn = false
        setMasterMuted(false)
        setMasterDB(0)
        setOutputTrimDB(0)
        setMonoCheck(true)
        setLimiter(on: true, ceilingDB: -1)
        bufferChoice = 128
        monitorUID = o.deviceUID
        monitorPair = o.pair
        lockLiveVolume(o)
        guard let device = audioDevice(o.deviceUID), DeviceWatch.isAlive(device.id) else {
            live.warning = o.kind == .jack ? "Plug your cable into the headphone jack." : "\(o.deviceName) isn't connected. Live is muted until it's back."
            if audioRunning { stopAudio() }
            return
        }
        liveWatch.watch(device.id, onVolume: { [weak self] in self?.liveVolumeChanged() }, onJack: { [weak self] in self?.liveJackChanged() })
        if audioRunning { stopAudio() }
        startAudio()
        live.started = Date()
        liveJackChanged()
    }

    private func lockLiveVolume(_ o: LiveOutput) {
        live.lockedVolume = LiveVolume.lock(o, CoreAudioVolume())
        if live.lockedVolume == nil {
            let key = "VE22LiveKnobTip:" + o.deviceUID
            if !UserDefaults.standard.bool(forKey: key) {
                UserDefaults.standard.set(true, forKey: key)
                live.note = "Your interface's monitor knob controls the level to the mixer. Set it where you set it during sound check and leave it there."
            }
        }
    }

    /// The volume keys or Control Center changed the Live output's volume or mute: put it back.
    private func liveVolumeChanged() {
        guard live.on, let o = live.output, let locked = live.lockedVolume else { return }
        let c = CoreAudioVolume()
        var moved = false
        // The Mac stores the volume in steps (0.80 reads back as 0.806): only a real move counts.
        if let v = c.volume(o.deviceUID), abs(v - locked) > 0.02 { c.setVolume(o.deviceUID, locked); moved = true }
        if c.muted(o.deviceUID) == true { c.setMuted(o.deviceUID, false); moved = true }
        if moved { showLiveToast("Volume locked while Live") }
    }

    /// The jack lost or got its cable (Intel Macs report it as the output's data source).
    private func liveJackChanged() {
        guard live.on, let o = live.output, o.kind == .jack, let d = audioDevice(o.deviceUID) else {
            if live.on, live.warning == nil { router.output.gateOpen = true }
            return
        }
        let plugged = LiveDevices.jackPlugged(d.id)
        if plugged {
            if live.warning != nil { record("Live: cable back in the headphone jack") }
            live.warning = nil
            router.output.gateOpen = true
        } else {
            router.output.gateOpen = false
            live.warning = "Plug your cable into the headphone jack. Live is muted until it's in."
            record("Live: headphone jack empty, muted")
        }
    }

    /// Devices came or went (from `audioHardwareChanged`, which stops and restarts the audio itself).
    func liveDevicesChanged() {
        guard live.on, let o = live.output else { return }
        let here = liveOutputs.contains { $0.deviceUID == o.deviceUID }
        if !here {
            router.output.gateOpen = false
            if live.warning == nil { record("Live: \(o.deviceName) disconnected, muted") }
            live.warning = o.kind == .jack ? "Plug your cable into the headphone jack. Live is muted until it's in."
                : "\(o.deviceName) disconnected. Live is muted until it's back."
        } else if live.warning != nil && !(o.kind == .jack && audioDevice(o.deviceUID).map { !LiveDevices.jackPlugged($0.id) } ?? false) {
            record("Live: \(o.deviceName) is back")
            live.warning = nil
            applyLive(o)   // starts from silence and ramps up
        }
    }

    func stopLive() {
        guard live.on else { return }
        router.output.toneOn = false
        router.output.gateOpen = false   // 50 ms fade
        liveWatch.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [self] in
            let saved = LiveStore.load(.standard)
            if let s = saved { restoreLive(s) }
            LiveStore.clear(.standard)
            live = LiveUI()
            record("Live off: settings, output and volume put back")
            router.output.startsSilent = true
            router.output.gateOpen = true
            if saved?.wasRunning == true {
                if audioRunning { stopAudio() }
                startAudio()
            } else if audioRunning {
                stopAudio()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in router.output.startsSilent = false }
        }
    }

    /// Puts back what Live saved (Live off, quit during Live, launch after a crash during Live).
    private func restoreLive(_ s: LiveSaved) {
        monitorUID = s.monitorUID
        monitorPair = s.monitorPair
        bufferChoice = s.bufferFrames
        setMasterDB(s.masterDB)
        setOutputTrimDB(s.trimDB)
        setMasterMuted(s.masterMuted)
        setMonoCheck(s.monoCheck)
        setLimiter(on: s.limiterOn, ceilingDB: s.limiterCeilingDB)
        LiveVolume.restore(s, CoreAudioVolume())
        UserDefaults.standard.set(s.monitorUID, forKey: "VE22AudioMonitor")
    }

    /// At launch: Live was on when the app quit unexpectedly — put everything back.
    func recoverLiveAfterCrash() {
        guard let s = LiveStore.load(.standard) else { return }
        restoreLive(s)
        LiveStore.clear(.standard)
        record("Live was on when VE22 Studio last quit unexpectedly: output, levels and volume put back")
        notice("Live was on when VE22 Studio last quit unexpectedly. Your output, levels and Mac volume are back as they were before Live.")
    }

    /// The app is quitting: recording files closed, Live's changes put back.
    func liveAppWillQuit() {
        stopRecording()
        guard live.on else { return }
        liveWatch.stop()
        if let s = LiveStore.load(.standard) { restoreLive(s) }
        LiveStore.clear(.standard)
    }

    func toggleTestTone() {
        guard live.on else { return }
        router.output.toneOn.toggle()
        live.toneOn = router.output.toneOn
    }

    private func showLiveToast(_ text: String) {
        live.toast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in if live.toast == text { live.toast = nil } }
    }

    /// Ten times a second while the audio runs: meter, tone state, dropouts.
    func liveTick() {
        if recording.on {
            let p = router.recorder.takePeaks()
            recording.dryPeak = max(p.dry, recording.dryPeak * 0.7)
            recording.wetPeak = max(p.wet, recording.wetPeak * 0.7)
            recording.dropped = p.dropped
            if let f = router.recorder.failure { recording.message = f }
        }
        guard live.on else { return }
        live.meter = max(router.output.takeMeter(), live.meter * 0.7)
        live.limiting = outputStats.reductionDB > 0.1
        live.toneOn = router.output.toneOn
        // Dropouts at 128: up to 256 (once), from silence.
        if audioRunning, bufferChoice < 256, Date().timeIntervalSince(live.started) > 2, audioHealth.underruns > 3 {
            bufferChoice = 256
            live.note = "Dropouts at 128 samples: the buffer is now 256 (a little more delay, no more gaps)."
            record("Live: dropouts, buffer raised to 256")
            router.output.gateOpen = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [self] in
                stopAudio(); startAudio(); live.started = Date()
                router.output.gateOpen = live.warning == nil
            }
        }
    }

    // MARK: Recording

    func toggleRecording() { recording.on ? stopRecording() : startRecording() }

    /// Opens the Recordings folder in Finder, with the last take's files selected.
    func showRecordings() {
        try? FileManager.default.createDirectory(at: recordingsFolder, withIntermediateDirectories: true)
        let files = recording.lastFiles.filter { FileManager.default.fileExists(atPath: $0.path) }
        if files.isEmpty { NSWorkspace.shared.open(recordingsFolder) } else { NSWorkspace.shared.activateFileViewerSelecting(files) }
    }

    func startRecording() {
        guard !recording.on else { return }
        let free = (try? recordingsFolder.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? Int64.max
        if free < 2_000_000_000 {
            recording.message = "Less than 2 GB free: an hour of recording takes about 2.8 GB."
        } else {
            recording.message = nil
        }
        if !audioRunning { startAudio() }
        router.recorder.start(folder: recordingsFolder)
        recording.on = true
        recording.started = Date()
        record("Recording started: dry and processed")
    }

    func stopRecording() {
        guard recording.on else { return }
        let files = router.recorder.stop()
        recording.on = false
        recording.started = nil
        recording.lastFiles = files
        let lost = recording.dropped
        recording.message = files.isEmpty ? "Nothing was recorded (the audio wasn't running)."
            : "Saved " + files.map(\.lastPathComponent).joined(separator: " and ") + " in Documents ▸ VE22 Studio ▸ Recordings"
              + (lost > 0 ? " (\(lost) samples skipped when the disk fell behind)." : ".")
        record("Recording stopped: " + files.map(\.lastPathComponent).joined(separator: ", "))
    }
}

// MARK: - Panels

/// The Live button and what it shows while on. Under the output, right of the pedal.
struct LivePanel: View {
    @ObservedObject var m: Studio

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            liveButton
            Button(action: { m.live.picking = true }) {
                Text("Output: \(m.live.output?.name ?? "chosen when you press Live") ▾")
                    .font(.system(size: 11, weight: .semibold)).foregroundColor(Face.dim).lineLimit(1)
            }
            .buttonStyle(.plain)
            .help("Where Live sends the sound: the MacBook headphone jack or an interface's outputs.")
            if m.live.on { LiveDetails(m: m) }
            if let w = m.live.warning {
                Text(w).font(.system(size: 11, weight: .bold)).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
            }
            if let n = m.live.note {
                Text(n).font(.system(size: 10)).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Face.plate))
        .sheet(isPresented: $m.live.picking) { LiveOutputPicker(m: m) }
    }

    private var liveButton: some View {
        Button(action: { m.pressLive() }) {
            HStack(spacing: 8) {
                Circle().fill(m.live.on ? Color.white : Color.red).frame(width: 10, height: 10)
                Text(m.live.on ? "LIVE" : "Live").font(.system(size: 16, weight: .black))
                if m.live.on, let o = m.live.output {
                    Text(o.name).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 38)
            .background(RoundedRectangle(cornerRadius: 8).fill(m.live.on ? Color.red : Color.white.opacity(0.1)))
            .shadow(color: m.live.on ? Color.red.opacity(0.8) : .clear, radius: 10)
        }
        .buttonStyle(.plain)
        .help(m.live.on ? "Live is on. Click to turn it off and put everything back as it was."
                        : "One press sets everything for playing into a mixer or DI: the output, a calibrated level, mono, the limiter. Press again to put it all back.")
    }
}

/// Live's meter, test tone, trim and cable tip.
struct LiveDetails: View {
    @ObservedObject var m: Studio

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LiveMeterBar(level: m.live.meter, limiting: m.live.limiting)
            HStack(spacing: 8) {
                Button(action: { m.toggleTestTone() }) {
                    Text(m.live.toneOn ? "Stop tone" : "Test tone").font(.system(size: 10, weight: .heavy))
                        .foregroundColor(m.live.toneOn ? .black : Face.ink)
                        .padding(.horizontal, 8).frame(height: 22)
                        .background(RoundedRectangle(cornerRadius: 5).fill(m.live.toneOn ? Color.yellow : Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .help("1 kHz at −18 dBFS, so the sound engineer can set their gain. Stops by itself after 30 s.")
                Spacer(minLength: 0)
                Stepper("Trim " + FaderLaw.trimLabel(m.outputTrimDB) + " dB",
                        value: Binding(get: { m.outputTrimDB }, set: { m.setOutputTrimDB($0) }), in: -6...6, step: 0.5)
                    .font(.system(size: 10, weight: .semibold)).foregroundColor(Face.ink).fixedSize()
                    .help("A small trim for Live (±6 dB). It's back at 0 each time Live turns on.")
            }
            if let o = m.live.output { Text(o.tip).font(.system(size: 10)).foregroundColor(Face.dim).fixedSize(horizontal: false, vertical: true) }
            if let t = m.live.toast { Text(t).font(.system(size: 10, weight: .bold)).foregroundColor(.yellow) }
        }
    }
}

/// The output after the limiter: green, yellow when hot (peaks above −6 dBFS), red while limiting.
struct LiveMeterBar: View {
    let level: Float
    let limiting: Bool

    private var db: Double { level > 0.000_001 ? 20 * log10(Double(level)) : -120 }
    private var color: Color { limiting ? .red : db > -6 ? .yellow : .green }

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(Color.black.opacity(0.6))
                RoundedRectangle(cornerRadius: 3).fill(color)
                    .frame(width: g.size.width * CGFloat(max(0, min(1, (db + 60) / 60))))
                Rectangle().fill(Color.white.opacity(0.7)).frame(width: 1.5)
                    .offset(x: g.size.width * CGFloat(42.0 / 60))
            }
        }
        .frame(height: 10)
        .help("Output to the mixer, after the limiter. Green: good. Yellow: hot. Red: limiting. The white line is −18 dBFS, the level of the test tone.")
    }
}

/// The one question Live asks: where the cable to the mixer is plugged in.
struct LiveOutputPicker: View {
    @ObservedObject var m: Studio

    var body: some View {
        let outputs = m.liveOutputs
        return VStack(alignment: .leading, spacing: 12) {
            Text("Where is the cable to the mixer plugged in?").font(.headline)
            Text("Live remembers this for next time. You can change it under the Live button.").font(.caption).foregroundColor(.secondary)
            ForEach(outputs) { o in
                Button(action: { m.chooseLiveOutput(o) }) {
                    HStack {
                        Image(systemName: o.kind == .jack || o.kind == .headphones ? "headphones" : "hifispeaker.2")
                        Text(o.name)
                        Spacer()
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if outputs.isEmpty { Text("No outputs found. Plug in your cable or interface.").foregroundColor(.secondary) }
            HStack { Spacer(); Button("Cancel") { m.live.picking = false }.keyboardShortcut(.cancelAction) }
        }
        .padding(20)
        .frame(width: 400)
    }
}

/// Record: the dry mic and the processed vocal, in the background while you perform.
struct RecordPanel: View {
    @ObservedObject var m: Studio

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button(action: { m.toggleRecording() }) {
                    HStack(spacing: 6) {
                        Circle().fill(Color.red).frame(width: 10, height: 10).opacity(m.recording.on ? 1 : 0.8)
                        Text(m.recording.on ? "Stop" : "Record").font(.system(size: 13, weight: .heavy))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 12).frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: 7).fill(m.recording.on ? Color.red.opacity(0.85) : Color.white.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .help("Records in the background while you perform: your dry mic and the processed vocal, as two files. The live sound isn't affected.")
                if let start = m.recording.started {
                    Text(Self.clock(Date().timeIntervalSince(start))).font(.system(size: 13, weight: .bold).monospacedDigit()).foregroundColor(.red)
                }
                Spacer(minLength: 0)
                Button(action: { m.showRecordings() }) {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                        Text("Show in Finder").font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundColor(m.recording.lastFiles.isEmpty ? Face.dim : Face.ink)
                }
                .buttonStyle(.plain).help("Opens Documents ▸ VE22 Studio ▸ Recordings, with the last take's WAV files selected")
            }
            if m.recording.on {
                RecordLevel(label: "Dry", level: m.recording.dryPeak)
                RecordLevel(label: "Processed", level: m.recording.wetPeak)
            }
            Text(m.recording.message ?? "Dry mic + processed vocal · 32-bit float WAVs in Documents ▸ VE22 Studio ▸ Recordings (no clipping inside the app; preamp clipping stays)")
                .font(.system(size: 10)).foregroundColor(Face.dim).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Face.plate))
    }

    static func clock(_ t: TimeInterval) -> String {
        let s = Int(t)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }
}

/// One recording's level: what's being written to the file.
struct RecordLevel: View {
    let label: String
    let level: Float

    var body: some View {
        HStack(spacing: 6) {
            Text(label).font(.system(size: 10, weight: .semibold)).foregroundColor(Face.dim).frame(width: 62, alignment: .leading)
            LiveMeterBar(level: level, limiting: level >= 1)
        }
    }
}

// MARK: - Offline checks (`VE22Studio --recordtest`)

extension TakeRecorder {
    /// Writes 3 s of a known tone through the recorder from a simulated audio thread (128-sample blocks),
    /// then reads both files back: length, level, both sides, nothing dropped. No audio device is used.
    static func selfTest(_ report: (String, Bool, String) -> Void) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ve22-recordtest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let rec = TakeRecorder()
        let rate = 48000.0, n = 128, blocks = Int(3 * rate) / n
        rec.configure(dry: rate, wet: rate)
        rec.start(folder: folder)
        let l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
        let pl = UnsafeMutablePointer<Float>.allocate(capacity: n), pr = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { l.deallocate(); r.deallocate(); pl.deallocate(); pr.deallocate() }
        var k = 0
        for _ in 0..<blocks {
            for i in 0..<n {
                let v = 0.25 * Float(sin(2 * Double.pi * 440 * Double(k + i) / rate))
                l[i] = v; r[i] = v                 // dry: −12 dBFS
                pl[i] = 4 * v; pr[i] = 2 * v       // processed: hotter than full scale on the left (+0 dBFS peak 1.0 → float keeps it)
            }
            k += n
            rec.dry(l, r, n)
            rec.wet(pl, pr, n)
            usleep(useconds_t(Double(n) / rate * 1_000_000 / 8))   // 8× real time
        }
        let files = rec.stop()
        report("two files written", files.count == 2, files.map(\.lastPathComponent).joined(separator: ", "))
        for url in files {
            guard let f = try? AVAudioFile(forReading: url),
                  let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
                  (try? f.read(into: b)) != nil, let ch = b.floatChannelData else {
                report(url.lastPathComponent, false, "couldn't read it back"); continue
            }
            var peakL: Float = 0, peakR: Float = 0
            for i in 0..<Int(b.frameLength) { peakL = max(peakL, abs(ch[0][i])); peakR = max(peakR, abs(ch[1][i])) }
            let dry = url.lastPathComponent.contains("Dry")
            let wantL: Float = dry ? 0.25 : 1.0, wantR: Float = dry ? 0.25 : 0.5
            let ok = f.length == Int64(blocks * n) && abs(peakL - wantL) < 0.002 && abs(peakR - wantR) < 0.002
                && f.fileFormat.settings[AVLinearPCMIsFloatKey] as? Bool == true && f.fileFormat.sampleRate == rate
            report(url.lastPathComponent, ok, String(format: "%lld of %d frames, %.0f Hz float, peaks L %.3f R %.3f (expected %.2f / %.2f)",
                                                     f.length, blocks * n, f.fileFormat.sampleRate, peakL, peakR, wantL, wantR))
        }
        report("nothing dropped", rec.dryStream.dropped == 0 && rec.wetStream.dropped == 0,
               "\(rec.dryStream.dropped + rec.wetStream.dropped) frames dropped")
    }
}

// MARK: - Live test on the real audio path (`--livetest`, silent: the output sends zeros)

extension Studio {
    func runLiveTest() {
        LoopTest.startSilent = true   // every block sent to the device is zeros from the first one
        func say(_ check: String, _ ok: Bool, _ detail: String) {
            let line: [String: Any] = ["check": check, "pass": ok, "detail": detail]
            if let d = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]), let t = String(data: d, encoding: .utf8) { print(t) }
            fflush(stdout)
        }
        func after(_ s: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: f) }
        try? FileManager.default.removeItem(at: recordingsFolder)
        if audioDevices.isEmpty { refreshDevices() }
        guard let jack = liveOutputs.first(where: { $0.kind == .jack }) else {
            say("headphone jack", false, "no MacBook headphone jack among the outputs"); fflush(stdout); _exit(1)
        }
        let vol = CoreAudioVolume()
        let before = (monitor: monitorUID, pair: monitorPair, buffer: bufferChoice, master: masterDB, trim: outputTrimDB, muted: masterMuted,
                      mono: monoCheck, limiter: limiterOn, ceiling: limiterCeilingDB,
                      volume: vol.volume(jack.deviceUID), mute: vol.muted(jack.deviceUID))
        say("start", true, String(format: "jack %@, volume before %@, settable %@, cable %@", jack.deviceName,
                                  before.volume.map { String(format: "%.2f", $0) } ?? "none", vol.canSetVolume(jack.deviceUID) ? "yes" : "no",
                                  audioDevice(jack.deviceUID).map { LiveDevices.jackPlugged($0.id) ? "plugged in" : "not plugged in" } ?? "?"))
        if !audioRunning { startAudio() }
        after(2) { [self] in
            startRecording()
            startLive(jack)
            after(2.5) { [self] in
                let lock = live.lockedVolume
                say("Live on", live.on && live.output == jack && audioRunning, "on \(live.on), output \(live.output?.name ?? "-"), audio \(audioRunning) (\(router.path))")
                say("Live settings", masterDB == 0 && outputTrimDB == 0 && monoCheck && limiterOn && abs(limiterCeilingDB + 1) < 0.01 && bufferChoice <= 256
                        && monitorUID == jack.deviceUID && monitorPair == jack.pair,
                    "master \(masterDB), trim \(outputTrimDB), mono \(monoCheck), limiter \(limiterOn) \(limiterCeilingDB) dB, buffer \(bufferChoice), pair \(monitorPair)")
                let now = vol.volume(jack.deviceUID)
                if vol.canSetVolume(jack.deviceUID) {
                    say("volume locked", lock == 0.8 && now.map { abs($0 - 0.8) < 0.02 } == true, "locked \(lock.map { "\($0)" } ?? "nil"), now \(now.map { "\($0)" } ?? "nil")")
                } else {
                    say("volume not settable", lock == nil && live.note != nil, "no lock, tip: \(live.note ?? "none")")
                }
                say("gate", live.warning != nil || router.output.gateOpen, live.warning.map { "muted: \($0)" } ?? "open (ramped up from silence)")
                setOutputTrimDB(10)
                let trimmed = outputTrimDB
                setOutputTrimDB(0)
                say("trim limited to ±6 while Live", trimmed == 6, "asked +10, got \(trimmed)")
                toggleTestTone()
                let toneOn = router.output.toneOn
                toggleTestTone()
                say("test tone", toneOn && !router.output.toneOn, "on \(toneOn), then off")
                // The volume keys: move it, the listener must put it back.
                if vol.canSetVolume(jack.deviceUID) { vol.setVolume(jack.deviceUID, 0.3) }
                after(1) { [self] in
                    if vol.canSetVolume(jack.deviceUID) {
                        let v = vol.volume(jack.deviceUID) ?? -1
                        say("volume keys put back", abs(v - 0.8) < 0.02 && live.toast == "Volume locked while Live", String(format: "set 0.30 → %.2f, toast: %@", v, live.toast ?? "none"))
                    }
                    stopRecording()
                    let files = recording.lastFiles
                    var details: [String] = []
                    var ok = files.count == 2
                    for url in files {
                        if let f = try? AVAudioFile(forReading: url), let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
                           (try? f.read(into: b)) != nil, let ch = b.floatChannelData {
                            var peak: Float = 0
                            for i in 0..<Int(b.frameLength) { peak = max(peak, abs(ch[0][i]), abs(ch[1][i])) }
                            let secs = Double(f.length) / f.fileFormat.sampleRate
                            ok = ok && secs > 3 && peak > 0 && peak.isFinite
                            details.append(String(format: "%@ %.1f s, peak %.1f dBFS", url.lastPathComponent, secs, 20 * log10(Double(max(peak, 1e-9)))))
                        } else { ok = false; details.append("\(url.lastPathComponent) unreadable") }
                    }
                    say("recording", ok, details.joined(separator: "; ") + ", \(recording.dropped) dropped")
                    stopLive()
                    after(1.5) { [self] in
                        let v = vol.volume(jack.deviceUID), m = vol.muted(jack.deviceUID)
                        say("Live off", !live.on && LiveStore.load(.standard) == nil, "on \(live.on), saved state cleared \(LiveStore.load(.standard) == nil)")
                        say("settings back", monitorUID == before.monitor && monitorPair == before.pair && bufferChoice == before.buffer && masterDB == before.master
                                && outputTrimDB == before.trim && masterMuted == before.muted && monoCheck == before.mono && limiterOn == before.limiter
                                && limiterCeilingDB == before.ceiling,
                            "monitor \(monitorUID == before.monitor), pair \(monitorPair), buffer \(bufferChoice), master \(masterDB), trim \(outputTrimDB), mono \(monoCheck), limiter \(limiterOn)")
                        say("volume back", v.map { a in before.volume.map { abs(a - $0) < 0.01 } ?? true } ?? (before.volume == nil) && m == before.mute,
                            "volume \(v.map { String(format: "%.2f", $0) } ?? "nil") (was \(before.volume.map { String(format: "%.2f", $0) } ?? "nil")), mute \(m.map { "\($0)" } ?? "nil") (was \(before.mute.map { "\($0)" } ?? "nil"))")
                        let sent = router.loopTest.map { Double(20 * log10(max($0.sentPeak, 1e-12))) } ?? -240
                        say("silent", sent < -200 && LoopTest.startSilent, String(format: "sent to the device %.0f dBFS (raw peak %g, silence switch %@, loop %@)", sent,
                            Double(router.loopTest?.sentPeak ?? -1), LoopTest.startSilent ? "on" : "off", router.loopTest == nil ? "none" : "running"))
                        try? FileManager.default.removeItem(at: recordingsFolder)
                        stopAudio()
                        after(0.5) { _exit(0) }
                    }
                }
            }
        }
    }
}
