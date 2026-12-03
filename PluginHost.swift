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
        let hostable = items.filter { $0.plugin.format == .au }
        guard !hostable.isEmpty else { completion(nil, []); return }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else { completion(nil, ["Unsupported sample rate"]); return }
        var loaded = [Slot?](repeating: nil, count: hostable.count)
        var problems: [String] = []
        let group = DispatchGroup()
        for (index, item) in hostable.enumerated() {
            guard let description = AUScanner.description(item.plugin) else { continue }
            group.enter()
            AUAudioUnit.instantiate(with: description, options: []) { unit, error in
                DispatchQueue.main.async {
                    defer { group.leave() }
                    guard let unit = unit else {
                        problems.append("\(item.plugin.name): \(error?.localizedDescription ?? "couldn't load")")
                        return
                    }
                    do {
                        if unit.inputBusses.count > 0 { try unit.inputBusses[0].setFormat(format) }
                        if unit.outputBusses.count > 0 { try unit.outputBusses[0].setFormat(format) }
                        unit.maximumFramesToRender = 4096
                        if let state = item.state,
                           let dict = try? PropertyListSerialization.propertyList(from: state, format: nil) as? [String: Any] {
                            unit.fullState = dict
                        }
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

enum PluginWindows {
    static var open: [UUID: NSWindow] = [:]

    static func show(_ slot: PluginChain.Slot) {
        if let window = open[slot.item.id] { window.makeKeyAndOrderFront(nil); return }
        slot.unit.requestViewController { controller in
            DispatchQueue.main.async {
                let content: NSViewController
                if let controller = controller {
                    content = controller
                } else {
                    content = NSHostingController(rootView: GenericPluginView(name: slot.item.plugin.name,
                                                                              parameters: slot.unit.parameterTree?.allParameters ?? []))
                }
                let window = NSWindow(contentViewController: content)
                window.title = "\(slot.item.plugin.name) — \(slot.item.plugin.vendor)"
                window.isReleasedWhenClosed = false
                window.makeKeyAndOrderFront(nil)
                open[slot.item.id] = window
            }
        }
    }

    static func closeAll() {
        for window in open.values { window.close() }
        open = [:]
    }
}
