import Foundation
import CoreAudio

// Hardware the Mac can see: devices coming and going, and the controls an audio
// interface exposes to the Mac (+48V phantom power, phase, high-pass, input source,
// preamp gain). Only controls the device really publishes through Core Audio are
// listed; most class-compliant interfaces publish none, and their phantom power and
// gain are set on the hardware itself.

/// Calls `onChange` (on the main queue, at most every 0.3 s) when a device is plugged in or
/// out, dies, or a device in use changes its sample rate.
final class DeviceWatch {
    enum Change { case devices, rate(AudioDeviceID) }
    var onChange: ((Change) -> Void)?

    private struct Listener {
        let object: AudioObjectID
        var address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }
    private var system: Listener?
    private var perDevice: [Listener] = []
    private var pending: DispatchWorkItem?
    private var pendingRates = Set<AudioDeviceID>()
    private var pendingDevices = false

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// Starts watching the system's device list.
    func start() {
        guard system == nil else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.schedule(devices: true, rate: nil) }
        var l = Listener(object: AudioObjectID(kAudioObjectSystemObject), address: Self.address(kAudioHardwarePropertyDevices), block: block)
        if AudioObjectAddPropertyListenerBlock(l.object, &l.address, DispatchQueue.main, block) == noErr { system = l }
    }

    /// Watches these devices for dying and for sample-rate changes (replaces the previous set).
    func watch(_ ids: [AudioDeviceID]) {
        for var l in perDevice { AudioObjectRemovePropertyListenerBlock(l.object, &l.address, DispatchQueue.main, l.block) }
        perDevice = []
        for id in Set(ids) where id != 0 {
            for (selector, isRate) in [(kAudioDevicePropertyDeviceIsAlive, false), (kAudioDevicePropertyNominalSampleRate, true)] {
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    self?.schedule(devices: !isRate, rate: isRate ? id : nil)
                }
                var l = Listener(object: id, address: Self.address(selector), block: block)
                if AudioObjectAddPropertyListenerBlock(id, &l.address, DispatchQueue.main, block) == noErr { perDevice.append(l) }
            }
        }
    }

    func stop() {
        pending?.cancel()
        pending = nil
        pendingRates.removeAll()
        pendingDevices = false
        watch([])
        if var l = system { AudioObjectRemovePropertyListenerBlock(l.object, &l.address, DispatchQueue.main, l.block) }
        system = nil
    }

    deinit { stop() }

    private func schedule(devices: Bool, rate: AudioDeviceID?) {
        if devices { pendingDevices = true }
        if let r = rate { pendingRates.insert(r) }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.system != nil else { return }
            let d = self.pendingDevices, rates = self.pendingRates
            self.pendingDevices = false; self.pendingRates = []
            if d { self.onChange?(.devices) }
            for r in rates { self.onChange?(.rate(r)) }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// False once a device has been unplugged (its id may linger in the list for a moment).
    static func isAlive(_ id: AudioDeviceID) -> Bool {
        var addr = address(kAudioDevicePropertyDeviceIsAlive)
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return false }
        return value != 0
    }

    /// How the device is connected (USB, Thunderbolt, Bluetooth, built-in, aggregate, virtual…).
    static func transport(_ id: AudioDeviceID) -> String {
        var addr = address(kAudioDevicePropertyTransportType)
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return "Unknown" }
        switch value {
        case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        case kAudioDeviceTransportTypeFireWire: return "FireWire"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeAggregate: return "Aggregate"
        case kAudioDeviceTransportTypeVirtual: return "Virtual"
        case kAudioDeviceTransportTypeAVB: return "AVB"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "HDMI/DisplayPort"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypePCI: return "PCI"
        default: return "Other"
        }
    }
}

/// One control an audio device publishes to the Mac.
struct HardwareControl: Identifiable, Hashable {
    enum Kind: String {
        case phantom = "+48V phantom power"
        case phase = "Phase invert"
        case highPass = "High-pass filter"
        case clipLight = "Clip light"
        case source = "Input source"
        case gain = "Input level (on the device)"
    }
    let id: AudioObjectID
    let kind: Kind
    let input: Bool
    /// 0 = the whole device, otherwise the channel number (1-based).
    let channel: UInt32
    let settable: Bool
    /// Boolean controls.
    var isOn: Bool?
    /// Selector controls: item ids with names, and the current one.
    var choices: [(id: UInt32, name: String)] = []
    var selected: UInt32?
    /// Level controls, in dB.
    var dB: Double?
    var range: ClosedRange<Double>?

    var label: String { channel == 0 ? kind.rawValue : "\(kind.rawValue) · ch \(channel)" }

    static func == (a: HardwareControl, b: HardwareControl) -> Bool {
        a.id == b.id && a.isOn == b.isOn && a.selected == b.selected && a.dB == b.dB
    }
    func hash(into h: inout Hasher) { h.combine(id) }
}

enum HardwareControls {
    private static func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }
    // Core Audio control classes, by their four-letter codes (AudioHardwareBase.h).
    private static let classes: [UInt32: HardwareControl.Kind] = [
        fourCC("phan"): .phantom, fourCC("phsi"): .phase, fourCC("hipf"): .highPass,
        fourCC("clip"): .clipLight, fourCC("dsrc"): .source, fourCC("vlme"): .gain,
    ]

    private static func get<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(object, &addr) else { return nil }
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func settable(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var s: DarwinBoolean = false
        return AudioObjectIsPropertySettable(object, &addr, &s) == noErr && s.boolValue
    }

    /// The input-side controls the device publishes (output-side ones too with `outputs`).
    static func list(_ device: AudioDeviceID, outputs: Bool = false) -> [HardwareControl] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyOwnedObjects, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard device != 0, AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        var found: [HardwareControl] = []
        for object in ids {
            guard let cls: UInt32 = get(object, kAudioObjectPropertyClass, UInt32(0)), let kind = classes[cls] else { continue }
            let scope: UInt32 = get(object, kAudioControlPropertyScope, UInt32(0)) ?? 0
            let input = scope == kAudioObjectPropertyScopeInput
            guard input || (outputs && scope == kAudioObjectPropertyScopeOutput) || (kind == .phantom && scope == kAudioObjectPropertyScopeGlobal) else { continue }
            let element: UInt32 = get(object, kAudioControlPropertyElement, UInt32(0)) ?? 0
            switch kind {
            case .phantom, .phase, .highPass, .clipLight:
                let v: UInt32? = get(object, kAudioBooleanControlPropertyValue, UInt32(0))
                found.append(HardwareControl(id: object, kind: kind, input: input || scope == kAudioObjectPropertyScopeGlobal, channel: element,
                                             settable: kind != .clipLight && settable(object, kAudioBooleanControlPropertyValue), isOn: v.map { $0 != 0 }))
            case .source:
                var c = HardwareControl(id: object, kind: kind, input: input, channel: element,
                                        settable: settable(object, kAudioSelectorControlPropertyCurrentItem))
                c.selected = get(object, kAudioSelectorControlPropertyCurrentItem, UInt32(0))
                c.choices = items(object)
                found.append(c)
            case .gain:
                var c = HardwareControl(id: object, kind: kind, input: input, channel: element,
                                        settable: settable(object, kAudioLevelControlPropertyDecibelValue))
                c.dB = get(object, kAudioLevelControlPropertyDecibelValue, Float32(0)).map { Double($0) }
                if let r: AudioValueRange = get(object, kAudioLevelControlPropertyDecibelRange, AudioValueRange()), r.mMaximum > r.mMinimum {
                    c.range = r.mMinimum...r.mMaximum
                }
                found.append(c)
            }
        }
        return found.sorted { ($0.kind.rawValue, $0.channel) < ($1.kind.rawValue, $1.channel) }
    }

    private static func items(_ object: AudioObjectID) -> [(id: UInt32, name: String)] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioSelectorControlPropertyAvailableItems, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [UInt32](repeating: 0, count: Int(size) / 4)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.map { item in
            var nameAddr = AudioObjectPropertyAddress(mSelector: kAudioSelectorControlPropertyItemName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var key = item
            var name: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let status = withUnsafeMutablePointer(to: &name) { p in
                AudioObjectGetPropertyData(object, &nameAddr, UInt32(MemoryLayout<UInt32>.size), &key, &nameSize, p)
            }
            let text = status == noErr ? (name?.takeRetainedValue() as String?) : nil
            return (id: item, name: text ?? "Item \(item)")
        }
    }

    @discardableResult
    static func set(_ control: HardwareControl, on: Bool) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioBooleanControlPropertyValue, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = UInt32(on ? 1 : 0)
        return AudioObjectSetPropertyData(control.id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    @discardableResult
    static func select(_ control: HardwareControl, item: UInt32) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioSelectorControlPropertyCurrentItem, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = item
        return AudioObjectSetPropertyData(control.id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    @discardableResult
    static func setGain(_ control: HardwareControl, dB: Double) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioLevelControlPropertyDecibelValue, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = Float32(control.range.map { min($0.upperBound, max($0.lowerBound, dB)) } ?? dB)
        return AudioObjectSetPropertyData(control.id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
    }
}
