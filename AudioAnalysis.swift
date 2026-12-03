import Foundation

// Measurement signals and analysis for testing the VE-22 through USB audio.
// Foundation only, so it runs in the engine tests.
//
// Every test signal starts with a click. Finding that click in the
// recording gives the round-trip latency and lines up the rest.

struct VE22ResponsePoint: Codable, Equatable {
    var frequency: Double
    var level: Double   // dB
}

struct VE22FilterEstimate: Codable, Equatable {
    enum Kind: String, Codable { case lowCut, highCut }
    var kind: Kind
    /// Frequency where the response is 3 dB below the passband.
    var cutoff: Double
    /// Steepness beyond the cutoff, in dB per octave.
    var slope: Double
}

struct VE22Echo: Codable, Equatable {
    var time: Double    // seconds after the direct sound
    var level: Double   // dB relative to the direct sound
}

enum VE22Analysis {
    /// One-third-octave centers from 20 Hz to 16 kHz.
    static let frequencies: [Double] = [20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800,
                                        1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000, 10000, 12500, 16000]

    static let clickAt = 0.1         // seconds of silence before the click
    static let afterClick = 0.6      // seconds between the click and the tones
    static let toneLength = 0.25
    static let toneGap = 0.05
    static let toneAmplitude: Float = 0.25

    // MARK: Signals

    /// A short raised-cosine click, about 0.5 ms long.
    static func click(sampleRate: Double, amplitude: Float = 0.8) -> [Float] {
        let n = max(3, Int(sampleRate * 0.0005))
        return (0..<n).map { i in amplitude * Float(0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1))) }
    }

    /// Click, then silence, for delay, reverb and latency measurements.
    static func clickSignal(sampleRate: Double, length: Double) -> [Float] {
        var signal = [Float](repeating: 0, count: Int(sampleRate * length))
        let start = Int(sampleRate * clickAt)
        for (i, v) in click(sampleRate: sampleRate).enumerated() where start + i < signal.count { signal[start + i] = v }
        return signal
    }

    /// Start of each tone in the stepped-tone signal, in samples from the click.
    static func toneOffsets(sampleRate: Double) -> [Int] {
        frequencies.indices.map { i in Int(sampleRate * (afterClick + Double(i) * (toneLength + toneGap))) }
    }

    /// Click, then one tone per frequency. `gain` shapes the tones, for tests.
    static func steppedTones(sampleRate: Double, gain: (Double) -> Double = { _ in 1 }) -> [Float] {
        let clickStart = Int(sampleRate * clickAt)
        let toneCount = Int(sampleRate * toneLength)
        let fade = Int(sampleRate * 0.005)
        let total = clickStart + Int(sampleRate * (afterClick + Double(frequencies.count) * (toneLength + toneGap) + 0.3))
        var signal = [Float](repeating: 0, count: total)
        for (i, v) in click(sampleRate: sampleRate).enumerated() { signal[clickStart + i] = v }
        for (index, f) in frequencies.enumerated() {
            let start = clickStart + toneOffsets(sampleRate: sampleRate)[index]
            let a = Double(toneAmplitude) * gain(f)
            for i in 0..<toneCount {
                let envelope = Double(min(1, Double(min(i, toneCount - 1 - i)) / Double(fade)))
                signal[start + i] = Float(a * envelope * sin(2 * Double.pi * f * Double(i) / sampleRate))
            }
        }
        return signal
    }

    // MARK: Levels

    static func decibels(_ amplitude: Double) -> Double { 20 * log10(max(amplitude, 1e-9)) }

    /// Amplitude of one frequency in a stretch of samples (Hann-windowed DFT bin).
    static func amplitude(_ x: [Float], start: Int, count: Int, frequency: Double, sampleRate: Double) -> Double {
        let start = max(0, start), end = min(x.count, start + count)
        guard end - start > 8 else { return 0 }
        let n = end - start
        var re = 0.0, im = 0.0, windowSum = 0.0
        let w = 2 * Double.pi * frequency / sampleRate
        for i in 0..<n {
            let hann = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1))
            let v = Double(x[start + i]) * hann
            re += v * cos(w * Double(i))
            im -= v * sin(w * Double(i))
            windowSum += hann
        }
        return 2 * sqrt(re * re + im * im) / windowSum
    }

    // MARK: Timing

    /// Sample index of the first click in a recording, found from its peak.
    static func firstOnset(_ x: [Float], threshold: Float = 0.05) -> Int? {
        guard let peak = x.map({ abs($0) }).max(), peak > 0.001 else { return nil }
        let limit = max(threshold, peak * 0.3)
        guard let first = x.firstIndex(where: { abs($0) >= limit }) else { return nil }
        let window = first..<min(x.count, first + 64)
        return window.max { abs(x[$0]) < abs(x[$1]) }
    }

    /// Round-trip latency: where the click arrives, minus where it was sent.
    static func latency(recording: [Float], sampleRate: Double) -> Double? {
        guard let onset = firstOnset(recording) else { return nil }
        return Double(onset) / sampleRate - clickAt
    }

    /// Distinct peaks of the click response after the direct sound.
    static func echoes(recording x: [Float], sampleRate: Double, floor: Double = -40) -> [VE22Echo] {
        guard let direct = firstOnset(x) else { return [] }
        let directLevel = Double(abs(x[direct]))
        // Smooth over 1 ms so one repeat makes one peak.
        let width = max(1, Int(sampleRate * 0.001))
        var envelope = [Float](repeating: 0, count: x.count)
        var running: Float = 0
        for i in 0..<x.count {
            running += abs(x[i])
            if i >= width { running -= abs(x[i - width]) }
            envelope[i] = running / Float(width)
        }
        let directEnvelope = Double(envelope[min(x.count - 1, direct + width / 2)])
        let minimumGap = Int(sampleRate * 0.02)
        var result: [VE22Echo] = []
        var i = direct + minimumGap
        while i < x.count - 1 {
            let v = Double(envelope[i])
            let level = decibels(v / max(directEnvelope, 1e-9))
            if level > floor, envelope[i] >= envelope[i - 1], envelope[i] > envelope[i + 1] {
                let end = min(x.count, i + minimumGap)
                if let top = (i..<end).max(by: { envelope[$0] < envelope[$1] }), top == i {
                    result.append(VE22Echo(time: Double(i - direct) / sampleRate, level: level))
                    i += minimumGap
                    continue
                }
            }
            i += 1
        }
        _ = directLevel
        return result
    }

    /// Reverb decay time (RT60) from the click response, by backward
    /// (Schroeder) integration. Uses -5 to -25 dB, or -5 to -15 dB if the
    /// tail is too short.
    static func decayTime(recording x: [Float], sampleRate: Double) -> Double? {
        guard let direct = firstOnset(x) else { return nil }
        let start = direct + Int(sampleRate * 0.002)
        guard start < x.count - Int(sampleRate * 0.05) else { return nil }
        let energy = x[start...].map { Double($0) * Double($0) }
        var remaining = energy.reduce(0, +)
        guard remaining > 0 else { return nil }
        let total = remaining
        var curve = [Double](repeating: 0, count: energy.count)
        for (i, e) in energy.enumerated() {
            curve[i] = 10 * log10(max(remaining / total, 1e-12))
            remaining -= e
        }
        func time(at db: Double) -> Double? {
            curve.firstIndex { $0 <= db }.map { Double($0) / sampleRate }
        }
        if let a = time(at: -5), let b = time(at: -25), b > a { return (b - a) * 3 }
        if let a = time(at: -5), let b = time(at: -15), b > a { return (b - a) * 6 }
        return nil
    }

    // MARK: Frequency response

    /// Level of each tone in a stepped-tone recording.
    static func toneResponse(recording x: [Float], sampleRate: Double) -> [VE22ResponsePoint]? {
        guard let onset = firstOnset(x) else { return nil }
        let count = Int(sampleRate * toneLength)
        let skip = Int(sampleRate * 0.03)
        return zip(frequencies, toneOffsets(sampleRate: sampleRate)).map { f, offset in
            let a = amplitude(x, start: onset + offset + skip, count: count - 2 * skip, frequency: f, sampleRate: sampleRate)
            return VE22ResponsePoint(frequency: f, level: decibels(a / Double(toneAmplitude)))
        }
    }

    /// Spectrum of one stretch of a click response, at each analysis frequency.
    static func spectrum(_ x: [Float], start: Int, count: Int, sampleRate: Double) -> [VE22ResponsePoint] {
        frequencies.map { f in VE22ResponsePoint(frequency: f, level: decibels(amplitude(x, start: start, count: count, frequency: f, sampleRate: sampleRate))) }
    }

    /// Response of the first repeat relative to the direct sound. This shows
    /// the delay's LOW CUT and HIGH CUT. Frequencies too low for the window
    /// are left out.
    static func echoResponse(recording x: [Float], sampleRate: Double) -> [VE22ResponsePoint]? {
        guard let direct = firstOnset(x), let echo = echoes(recording: x, sampleRate: sampleRate).first else { return nil }
        let gap = Int(echo.time * sampleRate)
        let window = min(Int(sampleRate * 0.05), gap / 2)
        let lead = window / 8
        let a = spectrum(x, start: direct - lead, count: window, sampleRate: sampleRate)
        let b = spectrum(x, start: direct + gap - lead, count: window, sampleRate: sampleRate)
        let lowest = 2 * sampleRate / Double(window)
        return zip(a, b).filter { $0.0.frequency >= lowest }.map { VE22ResponsePoint(frequency: $0.0.frequency, level: $0.1.level - $0.0.level) }
    }

    /// Response relative to a reference measurement (normally all effects off).
    static func relative(_ measured: [VE22ResponsePoint], to reference: [VE22ResponsePoint]) -> [VE22ResponsePoint] {
        measured.compactMap { m in
            reference.first { $0.frequency == m.frequency }.map { VE22ResponsePoint(frequency: m.frequency, level: m.level - $0.level) }
        }
    }

    /// Finds low-cut and high-cut filters in a response: where it falls 3 dB
    /// below the passband, and how steeply it falls beyond that.
    static func filters(in response: [VE22ResponsePoint]) -> [VE22FilterEstimate] {
        guard response.count >= 4, let peak = response.map({ $0.level }).max() else { return [] }
        let points = response.map { VE22ResponsePoint(frequency: $0.frequency, level: $0.level - peak) }
        var result: [VE22FilterEstimate] = []
        // Low cut: rising response at the bottom.
        if let first = points.first, first.level < -6, let i = points.firstIndex(where: { $0.level >= -3 }), i > 0 {
            let cutoff = interpolate(points[i - 1], points[i], at: -3)
            let below = points[..<i].filter { $0.level < -3 && $0.level > -40 && $0.frequency <= cutoff / 1.2 }
            result.append(VE22FilterEstimate(kind: .lowCut, cutoff: cutoff, slope: abs(slope(Array(below)) ?? 0)))
        }
        // High cut: falling response at the top.
        if let last = points.last, last.level < -6, let i = points.lastIndex(where: { $0.level >= -3 }), i < points.count - 1 {
            let cutoff = interpolate(points[i], points[i + 1], at: -3)
            let above = points[(i + 1)...].filter { $0.level < -3 && $0.level > -40 && $0.frequency >= cutoff * 1.2 }
            result.append(VE22FilterEstimate(kind: .highCut, cutoff: cutoff, slope: abs(slope(Array(above)) ?? 0)))
        }
        return result
    }

    private static func interpolate(_ a: VE22ResponsePoint, _ b: VE22ResponsePoint, at level: Double) -> Double {
        guard b.level != a.level else { return a.frequency }
        let t = (level - a.level) / (b.level - a.level)
        return exp2(log2(a.frequency) + t * (log2(b.frequency) - log2(a.frequency)))
    }

    /// Least-squares slope in dB per octave.
    private static func slope(_ points: [VE22ResponsePoint]) -> Double? {
        guard points.count >= 2 else { return nil }
        let xs = points.map { log2($0.frequency) }, ys = points.map { $0.level }
        let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
        let num = zip(xs, ys).map { ($0 - mx) * ($1 - my) }.reduce(0, +)
        let den = xs.map { ($0 - mx) * ($0 - mx) }.reduce(0, +)
        return den > 0 ? num / den : nil
    }
}

/// One measurement of the pedal through USB audio.
struct VE22Measurement: Codable, Identifiable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case reference = "Reference (effects off)"
        case response = "Frequency response"
        case delay = "Delay and echo"
        case reverb = "Reverb decay"

        var instructions: String {
            switch self {
            case .reference: return "Turn HARMONY, EFFECT, ECHO and DYNAMICS off. This becomes the baseline for frequency responses."
            case .response: return "Set the block you want to test. For an effect's LOW CUT or HIGH CUT, set its D.LEVEL to 0 so only the effect is heard."
            case .delay: return "Turn ECHO on with a DELAY type. Set DLY FDBK low for a clear measurement of the first repeat."
            case .reverb: return "Turn ECHO on with a reverb type and DELAY off."
            }
        }
    }

    var id = UUID()
    var date = Date()
    var kind: Kind
    var parameter: String?
    var setting: String
    var latency: Double?
    var response: [VE22ResponsePoint] = []
    var filters: [VE22FilterEstimate] = []
    var echoes: [VE22Echo] = []
    var decay: Double?

    static func signal(_ kind: Kind, sampleRate: Double) -> [Float] {
        switch kind {
        case .reference, .response: return VE22Analysis.steppedTones(sampleRate: sampleRate)
        case .delay: return VE22Analysis.clickSignal(sampleRate: sampleRate, length: 4.5)
        case .reverb: return VE22Analysis.clickSignal(sampleRate: sampleRate, length: 8)
        }
    }

    static func analyze(_ kind: Kind, recording: [Float], sampleRate: Double, reference: [VE22ResponsePoint]?,
                        parameter: String?, setting: String) -> VE22Measurement {
        var m = VE22Measurement(kind: kind, parameter: parameter, setting: setting)
        m.latency = VE22Analysis.latency(recording: recording, sampleRate: sampleRate)
        switch kind {
        case .reference:
            m.response = VE22Analysis.toneResponse(recording: recording, sampleRate: sampleRate) ?? []
        case .response:
            let raw = VE22Analysis.toneResponse(recording: recording, sampleRate: sampleRate) ?? []
            m.response = reference.map { VE22Analysis.relative(raw, to: $0) } ?? raw
            m.filters = VE22Analysis.filters(in: m.response)
        case .delay:
            m.echoes = Array(VE22Analysis.echoes(recording: recording, sampleRate: sampleRate).prefix(8))
            m.response = VE22Analysis.echoResponse(recording: recording, sampleRate: sampleRate) ?? []
            m.filters = VE22Analysis.filters(in: m.response)
        case .reverb:
            m.decay = VE22Analysis.decayTime(recording: recording, sampleRate: sampleRate)
        }
        return m
    }

    var failed: Bool { latency == nil }

    var summary: String {
        guard !failed else { return "No signal came back from the VE-22. Check USB MODE = VENDOR and USB INPUT above 0." }
        var parts: [String] = []
        for f in filters {
            parts.append("\(f.kind == .lowCut ? "Low cut" : "High cut"): −3 dB at \(Self.hertz(f.cutoff)), \(String(format: "%.1f", f.slope)) dB/oct")
        }
        if let first = echoes.first {
            parts.append("Delay \(String(format: "%.1f", first.time * 1000)) ms at \(String(format: "%.1f", first.level)) dB")
            if echoes.count > 1 {
                let step = echoes[1].level - first.level
                parts.append("\(echoes.count) repeats, \(String(format: "%.1f", step)) dB each")
            }
        }
        if let decay = decay { parts.append("RT60 \(String(format: "%.2f", decay)) s") }
        if kind == .response && filters.isEmpty { parts.append("No low or high cut found") }
        if kind == .delay && echoes.isEmpty { parts.append("No repeats found") }
        if let latency = latency { parts.append("Round trip ≈ \(String(format: "%.1f", latency * 1000)) ms") }
        return parts.joined(separator: " • ")
    }

    static func hertz(_ f: Double) -> String { f >= 1000 ? String(format: "%.2f kHz", f / 1000) : String(format: "%.0f Hz", f) }
}
