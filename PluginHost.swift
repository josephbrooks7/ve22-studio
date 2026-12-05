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

    /// Instruments and generators installed as Audio Units, by name (cleaned for matching).
    static func instrumentNames() -> [String] {
        var names: [String] = []
        for type in [kAudioUnitType_MusicDevice, kAudioUnitType_Generator] {
            let any = AudioComponentDescription(componentType: type, componentSubType: 0, componentManufacturer: 0,
                                                componentFlags: 0, componentFlagsMask: 0)
            // Both "One" and "FabFilter One": VST3 names often include the maker.
            for c in AVAudioUnitComponentManager.shared().components(matching: any) {
                names.append(matchName(c.name))
                names.append(matchName(c.manufacturerName + c.name))
            }
        }
        return names.filter { !$0.isEmpty }
    }

    /// A plug-in name reduced for matching across formats: letters and digits only,
    /// without Universal Audio's "uaudio"/"uadx"/"uad" prefixes.
    static func matchName(_ s: String) -> String {
        var n = s.lowercased().filter { $0.isLetter || $0.isNumber }
        for prefix in ["uaudio", "uadx", "uad"] where n.hasPrefix(prefix) && n.count > prefix.count + 3 { n = String(n.dropFirst(prefix.count)); break }
        return n
    }

    /// Leaves out instruments: they make sound from MIDI and can't process a voice.
    /// Audio Units are only scanned as effects; a VST3 is an instrument when its
    /// category says so or it matches an installed Audio Unit instrument by name.
    static func withoutInstruments(_ list: [VE22Plugin], instruments: [String] = instrumentNames()) -> (kept: [VE22Plugin], dropped: [VE22Plugin]) {
        func isInstrument(_ p: VE22Plugin) -> Bool {
            if p.format == .au { return ![kAudioUnitType_Effect, kAudioUnitType_MusicEffect].contains(p.auType ?? kAudioUnitType_Effect) }
            if p.category.localizedCaseInsensitiveContains("instrument") { return true }
            // A VST3 that runs as an Audio Unit effect isn't an instrument.
            if p.auType != nil { return false }
            let n = matchName(p.name)
            guard n.count >= 4 else { return false }
            return instruments.contains { $0 == n || $0.contains(n) || ($0.count >= 4 && n.contains($0)) }
        }
        var kept: [VE22Plugin] = [], dropped: [VE22Plugin] = []
        for p in list { if isInstrument(p) { dropped.append(p) } else { kept.append(p) } }
        return (kept, dropped)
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
        /// Result of the last render, and how many renders failed (audio passes through untouched then).
        var lastStatus: OSStatus = noErr
        var failedRenders = 0
        /// Render calls so far, and the loudest input sample since the app last looked (audio
        /// reaching this slot): the tile's activity dot and the chain log read these.
        var renders = 0
        var inputPeak: Float = 0
        /// Why the app (not the user) bypassed it: Low Latency Mode, CPU protection.
        var bypassReason: String?
        /// The plug-in's own low-latency switches that Low delay turned on ("Latency Removal"); empty
        /// when it has none (its delay is built in, like GW MixCentric's 82 ms look-ahead).
        var lowDelaySet: [String] = []
        /// How much of the plug-in's output is heard (0 bypassed … 1 on); it glides over
        /// 10 ms when `bypassed` changes, so switching a plug-in off mid-note doesn't click.
        var mix: Float = -1
        /// Jumps straight to the current bypass setting (before a fresh render).
        func snap() { mix = bypassed ? 0 : 1 }

        init(item: VE22ChainItem, unit: AUAudioUnit, format: AVAudioFormat, outputFormat: AVAudioFormat? = nil) {
            self.item = item
            self.unit = unit
            render = unit.renderBlock
            input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
            output = AVAudioPCMBuffer(pcmFormat: outputFormat ?? format, frameCapacity: 4096)!
            bypassed = item.bypassed
            let source = input
            pull = { [unowned self] _, _, frameCount, _, inputData in
                let list = UnsafeMutableAudioBufferListPointer(inputData)
                let n = min(Int(frameCount), 4096)
                let missing = max(0, n - (queued - taken))
                paddedFrames += missing
                guard let channels = source.floatChannelData else { return noErr }
                let mask = Slot.queueSize - 1
                for c in 0..<min(list.count, 2) {
                    if list[c].mData == nil { list[c].mData = UnsafeMutableRawPointer(channels[c]) }
                    guard let out = list[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                    for i in 0..<missing { out[i] = 0 }
                    if list.count == 1 {
                        // A mono-input plug-in (Waves "(m)", "(m->s)"): both channels, averaged.
                        for i in 0..<(n - missing) { let k = (taken + i) & mask; out[missing + i] = 0.5 * (queueL[k] + queueR[k]) }
                    } else {
                        let queue = c == 0 ? queueL : queueR
                        for i in 0..<(n - missing) { out[missing + i] = queue[(taken + i) & mask] }
                    }
                    list[c].mDataByteSize = UInt32(n * 4)
                }
                taken += n - missing
                return noErr
            }
        }

        /// The audio waiting for the plug-in. Most plug-ins take exactly the block they render,
        /// but some read ahead (Apple's time/pitch asks for 512 samples per 256-sample block):
        /// they get silence at the start once, which then stays as delay (`paddedFrames`).
        private static let queueSize = 16384
        private let queueL = UnsafeMutablePointer<Float>.allocate(capacity: Slot.queueSize)
        private let queueR = UnsafeMutablePointer<Float>.allocate(capacity: Slot.queueSize)
        private var queued = 0, taken = 0
        private(set) var paddedFrames = 0

        deinit {
            queueL.deallocate()
            queueR.deallocate()
            dryL.deallocate()
            dryR.deallocate()
        }

        /// Main thread, before the slot goes live: a click through the plug-in finds its real delay
        /// (the first strong arrival). Not for delays and reverbs, whose echo isn't delay.
        func measureDelay(sampleRate: Double) {
            reportedAtLoad = unit.latency
            let name = (item.plugin.name + " " + item.plugin.category).lowercased()
            guard !["delay", "echo", "reverb", "verb", "tap", "chamber", "room", "plate", "hall", "space"].contains(where: name.contains) else { return }
            guard let outChannels = output.floatChannelData else { return }
            let block = 512, total = 8192
            var y = [Float](repeating: 0, count: total)
            var clickL = [Float](repeating: 0, count: block), clickR = clickL
            var sampleTime = 0.0
            for b in stride(from: 0, to: total, by: block) {
                for i in 0..<block { clickL[i] = b == 0 && i == 0 ? 0.5 : 0; clickR[i] = clickL[i] }
                clickL.withUnsafeBufferPointer { l in clickR.withUnsafeBufferPointer { r in enqueue(l.baseAddress!, r.baseAddress!, block) } }
                input.frameLength = AVAudioFrameCount(block)
                output.frameLength = AVAudioFrameCount(block)
                let list = UnsafeMutableAudioBufferListPointer(output.mutableAudioBufferList)
                for i in 0..<min(list.count, 2) {
                    list[i].mData = UnsafeMutableRawPointer(outChannels[i])
                    list[i].mDataByteSize = UInt32(block * 4)
                    memset(outChannels[i], 0, block * 4)
                }
                var flags = AudioUnitRenderActionFlags(rawValue: 0)
                var time = AudioTimeStamp()
                time.mSampleTime = sampleTime
                time.mFlags = .sampleTimeValid
                guard render(&flags, &time, AUAudioFrameCount(block), 0, output.mutableAudioBufferList, pull) == noErr,
                      let out = list[0].mData?.assumingMemoryBound(to: Float.self) else { break }
                for i in 0..<block { y[b + i] = out[i] }
                sampleTime += Double(block)
            }
            let peak = y.map { abs($0) }.max() ?? 0
            if peak > 1e-4, let first = y.firstIndex(where: { abs($0) > peak * 0.3 }) { measuredFrames = first - paddedFrames }
            // Chain test part 7: a plug-in that pretends to have look-ahead (no Apple plug-in has 10+ ms).
            if let ms = Slot.testDelayMs[item.plugin.name] { measuredFrames = Int(ms / 1000 * sampleRate) }
            unit.reset()
            clearInput()
        }

        /// Audio thread: the next block of input, for the plug-in to take.
        func enqueue(_ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>, _ n: Int) {
            let mask = Slot.queueSize - 1
            for i in 0..<n {
                queueL[(queued + i) & mask] = left[i]
                queueR[(queued + i) & mask] = right[i]
            }
            queued += n
            if queued - taken > Slot.queueSize { taken = queued - Slot.queueSize }
        }

        /// Audio waiting in the queue for the plug-in to take (a growing backlog is added delay).
        var backlog: Int { queued - taken }

        // MARK: Delay (latency) and its compensation

        /// The delay measured with a click when the plug-in loaded (frames; -1: not measured).
        var measuredFrames = -1
        /// Live: the largest left/right difference in its output, and its output peaks per side
        /// (since the log last read them) — to find a plug-in that makes one ear differ.
        var sideDiff: Float = 0, outPeakL: Float = 0, outPeakR: Float = 0
        func takeSides() -> (diff: Float, l: Float, r: Float) {
            defer { sideDiff = 0; outPeakL = 0; outPeakR = 0 }
            return (sideDiff, outPeakL, outPeakR)
        }
        /// What it reported when it loaded (s): if that changes (Auto-Tune's Low Latency switch), the
        /// load-time measurement no longer holds.
        var reportedAtLoad: Double = 0
        /// Tests only: a delay (ms) to report for a plug-in by name, as if it had look-ahead.
        static var testDelayMs: [String: Double] = [:]
        /// The plug-in's delay in frames: what it reports or what was measured, whichever is
        /// longer (some report none), plus silence it got at the start for reading ahead.
        func delayFrames(sampleRate: Double) -> Int {
            // The measured delay when there is one (Auto-Tune keeps reporting 60.5 ms with Latency
            // Removal on, measured 2.5); what it reports when it wasn't measured (delays, reverbs).
            (measuredFrames >= 0 ? measuredFrames : Int((max(0, unit.latency) * sampleRate).rounded())) + paddedFrames
        }
        /// The dry signal, delayed to line up with the plug-in's output: bypassing or crossfading
        /// a plug-in with delay then neither jumps in time nor doubles the sound.
        private static let dryCapacity = 16384
        private let dryL = UnsafeMutablePointer<Float>.allocate(capacity: Slot.dryCapacity)
        private let dryR = UnsafeMutablePointer<Float>.allocate(capacity: Slot.dryCapacity)
        private var dryPos = 0
        /// Frames the dry signal is held back (set by the chain; 0 for a plug-in with no delay).
        var dryDelay = 0

        /// Audio thread: stores this block's input and gives back the input from `dryDelay` frames ago.
        func delayDry(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ n: Int,
                      into outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>) {
            let mask = Slot.dryCapacity - 1
            let d = min(dryDelay, Slot.dryCapacity - 4096)
            for i in 0..<n {
                let w = (dryPos + i) & mask
                dryL[w] = left[i]; dryR[w] = right[i]
                let r = (dryPos + i - d + Slot.dryCapacity) & mask
                outL[i] = dryL[r]; outR[i] = dryR[r]
            }
            dryPos = (dryPos + n) & mask
        }

        /// Forgets queued input (when the plug-in is skipped or reset).
        func clearInput() {
            taken = queued
            paddedFrames = 0
        }
    }

    static let nanosPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom)
    }()
    let sampleRate: Double
    private(set) var slots: [Slot]
    /// Turn on plug-ins' own low-latency settings as they load (Studio.lowDelayPlugins).
    static var lowDelayPlugins = UserDefaults.standard.object(forKey: "VE22LowDelayPlugins") as? Bool ?? true

    /// A plug-in's own low-latency switches, by name (Auto-Tune Pro: "Latency Removal"). Set before
    /// the plug-in starts: Auto-Tune only takes it when its resources are allocated.
    static func applyLowDelay(_ unit: AUAudioUnit) -> [String] {
        var set: [String] = []
        for p in unit.parameterTree?.allParameters ?? [] {
            let n = p.displayName.lowercased()
            guard ["latency removal", "low latency", "zero latency", "low-latency", "realtime mode", "real-time mode"].contains(where: n.contains),
                  p.maxValue <= 1.0001, p.minValue >= 0 else { continue }
            let v: AUValue = lowDelayPlugins ? p.maxValue : p.minValue
            if p.value != v { p.value = v }
            set.append(p.displayName)
        }
        return set
    }
    private var sampleTime: Double = 0
    private let dryL = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    private let dryR = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    /// Automatic delay compensation: each slot's dry signal is held back by the plug-in's delay
    /// (measured when it loaded), so bypassing or crossfading it never jumps in time or doubles
    /// the sound. Low Latency Mode's bypasses keep none (they're there to cut delay).
    func updateCompensation() {
        for slot in slots {
            let cutForLatency = slot.bypassReason.map { $0.contains("Low Latency") || $0.contains("Off while you monitor") } ?? false
            slot.dryDelay = cutForLatency ? 0 : slot.delayFrames(sampleRate: sampleRate)
        }
    }

    private init(sampleRate: Double, slots: [Slot]) {
        self.sampleRate = sampleRate
        self.slots = slots
        updateCompensation()
    }

    deinit { dryL.deallocate(); dryR.deallocate() }

    /// Loads the plug-ins in order. Calls back on the main thread with the
    /// chain and a message for each plug-in that couldn't load.
    /// `reuse`: slots already running (by chain item) that are kept as they are, untouched — adding a
    /// plug-in while monitoring loads only the new one; the others never stop or restart.
    static func make(_ items: [VE22ChainItem], sampleRate: Double, reuse: [UUID: Slot] = [:],
                     completion: @escaping (PluginChain?, [String]) -> Void) {
        let hostable = items.filter { AUScanner.description($0.plugin) != nil }
        guard !hostable.isEmpty else { completion(nil, []); return }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else { completion(nil, ["Unsupported sample rate"]); return }
        var loaded = [Slot?](repeating: nil, count: hostable.count)
        var problems: [String] = []
        let group = DispatchGroup()
        for (index, item) in hostable.enumerated() {
            if let kept = reuse[item.id] { loaded[index] = kept; continue }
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
                        // Stereo in and out; else mono in, stereo out (Waves "(m->s)"); else mono (Waves "(m)").
                        let mono = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
                        // Each layout is tried all the way through starting the plug-in: some accept a
                        // format they then refuse to run with (Waves Doubler "(m->s)" takes stereo in,
                        // then fails with -10868), so the next layout must still get its turn.
                        // The mono source is a stereo pair with the same signal on both sides.
                        // The layout the plug-in's name declares comes first: a Waves "(m)" can accept
                        // stereo, then fill only the left side (the right plays stale audio: a buzz).
                        var outFormat = format, lastError: Error?
                        let lowDelayNames = PluginChain.applyLowDelay(unit)
                        let version = PluginLicenses.channelVersion(item.plugin)
                        let layouts: [(AVAudioFormat, AVAudioFormat)] =
                            version == "m" || version == "mono" ? [(mono, mono), (mono, format), (format, format)]
                            : version == "m->s" ? [(mono, format), (mono, mono), (format, format)]
                            : [(format, format), (mono, format), (mono, mono)]
                        for (i, o) in layouts {
                            do {
                                if unit.renderResourcesAllocated { unit.deallocateRenderResources() }
                                if unit.inputBusses.count > 0 { try unit.inputBusses[0].setFormat(i) }
                                if unit.outputBusses.count > 0 { try unit.outputBusses[0].setFormat(o) }
                                // Audio Units load with their input switched off: without this they never
                                // ask for the audio, every render fails, and the voice passes untouched.
                                if unit.inputBusses.count > 0 { unit.inputBusses[0].isEnabled = true }
                                if unit.outputBusses.count > 0 { unit.outputBusses[0].isEnabled = true }
                                unit.maximumFramesToRender = 4096
                                try unit.allocateRenderResources()
                                outFormat = o
                                lastError = nil
                                break
                            } catch { lastError = error }
                        }
                        if let e = lastError { throw e }
                        let slot = Slot(item: item, unit: unit, format: format, outputFormat: outFormat)
                        slot.lowDelaySet = lowDelayNames
                        slot.measureDelay(sampleRate: sampleRate)
                        loaded[index] = slot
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
        for slot in slots {
            let target: Float = slot.bypassed ? 0 : 1
            if slot.mix < 0 { slot.mix = target }
            // Compensated: the dry signal lines up with the plug-in's output (bypassed, it keeps the
            // plug-in's delay, so switching it never jumps in time).
            let compensate = slot.dryDelay > 0
            if compensate {
                slot.delayDry(left, right, n, into: dryL, dryR)
            }
            if slot.mix == 0 && target == 0 {
                slot.clearInput()
                if compensate { memcpy(left, dryL, n * 4); memcpy(right, dryR, n * 4) }
                continue
            }
            let began = mach_absolute_time()
            defer {
                let used = Double(mach_absolute_time() &- began) * PluginChain.nanosPerTick / 1e9
                slot.cost = slot.cost * 0.95 + used / (Double(n) / sampleRate) * 0.05
            }
            guard let inChannels = slot.input.floatChannelData, let outChannels = slot.output.floatChannelData else { continue }
            // The buffers must say how much audio they hold, or the render is refused.
            slot.input.frameLength = AVAudioFrameCount(n)
            slot.output.frameLength = AVAudioFrameCount(n)
            _ = inChannels
            slot.enqueue(left, right, n)
            var peak = slot.inputPeak
            for i in 0..<n { peak = max(peak, abs(left[i]), abs(right[i])) }
            slot.inputPeak = peak
            slot.renders += 1
            let list = UnsafeMutableAudioBufferListPointer(slot.output.mutableAudioBufferList)
            for i in 0..<min(list.count, 2) {
                list[i].mData = UnsafeMutableRawPointer(outChannels[i])
                list[i].mDataByteSize = UInt32(n * 4)
                // Silence first: a side the plug-in doesn't write stays silent, never stale audio.
                memset(outChannels[i], 0, n * 4)
            }
            var flags = AudioUnitRenderActionFlags(rawValue: 0)
            var time = AudioTimeStamp()
            time.mSampleTime = sampleTime
            time.mFlags = .sampleTimeValid
            let status = slot.render(&flags, &time, AUAudioFrameCount(n), 0, slot.output.mutableAudioBufferList, slot.pull)
            slot.lastStatus = status
            guard status == noErr, list.count > 0, let lw = list[0].mData?.assumingMemoryBound(to: Float.self) else {
                if status != noErr { slot.failedRenders += 1 }
                continue
            }
            let rw = list.count > 1 ? (list[1].mData?.assumingMemoryBound(to: Float.self) ?? lw) : lw
            var d = slot.sideDiff, pl = slot.outPeakL, pr = slot.outPeakR
            for i in 0..<n { d = max(d, abs(lw[i] - rw[i])); pl = max(pl, abs(lw[i])); pr = max(pr, abs(rw[i])) }
            slot.sideDiff = d; slot.outPeakL = pl; slot.outPeakR = pr
            if slot.mix == 1 && target == 1 {
                memcpy(left, lw, n * 4)
                memcpy(right, rw, n * 4)
            } else {
                // Crossfade between the dry input (delayed to match when compensating) and the plug-in.
                let step = Float(1 / (0.01 * sampleRate))
                var m = slot.mix
                for i in 0..<n {
                    m = target > m ? min(target, m + step) : max(target, m - step)
                    let dl = compensate ? dryL[i] : left[i], dr = compensate ? dryR[i] : right[i]
                    left[i] = dl + (lw[i] - dl) * m
                    right[i] = dr + (rw[i] - dr) * m
                }
                slot.mix = m
            }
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
    var latency: Double {
        slots.filter { !$0.bypassed || $0.dryDelay > 0 }
            .reduce(0) { $0 + Double($1.delayFrames(sampleRate: sampleRate)) / sampleRate }
    }

    func shutdown(keeping kept: Set<UUID> = []) {
        for slot in slots where !kept.contains(slot.item.id) { slot.unit.deallocateRenderResources() }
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
        CrashWatch.shared.note("Loading plug-in \(item.plugin.vendor) \(item.plugin.name)")
        AUAudioUnit.instantiate(with: description, options: []) { unit, error in
            CrashWatch.shared.note("Loaded plug-in \(item.plugin.name)")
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

/// How big plug-in windows open. Built-in plug-in sizes vary a lot (and many are small), so each opens
/// zoomed to about the same height — 62 % of the screen's height, 480…760 pt — never wider than the screen,
/// unless the user picked a zoom for that plug-in (`VE22PluginZoom`, saved when a window is resized).
enum PluginZoom {
    static let key = "VE22PluginZoom"
    static let choices: [CGFloat] = [1, 1.25, 1.5, 2]

    static func saved(_ plugin: String) -> CGFloat? {
        (UserDefaults.standard.dictionary(forKey: key)?[plugin] as? Double).map { CGFloat($0) }
    }

    static func save(_ plugin: String, _ scale: CGFloat) {
        var d = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        d[plugin] = Double((scale * 100).rounded() / 100)
        UserDefaults.standard.set(d, forKey: key)
    }

    static let modeKey = "VE22PluginZoomMode"
    static func savedMode(_ plugin: String) -> PluginZoomHost.Mode? {
        (UserDefaults.standard.dictionary(forKey: modeKey)?[plugin] as? String).flatMap { PluginZoomHost.Mode(rawValue: $0) }
    }
    static func mode(_ plugin: String) -> PluginZoomHost.Mode { savedMode(plugin) ?? .resize }
    static func saveMode(_ plugin: String, _ m: PluginZoomHost.Mode) {
        var d = UserDefaults.standard.dictionary(forKey: modeKey) ?? [:]
        d[plugin] = m.rawValue
        UserDefaults.standard.set(d, forKey: modeKey)
    }

    static func forget(_ plugin: String) {
        var d = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        d[plugin] = nil
        UserDefaults.standard.set(d, forKey: key)
    }

    /// The plug-in view's own size (some report 0 × 0 until laid out: then 800 × 500).
    static func nativeSize(_ controller: NSViewController) -> NSSize {
        var s = controller.preferredContentSize
        if s.width < 50 || s.height < 50 { s = controller.view.frame.size }
        if s.width < 50 || s.height < 50 { s = controller.view.fittingSize }
        if s.width < 50 || s.height < 50 { s = NSSize(width: 800, height: 500) }
        return s
    }

    /// Visible area of the main screen (minus a margin for the title bar and Dock).
    static var screen: NSSize {
        let f = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 860)
        return NSSize(width: f.width * 0.92, height: f.height - 60)
    }

    /// The zoom that fits the screen; at most 2.5 ×.
    static func fitScale(_ native: NSSize) -> CGFloat {
        min(2.5, screen.width / native.width, screen.height / native.height)
    }

    /// The default: the uniform height, kept on screen; never smaller than built-in unless it doesn't fit.
    /// The default: as big as fits one box (about 1100 × 700 on a laptop screen), so tall, square and wide
    /// plug-ins come out about the same overall size; never smaller than built-in unless it doesn't fit.
    static var box: NSSize {
        NSSize(width: min(1100, screen.width * 0.62), height: min(760, max(480, screen.height * 0.66)))
    }
    static func defaultScale(_ native: NSSize) -> CGFloat {
        min(fitScale(native), max(1, min(box.width / native.width, box.height / native.height)))
    }

    static func scale(for plugin: String, native: NSSize) -> CGFloat {
        if let s = saved(plugin) { return min(s, max(0.5, fitScale(native))) }
        return defaultScale(native)
    }
}

/// Holds a plug-in's own view in a window or in the Show all row, in one of three ways (remembered per plug-in):
/// - resize: the plug-in's view is made bigger and the plug-in redraws itself (sharp; how Logic does it). Waves
///   (V12+) and most current plug-ins do this. One that snaps back to its built-in size moves to `scale`.
/// - scale: the built-in-size view, magnified (bounds stay the built-in size, so clicks map back). For older
///   plug-ins that can't resize; ones that draw with their own GPU layer may ignore it (the black space, Dec 5).
/// - fixed: built-in size only.
final class PluginZoomHost: NSView {
    enum Mode: String { case resize, scale, fixed }
    let plugin: NSView
    let key: String
    private(set) var native: NSSize
    private(set) var mode: Mode
    var onResize: (() -> Void)?
    /// The plug-in changed size by itself (its own size button): the window follows.
    var onPluginResize: ((NSSize) -> Void)?
    /// The host switched itself to magnifying (the plug-in can't redraw bigger).
    var onModeChange: (() -> Void)?
    private var observer: NSObjectProtocol?
    private var adjusting = false

    init(plugin: NSView, native: NSSize, key: String) {
        self.plugin = plugin
        self.native = native
        self.key = key
        self.mode = PluginZoom.mode(key)
        super.init(frame: NSRect(origin: .zero, size: native))
        autoresizesSubviews = false
        plugin.autoresizingMask = []
        plugin.frame = NSRect(origin: .zero, size: native)
        addSubview(plugin)
        plugin.postsFrameChangedNotifications = true
        observer = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: plugin, queue: .main) { [weak self] _ in
            self?.pluginResized()
        }
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { if let o = observer { NotificationCenter.default.removeObserver(o) } }

    override var isFlipped: Bool { true }

    /// The surround around a plug-in that can't grow (or any space it leaves): the app's dark panel, a recessed
    /// bezel with a soft shadow round the plug-in, rack screws in the corners and a faint VE-22 STUDIO mark.
    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        NSGradient(starting: NSColor(white: 0.19, alpha: 1), ending: NSColor(white: 0.09, alpha: 1))?.draw(in: b, angle: 90)
        guard mode == .fixed else { return }
        let r = plugin.frame
        // Bezel: a darker recess a little bigger than the plug-in, with a soft shadow.
        let bezel = NSBezierPath(roundedRect: r.insetBy(dx: -10, dy: -10), xRadius: 12, yRadius: 12)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.6)
        shadow.shadowBlurRadius = 14
        shadow.shadowOffset = NSSize(width: 0, height: -4)
        shadow.set()
        NSColor(white: 0.06, alpha: 1).setFill()
        bezel.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.withAlphaComponent(0.08).setStroke()
        bezel.lineWidth = 1
        bezel.stroke()
        // Screws, when there's room around the bezel.
        if b.width - r.width > 70 || b.height - r.height > 70 {
            for c in [NSPoint(x: 16, y: 16), NSPoint(x: b.maxX - 16, y: 16), NSPoint(x: 16, y: b.maxY - 16), NSPoint(x: b.maxX - 16, y: b.maxY - 16)] {
                let head = NSBezierPath(ovalIn: NSRect(x: c.x - 6, y: c.y - 6, width: 12, height: 12))
                NSGradient(starting: NSColor(white: 0.55, alpha: 1), ending: NSColor(white: 0.18, alpha: 1))?.draw(in: head, angle: -45)
                let slot = NSBezierPath()
                slot.move(to: NSPoint(x: c.x - 4, y: c.y + 2.3)); slot.line(to: NSPoint(x: c.x + 4, y: c.y - 2.3))
                NSColor.black.withAlphaComponent(0.6).setStroke(); slot.lineWidth = 1.5; slot.stroke()
            }
        }
        if b.maxY - r.maxY > 34 {
            let mark = NSMutableAttributedString(string: "VE-22 ", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .black),
                                                                                 .foregroundColor: NSColor.white.withAlphaComponent(0.22)])
            mark.append(NSAttributedString(string: "STUDIO", attributes: [.font: NSFont.systemFont(ofSize: 9, weight: .heavy),
                                                                          .foregroundColor: NSColor(red: 0.95, green: 0.27, blue: 0.33, alpha: 0.5)]))
            let size = mark.size()
            mark.draw(at: NSPoint(x: b.maxX - size.width - 30, y: b.maxY - size.height - 10))
        }
    }

    private(set) var probing = false

    /// The first time a plug-in opens (no mode saved), find how it can be made bigger: resize, else magnify,
    /// else built-in size. A plug-in can't be asked, and some take a bigger frame yet keep drawing their panel
    /// at the old size in a corner (MJUCjr: the empty space, Dec 5). So: picture it at built-in size, make it
    /// bigger, and look for that same picture unchanged in a corner or the middle — found means it didn't grow.
    /// Pictures come from our own window (no permission needed). Saved, so it happens once per plug-in.
    func probe(resize: @escaping (NSSize) -> Void, target: NSSize, then done: @escaping (Mode) -> Void) {
        guard PluginZoom.savedMode(key) == nil, window != nil, target.height > native.height * 1.1 else { done(mode); return }
        probing = true
        let start = native
        func finish(_ m: Mode, _ note: String) {
            if mode != m { mode = m; fit(); onModeChange?() }
            probing = false
            PluginZoom.saveMode(key, m)
            CrashWatch.shared.note("Plug-in window \(key): \(m.rawValue) (\(note))")
            if Studio.silentTests { print("{\"probe\": \"\(key)\", \"mode\": \"\(m.rawValue)\", \"why\": \"\(note)\"}") }
            done(m)
        }
        if mode != .resize { mode = .resize; fit() }
        resize(start)
        after(0.5) {
            guard let base = self.picture(), !Self.blank(base) else { finish(.resize, "no picture: kept resizing"); return }
            if Studio.silentTests {
                let px = base.px, n = max(1, px.count / 3)
                var sum = 0, distinct = Set<Int>()
                for i in stride(from: 0, to: px.count - 2, by: 3 * 97) { sum += Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]); distinct.insert(Int(px[i]) << 16 | Int(px[i + 1]) << 8 | Int(px[i + 2])) }
                print("{\"probePicture\": \"\(self.key)\", \"at\": \"\(self.window.map { "\(Int($0.frame.minX)),\(Int($0.frame.minY))" } ?? "-")\", \"meanLevel\": \(sum * 97 / n / 3), \"colours\": \(distinct.count)}")
            }
            resize(target)
            self.after(0.7) {
                guard let big = self.picture() else { finish(.resize, "no picture"); return }
                if !Self.contains(big, base) { finish(.resize, "redraws bigger"); return }
                // Can't grow: keep it sharp at its own size, centred in the surround at the same window size.
                finish(.fixed, "can't grow: centred")
            }
        }
    }

    private func after(_ t: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }

    /// This view (with the plug-in in it) drawn into a picture, one sample per point: (RGB bytes, width, height).
    /// Drawn from the views, not captured from the screen, so it works while the window is invisible. A plug-in
    /// that draws straight to the GPU gives a blank picture: then nothing is decided from it (see `probe`).
    func picture() -> (px: [UInt8], w: Int, h: Int)? {
        let w = Int(bounds.width), h = Int(bounds.height)
        guard w > 8, h > 8, let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: rep)
        guard let cg = rep.cgImage,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let bytes = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var px = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h { for x in 0..<w { for c in 0..<3 { px[(y * w + x) * 3 + c] = bytes[((h - 1 - y) * w + x) * 4 + c] } } }
        return (px, w, h)
    }

    /// Whether a picture is all one colour (nothing drawn into it).
    static func blank(_ p: (px: [UInt8], w: Int, h: Int)) -> Bool {
        let first = (p.px[0], p.px[1], p.px[2])
        for i in stride(from: 0, to: p.px.count - 2, by: 3 * 53) {
            let r: Int = abs(Int(p.px[i]) - Int(first.0))
            let g: Int = abs(Int(p.px[i + 1]) - Int(first.1))
            let b: Int = abs(Int(p.px[i + 2]) - Int(first.2))
            if r + g + b > 12 { return false }
        }
        return true
    }

    /// Whether `small` appears unchanged inside `big` at the top-left, bottom-left, top-right or middle.
    static func contains(_ big: (px: [UInt8], w: Int, h: Int), _ small: (px: [UInt8], w: Int, h: Int)) -> Bool {
        guard big.w >= small.w, big.h >= small.h, big.w > small.w + 8 || big.h > small.h + 8 else { return false }
        let places = [(0, 0), (0, big.h - small.h), (big.w - small.w, 0), ((big.w - small.w) / 2, (big.h - small.h) / 2)]
        for (ox, oy) in places {
            var diff = 0, n = 0
            for y in stride(from: 2, to: small.h - 2, by: 3) {
                for x in stride(from: 2, to: small.w - 2, by: 3) {
                    let a = (y * small.w + x) * 3, b = ((y + oy) * big.w + x + ox) * 3
                    diff += abs(Int(small.px[a]) - Int(big.px[b])) + abs(Int(small.px[a + 1]) - Int(big.px[b + 1])) + abs(Int(small.px[a + 2]) - Int(big.px[b + 2]))
                    n += 3
                }
            }
            // Meters and animations move a little between pictures; a re-laid-out or magnified panel differs a lot.
            if Studio.silentTests { print(String(format: "{\"compare\": \"%dx%d in %dx%d at %d,%d\", \"meanDiff\": %.1f}", small.w, small.h, big.w, big.h, ox, oy, n > 0 ? Double(diff) / Double(n) : -1)) }
            if n > 0 && Double(diff) / Double(n) < 6 { return true }
        }
        return false
    }

    /// Size relative to the plug-in's built-in size (by height).
    var scale: CGFloat { frame.height / max(1, native.height) }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fit()
    }

    func setMode(_ m: Mode) {
        mode = m
        PluginZoom.saveMode(key, m)
        fit()
    }

    private func fit() {
        guard !adjusting else { return }
        adjusting = true
        // Only what changed: setting the same sizes again asks for another layout pass (a loop AppKit kills).
        let bounds = mode == .scale ? native : frame.size
        let centred = NSPoint(x: max(0, ((frame.width - native.width) / 2).rounded()), y: max(0, ((frame.height - native.height) / 2).rounded()))
        let pluginFrame = NSRect(origin: mode == .fixed ? centred : .zero, size: mode == .resize ? frame.size : native)
        if self.bounds.size != bounds { setBoundsSize(bounds) }
        if plugin.frame != pluginFrame { plugin.frame = pluginFrame }
        adjusting = false
        needsDisplay = true
        onResize?()
    }

    private func pluginResized() {
        guard !adjusting, plugin.frame.width > 50, plugin.frame.height > 50 else { return }
        let p = plugin.frame.size
        switch mode {
        case .resize:
            // It picked its own size (a fixed aspect, or steps): follow it, unless it went back to built-in (fit() checks that).
            if p != frame.size && abs(p.height - native.height) > 2 { onPluginResize?(p) }
        case .scale:
            guard p != native else { return }
            let s = scale
            native = p
            onPluginResize?(NSSize(width: (p.width * s).rounded(), height: (p.height * s).rounded()))
        case .fixed:
            guard p != native else { return }
            native = p
            onPluginResize?(p)
        }
    }
}

/// The size menu in a plug-in window's title bar: sizes, and how the plug-in is made bigger. Remembered per plug-in.
final class PluginZoomMenu: NSTitlebarAccessoryViewController {
    private weak var host: PluginZoomHost?
    private weak var win: NSWindow?
    private let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 110, height: 22), pullsDown: true)
    private var resizeObserver: NSObjectProtocol?

    init(window: NSWindow, host: PluginZoomHost) {
        self.host = host
        self.win = window
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .trailing
        popup.controlSize = .small
        popup.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        popup.bezelStyle = .texturedRounded
        popup.toolTip = "Plug-in size and how it's made bigger (remembered for this plug-in). You can also drag the window's corner."
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 118, height: 28))
        popup.frame.origin = NSPoint(x: 4, y: 3)
        container.addSubview(popup)
        view = container
        rebuild()
        resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
            guard let self = self, let h = self.host else { return }
            PluginZoom.save(h.key, h.scale)
            self.update()
        }
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { if let o = resizeObserver { NotificationCenter.default.removeObserver(o) } }

    private func item(_ title: String, _ tag: Int) {
        let i = NSMenuItem(title: title, action: #selector(pick(_:)), keyEquivalent: "")
        i.target = self
        i.tag = tag
        popup.menu?.addItem(i)
    }

    private func rebuild() {
        popup.removeAllItems()
        popup.addItem(withTitle: "")
        item("Fit screen", -1)
        for c in PluginZoom.choices { item("\(Int(c * 100)) %", Int(c * 100)) }
        item("Default size", 0)
        popup.menu?.addItem(.separator())
        item("Plug-in redraws bigger (sharp)", -10)
        item("Magnify the picture (plug-ins that can't resize)", -11)
        item("Built-in size, centred in a frame", -12)
        update()
    }

    func update() {
        guard let h = host else { return }
        popup.item(at: 0)?.title = h.mode == .fixed ? "Built-in size" : "Size \(Int((h.scale * 100).rounded())) %"
        for i in popup.itemArray {
            switch i.tag {
            case -10: i.state = h.mode == .resize ? .on : .off
            case -11: i.state = h.mode == .scale ? .on : .off
            case -12: i.state = h.mode == .fixed ? .on : .off
            default: break
            }
        }
    }

    @objc private func pick(_ item: NSMenuItem) {
        guard let h = host, let w = win else { return }
        switch item.tag {
        case -10, -11, -12:
            h.setMode(item.tag == -10 ? .resize : item.tag == -11 ? .scale : .fixed)
            PluginWindows.applyMode(w, h)
        case -1: PluginWindows.zoom(w, h, PluginZoom.fitScale(h.native)); PluginZoom.save(h.key, h.scale)
        case 0: PluginZoom.forget(h.key); PluginWindows.zoom(w, h, PluginZoom.defaultScale(h.native))
        default: PluginWindows.zoom(w, h, min(CGFloat(item.tag) / 100, PluginZoom.fitScale(h.native))); PluginZoom.save(h.key, h.scale)
        }
        update()
    }
}

/// Top-left origin, for the Show all row.
final class FlippedView: NSView { override var isFlipped: Bool { true } }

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
        if preparing.contains(item.plugin.id) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { show(item: item, unit: unit) }
            return
        }
        unit.requestViewController { controller in
            DispatchQueue.main.async {
                let window = makeWindow(title: "\(item.plugin.name) — \(item.plugin.vendor)", key: item.plugin.id, controller: controller,
                                        generic: { GenericPluginView(name: item.plugin.name, parameters: unit.parameterTree?.allParameters ?? []) })
                window.makeKeyAndOrderFront(nil)
                register(window, item.id)
            }
        }
    }

    /// Tracks an item's window and keeps the plug-in's settings when it closes.
    static func register(_ window: NSWindow, _ id: UUID) {
        open[id] = window
        var token: NSObjectProtocol?
        token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            if !Studio.silentTests { Studio.shared.captureChainStates() }
            if open[id] === window { open[id] = nil }
            if let token = token { NotificationCenter.default.removeObserver(token) }
        }
    }

    /// A plug-in's window. Its own view is shown zoomed (`PluginZoomHost`): plug-ins open at about the same
    /// height whatever their built-in size, resizing the window scales the plug-in (aspect kept), and the zoom
    /// is remembered per plug-in (`PluginZoom`). Plug-ins without a view get the generic parameter list.
    static func makeWindow<G: View>(title: String, key: String, controller: NSViewController?, generic: () -> G) -> NSWindow {
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        guard let controller = controller else {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 640), styleMask: style, backing: .buffered, defer: false)
            window.contentViewController = NSHostingController(rootView: generic())
            window.setContentSize(NSSize(width: 560, height: 640))
            window.title = title
            window.isReleasedWhenClosed = false
            window.center()
            return window
        }
        let native = PluginZoom.nativeSize(controller)
        let wrapper = NSViewController()
        wrapper.addChild(controller)
        let host = PluginZoomHost(plugin: controller.view, native: native, key: key)
        wrapper.view = host
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: native), styleMask: style, backing: .buffered, defer: false)
        window.contentViewController = wrapper
        window.title = title
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        let menu = PluginZoomMenu(window: window, host: host)
        window.addTitlebarAccessoryViewController(menu)
        host.onResize = { [weak menu] in menu?.update() }
        host.onPluginResize = { [weak window, weak host] size in
            guard let w = window, let h = host else { return }
            if h.mode != .fixed { w.contentAspectRatio = size }
            w.setContentSize(size)
        }
        host.onModeChange = { [weak window, weak host, weak menu] in
            guard let w = window, let h = host else { return }
            applyMode(w, h)
            menu?.update()
        }
        applyMode(window, host)
        zoom(window, host, PluginZoom.scale(for: key, native: native))
        window.center()
        // First time for this plug-in: find how it can be made bigger, once it's on screen. The window stays
        // invisible (alpha 0) meanwhile, so you only ever see it at its final size, not resizing (Dec 5).
        let checking = PluginZoom.savedMode(key) == nil
            && PluginZoom.scale(for: key, native: native) * native.height > native.height * 1.1
        if checking {
            // Invisible while checking: the pictures come from the views themselves, not the screen.
            window.alphaValue = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak window] in window?.alphaValue = 1 }   // never stuck hidden
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (checking ? 0.25 : 0.4)) { [weak window, weak host] in
            guard let h = host, let w = window, w.isVisible else { return }
            let s = PluginZoom.scale(for: key, native: h.native)
            w.contentAspectRatio = NSSize(width: 0, height: 0)
            h.probe(resize: { [weak w] size in w?.setContentSize(size) },
                    target: NSSize(width: (h.native.width * s).rounded(), height: (h.native.height * s).rounded())) { _ in
                applyMode(w, h)
                // Part of a Show all layout: lay that out again rather than taking its own size.
                if tiled.contains(where: { $0 === w }) { tile(tiled.filter { $0.isVisible }) } else { zoom(w, h, s); w.center() }
                DispatchQueue.main.async { w.alphaValue = 1 }
            }
        }
        return window
    }

    /// Window limits for the host's mode: aspect kept while zooming, fixed at built-in size for `fixed`.
    static func applyMode(_ w: NSWindow, _ h: PluginZoomHost) {
        if h.mode == .fixed {
            w.contentResizeIncrements = NSSize(width: 1, height: 1)   // clears the aspect ratio: any shape
            w.contentMinSize = NSSize(width: h.native.width + 24, height: h.native.height + 24)
            w.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        } else {
            w.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            w.contentMinSize = NSSize(width: h.native.width * 0.5, height: h.native.height * 0.5)
            w.contentAspectRatio = h.native
        }
    }

    static func zoom(_ w: NSWindow, _ h: PluginZoomHost, _ s: CGFloat) {
        if h.mode == .fixed {
            // The size the plug-in would have had, so every window is about as big; at least plug-in + bezel.
            w.setContentSize(NSSize(width: max(h.native.width + 24, (h.native.width * s).rounded()),
                                    height: max(h.native.height + 24, (h.native.height * s).rounded())))
            return
        }
        w.setContentSize(NSSize(width: (h.native.width * s).rounded(), height: (h.native.height * s).rounded()))
    }

    // MARK: Ready ahead of time

    /// Plug-in ids being checked in the background right now, and what's waiting.
    private static var preparing: Set<String> = []
    private static var prepareQueue: [(VE22ChainItem, AUAudioUnit?)] = []

    /// Works out ahead of time how each plug-in can be made bigger (redraws bigger, or shown at its own size in
    /// the surround) and saves it, so opening a plug-in goes straight to its final size with no checking or
    /// resizing on screen (Dec 5). One at a time, in an invisible window; plug-ins already known, open, or
    /// needing no enlarging are skipped. Uses the running unit where there is one, else loads one to look at.
    static func prepare(_ items: [(VE22ChainItem, AUAudioUnit?)]) {
        for (item, unit) in items where PluginZoom.savedMode(item.plugin.id) == nil && !preparing.contains(item.plugin.id)
            && !prepareQueue.contains(where: { $0.0.plugin.id == item.plugin.id }) {
            prepareQueue.append((item, unit))
        }
        if preparing.isEmpty { prepareNext() }
    }

    private static func prepareNext() {
        guard !prepareQueue.isEmpty else { return }
        let (item, known) = prepareQueue.removeFirst()
        let key = item.plugin.id
        // Opened meanwhile, or found out already: nothing to do.
        guard open[item.id] == nil, PluginZoom.savedMode(key) == nil else { prepareNext(); return }
        preparing.insert(key)
        func finished() { preparing.remove(key); DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { prepareNext() } }
        let use: (AUAudioUnit) -> Void = { unit in
            unit.requestViewController { c in
                DispatchQueue.main.async {
                    guard let c = c, open[item.id] == nil else { finished(); return }
                    check(controller: c, key: key, finished)
                }
            }
        }
        if let u = known { use(u) } else {
            PluginEditors.unit(for: item) { unit, _ in
                if let unit = unit { use(unit) } else { finished() }
            }
        }
    }

    /// The first-open check, done in an invisible, click-through window that's never shown.
    static func check(controller c: NSViewController, key: String, _ done: @escaping () -> Void) {
        let native = PluginZoom.nativeSize(c)
        let s = PluginZoom.scale(for: key, native: native)
        guard native.height > 0, s * native.height > native.height * 1.1 else { done(); return }   // opens at about its own size anyway
        let host = PluginZoomHost(plugin: c.view, native: native, key: key)
        let holder = NSViewController()
        holder.addChild(c)
        holder.view = host
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: native), styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.alphaValue = 0
        win.ignoresMouseEvents = true
        win.contentViewController = holder
        win.orderBack(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            host.probe(resize: { win.setContentSize($0) },
                       target: NSSize(width: (native.width * s).rounded(), height: (native.height * s).rounded())) { _ in
                win.orderOut(nil)
                win.contentViewController = nil
                c.view.removeFromSuperview()
                c.removeFromParent()
                done()
            }
        }
    }

    // MARK: Show all

    struct RackEntry {
        let title: String
        let key: String
        let controller: NSViewController?
        var id: UUID? = nil
    }

    /// "Show all": every plug-in in its own window (the same window as opening it alone, so every plug-in
    /// draws: FabFilter stayed blank when several shared one window), numbered in chain order and laid out
    /// left to right, row by row, all the same height and as big as lets them all fit on the screen.
    /// The windows of the last Show all.
    static var tiled: [NSWindow] = []

    @discardableResult
    static func showAll(_ entries: [RackEntry], pedalAt: Int?) -> [NSWindow] {
        var windows: [NSWindow] = []
        for (n, e) in entries.enumerated() {
            var title = "\(n + 1). \(e.title)"
            if n == pedalAt { title += "   (after the VE-22)" }
            if n == entries.count - 1 && pedalAt == entries.count { title += "   (then the VE-22)" }
            let w = makeWindow(title: title, key: e.key, controller: e.controller,
                               generic: { Text("This plug-in has no window of its own; its settings are in the chain.").padding() })
            if let id = e.id { register(w, id) }
            windows.append(w)
        }
        tiled = windows
        // Laid out before they appear, so they open in place at their final size.
        tile(windows)
        for w in windows.reversed() { w.orderFront(nil) }
        windows.first?.makeKey()
        return windows
    }

    /// Lays windows out in reading order on the main screen at one height: the biggest that fits them all.
    static func tile(_ windows: [NSWindow]) {
        guard !windows.isEmpty, let screen = NSScreen.main?.visibleFrame else { return }
        let gap: CGFloat = 8
        // Each window's content size at height H (a plug-in that can't grow keeps at least its own size).
        func size(_ w: NSWindow, _ H: CGFloat) -> NSSize {
            guard let h = w.contentViewController?.view as? PluginZoomHost else { return NSSize(width: 420, height: H) }
            let a = h.native.width / h.native.height
            let width = min(screen.width - 2 * gap, (a * H).rounded()), height = (width / a).rounded()
            if h.mode == .fixed { return NSSize(width: max(h.native.width + 24, width), height: max(h.native.height + 24, height)) }
            return NSSize(width: width, height: height)
        }
        func frames(_ H: CGFloat) -> [NSRect]? {
            var out: [NSRect] = [], x = screen.minX + gap, top = screen.maxY - gap, rowH: CGFloat = 0
            for w in windows {
                let c = size(w, H)
                let f = w.frameRect(forContentRect: NSRect(origin: .zero, size: c)).size
                if x + f.width > screen.maxX - gap + 0.5, x > screen.minX + gap { x = screen.minX + gap; top -= rowH + gap; rowH = 0 }
                out.append(NSRect(x: x, y: top - f.height, width: f.width, height: f.height))
                x += f.width + gap; rowH = max(rowH, f.height)
            }
            return top - rowH >= screen.minY ? out : nil
        }
        var H = min(PluginZoom.box.height, screen.height - 40)
        while H > 160, frames(H) == nil { H -= 10 }
        // If even small they don't fit, they overlap a little rather than shrink further.
        let placed = frames(H) ?? frames(160) ?? []
        for (w, f) in zip(windows, placed) {
            w.setFrame(f, display: true)
            if let h = w.contentViewController?.view as? PluginZoomHost { h.needsDisplay = true }
        }
    }

    /// Loads (or takes the running) units for the chain's items and shows them all. Single plug-in windows
    /// of those items close first: a plug-in's view can only be in one place.
    static func showAll(items: [VE22ChainItem], units known: [UUID: AUAudioUnit], pedalAt: Int?, failed: @escaping (String) -> Void) {
        for item in items { open[item.id]?.close() }
        var controllers: [UUID: NSViewController?] = [:]
        var problems: [String] = []
        let group = DispatchGroup()
        for item in items {
            group.enter()
            let use: (AUAudioUnit) -> Void = { unit in
                unit.requestViewController { c in DispatchQueue.main.async { controllers[item.id] = c; group.leave() } }
            }
            if let u = known[item.id] { use(u) } else {
                PluginEditors.unit(for: item) { unit, error in
                    if let unit = unit { use(unit) } else { problems.append("\(item.plugin.name): \(error ?? "couldn't load")"); controllers[item.id] = .some(nil); group.leave() }
                }
            }
        }
        group.notify(queue: .main) {
            if !problems.isEmpty { failed(problems.joined(separator: "; ")) }
            showAll(items.map { RackEntry(title: $0.plugin.name, key: $0.plugin.id, controller: controllers[$0.id] ?? nil, id: $0.id) }, pedalAt: pedalAt)
        }
    }

    /// `--plugwintest`: Apple plug-ins (no Waves: kept out of automatic tests) in single windows, then all three in
    /// Show all. Prints sizes and modes and saves real screen captures (own windows: no permission needed).
    /// Uses throwaway keys, so the user's saved sizes and modes are untouched.
    static func selfTest() {
        // Third-party plug-ins that passed the audio sweep (Apple's own views assert without a host graph).
        // Override with VE22_PLUGWIN="Name:type-sub-manu,…".
        var apple: [(String, OSType, OSType, OSType)] = [("Pro-Q 3", 1635085670, 1179726704, 1180787270),
                                                          ("Pro-C 2", 1635085670, 1178808944, 1180787270),
                                                          ("MJUCjr", 1635083896, 1296717162, 1265387629)]
        if let list = ProcessInfo.processInfo.environment["VE22_PLUGWIN"] {
            apple = list.split(separator: ",").compactMap { e in
                let parts = e.split(separator: ":"), n = parts.last?.split(separator: "-").compactMap { UInt32($0) } ?? []
                return parts.count == 2 && n.count == 3 ? (String(parts[0]), n[0], n[1], n[2]) : nil
            }
        }
        var controllers: [(String, NSViewController?)] = []
        // The plug-ins stay loaded while their views are open (a freed AUDelay asserts in its view).
        var keep: [AVAudioUnit] = []
        func capture(_ w: NSWindow, _ name: String) -> String {
            guard let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(w.windowNumber), [.boundsIgnoreFraming]) else { return "" }
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ve22-plugwin-\(name).png")
            let rep = NSBitmapImageRep(cgImage: cg)
            return (try? rep.representation(using: .png, properties: [:])?.write(to: url)) != nil ? url.path : ""
        }
        func next(_ k: Int) {
            guard k < apple.count else {
                // Show all: the three in one row, the VE-22 after the first.
                let fresh = DispatchGroup()
                var again: [(String, NSViewController?)] = []
                for (name, type, sub, manu) in apple {
                    fresh.enter()
                    let d = AudioComponentDescription(componentType: type, componentSubType: sub, componentManufacturer: manu,
                                                      componentFlags: 0, componentFlagsMask: 0)
                    AVAudioUnit.instantiate(with: d, options: []) { u, _ in
                        if let u = u { keep.append(u); try? u.auAudioUnit.allocateRenderResources() }
                        guard let unit = u?.auAudioUnit else { again.append((name, nil)); fresh.leave(); return }
                        unit.requestViewController { c in DispatchQueue.main.async { again.append((name, c)); fresh.leave() } }
                    }
                }
                fresh.notify(queue: .main) {
                    let ordered = apple.map { a in again.first { $0.0 == a.0 }?.1 ?? nil }
                    let ws = ProcessInfo.processInfo.environment["VE22_FRESH_SINGLE"] != nil
                        ? zip(apple, ordered).map { e -> NSWindow in let w = makeWindow(title: e.0.0, key: "selftest-\(e.0.0)", controller: e.1, generic: { Text("") }); w.makeKeyAndOrderFront(nil); return w }
                        : showAll(zip(apple, ordered).map { RackEntry(title: $0.0.0, key: "selftest-\($0.0.0)", controller: $0.1) }, pedalAt: 1)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) {
                        let fr = ws.map { $0.frame }
                        var overlap = false
                        for a in 0..<fr.count { for b in (a + 1)..<max(a + 1, fr.count) where fr[a].insetBy(dx: 1, dy: 1).intersects(fr[b]) { overlap = true } }
                        let shots = ws.enumerated().map { capture($0.1, "all-\($0.0 + 1)") }
                        let screen = NSScreen.main?.visibleFrame ?? .zero
                        print("{\"showAll\": \"\(shots.joined(separator: ", "))\", \"windows\": \(ws.count), \"frames\": \"\(fr.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" }.joined(separator: " | "))\", \"titles\": \"\(ws.map { $0.title }.joined(separator: " | "))\", \"overlap\": \(overlap), \"onScreen\": \(fr.allSatisfy { screen.insetBy(dx: -1, dy: -1).contains($0) }), \"screen\": \"\(Int(screen.width))x\(Int(screen.height))\"}")
                        for w in ws { w.close() }
                        for a in apple { PluginZoom.forget("selftest-\(a.0)"); var d = UserDefaults.standard.dictionary(forKey: PluginZoom.modeKey) ?? [:]; d["selftest-\(a.0)"] = nil; UserDefaults.standard.set(d, forKey: PluginZoom.modeKey) }
                        fflush(stdout); _exit(0)
                    }
                }
                return
            }
            let (name, type, sub, manu) = apple[k]
            let d = AudioComponentDescription(componentType: type, componentSubType: sub, componentManufacturer: manu,
                                              componentFlags: 0, componentFlagsMask: 0)
            AVAudioUnit.instantiate(with: d, options: []) { avUnit, error in
                if let u = avUnit { keep.append(u); try? u.auAudioUnit.allocateRenderResources() }
                guard let unit = avUnit?.auAudioUnit else { print("{\"plugin\": \"\(name)\", \"error\": \"no unit\"}"); next(k + 1); return }
                unit.requestViewController { controller in
                    DispatchQueue.main.async {
                        let key = "selftest-\(name)"
                        PluginZoom.forget(key)
                        var modes = UserDefaults.standard.dictionary(forKey: PluginZoom.modeKey) ?? [:]
                        modes[key] = nil
                        UserDefaults.standard.set(modes, forKey: PluginZoom.modeKey)
                        if let m = ProcessInfo.processInfo.environment["VE22_PLUGWIN_MODE"].flatMap(PluginZoomHost.Mode.init) { PluginZoom.saveMode(key, m) }
                        // As the app does: checked ahead of time in the background, then opened.
                        let ahead = Date()
                        let checkFirst: (@escaping () -> Void) -> Void = { go in if let c = controller { check(controller: c, key: key, go) } else { go() } }
                        checkFirst {
                        let checkedIn = Date().timeIntervalSince(ahead)
                        let w = makeWindow(title: name, key: key, controller: controller, generic: { Text(name) })
                        w.makeKeyAndOrderFront(nil)
                        let openedAt = w.contentLayoutRect.size, openedAlpha = w.alphaValue
                        print(String(format: "{\"ready\": \"%@\", \"checkedAheadSeconds\": %.1f, \"savedMode\": \"%@\", \"openedAt\": \"%.0fx%.0f\", \"openedVisible\": %@}",
                                     name, checkedIn, PluginZoom.savedMode(key)?.rawValue ?? "none (no enlarging needed)", openedAt.width, openedAt.height, openedAlpha == 1 ? "true" : "false"))
                        // Wait with a timer, not a nested run loop: the window's own check runs on the main queue.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                        let host = w.contentView as? PluginZoomHost
                        let gap: CGFloat = (host?.probing ?? false) ? 1 : 0
                        let shot = capture(w, name)
                        print(String(format: "{\"plugin\": \"%@\", \"view\": %@, \"native\": \"%.0fx%.0f\", \"mode\": \"%@\", \"window\": \"%.0fx%.0f\", \"pluginView\": \"%.0fx%.0f\", \"stillChecking\": %.0f, \"snapshot\": \"%@\"}",
                                     name, controller == nil ? "false" : "true", host?.native.width ?? 0, host?.native.height ?? 0, host?.mode.rawValue ?? "-",
                                     w.contentLayoutRect.width, w.contentLayoutRect.height, host?.plugin.frame.width ?? 0, host?.plugin.frame.height ?? 0, gap, shot))
                        print(String(format: "{\"sameSizeLater\": \"%@\", \"was\": \"%.0fx%.0f\", \"now\": \"%.0fx%.0f\", \"unchanged\": %@}", name, openedAt.width, openedAt.height,
                                     w.contentLayoutRect.width, w.contentLayoutRect.height, openedAt == w.contentLayoutRect.size ? "true" : "false"))
                        controllers.append((name, controller))
                        w.close()
                        next(k + 1)
                        }
                        }
                    }
                }
            }
        }
        NSApp.setActivationPolicy(.accessory)
        next(ProcessInfo.processInfo.environment["VE22_PLUGWIN_ONLYALL"] != nil ? apple.count : 0)
    }

    static func closeAll() {
        for w in tiled { w.close() }
        tiled = []
        for window in open.values { window.close() }
        open = [:]
    }
}


/// What the hover card shows about a plug-in: its icon and a few facts.
enum PluginInfo {
    private static var icons: [String: NSImage] = [:]
    private static var components: [String: AVAudioUnitComponent] = [:]

    private static func component(_ p: VE22Plugin) -> AVAudioUnitComponent? {
        if let c = components[p.id] { return c }
        guard let d = AUScanner.description(p) else { return nil }
        let c = AVAudioUnitComponentManager.shared().components(matching: d).first
        components[p.id] = c
        return c
    }

    /// The plug-in's own icon: the Audio Unit's, else its bundle's.
    /// Small pictures of macOS's generic icons, to recognise a plug-in that has none of its own.
    private static let genericIcons: [Data] = {
        let types = ["public.data", "com.apple.bundle", "public.item", "com.apple.audio-unit", "public.folder"]
        var icons = types.map { NSWorkspace.shared.icon(forFileType: $0) }
        icons.append(NSWorkspace.shared.icon(forFileType: NSFileTypeForHFSTypeCode(OSType(kGenericDocumentIcon))))
        return icons.compactMap(thumbnail)
    }()

    private static func thumbnail(_ image: NSImage) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 64, bitsPerPixel: 32) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: 16, height: 16))
        NSGraphicsContext.restoreGraphicsState()
        return rep.bitmapData.map { Data(bytes: $0, count: 16 * 64) }
    }

    private static func isGeneric(_ image: NSImage) -> Bool {
        guard let t = thumbnail(image) else { return false }
        return genericIcons.contains { g in
            // Nearly the same pixels (allowing for scaling differences).
            zip(t, g).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) } < t.count * 4
        }
    }

    static func icon(_ p: VE22Plugin) -> NSImage? {
        if let icon = icons[p.id] { return icon }
        var icon = component(p)?.icon
        if icon == nil, let path = p.path ?? component(p)?.componentURL?.path {
            icon = NSWorkspace.shared.icon(forFile: path)
        }
        // A plug-in without its own icon gets macOS's blank file or bundle: show a waveform instead.
        if let i = icon, isGeneric(i) { return nil }
        if let icon = icon { icons[p.id] = icon }
        return icon
    }

    /// UAD-2 plug-ins run on Universal Audio's DSP hardware; without it each one shows a
    /// "no device" dialog when it loads. (UADx plug-ins run on the Mac and aren't these.)
    static func needsUADHardware(_ p: VE22Plugin) -> Bool {
        let vendor = p.vendor.lowercased()
        guard (vendor == "universal audio" || vendor == "uaudio"), !p.name.lowercased().hasPrefix("uadx") else { return false }
        return p.name.hasPrefix("UAD ") || p.name == "Console Recall" || vendor == "uaudio"
    }

    static var uadHardwareConnected: Bool { PluginLicenses.status.uadDevice != nil }

    static func kind(_ p: VE22Plugin) -> String {
        switch p.auType {
        case kAudioUnitType_MusicEffect?: return "Music effect"
        case kAudioUnitType_Effect?: return "Effect"
        default: return p.format == .vst3 ? "VST3 plug-in" : "Audio Unit"
        }
    }

    /// Sweep results are kept under the Audio Unit a plug-in runs as.
    static func testKey(_ p: VE22Plugin) -> String {
        guard p.format == .vst3, let t = p.auType, let s = p.auSubtype, let m = p.auManufacturer else { return p.id }
        return "AU:\(t)-\(s)-\(m)"
    }
}

/// The card beside a plug-in while the mouse rests on it.
struct PluginHoverCard: View {
    let plugin: VE22Plugin
    @ObservedObject var m: Studio

    private var facts: String {
        let kind = PluginInfo.kind(plugin)
        let category = plugin.category.caseInsensitiveCompare(kind) == .orderedSame ? "" : plugin.category
        return [plugin.format.rawValue, kind, category, plugin.version.isEmpty ? "" : "v" + plugin.version]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                PluginIcon(plugin: plugin, size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(plugin.name).font(.headline).lineLimit(2)
                    Text(plugin.vendor).font(.caption).foregroundColor(.secondary)
                }
            }
            Text(facts).font(.caption).foregroundColor(.secondary)
            if let reason = PluginLicenses.skipReason(plugin) {
                Label(reason == "Needs UAD hardware" ? "Needs UA hardware (Apollo or UAD-2) — none connected" : reason,
                      systemImage: reason.hasPrefix("Needs UAD") ? "cpu" : reason.contains("version") ? "speaker.wave.2" : "lock")
                    .font(.caption).foregroundColor(.orange)
            } else {
                Label(plugin.hostable ? "Runs in the vocal chain" : "Needs its Audio Unit version to run",
                      systemImage: plugin.hostable ? "checkmark.circle" : "exclamationmark.circle")
                    .font(.caption).foregroundColor(plugin.hostable ? .green : .orange)
            }
            // Skipped here for the reason shown above: no "Not tested" line repeating it.
            if PluginLicenses.skipReason(plugin) == nil { PluginTestLine(result: m.pluginTestResult(plugin)) }
        }
        .padding(12)
        .frame(width: 270, alignment: .leading)
    }
}

/// The plug-in's icon, or a waveform when it has none.
struct PluginIcon: View {
    let plugin: VE22Plugin
    var size: CGFloat = 32

    var body: some View {
        Group {
            if let icon = PluginInfo.icon(plugin) {
                Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "waveform").font(.system(size: size * 0.5)).foregroundColor(.secondary)
            }
        }
        .frame(width: size, height: size)
    }
}

/// What the plug-in sweep found, if it has run.
struct PluginTestLine: View {
    let result: (status: String, notes: [String])?

    var body: some View {
        Group {
            if let r = result {
                VStack(alignment: .leading, spacing: 2) {
                    Label(r.status == "pass" ? "Tested: audio passes through properly" : r.status == "warn" ? "Tested: works, with a note"
                            : r.status == "skipped" ? "Not tested" : "Tested: didn't work",
                          systemImage: r.status == "pass" ? "checkmark.seal" : r.status == "warn" ? "exclamationmark.triangle" : r.status == "skipped" ? "minus.circle" : "xmark.octagon")
                        .font(.caption).foregroundColor(r.status == "pass" ? .green : r.status == "warn" ? .yellow : r.status == "skipped" ? .secondary : .red)
                    if !r.notes.isEmpty { Text(r.notes.joined(separator: "; ")).font(.caption2).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true) }
                }
            }
        }
    }
}

/// Shows the hover card beside the view after the mouse rests on it for a moment.
struct PluginHoverModifier: ViewModifier {
    let plugin: VE22Plugin
    let m: Studio
    var edge: Edge = .trailing
    @State private var hovering = false
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                hovering = inside
                if inside {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { if hovering { shown = true } }
                } else {
                    shown = false
                }
            }
            .popover(isPresented: $shown, arrowEdge: edge) { PluginHoverCard(plugin: plugin, m: m) }
    }
}

extension View {
    func pluginHoverCard(_ plugin: VE22Plugin, _ m: Studio, edge: Edge = .trailing) -> some View {
        modifier(PluginHoverModifier(plugin: plugin, m: m, edge: edge))
    }
}

/// What this Mac has for protected plug-ins: iLok (PACE), Steinberg's eLicenser and
/// Steinberg Licensing, and Universal Audio DSP hardware. Tests only load what can run.
struct LicenseStatus: Equatable {
    /// The PACE license service is installed and running (licenses on a USB key, the Mac or iLok Cloud).
    var iLok = false
    var iLokKey = false
    /// "USB key found" or "Soft-eLicenser" when the eLicenser Control Center is installed with a license store.
    var eLicenser: String?
    /// Steinberg Activation Manager (Steinberg Licensing, no key needed).
    var steinbergActivation = false
    /// The Universal Audio DSP device found (Apollo, Satellite, Arrow, Twin, UAD-2), if any.
    var uadDevice: String?
    var checkedHardware = false

    var iLokText: String { iLok ? "found" + (iLokKey ? " (USB key plugged in)" : " (licenses on this Mac or in iLok Cloud)") : "not found" }
    var eLicenserText: String { eLicenser ?? (checkedHardware ? "not found" : "checking…") }
    var uadText: String { uadDevice ?? (checkedHardware ? "none" : "checking…") }
}

enum PluginLicenses {
    private(set) static var status: LicenseStatus = quickCheck(keys: "")

    private static func output(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        // Not waitUntilExit(): it runs the run loop, which can start other work mid-launch.
        while p.isRunning { usleep(1000) }
        return String(decoding: data, as: UTF8.self)
    }

    private static func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    /// `keys`: system_profiler's USB/Thunderbolt/PCI listing, or "" for the fast check.
    private static func quickCheck(keys: String) -> LicenseStatus {
        var s = LicenseStatus()
        let processes = output("/bin/ps", ["-axo", "comm"]).lowercased()
        s.iLok = exists("/Library/Application Support/PACEAntiPiracy") && ["licensedaemon", "ldsvc", "pace license"].contains { processes.contains($0) }
        let lines = keys.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let lower = lines.map { $0.lowercased() }
        s.iLokKey = lower.contains { $0.contains("ilok") }
        // eLicenser: the Control Center plus a USB key or a Soft-eLicenser (a license file on this Mac).
        let elcc = exists("/Applications/eLicenser Control Center.app") || exists("/Library/Application Support/eLicenser")
        let usbKey = lower.contains { l in ["steinberg", "elicenser", "syncrosoft", "viennakey"].contains { l.contains($0) } }
        let softStore = (try? FileManager.default.contentsOfDirectory(atPath: "/Library/Application Support/Syncrosoft"))?.isEmpty == false
        if elcc && usbKey { s.eLicenser = "USB key found" } else if elcc && softStore { s.eLicenser = "Soft-eLicenser" }
        s.steinbergActivation = exists("/Applications/Steinberg Activation Manager.app")
        if AudioDevices.hasUADHardware() { s.uadDevice = "Universal Audio interface" }
        else if let line = lines.first(where: { l in
            let t = l.lowercased()
            return (["apollo", "satellite", "arrow", "uad-2", "uad2"].contains { t.contains($0) } || t.contains("twin") && t.contains("universal audio"))
                && !t.contains("volt")
        }) { s.uadDevice = line.trimmingCharacters(in: CharacterSet(charactersIn: ":")) }
        else if processes.contains("ua mixer engine") { s.uadDevice = "UA Mixer Engine running" }
        return s
    }

    /// The full check (a few seconds, any thread): also USB keys and Thunderbolt/PCI devices.
    @discardableResult static func refresh() -> LicenseStatus {
        var s = quickCheck(keys: output("/usr/sbin/system_profiler", ["SPUSBDataType", "SPThunderboltDataType", "SPPCIDataType"]))
        s.checkedHardware = true
        status = s
        return s
    }

    // MARK: Which protection a plug-in uses

    static let iLokVendors = ["slate digital", "soundtoys", "antares", "eventide", "mcdsp", "sonnox", "universal audio (uadx)"]
    static let eLicenserVendors = ["vienna symphonic library", "vsl"]

    /// "iLok", "eLicenser", "Steinberg Licensing", or "" (none), from the plug-in's own files.
    static func detect(_ p: VE22Plugin) -> String {
        let vendor = p.vendor.lowercased(), name = p.name.lowercased()
        if name.hasPrefix("uadx") || (name.hasPrefix("spark") && vendor.contains("universal audio")) { return "iLok" }
        if let url = bundleURL(p) {
            if exists(url.appendingPathComponent("Contents/__Pace_Eden.bundle").path) { return "iLok" }
            if let exe = Bundle(url: url)?.executableURL, let data = try? Data(contentsOf: exe, options: .alwaysMapped) {
                func has(_ markers: [String]) -> Bool { markers.contains { data.range(of: Data($0.utf8)) != nil } }
                if has(["pace4eden", "paceap", "PACE Anti-Piracy"]) { return "iLok" }
                // Steinberg's own names only: Plugin Alliance's "PluginAllianceLicenser" contains "eLicenser".
                if has(["Syncrosoft", "Synsoft", "Steinberg eLicenser", "eLicenser Control Center"]) { return "eLicenser" }
                if has(["Steinberg Activation", "SteinbergLicensing", "Steinberg Licensing"]) { return "Steinberg Licensing" }
                return ""
            }
        }
        if iLokVendors.contains(where: { vendor.contains($0) }) { return "iLok" }
        if eLicenserVendors.contains(where: { vendor == $0 }) { return "eLicenser" }
        return ""
    }

    private static func bundleURL(_ p: VE22Plugin) -> URL? {
        if let path = p.path { return URL(fileURLWithPath: path) }
        guard let d = AUScanner.description(p) else { return nil }
        return AVAudioUnitComponentManager.shared().components(matching: d).first?.componentURL
    }

    /// Fills in `protection` for plug-ins not checked yet. Returns whether anything changed.
    static func mark(_ plugins: inout [VE22Plugin]) -> Bool {
        var changed = false
        for i in plugins.indices where plugins[i].protection == nil {
            plugins[i].protection = detect(plugins[i])
            changed = true
        }
        return changed
    }

    static func protection(_ p: VE22Plugin) -> String { p.protection ?? detect(p) }
    /// Protected plug-ins may show a license dialog: tests load them last, one at a time.
    static func isProtected(_ p: VE22Plugin) -> Bool { !protection(p).isEmpty }

    // MARK: Plug-ins whose license failed in this app

    private static var problemsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio/license-problems.json")
    }
    static var licenseProblems: [String: String] {
        (try? Data(contentsOf: problemsURL)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }
    static func markLicenseProblem(_ id: String, _ note: String) {
        var all = licenseProblems
        all[id] = note
        try? JSONEncoder().encode(all).write(to: problemsURL, options: .atomic)
    }

    // MARK: Channel versions (Waves and others ship "(m)", "(s)", "(m->s)", "(5->5)"…)

    /// The input is mono (the built-in mic, or one channel of an interface): only mono-input
    /// versions are used. Kept in step with Studio.stereoActive.
    static var monoInput = true

    /// The channel version in a plug-in's name: "m", "s", "m->s", "5->5"… (nil: one version for all).
    static func channelVersion(_ p: VE22Plugin) -> String? {
        guard p.name.hasSuffix(")"), let open = p.name.lastIndex(of: "(") else { return nil }
        let v = p.name[p.name.index(after: open)..<p.name.index(before: p.name.endIndex)].lowercased()
        return ["m", "s", "mono", "stereo"].contains(v) || v.contains("->") ? v : nil
    }

    /// The name without its channel version: "SSLEQ (s)" → "SSLEQ".
    static func baseName(_ p: VE22Plugin) -> String {
        guard channelVersion(p) != nil, let open = p.name.lastIndex(of: "(") else { return p.name }
        return p.name[..<open].trimmingCharacters(in: .whitespaces)
    }

    /// The version of `p` that fits the input: itself when it fits, otherwise the same plug-in's
    /// mono version, "(m->s)" first when `p` gives stereo out (keeps a reverb's width), then "(m)".
    static func fittingVersion(_ p: VE22Plugin, in library: [VE22Plugin]) -> VE22Plugin? {
        guard channelReason(p) != nil else { return p }
        let base = baseName(p)
        let siblings = library.filter { $0.id != p.id && $0.vendor == p.vendor && $0.format == p.format && baseName($0) == base && channelReason($0) == nil }
        let stereoOut = channelVersion(p).map { $0 == "s" || $0 == "stereo" || $0.hasSuffix("->s") } ?? false
        let order = stereoOut ? ["m->s", "m", "mono"] : ["m", "mono", "m->s"]
        for v in order { if let match = siblings.first(where: { channelVersion($0) == v }) { return match } }
        return siblings.first
    }

    /// The same plug-in's stereo-in version ("(s)"), for a place in the chain where the signal is stereo.
    static func stereoVersion(_ p: VE22Plugin, in library: [VE22Plugin]) -> VE22Plugin? {
        let base = baseName(p)
        return library.first { $0.id != p.id && $0.vendor == p.vendor && $0.format == p.format && baseName($0) == base
            && (channelVersion($0) == "s" || channelVersion($0) == "stereo") }
    }

    /// Whether the plug-in turns a mono voice into stereo (or keeps it stereo): "(m->s)", and effects
    /// that spread the sound — reverbs, delays, doublers, chorus, wideners. "(m)" versions never do.
    static func makesStereo(_ p: VE22Plugin) -> Bool {
        if let v = channelVersion(p) {
            if v == "m" || v == "mono" { return false }
            if v.hasSuffix("->s") { return true }
        }
        let text = (p.name + " " + p.category).lowercased()
        return ["verb", "delay", "echo", "doubl", "chorus", "wide", "width", "imager", "stereo", "adt", "flang", "phaser",
                "spread", "ensemble", "chamber", "plate", "hall", "room", "space", "shimmer", "dimension", "micro shift", "h3000"]
            .contains(where: text.contains)
    }

    /// Why a channel version doesn't fit the input: surround always, stereo-input with a mono mic.
    static func channelReason(_ p: VE22Plugin) -> String? {
        guard let v = channelVersion(p) else { return nil }
        if v.contains("->") {
            let parts = v.components(separatedBy: "->")
            if parts.contains(where: { ["5", "6", "7", "8"].contains($0) }) { return "Surround version" }
            if monoInput && parts.first == "s" && hasMonoVersion.contains(familyKey(p)) { return "Stereo version — the mic is mono" }
            return nil
        }
        if monoInput && (v == "s" || v == "stereo") && hasMonoVersion.contains(familyKey(p)) { return "Stereo version — the mic is mono" }
        return nil
    }

    /// Plug-in families (vendor + name without the channel version) that have a mono-input version.
    /// A stereo-only plug-in (S1 Imager, IR-L…) stays usable with a mono mic: it gets the mic on both sides.
    static var hasMonoVersion: Set<String> = []
    static func familyKey(_ p: VE22Plugin) -> String { p.vendor + "|" + p.format.rawValue + "|" + baseName(p) }
    static func noteLibrary(_ plugins: [VE22Plugin]) {
        hasMonoVersion = Set(plugins.filter { p in channelVersion(p).map { $0 == "m" || $0 == "mono" || $0.hasPrefix("m->") } ?? false }.map(familyKey))
    }

    /// Why automatic tests and the picker leave a plug-in out (nil: it can run here).
    static func skipReason(_ p: VE22Plugin) -> String? {
        if let reason = channelReason(p) { return reason }
        if PluginInfo.needsUADHardware(p) && status.uadDevice == nil { return "Needs UAD hardware" }
        if licenseProblems[PluginInfo.testKey(p)] != nil || licenseProblems[p.id] != nil { return "License problem" }
        switch protection(p) {
        case "iLok" where !status.iLok: return "Needs iLok"
        case "eLicenser" where status.eLicenser == nil: return "Needs eLicenser key"
        case "Steinberg Licensing" where !status.steinbergActivation: return "Needs Steinberg Activation Manager"
        default: return nil
        }
    }
}
