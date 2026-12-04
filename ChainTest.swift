import Foundation
import AVFoundation
import AudioToolbox

// The chain test (`--chaintest`, and the Test chain button on the Chain page).
// It proves plug-in chains pass audio correctly, through the same code the live
// audio uses: the rack (applyLayout, moveCell, clearCell, addSlot, setBypass),
// buildChains/PluginChain, and AudioRouter.run, the block loop of every live path.
//
//   1  Known results with Apple's built-in plug-ins (series, bypass, empty slots,
//      reorder/remove, order, levels, stereo, delay reporting, buffer sizes and rates).
//   2  Your own plug-ins: 10 s of a voice-like signal through three of them.
//   3  Live: a click through the speakers and mic, with three sample delays in the chain.
//   4  Apple plug-in combinations: reverb, delay, EQ, compressor, pitch; tails, long run.
//   5  Your plug-ins by type (EQ → compressor → reverb and so on), with the VE-22 in one.

/// One check of the chain test.
struct ChainCheck: Codable, Identifiable, Hashable {
    var id = UUID()
    var part: Int
    var group: String
    var name: String
    var pass: Bool
    var detail: String
    /// Not run, with the reason in `detail` (a license or hardware that isn't here): not a failure.
    var skipped = false
}

/// Test signals and measurements.
enum ChainSignals {
    static func click(_ n: Int, at: Int, amp: Float = 0.5) -> [Float] {
        var x = [Float](repeating: 0, count: n)
        if at < n { x[at] = amp }
        return x
    }

    static func tone(_ hz: Double, amp: Float, seconds: Double, rate: Double, total: Double? = nil) -> [Float] {
        let n = Int(seconds * rate)
        var x = (0..<n).map { amp * Float(sin(2 * Double.pi * hz * Double($0) / rate)) }
        if let total = total { x += [Float](repeating: 0, count: max(0, Int(total * rate) - n)) }
        return x
    }

    /// A sung-vowel-like signal: a gliding pitch with vibrato through three formants,
    /// in syllables with a breath every 2.5 s, peaking at −12 dBFS. Always the same.
    static func voice(seconds: Double, rate: Double, silenceAfter: Double = 0) -> [Float] {
        struct Resonator {
            var b0 = 0.0, a1 = 0.0, a2 = 0.0, y1 = 0.0, y2 = 0.0
            init(_ hz: Double, _ bandwidth: Double, _ rate: Double) {
                let r = exp(-Double.pi * bandwidth / rate)
                a1 = -2 * r * cos(2 * Double.pi * hz / rate); a2 = r * r; b0 = 1 - r
            }
            mutating func run(_ x: Double) -> Double { let y = b0 * x - a1 * y1 - a2 * y2; y2 = y1; y1 = y; return y }
        }
        let n = Int(seconds * rate)
        var f1 = Resonator(700, 110, rate), f2 = Resonator(1220, 120, rate), f3 = Resonator(2600, 160, rate)
        var phase = 0.0
        var noise: UInt32 = 1
        var out = [Float](repeating: 0, count: n + Int(silenceAfter * rate))
        for i in 0..<n {
            let t = Double(i) / rate
            let f0 = 165 + 40 * sin(2 * Double.pi * 0.35 * t) + 3 * sin(2 * Double.pi * 5.5 * t)
            phase += f0 / rate
            if phase >= 1 { phase -= 1 }
            noise = noise &* 1664525 &+ 1013904223
            let source = (1 - 2 * phase) + (Double(noise >> 8) / Double(1 << 24) - 0.5) * 0.05
            let y = f1.run(source) + 0.6 * f2.run(source) + 0.3 * f3.run(source)
            let syllable = max(0, sin(2 * Double.pi * 3 * t)), phrase = fmod(t, 2.5) < 2 ? 1.0 : 0.0
            out[i] = Float(y * syllable * phrase)
        }
        let p = out.map { abs($0) }.max() ?? 1
        return p > 0 ? out.map { $0 * 0.25 / p } : out
    }

    static func rms(_ x: ArraySlice<Float>) -> Float {
        guard !x.isEmpty else { return 0 }
        return (x.reduce(Float(0)) { $0 + $1 * $1 } / Float(x.count)).squareRoot()
    }
    static func rms(_ x: [Float]) -> Float { rms(x[...]) }
    static func peak(_ x: ArraySlice<Float>) -> Float { x.reduce(Float(0)) { max($0, abs($1)) } }
    static func finite(_ x: [Float]) -> Bool { x.allSatisfy { $0.isFinite } }
    static func db(_ v: Float) -> Double { 20 * log10(max(Double(v), 1e-12)) }
    static func slice(_ x: [Float], _ from: Double, _ to: Double, _ rate: Double) -> ArraySlice<Float> {
        let a = min(x.count, max(0, Int(from * rate))), b = min(x.count, max(a, Int(to * rate)))
        return x[a..<b]
    }

    /// How different two signals are: the difference's level relative to `b`, in dB.
    static func differenceDB(_ a: [Float], _ b: [Float]) -> Double {
        let n = min(a.count, b.count)
        guard n > 0 else { return -240 }
        var d: Float = 0, e: Float = 0
        for i in 0..<n { d += (a[i] - b[i]) * (a[i] - b[i]); e += b[i] * b[i] }
        return 10 * log10(max(Double(d), 1e-24) / max(Double(e), 1e-24))
    }

    /// Main pitch by autocorrelation (60 Hz–2 kHz): the shortest lag almost as strong as the best.
    static func pitch(_ x: ArraySlice<Float>, rate: Double) -> Double? {
        let s = Array(x.prefix(8192))
        guard s.count > 2048 else { return nil }
        let minLag = Int(rate / 2000), maxLag = min(Int(rate / 60), s.count / 2)
        var r = [Float](repeating: 0, count: maxLag + 1)
        for lag in minLag...maxLag {
            var dot: Float = 0, e1: Float = 0, e2: Float = 0
            for i in 0..<(s.count - lag) { dot += s[i] * s[i + lag]; e1 += s[i] * s[i]; e2 += s[i + lag] * s[i + lag] }
            r[lag] = e1 > 0 && e2 > 0 ? dot / (e1 * e2).squareRoot() : 0
        }
        guard let best = r.max(), best > 0.5 else { return nil }
        guard let lag = (minLag...maxLag).first(where: { r[$0] >= best * 0.92 && r[$0] >= r[max(minLag, $0 - 1)] && r[$0] >= r[min(maxLag, $0 + 1)] }) else { return nil }
        // Refine between samples.
        let a = r[max(minLag, lag - 1)], b = r[lag], c = r[min(maxLag, lag + 1)]
        let shift = (a - 2 * b + c) != 0 ? Double(0.5 * (a - c) / (a - 2 * b + c)) : 0
        return rate / (Double(lag) + shift)
    }

    /// Reverb decay time (RT60) from an impulse response, by Schroeder integration (T30 fit).
    static func rt60(_ x: [Float], from start: Int, rate: Double) -> Double? {
        guard start < x.count else { return nil }
        var energy = [Double](repeating: 0, count: x.count - start)
        var sum = 0.0
        for i in stride(from: x.count - 1, through: start, by: -1) { sum += Double(x[i] * x[i]); energy[i - start] = sum }
        guard sum > 0 else { return nil }
        func when(_ db: Double) -> Int? { energy.firstIndex { 10 * log10($0 / sum) <= db } }
        guard let a = when(-5), let b = when(-35), b > a else { return nil }
        return Double(b - a) / rate * 2
    }

    /// Level of each 50 ms window, in dB.
    static func envelope(_ x: [Float], rate: Double, window: Double = 0.05) -> [Double] {
        let w = max(1, Int(window * rate))
        return stride(from: 0, to: x.count, by: w).map { db(rms(x[$0..<min(x.count, $0 + w)])) }
    }

    /// Largest second difference (a click shows as a spike) in a range.
    static func spike(_ x: [Float], _ range: Range<Int>) -> Float {
        var worst: Float = 0
        for i in max(2, range.lowerBound)..<min(x.count, range.upperBound) { worst = max(worst, abs(x[i] - 2 * x[i - 1] + x[i - 2])) }
        return worst
    }
}

/// Runs steps one after another; each calls its continuation when finished.
final class ChainTestSteps {
    private var list: [(@escaping () -> Void) -> Void] = []
    func add(_ step: @escaping (@escaping () -> Void) -> Void) { list.append(step) }
    func run(_ done: @escaping () -> Void) {
        guard !list.isEmpty else { done(); return }
        let step = list.removeFirst()
        step { DispatchQueue.main.async { self.run(done) } }
    }
}

/// One offline render through the chain.
struct ChainRender {
    var left: [Float]
    var right: [Float]
    /// The slowest block and the time one block of audio lasts, in seconds.
    var worstBlock: Double
    var blockSeconds: Double
    /// Processing time for each second of audio.
    var perSecond: [Double]
    var total: Double
    /// Every block's processing time, in order.
    var blocks: [Double] = []

    /// Sustained speed: the 99.5th-percentile block after the first half second (a plug-in's
    /// first blocks set things up), and how many blocks took longer than their own duration.
    func sustained(rate: Double) -> (p995: Double, late: Int, count: Int) {
        let skip = Int(0.5 * rate / max(1, blockSeconds * rate))
        let times = blocks.dropFirst(skip).sorted()
        guard !times.isEmpty else { return (0, 0, 0) }
        return (times[min(times.count - 1, Int(Double(times.count) * 0.995))], times.filter { $0 > blockSeconds }.count, times.count)
    }
}

extension Studio {
    static func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    static func applePlugin(_ name: String, _ subtype: String, type: UInt32 = kAudioUnitType_Effect) -> VE22Plugin {
        VE22Plugin(format: .au, name: name, vendor: "Apple", version: "", category: "Effect", path: nil,
                   auType: type, auSubtype: fourCC(subtype), auManufacturer: fourCC("appl"), hostable: true)
    }

    private var chainTestBackupURL: URL { folder.appendingPathComponent("chain-before-test.json") }

    /// Runs the chain test. `parts` picks which (1–5); `names` picks your plug-ins for
    /// part 2; `useChain` tests the plug-ins in your rack in part 2 (the Test chain button).
    /// From the command line (`quit`) it prints the report and quits.
    func runChainTest(parts: Set<Int>, names: [String] = [], useChain: Bool = false, quit: Bool = false) {
        guard !chainTesting else { return }
        chainTesting = true
        chainTestChecks = []
        chainTestStatus = "Testing…"
        if quit { selfTesting = true }
        // A test that was cut short (crash) left your chain in its backup: put it back first.
        restoreChainFromBackup()
        let wasRunning = audioRunning
        if wasRunning { stopAudio() }
        captureChainStates()
        let saved = (chain: chain, layout: chainLayout, low: lowLatencyMode, mode: audioMode, mic: micMode, echo: echoCancellation)
        if let data = try? JSONEncoder().encode(VE22ChainFile(name: chainLayout.joined(separator: "\n"), items: chain)) {
            try? data.write(to: chainTestBackupURL, options: .atomic)
        }
        lowLatencyMode = false
        let userItems = saved.chain
        let started = Date()
        let steps = ChainTestSteps()
        func status(_ s: String) -> (@escaping () -> Void) -> Void { { [weak self] next in self?.chainTestStatus = s; next() } }
        // iLok, eLicenser and UA hardware, checked before each run; a protected plug-in that took
        // the app down last time (license or "Corrupted Binary" dialog) is never loaded again.
        steps.add { [self] next in
            chainTestStatus = "Checking plug-in licenses…"
            if audioDevices.isEmpty { refreshDevices() }
            syncInputChannels()
            DispatchQueue.global(qos: .userInitiated).async {
                let status = PluginLicenses.refresh()
                DispatchQueue.main.async { [self] in
                    licenseStatus = status
                    mergeProtection()
                    if let id = try? String(contentsOf: chainTestLoadingURL, encoding: .utf8), !id.isEmpty {
                        let name = plugins.first { $0.id == id }?.name ?? id
                        PluginLicenses.markLicenseProblem(id, "stopped the app while loading in the chain test")
                        chainCheck(0, "Licenses", "\(name) loads", false, "License problem: it stopped the app last time (license dialog) — not loaded automatically again", skipped: true)
                        try? FileManager.default.removeItem(at: chainTestLoadingURL)
                    }
                    chainCheck(0, "Input", "plug-in versions for the input", true,
                               PluginLicenses.monoInput ? "mono input (\(audioDevice(sourceUID)?.name ?? "mic")): mono versions only — (m), (m->s) and single-version plug-ins"
                                                        : "stereo input: stereo versions too")
                    chainCheck(0, "Licenses", "what's on this Mac", true,
                               "iLok \(status.iLokText); eLicenser \(status.eLicenserText); UAD hardware \(status.uadText); Steinberg Activation Manager \(status.steinbergActivation ? "found" : "not found")")
                    var reasons: [String: [String]] = [:]
                    for p in usablePlugins where p.format == .au { if let r = PluginLicenses.skipReason(p) { reasons[r, default: []].append(p.name) } }
                    for (reason, names) in reasons.sorted(by: { $0.key < $1.key }) {
                        chainCheck(0, "Skipped plug-ins", reason, true, "\(names.count): " + names.sorted().joined(separator: ", "), skipped: true)
                    }
                    next()
                }
            }
        }
        if parts.contains(1) { steps.add(status("Part 1: Apple plug-ins with known results…")); steps.add { [self] in chainTestPart1($0) } }
        if parts.contains(2) {
            steps.add(status("Part 2: your plug-ins…"))
            steps.add { [self] next in
                let picked: [VE22ChainItem]
                if useChain, !userItems.isEmpty {
                    for item in userItems { if let r = PluginLicenses.skipReason(item.plugin) { chainCheck(2, "Your chain", item.plugin.name, true, r, skipped: true) } }
                    picked = userItems.filter { AUScanner.description($0.plugin) != nil && PluginLicenses.skipReason($0.plugin) == nil }.map { var i = $0; i.bypassed = false; return i }
                } else {
                    for name in names {
                        if let p = plugins.first(where: { $0.name.lowercased().contains(name.lowercased()) }), let r = PluginLicenses.skipReason(p) {
                            chainCheck(2, "Your plug-ins", p.name, true, r, skipped: true)
                        }
                    }
                    picked = chainTestPick(names: names).map { VE22ChainItem(plugin: $0, position: .before) }
                }
                guard !picked.isEmpty else {
                    chainCheck(2, "Your plug-ins", "found plug-ins to test", false, "no effect plug-ins in the library that can run (scan first)")
                    next(); return
                }
                chainTestReal(part: 2, group: picked.map { $0.plugin.name }.joined(separator: " → "), items: picked, pedalAfter: nil,
                              tail: false, forgetAfter: !useChain, next)
            }
        }
        if parts.contains(4) { steps.add(status("Part 4: Apple plug-in combinations…")); steps.add { [self] in chainTestPart4($0) } }
        if parts.contains(5) { steps.add(status("Part 5: your plug-ins by type…")); steps.add { [self] in chainTestPart5($0) } }
        if parts.contains(3) { steps.add(status("Part 3: live click through the chain…")); steps.add { [self] in chainTestPart3($0) } }
        if parts.contains(6) { steps.add(status("Part 6: add a plug-in while monitoring…")); steps.add { [self] in chainTestPart6($0) } }
        if parts.contains(7) { steps.add(status("Part 7: a plug-in with long delay while monitoring…")); steps.add { [self] in chainTestPart7($0) } }
        if parts.contains(8) { steps.add(status("Part 8: timing across a chain…")); steps.add { [self] in chainTestPart8($0) } }
        if parts.contains(9) { steps.add(status("Part 9: versions follow the signal…")); steps.add { [self] in chainTestPart9($0) } }
        if parts.contains(10) { steps.add(status("Part 10: stop and start again…")); steps.add { [self] in chainTestPart10($0) } }
        steps.run { [self] in
            // Put everything back as it was.
            beforeChain?.shutdown(); afterChain?.shutdown()
            beforeChain = nil; afterChain = nil
            for item in chain where !userItems.contains(where: { $0.id == item.id }) { PluginEditors.forget(item.id) }
            chain = saved.chain
            chainLayout = saved.layout
            persistLayout(saved.layout)
            persistChain()
            try? FileManager.default.removeItem(at: chainTestBackupURL)
            lowLatencyMode = saved.low
            if audioMode != saved.mode { audioMode = saved.mode }
            micMode = saved.mic
            echoCancellation = saved.echo
            let failed = chainTestChecks.filter { !$0.pass && !$0.skipped }
            let skippedChecks = chainTestChecks.filter { $0.skipped }
            let report: [String: Any] = [
                "version": installedVersion, "date": ISO8601DateFormatter().string(from: Date()),
                "seconds": Date().timeIntervalSince(started), "parts": parts.sorted(),
                "passed": chainTestChecks.count - failed.count - skippedChecks.count, "failed": failed.count,
                "skipped": skippedChecks.map { ["group": $0.group, "plugin": $0.name, "reason": $0.detail] },
                "checks": chainTestChecks.filter { !$0.skipped }.map { ["part": $0.part, "group": $0.group, "check": $0.name, "pass": $0.pass, "detail": $0.detail] as [String: Any] }]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: folder.appendingPathComponent("chain-tests.json"), options: .atomic)
            }
            uploadResults("chain")
            let run = chainTestChecks.count - skippedChecks.count
            chainTestStatus = (failed.isEmpty ? "All \(run) checks passed." : "\(failed.count) of \(run) checks failed.")
                + (skippedChecks.isEmpty ? "" : " \(skippedChecks.count) skipped (license or hardware not here).")
            record("Chain test: " + chainTestStatus)
            chainTesting = false
            if quit {
                print("CHAIN TEST: \(chainTestStatus)")
                for c in failed { print("  ✗ part \(c.part) · \(c.group) · \(c.name): \(c.detail)") }
                fflush(stdout)
                // Give the upload a moment.
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    // _exit: plug-ins' own teardown can crash after the work is done (Guitar Rig 6).
                    CrashWatch.shared.stopCleanly()
                    _exit(failed.isEmpty ? 0 : 1)
                }
            } else if wasRunning {
                startAudio()
            }
        }
    }

    /// Puts back the chain a crashed test left behind.
    private func restoreChainFromBackup() {
        guard let data = try? Data(contentsOf: chainTestBackupURL),
              let file = try? JSONDecoder().decode(VE22ChainFile.self, from: data) else { return }
        chain = file.items
        chainLayout = file.name.isEmpty ? [] : file.name.components(separatedBy: "\n")
        persistLayout(chainLayout)
        persistChain()
        try? FileManager.default.removeItem(at: chainTestBackupURL)
    }

    private var chainTestLoadingURL: URL { folder.appendingPathComponent("chain-test-loading.txt") }

    func chainCheck(_ part: Int, _ group: String, _ name: String, _ pass: Bool, _ detail: String, skipped: Bool = false) {
        chainTestChecks.append(ChainCheck(part: part, group: group, name: name, pass: pass, detail: detail, skipped: skipped))
        var line: [String: Any] = ["part": part, "group": group, "check": name, "pass": pass, "detail": detail]
        if skipped { line["skipped"] = true }
        if let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]), let text = String(data: data, encoding: .utf8) { print(text) }
        fflush(stdout)
    }

    // MARK: - Building and rendering, through the app's own code

    /// Puts `items` in the rack (cells: the layout, "" empty, "VE22" the pedal), builds the
    /// chains the way monitoring does, and sets plug-in parameters. Calls back with success.
    func chainTestBuild(_ items: [VE22ChainItem], cells: [String]? = nil, rate: Double,
                        params: [UUID: [AUParameterAddress: AUValue]] = [:], timeout: Double = 10, done: @escaping (Bool) -> Void) {
        chain = items
        applyLayout(cells ?? items.map { $0.id.uuidString })
        chainTestRebuild(rate: rate, params: params, timeout: timeout, done: done)
    }

    /// Rebuilds the chains from the current rack (after moveCell, clearCell…).
    func chainTestRebuild(rate: Double, params: [UUID: [AUParameterAddress: AUValue]] = [:], timeout: Double = 10, done: @escaping (Bool) -> Void) {
        var finished = false
        buildChains(sourceRate: rate, afterRate: rate, monitoring: false) { [self] in
            guard !finished else { return }
            finished = true
            chainTestSetParams(params)
            done(beforeChain != nil || afterChain != nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            guard !finished else { return }
            finished = true
            done(false)
        }
    }

    var chainTestSlots: [PluginChain.Slot] { (beforeChain?.slots ?? []) + (afterChain?.slots ?? []) }

    func chainTestSetParams(_ params: [UUID: [AUParameterAddress: AUValue]]) {
        for slot in chainTestSlots {
            for (address, value) in params[slot.item.id] ?? [:] { slot.unit.parameterTree?.parameter(withAddress: address)?.value = value }
        }
    }

    func chainTestParam(_ id: UUID, _ address: AUParameterAddress) -> AUValue? {
        chainTestSlots.first { $0.item.id == id }?.unit.parameterTree?.parameter(withAddress: address)?.value
    }

    /// Renders through the built chains in blocks, exactly as a live callback does
    /// (AudioRouter.run), from a clean start (plug-ins reset, bypass settled).
    func chainTestRender(_ inLeft: [Float], _ inRight: [Float]? = nil, block: Int = 256, rate: Double,
                         processor: VE22Processor? = nil, beforeBlock: ((Int) -> Void)? = nil) -> ChainRender {
        let before = beforeChain, after = afterChain
        for slot in (before?.slots ?? []) + (after?.slots ?? []) { slot.unit.reset(); slot.clearInput(); slot.snap() }
        var left = inLeft, right = inRight ?? inLeft
        let mono = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
        defer { mono.deallocate() }
        var worst = 0.0, total = 0.0
        var blocks: [Double] = []
        blocks.reserveCapacity(inLeft.count / block + 1)
        var perSecond = [Double](repeating: 0, count: Int(Double(left.count) / rate) + 1)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                guard let lp = l.baseAddress, let rp = r.baseAddress else { return }
                var i = 0
                while i < l.count {
                    let n = min(block, l.count - i)
                    beforeBlock?(i)
                    let began = mach_absolute_time()
                    AudioRouter.run(lp + i, rp + i, mono, n, before: before, processor: processor, after: after)
                    let used = Double(mach_absolute_time() &- began) * PluginChain.nanosPerTick / 1e9
                    worst = max(worst, used)
                    blocks.append(used)
                    total += used
                    perSecond[min(perSecond.count - 1, Int(Double(i) / rate))] += used
                    i += n
                }
            }
        }
        return ChainRender(left: left, right: right, worstBlock: worst, blockSeconds: Double(block) / rate, perSecond: perSecond, total: total, blocks: blocks)
    }

    /// The same render on another thread, given up after `timeout` seconds (a hung plug-in).
    func chainTestRenderAsync(_ input: [Float], rate: Double, processor: VE22Processor?, timeout: Double, done: @escaping (ChainRender?) -> Void) {
        let group = DispatchGroup()
        var result: ChainRender?
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            result = self.chainTestRender(input, rate: rate, processor: processor)
            group.leave()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = group.wait(timeout: .now() + timeout) == .success
            DispatchQueue.main.async { done(ok ? result : nil) }
        }
    }

    /// Where the biggest sample is, its value, and the biggest of everything else.
    private func clickFound(_ x: [Float]) -> (index: Int, value: Float, rest: Float) {
        guard let i = x.indices.max(by: { abs(x[$0]) < abs(x[$1]) }) else { return (-1, 0, 0) }
        var rest: Float = 0
        for k in x.indices where k != i { rest = max(rest, abs(x[k])) }
        return (i, x[i], rest)
    }

    // MARK: - Part 1: Apple plug-ins with known results

    func chainTestPart1(_ done: @escaping () -> Void) {
        let delayFrames = AUParameterAddress(kSampleDelayParam_DelayFrames)
        let a = VE22ChainItem(plugin: Self.applePlugin("AUSampleDelay", "sdly"), position: .before)
        let b = VE22ChainItem(plugin: Self.applePlugin("AUSampleDelay", "sdly"), position: .before)
        let c = VE22ChainItem(plugin: Self.applePlugin("AUSampleDelay", "sdly"), position: .before)
        let params: [UUID: [AUParameterAddress: AUValue]] = [a.id: [delayFrames: 100], b.id: [delayFrames: 200], c.id: [delayFrames: 300]]
        let at = 100, length = 8192
        let click = ChainSignals.click(length, at: at)
        let steps = ChainTestSteps()
        var rate = 44100.0
        func expectClick(_ group: String, _ name: String, _ delay: Int, _ x: [Float]? = nil) {
            let found = clickFound(x ?? chainTestRender(click, rate: rate).left)
            let pass = found.index == at + delay && abs(found.value - 0.5) < 0.005 && found.rest < 1e-4
            chainCheck(1, group, name, pass, pass ? "click came out at \(delay) samples, same level"
                       : String(format: "click at %d samples (expected %d), level %.3f (expected 0.500), largest other sample %.5f",
                                found.index - at, delay, found.value, found.rest))
        }
        // 1. Series.
        steps.add { [self] next in
            chainTestBuild([a, b, c], rate: rate, params: params) { [self] ok in
                let set = [a, b, c].map { chainTestParam($0.id, delayFrames) ?? -1 }
                guard ok, chainTestSlots.count == 3 else { chainCheck(1, "Series", "3 slots load", false, "the chain didn't build"); next(); return }
                chainCheck(1, "Series", "3 slots load", set == [100, 200, 300], "delays set to \(set.map { Int($0) })")
                expectClick("Series", "100 + 200 + 300 samples in series", 600)
                // 2. Bypass.
                setBypass(b.id, true)
                expectClick("Bypass", "middle slot bypassed", 400)
                setBypass(a.id, true); setBypass(c.id, true)
                expectClick("Bypass", "all three bypassed", 0)
                for item in [a, b, c] { setBypass(item.id, false) }
                expectClick("Bypass", "all three back on", 600)
                // 3. Empty slots, with the rack's own functions: addSlot, then drag the empty slot in.
                addSlot(); moveCell(from: chainLayout.count - 1, to: 1)
                addSlot(); moveCell(from: chainLayout.count - 1, to: 3)
                next()
            }
        }
        steps.add { [self] next in
            let empties = chainLayout.filter { $0.isEmpty }.count
            chainTestRebuild(rate: rate) { [self] ok in
                chainCheck(1, "Empty slots", "rack is plug-in, empty, plug-in, empty, plug-in", ok && chainLayout.count == 5 && empties == 2 && chainLayout[1].isEmpty && chainLayout[3].isEmpty,
                           "layout: " + chainLayout.map { $0.isEmpty ? "empty" : ($0 == a.id.uuidString ? "100" : $0 == b.id.uuidString ? "200" : $0 == c.id.uuidString ? "300" : $0) }.joined(separator: ", "))
                expectClick("Empty slots", "empty slots between them change nothing", 600)
                // 4. Reorder: drag the 300 to the front.
                if let i = chainLayout.firstIndex(of: c.id.uuidString) { moveCell(from: i, to: 0) }
                next()
            }
        }
        steps.add { [self] next in
            chainTestRebuild(rate: rate) { [self] _ in
                let order = chainTestSlots.map { $0.item.id }
                chainCheck(1, "Reorder and remove", "moveCell puts 300 first", order == [c.id, a.id, b.id],
                           "slot order: " + order.map { $0 == a.id ? "100" : $0 == b.id ? "200" : "300" }.joined(separator: " → "))
                expectClick("Reorder and remove", "reordered chain still adds up to 600", 600)
                if let i = chainLayout.firstIndex(of: b.id.uuidString) { clearCell(i) }
                next()
            }
        }
        steps.add { [self] next in
            chainTestRebuild(rate: rate) { [self] _ in
                chainCheck(1, "Reorder and remove", "clearCell removes the 200", chainTestSlots.count == 2 && !chainTestSlots.contains { $0.item.id == b.id },
                           "\(chainTestSlots.count) slots left")
                expectClick("Reorder and remove", "after removing the 200: 400", 400)
                next()
            }
        }
        // 5. Order matters.
        steps.add { [self] next in
            let lp = VE22ChainItem(plugin: Self.applePlugin("AULowpass", "lpas"), position: .before)
            let dist = VE22ChainItem(plugin: Self.applePlugin("AUDistortion", "dist"), position: .before)
            let tone = ChainSignals.tone(1000, amp: 0.5, seconds: 0.5, rate: rate)
            chainTestBuild([lp, dist], rate: rate, params: [lp.id: [AUParameterAddress(kLowPassParam_CutoffFrequency): 800]]) { [self] ok1 in
                let first = chainTestRender(tone, rate: rate).left
                chainTestBuild([dist, lp], rate: rate) { [self] ok2 in
                    let second = chainTestRender(tone, rate: rate).left
                    let diff = ChainSignals.differenceDB(first, second)
                    chainCheck(1, "Order", "AULowpass → AUDistortion differs from AUDistortion → AULowpass", ok1 && ok2 && diff > -40 && ChainSignals.rms(first) > 1e-4 && ChainSignals.rms(second) > 1e-4,
                               String(format: "outputs differ by %.1f dB (levels %.1f and %.1f dBFS)", diff, ChainSignals.db(ChainSignals.rms(first)), ChainSignals.db(ChainSignals.rms(second))))
                    PluginEditors.forget(lp.id); PluginEditors.forget(dist.id)
                    next()
                }
            }
        }
        // 6. Levels.
        steps.add { [self] next in
            let limiter = VE22ChainItem(plugin: Self.applePlugin("AUPeakLimiter", "lmtr"), position: .before)
            let loud = ChainSignals.tone(1000, amp: 2, seconds: 1, rate: rate)
            chainTestBuild([limiter], rate: rate) { [self] ok in
                let out = chainTestRender(loud, rate: rate).left
                let settled = ChainSignals.peak(out[Int(0.05 * rate)...])
                chainCheck(1, "Levels", "AUPeakLimiter keeps a +6 dBFS tone under its 0 dBFS ceiling", ok && settled <= 1.001 && ChainSignals.finite(out),
                           String(format: "input peak +6.0 dBFS, output peak %+.2f dBFS after the first 50 ms", ChainSignals.db(settled)))
                // 8. Delay reporting, with a plug-in that reports look-ahead.
                let quiet = ChainSignals.click(length, at: at, amp: 0.05)
                let found = clickFound(chainTestRender(quiet, rate: rate).left)
                let reported = (beforeChain?.latency ?? 0) * rate
                chainCheck(1, "Delay reporting", "AUPeakLimiter's reported delay matches its measured delay", ok && abs(Double(found.index - at) - reported) <= 1,
                           String(format: "reported %.1f samples, measured %d", reported, found.index - at))
                PluginEditors.forget(limiter.id)
                next()
            }
        }
        // 7. Stereo, and delay reporting for the three sample delays.
        steps.add { [self] next in
            chainTestBuild([a, b, c], rate: rate, params: params) { [self] _ in
                let silence = [Float](repeating: 0, count: length)
                let leftOnly = chainTestRender(click, silence, rate: rate)
                let rightOnly = chainTestRender(silence, click, rate: rate)
                let l = clickFound(leftOnly.left), leakR = ChainSignals.peak(leftOnly.right[...])
                let r = clickFound(rightOnly.right), leakL = ChainSignals.peak(rightOnly.left[...])
                chainCheck(1, "Stereo", "a click on the left comes out left only", l.index == at + 600 && leakR < 1e-6,
                           String(format: "left at %d samples, right channel peak %.1f dBFS", l.index - at, ChainSignals.db(leakR)))
                chainCheck(1, "Stereo", "a click on the right comes out right only (no swap)", r.index == at + 600 && leakL < 1e-6,
                           String(format: "right at %d samples, left channel peak %.1f dBFS", r.index - at, ChainSignals.db(leakL)))
                // A sample delay is an effect (the delay is the sound), not look-ahead: it reports no
                // latency, as in any DAW, so delay compensation leaves it alone.
                let reported = (beforeChain?.latency ?? 0) * rate
                chainCheck(1, "Delay reporting", "3 sample delays report no look-ahead (their 600-sample delay is the effect)", reported == 0,
                           String(format: "reported %.1f samples of look-ahead; the 600-sample delay is measured above", reported))
                next()
            }
        }
        // 9. Buffer sizes and sample rates.
        for r in [44100.0, 48000.0] {
            steps.add { [self] next in
                rate = r
                chainTestBuild([a, b, c], rate: r, params: params) { [self] ok in
                    let tone = ChainSignals.tone(997, amp: 0.5, seconds: 0.5, rate: r)
                    var lines: [String] = [], pass = ok
                    for block in [64, 128, 256, 512] {
                        let found = clickFound(chainTestRender(click, block: block, rate: r).left)
                        let out = chainTestRender(tone, block: block, rate: r).left
                        var err: Float = 0
                        for i in 600..<out.count { err = max(err, abs(out[i] - tone[i - 600])) }
                        let good = found.index == at + 600 && abs(found.value - 0.5) < 0.005 && err < 1e-5
                        pass = pass && good
                        lines.append(String(format: "%d: click %d, max error %.1e", block, found.index - at, err))
                    }
                    chainCheck(1, "Buffer sizes", String(format: "600 samples at buffers 64–512, %.1f kHz, no gaps between blocks", r / 1000), pass, lines.joined(separator: "; "))
                    next()
                }
            }
        }
        steps.run { [self] in
            for item in [a, b, c] { PluginEditors.forget(item.id) }
            done()
        }
    }

    // MARK: - Part 2 and 5: real plug-ins

    /// Effect plug-ins in your library that can run: switched on, an Audio Unit (VST3s
    /// through their AU twin), not needing UA hardware, not Apple's, and not failed in the sweep.
    func chainTestEligible() -> [VE22Plugin] {
        let effectTypes: Set<UInt32> = [kAudioUnitType_Effect, kAudioUnitType_MusicEffect]
        let sweep = (try? Data(contentsOf: folder.appendingPathComponent("plugin-audio-tests.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["plugins"] as? [String: [String: Any]] ?? [:]
        var seen = Set<String>()
        let pool = plugins.filter { p in
            p.format == .au && effectTypes.contains(p.auType ?? 0) && !pluginsOff.contains(p.id) && p.vendor != "Apple"
                && PluginLicenses.skipReason(p) == nil && (sweep[p.id]?["status"] as? String).map { $0 == "pass" || $0 == "warn" } ?? true
                && seen.insert(p.id).inserted
        }
        // Copy-protected plug-ins last: a license dialog then can't hold up the rest.
        return pool.filter { !PluginLicenses.isProtected($0) } + pool.filter { PluginLicenses.isProtected($0) }
    }

    /// Part 2's plug-ins: the ones named (by name, any part), else the first three.
    func chainTestPick(names: [String]) -> [VE22Plugin] {
        let pool = chainTestEligible()
        guard !names.isEmpty else { return Array(pool.prefix(3)) }
        return names.compactMap { name in
            pool.first { $0.name.lowercased() == name.lowercased() } ?? pool.first { $0.name.lowercased().contains(name.lowercased()) }
        }
    }

    /// Loads plug-ins one at a time (skipping any that hang over 10 s), chains them
    /// (with the VE-22 after `pedalAfter` slots when given), and runs the checks.
    func chainTestReal(part: Int, group: String, items: [VE22ChainItem], pedalAfter: Int?, tail: Bool,
                       forgetAfter: Bool = true, _ done: @escaping () -> Void) {
        let rate = 44100.0
        var loaded: [VE22ChainItem] = []
        let steps = ChainTestSteps()
        for item in items {
            steps.add { [self] next in
                var finished = false
                let began = Date()
                // If its license dialog takes the app down, the next run marks it "License problem".
                let protected = PluginLicenses.isProtected(item.plugin)
                if protected { try? item.plugin.id.write(to: chainTestLoadingURL, atomically: true, encoding: .utf8) }
                PluginChain.make([item], sampleRate: rate) { [self] one, problems in
                    guard !finished else { return }
                    finished = true
                    if protected { try? FileManager.default.removeItem(at: chainTestLoadingURL) }
                    one?.shutdown()
                    if one != nil { loaded.append(item) } else {
                        chainCheck(part, group, "\(item.plugin.name) loads", false, problems.first ?? "couldn't load")
                    }
                    record(String(format: "Chain test: loaded %@ in %.1f s", item.plugin.name, Date().timeIntervalSince(began)))
                    next()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [self] in
                    guard !finished else { return }
                    finished = true
                    if protected {
                        // A protected plug-in stuck loading is waiting on a license dialog.
                        try? FileManager.default.removeItem(at: chainTestLoadingURL)
                        PluginLicenses.markLicenseProblem(item.plugin.id, "still loading after 10 s in the chain test (license dialog)")
                        chainCheck(part, group, "\(item.plugin.name) loads", false, "License problem: still loading after 10 s (a license dialog?) — skipped, not loaded automatically again", skipped: true)
                        next(); return
                    }
                    chainCheck(part, group, "\(item.plugin.name) loads", false, "still loading after 10 s — skipped")
                    next()
                }
            }
        }
        steps.add { [self] next in
            guard !loaded.isEmpty else { next(); return }
            var cells = loaded.map { $0.id.uuidString }
            var processor: VE22Processor?
            if let k = pedalAfter {
                cells.insert(Self.pedalCell, at: min(k, cells.count))
                processor = VE22Processor(sampleRate: rate)
                processor?.update(.from(device))
            }
            chainTestBuild(loaded, cells: cells, rate: rate) { [self] ok in
                guard ok else { chainCheck(part, group, "chain builds", false, chainStatus); next(); return }
                let voice = ChainSignals.voice(seconds: 10, rate: rate)
                chainTestRenderAsync(voice, rate: rate, processor: processor, timeout: 20) { [self] result in
                    guard let out = result else {
                        chainCheck(part, group, "processes 10 s without hanging", false, "still processing after 20 s — a plug-in hung")
                        next(); return
                    }
                    let level = ChainSignals.rms(out.left), peak = max(ChainSignals.peak(out.left[...]), ChainSignals.peak(out.right[...]))
                    let finite = ChainSignals.finite(out.left) && ChainSignals.finite(out.right)
                    chainCheck(part, group, "not silent", level > 1e-4, String(format: "output %.1f dBFS RMS (input %.1f)", ChainSignals.db(level), ChainSignals.db(ChainSignals.rms(voice))))
                    chainCheck(part, group, "no NaN or infinity", finite, finite ? "all samples are numbers" : "the output has NaN or infinite samples")
                    chainCheck(part, group, "no clipping", peak < 1, String(format: "peak %+.1f dBFS", ChainSignals.db(peak)))
                    let cpu = out.total / (Double(voice.count) / rate)
                    // Judged on sustained speed: offline blocks run on an ordinary thread, so a lone slow
                    // block is the Mac doing something else; live audio runs on a real-time thread.
                    let speed = out.sustained(rate: rate)
                    chainCheck(part, group, "keeps up in real time", speed.p995 < out.blockSeconds && Double(speed.late) < Double(speed.count) * 0.005,
                               String(format: "99.5%% of 256-sample blocks within %.2f ms of %.2f ms; %d of %d late (slowest %.2f ms); total CPU %.1f%%; ",
                                      speed.p995 * 1000, out.blockSeconds * 1000, speed.late, speed.count, out.worstBlock * 1000, cpu * 100)
                               + chainTestSlots.map { String(format: "%@ %.1f%%", $0.item.plugin.name, $0.cost * 100) }.joined(separator: ", "))
                    // Each slot changes the sound: the output with it on versus with it bypassed.
                    let short = Array(voice.prefix(Int(3 * rate)))
                    let reference = chainTestRender(short, rate: rate, processor: processor).left
                    for slot in chainTestSlots {
                        slot.bypassed = true
                        let without = chainTestRender(short, rate: rate, processor: processor).left
                        slot.bypassed = false
                        let diff = ChainSignals.differenceDB(reference, without)
                        // Some plug-ins pass audio untouched at their default settings (a flat EQ, a tuner
                        // with no key, Melodyne before a transfer): fine, as long as they rendered.
                        let rendered = slot.failedRenders == 0 && slot.lastStatus == noErr
                        chainCheck(part, group, "\(slot.item.plugin.name) processes the audio", diff > -60 || rendered,
                                   diff > -60 ? String(format: "changes the sound: %.1f dB difference on vs bypassed", diff)
                                   : rendered ? String(format: "renders without errors but leaves the audio as it is at its default settings (%.0f dB difference)", diff)
                                   : "its renders failed (error \(slot.lastStatus), \(slot.failedRenders) times): the audio passes it untouched")
                    }
                    if tail { chainTestTail(part: part, group: group, rate: rate, processor: processor) }
                    next()
                }
            }
        }
        steps.run { [self] in
            if forgetAfter { for item in loaded { PluginEditors.forget(item.id) } }
            done()
        }
    }

    /// A chain with a reverb or delay keeps sounding after the voice stops, and dies away.
    private func chainTestTail(part: Int, group: String, rate: Double, processor: VE22Processor?) {
        let input = ChainSignals.voice(seconds: 2, rate: rate, silenceAfter: 4)
        let out = chainTestRender(input, rate: rate, processor: processor).left
        let during = ChainSignals.db(ChainSignals.rms(ChainSignals.slice(out, 0, 2, rate)))
        let after = ChainSignals.db(ChainSignals.rms(ChainSignals.slice(out, 2.05, 2.5, rate)))
        let end = ChainSignals.db(ChainSignals.rms(ChainSignals.slice(out, 5.5, 6, rate)))
        chainCheck(part, group, "tail rings on after the voice stops", after - during > -60 && end < after,
                   String(format: "voice %.1f dBFS; 50–500 ms after it stops %.1f dBFS; 3.5 s later %.1f dBFS", during, after, end))
    }

    // MARK: - Part 3: live

    /// Live, and silent: the click goes into the live input callback (where the mic enters the
    /// app), through the three sample delays and out to the output stage, which plays silence.
    /// Nothing is heard; the mic stays on, so it's the real live path with real input around it.
    func chainTestPart3(_ done: @escaping () -> Void) {
        let delayFrames = AUParameterAddress(kSampleDelayParam_DelayFrames)
        let items = (0..<3).map { _ in VE22ChainItem(plugin: Self.applePlugin("AUSampleDelay", "sdly"), position: .before) }
        let params = Dictionary(uniqueKeysWithValues: zip(items.map { $0.id }, [100, 200, 300].map { [delayFrames: AUValue($0)] }))
        let group = "Live"
        if audioDevices.isEmpty { refreshDevices() }
        guard audioDevice(monitorUID) != nil, let input = audioDevice(sourceUID) else {
            chainCheck(3, group, "click through the live chain", false, "choose an input and an output first"); done(); return
        }
        // The plain mic, nothing else in the path: the VE-22 and voice processing are off for this check.
        if audioMode != .direct { audioMode = .direct }
        micMode = .performance
        echoCancellation = false
        let wasSilent = LoopTest.startSilent
        LoopTest.startSilent = true
        chainTestBuild(items, rate: AudioRouter.sampleRate(of: input), params: params) { [self] _ in
            startAudio()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [self] in
                guard audioRunning, let loop = router.loopTest else {
                    LoopTest.startSilent = wasSilent
                    chainCheck(3, group, "click through the live chain", false, "audio didn't start: \(audioStatus)")
                    done(); return
                }
                let set = items.map { chainTestParam($0.id, delayFrames) ?? -1 }
                loop.start(Studio.toneBurst(sampleRate: loop.sampleRate), internalLoop: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [self] in
                    let processed = loop.takeProcessed()
                    let output = loop.take()
                    let rate = loop.sampleRate
                    let hardware = audioHealth.hardware
                    let sent = loop.sentPeak
                    stopAudio()
                    LoopTest.startSilent = wasSilent
                    chainCheck(3, group, "nothing was played through the speakers", sent == 0,
                               sent == 0 ? "the output got pure silence the whole time" : String(format: "the output got sound: peak %.1f dBFS", ChainSignals.db(sent)))
                    for item in items { PluginEditors.forget(item.id) }
                    guard loop.injectedFrame >= 0, let p = Studio.findBurstIndex(in: processed, sampleRate: rate) else {
                        chainCheck(3, group, "the click comes out of the live chain 600 samples later", false,
                                   "no click after the chain (delays set to \(set.map { Int($0) }))")
                        done(); return
                    }
                    let extra = p - loop.injectedFrame
                    chainCheck(3, group, "the click comes out of the live chain 600 samples later", extra == 600,
                               "\(extra) samples (\(String(format: "%.1f", Double(extra) / rate * 1000)) ms) at \(Int(rate)) Hz; delays set to \(set.map { Int($0) })")
                    guard let k = Studio.findBurstIndex(in: output, sampleRate: rate), loop.recordStart > 0, loop.injectedAt > 0 else {
                        chainCheck(3, group, "the click reaches the output", false, "the click didn't reach the output stage")
                        done(); return
                    }
                    let inside = Double(AudioConvertHostTimeToNanos(loop.recordStart)) / 1e9 + Double(k) / rate
                        - Double(AudioConvertHostTimeToNanos(loop.injectedAt)) / 1e9
                    let chainMs = Double(extra) / rate * 1000
                    chainCheck(3, group, "the click reaches the output (nothing played)", inside * 1000 >= chainMs - 1,
                               String(format: "input → output inside the app %.1f ms (the chain's %.1f ms plus buffering), plus %.1f ms the devices report: %.1f ms from mic to ears",
                                      inside * 1000, chainMs, hardware * 1000, (inside + hardware) * 1000))
                    done()
                }
            }
        }
    }

    // MARK: - Part 6: adding a plug-in while monitoring runs

    /// Monitoring on with an empty chain and no VE-22 ("Nothing (dry)"); then AUDelay goes in
    /// through the rack's own add (the Vocal chain page's double-click) while it runs. A click put
    /// into the live input (silent: nothing is played) must come out dry and again 250 ms later.
    func chainTestPart6(_ done: @escaping () -> Void) {
        let group = "Live add"
        if audioDevices.isEmpty { refreshDevices() }
        guard audioDevice(monitorUID) != nil, audioDevice(sourceUID) != nil else {
            chainCheck(6, group, "add a plug-in while monitoring", false, "choose an input and an output first"); done(); return
        }
        if audioMode != .direct { audioMode = .direct }
        micMode = .performance
        echoCancellation = false
        let wasSilent = LoopTest.startSilent
        LoopTest.startSilent = true
        PluginEditors.forgetAll()
        chain = []
        chainLayout = []
        fixLayout()
        persistChain()
        func finish() {
            if audioRunning { stopAudio() }
            LoopTest.startSilent = wasSilent
            done()
        }
        startAudio()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [self] in
            guard audioRunning else {
                chainCheck(6, group, "monitoring starts with no VE-22", false, "audio didn't start: \(audioStatus)"); finish(); return
            }
            chainCheck(6, group, "monitoring runs dry (no VE-22)", true, "path \(router.path), \(audioMode.rawValue), empty chain")
            let delay = plugins.first { $0.name == "AUDelay" && $0.vendor == "Apple" } ?? Self.applePlugin("AUDelay", "dely")
            if !plugins.contains(where: { $0.id == delay.id }) { plugins.append(delay) }
            addPlugins([delay.id])
            guard let item = chain.first(where: { $0.plugin.id == delay.id }) else {
                chainCheck(6, group, "AUDelay goes into the chain", false, "the rack didn't add it"); finish(); return
            }
            // The running audio must pick it up by itself.
            let began = Date()
            func waitForSlot() {
                if audioRunning, let slot = router.before?.slot(for: item.id) ?? router.after?.slot(for: item.id) {
                    chainCheck(6, group, "the running audio picks up the new plug-in", true,
                               String(format: "rebuilt in %.1f s; path %@; before %d slot(s), after %d", Date().timeIntervalSince(began), router.path,
                                      router.before?.slots.count ?? 0, router.after?.slots.count ?? 0))
                    measure(slot)
                } else if Date().timeIntervalSince(began) > 8 {
                    chainCheck(6, group, "the running audio picks up the new plug-in", false,
                               "after 8 s: audio \(audioRunning ? "running" : "stopped"), before \(router.before?.slots.count ?? 0) slot(s)")
                    finish()
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { waitForSlot() }
                }
            }
            func measure(_ slot: PluginChain.Slot) {
                let tree = slot.unit.parameterTree
                tree?.parameter(withAddress: AUParameterAddress(kDelayParam_DelayTime))?.value = 0.25
                tree?.parameter(withAddress: AUParameterAddress(kDelayParam_Feedback))?.value = 0
                tree?.parameter(withAddress: AUParameterAddress(kDelayParam_WetDryMix))?.value = 50
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                    guard let loop = router.loopTest else { finish(); return }
                    let rendersBefore = slot.renders
                    let rate = loop.sampleRate
                    loop.start(Studio.toneBurst(sampleRate: rate), internalLoop: true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [self] in
                        let processed = loop.takeProcessed()
                        let renders = slot.renders - rendersBefore
                        let sent = loop.sentPeak
                        let note = slotNotes[item.id]
                        let live = chainLive
                        chainCheck(6, group, "AUDelay renders in the live audio", renders > 0 && slot.lastStatus == noErr,
                                   "\(renders) render calls in 1 s, last status \(slot.lastStatus)" + (note.map { "; tile says: \($0)" } ?? ""))
                        chainCheck(6, group, "status bar", live.contains("processing"), live.isEmpty ? "(empty)" : live)
                        chainCheck(6, group, "nothing was played through the speakers", sent == 0,
                                   sent == 0 ? "the output got pure silence" : String(format: "peak %.1f dBFS", ChainSignals.db(sent)))
                        let start = max(0, loop.injectedFrame - 64)
                        let dryEnd = min(processed.count, loop.injectedFrame + Int(0.1 * rate))
                        guard loop.injectedFrame >= 0, dryEnd > start,
                              let dry = Studio.findBurstIndex(in: Array(processed[start..<dryEnd]), sampleRate: rate).map({ $0 + start }) else {
                            chainCheck(6, group, "the click comes through", false, "no click in the output after the chain"); finish(); return
                        }
                        let from = dry + Int(0.1 * rate), to = min(processed.count, dry + Int(0.5 * rate))
                        let echo = to > from ? Studio.findBurstIndex(in: Array(processed[from..<to]), sampleRate: rate).map { $0 + from } : nil
                        let gap = echo.map { Double($0 - dry) / rate * 1000 } ?? 0
                        let burst = Studio.toneBurst(sampleRate: rate).count
                        let echoLevel = echo.map { ChainSignals.db(ChainSignals.peak(processed[$0..<min(processed.count, $0 + burst)])) } ?? -200
                        let dryLevel = ChainSignals.db(ChainSignals.peak(processed[dry..<min(processed.count, dry + burst)]))
                        chainCheck(6, group, "the echo comes out 250 ms later (OUT differs from IN)", echo != nil && abs(gap - 250) < 3 && echoLevel > dryLevel - 12,
                                   echo == nil ? "no echo after the click" : String(format: "echo %.1f ms after the click, %.1f dB vs the click's %.1f dB", gap, echoLevel, dryLevel))
                        chainCheck(6, group, "adding it didn't restart the audio", router.starts == startsAtBegin,
                                   "audio started \(router.starts - startsAtBegin + 1) time(s)")
                        addSecond(slot)
                    }
                }
            }
            // A second plug-in while AUDelay runs: AUDelay keeps the same running slot (never reloaded),
            // keeps rendering through the change, and nothing restarts. Then AUDelay is taken out.
            func addSecond(_ first: PluginChain.Slot) {
                let limiter = Self.applePlugin("AUPeakLimiter", "lmtr")
                if !plugins.contains(where: { $0.id == limiter.id }) { plugins.append(limiter) }
                _ = router.finish.takeDiff()
                let rendersBefore = first.renders
                addPlugins([limiter.id])
                guard let second = chain.first(where: { $0.plugin.id == limiter.id }) else {
                    chainCheck(6, group, "a second plug-in goes in while the first runs", false, "the rack didn't add it"); finish(); return
                }
                let began = Date()
                func wait() {
                    if let s2 = router.before?.slot(for: second.id) {
                        let same = router.before?.slot(for: item.id) === first
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                            chainCheck(6, group, "a second plug-in joins the running audio", s2.renders > 0,
                                       String(format: "in %.1f s, %d render calls", Date().timeIntervalSince(began), s2.renders))
                            chainCheck(6, group, "the first plug-in keeps running untouched", same && first.renders > rendersBefore,
                                       "same slot: \(same), \(first.renders - rendersBefore) render calls meanwhile")
                            let diff = router.finish.takeDiff()
                    let afterChain = router.afterChainCheck.takeDiff(), afterRing = router.outputCheck.takeDiff()
                    func db(_ x: Float) -> String { x > 1e-7 ? String(format: "%.0f dB", 20 * log10(x)) : "=" }
                            chainCheck(6, group, "left and right stay identical (mono mic)", diff < 1e-5,
                                       diff < 1e-5 ? "L = R at the output" : String(format: "L/R differ %.0f dB", 20 * log10(diff)))
                            removeFirst(first, s2)
                        }
                    } else if Date().timeIntervalSince(began) > 8 {
                        chainCheck(6, group, "a second plug-in joins the running audio", false, "not in the audio after 8 s"); finish()
                    } else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { wait() } }
                }
                wait()
            }
            func removeFirst(_ first: PluginChain.Slot, _ s2: PluginChain.Slot) {
                let rendersBefore = s2.renders
                removeFromChain(item.id)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
                    let gone = router.before?.slot(for: item.id) == nil
                    let kept = router.before?.slot(for: s2.item.id) === s2
                    chainCheck(6, group, "taking a plug-in out works live", gone && kept && s2.renders > rendersBefore,
                               "AUDelay \(gone ? "gone" : "still there"), limiter same slot \(kept), \(s2.renders - rendersBefore) render calls")
                    chainCheck(6, group, "nothing restarted the audio", router.starts == startsAtBegin, "audio started \(router.starts - startsAtBegin + 1) time(s)")
                    finish()
                }
            }
            let startsAtBegin = router.starts
            waitForSlot()
        }
    }

    // MARK: - Part 7: a plug-in over 10 ms while monitoring

    /// AUPeakLimiter pretending to hold the voice back 25 ms while monitoring: it must keep processing
    /// (live performance: every effect reaches the audience), with its delay compensated, shown on its tile
    /// and warned about. Your Low Latency setting is put back afterwards.
    func chainTestPart7(_ done: @escaping () -> Void) {
        let group = "Long delay while monitoring"
        if audioDevices.isEmpty { refreshDevices() }
        guard audioDevice(monitorUID) != nil, audioDevice(sourceUID) != nil else {
            chainCheck(7, group, "plug-in over 10 ms", false, "choose an input and an output first"); done(); return
        }
        let wasLowLatency = lowLatencyMode
        lowLatencyMode = false
        if audioMode != .direct { audioMode = .direct }
        micMode = .performance
        echoCancellation = false
        let wasSilent = LoopTest.startSilent
        LoopTest.startSilent = true
        PluginEditors.forgetAll()
        let limiter = Self.applePlugin("AUPeakLimiter", "lmtr")
        PluginChain.Slot.testDelayMs[limiter.name] = 25
        if !plugins.contains(where: { $0.id == limiter.id }) { plugins.append(limiter) }
        let item = VE22ChainItem(plugin: limiter, position: .before)
        chain = [item]
        chainLayout = []
        fixLayout()
        persistChain()
        func finish() {
            if audioRunning { stopAudio() }
            PluginChain.Slot.testDelayMs = [:]
            // The simulated delay isn't AUPeakLimiter's real one: don't keep it for its tile.
            knownDelays[limiter.id] = nil
            UserDefaults.standard.set(knownDelays, forKey: "VE22KnownDelays")
            lowLatencyMode = wasLowLatency
            UserDefaults.standard.set(wasLowLatency, forKey: "VE22LowLatency")
            LoopTest.startSilent = wasSilent
            done()
        }
        startAudio()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [self] in
            guard audioRunning, let slot = router.before?.slot(for: item.id) ?? router.after?.slot(for: item.id) else {
                chainCheck(7, group, "monitoring runs with the plug-in", false, "audio \(audioRunning ? "running" : "stopped"): \(audioStatus)"); finish(); return
            }
            let rate = router.before?.sampleRate ?? 44100
            let ms = Double(slot.delayFrames(sampleRate: rate)) / rate * 1000
            chainCheck(7, group, "its delay is measured", abs(ms - 25) < 1, String(format: "%.1f ms", ms))
            chainCheck(7, group, "it keeps processing (the audience hears every effect)", !slot.bypassed && slot.bypassReason == nil,
                       slot.bypassed ? "bypassed: \(slot.bypassReason ?? "")" : "on, \(slot.renders) render calls")
            chainCheck(7, group, "Low Latency Mode isn't switched on by itself", !lowLatencyMode, lowLatencyMode ? "it turned on" : "left as it was (off)")
            chainCheck(7, group, "its delay is compensated", slot.dryDelay == slot.delayFrames(sampleRate: rate), "\(slot.dryDelay) frames")
            chainCheck(7, group, "the status warns that it's late", chainStatus.contains("Late:"), chainStatus.isEmpty ? "(empty)" : chainStatus)
            let shown = slotDelays[item.id] ?? 0
            chainCheck(7, group, "its tile shows the delay", abs(shown - 25) < 1, String(format: "+%.1f ms", shown))
            finish()
        }
    }

    // MARK: - Part 4: Apple combinations

    func chainTestPart4(_ done: @escaping () -> Void) {
        let rate = 44100.0
        let wet = AUParameterAddress(kReverbParam_DryWetMix)
        let reverb = VE22ChainItem(plugin: Self.applePlugin("AUMatrixReverb", "mrev"), position: .before)
        let delay = VE22ChainItem(plugin: Self.applePlugin("AUDelay", "dely"), position: .before)
        let eq = VE22ChainItem(plugin: Self.applePlugin("AUNBandEQ", "nbeq"), position: .before)
        let comp = VE22ChainItem(plugin: Self.applePlugin("AUDynamicsProcessor", "dcmp"), position: .before)
        let pitch = VE22ChainItem(plugin: Self.applePlugin("AUNewTimePitch", "nutp", type: kAudioUnitType_FormatConverter), position: .before)
        let delayParams: [AUParameterAddress: AUValue] = [AUParameterAddress(kDelayParam_WetDryMix): 50, AUParameterAddress(kDelayParam_DelayTime): 0.3,
                                                          AUParameterAddress(kDelayParam_Feedback): 30]
        let at = 1000
        let steps = ChainTestSteps()
        // Reverb alone.
        steps.add { [self] next in
            chainTestBuild([reverb], rate: rate, params: [reverb.id: [wet: 100]]) { [self] ok in
                let g = "Reverb alone"
                let click = ChainSignals.click(Int(6 * rate), at: at)
                let out = chainTestRender(click, rate: rate).left
                let env = ChainSignals.envelope(out, rate: rate)
                let top = env.indices.max { env[$0] < env[$1] } ?? 0
                var rises = 0
                for i in min(top + 4, env.count)..<env.count where env[i] > env[i - 1] + 3 && env[i] > -100 { rises += 1 }
                let topDB = env.isEmpty ? -240 : env[top]
                let endDB = ChainSignals.db(ChainSignals.rms(ChainSignals.slice(out, 5.5, 6, rate)))
                let rt = ChainSignals.rt60(out, from: at, rate: rate)
                chainCheck(4, g, "a click gets a tail that fades steadily to silence", ok && rises == 0 && endDB < topDB - 50 && rt != nil,
                           String(format: "RT60 %.2f s; the end is %.0f dB below the loudest part; %d rises", rt ?? 0, endDB - topDB, rises))
                chainCheck(4, g, "wet 100%: no dry click", abs(out[at]) < 0.025, String(format: "at the click: %.4f (the click was 0.5)", out[at]))
                chainTestSetParams([reverb.id: [wet: 0]])
                let dry = chainTestRender(click, rate: rate).left
                let found = clickFound(dry)
                chainCheck(4, g, "wet 0%: the dry click only", found.index == at && abs(found.value - 0.5) < 0.01 && found.rest < 0.005,
                           String(format: "click at %d (sent at %d), level %.3f, largest other sample %.4f", found.index, at, found.value, found.rest))
                next()
            }
        }
        // Reverb → delay and delay → reverb.
        steps.add { [self] next in
            let click = ChainSignals.click(Int(3 * rate), at: at)
            chainTestBuild([delay], rate: rate, params: [delay.id: delayParams]) { [self] _ in
                let alone = chainTestRender(click, rate: rate).left
                chainTestBuild([reverb, delay], rate: rate, params: [reverb.id: [wet: 30], delay.id: delayParams]) { [self] ok1 in
                    let a = chainTestRender(click, rate: rate).left
                    chainTestBuild([delay, reverb], rate: rate) { [self] ok2 in
                        let b = chainTestRender(click, rate: rate).left
                        let g = "Reverb and delay"
                        let diff = ChainSignals.differenceDB(a, b)
                        chainCheck(4, g, "reverb → delay and delay → reverb differ", ok1 && ok2 && diff > -40, String(format: "%.1f dB difference", diff))
                        // Between the first and second repeat: silent for the delay alone, reverb when it follows.
                        let gapAlone = ChainSignals.db(ChainSignals.rms(ChainSignals.slice(alone, Double(at) / rate + 0.35, Double(at) / rate + 0.55, rate)))
                        let gap = ChainSignals.db(ChainSignals.rms(ChainSignals.slice(b, Double(at) / rate + 0.35, Double(at) / rate + 0.55, rate)))
                        chainCheck(4, g, "delay → reverb: the repeats have reverb on them", gap > -60 && gap > gapAlone + 20,
                                   String(format: "between repeats: %.1f dBFS (delay alone %.1f dBFS)", gap, gapAlone))
                        next()
                    }
                }
            }
        }
        // EQ → compressor → reverb on a voice.
        steps.add { [self] next in
            chainTestBuild([eq, comp, reverb], rate: rate, params: [reverb.id: [wet: 30]]) { [self] ok in
                let g = "EQ → compressor → reverb"
                let voice = ChainSignals.voice(seconds: 6, rate: rate, silenceAfter: 3)
                let out = chainTestRender(voice, rate: rate).left
                let peak = ChainSignals.peak(out[...]), level = ChainSignals.rms(ChainSignals.slice(out, 0, 6, rate))
                let tail = ChainSignals.db(ChainSignals.rms(ChainSignals.slice(out, 6.05, 6.5, rate)))
                chainCheck(4, g, "not silent, not clipping, has a tail", ok && level > 1e-4 && peak < 1 && tail - ChainSignals.db(level) > -60 && ChainSignals.finite(out),
                           String(format: "level %.1f dBFS, peak %+.1f dBFS, tail %.1f dBFS", ChainSignals.db(level), ChainSignals.db(peak), tail))
                next()
            }
        }
        // Pitch +12 → reverb.
        steps.add { [self] next in
            chainTestBuild([pitch, reverb], rate: rate, params: [pitch.id: [AUParameterAddress(kNewTimePitchParam_Pitch): 1200], reverb.id: [wet: 20]]) { [self] ok in
                let g = "Pitch +12 → reverb"
                let tone = ChainSignals.tone(220, amp: 0.3, seconds: 2, rate: rate, total: 4)
                let out = chainTestRender(tone, rate: rate).left
                let f = ChainSignals.pitch(ChainSignals.slice(out, 0.6, 1.0, rate), rate: rate)
                let tail = ChainSignals.db(ChainSignals.rms(ChainSignals.slice(out, 2.1, 2.5, rate)))
                chainCheck(4, g, "an octave up (220 Hz in, 440 Hz out)", ok && f.map { abs($0 / 440 - 1) < 0.03 } ?? false,
                           f.map { String(format: "main pitch %.1f Hz", $0) } ?? "no clear pitch in the output")
                chainCheck(4, g, "with a tail", tail > -70, String(format: "after the tone stops: %.1f dBFS", tail))
                next()
            }
        }
        // Mono in, stereo out; tails survive; bypass mid-tail.
        steps.add { [self] next in
            chainTestBuild([reverb], rate: rate, params: [reverb.id: [wet: 100]]) { [self] ok in
                let g = "Stereo and tails"
                let click = ChainSignals.click(Int(4 * rate), at: at)
                let out = chainTestRender(click, click, rate: rate)
                let width = ChainSignals.differenceDB(out.left, out.right)
                chainCheck(4, g, "mono click into the reverb: left and right tails differ", ok && width > -20, String(format: "left vs right: %.1f dB difference", width))
                let early = ChainSignals.db(ChainSignals.rms(ChainSignals.slice(out.left, 0.05, 0.25, rate)))
                let late = ChainSignals.db(ChainSignals.rms(ChainSignals.slice(out.left, 1.0, 1.5, rate)))
                let env = ChainSignals.envelope(out.left, rate: rate)
                var drops = 0
                for i in 2..<env.count where env[i] < env[i - 1] - 20 && env[i - 1] > -90 { drops += 1 }
                chainCheck(4, g, "the tail keeps playing after the input stops", late > early - 60 && late < early && drops == 0,
                           String(format: "tail %.1f dBFS just after the click, %.1f dBFS 1.0–1.5 s later; sudden drops: %d", early, late, drops))
                // Bypass at 0.5 s, mid-tail.
                let cut = Int(0.5 * rate) / 256 * 256
                let bypassed = chainTestRender(click, rate: rate, beforeBlock: { [self] i in if i == cut { setBypass(reverb.id, true) } }).left
                setBypass(reverb.id, false)
                let before = ChainSignals.spike(bypassed, (cut - Int(0.1 * rate))..<(cut - 64)), atSwitch = ChainSignals.spike(bypassed, (cut - 8)..<(cut + 1024))
                chainCheck(4, g, "bypassing the reverb mid-tail doesn't click", atSwitch <= max(before * 1.5, 1e-5),
                           String(format: "sharpest step at the switch %.5f, before it %.5f", atSwitch, before))
                next()
            }
        }
        // No delay with the sample delay: left and right stay identical.
        steps.add { [self] next in
            let sd = VE22ChainItem(plugin: Self.applePlugin("AUSampleDelay", "sdly"), position: .before)
            chainTestBuild([sd], rate: rate, params: [sd.id: [AUParameterAddress(kSampleDelayParam_DelayFrames): 100]]) { [self] _ in
                let click = ChainSignals.click(8192, at: at)
                let out = chainTestRender(click, click, rate: rate)
                chainCheck(4, "Stereo and tails", "without the reverb, left and right stay identical", out.left == out.right, out.left == out.right ? "identical" : "left and right differ")
                PluginEditors.forget(sd.id)
                next()
            }
        }
        // Long run: 60 s of voice and 30 s of silence through reverb + delay with high feedback.
        steps.add { [self] next in
            let high: [AUParameterAddress: AUValue] = [AUParameterAddress(kDelayParam_WetDryMix): 50, AUParameterAddress(kDelayParam_DelayTime): 0.3,
                                                       AUParameterAddress(kDelayParam_Feedback): 90]
            chainTestBuild([reverb, delay], rate: rate, params: [reverb.id: [wet: 40], delay.id: high]) { [self] ok in
                let g = "Long run"
                let input = ChainSignals.voice(seconds: 60, rate: rate, silenceAfter: 30)
                let out = chainTestRender(input, rate: rate)
                let first = ChainSignals.db(ChainSignals.rms(ChainSignals.slice(out.left, 0, 10, rate)))
                let last = ChainSignals.db(ChainSignals.rms(ChainSignals.slice(out.left, 50, 60, rate)))
                let silenceStart = ChainSignals.db(ChainSignals.rms(ChainSignals.slice(out.left, 60, 65, rate)))
                let silenceEnd = ChainSignals.db(ChainSignals.rms(ChainSignals.slice(out.left, 85, 90, rate)))
                chainCheck(4, g, "no runaway, no NaN", ok && ChainSignals.finite(out.left) && last < first + 6 && silenceEnd < silenceStart,
                           String(format: "first 10 s %.1f dBFS, last 10 s of voice %.1f dBFS, silence %.1f → %.1f dBFS", first, last, silenceStart, silenceEnd))
                let voiceCost = out.perSecond[0..<60].reduce(0, +) / 60, quietCost = out.perSecond[61..<90].reduce(0, +) / 29
                let worstQuiet = out.perSecond[61..<90].max() ?? 0
                chainCheck(4, g, "CPU doesn't climb in the silence (denormals)", worstQuiet < max(voiceCost * 2, 0.002),
                           String(format: "%.2f%% CPU with the voice, %.2f%% in the silence (worst second %.2f%%)", voiceCost * 100, quietCost * 100, worstQuiet * 100))
                next()
            }
        }
        steps.run {
            for item in [reverb, delay, eq, comp, pitch] { PluginEditors.forget(item.id) }
            done()
        }
    }

    // MARK: - Part 10: monitoring stopped and started again in the same app

    /// Every garbled output (one side spiking to +11 dB, or 263 dB apart) came after the audio restarted
    /// inside a running app, never on a first start. Starts, stops and starts again at other buffer
    /// sizes with a chain, checking that left and right stay identical (mono mic) every time.
    func chainTestPart10(_ done: @escaping () -> Void) {
        let group = "Stop and start again"
        if audioDevices.isEmpty { refreshDevices() }
        guard audioDevice(monitorUID) != nil, audioDevice(sourceUID) != nil else {
            chainCheck(10, group, "restart", false, "choose an input and an output first"); done(); return
        }
        if audioMode != .direct { audioMode = .direct }
        micMode = .performance
        echoCancellation = false
        let wasSilent = LoopTest.startSilent, wasBuffer = bufferChoice
        LoopTest.startSilent = true
        let names = ProcessInfo.processInfo.environment["VE22_RESTART_PLUGINS"]?.components(separatedBy: ",") ?? []
        var items = names.compactMap { n in plugins.first { $0.name == n } }.map { VE22ChainItem(plugin: $0, position: .before) }
        if items.isEmpty {
            items = [VE22ChainItem(plugin: Self.applePlugin("AUPeakLimiter", "lmtr"), position: .before),
                     VE22ChainItem(plugin: Self.applePlugin("AUDelay", "dely"), position: .before)]
        }
        chain = items
        chainLayout = []
        fixLayout()
        let sizes = [64, 128, 256, 64]
        var round = 0
        func finish() {
            if audioRunning { stopAudio() }
            bufferChoice = wasBuffer
            UserDefaults.standard.set(wasBuffer, forKey: "VE22BufferFrames")
            UserDefaults.standard.set(wasBuffer, forKey: "VE22Buffer:" + audioSetupKey)
            LoopTest.startSilent = wasSilent
            done()
        }
        func next() {
            guard round < sizes.count else { finish(); return }
            let size = sizes[round]
            bufferChoice = size
            UserDefaults.standard.set(size, forKey: "VE22Buffer:" + audioSetupKey)
            startAudio()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [self] in
                _ = router.finish.takeDiff(); _ = router.afterChainCheck.takeBlocks(); _ = router.outputCheck.takeBlocks()
                _ = router.afterChainCheck.takeDiff(); _ = router.outputCheck.takeDiff()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [self] in
                    let diff = router.finish.takeDiff()
                    let afterChain = router.afterChainCheck.takeDiff(), afterRing = router.outputCheck.takeDiff()
                    func db(_ x: Float) -> String { x > 1e-7 ? String(format: "%.0f dB", 20 * log10(x)) : "=" }
                    let badChain = router.afterChainCheck.takeBlocks(), badOut = router.outputCheck.takeBlocks()
                    let bad = badChain + badOut
                    let ringStats = router.ringStats()
                    let slots = (router.before?.slots ?? []).map { "\($0.item.plugin.name) L/R \($0.sideDiff > 1e-7 ? String(format: "%.0f dB", 20 * log10($0.sideDiff)) : "=")" }
                    chainCheck(10, group, "start \(round + 1) (buffer \(size)): left and right identical at the output", audioRunning && diff < 1e-5 && bad == 0,
                               (audioRunning ? "" : "audio not running: \(audioStatus); ") +
                               (diff < 1e-5 ? "L = R" : String(format: "L/R differ %.0f dB", 20 * log10(diff))) + ", impossible blocks: \(badChain) after the chain, \(badOut) after the hand-off; \(ringStats); L/R after the chain \(db(afterChain)), after the hand-off \(db(afterRing)); path \(router.path); " + slots.joined(separator: ", "))
                    stopAudio()
                    round += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { next() }
                }
            }
        }
        next()
    }

    // MARK: - Part 9: channel versions follow the signal (no plug-ins loaded)

    /// With a mono mic: a plug-in before any stereo effect gets its mono version; after a reverb that
    /// makes the voice stereo ("(m->s)"), the next one gets its stereo version "(s)".
    func chainTestPart9(_ done: @escaping () -> Void) {
        let group = "Versions follow the signal"
        let wasMono = PluginLicenses.monoInput
        PluginLicenses.monoInput = true
        defer { PluginLicenses.monoInput = wasMono; done() }
        func find(_ name: String) -> VE22Plugin? { plugins.first { $0.name == name && $0.format == .au } }
        guard let reverb = find("Abbey Road Chambers (m->s)"), let cla = find("CLA-76 (m)"), find("CLA-76 (s)") != nil else {
            chainCheck(9, group, "plug-ins for the check", true, "Abbey Road Chambers / CLA-76 versions aren't installed — skipped"); return
        }
        let a = VE22ChainItem(plugin: cla, position: .before)
        let b = VE22ChainItem(plugin: reverb, position: .before)
        let c = VE22ChainItem(plugin: cla, position: .before)
        chain = [a, b, c]
        let names = fittedChain().chain.map { $0.plugin.name }
        chainCheck(9, group, "before the stereo reverb: mono version", names[0] == "CLA-76 (m)", names[0])
        chainCheck(9, group, "the reverb keeps mono in, stereo out", names[1] == "Abbey Road Chambers (m->s)", names[1])
        chainCheck(9, group, "after the stereo reverb: stereo version", names[2] == "CLA-76 (s)", names[2])
        var off = b; off.bypassed = true
        chain = [a, off, c]
        let bypassed = fittedChain().chain.map { $0.plugin.name }
        chainCheck(9, group, "with the reverb bypassed the voice stays mono", bypassed[2] == "CLA-76 (m)", bypassed[2])
        chain = []
    }

    // MARK: - Part 8: timing across a chain

    /// Three plug-ins with their own delays in a row: the chain's delay is the sum, and bypassing any one
    /// of them (or all) never moves the sound in time — each slot's dry signal is held back by its delay.
    func chainTestPart8(_ done: @escaping () -> Void) {
        let group = "Timing across a chain"
        let rate = 44100.0
        let items = [VE22ChainItem(plugin: Self.applePlugin("AUPeakLimiter", "lmtr"), position: .before),
                     VE22ChainItem(plugin: Self.applePlugin("AUDynamicsProcessor", "dcmp"), position: .before),
                     VE22ChainItem(plugin: Self.applePlugin("AUPeakLimiter", "lmtr"), position: .before)]
        chainTestBuild(items, rate: rate) { [self] ok in
            guard ok, chainTestSlots.count == 3 else { chainCheck(8, group, "3 slots load", false, "the chain didn't build"); done(); return }
            let at = 1000
            let click = ChainSignals.click(16384, at: at, amp: 0.1)
            func position() -> Int { clickFound(chainTestRender(click, rate: rate).left).index - at }
            let each = chainTestSlots.map { $0.delayFrames(sampleRate: rate) }
            let total = Int(((beforeChain?.latency ?? 0) * rate).rounded())
            let pos = position()
            chainCheck(8, group, "the chain's delay is the sum of its plug-ins'", abs(pos - total) <= 2 && abs(each.reduce(0, +) - total) <= 1,
                       "click at \(pos) samples; plug-ins \(each.map(String.init).joined(separator: " + ")) = \(total)")
            for (i, item) in items.enumerated() {
                setBypass(item.id, true)
                let p = position()
                chainCheck(8, group, "bypassing plug-in \(i + 1) keeps the timing", abs(p - pos) <= 2, "click at \(p) samples (\(pos) with all on)")
                setBypass(item.id, false)
            }
            for item in items { setBypass(item.id, true) }
            let p = position()
            chainCheck(8, group, "bypassing all of them keeps the timing", abs(p - pos) <= 2, "click at \(p) samples (\(pos) with all on)")
            for item in items { setBypass(item.id, false) }
            done()
        }
    }

    // MARK: - Part 5: your plug-ins by type

    static func pluginType(_ p: VE22Plugin) -> String {
        let text = (p.name + " " + p.category).lowercased()
        let words = Set(text.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        func has(_ keys: [String]) -> Bool { keys.contains { $0.count <= 3 ? words.contains($0) : text.contains($0) } }
        if has(["tune", "pitch", "melodyne", "harmoniz", "vocalign", "throat", "orion"]) { return "pitch/tune" }
        if has(["delay", "echo", "ep-34", "dly"]) { return "delay" }
        if has(["verb", "plate", "hall", "chamber", "lexicon", "224", "emt", "space", "room"]) { return "reverb" }
        if has(["limit", "l1", "l2", "l3", "maxim", "clipper"]) { return "limiter" }
        if has(["comp", "centric", "1176", "la-2a", "la2a", "cla-76", "cla-2a", "vox", "fairchild", "distressor", "leveler", "opto", "dbx", "dyn", "160"]) { return "compressor" }
        if has(["eq", "equaliz", "pultec", "puigtec", "q10", "filter", "1073", "550", "560"]) { return "eq" }
        if has(["satur", "tape", "distort", "drive", "decapitator", "trash", "tube", "exciter", "harmonic", "fuzz", "crush", "amp"]) { return "saturation" }
        return "other"
    }

    func chainTestPart5(_ done: @escaping () -> Void) {
        let pool = chainTestEligible()
        var byType: [String: [VE22Plugin]] = [:]
        for p in pool { byType[Self.pluginType(p), default: []].append(p) }
        chainCheck(5, "Library by type", "sorted into types", !pool.isEmpty,
                   ["eq", "compressor", "limiter", "reverb", "delay", "saturation", "pitch/tune", "other"].map { "\($0) \(byType[$0]?.count ?? 0)" }.joined(separator: ", "))
        var pick: UInt64 = 2026
        func random(_ n: Int) -> Int { pick = pick &* 6364136223846793005 &+ 1442695040888963407; return Int((pick >> 33) % UInt64(n)) }
        func one(_ type: String, _ k: Int = 0) -> VE22Plugin? { byType[type].flatMap { $0.isEmpty ? nil : $0[k % $0.count] } }
        var chains: [(name: String, plugins: [VE22Plugin?], pedalAfter: Int?)] = [
            ("EQ → VE-22 → compressor → reverb", [one("eq"), one("compressor"), one("reverb")], 1),
            ("tune → delay → reverb", [one("pitch/tune"), one("delay"), one("reverb", 1)], nil),
            ("saturation → reverb → limiter", [one("saturation"), one("reverb", 2), one("limiter")], nil)]
        for k in 0..<5 where pool.count >= 3 {
            chains.append(("random \(k + 1)", (0..<3).map { _ in pool[random(pool.count)] }, nil))
        }
        let steps = ChainTestSteps()
        for c in chains {
            steps.add { [self] next in
                let found = c.plugins.compactMap { $0 }
                guard found.count == c.plugins.count else {
                    chainCheck(5, c.name, "plug-ins of each type", false, "no plug-in of one of these types in the library — skipped")
                    next(); return
                }
                let name = c.name.hasPrefix("random") ? c.name + ": " + found.map { $0.name }.joined(separator: " → ")
                    : c.name + " (" + found.map { $0.name }.joined(separator: ", ") + ")"
                let types = found.map { Self.pluginType($0) }
                chainTestReal(part: 5, group: name, items: found.map { VE22ChainItem(plugin: $0, position: .before) },
                              pedalAfter: c.pedalAfter, tail: types.contains("reverb") || types.contains("delay"), next)
            }
        }
        steps.run(done)
    }
}
