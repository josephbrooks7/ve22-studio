import Foundation
import AVFoundation
import AudioToolbox
import CoreAudioKit
import AppKit
import SwiftUI
import os

// Running Audio Unit plug-ins in the live audio path.

enum AUScanner {
    /// Every installed effect Audio Unit: .component bundles and AUv3 extensions.
    static func scan() -> [VE22Plugin] {
        let manager = AVAudioUnitComponentManager.shared()
        var result: [VE22Plugin] = []
        for type in [kAudioUnitType_Effect, kAudioUnitType_MusicEffect] {
            let any = AudioComponentDescription(componentType: type, componentSubType: 0, componentManufacturer: 0,
                                                componentFlags: 0, componentFlagsMask: 0)
            for c in manager.components(matching: any) {
                let d = c.audioComponentDescription
                result.append(VE22Plugin(format: .au, name: c.name, vendor: c.manufacturerName, version: c.versionString,
                                         category: c.allTagNames.first ?? c.typeName, path: nil,
                                         auType: d.componentType, auSubtype: d.componentSubType,
                                         auManufacturer: d.componentManufacturer, hostable: true))
            }
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Most VST3 plug-ins on a Mac also install an Audio Unit of the same
    /// plug-in. Links each VST3 to that Audio Unit so it can run in the chain.
    static func linkTwins(_ list: [VE22Plugin]) -> [VE22Plugin] {
        func clean(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        func key(_ p: VE22Plugin) -> String {
            let v = clean(p.vendor), n = clean(p.name)
            return !v.isEmpty && n.hasPrefix(v) && n.count > v.count ? String(n.dropFirst(v.count)) : n
        }
        func sameVendor(_ a: String, _ b: String) -> Bool {
            let x = clean(a), y = clean(b)
            return x.isEmpty || y.isEmpty || x.hasPrefix(y) || y.hasPrefix(x)
        }
        let aus = list.filter { $0.format == .au }
        return list.map { p in
            guard p.format == .vst3, p.auType == nil,
                  let twin = aus.first(where: { key($0) == key(p) && sameVendor($0.vendor, p.vendor) }) else { return p }
            var linked = p
            linked.auType = twin.auType
            linked.auSubtype = twin.auSubtype
            linked.auManufacturer = twin.auManufacturer
            linked.hostable = true
            return linked
        }
    }

    static func description(_ p: VE22Plugin) -> AudioComponentDescription? {
        guard let t = p.auType, let s = p.auSubtype, let m = p.auManufacturer else { return nil }
        return AudioComponentDescription(componentType: t, componentSubType: s, componentManufacturer: m,
                                         componentFlags: 0, componentFlagsMask: 0)
    }
}

/// A row of loaded plug-ins processing stereo audio in place.
final class PluginChain {
    final class Slot {
        let item: VE22ChainItem
        let unit: AUAudioUnit
        let render: AURenderBlock
        let input: AVAudioPCMBuffer
        let output: AVAudioPCMBuffer
        var pull: AURenderPullInputBlock?
        var bypassed: Bool
        /// Average share of real time this plug-in takes (1 = all of it).
        var cost = 0.0

        init(item: VE22ChainItem, unit: AUAudioUnit, format: AVAudioFormat) {
            self.item = item
            self.unit = unit
            render = unit.renderBlock
            input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
            output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
            bypassed = item.bypassed
            let source = input
            pull = { _, _, frameCount, _, inputData in
                let list = UnsafeMutableAudioBufferListPointer(inputData)
                let n = Int(frameCount)
                guard let channels = source.floatChannelData else { return noErr }
                for i in 0..<min(list.count, 2) {
                    if let data = list[i].mData {
                        memcpy(data, channels[i], n * 4)
                    } else {
                        list[i].mData = UnsafeMutableRawPointer(channels[i])
                    }
                    list[i].mDataByteSize = UInt32(n * 4)
                }
                return noErr
            }
        }
    }

    static let nanosPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom)
    }()
    let sampleRate: Double
    private(set) var slots: [Slot]
    private var sampleTime: Double = 0

    private init(sampleRate: Double, slots: [Slot]) {
        self.sampleRate = sampleRate
        self.slots = slots
    }

    /// Loads the plug-ins in order. Calls back on the main thread with the
    /// chain and a message for each plug-in that couldn't load.
    static func make(_ items: [VE22ChainItem], sampleRate: Double, completion: @escaping (PluginChain?, [String]) -> Void) {
        let hostable = items.filter { AUScanner.description($0.plugin) != nil }
        guard !hostable.isEmpty else { completion(nil, []); return }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else { completion(nil, ["Unsupported sample rate"]); return }
        var loaded = [Slot?](repeating: nil, count: hostable.count)
        var problems: [String] = []
        let group = DispatchGroup()
        for (index, item) in hostable.enumerated() {
            group.enter()
            PluginEditors.unit(for: item) { unit, error in
                DispatchQueue.main.async {
                    defer { group.leave() }
                    guard let unit = unit else {
                        problems.append("\(item.plugin.name): \(error ?? "couldn't load")")
                        return
                    }
                    do {
                        if unit.renderResourcesAllocated { unit.deallocateRenderResources() }
                        if unit.inputBusses.count > 0 { try unit.inputBusses[0].setFormat(format) }
                        if unit.outputBusses.count > 0 { try unit.outputBusses[0].setFormat(format) }
                        unit.maximumFramesToRender = 4096
                        try unit.allocateRenderResources()
                        loaded[index] = Slot(item: item, unit: unit, format: format)
                    } catch {
                        problems.append("\(item.plugin.name) needs a different audio format: \(error.localizedDescription)")
                    }
                }
            }
        }
        group.notify(queue: .main) {
            let slots = loaded.compactMap { $0 }
            completion(slots.isEmpty ? nil : PluginChain(sampleRate: sampleRate, slots: slots), problems)
        }
    }

    /// Runs every slot on stereo audio, in place. Audio thread.
    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        let n = min(frames, 4096)
        for slot in slots where !slot.bypassed {
            let began = mach_absolute_time()
            defer {
                let used = Double(mach_absolute_time() &- began) * PluginChain.nanosPerTick / 1e9
                slot.cost = slot.cost * 0.95 + used / (Double(n) / sampleRate) * 0.05
            }
            guard let inChannels = slot.input.floatChannelData, let outChannels = slot.output.floatChannelData else { continue }
            memcpy(inChannels[0], left, n * 4)
            memcpy(inChannels[1], right, n * 4)
            let list = UnsafeMutableAudioBufferListPointer(slot.output.mutableAudioBufferList)
            for i in 0..<min(list.count, 2) {
                list[i].mData = UnsafeMutableRawPointer(outChannels[i])
                list[i].mDataByteSize = UInt32(n * 4)
            }
            var flags = AudioUnitRenderActionFlags(rawValue: 0)
            var time = AudioTimeStamp()
            time.mSampleTime = sampleTime
            time.mFlags = .sampleTimeValid
            let status = slot.render(&flags, &time, AUAudioFrameCount(n), 0, slot.output.mutableAudioBufferList, slot.pull)
            guard status == noErr else { continue }
            if list.count > 0, let l = list[0].mData { memcpy(left, l, n * 4) }
            if list.count > 1, let r = list[1].mData { memcpy(right, r, n * 4) } else if list.count > 0, let l = list[0].mData { memcpy(right, l, n * 4) }
        }
        sampleTime += Double(n)
    }

    /// Each plug-in's current settings, for saving.
    func states() -> [UUID: Data] {
        var result: [UUID: Data] = [:]
        for slot in slots {
            if let state = slot.unit.fullState,
               let data = try? PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0) {
                result[slot.item.id] = data
            }
        }
        return result
    }

    func slot(for id: UUID) -> Slot? { slots.first { $0.item.id == id } }

    /// Delay the plug-ins add (look-ahead), in seconds, not counting bypassed ones.
    var latency: Double { slots.filter { !$0.bypassed }.reduce(0) { $0 + max(0, $1.unit.latency) } }

    func shutdown() {
        for slot in slots { slot.unit.deallocateRenderResources() }
    }
}

/// Sliders for every parameter of a plug-in that has no window of its own.
struct GenericPluginView: View {
    let name: String
    let parameters: [AUParameter]
    @State private var values: [AUParameterAddress: Float] = [:]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(name).font(.headline)
                if parameters.isEmpty { Text("This plug-in has no adjustable parameters.").foregroundColor(.secondary) }
                ForEach(parameters, id: \.address) { p in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(p.displayName)  \(String(format: "%.2f", values[p.address] ?? p.value)) \(p.unitName ?? "")").font(.caption)
                        Slider(value: Binding(get: { values[p.address] ?? p.value },
                                              set: { p.value = $0; values[p.address] = $0 }),
                               in: p.minValue...max(p.minValue + 0.0001, p.maxValue))
                    }
                }
            }.padding(16)
        }
        .frame(minWidth: 380, minHeight: 300)
    }
}

/// One loaded copy of each plug-in in the chain, shared by its editor window
/// and the live audio, so a plug-in can be opened and edited before any
/// audio is running and keeps its settings when audio starts.
enum PluginEditors {
    static var units: [UUID: AUAudioUnit] = [:]

    static func unit(for item: VE22ChainItem, completion: @escaping (AUAudioUnit?, String?) -> Void) {
        if let unit = units[item.id] { completion(unit, nil); return }
        guard let description = AUScanner.description(item.plugin) else {
            completion(nil, "this VST3 has no Audio Unit version installed, so it can't run yet")
            return
        }
        AUAudioUnit.instantiate(with: description, options: []) { unit, error in
            DispatchQueue.main.async {
                guard let unit = unit else { completion(nil, error?.localizedDescription ?? "couldn't load"); return }
                if let state = item.state,
                   let dict = try? PropertyListSerialization.propertyList(from: state, format: nil) as? [String: Any] {
                    unit.fullState = dict
                }
                units[item.id] = unit
                completion(unit, nil)
            }
        }
    }

    /// The settings of every loaded plug-in, for saving.
    static func states() -> [UUID: Data] {
        var result: [UUID: Data] = [:]
        for (id, unit) in units {
            if let state = unit.fullState,
               let data = try? PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0) {
                result[id] = data
            }
        }
        return result
    }

    static func forget(_ id: UUID) {
        PluginWindows.open[id]?.close()
        PluginWindows.open[id] = nil
        if let unit = units[id], unit.renderResourcesAllocated { unit.deallocateRenderResources() }
        units[id] = nil
    }

    static func forgetAll() {
        for id in Array(units.keys) { forget(id) }
    }
}

enum PluginWindows {
    static var open: [UUID: NSWindow] = [:]

    static func show(_ slot: PluginChain.Slot) { show(item: slot.item, unit: slot.unit) }

    /// Opens the plug-in's own window, loading it first if needed. No audio required.
    static func present(_ item: VE22ChainItem, failed: @escaping (String) -> Void) {
        if let window = open[item.id] { window.makeKeyAndOrderFront(nil); return }
        PluginEditors.unit(for: item) { unit, error in
            guard let unit = unit else { failed("\(item.plugin.name): \(error ?? "couldn't load")"); return }
            show(item: item, unit: unit)
        }
    }

    static func show(item: VE22ChainItem, unit: AUAudioUnit) {
        if let window = open[item.id] { window.makeKeyAndOrderFront(nil); return }
        unit.requestViewController { controller in
            DispatchQueue.main.async {
                let content: NSViewController
                if let controller = controller {
                    content = controller
                } else {
                    content = NSHostingController(rootView: GenericPluginView(name: item.plugin.name,
                                                                              parameters: unit.parameterTree?.allParameters ?? []))
                }
                let window = NSWindow(contentViewController: content)
                window.title = "\(item.plugin.name) — \(item.plugin.vendor)"
                window.isReleasedWhenClosed = false
                window.makeKeyAndOrderFront(nil)
                open[item.id] = window
                // Keep the plug-in's settings when its window closes.
                var token: NSObjectProtocol?
                token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                    Studio.shared.captureChainStates()
                    open[item.id] = nil
                    if let token = token { NotificationCenter.default.removeObserver(token) }
                }
            }
        }
    }

    static func closeAll() {
        for window in open.values { window.close() }
        open = [:]
    }
}
