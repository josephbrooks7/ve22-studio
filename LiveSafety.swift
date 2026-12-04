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
    /// 0 master gain (linear), 1 mute (0/1), 2 ceiling (linear), 3 limiter on (0/1), 4 output trim (linear),
    /// 5 test tone (0/1), 6 gate open (0/1), 7 gate rise time (s), 8 start silent (0/1).
    private let settings = UnsafeMutablePointer<Float>.allocate(capacity: 9)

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
    /// Live's test tone: 1 kHz at −18 dBFS with 20 ms fades, in place of the program; stops by itself after 30 s.
    var toneOn: Bool {
        get { settings[5] > 0.5 }
        set { settings[5] = newValue ? 1 : 0 }
    }
    static let toneDB = -18.0
    static let toneSeconds = 30.0
    /// Live's gate: closing fades out in 50 ms, opening ramps up over `gateRiseSeconds` (a straight line, never a jump).
    var gateOpen: Bool {
        get { settings[6] > 0.5 }
        set { settings[6] = newValue ? 1 : 0 }
    }
    var gateRiseSeconds: Double {
        get { Double(settings[7]) }
        set { settings[7] = Float(max(0.001, newValue)) }
    }
    /// After `reset()` (every audio start) the gate starts closed and ramps up: Live never starts at full level.
    var startsSilent: Bool {
        get { settings[8] > 0.5 }
        set { settings[8] = newValue ? 1 : 0 }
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
    private var gate: Float = 1
    private var toneLevelNow: Float = 0
    private var tonePhase: Double = 0
    private var toneCount = 0
    private var meter: Float = 0
    private var reduction: Float = 1
    private var started = false

    // Statistics: written by the audio thread, read and cleared by `take()`.
    private var peak: Float = 0
    private var deepest: Float = 1
    private var overs = 0
    private var broken = 0

    init() {
        settings[0] = 1; settings[1] = 0; settings[2] = Float(pow(10, -1.0 / 20)); settings[3] = 1; settings[4] = 1
        settings[5] = 0; settings[6] = 1; settings[7] = 0.2; settings[8] = 0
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

    /// Loudest sample sent to the device since the last call (after the limiter), for Live's meter.
    func takeMeter() -> Float { defer { meter = 0 }; return meter }

    func take() -> Stats {
        let s = Stats(peak: peak, reductionDB: deepest >= 1 ? 0 : -20 * log10(Double(max(deepest, 0.0001))), overs: overs, broken: broken)
        peak = 0; deepest = 1; overs = 0; broken = 0
        return s
    }

    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, sampleRate: Double) {
        let rate = Float(max(8000, sampleRate))
        let target = settings[1] > 0.5 ? 0 : settings[0]
        let trimTarget = settings[4]
        let gateTarget: Float = settings[6] > 0.5 ? 1 : 0
        if !started { current = target; currentTrim = trimTarget; gate = settings[8] > 0.5 ? 0 : gateTarget; started = true }
        let rise = 1 / (max(0.001, settings[7]) * rate), fall = 1 / (0.05 * rate)
        // Test tone: 1 kHz at −18 dBFS, 20 ms fades, 30 s at most.
        var toneTarget: Float = settings[5] > 0.5 ? 1 : 0
        if toneTarget > 0 {
            toneCount += n
            if Double(toneCount) > Self.toneSeconds * Double(rate) { settings[5] = 0; toneTarget = 0 }
        } else {
            toneCount = 0
        }
        let toneStep = 1 / (0.02 * rate), toneAmp = Float(pow(10, Self.toneDB / 20))
        let w = 2 * Double.pi * 1000 / Double(rate)
        var te = toneLevelNow, phase = tonePhase, gt = gate, mt = meter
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
            if toneTarget > 0 || te > 0 {
                te = toneTarget > 0 ? min(1, te + toneStep) : max(0, te - toneStep)
                let v = toneAmp * Float(sin(phase))
                phase += w
                if phase > 2 * Double.pi { phase -= 2 * Double.pi }
                a = a * (1 - te) + v * te; b = b * (1 - te) + v * te
            }
            if gt < gateTarget { gt = min(gateTarget, gt + rise) } else if gt > gateTarget { gt = max(gateTarget, gt - fall) }
            a *= gt; b *= gt
            let x = max(abs(a), abs(b))
            if x > 1 { over += 1 }
            if limit {
                let needed: Float = x > ceiling ? ceiling / x : 1
                // Release, but never past what this sample needs (releasing just after a peak went 0.004 dB over).
                if needed < red { red = needed } else { red = min(needed, 1 - (1 - red) * release) }
                if red < low { low = red }
                a *= red; b *= red
            }
            l[i] = a; r[i] = b
            let y = max(abs(a), abs(b))
            if y > top { top = y }
            if y > mt { mt = y }
        }
        toneLevelNow = te; tonePhase = phase; gate = gt; meter = mt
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

// MARK: - Live mode (testable parts; Core Audio and the window are in LiveMode.swift)

enum LiveMath {
    static func gain(_ db: Double) -> Double { db <= -120 ? 0 : pow(10, db / 20) }
    static func db(_ gain: Double) -> Double { gain <= 0 ? -.infinity : 20 * log10(gain) }
    /// (L+R)/2 to both sides, so a 3.5 mm → 1/4" cable into one mono input never cancels the voice.
    static func monoSum(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int) {
        for i in 0..<n { let v = 0.5 * (l[i] + r[i]); l[i] = v; r[i] = v }
    }
}

/// One output Live can send to: a device's channel pair, with a plain name.
struct LiveOutput: Codable, Equatable, Identifiable {
    enum Kind: String, Codable { case jack, headphones, monitor, other }
    var deviceUID: String
    var deviceName: String
    var pair: Int
    var name: String
    var kind: Kind
    var id: String { deviceUID + "#\(pair)" }

    /// The one-line cable tip shown while Live.
    var tip: String {
        kind == .monitor || kind == .other ? "Use balanced TRS cables into the mixer's line inputs."
            : "Use a 3.5mm/1/4\" → dual 1/4\" TS (Y) cable, or a DI with the pad on."
    }

    /// A device's output pair named from the channel names its driver reports ("MON L", "HP R"…):
    /// "MacBook headphone jack", "Scarlett 2i2 – Monitor outs", "Apollo Twin – Headphones", "X – Outputs 3–4".
    static func describe(deviceName: String, deviceUID: String, builtInJack: Bool, pair: Int, channelNames: [String]) -> LiveOutput {
        if builtInJack { return LiveOutput(deviceUID: deviceUID, deviceName: deviceName, pair: pair, name: "MacBook headphone jack", kind: .jack) }
        let words = Set(channelNames.joined(separator: " ").lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        let numbers = "\(pair * 2 + 1)–\(pair * 2 + 2)"
        let label: String, kind: Kind
        if !words.isDisjoint(with: ["hp", "phones", "phone", "headphone", "headphones", "hph"]) {
            label = "Headphones"; kind = .headphones
        } else if !words.isDisjoint(with: ["mon", "monitor", "monitors", "main", "mains", "speaker", "speakers"]) {
            label = "Monitor outs"; kind = .monitor
        } else if words.contains("line") {
            label = "Line outs \(numbers)"; kind = .monitor
        } else if pair == 0 {
            label = "Monitor outs"; kind = .monitor   // outputs 1–2 are the main outs on nearly every interface
        } else {
            label = "Outputs \(numbers)"; kind = .other
        }
        return LiveOutput(deviceUID: deviceUID, deviceName: deviceName, pair: pair, name: "\(deviceName) – \(label)", kind: kind)
    }

    /// Two pairs with the same name (two "Headphones" outs) get their channel numbers.
    static func distinct(_ list: [LiveOutput]) -> [LiveOutput] {
        var counts: [String: Int] = [:]
        for o in list { counts[o.name, default: 0] += 1 }
        return list.map { o in
            var o = o
            if counts[o.name, default: 0] > 1 { o.name += " (\(o.pair * 2 + 1)–\(o.pair * 2 + 2))" }
            return o
        }
    }
}

/// Everything Live changes, saved before it changes anything, so Live off — or the next launch after a
/// crash during Live — puts it all back.
struct LiveSaved: Codable, Equatable {
    var wasRunning: Bool
    var monitorUID: String
    var monitorPair: Int
    var bufferFrames: Int
    var masterDB: Double
    var trimDB: Double
    var masterMuted: Bool
    var monoCheck: Bool
    var limiterOn: Bool
    var limiterCeilingDB: Double
    /// The device whose volume Live locked, and its volume and mute before (nil: the Mac can't set it).
    var outputUID: String
    var outputVolume: Float?
    var outputMuted: Bool?
}

enum LiveStore {
    static let key = "VE22LiveSaved"
    static func save(_ s: LiveSaved, _ d: UserDefaults) {
        if let data = try? JSONEncoder().encode(s) { d.set(data, forKey: key) }
    }
    static func load(_ d: UserDefaults) -> LiveSaved? {
        d.data(forKey: key).flatMap { try? JSONDecoder().decode(LiveSaved.self, from: $0) }
    }
    static func clear(_ d: UserDefaults) { d.removeObject(forKey: key) }
}

/// The Mac's volume and mute for an output device (Core Audio in the app, a stand-in in the tests).
protocol LiveVolumeControl {
    func volume(_ uid: String) -> Float?
    func canSetVolume(_ uid: String) -> Bool
    @discardableResult func setVolume(_ uid: String, _ v: Float) -> Bool
    func muted(_ uid: String) -> Bool?
    @discardableResult func setMuted(_ uid: String, _ on: Bool) -> Bool
}

enum LiveVolume {
    /// The calibrated level Live holds: 0.80 on the Mac's jack, full (0 dB) on an interface that has a volume.
    static func level(_ kind: LiveOutput.Kind) -> Float { kind == .jack ? 0.8 : 1.0 }

    /// Sets and returns the locked level, or nil when the Mac can't set this device's volume (Scarlett, Apollo:
    /// the monitor knob or UAD Console sets it) — then nothing is changed and the knob tip is shown instead.
    static func lock(_ o: LiveOutput, _ c: LiveVolumeControl) -> Float? {
        guard c.canSetVolume(o.deviceUID) else { return nil }
        let v = level(o.kind)
        c.setVolume(o.deviceUID, v)
        if c.muted(o.deviceUID) == true { c.setMuted(o.deviceUID, false) }
        return v
    }

    /// Puts the device's volume and mute back as they were before Live (only what was saved).
    static func restore(_ s: LiveSaved, _ c: LiveVolumeControl) {
        if let v = s.outputVolume { c.setVolume(s.outputUID, v) }
        if let m = s.outputMuted { c.setMuted(s.outputUID, m) }
    }
}

extension LiveOutput {
    static func selfTest(_ report: (Bool, String) -> Void) {
        report(abs(LiveMath.gain(-6) - 0.501187) < 1e-5 && abs(LiveMath.db(0.5) + 6.0206) < 1e-3 && LiveMath.gain(-200) == 0 && LiveMath.db(0) == -.infinity,
               "Live: dB ↔ gain (−6 dB = 0.501, 0.5 = −6.02 dB)")
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 4), r = UnsafeMutablePointer<Float>.allocate(capacity: 4)
        defer { l.deallocate(); r.deallocate() }
        l[0] = 1; r[0] = -1; l[1] = 0.5; r[1] = 0.5; l[2] = 0.8; r[2] = 0; l[3] = 0; r[3] = 0.2
        LiveMath.monoSum(l, r, 4)
        report(l[0] == 0 && r[0] == 0 && l[1] == 0.5 && r[1] == 0.5 && abs(l[2] - 0.4) < 1e-7 && l[2] == r[2] && abs(l[3] - 0.1) < 1e-7 && l[3] == r[3],
               "Live: mono sum is (L+R)/2 on both sides")
        let jack = describe(deviceName: "Built-in Output", deviceUID: "BuiltIn", builtInJack: true, pair: 0, channelNames: [])
        let mon = describe(deviceName: "Apollo Twin", deviceUID: "UA", builtInJack: false, pair: 0, channelNames: ["MON L", "MON R"])
        let hp = describe(deviceName: "Apollo Twin", deviceUID: "UA", builtInJack: false, pair: 1, channelNames: ["HP L", "HP R"])
        let scarlett = describe(deviceName: "Scarlett 2i2", deviceUID: "S", builtInJack: false, pair: 0, channelNames: [])
        let phones = describe(deviceName: "Scarlett 18i8", deviceUID: "S8", builtInJack: false, pair: 2, channelNames: ["Headphones 1 L", "Headphones 1 R"])
        let line = describe(deviceName: "Box", deviceUID: "B", builtInJack: false, pair: 1, channelNames: ["Line Out 3", "Line Out 4"])
        let other = describe(deviceName: "Box", deviceUID: "B", builtInJack: false, pair: 3, channelNames: ["", ""])
        let shampoo = describe(deviceName: "Box", deviceUID: "B", builtInJack: false, pair: 2, channelNames: ["Shampoo 5"])
        report(jack.name == "MacBook headphone jack" && jack.kind == .jack, "Live: built-in jack → \(jack.name)")
        report(mon.name == "Apollo Twin – Monitor outs" && mon.kind == .monitor && hp.name == "Apollo Twin – Headphones" && hp.kind == .headphones,
               "Live: Apollo MON/HP channels → \(mon.name), \(hp.name)")
        report(scarlett.name == "Scarlett 2i2 – Monitor outs" && phones.name == "Scarlett 18i8 – Headphones" && line.name == "Box – Line outs 3–4"
               && other.name == "Box – Outputs 7–8" && other.kind == .other && shampoo.kind == .other,
               "Live: unnamed pair 1–2 = monitor outs; headphones, line outs and other pairs by name (\(line.name), \(other.name))")
        let two = distinct([hp, describe(deviceName: "Apollo Twin", deviceUID: "UA", builtInJack: false, pair: 2, channelNames: ["HP 2 L", "HP 2 R"])])
        report(two.map(\.name) == ["Apollo Twin – Headphones (3–4)", "Apollo Twin – Headphones (5–6)"], "Live: two headphone outs get their channel numbers")
        report(jack.tip.contains("TS (Y) cable") && hp.tip.contains("TS (Y)") && mon.tip.contains("balanced TRS"), "Live: cable tip per output")
    }
}

/// A stand-in for the Mac's volume, for the tests: devices with and without a settable volume.
final class FakeVolume: LiveVolumeControl {
    var volumes: [String: Float] = [:]
    var mutes: [String: Bool] = [:]
    var settable: Set<String> = []
    func volume(_ uid: String) -> Float? { volumes[uid] }
    func canSetVolume(_ uid: String) -> Bool { settable.contains(uid) }
    func setVolume(_ uid: String, _ v: Float) -> Bool { guard settable.contains(uid) else { return false }; volumes[uid] = v; return true }
    func muted(_ uid: String) -> Bool? { mutes[uid] }
    func setMuted(_ uid: String, _ on: Bool) -> Bool { guard settable.contains(uid) else { return false }; mutes[uid] = on; return true }
}

enum LiveStateTests {
    static func selfTest(_ report: (Bool, String) -> Void) {
        let suite = "ve22-live-tests"
        guard let d = UserDefaults(suiteName: suite) else { report(false, "Live: test defaults"); return }
        d.removePersistentDomain(forName: suite)
        defer { d.removePersistentDomain(forName: suite) }
        let fake = FakeVolume()
        fake.settable = ["BuiltIn"]
        fake.volumes = ["BuiltIn": 0.42, "Scarlett": 1]
        fake.mutes = ["BuiltIn": true]
        let jack = LiveOutput(deviceUID: "BuiltIn", deviceName: "Built-in Output", pair: 0, name: "MacBook headphone jack", kind: .jack)
        let scarlett = LiveOutput(deviceUID: "Scarlett", deviceName: "Scarlett 2i2", pair: 0, name: "Scarlett 2i2 – Monitor outs", kind: .monitor)

        // A device with a settable volume: locked at 0.80 and unmuted, then put back.
        let saved = LiveSaved(wasRunning: true, monitorUID: "Old", monitorPair: 1, bufferFrames: 512, masterDB: -3, trimDB: 2, masterMuted: false,
                              monoCheck: false, limiterOn: false, limiterCeilingDB: -0.5, outputUID: "BuiltIn",
                              outputVolume: fake.volume("BuiltIn"), outputMuted: fake.muted("BuiltIn"))
        LiveStore.save(saved, d)
        let locked = LiveVolume.lock(jack, fake)
        report(locked == 0.8 && fake.volumes["BuiltIn"] == 0.8 && fake.mutes["BuiltIn"] == false, "Live: settable volume locked at 0.80 and unmuted")
        LiveVolume.restore(saved, fake)
        report(fake.volumes["BuiltIn"] == 0.42 && fake.mutes["BuiltIn"] == true, "Live off: volume 0.42 and mute put back")

        // A device without a settable volume: nothing changed (the knob tip is shown instead).
        report(LiveVolume.lock(scarlett, fake) == nil && fake.volumes["Scarlett"] == 1, "Live: an interface without a settable volume is left alone")

        // Crash recovery: what was saved before Live is still there for the next launch, and gone once restored.
        report(LiveStore.load(d) == saved, "Live: saved state survives (crash recovery reads it on the next launch)")
        LiveStore.clear(d)
        report(LiveStore.load(d) == nil, "Live: saved state cleared once restored")
    }
}

extension OutputStage {
    /// Live's audio checks: test tone level, gate ramps, limiter ceiling under overload.
    static func liveSelfTest(_ report: (Bool, String) -> Void) {
        let n = 48000, rate = 48000.0
        let l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { l.deallocate(); r.deallocate() }
        // Test tone: −18 dBFS ±0.1 dB once faded in; the program underneath is replaced.
        let a = OutputStage()
        a.toneOn = true
        for i in 0..<n { l[i] = 0.9; r[i] = 0.9 }
        a.process(l, r, n, sampleRate: rate)
        var peak: Float = 0
        for i in (n / 2)..<n { peak = max(peak, abs(l[i])) }
        let toneDB = 20 * log10(Double(peak))
        report(abs(toneDB + 18) <= 0.1, String(format: "Live: test tone at %.2f dBFS (−18 ± 0.1)", toneDB))
        var step: Float = 0
        for i in 1..<960 { step = max(step, abs(l[i] - l[i - 1])) }
        report(step < 0.02, String(format: "Live: test tone crossfades in over 20 ms without a jump (largest step %.4f)", step))
        for _ in 0..<31 { for i in 0..<n { l[i] = 0; r[i] = 0 }; a.process(l, r, n, sampleRate: rate) }
        report(!a.toneOn, "Live: test tone stops by itself after 30 s")

        // Gate: starts silent, ramps up over 200 ms in a straight line, closes in 50 ms.
        let b = OutputStage(); b.startsSilent = true; b.gateRiseSeconds = 0.2; b.gateOpen = true; b.reset()
        for i in 0..<n { l[i] = 0.5; r[i] = 0.5 }
        b.process(l, r, n, sampleRate: rate)
        var jump: Float = abs(l[0])
        for i in 1..<n { jump = max(jump, abs(l[i] - l[i - 1])) }
        let at100 = l[4800], at200 = l[9600]
        report(l[0] < 0.001 && abs(at100 - 0.25) < 0.01 && abs(at200 - 0.5) < 0.001 && jump < 0.001,
               String(format: "Live: ramps up from silence over 200 ms (%.3f at 100 ms, %.3f at 200 ms, largest step %.5f)", at100, at200, jump))
        b.gateOpen = false
        for i in 0..<n { l[i] = 0.5; r[i] = 0.5 }
        b.process(l, r, n, sampleRate: rate)
        report(l[2400] < 0.001 && l[1200] > 0.2, "Live off: fades out over 50 ms")

        // Limiter: a +12 dB overload never passes −1 dBFS.
        let c = OutputStage(); c.limiterOn = true; c.ceilingDB = -1
        for i in 0..<n { let v = 3.98 * Float(sin(2 * Double.pi * 440 * Double(i) / rate)); l[i] = v; r[i] = v }
        c.process(l, r, n, sampleRate: rate)
        var top: Float = 0
        for i in 0..<n { top = max(top, abs(l[i]), abs(r[i])) }
        report(top <= Float(pow(10, -1.0 / 20)) + 1e-6, String(format: "Live: +12 dB overload limited to %.2f dBFS (ceiling −1)", 20 * log10(Double(top))))
        report(c.takeMeter() == top, "Live: the meter reads after the limiter")
    }
}
