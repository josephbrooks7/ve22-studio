import Foundation
import os

// Virtual VE-22: a software model of the pedal's signal chain, driven by the
// same parameters as the hardware. These are original DSP models built from
// the documented parameter ranges, not BOSS's algorithms.
//
// Chain: MIC low cut → DYNAMICS (enhance, comp, de-esser, NS, EQ) →
// HARMONY → EFFECT → memory VOLUME → ECHO → OUT LEVEL → OUTPUT.

// MARK: - Building blocks

struct Biquad {
    var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    var z1: Float = 0, z2: Float = 0

    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    mutating func reset() { z1 = 0; z2 = 0 }

    private mutating func set(_ b0: Double, _ b1: Double, _ b2: Double, _ a0: Double, _ a1: Double, _ a2: Double) {
        self.b0 = Float(b0 / a0); self.b1 = Float(b1 / a0); self.b2 = Float(b2 / a0)
        self.a1 = Float(a1 / a0); self.a2 = Float(a2 / a0)
    }

    // RBJ cookbook filters.
    mutating func lowPass(_ f: Double, _ fs: Double, q: Double = 0.7071) {
        let w = 2 * Double.pi * min(f, fs * 0.45) / fs, a = sin(w) / (2 * q), c = cos(w)
        set((1 - c) / 2, 1 - c, (1 - c) / 2, 1 + a, -2 * c, 1 - a)
    }
    mutating func highPass(_ f: Double, _ fs: Double, q: Double = 0.7071) {
        let w = 2 * Double.pi * min(f, fs * 0.45) / fs, a = sin(w) / (2 * q), c = cos(w)
        set((1 + c) / 2, -(1 + c), (1 + c) / 2, 1 + a, -2 * c, 1 - a)
    }
    mutating func bandPass(_ f: Double, _ fs: Double, q: Double) {
        let w = 2 * Double.pi * min(f, fs * 0.45) / fs, a = sin(w) / (2 * q), c = cos(w)
        set(a, 0, -a, 1 + a, -2 * c, 1 - a)
    }
    mutating func peak(_ f: Double, _ fs: Double, gain db: Double, q: Double = 1) {
        let A = pow(10, db / 40), w = 2 * Double.pi * min(f, fs * 0.45) / fs, a = sin(w) / (2 * q), c = cos(w)
        set(1 + a * A, -2 * c, 1 - a * A, 1 + a / A, -2 * c, 1 - a / A)
    }
    mutating func lowShelf(_ f: Double, _ fs: Double, gain db: Double) {
        let A = pow(10, db / 40), w = 2 * Double.pi * f / fs, c = cos(w), s = sin(w), a = s / 2 * sqrt(2), r = 2 * sqrt(A) * a
        set(A * ((A + 1) - (A - 1) * c + r), 2 * A * ((A - 1) - (A + 1) * c), A * ((A + 1) - (A - 1) * c - r),
            (A + 1) + (A - 1) * c + r, -2 * ((A - 1) + (A + 1) * c), (A + 1) + (A - 1) * c - r)
    }
    mutating func highShelf(_ f: Double, _ fs: Double, gain db: Double) {
        let A = pow(10, db / 40), w = 2 * Double.pi * min(f, fs * 0.45) / fs, c = cos(w), s = sin(w), a = s / 2 * sqrt(2), r = 2 * sqrt(A) * a
        set(A * ((A + 1) + (A - 1) * c + r), -2 * A * ((A - 1) + (A + 1) * c), A * ((A + 1) + (A - 1) * c - r),
            (A + 1) - (A - 1) * c + r, 2 * ((A - 1) - (A + 1) * c), (A + 1) - (A - 1) * c - r)
    }
    mutating func pass() { set(1, 0, 0, 1, 0, 0) }
}

/// Circular buffer with fractional reads.
final class DelayLine {
    private let buffer: UnsafeMutablePointer<Float>
    private let mask: Int
    private var index = 0

    init(maxSamples: Int) {
        var size = 1
        while size < maxSamples + 4 { size <<= 1 }
        buffer = .allocate(capacity: size)
        buffer.initialize(repeating: 0, count: size)
        mask = size - 1
    }

    deinit { buffer.deallocate() }

    func write(_ x: Float) { buffer[index] = x; index = (index + 1) & mask }

    /// Sample written `delay` samples before the most recent one.
    func read(_ delay: Float) -> Float {
        let d = max(0, delay)
        let i = Int(d)
        let f = d - Float(i)
        let a = buffer[(index - 1 - i) & mask], b = buffer[(index - 2 - i) & mask]
        return a + (b - a) * f
    }

    func clear() { buffer.assign(repeating: 0, count: mask + 1) }
}

/// Pitch shifter: two crossfading read heads on a delay line.
final class PitchShifter {
    private let line: DelayLine
    private let window: Float
    private var phase: Float = 0

    init(sampleRate: Double, window seconds: Double = 0.04) {
        window = Float(sampleRate * seconds)
        line = DelayLine(maxSamples: Int(window) + 8)
    }

    func process(_ x: Float, ratio: Float) -> Float {
        line.write(x)
        phase += (1 - ratio) / window
        phase -= phase.rounded(.down)
        let p2 = (phase + 0.5) - (phase + 0.5).rounded(.down)
        let g1 = 0.5 - 0.5 * cos(2 * Float.pi * phase)
        let g2 = 0.5 - 0.5 * cos(2 * Float.pi * p2)
        return line.read(phase * window) * g1 + line.read(p2 * window) * g2
    }
}

/// YIN pitch detection on a downsampled copy of the input.
final class PitchTracker {
    private let rate: Double
    private let size = 1024
    private var ring: [Float]
    private var write = 0
    private var hop = 0
    private var decim = 0
    private var acc: Float = 0
    private var diff: [Float]
    /// Detected frequency in Hz, 0 when there is no clear pitch.
    private(set) var frequency: Double = 0

    init(sampleRate: Double) {
        rate = sampleRate / 2
        ring = [Float](repeating: 0, count: size)
        diff = [Float](repeating: 0, count: size / 2)
    }

    func push(_ x: Float) {
        acc += x
        decim += 1
        guard decim == 2 else { return }
        ring[write] = acc * 0.5
        write = (write + 1) % size
        acc = 0; decim = 0
        hop += 1
        if hop >= 256 { hop = 0; analyze() }
    }

    private func analyze() {
        let w = size / 2
        let minTau = Int(rate / 1100), maxTau = min(w - 1, Int(rate / 70))
        var energy: Float = 0
        for j in 0..<w { let v = ring[(write + j) % size]; energy += v * v }
        guard energy / Float(w) > 1e-6 else { frequency = 0; return }
        var running: Float = 0
        diff[0] = 1
        for tau in 1...maxTau {
            var d: Float = 0
            for j in 0..<w {
                let a = ring[(write + j) % size] - ring[(write + j + tau) % size]
                d += a * a
            }
            running += d
            diff[tau] = running > 0 ? d * Float(tau) / running : 1
        }
        var best = -1
        var tau = max(2, minTau)
        while tau < maxTau {
            if diff[tau] < 0.15 {
                while tau + 1 < maxTau && diff[tau + 1] < diff[tau] { tau += 1 }
                best = tau
                break
            }
            tau += 1
        }
        guard best > 0 else { frequency = 0; return }
        let a = diff[best - 1], b = diff[best], c = diff[min(maxTau, best + 1)]
        let shift = (a - c) / (2 * (a - 2 * b + c))
        let refined = Double(best) + (shift.isFinite ? Double(shift) : 0)
        frequency = rate / refined
    }
}

/// One-pole envelope follower.
struct Envelope {
    var value: Float = 0
    mutating func follow(_ x: Float, attack: Float, release: Float) -> Float {
        let a = abs(x)
        value += (a > value ? attack : release) * (a - value)
        return value
    }
}

// MARK: - Music helpers

enum VE22Music {
    static let major = [0, 2, 4, 5, 7, 9, 11]

    static func midi(_ f: Double) -> Double { 69 + 12 * log2(f / 440) }

    /// Semitones for a diatonic interval of `steps` scale steps from `note`,
    /// in the major key whose tonic is `root` (0 = C … 11 = B).
    static func diatonic(note: Double, steps: Int, root: Int) -> Double {
        let n = Int(note.rounded())
        let pc = ((n - root) % 12 + 12) % 12
        var degree = 0
        var best = 99
        for (i, s) in major.enumerated() where abs(s - pc) < best { best = abs(s - pc); degree = i }
        let base = n - (pc - major[degree])
        let total = degree + steps
        let octave = Int((Double(total) / 7).rounded(.down))
        let target = base - major[degree] + major[((total % 7) + 7) % 7] + 12 * octave
        return Double(target) - note
    }

    /// Nearest note in the chromatic scale or the key.
    static func corrected(note: Double, chromatic: Bool, root: Int) -> Double {
        if chromatic { return note.rounded() }
        let n = Int(note.rounded())
        var best = Double(n), distance = 99.0
        for k in (n - 2)...(n + 2) where major.contains(((k - root) % 12 + 12) % 12) {
            if abs(Double(k) - note) < distance { distance = abs(Double(k) - note); best = Double(k) }
        }
        return best
    }

    /// Scale steps of a harmony voice name such as "↑3" or "↓OCT".
    static func steps(_ voice: String) -> (steps: Int, octave: Int)? {
        switch voice {
        case "UNISON": return (0, 0)
        case "↑OCT": return (0, 1)
        case "↓OCT": return (0, -1)
        default:
            guard let n = Int(voice.dropFirst()) else { return nil }
            return (voice.hasPrefix("↑") ? n - 1 : -(n - 1), 0)
        }
    }
}

// MARK: - Settings snapshot

/// Parameter values read from the app, swapped in whole for the audio thread.
final class VE22DSPSettings {
    let values: [String: Int]
    let bypass: Bool
    let expression: Int

    init(values: [String: Int], bypass: Bool, expression: Int) {
        self.values = values
        self.bypass = bypass
        self.expression = expression
    }

    func v(_ id: String) -> Int { values[id] ?? VE22Catalog.byId[id]?.initial ?? 0 }
    func f(_ id: String) -> Float { Float(v(id)) }
    func choice(_ id: String) -> String { VE22Catalog.byId[id]?.choices?[safe: v(id)] ?? "" }
    func on(_ block: String) -> Bool { v("\(block)/SW") == 1 }

    static func from(_ d: VE22Device) -> VE22DSPSettings {
        var values: [String: Int] = [:]
        for p in VE22Catalog.all { values[p.id] = d.value(p.id) }
        values["MEMORY SETTING/VOLUME"] = d.liveVolume
        return VE22DSPSettings(values: values, bypass: d.bypass, expression: d.expression)
    }

    /// Hz of a filter choice such as "800 Hz", "1.25 kHz" or "FLAT" (nil).
    func hertz(_ id: String) -> Double? {
        let text = choice(id)
        guard text != "FLAT", let number = Double(text.split(separator: " ").first ?? "") else { return nil }
        return text.contains("kHz") ? number * 1000 : number
    }
}

// MARK: - Processor

final class VE22Processor {
    private(set) var sampleRate: Double = 48000
    private var settings = VE22DSPSettings(values: [:], bypass: false, expression: 100)
    private var pending: VE22DSPSettings?
    private let lock: UnsafeMutablePointer<os_unfair_lock> = {
        let l = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        l.initialize(to: os_unfair_lock())
        return l
    }()

    // State
    private var micCut = Biquad()
    private var eqLow = Biquad(), eqMid = Biquad(), eqHigh = Biquad(), enhancer = Biquad(), deessBand = Biquad()
    private var compEnv = Envelope(), gateEnv = Envelope(), deessEnv = Envelope()
    private var gateGain: Float = 1
    private var tracker: PitchTracker
    private var voices: [PitchShifter] = []
    private var voiceDelay: [DelayLine] = []
    private var harmonySemitones: [Double] = [0, 0, 0]
    private static let depthCents: [Double] = [0, 4, 8, 14]
    private var vibratoPhase: Float = 0
    private var correctShifter: PitchShifter
    private var correctRatio: Double = 1
    private var effectDelayL: DelayLine, effectDelayR: DelayLine
    private var lfo: Double = 0
    private var phaserState: [Float] = [0, 0, 0, 0, 0, 0, 0, 0]
    private var phaserFeedback: Float = 0
    private var flangerFeedback: Float = 0
    private var toneFilter = Biquad(), radioBand = Biquad()
    private var crushHold: Float = 0, crushCount = 0
    private var carrier: Double = 0
    private var slicerTime: Double = 0
    private var slicerGain: Float = 1
    private var vibratoRise: Float = 0
    private var shortDelay: DelayLine
    private var echoL: DelayLine, echoR: DelayLine
    private var echoCutL = (Biquad(), Biquad()), echoCutR = (Biquad(), Biquad())
    private var reverb: Reverb
    private var revCutIn = (Biquad(), Biquad())
    private var preDelay: DelayLine
    private var cutsKey = ""
    // Per-block caches, so the per-sample path avoids lookups and allocation.
    private var micLowCut = false, micHigh = false
    private var dynOn = false, harmonyOn = false, effectOn = false, echoOn = false
    private var effectType = "", echoType = ""
    private var blockVoices: [Voice] = []
    private var harmonyDirect: Float = 1, harmonyEffect: Float = 1
    private var volume: Float = 1
    private var echoLevel: Float = 0

    init(sampleRate: Double = 48000) {
        self.sampleRate = sampleRate
        tracker = PitchTracker(sampleRate: sampleRate)
        correctShifter = PitchShifter(sampleRate: sampleRate, window: 0.03)
        effectDelayL = DelayLine(maxSamples: Int(sampleRate * 0.12))
        effectDelayR = DelayLine(maxSamples: Int(sampleRate * 0.12))
        shortDelay = DelayLine(maxSamples: Int(sampleRate * 0.12))
        echoL = DelayLine(maxSamples: Int(sampleRate * 2.1))
        echoR = DelayLine(maxSamples: Int(sampleRate * 2.1))
        preDelay = DelayLine(maxSamples: Int(sampleRate * 0.55))
        reverb = Reverb(sampleRate: sampleRate)
        voices = (0..<3).map { _ in PitchShifter(sampleRate: sampleRate) }
        voiceDelay = (0..<3).map { _ in DelayLine(maxSamples: Int(sampleRate * 0.12)) }
    }

    deinit { lock.deinitialize(count: 1); lock.deallocate() }

    /// Called from the app whenever a setting changes.
    func update(_ s: VE22DSPSettings) {
        os_unfair_lock_lock(lock)
        pending = s
        os_unfair_lock_unlock(lock)
    }

    var detectedFrequency: Double { tracker.frequency }

    /// Processes mono input into stereo output. Safe to call on the audio thread.
    func process(input: UnsafePointer<Float>, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        os_unfair_lock_lock(lock)
        if let p = pending { settings = p; pending = nil }
        os_unfair_lock_unlock(lock)
        let s = settings
        let fs = sampleRate
        prepare(s, fs)
        let outputLevel = s.f("MEMORY SETTING/OUT LEVEL") / 100 * s.f("OUTPUT/MST LEVEL") / 100
        let mono = s.choice("OUTPUT/MODE") == "MONO"
        for i in 0..<frames {
            var x = input[i]
            if micLowCut { x = micCut.process(x) }
            if micHigh { x *= 2 }
            if s.bypass {
                left[i] = x * outputLevel
                right[i] = x * outputLevel
                continue
            }
            tracker.push(x)
            if dynOn { x = dynamics(x, s) }
            var (l, r) = harmony(x)
            (l, r) = effect(l, r, s)
            l *= volume; r *= volume
            (l, r) = echo(l, r, s)
            l *= outputLevel; r *= outputLevel
            if mono { let m = 0.5 * (l + r); l = m; r = m }
            left[i] = max(-1, min(1, l))
            right[i] = max(-1, min(1, r))
        }
    }

    /// Filter coefficients, once per block.
    private func prepare(_ s: VE22DSPSettings, _ fs: Double) {
        micCut.highPass(100, fs)
        eqLow.lowShelf(120, fs, gain: Double(s.v("DYNAMICS/LOW GAIN")))
        eqMid.peak(s.hertz("DYNAMICS/MID FREQ") ?? 1000, fs, gain: Double(s.v("DYNAMICS/MID GAIN")), q: 1)
        eqHigh.highShelf(8000, fs, gain: Double(s.v("DYNAMICS/HIGH GAIN")))
        enhancer.highShelf(4000, fs, gain: Double(s.v("DYNAMICS/ENHANCE")) * 0.08)
        deessBand.bandPass(6500, fs, q: 1.5)
        let tone = Double(s.v("EFFECT/D:TONE"))
        toneFilter.lowPass(2000 * pow(4, tone / 50), fs)
        radioBand.bandPass(1400, fs, q: 0.9)
        micLowCut = s.v("MIC/LOW CUT") == 1
        micHigh = s.v("MIC/GAIN") == 1
        dynOn = s.on("DYNAMICS"); harmonyOn = s.on("HARMONY"); effectOn = s.on("EFFECT"); echoOn = s.on("ECHO")
        effectType = s.choice("EFFECT/TYPE")
        echoType = s.choice("ECHO/TYPE")
        blockVoices = Array(intervals(s).prefix(3))
        harmonyDirect = s.f("HARMONY/D.LEVEL") / 100
        harmonyEffect = s.f("HARMONY/E.LEVEL") / 100
        volume = s.f("MEMORY SETTING/VOLUME") / 100
        echoLevel = s.f("ECHO/LEVEL") / 100 * s.f("ECHO/MST LEVEL") / 50
        if echoType != "DELAY" {
            let scale: [String: Double] = ["AMB": 0.35, "AMBIENCE": 0.35, "ROOM": 0.6, "HALL": 1, "PLATE": 0.8]
            let size = scale[echoType.replacingOccurrences(of: "DL+", with: "")] ?? 1
            reverb.configure(rt60: Double(s.v("ECHO/REV TIME")) / 10, size: size, density: Double(s.v("ECHO/DENSITY")) / 10)
        }
        let key = "\(s.v("ECHO/DLY LOW CUT"))-\(s.v("ECHO/DLY HIGH CUT"))-\(s.v("ECHO/REV LOW CUT"))-\(s.v("ECHO/REV HIGH CUT"))-\(fs)"
        if key != cutsKey {
            cutsKey = key
            for (id, pair) in [("ECHO/DLY", 0), ("ECHO/REV", 1)] {
                var low = Biquad(), high = Biquad()
                if let f = s.hertz("\(id) LOW CUT") { low.highPass(f, fs) } else { low.pass() }
                if let f = s.hertz("\(id) HIGH CUT") { high.lowPass(f, fs) } else { high.pass() }
                if pair == 0 { echoCutL = (low, high); echoCutR = (low, high) } else { revCutIn = (low, high) }
            }
        }
    }

    // MARK: Dynamics

    private func dynamics(_ input: Float, _ s: VE22DSPSettings) -> Float {
        var x = input
        let ns = s.f("DYNAMICS/NS")
        if ns > 0 {
            let env = gateEnv.follow(x, attack: 0.01, release: 0.0005)
            let threshold = pow(10, (-80 + ns * 0.4) / 20)
            let target: Float = env > threshold ? 1 : 0
            gateGain += (target - gateGain) * (target > gateGain ? 0.01 : 0.0005)
            x *= gateGain
        }
        let enhance = s.f("DYNAMICS/ENHANCE")
        if enhance > 0 { x = enhancer.process(x) }
        let comp = s.f("DYNAMICS/COMP")
        if comp > 0 {
            let env = compEnv.follow(x, attack: 0.003, release: 0.0002)
            let threshold = pow(10, -comp * 0.4 / 20)
            if env > threshold {
                let over = env / threshold
                x *= pow(over, -0.75) * (1 + comp * 0.01)
            } else {
                x *= 1 + comp * 0.01
            }
        }
        let deess = s.f("DYNAMICS/DE-ESSER")
        if deess > 0 {
            let band = deessBand.process(x)
            let env = deessEnv.follow(band, attack: 0.01, release: 0.0005)
            let threshold = pow(10, (-10 - deess * 0.3) / 20)
            if env > threshold { x -= band * min(1, (env - threshold) / env) }
        }
        x = eqHigh.process(eqMid.process(eqLow.process(x)))
        return x * pow(10, s.f("DYNAMICS/EQ LEVEL") / 20)
    }

    // MARK: Harmony

    private struct Voice { var semitones: Double; var cents: Double; var pan: Float; var level: Float; var depth: Int; var delay: Float }

    private func intervals(_ s: VE22DSPSettings) -> [Voice] {
        let type = s.choice("HARMONY/TYPE")
        let root = s.v("HARMONY/KEY")
        let note = tracker.frequency > 0 ? VE22Music.midi(tracker.frequency) : nil
        func voice(_ prefix: String, _ name: String?) -> Voice {
            var semitones = 0.0
            if let name = name, let (steps, octave) = VE22Music.steps(name) {
                semitones = Double(12 * octave)
                if steps != 0, let n = note { semitones += VE22Music.diatonic(note: n, steps: steps, root: root) }
                else if steps != 0 { semitones += Double(steps) * 1.75 }
            }
            let depth = s.v("HARMONY/\(prefix) DEPTH")
            return Voice(semitones: semitones, cents: name == nil ? 9 : 0, pan: s.f("HARMONY/\(prefix) PAN") / 100,
                         level: s.f("HARMONY/\(prefix) LEVEL") / 100, depth: depth,
                         delay: s.f("HARMONY/\(prefix) DELAY") * Float(sampleRate) * 0.004)
        }
        switch type {
        case "DOUBLE": return [voice("V1", nil)]
        case "TRIPLE":
            var v2 = voice("V2", nil); v2.cents = -9
            return [voice("V1", nil), v2]
        case "MANUAL":
            return ["VOICE 1", "VOICE 2"].map { voice($0, s.choice("HARMONY/\($0) VOICE")) }
        default:
            let parts = type.replacingOccurrences(of: "+DBL", with: " DBL").split(separator: " ").map(String.init)
            return parts.map { $0 == "DBL" ? voice("DBL", nil) : voice($0, $0) }
        }
    }

    private func harmony(_ x: Float) -> (Float, Float) {
        guard harmonyOn else { return (x, x) }
        let direct = x * harmonyDirect
        let effect = harmonyEffect
        var l = direct, r = direct
        vibratoPhase += Float(2 * Double.pi * 5 / sampleRate)
        if vibratoPhase > 2 * Float.pi { vibratoPhase -= 2 * Float.pi }
        for i in 0..<blockVoices.count {
            let v = blockVoices[i]
            let wobble = Double(sin(vibratoPhase + Float(i))) * Self.depthCents[min(3, max(0, v.depth))] * 0.3
            let target = v.semitones + (v.cents + wobble) / 100
            harmonySemitones[i] += (target - harmonySemitones[i]) * 0.002
            let ratio = Float(pow(2, harmonySemitones[i] / 12))
            voiceDelay[i].write(x)
            let delayed = voiceDelay[i].read(v.delay + Float(v.depth) * 0.004 * Float(sampleRate))
            let y = voices[i].process(delayed, ratio: ratio) * v.level * effect
            let pan = (v.pan + 1) / 2
            l += y * sqrt(1 - pan)
            r += y * sqrt(pan)
        }
        return (l, r)
    }

    // MARK: Effects

    private func rate(_ value: Float) -> Double { 0.1 * pow(100, Double(value) / 100) }

    private func effect(_ l: Float, _ r: Float, _ s: VE22DSPSettings) -> (Float, Float) {
        guard effectOn else { return (l, r) }
        let fs = Float(sampleRate)
        let type = effectType
        let mono = 0.5 * (l + r)
        func distortion(_ x: Float) -> Float {
            let drive = 1 + s.f("EFFECT/D:GAIN") * 0.5
            let y = toneFilter.process(tanh(x * drive) / tanh(drive))
            return y * s.f("EFFECT/D:E.LEVEL") / 100 + x * s.f("EFFECT/D:D.LEVEL") / 100
        }
        func chorus(_ l: Float, _ r: Float) -> (Float, Float) {
            lfo += rate(s.f("EFFECT/C:RATE")) / sampleRate
            let depth = s.f("EFFECT/C:DEPTH") / 100 * 0.005 * fs
            let base = (s.f("EFFECT/C:PRE-DLY") / 10 + 8) * 0.001 * fs
            let stereo = s.choice("EFFECT/C:MODE") == "STEREO"
            effectDelayL.write(0.5 * (l + r))
            let a = effectDelayL.read(base + depth * Float(1 + sin(2 * Double.pi * lfo)) / 2)
            let b = effectDelayL.read(base + depth * Float(1 + sin(2 * Double.pi * lfo + (stereo ? Double.pi : 0))) / 2)
            let e = s.f("EFFECT/C:E.LEVEL") / 100, d = s.f("EFFECT/C:D.LEVEL") / 100
            return (l * d + a * e, r * d + b * e)
        }
        func flanger(_ l: Float, _ r: Float) -> (Float, Float) {
            lfo += rate(s.f("EFFECT/F:RATE")) / sampleRate
            let base = (0.5 + s.f("EFFECT/F:MANUAL") / 100 * 8) * 0.001 * fs
            let depth = s.f("EFFECT/F:DEPTH") / 100 * base * 0.9
            let feedback = s.f("EFFECT/F:RESO") / 100 * 0.9
            effectDelayL.write(0.5 * (l + r) + flangerFeedback * feedback)
            let w = effectDelayL.read(base - depth * Float(sin(2 * Double.pi * lfo)))
            flangerFeedback = w
            let e = s.f("EFFECT/F:E.LEVEL") / 100, d = s.f("EFFECT/F:D.LEVEL") / 100
            return (l * d + w * e, r * d + w * e)
        }
        func phaser(_ l: Float, _ r: Float) -> (Float, Float) {
            lfo += rate(s.f("EFFECT/P:RATE")) / sampleRate
            let center = 200 * pow(10, Double(s.f("EFFECT/P:MANUAL")) / 100 * 1.3)
            let sweep = center * pow(2, Double(s.f("EFFECT/P:DEPTH")) / 100 * 1.5 * sin(2 * Double.pi * lfo))
            let t = Float(tan(Double.pi * min(sweep, sampleRate * 0.45) / sampleRate))
            let coefficient = (t - 1) / (t + 1)
            var y = 0.5 * (l + r) + phaserFeedback * s.f("EFFECT/P:RESO") / 100 * 0.7
            for k in 0..<4 {
                let out = coefficient * y + phaserState[k]
                phaserState[k] = y - coefficient * out
                y = out
            }
            phaserFeedback = y
            let e = s.f("EFFECT/P:E.LEVEL") / 100, d = s.f("EFFECT/P:D.LEVEL") / 100
            return (l * d + y * e, r * d + y * e)
        }
        switch type {
        case "PTC CRCT":
            let y = pitchCorrect(mono, s)
            return (y, y)
        case "SHORT DL":
            let delay = s.f("EFFECT/SDL TIME") * 0.001 * fs
            let wet = shortDelay.read(delay)
            shortDelay.write(mono + wet * s.f("EFFECT/SDL FEEDBACK") / 100 * 0.9)
            let e = wet * s.f("EFFECT/SDL E.LEVEL") / 100
            return (l + e, r + e)
        case "CHORUS": return chorus(l, r)
        case "FLANGER": return flanger(l, r)
        case "PHASER": return phaser(l, r)
        case "VIBRATO":
            lfo += rate(s.f("EFFECT/VIB RATE")) / sampleRate
            vibratoRise = min(1, vibratoRise + 1 / (Float(sampleRate) * (0.01 + s.f("EFFECT/VIB RISE TIME") / 100 * 2)))
            let depth = s.f("EFFECT/VIB DEPTH") / 100 * 0.004 * fs * vibratoRise
            effectDelayL.write(mono)
            let y = effectDelayL.read(0.002 * fs + depth * Float(1 + sin(2 * Double.pi * lfo))) * s.f("EFFECT/VIB LEVEL") / 100
            return (y, y)
        case "DIST": let y = distortion(mono); return (y, y)
        case "DIST+CHO": let y = distortion(mono); return chorus(y, y)
        case "DIST+FL": let y = distortion(mono); return flanger(y, y)
        case "DIST+PH": let y = distortion(mono); return phaser(y, y)
        case "RING MOD":
            var frequency = 20 * pow(100, Double(s.f("EFFECT/RING FREQ")) / 100)
            if s.choice("EFFECT/RING MODE") != "NORMAL", tracker.frequency > 0 { frequency = tracker.frequency * (0.5 + Double(s.f("EFFECT/RING FREQ")) / 50) }
            carrier += frequency / sampleRate
            if carrier > 1 { carrier -= 1 }
            let wet = mono * Float(sin(2 * Double.pi * carrier))
            let y = wet * s.f("EFFECT/RING E.LEVEL") / 100 + mono * s.f("EFFECT/RING D.LEVEL") / 100
            return (y, y)
        case "SLICER":
            let bpm = max(40, s.f("MEMORY SETTING/BPM"))
            let stepsPerBeat = 1 + Double(s.f("EFFECT/SLC RATE")) / 100 * 7
            slicerTime += Double(bpm) / 60 * stepsPerBeat / sampleRate
            let step = Int(slicerTime) % 16
            let within = Float(slicerTime - slicerTime.rounded(.down))
            let pattern = Self.slicerPatterns[(s.v("EFFECT/SLC PATTERN") - 1 + 20) % 20]
            let open = (pattern >> (15 - step)) & 1 == 1 && within < s.f("EFFECT/SLC DUTY") / 100
            let target: Float = open ? 1 : 1 - s.f("EFFECT/SLC DEPTH") / 100
            slicerGain += (target - slicerGain) * (0.0005 + (100 - s.f("EFFECT/SLC ATTACK")) / 100 * 0.05)
            return (l * slicerGain, r * slicerGain)
        case "RADIO":
            let band = radioBand.process(mono)
            let y = crush(tanh(band * 3), bits: Float(12 - s.v("EFFECT/RADIO LO-FI")), hold: s.v("EFFECT/RADIO LO-FI") / 2 + 1)
            let out = y * s.f("EFFECT/RADIO LEVEL") / 100
            return (out, out)
        case "LO-FI":
            let y = crush(mono, bits: s.f("EFFECT/LOFI BIT"), hold: s.v("EFFECT/LOFI SAMPLE"))
            let balance = s.f("EFFECT/LOFI BALANCE") / 100
            return (l * (1 - balance) + y * balance, r * (1 - balance) + y * balance)
        default: return (l, r)
        }
    }

    private func pitchCorrect(_ x: Float, _ s: VE22DSPSettings) -> Float {
        let mode = s.choice("EFFECT/PTC MODE")
        let shift = Double(s.v("EFFECT/PTC SHIFT"))
        var target = 1.0
        if tracker.frequency > 0 {
            let note = VE22Music.midi(tracker.frequency)
            let goal: Double
            if mode == "ROBOT" {
                let pc = Double(s.v("EFFECT/PTC NOTE"))
                goal = (note / 12).rounded(.down) * 12 + pc + (note.truncatingRemainder(dividingBy: 12) - pc > 6 ? 12 : 0)
            } else if mode == "FLAT" {
                goal = note
            } else {
                goal = VE22Music.corrected(note: note, chromatic: s.choice("EFFECT/PTC SCALE") == "CHROM", root: s.v("EFFECT/PTC KEY"))
            }
            target = pow(2, (goal - note + shift) / 12)
        } else {
            target = pow(2, shift / 12)
        }
        let speeds: [String: Double] = ["SOFT": 0.0004, "HARD": 0.004, "ELECTRIC": 1, "ROBOT": 1, "FLAT": 0.002]
        let speed = min(1, (speeds[mode] ?? 0.002) * (1 + Double(s.v("EFFECT/PTC SPEED"))))
        correctRatio += (target - correctRatio) * speed
        return correctShifter.process(x, ratio: Float(correctRatio))
    }

    private func crush(_ x: Float, bits: Float, hold: Int) -> Float {
        crushCount += 1
        if crushCount >= max(1, hold) {
            crushCount = 0
            let steps = pow(2, max(1, bits) - 1)
            crushHold = (x * steps).rounded() / steps
        }
        return crushHold
    }

    /// 16-step on/off patterns for the slicer.
    static let slicerPatterns: [Int] = [0xAAAA, 0xCCCC, 0xF0F0, 0x8888, 0xEEEE, 0xA5A5, 0xB6DB, 0x9249, 0xDDDD, 0x8080,
                                        0xFAFA, 0xCAAA, 0xE4E4, 0x9999, 0xF888, 0xAA80, 0xC3C3, 0x9696, 0xFE00, 0xF00F]

    // MARK: Echo

    private func echo(_ l: Float, _ r: Float, _ s: VE22DSPSettings) -> (Float, Float) {
        guard echoOn else { return (l, r) }
        let type = echoType
        let level = echoLevel
        var wetL: Float = 0, wetR: Float = 0
        let fs = Float(sampleRate)
        if type == "DELAY" || type.hasPrefix("DL+") {
            let time = s.f("ECHO/DLY TIME") * 0.001 * fs
            let feedback = s.f("ECHO/DLY FDBK") / 100 * 0.95
            let gain = s.f("ECHO/DLY LEVEL") / 100
            let a = echoL.read(time - 1), b = echoR.read(time - 1)
            let input = 0.5 * (l + r)
            var fa = echoCutL.1.process(echoCutL.0.process(a))
            var fb = echoCutR.1.process(echoCutR.0.process(b))
            if fa.isNaN { fa = 0 }
            if fb.isNaN { fb = 0 }
            if s.choice("ECHO/DLY TYPE") == "PAN" {
                echoL.write(input + fb * feedback)
                echoR.write(fa * feedback)
            } else {
                echoL.write(input + fa * feedback)
                echoR.write(input + fb * feedback)
            }
            wetL += fa * gain
            wetR += (s.choice("ECHO/DLY TYPE") == "PAN" ? fb : fa) * gain
        }
        if type != "DELAY" {
            let mono = revCutIn.1.process(revCutIn.0.process(0.5 * (l + r)))
            preDelay.write(mono)
            let delayed = preDelay.read(s.f("ECHO/REV PRE D") * 0.001 * fs)
            let (rl, rr) = reverb.process(delayed)
            let gain = s.f("ECHO/REV LEVEL") / 100
            wetL += rl * gain
            wetR += rr * gain
        }
        return (l + wetL * level, r + wetR * level)
    }
}

/// Schroeder–Moorer reverb: parallel combs, series allpasses, per channel.
final class Reverb {
    private let fs: Double
    private var combs: [(line: DelayLine, length: Int, store: Float)] = []
    private var baseLengths: [Int] = []
    private var allpasses: [(line: DelayLine, length: Int)] = []
    private var feedback: [Float] = []
    private var damping: Float = 0.2
    private var diffusion: Float = 0.5
    private var key = ""
    private static let combTimes = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617]
    private static let allpassTimes = [556, 441, 341, 225]

    init(sampleRate: Double) {
        fs = sampleRate
        let scale = sampleRate / 44100
        for spread in [0, 23] {
            for t in Self.combTimes {
                let n = Int(Double(t + spread) * scale * 1.6)
                combs.append((DelayLine(maxSamples: n + 4), n, 0))
                baseLengths.append(n)
            }
            for t in Self.allpassTimes {
                let n = Int(Double(t + spread) * scale)
                allpasses.append((DelayLine(maxSamples: n + 4), n))
            }
        }
        feedback = [Float](repeating: 0.8, count: combs.count)
    }

    func configure(rt60: Double, size: Double, density: Double) {
        let k = "\(rt60)-\(size)-\(density)"
        guard k != key else { return }
        key = k
        let rt = max(0.1, rt60)
        for i in combs.indices {
            let length = Double(baseLengths[i]) * min(1.6, max(0.3, size)) / 1.6
            combs[i].length = max(8, Int(length))
            feedback[i] = Float(pow(10, -3 * length / (rt * fs)))
        }
        diffusion = Float(0.3 + 0.4 * density)
    }

    func process(_ x: Float) -> (Float, Float) {
        var left: Float = 0, right: Float = 0
        for channel in 0..<2 {
            var sum: Float = 0
            for k in 0..<8 {
                let i = channel * 8 + k
                let y = combs[i].line.read(Float(combs[i].length - 1))
                combs[i].store = y * (1 - damping) + combs[i].store * damping
                combs[i].line.write(x * 0.03 + combs[i].store * feedback[i])
                sum += y
            }
            for k in 0..<4 {
                let i = channel * 4 + k
                let delayed = allpasses[i].line.read(Float(allpasses[i].length - 1))
                let v = sum + delayed * diffusion
                allpasses[i].line.write(v)
                sum = delayed - v * diffusion
            }
            if channel == 0 { left = sum * 3 } else { right = sum * 3 }
        }
        return (left, right)
    }
}
