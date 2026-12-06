import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation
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

    private static func u32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32 {
        var addr = address(selector, scope)
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return 0 }
        return value
    }

    /// Sample rates the device can run at.
    static func supportedRates(_ id: AudioDeviceID) -> [AudioValueRange] {
        var addr = address(kAudioDevicePropertyAvailableNominalSampleRates)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &ranges) == noErr else { return [] }
        return ranges
    }

    static func supports(_ id: AudioDeviceID, rate wanted: Double) -> Bool {
        supportedRates(id).contains { wanted >= $0.mMinimum - 0.5 && wanted <= $0.mMaximum + 0.5 }
    }

    /// Switches the device to `wanted` Hz when it supports it, so no sample-rate
    /// conversion is needed. Returns the rate the device runs at afterwards.
    @discardableResult
    static func setRate(_ id: AudioDeviceID, _ wanted: Double) -> Double {
        let current = rate(id)
        guard wanted > 0, abs(current - wanted) > 0.5, supports(id, rate: wanted) else { return current }
        var addr = address(kAudioDevicePropertyNominalSampleRate)
        var value = Float64(wanted)
        AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float64>.size), &value)
        // The change happens asynchronously; wait for it briefly.
        for _ in 0..<40 {
            if abs(rate(id) - wanted) < 0.5 { break }
            usleep(25_000)
        }
        return rate(id)
    }

    static func currentRate(_ id: AudioDeviceID) -> Double { rate(id) }

    /// Asks the device for a hardware buffer of `frames`, within what it allows. Returns the size in use.
    @discardableResult
    static func setBufferFrames(_ id: AudioDeviceID, _ frames: UInt32) -> UInt32 {
        var addr = address(kAudioDevicePropertyBufferFrameSizeRange)
        var range = AudioValueRange()
        var size = UInt32(MemoryLayout<AudioValueRange>.size)
        var wanted = frames
        if AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &range) == noErr, range.mMaximum > 0 {
            wanted = UInt32(min(max(Double(frames), range.mMinimum), range.mMaximum))
        }
        var set = address(kAudioDevicePropertyBufferFrameSize)
        AudioObjectSetPropertyData(id, &set, 0, nil, UInt32(MemoryLayout<UInt32>.size), &wanted)
        return bufferFrames(id)
    }

    static func bufferFrames(_ id: AudioDeviceID) -> UInt32 { u32(id, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal) }

    /// Delay the device adds besides its buffer: converters, safety offset and stream latency, in frames.
    static func latencyFrames(_ id: AudioDeviceID, input: Bool) -> UInt32 {
        let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        var total = u32(id, kAudioDevicePropertyLatency, scope) + u32(id, kAudioDevicePropertySafetyOffset, scope)
        var addr = address(kAudioDevicePropertyStreams, scope)
        var size: UInt32 = 0
        if AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size >= UInt32(MemoryLayout<AudioStreamID>.size) {
            var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
            if AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &streams) == noErr, let first = streams.first {
                total += u32(first, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal)
            }
        }
        return total
    }

    /// The Mac's own input level for the device (0–1), when it has one: the
    /// Input level slider in System Settings › Sound (reached through Audio
    /// Hardware Services), or the device's own volume on the whole device or
    /// each channel.
    private static let virtualMain = AudioObjectPropertyAddress(mSelector: 0x766D7663 /* 'vmvc' */,
                                                                mScope: kAudioObjectPropertyScopeInput,
                                                                mElement: kAudioObjectPropertyElementMain)

    private static func channelVolumes(_ id: AudioDeviceID) -> [AudioObjectPropertyAddress] {
        [kAudioObjectPropertyElementMain, 1, 2].map {
            AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeInput, mElement: $0)
        }.filter { addr in var a = addr; return AudioObjectHasProperty(id, &a) }
    }

    static func inputVolume(_ id: AudioDeviceID) -> Float? {
        guard id != 0 else { return nil }
        var vm = virtualMain
        if AudioHardwareServiceHasProperty(id, &vm) {
            var value = Float32(0)
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioHardwareServiceGetPropertyData(id, &vm, 0, nil, &size, &value) == noErr { return value }
        }
        guard var addr = channelVolumes(id).first else { return nil }
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    @discardableResult
    static func setInputVolume(_ id: AudioDeviceID, _ volume: Float) -> Bool {
        guard id != 0 else { return false }
        var value = Float32(max(0, min(1, volume)))
        var vm = virtualMain
        if AudioHardwareServiceHasProperty(id, &vm) {
            var settable: DarwinBoolean = false
            if AudioHardwareServiceIsPropertySettable(id, &vm, &settable) == noErr, settable.boolValue,
               AudioHardwareServiceSetPropertyData(id, &vm, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr {
                return true
            }
        }
        var changed = false
        for var addr in channelVolumes(id) {
            var settable: DarwinBoolean = false
            guard AudioObjectIsPropertySettable(id, &addr, &settable) == noErr, settable.boolValue else { continue }
            if AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr { changed = true }
        }
        return changed
    }

    /// Whether the device's input is muted (on the device or its first channel).
    static func inputMuted(_ id: AudioDeviceID) -> Bool? {
        for element in [kAudioObjectPropertyElementMain, 1] {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeInput, mElement: element)
            guard AudioObjectHasProperty(id, &addr) else { continue }
            var value = UInt32(0)
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr { return value != 0 }
        }
        return nil
    }

    /// Turns the device's input mute off, wherever it has one.
    static func unmuteInput(_ id: AudioDeviceID) {
        for element in [kAudioObjectPropertyElementMain, 1, 2] {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeInput, mElement: element)
            var settable: DarwinBoolean = false
            guard AudioObjectHasProperty(id, &addr), AudioObjectIsPropertySettable(id, &addr, &settable) == noErr, settable.boolValue else { continue }
            var value = UInt32(0)
            AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
        }
    }

    /// The input's selected source as a four-letter code (e.g. 'imic' internal mic, 'emic' headset).
    static func inputDataSource(_ id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((value >> UInt32($0)) & 0xFF))) }
        return String(chars)
    }

    /// A Universal Audio interface with UAD DSP is connected (Apollo, Arrow, Satellite…;
    /// Volt has no DSP), so UAD-2 plug-ins can run.
    static func hasUADHardware() -> Bool {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return false }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return false }
        return ids.contains { id in
            let maker = string(id, kAudioObjectPropertyManufacturer).lowercased(), name = string(id, kAudioObjectPropertyName).lowercased()
            return (maker.contains("universal audio") || name.contains("apollo") || name.contains("uad-2")) && !name.contains("volt")
        }
    }

    /// The Mac's own audio (built-in mic, speakers, headphone jack).
    static func isBuiltIn(_ id: AudioDeviceID) -> Bool {
        u32(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal) == kAudioDeviceTransportTypeBuiltIn
    }

    /// True when the output plays through the Mac's own speakers (not headphones),
    /// where the built-in mic hears it.
    static func isBuiltInSpeakers(_ id: AudioDeviceID) -> Bool {
        guard u32(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal) == kAudioDeviceTransportTypeBuiltIn else { return false }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectHasProperty(id, &addr), AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr {
            return value == 0x6973706B // 'ispk': internal speakers; 'hdpn' is headphones
        }
        return string(id, kAudioObjectPropertyName).lowercased().contains("speaker")
    }

    /// Bluetooth adds a lot of delay that no setting can remove.
    static func isBluetooth(_ id: AudioDeviceID) -> Bool {
        let t = u32(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal)
        return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
    }

    /// Another app has taken the device for itself (hog mode).
    static func isHeldByOtherApp(_ id: AudioDeviceID) -> Bool {
        var addr = address(kAudioDevicePropertyHogMode)
        var pid = pid_t(-1)
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &pid) == noErr else { return false }
        return pid != -1 && pid != getpid()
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

    init(device: AudioDeviceID, input: Bool, output: Bool? = nil) throws {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw AudioError("The macOS audio unit is unavailable.") }
        var instance: AudioUnit?
        try check(AudioComponentInstanceNew(component, &instance), "Opening the audio device")
        guard let unit = instance else { throw AudioError("The audio device could not be opened.") }
        self.unit = unit
        var enableInput: UInt32 = input ? 1 : 0
        var enableOutput: UInt32 = (output ?? !input) ? 1 : 0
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

    /// For the mic report: how many times the Mac delivered audio, and the last result.
    private(set) var callbacks = 0
    private(set) var renderErrors = 0
    private(set) var lastStatus: OSStatus = noErr
    private(set) var lastFrames = 0

    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>,
                        _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        let n = Int(frames)
        callbacks += 1
        lastFrames = n
        guard n <= maxFrames else { return noErr }
        for i in 0..<channelCount { buffers[i].mDataByteSize = UInt32(n * 4) }
        let status = AudioUnitRender(hal.unit, flags, time, bus, frames, buffers.unsafeMutablePointer)
        lastStatus = status
        if status == noErr { onAudio?(buffers, n, time.pointee.mHostTime) } else { renderErrors += 1 }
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
        // A pair whose right side isn't there (the last channel of an odd count): L+R on purpose.
        if l < list.count, r >= list.count, let p = list[l].mData?.assumingMemoryBound(to: Float.self) {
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

/// Input and output of one device in a single callback, with nothing in
/// between: the lowest delay a Mac can give. Used when the mic and the
/// headphones are on the same interface.
final class DuplexIO {
    private let hal: HALUnit
    let sampleRate: Double
    let inputChannels: Int
    let outputChannels: Int
    var pair = 0
    private let inBuffers: UnsafeMutableAudioBufferListPointer
    private let left = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    private let right = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    /// Audio thread: gets the input and fills left and right.
    var process: ((UnsafeMutableAudioBufferListPointer, UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, UInt64) -> Void)?

    init(device: AudioDevice) throws {
        hal = try HALUnit(device: device.id, input: true, output: true)
        let inHW = try hal.format(scope: kAudioUnitScope_Input, element: 1)
        let outHW = try hal.format(scope: kAudioUnitScope_Output, element: 0)
        sampleRate = outHW.mSampleRate > 0 ? outHW.mSampleRate : device.sampleRate
        inputChannels = max(1, Int(inHW.mChannelsPerFrame))
        outputChannels = max(1, Int(outHW.mChannelsPerFrame))
        inBuffers = AudioBufferList.allocate(maximumBuffers: inputChannels)
        for i in 0..<inputChannels {
            inBuffers[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(maxFrames * 4),
                                       mData: UnsafeMutableRawPointer.allocate(byteCount: maxFrames * 4, alignment: 16))
        }
        try hal.setFormat(floatFormat(rate: sampleRate, channels: inputChannels), scope: kAudioUnitScope_Output, element: 1)
        try hal.setFormat(floatFormat(rate: sampleRate, channels: outputChannels), scope: kAudioUnitScope_Input, element: 0)
        var callback = AURenderCallbackStruct(inputProc: { refCon, flags, time, _, frames, data in
            Unmanaged<DuplexIO>.fromOpaque(refCon).takeUnretainedValue().render(flags, time, frames, data)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(hal.unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Setting up audio")
        try check(AudioUnitInitialize(hal.unit), "Preparing \(device.name)")
    }

    func start() throws { try check(AudioOutputUnitStart(hal.unit), "Starting audio") }
    func stop() { AudioOutputUnitStop(hal.unit) }

    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>,
                        _ frames: UInt32, _ data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let data = data else { return noErr }
        let list = UnsafeMutableAudioBufferListPointer(data)
        for buffer in list { if let p = buffer.mData { memset(p, 0, Int(buffer.mDataByteSize)) } }
        let n = min(Int(frames), maxFrames)
        for i in 0..<inputChannels { inBuffers[i].mDataByteSize = UInt32(n * 4) }
        guard AudioUnitRender(hal.unit, flags, time, 1, frames, inBuffers.unsafeMutablePointer) == noErr, let process = process else { return noErr }
        process(inBuffers, left, right, n, time.pointee.mHostTime)
        let l = pair * 2, r = pair * 2 + 1
        if list.count == 1, let p = list[0].mData?.assumingMemoryBound(to: Float.self) {
            for i in 0..<n { p[i] = 0.5 * (left[i] + right[i]) }
            return noErr
        }
        // A pair whose right side isn't there (the last channel of an odd count): L+R on purpose.
        if l < list.count, r >= list.count, let p = list[l].mData?.assumingMemoryBound(to: Float.self) {
            for i in 0..<n { p[i] = 0.5 * (left[i] + right[i]) }
            return noErr
        }
        if l < list.count, let p = list[l].mData { memcpy(p, left, n * 4) }
        if r < list.count, let p = list[r].mData { memcpy(p, right, n * 4) }
        return noErr
    }

    deinit {
        stop()
        for buffer in inBuffers { buffer.mData?.deallocate() }
        free(inBuffers.unsafeMutablePointer)
        left.deallocate()
        right.deallocate()
    }
}

/// The last step before the output: the mono-sum check (L+R on both sides, to hear how the
/// stereo effects sound on a mono PA) and the left/right output meters, read as a linked pair.
/// Catches impossible audio (not a number, or above +24 dBFS): the block becomes silence, so garbage
/// can never reach the ears as a full-scale noise, and it's counted for the live log.
final class BadAudioCheck {
    private(set) var blocks = 0
    private(set) var worst: Float = 0
    /// Largest left/right difference seen here since the last takeDiff (where a one-sided problem starts).
    private var sideDiff: Float = 0
    func takeDiff() -> Float { defer { sideDiff = 0 }; return sideDiff }
    func takeBlocks() -> Int { defer { blocks = 0 }; return blocks }
    /// Returns true when the block was bad (and silenced).
    @discardableResult
    func clean(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int) -> Bool {
        var bad = false, w: Float = 0, d = sideDiff
        for i in 0..<n {
            let a = l[i], b = r[i]
            d = max(d, abs(a - b))
            if !a.isFinite || !b.isFinite || abs(a) > 16 || abs(b) > 16 { bad = true; if a.isFinite && b.isFinite { w = max(w, abs(a), abs(b)) } }
        }
        sideDiff = d
        guard bad else { return false }
        memset(l, 0, n * 4); memset(r, 0, n * 4)
        blocks += 1; worst = max(worst, w)
        return true
    }
}

final class OutputFinish {
    /// On: both sides get (L+R)/2.
    var monoSum = false
    /// The largest left/right difference reaching the output since the log last read it.
    private var diff: Float = 0
    func takeDiff() -> Float { defer { diff = 0 }; return diff }
    let left = PeakMeter(), right = PeakMeter()
    /// How much of the stereo width would be lost summed to mono (side vs mid, dB), for the check.
    private var mid: Float = 0, side: Float = 0
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int) {
        var m: Float = 0, s: Float = 0, d = diff
        for i in 0..<n {
            let a = l[i], b = r[i]
            m += (a + b) * (a + b); s += (a - b) * (a - b)
            d = max(d, abs(a - b))
        }
        diff = d
        mid += m; side += s
        if monoSum {
            for i in 0..<n { let v = 0.5 * (l[i] + r[i]); l[i] = v; r[i] = v }
        }
        left.note(l, n); right.note(r, n)
    }
    /// Side level against mid since the last call (dB; -120: identical sides, a centered mono signal).
    func takeWidth() -> Float {
        defer { mid = 0; side = 0 }
        guard mid > 1e-12 else { return -120 }
        return 10 * log10(max(side, 1e-12) / mid)
    }
}

/// Peak level written on the audio thread and read for the meters.
final class PeakMeter {
    private var peak: Float = 0
    func note(_ p: UnsafePointer<Float>, _ n: Int) {
        var m: Float = 0
        for i in 0..<n { m = max(m, abs(p[i])) }
        if m > peak { peak = m }
    }
    func take() -> Float { defer { peak = 0 }; return peak }
}

/// Stereo ring buffer between two devices. Converts the sample rate, follows
/// the small clock difference between devices, and keeps the delay as low as
/// it can: it starts small, grows a little after a dropout and shrinks again
/// while the audio runs cleanly.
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
    let outputRate: Double
    let converting: Bool
    private var target: Int
    private let minTarget: Int
    private let maxTarget: Int
    private var primed = false
    private var underruns = 0
    private var drops = 0
    private var fillSum = 0.0
    private var fillCount = 0
    private var cleanFrames = 0
    var adaptive = true
    /// Peak level of the audio written since the last read of `takePeak()`.
    private var peak: Float = 0

    struct Stats {
        var underruns: Int
        var drops: Int
        /// Average audio waiting in the buffer, in seconds.
        var delay: Double
        var target: Int
    }

    init(inputRate: Double, outputRate: Double, targetFrames: Int = 256, minFrames: Int = 64) {
        self.outputRate = outputRate
        capacity = max(Int(outputRate), 8192)
        left = .allocate(capacity: capacity)
        right = .allocate(capacity: capacity)
        let scratch = maxFrames * 8
        scratchLeft = .allocate(capacity: scratch)
        scratchRight = .allocate(capacity: scratch)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        step = inputRate / outputRate
        converting = abs(inputRate - outputRate) > 0.5
        minTarget = max(16, minFrames)
        maxTarget = capacity / 4
        target = min(max(targetFrames, minTarget), maxTarget)
    }

    func write(left inLeft: UnsafePointer<Float>, right inRight: UnsafePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        // Follow the clock difference: read a touch faster when the buffer
        // fills up and a touch slower when it runs low (±0.2 %, inaudible).
        os_unfair_lock_lock(lock)
        let error = max(-1, min(1, Double(stored - target) / Double(max(target, 1))))
        os_unfair_lock_unlock(lock)
        let rate = step * (1 + 0.002 * error)
        var produced = 0
        var blockPeak: Float = 0
        // Only the previous block's last sample is kept, so the read position never starts before it.
        // (Following the clock, it could land between −2 and −1: index −1 then read the memory before
        // the buffer — garbage, different on each side: the one-sided noise heard as feedback, Dec 4.)
        if position < -1 { position = -1 }
        while position + 1 <= Double(frames - 1), produced < maxFrames * 8 {
            let i = Int(position.rounded(.down))
            let frac = Float(position - Double(i))
            let a = i < 0 ? previousLeft : inLeft[i], b = inLeft[i + 1]
            let c = i < 0 ? previousRight : inRight[i], d = inRight[i + 1]
            scratchLeft[produced] = a + (b - a) * frac
            scratchRight[produced] = c + (d - c) * frac
            blockPeak = max(blockPeak, abs(scratchLeft[produced]), abs(scratchRight[produced]))
            produced += 1
            position += rate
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
        // Too far behind: skip ahead so the delay doesn't build up.
        if stored > target * 2 + 2048 {
            let drop = stored - target
            readIndex = (readIndex + drop) % capacity
            stored = target
            drops += 1
        }
        os_unfair_lock_unlock(lock)
    }

    func read(left outLeft: UnsafeMutablePointer<Float>, right outRight: UnsafeMutablePointer<Float>, frames: Int) {
        os_unfair_lock_lock(lock)
        if !primed {
            if stored >= target { primed = true } else {
                os_unfair_lock_unlock(lock)
                for k in 0..<frames { outLeft[k] = 0; outRight[k] = 0 }
                return
            }
        }
        fillSum += Double(stored)
        fillCount += 1
        let available = min(frames, stored)
        for k in 0..<available {
            outLeft[k] = left[readIndex]
            outRight[k] = right[readIndex]
            readIndex = (readIndex + 1) % capacity
        }
        stored -= available
        if available < frames {
            // A dropout: refill before playing again, with a little more room.
            underruns += 1
            primed = false
            cleanFrames = 0
            if adaptive { target = min(maxTarget, target + max(frames, target / 2)) }
        } else {
            cleanFrames += frames
            // Clean for five seconds: try a little less delay.
            if adaptive && cleanFrames > Int(outputRate * 5) && target > minTarget {
                target = max(minTarget, target * 9 / 10)
                cleanFrames = 0
            }
        }
        os_unfair_lock_unlock(lock)
        for k in available..<frames { outLeft[k] = 0; outRight[k] = 0 }
    }

    /// Lowers the buffer now, when the measured delay is higher than it needs to be.
    func tighten() {
        os_unfair_lock_lock(lock)
        if target > minTarget { target = max(minTarget, target * 3 / 4) }
        os_unfair_lock_unlock(lock)
    }

    func takeStats() -> Stats {
        os_unfair_lock_lock(lock)
        defer { fillSum = 0; fillCount = 0; os_unfair_lock_unlock(lock) }
        let average = fillCount > 0 ? fillSum / Double(fillCount) : Double(target)
        return Stats(underruns: underruns, drops: drops, delay: average / outputRate, target: target)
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

/// Loudness over time, in short slices stamped with the host clock, so the
/// delay between two points in the audio path can be found from the sound itself.
final class EnvelopeLog {
    private let capacity = 16384
    private let times: UnsafeMutablePointer<UInt64>
    private let values: UnsafeMutablePointer<Float>
    private var index = 0
    private var count = 0
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let slice: Int
    private let sliceNanos: Double

    init(sampleRate: Double) {
        times = .allocate(capacity: capacity)
        values = .allocate(capacity: capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        slice = max(8, Int(sampleRate / 2000))          // about 0.5 ms
        sliceNanos = Double(max(8, Int(sampleRate / 2000))) / sampleRate * 1e9
    }

    /// Audio thread. `hostTime` is when the first frame was captured or will be heard.
    func add(_ samples: UnsafePointer<Float>, frames: Int, hostTime: UInt64) {
        guard hostTime > 0 else { return }
        let start = AudioConvertHostTimeToNanos(hostTime)
        os_unfair_lock_lock(lock)
        var offset = 0, k = 0
        while offset + slice <= frames {
            var sum: Float = 0
            for i in offset..<(offset + slice) { sum += samples[i] * samples[i] }
            times[index] = start + UInt64(Double(k) * sliceNanos)
            values[index] = (sum / Float(slice)).squareRoot()
            index = (index + 1) % capacity
            count = min(capacity, count + 1)
            offset += slice
            k += 1
        }
        os_unfair_lock_unlock(lock)
    }

    func snapshot() -> [(UInt64, Float)] {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        var result: [(UInt64, Float)] = []
        result.reserveCapacity(count)
        for k in 0..<count {
            let i = (index - count + k + capacity) % capacity
            result.append((times[i], values[i]))
        }
        return result
    }

    deinit {
        times.deallocate(); values.deallocate()
        lock.deinitialize(count: 1); lock.deallocate()
    }

    /// Finds how much later `later` follows `earlier`, in seconds, from the
    /// last few seconds of sound. Nil when there wasn't enough sound to tell.
    static func delay(from earlier: [(UInt64, Float)], to later: [(UInt64, Float)], maxDelay: Double = 0.4) -> (seconds: Double, match: Double)? {
        guard let endA = earlier.last?.0, let endB = later.last?.0 else { return nil }
        let end = min(endA, endB + UInt64(maxDelay * 1e9))
        let window = 3.0, bin = 0.0005
        let bins = Int(window / bin)
        let start = end > UInt64(window * 1e9) ? end - UInt64(window * 1e9) : 0
        func grid(_ list: [(UInt64, Float)], shift: UInt64) -> [Float] {
            var g = [Float](repeating: 0, count: bins + Int(maxDelay / bin) + 1)
            for (t, v) in list where t >= start + shift {
                let i = Int(Double(t - start - shift) / 1e9 / bin)
                if i >= 0 && i < g.count { g[i] = max(g[i], v) }
            }
            // Changes in loudness carry the timing; steady sound doesn't.
            var out = [Float](repeating: 0, count: g.count)
            for i in 1..<g.count { out[i] = max(0, g[i] - g[i - 1]) }
            return out
        }
        let a = grid(earlier, shift: 0), b = grid(later, shift: 0)
        let energy = a.prefix(bins).reduce(0) { $0 + $1 * $1 }
        guard energy > 1e-4 else { return nil }
        let maxLag = Int(maxDelay / bin)
        var best = 0, bestScore: Float = -1
        var scores = [Float](repeating: 0, count: maxLag + 1)
        for lag in 0...maxLag {
            var s: Float = 0, nb: Float = 0
            for i in 0..<bins where i + lag < b.count {
                s += a[i] * b[i + lag]
                nb += b[i + lag] * b[i + lag]
            }
            let score = nb > 0 ? s / (energy * nb).squareRoot() : 0
            scores[lag] = score
            if score > bestScore { bestScore = score; best = lag }
        }
        guard bestScore > 0.35 else { return nil }
        return (Double(best) * bin, Double(bestScore))
    }
}

/// The app's top-level mode.
enum AppMode: String, CaseIterable {
    case hardware = "Hardware"
    case software = "Software"
}

enum AudioMode: String, CaseIterable {
    case pedal = "VE-22 pedal"
    case virtual = "Virtual VE-22"
    case direct = "Nothing (dry)"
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
    /// Hardware buffer size asked of every device, in frames.
    var bufferFrames = 128
    /// Let the buffers between devices grow after a dropout and shrink while clean.
    var adaptive = true
    /// Voice mode: Apple's voice processing (echo cancellation, noise reduction,
    /// automatic level) on the Mac's default input and output.
    var voice = false
    /// With `voice`: Apple's automatic level too (Voice mode), or only echo cancellation (Performance).
    var voiceAutoLevel = true
    /// Two input channels (`sourceChannel` and the next) kept as left and right.
    var stereo = false
}

/// How the audio is doing: where the delay comes from, dropouts, and what
/// was measured from the sound itself.
struct AudioHealth {
    var sampleRate: Double = 0
    /// True when two devices run at different rates and audio is converted.
    var converting = false
    var bufferFrames = 0
    /// Mic and headphones on one device: no buffer between them.
    var sameDevice = false
    /// Converters and hardware buffers, in seconds.
    var hardware = 0.0
    /// Audio waiting between devices, in seconds.
    var buffering = 0.0
    /// Delay reported by plug-ins (look-ahead), in seconds.
    var plugins = 0.0
    /// Each plug-in that reports a delay, for advice.
    var pluginDelays: [(name: String, seconds: Double)] = []
    var underruns = 0
    var drops = 0
    /// Delay from the mic to the output, found from your voice.
    var measured: Double?
    /// Round trip through the pedal, found from your voice.
    var pedalRoundTrip: Double?
    var bluetooth = false
    var heldByOtherApp = false
    /// Share of each audio cycle spent processing (1 = all of it).
    var dspLoad = 0.0
    var dspPeak = 0.0
    /// Apple's voice processing is on (Voice mode).
    var voice = false
    var total: Double { hardware + buffering + plugins }
}

/// Watches the mic signal as it arrives: how loud it peaks and how many
/// samples hit the top (clipping happens before the app, in the mic preamp
/// or the interface's converter, so it can only be fixed at the gain).
final class InputWatch {
    private var peak: Float = 0
    private var clipped = 0
    /// Loudest peak since `resetSession()`, for setting the gain after a check.
    private(set) var sessionPeak: Float = 0
    /// Clipped samples since `resetSession()`.
    private(set) var sessionClipped = 0
    private var last: Float = 0
    func resetSession() { sessionPeak = 0; sessionClipped = 0 }
    func note(_ p: UnsafePointer<Float>, _ n: Int) {
        var m: Float = 0, c = 0, prev = last
        for i in 0..<n {
            let s = p[i], v = abs(s)
            if v > m { m = v }
            // A clip is a flat top: the same loud value twice in a row. Floating-point
            // inputs (the built-in mic arrays) can go above 1.0 without any clipping,
            // so loudness alone doesn't count.
            if v >= 0.985 && s == prev { c += 1 }
            prev = s
        }
        last = prev
        if m > peak { peak = m }
        if m > sessionPeak { sessionPeak = m }
        clipped += c
        sessionClipped += c
    }
    /// (peak, clipped samples) since the last call.
    func take() -> (Float, Int) { defer { peak = 0; clipped = 0 }; return (peak, clipped) }
}

/// Stops feedback: a loud, steady, ringing tone that keeps going while the mic hears it.
/// Normally it mutes the output (fading, so it never clicks). In speaker mode (`notchMode`) it
/// puts a narrow notch filter at the ringing pitch instead and the music carries on; it only
/// mutes if a notch doesn't stop it or all of them are used.
/// Reverb and delay tails aren't feedback: they ring on with the mic quiet (the voice has
/// stopped) and their level falls or pulses, so neither test below fires on them.
final class FeedbackGuard {
    private var rms = [Float](repeating: 0, count: 1024)
    private var zcr = [Float](repeating: 0, count: 1024)
    private var mics = [Float](repeating: 0, count: 1024)
    private var index = 0
    private var filled = 0
    private var gain: Float = 1
    private(set) var muted = false
    private(set) var tripped = 0
    var enabled = true
    /// Speaker mode: notch the ringing pitch instead of muting.
    var notchMode = false
    /// The latest mic block's level (input side); feedback only counts while the mic hears it.
    var micLevel: Float = 0
    static let maxNotches = 8
    /// The loop check (built-in speakers or built-in mic in use): a loop through a pitch shifter, chorus or a
    /// compressor doesn't ring at one steady pitch and is held below full scale, so neither ringing check sees
    /// it — it swirls on forever (Dec 5). What it can't hide: it never stops. A voice has breaths and gaps.
    var loopGuard = false
    /// Seconds of output with the mic hearing it all the time, no gap, before the first step down.
    static let loopSeconds = 4.0
    /// Output turn-down by the loop check, dB (0, −6, −12, −18; −24 mutes). Read for the notice.
    private(set) var loopDB: Float = 0
    /// How many times the loop check turned the output down (main thread reads it for the notice).
    private(set) var loopSteps = 0
    private var loopRun = 0.0
    private var sinceStep = 1e9
    /// Pitches notched so far (Hz), in order; read from the main thread for the notice.
    private(set) var notchFrequencies = [Float](repeating: 0, count: FeedbackGuard.maxNotches)
    private(set) var notchCount = 0
    /// The last ringing check, for the live log: output level (RMS), level and pitch wobble (fractions).
    private(set) var lastLevel: Float = 0
    private(set) var lastLevelSpread: Float = 0
    private(set) var lastPitchSpread: Float = 0
    private var coeffs = [Float](repeating: 0, count: FeedbackGuard.maxNotches * 5)
    private var stateL = [Float](repeating: 0, count: FeedbackGuard.maxNotches * 4)
    private var stateR = [Float](repeating: 0, count: FeedbackGuard.maxNotches * 4)

    func unmute() { muted = false; filled = 0; loopDB = 0; loopRun = 0 }
    /// Frames left in which nothing counts as feedback: the first 1.5 s after the audio starts (or
    /// the sample rate changes) bring clicks and settling that once muted the output by mistake.
    private var graceFrames = -1

    /// Input side: the mic block's level, so feedback is only called while the mic hears it.
    func noteMic(_ p: UnsafePointer<Float>, _ n: Int) {
        var sum: Float = 0
        for i in 0..<n { sum += p[i] * p[i] }
        micLevel = (sum / Float(max(1, n))).squareRoot()
    }

    /// A narrow notch (RBJ biquad, Q 12) at `frequency`; false when one is already there or all are used.
    private func addNotch(_ frequency: Float, sampleRate: Double) -> Bool {
        guard frequency > 40, Double(frequency) < sampleRate * 0.45, notchCount < Self.maxNotches else { return false }
        for k in 0..<notchCount where abs(notchFrequencies[k] - frequency) < frequency * 0.04 { return false }
        let w = 2 * Float.pi * frequency / Float(sampleRate)
        let alpha = sin(w) / (2 * 12)
        let a0 = 1 + alpha, c = cos(w)
        let k = notchCount * 5
        coeffs[k] = 1 / a0; coeffs[k + 1] = -2 * c / a0; coeffs[k + 2] = 1 / a0
        coeffs[k + 3] = -2 * c / a0; coeffs[k + 4] = (1 - alpha) / a0
        for j in 0..<4 { stateL[notchCount * 4 + j] = 0; stateR[notchCount * 4 + j] = 0 }
        notchFrequencies[notchCount] = frequency
        notchCount += 1
        return true
    }

    private func notch(_ x: UnsafeMutablePointer<Float>, _ n: Int, _ state: inout [Float]) {
        for f in 0..<notchCount {
            let k = f * 5, s = f * 4
            let b0 = coeffs[k], b1 = coeffs[k + 1], b2 = coeffs[k + 2], a1 = coeffs[k + 3], a2 = coeffs[k + 4]
            var x1 = state[s], x2 = state[s + 1], y1 = state[s + 2], y2 = state[s + 3]
            for i in 0..<n {
                let v = x[i]
                var y = b0 * v + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
                if abs(y) < 1e-20 { y = 0 }
                x2 = x1; x1 = v; y2 = y1; y1 = y
                x[i] = y
            }
            state[s] = x1; state[s + 1] = x2; state[s + 2] = y1; state[s + 3] = y2
        }
    }

    /// Ringing found: notch it in speaker mode, otherwise (or if notching fails) mute.
    private func stop(pitch: Float, sampleRate: Double) {
        tripped += 1
        filled = 0
        if notchMode && addNotch(pitch, sampleRate: sampleRate) { return }
        muted = true
    }

    /// Loop check, per block: output above −26 dBFS with the mic above −40 dB the whole time. After
    /// `loopSeconds` without a gap: −6 dB, then −6 dB more each further second; at −24 dB, mute (Unmute button).
    /// Once there are gaps again (the loop died), back up by 1 dB a second after 5 s.
    private func checkLoop(_ outLevel: Float, _ n: Int, _ sampleRate: Double) {
        let seconds = Double(n) / sampleRate
        if outLevel > 0.05 && micLevel > 0.01 { loopRun += seconds } else { loopRun = 0 }
        sinceStep += seconds
        let due = loopDB < 0 ? 1.0 : Self.loopSeconds
        if loopRun >= due && sinceStep >= 1 {
            loopDB -= 6
            loopSteps += 1
            sinceStep = 0
            if loopDB <= -24 { tripped += 1; muted = true; loopDB = 0 }
        } else if loopDB < 0 && loopRun == 0 && sinceStep > 5 {
            loopDB = min(0, loopDB + Float(seconds))
        }
    }

    /// Audio thread: checks and applies the protection to the output block.
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, sampleRate: Double) {
        guard n > 1 else { return }
        if graceFrames < 0 { graceFrames = Int(1.5 * sampleRate) }
        if graceFrames > 0 { graceFrames = max(0, graceFrames - n); return }
        if notchCount > 0 { notch(l, n, &stateL); notch(r, n, &stateR) }
        var sum: Float = 0, crossings = 0
        for i in 0..<n {
            sum += l[i] * l[i]
            if i > 0 && (l[i - 1] < 0) != (l[i] < 0) { crossings += 1 }
        }
        rms[index] = (sum / Float(n)).squareRoot()
        zcr[index] = Float(crossings) / Float(n)
        mics[index] = micLevel
        index = (index + 1) % rms.count
        filled = min(rms.count, filled + 1)
        // About 0.8 s of blocks: loud, level steady and pitch steady = ringing.
        // (A held sung note wavers in level and pitch far more than feedback.)
        let blocks = max(16, min(rms.count, Int(0.8 * sampleRate / Double(n))))
        if enabled && !muted && filled >= blocks {
            var mean: Float = 0, zMean: Float = 0, micQuiet = false
            for k in 0..<blocks {
                let j = (index - 1 - k + rms.count) % rms.count
                mean += rms[j]; zMean += zcr[j]
                if mics[j] < 0.02 { micQuiet = true }
            }
            mean /= Float(blocks); zMean /= Float(blocks)
            var spread: Float = 0, zSpread: Float = 0
            for k in 0..<blocks {
                let j = (index - 1 - k + rms.count) % rms.count
                spread = max(spread, abs(rms[j] - mean))
                zSpread = max(zSpread, abs(zcr[j] - zMean))
            }
            // In speaker mode a tail with the mic quiet (−34 dB or less at any point) isn't feedback.
            let micHearsIt = !notchMode || !micQuiet
            lastLevel = mean; lastLevelSpread = mean > 0 ? spread / mean : 0; lastPitchSpread = zMean > 0 ? zSpread / zMean : 0
            // Notch mode (built-in mic: headphones leak into it too) catches quieter howl that wobbles in
            // level (from −18 dB, ±35 %); its pitch must still hold within 5 %, which a sung note doesn't.
            let loud: Float = notchMode ? 0.12 : 0.45, steady: Float = notchMode ? 0.35 : 0.15
            if mean > loud && spread < mean * steady && zMean > 0.002 && zSpread < zMean * 0.05 && micHearsIt {
                stop(pitch: zMean * Float(sampleRate) / 2, sampleRate: sampleRate)
            }
        }
        // A runaway loop (mic hearing the speakers) keeps growing, so it never looks
        // steady. Floating-point audio doesn't clip on the way round, so it can climb
        // far past full scale: a quarter of a second above 0 dBFS is never a voice.
        let quarter = max(4, min(rms.count, Int(0.25 * sampleRate / Double(n))))
        if enabled && !muted && filled >= quarter {
            var over = true, zMean: Float = 0
            for k in 0..<quarter {
                let j = (index - 1 - k + rms.count) % rms.count
                if rms[j] < 1 { over = false; break }
                zMean += zcr[j]
            }
            if over { stop(pitch: zMean / Float(quarter) * Float(sampleRate) / 2, sampleRate: sampleRate) }
        }
        if loopGuard && enabled && !muted { checkLoop(rms[(index - 1 + rms.count) % rms.count], n, sampleRate) }
        let target: Float = muted ? 0 : pow(10, loopDB / 20)
        let step: Float = 1 / Float(n)
        for i in 0..<n {
            gain += (target - gain) * step * 4
            // Never send more than full scale to the speakers.
            l[i] = max(-1, min(1, l[i] * gain))
            r[i] = max(-1, min(1, r[i] * gain))
        }
    }
}

extension AudioRing {
    /// `--outputtest`: the hand-off buffer between two devices, with clocks that wander (fill level going
    /// up and down so it keeps adjusting its speed): identical sides in → identical, finite sides out.
    static func selfTest() -> (ok: Bool, detail: String) {
        for (inRate, outRate) in [(44100.0, 44100.0), (48000.0, 44100.0), (44100.0, 48000.0)] {
            let ring = AudioRing(inputRate: inRate, outputRate: outRate, targetFrames: 128, minFrames: 64)
            let n = 64
            let l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
            let ol = UnsafeMutablePointer<Float>.allocate(capacity: 4096), or = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
            defer { l.deallocate(); r.deallocate(); ol.deallocate(); or.deallocate() }
            var k = 0, worst: Float = 0, peak: Float = 0
            var seed: UInt64 = 7
            for block in 0..<6000 {
                for i in 0..<n { let v = 0.5 * Float(sin(2 * Double.pi * 330 * Double(k + i) / inRate)); l[i] = v; r[i] = v }
                k += n
                ring.write(left: l, right: r, frames: n)
                // Reads of uneven size, sometimes two, sometimes none: the fill level keeps moving.
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let reads = Int(seed >> 61) % 3
                for _ in 0..<reads {
                    let m = 32 + Int((seed >> 40) % 64)
                    ring.read(left: ol, right: or, frames: m)
                    for i in 0..<m {
                        if !ol[i].isFinite || !or[i].isFinite { return (false, "not a number at block \(block)") }
                        worst = max(worst, abs(ol[i] - or[i])); peak = max(peak, abs(ol[i]), abs(or[i]))
                    }
                }
            }
            if worst > 1e-6 || peak > 0.51 {
                return (false, String(format: "%.0f → %.0f Hz: sides differ by %.3g, peak %.3g (input 0.5)", inRate, outRate, worst, peak))
            }
        }
        return (true, "44.1/44.1, 48→44.1 and 44.1→48 kHz with wandering clocks: sides identical, peak never above the input")
    }
}

extension FeedbackGuard {
    /// Runs a guard over a made-up signal; returns it and the last block's level.
    private static func simulate(notch: Bool, seconds: Double, mic: Float, loop: Bool = false, micAt: ((Int) -> Float)? = nil,
                                 signal: (Int) -> Float) -> (FeedbackGuard, Float) {
        let rate = 44100.0, n = 256
        let g = FeedbackGuard()
        g.notchMode = notch
        g.loopGuard = loop
        let l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { l.deallocate(); r.deallocate() }
        var k = 0
        var last: Float = 0
        // Quiet first through the guard's 1.5 s start-up grace, then the signal from its own time 0.
        let pre = Int(1.5 * rate) / n * n + n
        let total = Int(seconds * rate) + pre
        while k < total {
            for i in 0..<n { let t = k + i; let v = t < pre ? 0 : signal(t - pre); l[i] = v; r[i] = v }
            g.micLevel = k < pre ? mic : (micAt?(k - pre) ?? mic)
            g.process(l, r, n, sampleRate: rate)
            var sum: Float = 0
            for i in 0..<n { sum += l[i] * l[i] }
            last = (sum / Float(n)).squareRoot()
            k += n
        }
        return (g, last)
    }

    private static func sine(_ hz: Float, _ k: Int, _ amp: Float = 0.8) -> Float {
        let phase: Float = 2 * Float.pi * hz * Float(k) / 44100
        return amp * sin(phase)
    }

    private static func report(_ name: String, _ ok: Bool, _ detail: String) {
        let line: [String: Any] = ["check": name, "pass": ok, "detail": detail]
        if let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]), let text = String(data: data, encoding: .utf8) { print(text) }
    }

    /// `--feedbacktest`: speaker mode notches ringing the mic hears, normal mode mutes it, and
    /// tails or steady sounds with the mic quiet are left alone.
    static func selfTest() {
        let (a, aOut) = simulate(notch: true, seconds: 3, mic: 0.3) { sine(2100, $0) }
        report("speaker mode: ringing heard by the mic is notched, not muted", a.notchCount >= 1 && !a.muted && aOut < 0.1,
               String(format: "%d notch(es), first at %.0f Hz, muted %@, ringing now %.1f dB", a.notchCount, a.notchFrequencies[0], a.muted ? "yes" : "no", 20 * log10(max(aOut, 1e-9))))
        let (b, _) = simulate(notch: false, seconds: 3, mic: 0.3) { sine(2100, $0) }
        report("normal mode: ringing mutes the output", b.muted, "muted \(b.muted)")
        // The first 1.5 s after the audio starts (a device or sample-rate switch clicks) never mutes.
        let g = FeedbackGuard()
        let n = 256
        let l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
        var k = 0
        while k < Int(1.4 * 44100) {
            for i in 0..<n { let v = sine(2100, k + i, 1.5); l[i] = v; r[i] = v }
            g.micLevel = 0.3
            g.process(l, r, n, sampleRate: 44100)
            k += n
        }
        l.deallocate(); r.deallocate()
        report("a loud start (rate switch) doesn't mute", !g.muted && g.tripped == 0, "muted \(g.muted), tripped \(g.tripped)")
        // Headphones leaking into the built-in mic: a quieter howl (−14 dB) whose level wobbles ±25 %.
        let (h, hOut) = simulate(notch: true, seconds: 3, mic: 0.3) { k in
            sine(1800, k, 0.28 * (1 + 0.25 * sin(2 * Float.pi * 3 * Float(k) / 44100)))
        }
        report("headphone leak: a quieter, wobbling howl is notched", h.notchCount >= 1 && !h.muted && hOut < 0.05,
               String(format: "%d notch(es) at %.0f Hz, muted %@, now %.1f dB", h.notchCount, h.notchFrequencies[0], h.muted ? "yes" : "no", 20 * log10(max(hOut, 1e-9))))
        // A held sung note: vibrato (5.5 Hz, ±3 % pitch) and a level that breathes — never notched.
        var phase: Float = 0
        let (v, _) = simulate(notch: true, seconds: 4, mic: 0.3) { k in
            let t = Float(k) / 44100
            phase += 2 * Float.pi * 440 * (1 + 0.03 * sin(2 * Float.pi * 5.5 * t)) / 44100
            return 0.3 * (1 + 0.2 * sin(2 * Float.pi * 1.3 * t)) * sin(phase)
        }
        report("a held sung note with vibrato isn't touched", v.notchCount == 0 && !v.muted, "\(v.notchCount) notches, muted \(v.muted)")
        // A long reverb tail on a held note: steady pitch fading 30 dB a second, the mic quiet.
        let (c, _) = simulate(notch: true, seconds: 3, mic: 0.005) { k in
            let fade: Float = pow(10, -1.5 * Float(k) / 44100)
            return sine(440, k, 0.9 * fade)
        }
        report("a reverb tail isn't feedback", c.tripped == 0, "tripped \(c.tripped)")
        // A steady sound with the mic quiet (a synth pad, a held delay repeat).
        let (d, _) = simulate(notch: true, seconds: 3, mic: 0.005) { sine(2100, $0) }
        report("steady sound with the mic quiet isn't feedback", d.tripped == 0, "tripped \(d.tripped)")
        // Two ringing pitches, one after the other: two notches.
        let (e, _) = simulate(notch: true, seconds: 5, mic: 0.3) { k in k < 88200 ? sine(2100, k) : sine(3300, k) }
        report("a second ringing pitch gets its own notch", e.notchCount >= 2 && !e.muted,
               String(format: "%d notches: %.0f Hz, %.0f Hz; muted %@", e.notchCount, e.notchFrequencies[0], e.notchFrequencies[1], e.muted ? "yes" : "no"))
        // The swirl (Dec 5): a loop through harmony/chorus and a compressor — pitch gliding up and down,
        // level held at −10 dBFS, the mic hearing it all the time. It must be turned down, then stopped.
        var swirl: Float = 0
        let swirlSignal: (Int) -> Float = { k in
            let t = Float(k) / 44100
            swirl += 2 * Float.pi * 700 * (1 + 0.3 * sin(2 * Float.pi * 0.7 * t)) / 44100
            return 0.45 * sin(swirl) * (1 + 0.1 * sin(2 * Float.pi * 2.3 * t))
        }
        let (sw5, sw5Out) = simulate(notch: true, seconds: 5, mic: 0.2, loop: true, signal: swirlSignal)
        swirl = 0
        let (sw, swOut) = simulate(notch: true, seconds: 10, mic: 0.2, loop: true, signal: swirlSignal)
        report("a swirling loop (moving pitch, compressed level) is turned down, then stopped", sw5.loopSteps >= 1 && sw5Out < 0.2 && sw.muted && swOut < 0.001,
               String(format: "after 5 s: %d step(s), %.1f dB; after 10 s: muted %@, %.1f dB",
                      sw5.loopSteps, 20 * log10(max(sw5Out, 1e-9)), sw.muted ? "yes" : "no", 20 * log10(max(swOut, 1e-9))))
        swirl = 0
        let (old, _) = simulate(notch: true, seconds: 10, mic: 0.2, signal: swirlSignal)
        report("(the same swirl without the loop check goes on: the bug)", old.tripped == 0 && !old.muted, "tripped \(old.tripped)")
        // Singing on the speakers: 2.5 s phrases and a 3 s held note, each followed by a breath (mic quiet 0.3 s).
        var sung: Float = 0
        let phrase: (Int) -> Bool = { k in let t = Double(k).truncatingRemainder(dividingBy: 44100 * 3.3) / 44100; return t < 3.0 }
        let (sing, _) = simulate(notch: true, seconds: 20, mic: 0.2, loop: true, micAt: { phrase($0) ? 0.2 : 0.003 }) { k in
            let t = Float(k) / 44100
            sung += 2 * Float.pi * 330 * (1 + 0.03 * sin(2 * Float.pi * 5.5 * t)) / 44100
            return phrase(k) ? 0.35 * sin(sung) : 0.01 * sin(sung)
        }
        report("singing with breaths (3 s held notes) is never turned down", sing.loopSteps == 0 && !sing.muted,
               "steps \(sing.loopSteps), muted \(sing.muted)")
    }
}

/// Apple's voice processing — echo cancellation, noise reduction and automatic
/// level — on the Mac's default input and output, in one AVAudioEngine. For
/// talking with the built-in mic and speakers without feedback; it adds a little
/// delay and reshapes the voice, so it isn't for singing through the effects.
/// `process` gets the cleaned mic on the audio thread and fills left and right;
/// `output` sees what goes out just before it plays.
final class VoiceIO {
    private let engine = AVAudioEngine()
    let sampleRate: Double
    private let ring: AudioRing
    private let left = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    private let right = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    var process: ((UnsafePointer<Float>, UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, UInt64) -> Void)?
    var output: ((UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, UInt64) -> Void)?
    /// Frames held between the cleaned mic and the output (voice processing works in 512-frame blocks).
    static let bufferedFrames = 1024

    /// `automaticLevel` off keeps your level as it is (echo cancellation in Performance mode).
    init(automaticLevel: Bool = true) throws {
        let input = engine.inputNode
        do { try input.setVoiceProcessingEnabled(true) } catch {
            throw AudioError("Voice processing isn't available on this Mac: \(error.localizedDescription)")
        }
        input.isVoiceProcessingAGCEnabled = automaticLevel
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw AudioError("Voice mode found no microphone.") }
        sampleRate = format.sampleRate
        ring = AudioRing(inputRate: format.sampleRate, outputRate: format.sampleRate, targetFrames: Self.bufferedFrames, minFrames: 600)
        left.initialize(repeating: 0, count: maxFrames)
        right.initialize(repeating: 0, count: maxFrames)
        // The cleaned voice is the first channel (macOS reports extra channels alongside it).
        let sink = AVAudioSinkNode { [unowned self] time, frames, list in
            let n = min(Int(frames), maxFrames)
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
            guard n > 0, buffers.count > 0, let p = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            if let process = self.process {
                process(p, self.left, self.right, n, time.pointee.mHostTime)
            } else {
                memset(self.left, 0, n * 4)
                memset(self.right, 0, n * 4)
            }
            self.ring.write(left: self.left, right: self.right, frames: n)
            return noErr
        }
        engine.attach(sink)
        engine.connect(input, to: sink, format: format)
        guard let stereo = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 2) else {
            throw AudioError("Voice mode couldn't set up the output.")
        }
        let source = AVAudioSourceNode(format: stereo) { [unowned self] _, time, frames, list in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            let n = min(Int(frames), maxFrames)
            guard buffers.count >= 2, let l = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            self.ring.read(left: l, right: r, frames: n)
            self.output?(l, r, n, time.pointee.mHostTime)
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: stereo)
        engine.prepare()
    }

    func start() throws {
        do { try engine.start() } catch { throw AudioError("Voice mode couldn't start: \(error.localizedDescription)") }
        // macOS reconfigures the devices for voice processing just after it starts (and when devices
        // change); the engine then stops and gives silence — it stalled after ~800 blocks on Dec 4 and
        // the app fell back to Performance. Start it again each time (at most 5 times in 10 s).
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self = self, !self.stopped else { return }
            let now = Date()
            self.restarts = self.restarts.filter { now.timeIntervalSince($0) < 10 } + [now]
            guard self.restarts.count <= 5 else { return }
            self.engine.prepare()
            try? self.engine.start()
            self.configurationRestarts += 1
        }
    }
    func stop() {
        stopped = true
        if let o = observer { NotificationCenter.default.removeObserver(o); observer = nil }
        engine.stop()
    }
    private var observer: NSObjectProtocol?
    private var stopped = false
    private var restarts: [Date] = []
    /// How often the engine was started again after macOS reconfigured it (for the live log).
    private(set) var configurationRestarts = 0

    deinit {
        if let o = observer { NotificationCenter.default.removeObserver(o) }
        engine.stop()
        left.deallocate()
        right.deallocate()
    }
}

/// Records a few seconds of the mic for the mic test — untouched, or through
/// voice processing — with nothing played while it records.
final class MicRecorder {
    let sampleRate: Double
    private let capacity: Int
    private let buffer: UnsafeMutablePointer<Float>
    private var count = 0
    /// Live level for the meter, and the peak and clipping of the whole take.
    let meter = PeakMeter()
    let watch = InputWatch()
    private var unit: AnyObject?

    init(device: AudioDevice, channel: Int, voice: Bool, seconds: Double) throws {
        let io = voice ? try VoiceIO() : nil
        let capture = voice ? nil : try AudioCapture(device: device)
        sampleRate = io?.sampleRate ?? capture?.sampleRate ?? 44100
        capacity = Int(sampleRate * seconds) + maxFrames
        buffer = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        unit = io ?? capture
        if let io = io {
            io.process = { [unowned self] p, l, r, n, _ in
                self.store(p, n)
                memset(l, 0, n * 4)
                memset(r, 0, n * 4)
            }
        } else if let capture = capture {
            let ch = min(max(0, channel), capture.channelCount - 1)
            capture.onAudio = { [unowned self] buffers, n, _ in
                guard let p = buffers[ch].mData?.assumingMemoryBound(to: Float.self) else { return }
                self.store(p, n)
            }
        }
    }

    private func store(_ p: UnsafePointer<Float>, _ n: Int) {
        meter.note(p, n)
        watch.note(p, n)
        let m = min(n, capacity - count)
        if m > 0 { memcpy(buffer + count, p, m * 4); count += m }
    }

    func start() throws {
        if let io = unit as? VoiceIO { try io.start() }
        if let capture = unit as? AudioCapture { try capture.start() }
    }

    /// Stops and returns what was recorded.
    func stop() -> [Float] {
        (unit as? VoiceIO)?.stop()
        (unit as? AudioCapture)?.stop()
        unit = nil
        return Array(UnsafeBufferPointer(start: buffer, count: count))
    }

    deinit { buffer.deallocate() }
}

/// Plays a mono sound once through an output device: the speaker test's
/// ringtone, or the mic test's recording.
final class SamplePlayer {
    private let playback: AudioPlayback
    private let samples: UnsafeMutablePointer<Float>
    private let count: Int
    private var position = 0
    let duration: Double
    /// Level of what's playing, for the meter.
    let meter = PeakMeter()

    init(device: AudioDevice, pair: Int, samples input: [Float], sampleRate: Double) throws {
        playback = try AudioPlayback(device: device)
        playback.pair = pair
        let rate = playback.sampleRate
        // Linear resampling when the device runs at another rate.
        let ratio = sampleRate / rate
        let n = abs(ratio - 1) < 0.0001 ? input.count : Int(Double(input.count) / ratio)
        count = max(0, n)
        samples = UnsafeMutablePointer<Float>.allocate(capacity: max(1, count))
        for i in 0..<count {
            let x = Double(i) * ratio
            let j = Int(x), f = Float(x - Double(j))
            let a = j < input.count ? input[j] : 0, b = j + 1 < input.count ? input[j + 1] : a
            samples[i] = a + (b - a) * f
        }
        duration = Double(count) / rate
        playback.source = { [unowned self] l, r, frames, _ in
            for i in 0..<frames {
                let v: Float = self.position < self.count ? self.samples[self.position] : 0
                l[i] = v
                r[i] = v
                self.position += 1
            }
            self.meter.note(l, frames)
            // Silent tests: the meter and timing run as usual, the output gets silence.
            if LoopTest.startSilent { memset(l, 0, frames * 4); memset(r, 0, frames * 4) }
        }
    }

    func start() throws { try playback.start() }
    func stop() { playback.stop() }

    deinit {
        playback.stop()
        samples.deallocate()
    }
}

/// Plays a short test sound into the live output and records the live mic,
/// both stamped with the host clock, so the real speaker-to-mic delay can be
/// measured with the same audio path you listen through.
final class LoopTest {
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var tone: [Float] = []
    private var playIndex = -1
    private(set) var playedAt: UInt64 = 0
    private var recording: UnsafeMutablePointer<Float>
    private let capacity: Int
    private var recorded = 0
    private(set) var recordStart: UInt64 = 0
    private var armed = false
    /// The same input after the plug-ins (chain test), recorded alongside the raw mic.
    private var processed: UnsafeMutablePointer<Float>
    private var processedCount = 0
    /// Silences everything sent to the output: automated tests (`Studio.silentTests`) never make
    /// a sound. `startSilent` sets it from the moment audio starts.
    var silenceOutput = LoopTest.startSilent
    static var startSilent = false
    /// Internal loop (silent tests): the test sound goes into the input, right where the mic
    /// enters the app, and `recording` is taken where audio leaves for the output. It measures
    /// the app's own path, sample-exact, without a sound in the room.
    private(set) var internalLoop = false
    private var injectIndex = -1
    /// When the sound went in (input host time), and where it sits in the processed recording.
    private(set) var injectedAt: UInt64 = 0
    private(set) var injectedFrame = -1
    /// The loudest sample handed to the output device since audio started: a silent test proves
    /// it made no sound when this stays 0.
    private(set) var sentPeak: Float = 0

    private func notePeak(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int) {
        var p = sentPeak
        for i in 0..<n { p = max(p, abs(l[i]), abs(r[i])) }
        sentPeak = p
    }
    let sampleRate: Double

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        capacity = Int(sampleRate * 2)
        recording = .allocate(capacity: capacity)
        processed = .allocate(capacity: capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        recording.deallocate()
        processed.deallocate()
        lock.deinitialize(count: 1); lock.deallocate()
    }

    /// Main thread: starts recording now and plays `sound` on the next output cycle, or with
    /// `internalLoop` puts it into the next input block instead (nothing is heard).
    func start(_ sound: [Float], internalLoop: Bool = false) {
        os_unfair_lock_lock(lock)
        tone = sound
        self.internalLoop = internalLoop
        playIndex = internalLoop ? -1 : 0
        injectIndex = internalLoop ? 0 : -1
        injectedAt = 0
        injectedFrame = -1
        playedAt = 0
        recorded = 0
        processedCount = 0
        recordStart = 0
        armed = true
        os_unfair_lock_unlock(lock)
    }

    /// Audio thread, output side: mixes the test sound in.
    func play(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, host: UInt64) {
        // Silence first, even when the lock is busy: a silent test must never leak sound.
        guard os_unfair_lock_trylock(lock) else {
            if silenceOutput { memset(l, 0, n * 4); memset(r, 0, n * 4) }
            return
        }
        defer { notePeak(l, r, n); os_unfair_lock_unlock(lock) }
        // Internal loop: record what would have been played, before silencing it.
        if internalLoop && armed {
            if recorded == 0 { recordStart = host }
            let count = min(n, capacity - recorded)
            if count > 0 { memcpy(recording + recorded, l, count * 4); recorded += count }
        }
        if silenceOutput { memset(l, 0, n * 4); memset(r, 0, n * 4) }
        guard playIndex >= 0 else { return }
        if playIndex == 0 { playedAt = host }
        var i = 0
        while i < n && playIndex < tone.count {
            l[i] += tone[playIndex]
            r[i] += tone[playIndex]
            i += 1
            playIndex += 1
        }
        if playIndex >= tone.count { playIndex = -1 }
    }

    /// Audio thread, input side, after the mic is copied in and before the plug-ins: the internal
    /// loop's test sound goes in here.
    func inject(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, host: UInt64) {
        guard os_unfair_lock_trylock(lock) else { return }
        defer { os_unfair_lock_unlock(lock) }
        guard armed, internalLoop, injectIndex >= 0 else { return }
        if injectIndex == 0 { injectedAt = host; injectedFrame = processedCount }
        var i = 0
        while i < n && injectIndex < tone.count {
            l[i] += tone[injectIndex]
            r[i] += tone[injectIndex]
            i += 1
            injectIndex += 1
        }
        if injectIndex >= tone.count { injectIndex = -1 }
    }

    /// Audio thread, input side: records the raw mic (not in the internal loop: there `recording`
    /// is the output side).
    func record(_ p: UnsafePointer<Float>, _ n: Int, host: UInt64) {
        guard os_unfair_lock_trylock(lock) else { return }
        defer { os_unfair_lock_unlock(lock) }
        guard armed, !internalLoop else { return }
        if recorded == 0 { recordStart = host }
        let count = min(n, capacity - recorded)
        if count > 0 { memcpy(recording + recorded, p, count * 4); recorded += count }
        if recorded >= capacity { armed = false }
    }

    /// Audio thread, input side after the plug-ins: records what the chain made of the mic.
    func recordProcessed(_ p: UnsafePointer<Float>, _ n: Int) {
        guard os_unfair_lock_trylock(lock) else { return }
        defer { os_unfair_lock_unlock(lock) }
        guard armed else { return }
        let count = min(n, capacity - processedCount)
        if count > 0 { memcpy(processed + processedCount, p, count * 4); processedCount += count }
    }

    /// Main thread: the processed recording so far (call before `take`).
    func takeProcessed() -> [Float] {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return Array(UnsafeBufferPointer(start: processed, count: processedCount))
    }

    /// Main thread: what was recorded so far.
    func take() -> [Float] {
        os_unfair_lock_lock(lock)
        defer { armed = false; silenceOutput = LoopTest.startSilent; os_unfair_lock_unlock(lock) }
        return Array(UnsafeBufferPointer(start: recording, count: recorded))
    }
}

/// How much of each audio cycle the processing takes. Above 100 % the Mac
/// can't keep up and the audio breaks up.
final class LoadMeter {
    private static let nanosPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom)
    }()
    private var average = 0.0
    private var peak = 0.0

    /// Audio thread: one processed block that started at `start` (mach time).
    func note(start: UInt64, frames: Int, sampleRate: Double) {
        let used = Double(mach_absolute_time() &- start) * Self.nanosPerTick / 1e9
        let budget = Double(max(1, frames)) / max(1, sampleRate)
        let load = used / budget
        average = average * 0.95 + load * 0.05
        if load > peak { peak = load }
    }

    /// (average, peak since last call), as fractions of the time available.
    func take() -> (Double, Double) { defer { peak = 0 }; return (average, peak) }
}

final class AudioRouter {
    private var units: [AnyObject] = []
    private var rings: [AudioRing] = []
    private var sourceRing: AudioRing?
    private var returnRing: AudioRing?
    private var sourceMeter = PeakMeter()
    private var returnMeter = PeakMeter()
    /// The end of every path: mono-sum check and the left/right output meters.
    let finish = OutputFinish()
    /// Impossible audio found right after the plug-ins, and at the output (ring path).
    let afterChainCheck = BadAudioCheck(), outputCheck = BadAudioCheck()
    private var scratch: [UnsafeMutablePointer<Float>] = []
    private(set) var running = false
    private(set) var inputSampleRate: Double = 48000
    private var health = AudioHealth()
    private var load = LoadMeter()
    private(set) var inputWatch = InputWatch()
    private(set) var loopTest: LoopTest?
    private(set) var feedback = FeedbackGuard()
    var feedbackProtection = true
    /// Speaker mode: the feedback guard notches ringing pitches instead of muting.
    var notchFeedback = false
    /// The loop check: on with the built-in speakers or the built-in mic (`FeedbackGuard.loopGuard`).
    var loopGuard = false
    /// Noise removal for the next start, and the running one (right after the mic and input gain).
    var noiseSettings = NoiseSettings()
    var noiseProfile: NoiseProfile?
    private(set) var noise: NoiseChannels?

    /// Changes the noise removal while audio runs (its delay shows in the delay report).
    func setNoise(_ s: NoiseSettings) {
        noiseSettings = s
        noise?.apply(s)
    }

    func useNoiseProfile(_ p: NoiseProfile?) {
        noiseProfile = p
        noise?.use(p)
    }

    private func startNoise(_ n: NoiseChannels) {
        noise = n
        n.apply(noiseSettings)
        n.use(noiseProfile)
    }
    /// The app's own input gain, applied right after the mic (1 = 0 dB).
    private let gainBox = UnsafeMutablePointer<Float>.allocate(capacity: 2)
    var inputGain: Float {
        get { gainBox.pointee }
        set { gainBox.pointee = max(0, min(4, newValue)) }
    }
    /// Dual mono (two independent inputs): the right input's own gain against the left's (1 = same).
    /// Linked stereo keeps it at 1, so both sides always move together.
    var rightInputTrim: Float {
        get { gainBox[1] }
        set { gainBox[1] = max(0, min(4, newValue)) }
    }
    /// Envelopes for measuring delay from the sound: mic in, pedal return, output.
    private(set) var inLog: EnvelopeLog?
    private(set) var backLog: EnvelopeLog?
    private(set) var outLog: EnvelopeLog?

    /// Master level, master mute and the safety limiter: the last step before every output.
    let output = OutputStage()
    /// Background recording of the dry mic and the processed vocal (LiveMode.swift).
    let recorder = TakeRecorder()
    /// Emergency bypass switch shared by every stream's `DryBypass` (0 processed, 1 dry).
    private let bypassFlag = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    /// Emergency bypass: the signal goes around every plug-in (and the virtual VE-22) after a
    /// 20 ms crossfade, and the plug-ins stop being called. The real pedal stays in its own path.
    var emergencyBypass: Bool {
        get { bypassFlag.pointee >= 0.5 }
        set { bypassFlag.pointee = newValue ? 1 : 0 }
    }
    init() {
        gainBox.initialize(repeating: 1, count: 2)
        bypassFlag.initialize(to: 0)
    }

    /// The input device's sample rate, needed before starting the virtual pedal.
    static func sampleRate(of device: AudioDevice) -> Double { device.sampleRate > 0 ? device.sampleRate : 48000 }

    private static func seconds(_ device: AudioDevice, input: Bool) -> Double {
        let rate = max(1, AudioDevices.currentRate(device.id))
        return Double(AudioDevices.latencyFrames(device.id, input: input) + AudioDevices.bufferFrames(device.id)) / rate
    }

    /// Copies the mic into left and right with the app's input gain.
    private static func copy(_ p: UnsafePointer<Float>, _ gain: Float, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int) {
        if gain == 1 {
            memcpy(l, p, n * 4)
            memcpy(r, p, n * 4)
        } else {
            for i in 0..<n { let v = p[i] * gain; l[i] = v; r[i] = v }
        }
    }

    /// Copies an input channel pair into left and right with the app's input gain.
    private static func copyStereo(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>, _ gain: Float, _ rightTrim: Float,
                                   _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int) {
        let gr = gain * rightTrim
        for i in 0..<n { l[i] = a[i] * gain; r[i] = b[i] * gr }
    }

    /// Runs a block of audio through the plug-ins and the virtual pedal in
    /// pieces the plug-ins accept, so nothing is dropped at large buffers.
    static func run(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ mono: UnsafeMutablePointer<Float>,
                            _ n: Int, before: PluginChain?, processor: VE22Processor?, after: PluginChain?) {
        var done = 0
        while done < n {
            let m = min(4096, n - done)
            let l = left + done, r = right + done
            before?.process(left: l, right: r, frames: m)
            if let processor = processor {
                for i in 0..<m { mono[i] = 0.5 * (l[i] + r[i]) }
                processor.process(input: mono, left: l, right: r, frames: m)
            }
            after?.process(left: l, right: r, frames: m)
            done += m
        }
    }

    /// How many times the audio was (re)started: a live chain change must not add to it.
    private(set) var starts = 0

    func start(_ route: AudioRoute) throws {
        stop()
        starts += 1
        var devices = [route.source, route.monitor]
        if route.mode == .pedal { devices.append(route.pedal) }
        for d in devices { AudioDevices.setBufferFrames(d.id, UInt32(route.bufferFrames)) }
        sourceMeter = PeakMeter()
        returnMeter = PeakMeter()
        load = LoadMeter()
        inputWatch = InputWatch()
        feedback = FeedbackGuard()
        feedback.enabled = feedbackProtection
        feedback.notchMode = notchFeedback
        feedback.loopGuard = loopGuard
        output.reset()
        let stage = output, flag = bypassFlag, rec = recorder
        let loop = LoopTest(sampleRate: route.mode == .pedal ? route.monitor.sampleRate : AudioRouter.sampleRate(of: route.source))
        loopTest = loop
        // Noise removal at the input's rate (voice processing's own rate in Voice mode, set below).
        var noise = NoiseChannels(sampleRate: AudioRouter.sampleRate(of: route.source), stereo: route.stereo && route.mode != .pedal)
        let watch = inputWatch, guardian = feedback
        let gain = gainBox
        var h = AudioHealth()
        h.bufferFrames = route.bufferFrames
        h.plugins = (route.before?.latency ?? 0) + (route.after?.latency ?? 0)
        h.pluginDelays = ((route.before?.slots ?? []) + (route.after?.slots ?? [])).filter { !$0.bypassed }
            .map { (name: $0.item.plugin.name, seconds: max(0, $0.unit.latency)) }
        h.bluetooth = AudioDevices.isBluetooth(route.monitor.id) || AudioDevices.isBluetooth(route.source.id)
        h.heldByOtherApp = devices.contains { AudioDevices.isHeldByOtherApp($0.id) }
        let processor = route.mode == .virtual ? route.processor : nil
        // The callbacks read the chains through this box, so a plug-in added, removed or moved while the
        // audio runs takes effect at the next block without stopping anything (swapChains).
        let box = ChainBox()
        box.before = route.before; box.after = route.after
        chainBox = box
        self.before = route.before
        self.after = route.after
        path = route.mode == .pedal ? "pedal" : route.voice ? "voice" : route.source.id == route.monitor.id ? "duplex" : "ring"
        let left = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
        let mono = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
        scratch = [left, right, mono]
        let meter = sourceMeter

        if route.voice && route.mode != .pedal {
            // Voice mode: one engine with Apple's voice processing. What the app plays
            // goes out through the same engine, so the echo canceller knows what to remove.
            let io = try VoiceIO(automaticLevel: route.voiceAutoLevel)
            let rate = io.sampleRate
            let bypass = DryBypass(flag: flag)
            noise = NoiseChannels(sampleRate: rate, stereo: false)
            startNoise(noise)
            let loadMeter = load
            let outMeter = returnMeter
            let inLog = EnvelopeLog(sampleRate: rate)
            let outLog = EnvelopeLog(sampleRate: rate)
            self.inLog = inLog
            self.outLog = outLog
            io.process = { p, l, r, n, host in
                let began = mach_absolute_time()
                defer { loadMeter.note(start: began, frames: n, sampleRate: rate) }
                inLog.add(p, frames: n, hostTime: host)
                meter.note(p, n); guardian.noteMic(p, n)
                watch.note(p, n)
                loop.record(p, n, host: host)
                AudioRouter.copy(p, gain.pointee, l, r, n)
                rec.dry(l, r, n)
                loop.inject(l, r, n, host: host)
                noise.process(l, r, n)
                bypass.process(l, r, n, sampleRate: rate) {
                    AudioRouter.run(l, r, mono, n, before: box.before, processor: processor, after: box.after)
                }
                loop.recordProcessed(l, n)
                rec.wet(l, r, n)
                AuxRack.shared.process(l, r, n)   // monitor only: after the recorder and Send to DAW
            }
            let finish = self.finish
            io.output = { l, r, n, host in
                finish.process(l, r, n)
                guardian.process(l, r, n, sampleRate: rate)
                stage.process(l, r, n, sampleRate: rate)
                loop.play(l, r, n, host: host)
                outLog.add(l, frames: n, hostTime: host)
                outMeter.note(l, n)
            }
            units = [io]
            inputSampleRate = rate
            rec.configure(dry: rate, wet: rate)
            h.sampleRate = rate
            h.voice = true
            h.hardware = Self.seconds(route.source, input: true) + Self.seconds(route.monitor, input: false)
            h.buffering = Double(VoiceIO.bufferedFrames) / rate
            health = h
            try io.start()
            running = true
            return
        }

        if route.mode != .pedal && route.source.id == route.monitor.id {
            // Same interface in and out: one callback, no buffer in between.
            let io = try DuplexIO(device: route.source)
            noise = NoiseChannels(sampleRate: io.sampleRate, stereo: route.stereo)
            startNoise(noise)
            io.pair = route.monitorPair
            let channel = min(route.sourceChannel, io.inputChannels - 1)
            let partner = route.stereo && channel + 1 < io.inputChannels ? channel + 1 : -1
            let loadMeter = load
            let duplexRate = io.sampleRate
            let bypass = DryBypass(flag: flag)
            let outMeter = returnMeter; let finish = self.finish
            io.process = { buffers, l, r, n, host in
                let began = mach_absolute_time()
                defer { loadMeter.note(start: began, frames: n, sampleRate: duplexRate) }
                guard let p = buffers[channel].mData?.assumingMemoryBound(to: Float.self) else { return }
                meter.note(p, n); guardian.noteMic(p, n)
                watch.note(p, n)
                loop.record(p, n, host: host)
                if partner >= 0, let q = buffers[partner].mData?.assumingMemoryBound(to: Float.self) {
                    meter.note(q, n)
                    watch.note(q, n)
                    AudioRouter.copyStereo(p, q, gain.pointee, gain[1], l, r, n)
                } else {
                    AudioRouter.copy(p, gain.pointee, l, r, n)
                }
                rec.dry(l, r, n)
                loop.inject(l, r, n, host: host)
                noise.process(l, r, n)
                bypass.process(l, r, n, sampleRate: duplexRate) {
                    AudioRouter.run(l, r, mono, n, before: box.before, processor: processor, after: box.after)
                }
                loop.recordProcessed(l, n)
                rec.wet(l, r, n)
                AuxRack.shared.process(l, r, n)   // monitor only: after the recorder and Send to DAW
                finish.process(l, r, n)
                guardian.process(l, r, n, sampleRate: duplexRate)
                stage.process(l, r, n, sampleRate: duplexRate)
                loop.play(l, r, n, host: host)
                outMeter.note(l, n)
            }
            units = [io]
            inputSampleRate = io.sampleRate
            rec.configure(dry: io.sampleRate, wet: io.sampleRate)
            h.sampleRate = io.sampleRate
            h.sameDevice = true
            h.hardware = Self.seconds(route.source, input: true) + Self.seconds(route.source, input: false)
            health = h
            try io.start()
            running = true
            return
        }

        let capture = try AudioCapture(device: route.source)
        noise = NoiseChannels(sampleRate: capture.sampleRate, stereo: route.stereo && route.mode != .pedal)
        startNoise(noise)
        let monitor = try AudioPlayback(device: route.monitor)
        monitor.pair = route.monitorPair
        inputSampleRate = capture.sampleRate
        h.sampleRate = monitor.sampleRate
        let channel = min(route.sourceChannel, capture.channelCount - 1)
        let partner = route.stereo && channel + 1 < capture.channelCount ? channel + 1 : -1
        let target = max(64, route.bufferFrames * 2), smallest = route.bufferFrames + 16
        let loadMeter = load
        let captureRate = capture.sampleRate
        let monitorRate = monitor.sampleRate
        rec.configure(dry: captureRate, wet: captureRate)
        let inLog = EnvelopeLog(sampleRate: capture.sampleRate)
        let outLog = EnvelopeLog(sampleRate: monitor.sampleRate)
        self.inLog = inLog
        self.outLog = outLog
        h.hardware = Self.seconds(route.source, input: true) + Self.seconds(route.monitor, input: false)

        if route.mode != .pedal {
            let ring = AudioRing(inputRate: capture.sampleRate, outputRate: monitor.sampleRate, targetFrames: target, minFrames: smallest)
            ring.adaptive = route.adaptive
            let bypass = DryBypass(flag: flag)
            let afterChainCheck = self.afterChainCheck, outputCheck = self.outputCheck
            capture.onAudio = { buffers, n, host in
                let began = mach_absolute_time()
                guard let p = buffers[channel].mData?.assumingMemoryBound(to: Float.self) else { return }
                inLog.add(p, frames: n, hostTime: host)
                watch.note(p, n)
                loop.record(p, n, host: host)
                meter.note(p, n); guardian.noteMic(p, n)
                if partner >= 0, let q = buffers[partner].mData?.assumingMemoryBound(to: Float.self) {
                    watch.note(q, n)
                    meter.note(q, n)
                    AudioRouter.copyStereo(p, q, gain.pointee, gain[1], left, right, n)
                } else {
                    AudioRouter.copy(p, gain.pointee, left, right, n)
                }
                rec.dry(left, right, n)
                loop.inject(left, right, n, host: host)
                noise.process(left, right, n)
                bypass.process(left, right, n, sampleRate: captureRate) {
                    AudioRouter.run(left, right, mono, n, before: box.before, processor: processor, after: box.after)
                }
                loop.recordProcessed(left, n)
                afterChainCheck.clean(left, right, n)
                rec.wet(left, right, n)
                AuxRack.shared.process(left, right, n)   // monitor only: after the recorder and Send to DAW
                ring.write(left: left, right: right, frames: n)
                loadMeter.note(start: began, frames: n, sampleRate: captureRate)
            }
            let finish = self.finish
            monitor.source = { l, r, n, host in
                ring.read(left: l, right: r, frames: n)
                outputCheck.clean(l, r, n)
                finish.process(l, r, n)
                guardian.process(l, r, n, sampleRate: monitorRate)
                stage.process(l, r, n, sampleRate: monitorRate)
                loop.play(l, r, n, host: host)
                outLog.add(l, frames: n, hostTime: host)
            }
            sourceRing = ring
            rings = [ring]
            h.converting = ring.converting
            units = [capture, monitor]
        } else {
            let toPedal = try AudioPlayback(device: route.pedal)
            let fromPedal = try AudioCapture(device: route.pedal)
            let sendRing = AudioRing(inputRate: capture.sampleRate, outputRate: toPedal.sampleRate, targetFrames: target, minFrames: smallest)
            let backRing = AudioRing(inputRate: fromPedal.sampleRate, outputRate: monitor.sampleRate, targetFrames: target, minFrames: smallest)
            sendRing.adaptive = route.adaptive
            backRing.adaptive = route.adaptive
            let backLog = EnvelopeLog(sampleRate: fromPedal.sampleRate)
            let backRate = fromPedal.sampleRate
            rec.configure(dry: captureRate, wet: backRate)
            let sendBypass = DryBypass(flag: flag), backBypass = DryBypass(flag: flag)
            self.backLog = backLog
            let backL = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
            let backR = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
            scratch += [backL, backR]
            capture.onAudio = { buffers, n, host in
                let began = mach_absolute_time()
                guard let p = buffers[channel].mData?.assumingMemoryBound(to: Float.self) else { return }
                inLog.add(p, frames: n, hostTime: host)
                watch.note(p, n)
                loop.record(p, n, host: host)
                meter.note(p, n)
                AudioRouter.copy(p, gain.pointee, left, right, n)
                rec.dry(left, right, n)
                noise.process(left, right, n)
                sendBypass.process(left, right, n, sampleRate: captureRate) {
                    AudioRouter.run(left, right, mono, n, before: box.before, processor: nil, after: nil)
                }
                sendRing.write(left: left, right: right, frames: n)
                loadMeter.note(start: began, frames: n, sampleRate: captureRate)
            }
            toPedal.source = { l, r, n, _ in sendRing.read(left: l, right: r, frames: n) }
            let l = min(route.returnPair * 2, fromPedal.channelCount - 1)
            let r = min(l + 1, fromPedal.channelCount - 1)
            fromPedal.onAudio = { buffers, n, host in
                guard let pl = buffers[l].mData?.assumingMemoryBound(to: Float.self),
                      let pr = buffers[r].mData?.assumingMemoryBound(to: Float.self) else { return }
                let began = mach_absolute_time()
                backLog.add(pl, frames: n, hostTime: host)
                memcpy(backL, pl, n * 4)
                memcpy(backR, pr, n * 4)
                backBypass.process(backL, backR, n, sampleRate: backRate) {
                    AudioRouter.run(backL, backR, mono, n, before: nil, processor: nil, after: box.after)
                }
                rec.wet(backL, backR, n)
                AuxRack.shared.process(backL, backR, n)   // monitor only: after the recorder and Send to DAW
                backRing.write(left: backL, right: backR, frames: n)
                loadMeter.note(start: began, frames: n, sampleRate: backRate)
            }
            let finish = self.finish
            monitor.source = { l, r, n, host in
                backRing.read(left: l, right: r, frames: n)
                finish.process(l, r, n)
                guardian.process(l, r, n, sampleRate: monitorRate)
                stage.process(l, r, n, sampleRate: monitorRate)
                loop.play(l, r, n, host: host)
                outLog.add(l, frames: n, hostTime: host)
            }
            sourceRing = sendRing
            returnRing = backRing
            rings = [sendRing, backRing]
            h.converting = sendRing.converting || backRing.converting
            h.hardware += Self.seconds(route.pedal, input: false) + Self.seconds(route.pedal, input: true)
            units = [capture, toPedal, fromPedal, monitor]
            try fromPedal.start()
            try toPedal.start()
        }
        health = h
        try capture.start()
        try monitor.start()
        running = true
    }

    func stop() {
        for unit in units {
            (unit as? AudioCapture)?.stop()
            (unit as? AudioPlayback)?.stop()
            (unit as? DuplexIO)?.stop()
            (unit as? VoiceIO)?.stop()
        }
        // Nothing of a stopped path is freed until its last in-flight audio block has certainly
        // finished: a mic block finishing after stop wrote into freed buffers that the next start had
        // reused for the hand-off buffer — one side came out as garbage (+8…+311 dB) after restarts.
        let graveyard: [AnyObject] = units + rings
        let freed = scratch
        if !graveyard.isEmpty || !freed.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                withExtendedLifetime(graveyard) {}
                for p in freed { p.deallocate() }
            }
        }
        units = []
        rings = []
        sourceRing = nil
        returnRing = nil
        inLog = nil
        backLog = nil
        outLog = nil
        scratch = []
        running = false
        before = nil; after = nil; path = ""; noise = nil; chainBox = nil
    }

    /// What the running audio uses: its path ("voice", "duplex", "ring", "pedal") and plug-in chains.
    private(set) var path = ""
    private(set) var before: PluginChain?
    private(set) var after: PluginChain?
    private var chainBox: ChainBox?
    /// Chains swapped out stay alive a moment, so a block that started with them finishes safely.
    private var retired: [PluginChain] = []

    /// The hand-off buffer's state, for tests: dropouts, skips, target size.
    /// Voice mode: times its engine was started again after macOS reconfigured it.
    var voiceRestarts: Int { units.compactMap { $0 as? VoiceIO }.first?.configurationRestarts ?? 0 }

    func ringStats() -> String {
        guard let r = sourceRing else { return "no ring" }
        let st = r.takeStats()
        return "ring: \(st.underruns) dropouts, \(st.drops) skips, target \(st.target)"
    }

    /// Puts new chains into the running audio, at the next block. Returns false when no audio runs.
    @discardableResult
    func swapChains(before newBefore: PluginChain?, after newAfter: PluginChain?) -> Bool {
        guard running, let box = chainBox else { return false }
        retired += [before, after].compactMap { $0 }
        box.before = newBefore; box.after = newAfter
        before = newBefore; after = newAfter
        let old = retired
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.retired.removeAll { r in old.contains { $0 === r } }
        }
        return true
    }

    /// Peak levels since the last call: (source, pedal return).
    /// (mic as it arrives, sound going to your ears or into the pedal's return).
    func levels() -> (Float, Float) {
        let mic = sourceMeter.take()
        let sent = sourceRing?.takePeak() ?? 0
        let back = returnRing?.takePeak() ?? 0
        return (mic, returnRing != nil ? back : max(sent, returnMeter.take()))
    }

    /// Facts about the mic path, for the automatic mic report.
    func micReport() -> [String: Any] {
        var r: [String: Any] = ["running": running, "rawPeak": Double(inputWatch.sessionPeak)]
        for unit in units {
            if let c = unit as? AudioCapture {
                r["captureCallbacks"] = c.callbacks
                r["captureRenderErrors"] = c.renderErrors
                r["captureLastStatus"] = Int(c.lastStatus)
                r["captureFrames"] = c.lastFrames
                r["captureRate"] = c.sampleRate
                r["captureChannels"] = c.channelCount
                break
            }
            if unit is DuplexIO { r["path"] = "duplex" }
        }
        return r
    }

    /// Current state, with the buffered delay averaged since the last call.
    func currentHealth() -> AudioHealth {
        var h = health
        if let noise = noise, noise.latencyFrames > 0 {
            let seconds = Double(noise.latencyFrames) / noise.left.sampleRate
            h.plugins += seconds
            h.pluginDelays.append((name: "Noise removal", seconds: seconds))
        }
        var buffering = 0.0
        for ring in rings {
            let s = ring.takeStats()
            buffering += s.delay
            h.underruns += s.underruns
            h.drops += s.drops
        }
        h.buffering = buffering
        (h.dspLoad, h.dspPeak) = load.take()
        return h
    }

    /// Stores what was measured from the sound and, when the delay is higher
    /// than the hardware needs, lowers the buffers between devices.
    func apply(measured: Double?, pedalRoundTrip: Double?, adjust: Bool) {
        if let measured = measured { health.measured = measured }
        if let trip = pedalRoundTrip { health.pedalRoundTrip = trip }
        guard adjust, let measured = measured, !health.sameDevice else { return }
        // The hardware estimate already includes every device's buffer and
        // converters; anything well beyond it is audio waiting between devices.
        if measured > health.hardware + health.plugins + 0.010 { for ring in rings { ring.tighten() } }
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

    /// Plays into the VE-22 and records its return. `makeSignal` receives the sample rate.
    convenience init(pedal: AudioDevice, returnPair: Int, makeSignal: (Double) -> [Float]) throws {
        try self.init(output: pedal, input: pedal, inputChannel: returnPair * 2, makeSignal: makeSignal)
    }

    /// Plays from one device and records another, for latency tests.
    init(output: AudioDevice, outputPair: Int = 0, input inputDevice: AudioDevice, inputChannel: Int, makeSignal: (Double) -> [Float]) throws {
        let out = try AudioPlayback(device: output)
        out.pair = outputPair
        let input = try AudioCapture(device: inputDevice)
        guard abs(out.sampleRate - input.sampleRate) < 1 else {
            throw AudioError("\(inputDevice.name) and \(output.name) run at different sample rates (\(Int(input.sampleRate)) and \(Int(out.sampleRate)) Hz). Choose one sample rate for both on the Audio page.")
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
        let channel = min(inputChannel, input.channelCount - 1)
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


extension OutputFinish {
    /// `--outputtest`: the mono-sum check, a centered mono voice and the width reading.
    static func selfTest() {
        func line(_ check: String, _ pass: Bool, _ detail: String) {
            let d: [String: Any] = ["output": check, "pass": pass, "detail": detail]
            if let data = try? JSONSerialization.data(withJSONObject: d), let s = String(data: data, encoding: .utf8) { print(s) }
        }
        let n = 512
        let l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { l.deallocate(); r.deallocate() }
        // A mono voice copied to both sides: centered, no width, unchanged by the mono check.
        let f = OutputFinish()
        for i in 0..<n { let v = Float(sin(Double(i) * 0.05)) * 0.5; l[i] = v; r[i] = v }
        f.process(l, r, n)
        let w = f.takeWidth()
        line("mono voice is centered", w <= -100, String(format: "side %.0f dB under the middle", -w))
        // A wide effect (left only): the mono check gives both ears (L+R)/2.
        f.monoSum = true
        for i in 0..<n { l[i] = 0.8; r[i] = 0 }
        f.process(l, r, n)
        line("mono check sums L+R to both sides", l[0] == 0.4 && r[0] == 0.4 && l[n - 1] == r[n - 1], String(format: "L %.2f, R %.2f (from L 0.80, R 0.00)", l[0], r[0]))
        let wide = f.takeWidth()
        line("width reading sees a one-sided signal", abs(wide) < 0.01, String(format: "side %.1f dB against the middle", wide))
        // Opposite sides cancel when summed (out of phase): the check must show it, not hide it.
        for i in 0..<n { l[i] = 0.5; r[i] = -0.5 }
        f.process(l, r, n)
        line("out-of-phase sides cancel in mono (as on a mono PA)", l[0] == 0 && r[0] == 0, String(format: "L %.2f, R %.2f", l[0], r[0]))
    }
}


/// The plug-in chains the running audio uses; replaced while it runs (AudioRouter.swapChains).
final class ChainBox {
    var before: PluginChain?
    var after: PluginChain?
}
