import Foundation
import CoreAudio
import AudioToolbox
import os

// Audio routing for VE-22 Studio.
//
// The VE-22 is a USB audio interface. With USB MODE = VENDOR and USB INPUT
// above 0, audio the Mac sends to it goes through its effects, and the
// processed sound comes back over USB. That lets you:
//   • play any Mac input (built-in mic, another interface) through a preset
//     and hear it on any Mac output (speakers, headphones, an interface)
//   • send test signals and measure filters, delay and reverb.
//
// Each device direction uses its own HAL output unit. Audio crosses between
// devices through a ring buffer that also converts the sample rate.

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let inputChannels: Int
    let outputChannels: Int
    let sampleRate: Double
    var isVE22: Bool { name.uppercased().replacingOccurrences(of: "-", with: "").contains("VE22") }
}

struct AudioError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw AudioError("\(what) failed (error \(status)).") }
}

enum AudioDevices {
    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func all() -> [AudioDevice] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.map { id in
            AudioDevice(id: id, uid: string(id, kAudioDevicePropertyDeviceUID), name: string(id, kAudioObjectPropertyName),
                        inputChannels: channels(id, kAudioObjectPropertyScopeInput),
                        outputChannels: channels(id, kAudioObjectPropertyScopeOutput), sampleRate: rate(id))
        }
    }

    static func defaultDevice(input: Bool) -> AudioDeviceID {
        var addr = address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return id
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0) }
        guard status == noErr, let text = value?.takeRetainedValue() else { return "" }
        return text as String
    }

    private static func channels(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func rate(_ id: AudioObjectID) -> Double {
        var addr = address(kAudioDevicePropertyNominalSampleRate)
        var value = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
        return value
    }
}

private func floatFormat(rate: Double, channels: Int) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
}

private let maxFrames = 8192

/// One HAL output unit bound to one device, used for input or output.
private final class HALUnit {
    let unit: AudioUnit

    init(device: AudioDeviceID, input: Bool) throws {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw AudioError("The macOS audio unit is unavailable.") }
        var instance: AudioUnit?
        try check(AudioComponentInstanceNew(component, &instance), "Opening the audio device")
        guard let unit = instance else { throw AudioError("The audio device could not be opened.") }
        self.unit = unit
        var enableInput: UInt32 = input ? 1 : 0
        var enableOutput: UInt32 = input ? 0 : 1
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enableInput, 4), "Enabling input")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enableOutput, 4), "Enabling output")
        var id = device
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &id, UInt32(MemoryLayout<AudioDeviceID>.size)), "Selecting the audio device")
        var frames = UInt32(maxFrames)
        AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &frames, 4)
    }

    func format(scope: AudioUnitScope, element: AudioUnitElement) throws -> AudioStreamBasicDescription {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, scope, element, &format, &size), "Reading the audio format")
        return format
    }

    func setFormat(_ format: AudioStreamBasicDescription, scope: AudioUnitScope, element: AudioUnitElement) throws {
        var f = format
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, scope, element, &f,
                                       UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "Setting the audio format")
    }

    deinit {
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }
}

/// Records from an input device. `onAudio` runs on the audio thread with
/// one buffer per channel.
final class AudioCapture {
    private let hal: HALUnit
    let sampleRate: Double
    let channelCount: Int
    private let buffers: UnsafeMutableAudioBufferListPointer
    var onAudio: ((UnsafeMutableAudioBufferListPointer, Int, UInt64) -> Void)?

    init(device: AudioDevice) throws {
        hal = try HALUnit(device: device.id, input: true)
        let hardware = try hal.format(scope: kAudioUnitScope_Input, element: 1)
        sampleRate = hardware.mSampleRate > 0 ? hardware.mSampleRate : device.sampleRate
        channelCount = max(1, Int(hardware.mChannelsPerFrame))
        buffers = AudioBufferList.allocate(maximumBuffers: channelCount)
        for i in 0..<channelCount {
            buffers[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(maxFrames * 4),
                                     mData: UnsafeMutableRawPointer.allocate(byteCount: maxFrames * 4, alignment: 16))
        }
        try hal.setFormat(floatFormat(rate: sampleRate, channels: channelCount), scope: kAudioUnitScope_Output, element: 1)
        var callback = AURenderCallbackStruct(inputProc: { refCon, flags, time, bus, frames, _ in
            Unmanaged<AudioCapture>.fromOpaque(refCon).takeUnretainedValue().render(flags, time, bus, frames)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(hal.unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Setting up recording")
        try check(AudioUnitInitialize(hal.unit), "Preparing \(device.name) for recording")
    }

    func start() throws { try check(AudioOutputUnitStart(hal.unit), "Starting recording") }
    func stop() { AudioOutputUnitStop(hal.unit) }

    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>,
                        _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        let n = Int(frames)
        guard n <= maxFrames else { return noErr }
        for i in 0..<channelCount { buffers[i].mDataByteSize = UInt32(n * 4) }
        let status = AudioUnitRender(hal.unit, flags, time, bus, frames, buffers.unsafeMutablePointer)
        if status == noErr { onAudio?(buffers, n, time.pointee.mHostTime) }
        return status
    }

    deinit {
        stop()
        for buffer in buffers { buffer.mData?.deallocate() }
        free(buffers.unsafeMutablePointer)
    }
}

/// Plays to an output device. `source` fills left and right on the audio
/// thread. `pair` picks the output channels (0 = 1–2, 1 = 3–4 …).
final class AudioPlayback {
    private let hal: HALUnit
    let sampleRate: Double
    let channelCount: Int
    var pair = 0
    var source: ((UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, UInt64) -> Void)?
    private let left = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    private let right = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)

    init(device: AudioDevice) throws {
        hal = try HALUnit(device: device.id, input: false)
        let hardware = try hal.format(scope: kAudioUnitScope_Output, element: 0)
        sampleRate = hardware.mSampleRate > 0 ? hardware.mSampleRate : device.sampleRate
        channelCount = max(1, Int(hardware.mChannelsPerFrame))
        try hal.setFormat(floatFormat(rate: sampleRate, channels: channelCount), scope: kAudioUnitScope_Input, element: 0)
        var callback = AURenderCallbackStruct(inputProc: { refCon, _, time, _, frames, data in
            Unmanaged<AudioPlayback>.fromOpaque(refCon).takeUnretainedValue().render(frames, data, time.pointee.mHostTime)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(hal.unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Setting up playback")
        try check(AudioUnitInitialize(hal.unit), "Preparing \(device.name) for playback")
    }

    func start() throws { try check(AudioOutputUnitStart(hal.unit), "Starting playback") }
    func stop() { AudioOutputUnitStop(hal.unit) }

    private func render(_ frames: UInt32, _ data: UnsafeMutablePointer<AudioBufferList>?, _ hostTime: UInt64) -> OSStatus {
        guard let data = data else { return noErr }
        let list = UnsafeMutableAudioBufferListPointer(data)
        for buffer in list { if let p = buffer.mData { memset(p, 0, Int(buffer.mDataByteSize)) } }
        let n = min(Int(frames), maxFrames)
        guard let source = source else { return noErr }
        source(left, right, n, hostTime)
        let l = pair * 2, r = pair * 2 + 1
        if list.count == 1, let p = list[0].mData?.assumingMemoryBound(to: Float.self) {
            for i in 0..<n { p[i] = 0.5 * (left[i] + right[i]) }
            return noErr
        }
        if l < list.count, let p = list[l].mData { memcpy(p, left, n * 4) }
        if r < list.count, let p = list[r].mData { memcpy(p, right, n * 4) }
        return noErr
    }

    deinit {
        stop()
        left.deallocate()
        right.deallocate()
    }
}

/// Stereo ring buffer between two devices. Converts the sample rate and keeps
/// the delay low by dropping audio when it falls too far behind.
final class AudioRing {
    private let capacity: Int
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let scratchLeft: UnsafeMutablePointer<Float>
    private let scratchRight: UnsafeMutablePointer<Float>
    private var readIndex = 0
    private var writeIndex = 0
    private var stored = 0
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let step: Double
    private var position = -1.0
    private var previousLeft: Float = 0
    private var previousRight: Float = 0
    private let target: Int
    private let ceiling: Int
    /// Peak level of the audio written since the last read of `takePeak()`.
    private var peak: Float = 0

    init(inputRate: Double, outputRate: Double) {
        capacity = Int(outputRate)
        left = .allocate(capacity: capacity)
        right = .allocate(capacity: capacity)
        let scratch = maxFrames * 8
        scratchLeft = .allocate(capacity: scratch)
        scratchRight = .allocate(capacity: scratch)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        step = inputRate / outputRate
        target = Int(outputRate * 0.02)
        ceiling = Int(outputRate * 0.12)
    }

    func write(left inLeft: UnsafePointer<Float>, right inRight: UnsafePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        var produced = 0
        var blockPeak: Float = 0
        while position + 1 <= Double(frames - 1), produced < maxFrames * 8 {
            let i = Int(position.rounded(.down))
            let frac = Float(position - Double(i))
            let a = i < 0 ? previousLeft : inLeft[i], b = inLeft[i + 1]
            let c = i < 0 ? previousRight : inRight[i], d = inRight[i + 1]
            scratchLeft[produced] = a + (b - a) * frac
            scratchRight[produced] = c + (d - c) * frac
            blockPeak = max(blockPeak, abs(scratchLeft[produced]), abs(scratchRight[produced]))
            produced += 1
            position += step
        }
        position -= Double(frames)
        previousLeft = inLeft[frames - 1]
        previousRight = inRight[frames - 1]

        os_unfair_lock_lock(lock)
        peak = max(peak, blockPeak)
        for k in 0..<produced {
            left[writeIndex] = scratchLeft[k]
            right[writeIndex] = scratchRight[k]
            writeIndex = (writeIndex + 1) % capacity
            if stored == capacity { readIndex = (readIndex + 1) % capacity } else { stored += 1 }
        }
        if stored > ceiling {
            let drop = stored - target
            readIndex = (readIndex + drop) % capacity
            stored = target
        }
        os_unfair_lock_unlock(lock)
    }

    func read(left outLeft: UnsafeMutablePointer<Float>, right outRight: UnsafeMutablePointer<Float>, frames: Int) {
        os_unfair_lock_lock(lock)
        let available = min(frames, stored)
        for k in 0..<available {
            outLeft[k] = left[readIndex]
            outRight[k] = right[readIndex]
            readIndex = (readIndex + 1) % capacity
        }
        stored -= available
        os_unfair_lock_unlock(lock)
        for k in available..<frames { outLeft[k] = 0; outRight[k] = 0 }
    }

    func takePeak() -> Float {
        os_unfair_lock_lock(lock)
        defer { peak = 0; os_unfair_lock_unlock(lock) }
        return peak
    }

    deinit {
        left.deallocate(); right.deallocate()
        scratchLeft.deallocate(); scratchRight.deallocate()
        lock.deinitialize(count: 1); lock.deallocate()
    }
}

/// The app's top-level mode.
enum AppMode: String, CaseIterable {
    case hardware = "Hardware"
    case software = "Software"
}

enum AudioMode: String, CaseIterable {
    case pedal = "Through the VE-22"
    case virtual = "Virtual VE-22 (no pedal)"
    case direct = "Direct (dry)"
}

/// A live route: a Mac input through the VE-22, the virtual VE-22 or
/// nothing, to a Mac output.
struct AudioRoute {
    var source: AudioDevice
    /// Input channel of the source, 0-based. Sent to both pedal channels.
    var sourceChannel: Int
    var pedal: AudioDevice
    /// Pedal return channel pair, 0 = 1–2.
    var returnPair: Int
    var monitor: AudioDevice
    var monitorPair: Int
    var mode: AudioMode
    /// Used in virtual mode.
    var processor: VE22Processor?
    /// Plug-ins before and after the VE-22.
    var before: PluginChain?
    var after: PluginChain?
}

final class AudioRouter {
    private var units: [AnyObject] = []
    private var sourceRing: AudioRing?
    private var returnRing: AudioRing?
    private var scratch: [UnsafeMutablePointer<Float>] = []
    private(set) var running = false
    private(set) var inputSampleRate: Double = 48000

    /// The input device's sample rate, needed before starting the virtual pedal.
    static func sampleRate(of device: AudioDevice) -> Double { device.sampleRate > 0 ? device.sampleRate : 48000 }

    func start(_ route: AudioRoute) throws {
        stop()
        let capture = try AudioCapture(device: route.source)
        let monitor = try AudioPlayback(device: route.monitor)
        monitor.pair = route.monitorPair
        let channel = min(route.sourceChannel, capture.channelCount - 1)

        if route.mode != .pedal {
            let ring = AudioRing(inputRate: capture.sampleRate, outputRate: monitor.sampleRate)
            let processor = route.mode == .virtual ? route.processor : nil
            let before = route.before, after = route.after
            let left = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
            let right = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
            let mono = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
            scratch = [left, right, mono]
            capture.onAudio = { buffers, n, _ in
                guard let p = buffers[channel].mData?.assumingMemoryBound(to: Float.self) else { return }
                let m = min(n, 4096)
                memcpy(left, p, m * 4)
                memcpy(right, p, m * 4)
                before?.process(left: left, right: right, frames: m)
                if let processor = processor {
                    for i in 0..<m { mono[i] = 0.5 * (left[i] + right[i]) }
                    processor.process(input: mono, left: left, right: right, frames: m)
                }
                after?.process(left: left, right: right, frames: m)
                ring.write(left: left, right: right, frames: m)
            }
            monitor.source = { l, r, n, _ in ring.read(left: l, right: r, frames: n) }
            sourceRing = ring
            units = [capture, monitor]
        } else {
            let toPedal = try AudioPlayback(device: route.pedal)
            let fromPedal = try AudioCapture(device: route.pedal)
            let sendRing = AudioRing(inputRate: capture.sampleRate, outputRate: toPedal.sampleRate)
            let backRing = AudioRing(inputRate: fromPedal.sampleRate, outputRate: monitor.sampleRate)
            let before = route.before, after = route.after
            let sendL = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
            let sendR = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
            let backL = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
            let backR = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
            scratch = [sendL, sendR, backL, backR]
            capture.onAudio = { buffers, n, _ in
                guard let p = buffers[channel].mData?.assumingMemoryBound(to: Float.self) else { return }
                guard let before = before else { sendRing.write(left: p, right: p, frames: n); return }
                let m = min(n, 4096)
                memcpy(sendL, p, m * 4)
                memcpy(sendR, p, m * 4)
                before.process(left: sendL, right: sendR, frames: m)
                sendRing.write(left: sendL, right: sendR, frames: m)
            }
            toPedal.source = { l, r, n, _ in sendRing.read(left: l, right: r, frames: n) }
            let l = min(route.returnPair * 2, fromPedal.channelCount - 1)
            let r = min(l + 1, fromPedal.channelCount - 1)
            fromPedal.onAudio = { buffers, n, _ in
                guard let pl = buffers[l].mData?.assumingMemoryBound(to: Float.self),
                      let pr = buffers[r].mData?.assumingMemoryBound(to: Float.self) else { return }
                guard let after = after else { backRing.write(left: pl, right: pr, frames: n); return }
                let m = min(n, 4096)
                memcpy(backL, pl, m * 4)
                memcpy(backR, pr, m * 4)
                after.process(left: backL, right: backR, frames: m)
                backRing.write(left: backL, right: backR, frames: m)
            }
            monitor.source = { l, r, n, _ in backRing.read(left: l, right: r, frames: n) }
            sourceRing = sendRing
            returnRing = backRing
            units = [capture, toPedal, fromPedal, monitor]
            try fromPedal.start()
            try toPedal.start()
        }
        try capture.start()
        try monitor.start()
        running = true
    }

    func stop() {
        for unit in units {
            (unit as? AudioCapture)?.stop()
            (unit as? AudioPlayback)?.stop()
        }
        units = []
        sourceRing = nil
        returnRing = nil
        for p in scratch { p.deallocate() }
        scratch = []
        running = false
    }

    /// Peak levels since the last call: (source, pedal return).
    func levels() -> (Float, Float) {
        (sourceRing?.takePeak() ?? 0, returnRing?.takePeak() ?? 0)
    }
}

/// Plays a test signal into the VE-22 and records what comes back.
final class AudioMeasurementRun {
    private var playback: AudioPlayback?
    private var capture: AudioCapture?
    private let signal: UnsafeMutablePointer<Float>
    private let signalCount: Int
    private let recording: UnsafeMutablePointer<Float>
    private let recordingCapacity: Int
    private var played = 0
    private var recorded = 0
    private var playStart: UInt64 = 0
    private var recordStart: UInt64 = 0
    let sampleRate: Double

    /// `makeSignal` receives the pedal's sample rate.
    init(pedal: AudioDevice, returnPair: Int, makeSignal: (Double) -> [Float]) throws {
        let out = try AudioPlayback(device: pedal)
        let input = try AudioCapture(device: pedal)
        guard abs(out.sampleRate - input.sampleRate) < 1 else {
            throw AudioError("The VE-22's input and output run at different sample rates (\(Int(input.sampleRate)) and \(Int(out.sampleRate)) Hz). Set both to the same rate in Audio MIDI Setup.")
        }
        sampleRate = out.sampleRate
        let samples = makeSignal(out.sampleRate)
        signalCount = samples.count
        let signalBuffer = UnsafeMutablePointer<Float>.allocate(capacity: max(1, samples.count))
        signalBuffer.initialize(repeating: 0, count: max(1, samples.count))
        for (i, v) in samples.enumerated() { signalBuffer[i] = v }
        signal = signalBuffer
        let capacity = samples.count + Int(out.sampleRate * 0.5)
        let recordingBuffer = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        recordingBuffer.initialize(repeating: 0, count: capacity)
        recordingCapacity = capacity
        recording = recordingBuffer
        playback = out
        capture = input
        let channel = min(returnPair * 2, input.channelCount - 1)
        input.onAudio = { [unowned self] buffers, n, hostTime in
            guard let p = buffers[channel].mData?.assumingMemoryBound(to: Float.self) else { return }
            if self.recordStart == 0 { self.recordStart = hostTime }
            let count = min(n, self.recordingCapacity - self.recorded)
            if count > 0 { memcpy(self.recording + self.recorded, p, count * 4); self.recorded += count }
        }
        out.source = { [unowned self] l, r, n, hostTime in
            if self.playStart == 0 { self.playStart = hostTime }
            for i in 0..<n {
                let v: Float = self.played + i < self.signalCount ? self.signal[self.played + i] : 0
                l[i] = v
                r[i] = v
            }
            self.played += n
        }
    }

    var duration: Double { Double(recordingCapacity) / sampleRate }

    func start() throws {
        try capture?.start()
        try playback?.start()
    }

    /// Stops and returns the recording, shifted so it lines up with the
    /// signal as closely as the two units' start times allow.
    func finish() -> [Float] {
        playback?.stop()
        capture?.stop()
        var result = Array(UnsafeBufferPointer(start: recording, count: recorded))
        if playStart > 0, recordStart > 0 {
            let offset = Double(Int64(bitPattern: AudioConvertHostTimeToNanos(playStart) &- AudioConvertHostTimeToNanos(recordStart))) / 1e9
            let samples = Int(offset * sampleRate)
            if samples > 0, samples < result.count { result.removeFirst(samples) }
            else if samples < 0 { result.insert(contentsOf: [Float](repeating: 0, count: -samples), at: 0) }
        }
        playback = nil
        capture = nil
        return result
    }

    deinit {
        signal.deallocate()
        recording.deallocate()
    }
}
