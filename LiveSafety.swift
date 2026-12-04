import Foundation

// Live-performance safety at the ends of the signal path. Foundation only, so the
// unit tests can run it with synthetic audio. Everything called from `process`
// runs on the audio thread: no allocation, no locks, no logging.

/// The last thing before the output device: master level, master mute and a
/// zero-delay peak limiter, so nothing above the ceiling reaches the speakers or
/// the front-of-house desk, and a plug-in that outputs NaN or infinity can't
/// either. Settings live in a small block of memory the window writes and the
/// audio thread reads (like the router's input gain), and survive audio restarts.
final class OutputStage {
    /// 0 master gain (linear), 1 mute (0/1), 2 ceiling (linear), 3 limiter on (0/1).
    private let settings = UnsafeMutablePointer<Float>.allocate(capacity: 4)

    /// Master level, linear (1 = 0 dB, at most +12 dB).
    var gain: Float {
        get { settings[0] }
        set { settings[0] = max(0, min(3.98, newValue)) }
    }
    var gainDB: Double {
        get { gain <= 0.0001 ? -80 : 20 * log10(Double(gain)) }
        set { gain = newValue <= -80 ? 0 : Float(pow(10, newValue / 20)) }
    }
    /// Master mute: fades out over about 10 ms instead of clicking.
    var muted: Bool {
        get { settings[1] > 0.5 }
        set { settings[1] = newValue ? 1 : 0 }
    }
    /// Limiter ceiling in dBFS (−12…0).
    var ceilingDB: Double {
        get { 20 * log10(Double(settings[2])) }
        set { settings[2] = Float(pow(10, max(-12, min(0, newValue)) / 20)) }
    }
    var limiterOn: Bool {
        get { settings[3] > 0.5 }
        set { settings[3] = newValue ? 1 : 0 }
    }

    // Audio-thread state.
    private var current: Float = 1
    private var reduction: Float = 1
    private var started = false

    // Statistics: written by the audio thread, read and cleared by `take()`.
    private var peak: Float = 0
    private var deepest: Float = 1
    private var overs = 0
    private var broken = 0

    init() {
        settings[0] = 1; settings[1] = 0; settings[2] = Float(pow(10, -1.0 / 20)); settings[3] = 1
    }

    /// Forget the smoothing state so the next start begins at the set level, not from silence.
    func reset() { started = false; reduction = 1 }

    struct Stats {
        /// Loudest sample sent to the device (after level and limiter).
        var peak: Float
        /// Deepest limiting since the last look, in dB (0 = none).
        var reductionDB: Double
        /// Samples that would have gone over 0 dBFS without the limiter.
        var overs: Int
        /// NaN or infinite samples replaced with silence (a misbehaving plug-in).
        var broken: Int
    }

    func take() -> Stats {
        let s = Stats(peak: peak, reductionDB: deepest >= 1 ? 0 : -20 * log10(Double(max(deepest, 0.0001))), overs: overs, broken: broken)
        peak = 0; deepest = 1; overs = 0; broken = 0
        return s
    }

    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, sampleRate: Double) {
        let rate = Float(max(8000, sampleRate))
        let target = settings[1] > 0.5 ? 0 : settings[0]
        if !started { current = target; started = true }
        // 10 ms level smoothing; 120 ms limiter release; instant attack, so no look-ahead delay.
        let smooth = expf(-1 / (0.010 * rate))
        let release = expf(-1 / (0.120 * rate))
        let ceiling = settings[2]
        let limit = settings[3] > 0.5
        var g = current, red = reduction, top = peak, low = deepest, over = overs, bad = broken
        for i in 0..<n {
            g = target + (g - target) * smooth
            var a = l[i], b = r[i]
            if !a.isFinite { a = 0; bad += 1 }
            if !b.isFinite { b = 0; bad += 1 }
            a *= g; b *= g
            let x = max(abs(a), abs(b))
            if x > 1 { over += 1 }
            if limit {
                let needed: Float = x > ceiling ? ceiling / x : 1
                if needed < red { red = needed } else { red = 1 - (1 - red) * release }
                if red < low { low = red }
                a *= red; b *= red
            }
            l[i] = a; r[i] = b
            let y = max(abs(a), abs(b))
            if y > top { top = y }
        }
        current = g; reduction = red; peak = top; deepest = low; overs = over; broken = bad
    }
}

/// Emergency bypass: crossfades (20 ms) from the processed sound to the signal as it
/// arrived, then stops calling the processing at all — so a plug-in that misbehaves,
/// or a chain that eats the CPU, is out of the path while the audio keeps running.
/// Several of these (one per audio stream) can share one switch.
final class DryBypass {
    /// The shared switch: 0 processed, 1 dry.
    let flag: UnsafeMutablePointer<Float>
    private let capacity: Int
    private let dryL: UnsafeMutablePointer<Float>
    private let dryR: UnsafeMutablePointer<Float>
    private var mix: Float

    init(flag: UnsafeMutablePointer<Float>, capacity: Int = 8192) {
        self.flag = flag
        self.capacity = capacity
        dryL = .allocate(capacity: capacity)
        dryR = .allocate(capacity: capacity)
        dryL.initialize(repeating: 0, count: capacity)
        dryR.initialize(repeating: 0, count: capacity)
        // Start where the switch is: an audio restart while bypassed stays bypassed.
        mix = flag.pointee >= 0.5 ? 1 : 0
    }

    deinit { dryL.deallocate(); dryR.deallocate() }

    /// True once the fade has finished and the processing is no longer called.
    var fullyDry: Bool { mix >= 1 }

    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int,
                 sampleRate: Double, processing: () -> Void) {
        let target: Float = flag.pointee >= 0.5 ? 1 : 0
        if target == 1 && mix >= 1 { return }
        if target == 0 && mix <= 0 { processing(); return }
        guard n <= capacity else {
            // Larger than any device block; jump instead of fading.
            mix = target
            if target == 0 { processing() }
            return
        }
        memcpy(dryL, l, n * 4)
        memcpy(dryR, r, n * 4)
        processing()
        let step = Float(1 / (0.020 * max(8000, sampleRate)))
        var m = mix
        for i in 0..<n {
            m = target > m ? min(target, m + step) : max(target, m - step)
            l[i] = l[i] * (1 - m) + dryL[i] * m
            r[i] = r[i] * (1 - m) + dryR[i] * m
        }
        mix = m
    }
}

extension OutputStage {
    /// Checks with known signals; run by the unit tests.
    static func selfTest(_ expect: (Bool, String) -> Void) {
        let n = 4800, rate = 48000.0
        let l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { l.deallocate(); r.deallocate() }
        func fill(_ v: Float) { for i in 0..<n { let s = v * sinf(Float(i) * 2 * .pi * 1000 / 48000); l[i] = s; r[i] = s } }

        // Unity gain, quiet signal: untouched.
        let a = OutputStage()
        fill(0.25); a.process(l, r, n, sampleRate: rate)
        var s = a.take()
        expect(abs(s.peak - 0.25) < 0.01 && s.reductionDB == 0 && s.overs == 0, "quiet signal passes unchanged (peak \(s.peak))")

        // +12 dB hot signal: limited to the −1 dB ceiling, overs counted.
        fill(2); a.process(l, r, n, sampleRate: rate)
        s = a.take()
        let ceiling = Float(pow(10, -1.0 / 20))
        expect(s.peak <= ceiling + 0.0001, "limiter holds the ceiling (peak \(s.peak))")
        expect(s.overs > 0 && s.reductionDB > 5, "overs and gain reduction reported (\(s.overs), \(s.reductionDB) dB)")

        // NaN from a plug-in becomes silence, not noise.
        fill(0.1); l[10] = .nan; r[20] = .infinity
        a.process(l, r, n, sampleRate: rate)
        s = a.take()
        expect(s.broken == 2 && l[10] == 0 && r[20] == 0, "NaN and infinity replaced with silence")

        // Mute fades to silence within the block, without a jump on the first sample.
        let b = OutputStage()
        fill(0.5); b.process(l, r, n, sampleRate: rate)
        b.muted = true
        fill(0.5); b.process(l, r, n, sampleRate: rate)
        var tail: Float = 0
        for i in (n - 480)..<n { tail = max(tail, abs(l[i])) }
        expect(tail < 0.001, "mute is silent after 10 ms (tail \(tail))")
        expect(abs(l[0]) < 0.01 || abs(l[1] - l[0]) < 0.2, "mute starts with a fade, not a jump")

        // Master level −6 dB.
        let c = OutputStage(); c.gainDB = -6
        fill(0.5); c.process(l, r, n, sampleRate: rate)
        s = c.take()
        expect(abs(s.peak - 0.25) < 0.01, "master −6 dB halves the level (peak \(s.peak))")
    }
}

extension DryBypass {
    static func selfTest(_ expect: (Bool, String) -> Void) {
        let n = 1024, rate = 48000.0
        let flag = UnsafeMutablePointer<Float>.allocate(capacity: 1); flag.pointee = 0
        let l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { l.deallocate(); r.deallocate(); flag.deallocate() }
        let bypass = DryBypass(flag: flag)
        var calls = 0
        func block() {
            for i in 0..<n { l[i] = 1; r[i] = 1 }
            // The "processing" turns everything to 0.
            bypass.process(l, r, n, sampleRate: rate) { calls += 1; for i in 0..<n { l[i] = 0; r[i] = 0 } }
        }
        block()
        expect(calls == 1 && l[n - 1] == 0, "processing runs while not bypassed")
        flag.pointee = 1
        block()
        expect(l[0] < 0.01 && l[n - 1] > 0.9 && l[n - 1] < 1.0001, "bypass fades in over 20 ms (first \(l[0]), last \(l[n - 1]))")
        block()
        expect(bypass.fullyDry && l[n - 1] == 1, "fade finished: dry signal")
        let before = calls
        block()
        expect(calls == before && l[0] == 1, "fully bypassed: processing is no longer called")
        flag.pointee = 0
        block(); block()
        expect(l[n - 1] == 0 && calls == before + 2, "un-bypassing fades back to the processed sound")
    }
}
