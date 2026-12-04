import Foundation
import Accelerate
import os

// Background noise removal, like Zoom's "Noise removal": right after the mic and input gain,
// before the plug-in chain. Short-time spectra (384-sample frames, 75% overlap: 8.7 ms at
// 44.1 kHz, 8 ms at 48 kHz) and a Wiener-style gain per frequency against a noise profile:
// learned from 2 s of room noise (best for a steady fan or hum) or tracked from the quietest
// moments. The gain is smoothed across neighbouring frequencies and over time (fast to open,
// slow to close) so there's no "musical noise", and breaths and word endings come through.

/// A learned noise spectrum for one input device at one sample rate.
struct NoiseProfile: Codable {
    var bins: [Float]
    var sampleRate: Double
    var floorDB: Double
    var learned: Date
}

/// What the noise removal is doing, read by the app a few times a second.
struct NoiseStats {
    var floorBeforeDB = -120.0
    var floorAfterDB = -120.0
    var removedDB: Double { max(0, floorBeforeDB - floorAfterDB) }
    /// Share of real time it takes (1 = all of it).
    var cpu = 0.0
    /// The level Auto chose.
    var autoLevel: NoiseLevel = .low
    /// The room got noticeably louder or quieter than the learned profile for a while.
    var profileOutOfDate = false
}

/// One channel of noise removal (and the low-cut filter). Audio thread: `process`.
final class NoiseReducer {
    static let frame = 384
    static let hop = 96
    static let bins = frame / 2 + 1

    let sampleRate: Double
    /// Settings, set from the main thread; the audio thread picks them up.
    var level: NoiseLevel = .off
    var lowCut = false
    var lowCutHz: Double = 80

    /// Delay the noise removal adds, in samples (0 when it's off: then nothing is buffered).
    var latencyFrames: Int { level == .off ? 0 : Self.frame }

    private let setup: vDSP_DFT_Setup
    private let inverse: vDSP_DFT_Setup
    private let window: [Float]
    /// Converts summed spectral power to mean-square level (dBFS).
    private let powerToMS: Float
    /// Forward then inverse brings a frame back this many times larger.
    private let roundTrip: Float

    // Streaming buffers.
    private var history: [Float]
    private var historyPos = 0
    private var ola: [Float]
    private var out: [Float]
    private var outPos = 0
    private var sinceHop = 0
    private var active = false

    // Spectral state.
    private var re: [Float], im: [Float], ore: [Float], oim: [Float], frameBuf: [Float]
    private var power: [Float]
    private var smoothed: [Float]
    private var tracked: [Float]
    private var lastPower: [Float]
    private var lastGain: [Float]
    private var gain: [Float]
    private var held: [Float]
    private var profile: [Float]?
    private(set) var gate: Float = 1
    private var gateHold = 0
    private var autoChoice: NoiseLevel = .low

    // Low cut (2nd-order high-pass).
    private var hpHz = 0.0
    private var hb = [Float](repeating: 0, count: 5)
    private var hs = [Float](repeating: 0, count: 4)

    // Learning and stats.
    private var learnLeft = 0
    private var learnFrames = 0
    private var learnSum: [Float]
    private var learned: NoiseProfile?
    private var pendingProfile: [Float]?
    private var clearProfile = false
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var floorBefore: Float = 1e-12, floorAfter: Float = 1e-12
    private var cost = 0.0
    private var changeFrames = 0
    private(set) var profileOutOfDate = false

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        let n = Self.frame
        setup = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(n), .FORWARD)!
        inverse = vDSP_DFT_zrop_CreateSetup(setup, vDSP_Length(n), .INVERSE)!
        // Square-root Hann on the way in and out: with 75% overlap they add up to a constant.
        window = (0..<n).map { Float(sin(Double.pi * Double($0) / Double(n))) }
        history = [Float](repeating: 0, count: n)
        ola = [Float](repeating: 0, count: n)
        out = [Float](repeating: 0, count: Self.hop)
        re = [Float](repeating: 0, count: n / 2); im = re; ore = re; oim = re
        frameBuf = [Float](repeating: 0, count: n)
        power = [Float](repeating: 0, count: Self.bins)
        smoothed = power; tracked = [Float](repeating: 1e-3, count: Self.bins); lastPower = power
        lastGain = [Float](repeating: 1, count: Self.bins); gain = lastGain; held = lastGain
        learnSum = power
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        // Scales, measured once: a constant frame through the forward transform gives its DC
        // gain, and forward then inverse gives the round trip.
        var r = [Float](repeating: 1, count: n / 2), i = r, oR = r, oI = r
        vDSP_DFT_Execute(setup, r, i, &oR, &oI)
        let dc = oR[0] / Float(n)
        vDSP_DFT_Execute(inverse, oR, oI, &r, &i)
        roundTrip = r[0]
        let windowEnergy = window.reduce(0) { $0 + $1 * $1 }
        powerToMS = 1 / (dc * dc * Float(n) * windowEnergy)
    }

    deinit {
        vDSP_DFT_DestroySetup(setup)
        vDSP_DFT_DestroySetup(inverse)
        lock.deinitialize(count: 1); lock.deallocate()
    }

    // MARK: Main thread

    /// Uses a learned profile (nil: track the noise from the quietest moments instead).
    func use(_ profile: NoiseProfile?) {
        os_unfair_lock_lock(lock)
        if let p = profile, p.bins.count == Self.bins, abs(p.sampleRate - sampleRate) < 1 { pendingProfile = p.bins } else { clearProfile = true }
        os_unfair_lock_unlock(lock)
    }

    /// Starts learning the room noise from the next `seconds` of input.
    func learn(seconds: Double) {
        os_unfair_lock_lock(lock)
        learned = nil
        for k in 0..<learnSum.count { learnSum[k] = 0 }
        learnFrames = 0
        learnLeft = Int(seconds * sampleRate) / Self.hop
        os_unfair_lock_unlock(lock)
    }

    var learning: Bool { learnLeft > 0 }

    /// The profile once learning has finished (once).
    func takeLearned() -> NoiseProfile? {
        os_unfair_lock_lock(lock)
        defer { learned = nil; os_unfair_lock_unlock(lock) }
        return learned
    }

    var stats: NoiseStats {
        NoiseStats(floorBeforeDB: Double(10 * log10(floorBefore * powerToMS)), floorAfterDB: Double(10 * log10(floorAfter * powerToMS)),
                   cpu: cost, autoLevel: autoChoice, profileOutOfDate: profileOutOfDate)
    }

    // MARK: Audio thread

    /// Processes `n` samples in place.
    func process(_ x: UnsafeMutablePointer<Float>, _ n: Int) {
        let began = mach_absolute_time()
        if lowCut { highPass(x, n) }
        let on = level != .off || learnLeft > 0
        if on != active {
            // Starting (or stopping): a clean start, nothing left over from before.
            active = on
            for k in 0..<history.count { history[k] = 0; ola[k] = 0 }
            for k in 0..<out.count { out[k] = 0 }
            outPos = 0; sinceHop = 0; historyPos = 0
        }
        guard active else { return }
        if os_unfair_lock_trylock(lock) {
            if let p = pendingProfile { profile = p; pendingProfile = nil; profileOutOfDate = false; changeFrames = 0 }
            if clearProfile { profile = nil; clearProfile = false }
            os_unfair_lock_unlock(lock)
        }
        let frameCount = Self.frame
        for i in 0..<n {
            history[historyPos] = x[i]
            historyPos = (historyPos + 1) % frameCount
            // Learning alone (level Off): measure, but hand back the input untouched.
            x[i] = level == .off ? x[i] : out[outPos]
            outPos += 1
            sinceHop += 1
            if sinceHop == Self.hop {
                sinceHop = 0
                outPos = 0
                processFrame()
            }
        }
        let used = Double(mach_absolute_time() &- began) * PluginChain.nanosPerTick / 1e9
        cost = cost * 0.98 + used / (Double(n) / sampleRate) * 0.02
    }

    private func highPass(_ x: UnsafeMutablePointer<Float>, _ n: Int) {
        let hz = min(150, max(40, lowCutHz))
        if hz != hpHz {
            hpHz = hz
            let w = 2 * Double.pi * hz / sampleRate, alpha = sin(w) / (2 * 0.7071), c = cos(w), a0 = 1 + alpha
            hb = [Float((1 + c) / 2 / a0), Float(-(1 + c) / a0), Float((1 + c) / 2 / a0), Float(-2 * c / a0), Float((1 - alpha) / a0)]
        }
        var x1 = hs[0], x2 = hs[1], y1 = hs[2], y2 = hs[3]
        for i in 0..<n {
            let v = x[i]
            var y = hb[0] * v + hb[1] * x1 + hb[2] * x2 - hb[3] * y1 - hb[4] * y2
            if abs(y) < 1e-20 { y = 0 }
            x2 = x1; x1 = v; y2 = y1; y1 = y
            x[i] = y
        }
        hs[0] = x1; hs[1] = x2; hs[2] = y1; hs[3] = y2
    }

    private func processFrame() {
        let n = Self.frame, half = n / 2, K = Self.bins
        // The last `frame` samples, windowed, oldest first.
        for i in 0..<n { frameBuf[i] = history[(historyPos + i) % n] * window[i] }
        for i in 0..<half { re[i] = frameBuf[2 * i]; im[i] = frameBuf[2 * i + 1] }
        vDSP_DFT_Execute(setup, re, im, &ore, &oim)
        power[0] = ore[0] * ore[0]
        power[K - 1] = oim[0] * oim[0]
        for k in 1..<half { power[k] = ore[k] * ore[k] + oim[k] * oim[k] }

        // Noise: tracked from the quietest moments (falls at once, creeps up about 3 dB a second).
        var trackedSum: Float = 0, profileSum: Float = 0
        for k in 0..<K {
            smoothed[k] = 0.7 * smoothed[k] + 0.3 * power[k]
            tracked[k] = smoothed[k] < tracked[k] ? smoothed[k] : tracked[k] * 1.0015
            trackedSum += tracked[k]
        }
        if learnLeft > 0 {
            for k in 0..<K { learnSum[k] += power[k] }
            learnFrames += 1
            // The last frame waits for the lock (tried again next frame if the app holds it).
            if learnLeft > 1 { learnLeft -= 1 } else if os_unfair_lock_trylock(lock) {
                learnLeft = 0
                let bins = learnSum.map { $0 / Float(learnFrames) }
                let ms = bins.reduce(0, +) * powerToMS
                learned = NoiseProfile(bins: bins, sampleRate: sampleRate, floorDB: Double(10 * log10(max(ms, 1e-12))), learned: Date())
                profile = bins
                profileOutOfDate = false
                changeFrames = 0
                os_unfair_lock_unlock(lock)
            }
        }
        if let p = profile {
            profileSum = p.reduce(0, +)
            // The room changed: tracked noise 6 dB away from the profile for 8 seconds.
            let diff = abs(10 * log10(max(trackedSum * 1.6, 1e-20) / max(profileSum, 1e-20)))
            changeFrames = diff > 6 ? changeFrames + 1 : max(0, changeFrames - 2)
            if changeFrames > Int(8 * sampleRate) / Self.hop { profileOutOfDate = true }
        }
        let noiseSum = profile != nil ? profileSum : trackedSum * 1.6
        let floorNow = noiseSum * powerToMS

        // How far down: the level's floor (Auto picks one from the noise floor).
        var lvl = level
        if lvl == .auto {
            let db = Double(10 * log10(max(floorNow, 1e-12)))
            // The thresholds move 3 dB away from the current choice, so it doesn't flip back and forth.
            let lowTop: Double = autoChoice == .low ? -63 : -69
            let mediumTop: Double = autoChoice == .high ? -53 : -47
            autoChoice = db < lowTop ? .low : db < mediumTop ? .medium : .high
            lvl = autoChoice
        }
        let floorGain = pow(10, -lvl.reductionDB / 20)
        // Over-subtraction: random peaks in steady noise mustn't open the gain (that leaves
        // "musical noise"), so the noise counts as louder than measured — more at higher levels.
        let over = 1 + lvl.reductionDB / 12
        var speechP: Float = 0, speechN: Float = 0
        let binHz = Float(sampleRate) / Float(n)
        for k in 0..<K {
            let noise = max(profile?[k] ?? tracked[k] * 1.6, 1e-20) * over
            let post = power[k] / noise
            // Decision-directed a priori SNR (smooth over time: no musical noise).
            let prior = 0.96 * lastGain[k] * lastGain[k] * lastPower[k] / noise + 0.04 * max(post - 1, 0)
            gain[k] = max(floorGain, prior / (1 + prior))
            lastPower[k] = power[k]
            let hz = Float(k) * binHz
            if hz > 300 && hz < 4000 { speechP += power[k]; speechN += noise }
        }
        // Across neighbouring frequencies, then over time: opens at once, closes over ~40 ms
        // (keeps breaths and word endings).
        var after: Float = 0
        for k in 0..<K {
            let a = gain[max(0, k - 1)], b = gain[k], c = gain[min(K - 1, k + 1)]
            let g = (a + 2 * b + c) / 4
            held[k] = g > held[k] ? g : held[k] * 0.95 + g * 0.05
            lastGain[k] = gain[k]
        }
        // High: also a gate between phrases (down a further 12 dB after 250 ms without speech).
        if lvl == .high {
            let speech = speechP > speechN * 2
            if speech { gateHold = Int(0.25 * sampleRate) / Self.hop }
            else if gateHold > 0 { gateHold -= 1 }
            let target: Float = gateHold > 0 ? 1 : 0.25
            gate = target > gate ? target : gate * 0.9 + target * 0.1
        } else {
            gate = min(1, gate + 0.1)
        }
        for k in 0..<K {
            let noise = profile?[k] ?? tracked[k] * 1.6
            after += noise * held[k] * held[k] * gate * gate
        }
        floorBefore = floorBefore * 0.98 + max(floorNow / powerToMS, 1e-12) * 0.02
        floorAfter = floorAfter * 0.98 + max(after, 1e-12) * 0.02

        // Apply and go back to sound.
        ore[0] *= held[0] * gate
        oim[0] *= held[K - 1] * gate
        for k in 1..<half { let g = held[k] * gate; ore[k] *= g; oim[k] *= g }
        vDSP_DFT_Execute(inverse, ore, oim, &re, &im)
        let scale = 0.5 / roundTrip
        for i in 0..<half { frameBuf[2 * i] = re[i]; frameBuf[2 * i + 1] = im[i] }
        for i in 0..<n { ola[i] += frameBuf[i] * window[i] * scale }
        // The oldest hop is finished: it plays next. Then everything moves along.
        for i in 0..<Self.hop { out[i] = ola[i] }
        for i in 0..<(n - Self.hop) { ola[i] = ola[i + Self.hop] }
        for i in (n - Self.hop)..<n { ola[i] = 0 }
    }
}

/// Noise removal for the live input: one reducer per channel (one, copied, for a mono mic).
final class NoiseChannels {
    let left: NoiseReducer
    let right: NoiseReducer
    let stereo: Bool

    init(sampleRate: Double, stereo: Bool) {
        left = NoiseReducer(sampleRate: sampleRate)
        right = NoiseReducer(sampleRate: sampleRate)
        self.stereo = stereo
    }

    func apply(_ s: NoiseSettings) {
        for r in [left, right] { r.level = s.level; r.lowCut = s.lowCut; r.lowCutHz = s.lowCutHz }
    }

    func use(_ profile: NoiseProfile?) { left.use(profile); right.use(profile) }

    var latencyFrames: Int { left.latencyFrames }

    /// Audio thread.
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int) {
        guard left.level != .off || left.lowCut || left.learning else { return }
        left.process(l, n)
        if stereo { right.process(r, n) } else { memcpy(r, l, n * 4) }
    }
}

// MARK: - Self-test (offline, silent)

extension NoiseReducer {
    private static func report(_ name: String, _ ok: Bool, _ detail: String) {
        let line: [String: Any] = ["noise": name, "pass": ok, "detail": detail]
        if let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]), let text = String(data: data, encoding: .utf8) { print(text) }
    }

    private static func rmsDB(_ x: ArraySlice<Float>) -> Double {
        let ms = x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, x.count))
        return 10 * log10(max(ms, 1e-20))
    }

    /// Fan-like noise: pink noise (Paul Kellet's filter) about −42 dBFS plus a 120 Hz hum about −46 dBFS.
    static func fanNoise(_ count: Int, rate: Double, seed: UInt32 = 7) -> [Float] {
        var s = seed
        var b0: Float = 0, b1: Float = 0, b2: Float = 0, b3: Float = 0, b4: Float = 0, b5: Float = 0, b6: Float = 0
        return (0..<count).map { i in
            s = s &* 1664525 &+ 1013904223
            let w = Float(s >> 8) / Float(1 << 24) * 2 - 1
            b0 = 0.99886 * b0 + w * 0.0555179; b1 = 0.99332 * b1 + w * 0.0750759; b2 = 0.96900 * b2 + w * 0.1538520
            b3 = 0.86650 * b3 + w * 0.3104856; b4 = 0.55000 * b4 + w * 0.5329522; b5 = -0.7616 * b5 - w * 0.0168980
            let pink = (b0 + b1 + b2 + b3 + b4 + b5 + b6 + w * 0.5362) * 0.11
            b6 = w * 0.115926
            let hum = 0.0071 * sin(2 * Float.pi * 120 * Float(i) / Float(rate))
            return pink * 0.026 + hum
        }
    }

    /// Voice-like: a 150 Hz voice with formants, in syllables with gaps (−20 dBFS RMS while sounding).
    static func voice(_ count: Int, rate: Double) -> [Float] {
        let formants: [(Double, Double)] = [(700, 1.0), (1200, 0.6), (2600, 0.3)]
        return (0..<count).map { i in
            let t = Double(i) / rate
            let syllable = t.truncatingRemainder(dividingBy: 0.6)
            let env = syllable < 0.4 ? sin(Double.pi * syllable / 0.4) : 0
            var v = 0.0
            for h in 1...25 {
                let f = 150.0 * Double(h)
                let shape = formants.reduce(0.05) { $0 + $1.1 / (1 + pow((f - $1.0) / 150, 2)) }
                v += shape / Double(h).squareRoot() * sin(2 * Double.pi * f * t)
            }
            return Float(v * env * 0.04)
        }
    }

    /// `--selftest` (and `--noisetest`): fan noise and a voice through each level, offline.
    static func selfTest(sampleRate rate: Double = 44100) {
        let count = Int(5 * rate)
        let noise = fanNoise(count, rate: rate)
        let speech = voice(count, rate: rate)
        let mixed = zip(noise, speech).map { $0 + $1 }
        let expected: [(NoiseLevel, ClosedRange<Double>)] = [(.low, 6...11), (.medium, 12...18), (.high, 22...60)]
        for (level, range) in expected {
            let r = NoiseReducer(sampleRate: rate)
            r.level = level
            // Learn 2 s of the fan, then 3 s of fan alone.
            var learnBuf = Array(noise[0..<Int(2 * rate)])
            r.learn(seconds: 2)
            learnBuf.withUnsafeMutableBufferPointer { b in
                var k = 0
                while k < b.count { let m = min(256, b.count - k); r.process(b.baseAddress! + k, m); k += m }
            }
            _ = r.takeLearned()
            var quiet = Array(noise[Int(2 * rate)..<count])
            quiet.withUnsafeMutableBufferPointer { b in
                var k = 0
                while k < b.count { let m = min(256, b.count - k); r.process(b.baseAddress! + k, m); k += m }
            }
            let before = rmsDB(noise[Int(3 * rate)..<count]), after = rmsDB(quiet[Int(rate)...])
            if ProcessInfo.processInfo.environment["NOISE_DEBUG"] != nil {
                // Which part gets through: the hum (a 120 Hz sine fit) or the broadband noise.
                let seg = Array(quiet[Int(rate)...])
                var c = 0.0, sn = 0.0
                for (i, v) in seg.enumerated() { let t = Double(i + Int(3 * rate)) / rate; c += Double(v) * cos(2 * .pi * 120 * t); sn += Double(v) * sin(2 * .pi * 120 * t) }
                let amp = 2 * (c * c + sn * sn).squareRoot() / Double(seg.count)
                print(String(format: "debug %@: gate %.2f, hum left %.1f dBFS (rms), total %.1f", level.rawValue, r.gate, 20 * log10(max(amp / 2.0.squareRoot(), 1e-12)), after))
            }
            let drop = before - after
            report("\(level.rawValue): noise floor drops \(Int(range.lowerBound))+ dB", range.contains(drop) && after.isFinite,
                   String(format: "fan noise %.1f → %.1f dBFS (%.1f dB less)", before, after, drop))
            // Voice over the fan, with the profile learned.
            var out = mixed
            let began = Date()
            out.withUnsafeMutableBufferPointer { b in
                var k = 0
                while k < b.count { let m = min(256, b.count - k); r.process(b.baseAddress! + k, m); k += m }
            }
            let cpu = Date().timeIntervalSince(began) / 5
            let lag = r.latencyFrames
            // Voice level: the sounding parts of each syllable, lined up for the delay.
            var vin: [Float] = [], vout: [Float] = []
            for i in Int(rate)..<(count - lag) {
                let t = Double(i) / rate, s = t.truncatingRemainder(dividingBy: 0.6)
                if s > 0.1 && s < 0.3 { vin.append(speech[i]); vout.append(out[i + lag]) }
            }
            let change = rmsDB(vout[...]) - rmsDB(vin[...])
            report("\(level.rawValue): voice level changes under 1 dB", abs(change) < 1, String(format: "%+.2f dB", change))
            let finite = !out.contains { !$0.isFinite }
            var jumpIn: Float = 0, jumpOut: Float = 0
            for i in 1..<count { jumpIn = max(jumpIn, abs(mixed[i] - mixed[i - 1])); jumpOut = max(jumpOut, abs(out[i] - out[i - 1])) }
            report("\(level.rawValue): no NaN or clicks", finite && jumpOut <= jumpIn * 1.5 + 0.01,
                   String(format: "largest step %.3f (input %.3f)", jumpOut, jumpIn))
            // Delay: where the output lines up best with the input.
            var best = 0, bestScore = -Double.infinity
            for d in 0...600 {
                var s = 0.0
                for i in stride(from: Int(rate), to: count - 600, by: 3) { s += Double(mixed[i]) * Double(out[i + d]) }
                if s > bestScore { bestScore = s; best = d }
            }
            let ms = Double(best) / rate * 1000
            report("\(level.rawValue): delay 10 ms or less", ms <= 10 && best == lag,
                   String(format: "%.1f ms (%d samples; reported %d); CPU %.2f%% of one core", ms, best, lag, cpu * 100))
        }
        // Low cut: 50 Hz down, 1 kHz untouched.
        let r = NoiseReducer(sampleRate: rate)
        r.lowCut = true
        r.lowCutHz = 80
        func through(_ hz: Double) -> Double {
            var x = (0..<Int(rate)).map { Float(0.5 * sin(2 * Double.pi * hz * Double($0) / rate)) }
            x.withUnsafeMutableBufferPointer { r.process($0.baseAddress!, $0.count) }
            return rmsDB(x[Int(0.5 * rate)...]) - rmsDB(ArraySlice([Float](repeating: 0.5 / Float(2).squareRoot(), count: 10)))
        }
        let low = through(40), mid = through(1000)
        report("low cut at 80 Hz", low < -9 && abs(mid) < 0.5, String(format: "40 Hz %+.1f dB, 1 kHz %+.1f dB", low, mid))
    }
}

// MARK: - Saved settings and profiles

/// Noise settings and learned profiles, per input device (by its UID): `noise.json`.
struct NoiseStore: Codable {
    var settings: [String: NoiseSettings] = [:]
    var profiles: [String: NoiseProfile] = [:]

    static var url: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio/noise.json") }

    static func load() -> NoiseStore {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(NoiseStore.self, from: $0) } ?? NoiseStore()
    }

    func save() { try? JSONEncoder().encode(self).write(to: Self.url, options: .atomic) }
}
