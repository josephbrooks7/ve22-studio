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
    /// 0 master gain (linear), 1 mute (0/1), 2 ceiling (linear), 3 limiter on (0/1), 4 output trim (linear).
    private let settings = UnsafeMutablePointer<Float>.allocate(capacity: 5)

    /// Master level, linear (1 = 0 dB, at most +12 dB).
    var gain: Float {
        get { settings[0] }
        set { settings[0] = max(0, min(3.98, newValue)) }
    }
    var gainDB: Double {
        get { gain <= 0.0001 ? -80 : 20 * log10(Double(gain)) }
        set { gain = newValue <= -80 ? 0 : Float(pow(10, newValue / 20)) }
    }
    /// Output trim, before the master fader (−20…+20 dB), smoothed on its own: the level is trim + fader.
    var trimDB: Double {
        get { 20 * log10(Double(max(settings[4], 0.0001))) }
        set { settings[4] = Float(pow(10, max(-20, min(20, newValue)) / 20)) }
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
    private var currentTrim: Float = 1
    private var reduction: Float = 1
    private var started = false

    // Statistics: written by the audio thread, read and cleared by `take()`.
    private var peak: Float = 0
    private var deepest: Float = 1
    private var overs = 0
    private var broken = 0

    init() {
        settings[0] = 1; settings[1] = 0; settings[2] = Float(pow(10, -1.0 / 20)); settings[3] = 1; settings[4] = 1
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
        let trimTarget = settings[4]
        if !started { current = target; currentTrim = trimTarget; started = true }
        // 10 ms level smoothing; 120 ms limiter release; instant attack, so no look-ahead delay.
        let smooth = expf(-1 / (0.010 * rate))
        let release = expf(-1 / (0.120 * rate))
        let ceiling = settings[2]
        let limit = settings[3] > 0.5
        var g = current, t = currentTrim, red = reduction, top = peak, low = deepest, over = overs, bad = broken
        for i in 0..<n {
            g = target + (g - target) * smooth
            t = trimTarget + (t - trimTarget) * smooth
            var a = l[i], b = r[i]
            if !a.isFinite { a = 0; bad += 1 }
            if !b.isFinite { b = 0; bad += 1 }
            a *= g * t; b *= g * t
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
        current = g; currentTrim = t; reduction = red; peak = top; deepest = low; overs = over; broken = bad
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

        // Output trim +6 dB before a fader at −6 dB: unity.
        let d = OutputStage(); d.trimDB = 6; d.gainDB = -6
        fill(0.5); d.process(l, r, n, sampleRate: rate)
        s = d.take()
        expect(abs(s.peak - 0.5) < 0.005, "trim +6 dB with the fader at −6 dB gives unity (peak \(s.peak), input 0.5)")

        // A trim change fades over ~10 ms: no jump between samples, and it arrives.
        let e = OutputStage()
        for i in 0..<n { l[i] = 0.25; r[i] = 0.25 }
        e.process(l, r, n, sampleRate: rate)
        let before = l[n - 1]
        e.trimDB = 6
        for i in 0..<n { l[i] = 0.25; r[i] = 0.25 }
        e.process(l, r, n, sampleRate: rate)
        var jump: Float = abs(l[0] - before)
        for i in 1..<n { jump = max(jump, abs(l[i] - l[i - 1])) }
        expect(jump < 0.01, "a trim change fades without a jump (largest step \(jump) on a 0.25 level)")
        expect(abs(l[n - 1] - 0.5) < 0.005, "the trim reaches +6 dB within the block (\(l[n - 1]))")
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

/// The master fader's travel, like a console fader: not linear in dB. The region around 0 dB gets the most
/// travel (0 to −6 dB takes 14 % of the fader), the bottom the least (−40 dB to −∞ takes 15 %).
/// Position 0 is the bottom (−∞, stored as −60 dB), 1 the top (+12 dB).
enum FaderLaw {
    static let bottomDB = -60.0, topDB = 12.0
    /// (dB, position) points, joined by straight lines.
    static let points: [(db: Double, pos: Double)] = [(-60, 0), (-40, 0.15), (-24, 0.32), (-12, 0.50), (-6, 0.64), (0, 0.78), (6, 0.90), (12, 1)]
    /// Marks printed next to the fader.
    static let marks: [Double] = [12, 6, 0, -6, -12, -24, -40, -60]

    static func position(_ db: Double) -> Double {
        let d = max(bottomDB, min(topDB, db))
        for (a, b) in zip(points, points.dropFirst()) where d <= b.db {
            return a.pos + (b.pos - a.pos) * (d - a.db) / (b.db - a.db)
        }
        return 1
    }

    static func db(_ position: Double) -> Double {
        let p = max(0, min(1, position))
        for (a, b) in zip(points, points.dropFirst()) where p <= b.pos {
            return a.db + (b.db - a.db) * (p - a.pos) / (b.pos - a.pos)
        }
        return topDB
    }

    /// Rounded to the fader's 0.5 dB steps, kept in range.
    static func snap(_ db: Double) -> Double { max(bottomDB, min(topDB, (db * 2).rounded() / 2)) }

    /// "+0 dB", "−6.5 dB", "−∞" (at the bottom).
    static func label(_ db: Double) -> String {
        if db <= bottomDB { return "−∞" }
        let s = db == db.rounded() ? String(format: "%+.0f dB", db) : String(format: "%+.1f dB", db)
        return s.replacingOccurrences(of: "-", with: "−")
    }

    /// Scale mark text: "+12", "0", "−6", "−∞".
    static func markLabel(_ db: Double) -> String {
        db <= bottomDB ? "−∞" : db == 0 ? "0" : String(format: "%+.0f", db).replacingOccurrences(of: "-", with: "−")
    }

    /// The trim's value text: "0", "+2.5", "−3".
    static func trimLabel(_ db: Double) -> String {
        if abs(db) < 0.05 { return "0" }
        let s = abs(db - db.rounded()) < 0.05 ? String(format: "%+.0f", db) : String(format: "%+.1f", db)
        return s.replacingOccurrences(of: "-", with: "−")
    }

    /// A typed trim value ("+2.5", "−3 dB", "4") → dB in −20…+20 at 0.1 dB, or nil.
    static func parseTrim(_ text: String) -> Double? {
        let t = text.replacingOccurrences(of: "−", with: "-").replacingOccurrences(of: "dB", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "+", with: "").replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)
        guard let v = Double(t), v.isFinite else { return nil }
        return (max(-20, min(20, v)) * 10).rounded() / 10
    }

    /// Scroll wheel / trackpad → whole 0.5 dB steps. `carry` keeps a trackpad's small movements between
    /// events (one step per 8 points); a mouse wheel's click is always one step. `up` is the physical direction.
    static func scrollSteps(_ delta: Double, precise: Bool, carry: inout Double) -> Int {
        guard precise else { return delta > 0 ? 1 : delta < 0 ? -1 : 0 }
        carry += delta
        let steps = Int(carry / 8)
        carry -= Double(steps) * 8
        return steps
    }

    static func selfTest(_ report: (Bool, String) -> Void) {
        for p in points {
            report(abs(position(p.db) - p.pos) < 1e-9 && abs(db(p.pos) - p.db) < 1e-9, "fader law passes through \(p.db) dB at \(p.pos)")
        }
        var monotonic = true, roundTrip = true
        var last = -1.0
        for i in 0...720 {
            let d = bottomDB + Double(i) * 0.1
            let p = position(d)
            if p <= last { monotonic = false }
            last = p
            if abs(db(p) - d) > 1e-6 { roundTrip = false }
        }
        report(monotonic, "fader position rises with the level all the way up")
        report(roundTrip, "fader position → dB → position round trip")
        let nearZero = position(0) - position(-6), bottom = position(-40) - position(-46)
        report(nearZero > 2 * bottom, String(format: "fader: 6 dB around 0 take %.0f%% of the travel, 6 dB near the bottom %.0f%%", nearZero * 100, bottom * 100))
        report(position(-100) == 0 && position(40) == 1 && db(-1) == bottomDB && db(2) == topDB, "fader clamps at −∞ and +12 dB")
        report(snap(-6.26) == -6.5 && snap(-6.24) == -6 && snap(99) == 12 && snap(-99) == -60, "fader snaps to 0.5 dB steps in range")
        report(label(0) == "+0 dB" && label(-60) == "−∞" && label(-6.5) == "−6.5 dB" && label(12) == "+12 dB", "fader value text: \(label(0)), \(label(-6.5)), \(label(-60))")
        report(marks.map(markLabel) == ["+12", "+6", "0", "−6", "−12", "−24", "−40", "−∞"], "fader marks: \(marks.map(markLabel).joined(separator: " "))")
        report(trimLabel(0) == "0" && trimLabel(2.5) == "+2.5" && trimLabel(-3) == "−3" && trimLabel(20) == "+20", "trim text: \(trimLabel(-3)), \(trimLabel(0)), \(trimLabel(2.5))")
        report(parseTrim("+2.5") == 2.5 && parseTrim("−3 dB") == -3 && parseTrim("45") == 20 && parseTrim("-0.04") == 0 && parseTrim("loud") == nil, "typed trim values are read and kept in −20…+20")
        var carry = 0.0
        let small = (0..<5).map { _ in scrollSteps(3, precise: true, carry: &carry) }.reduce(0, +)
        report(small == 1 && scrollSteps(-1, precise: false, carry: &carry) == -1, "scrolling: 15 trackpad points = 1 step, a wheel click = 1 step")
    }
}
