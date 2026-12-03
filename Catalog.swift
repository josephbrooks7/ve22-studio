import Foundation

// VE-22 parameter catalog.
//
// Sources:
//   PG = BOSS VE-22 Parameter Guide (VE-22_parameter_eng01_W.pdf)
//   RM = BOSS VE-22 Reference Manual, English revision 02 (VE-22_eng02_W.pdf)
//
// Every value is stored as an integer, the way a hardware parameter would be.
// Ranges, choices and scopes come from the documents. Nothing here is a
// hardware-verified address: see docs/HARDWARE-DISCOVERY.md.

enum VE22Scope: String, Codable {
    /// Saved in each memory (U01–U99, P01–P50).
    case memory
    /// Global for the whole pedal.
    case system
    /// Saved in each memory, but the memory's PREF parameter can say
    /// to use the global (system) copy instead.
    case preference
}

enum VE22Format: Hashable {
    case plain
    case pan            // -100…100 → L100 … C … R100
    case signed         // shows +n for positive values
    case tenths         // 1 → 0.1
    case sampleRate     // n → 1/n
    case bits           // n → n bit
}

enum VE22Kind: Hashable {
    case number(min: Int, max: Int, unit: String, zero: String?, format: VE22Format)
    case choice([String])
    /// The choices of ASSIGN TARGET depend on CATEGORY and TYPE.
    case assignTarget(Int)
    /// ASSIGN MIN/MAX take the range of the selected target.
    case assignValue(Int)
}

struct VE22Condition: Hashable {
    let parameter: String
    let values: [String]
}

struct VE22Parameter: Identifiable, Hashable {
    let id: String
    let block: String
    let label: String
    let kind: VE22Kind
    let initial: Int
    let scope: VE22Scope
    let source: String
    /// Shown and used only when another parameter has one of these values.
    let conditions: [VE22Condition]
    /// Documented range, but the exact steps are not listed in the manuals.
    let unverifiedSteps: Bool

    var choices: [String]? {
        if case .choice(let values) = kind { return values }
        return nil
    }

    func display(_ value: Int) -> String {
        switch kind {
        case .choice(let values):
            return values.indices.contains(value) ? values[value] : "?"
        case .number(_, _, let unit, let zero, let format):
            if let zero = zero, value == 0 { return zero }
            let text: String
            switch format {
            case .plain: text = String(value)
            case .pan: text = value == 0 ? "C" : (value < 0 ? "L\(-value)" : "R\(value)")
            case .signed: text = value > 0 ? "+\(value)" : String(value)
            case .tenths: text = String(format: "%.1f", Double(value) / 10)
            case .sampleRate: text = "1/\(value)"
            case .bits: text = "\(value)"
            }
            return unit.isEmpty ? text : "\(text) \(unit)"
        case .assignTarget, .assignValue:
            return String(value)
        }
    }
}

enum VE22Catalog {
    // MARK: Shared value lists

    static let offOn = ["OFF", "ON"]
    static let keys = ["C/Am", "D♭/B♭m", "D/Bm", "E♭/Cm", "E/C♯m", "F/Dm", "F♯/D♯m", "G/Em", "A♭/Fm", "A/F♯m", "B♭/Gm", "B/G♯m"]
    static let notes = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
    static let depth = ["OFF", "LIGHT", "NORMAL", "DEEP"]
    static let momentaryToggle = ["MOMENTARY", "TOGGLE"]
    static let preference = ["MEMORY", "SYSTEM"]
    static let midFrequencies = ["160 Hz", "200 Hz", "250 Hz", "315 Hz", "400 Hz", "500 Hz", "630 Hz", "800 Hz", "1.00 kHz", "1.25 kHz", "1.60 kHz", "2.00 kHz", "2.50 kHz", "3.15 kHz", "4.00 kHz", "5.00 kHz", "6.30 kHz", "8.00 kHz"]
    // The guides give only the end points of the cut filters. These steps
    // follow the standard BOSS filter list and must be confirmed on the pedal.
    static let lowCut = ["FLAT", "20 Hz", "25 Hz", "31.5 Hz", "40 Hz", "50 Hz", "63 Hz", "80 Hz", "100 Hz", "125 Hz", "160 Hz", "200 Hz", "250 Hz", "315 Hz", "400 Hz", "500 Hz", "630 Hz", "800 Hz"]
    static let flangerLowCut = ["FLAT", "55 Hz", "110 Hz", "165 Hz", "200 Hz", "280 Hz", "340 Hz", "400 Hz", "500 Hz", "630 Hz", "800 Hz"]
    static let highCut = ["630 Hz", "800 Hz", "1.00 kHz", "1.25 kHz", "1.60 kHz", "2.00 kHz", "2.50 kHz", "3.15 kHz", "4.00 kHz", "5.00 kHz", "6.30 kHz", "8.00 kHz", "10.0 kHz", "12.5 kHz", "FLAT"]

    static let harmonyTypes = ["DOUBLE", "TRIPLE", "↓4", "↑3", "↓4+DBL", "↑3+DBL", "↓6 ↓4", "↑3 ↓4", "↑3 ↑5", "MANUAL"]
    static let manualVoices = ["↓OCT", "↓6", "↓5", "↓4", "↓3", "UNISON", "↑3", "↑4", "↑5", "↑6", "↑OCT"]
    static let effectTypes = ["PTC CRCT", "SHORT DL", "CHORUS", "FLANGER", "PHASER", "VIBRATO", "DIST", "DIST+CHO", "DIST+FL", "DIST+PH", "RING MOD", "SLICER", "RADIO", "LO-FI"]
    static let echoTypes = ["AMBIENCE", "ROOM", "HALL", "PLATE", "DELAY", "DL+AMB", "DL+ROOM", "DL+HALL", "DL+PLATE"]

    static let slots: [String] = (1...99).map { String(format: "U%02d", $0) } + (1...50).map { String(format: "P%02d", $0) }

    // MARK: Menu

    /// Items on the pedal's MENU screen, in order (RM pp. 5–28).
    static let menu: [(title: String, block: String?)] = [
        ("MIC", "MIC"), ("DYNAMICS", "DYNAMICS"), ("HARMONY", "HARMONY"), ("EFFECT", "EFFECT"), ("ECHO", "ECHO"),
        ("MEMORY SETTING", "MEMORY SETTING"), ("MEMORY WRITE", nil), ("MEMORY ORDER", nil), ("MEMORY INITIALIZE", nil),
        ("MEMORY PEDAL", "MEMORY PEDAL"), ("MANUAL PEDAL", "MANUAL PEDAL"), ("CTL 1,2/EXP", "CTL 1,2/EXP"),
        ("ASSIGN", "ASSIGN"), ("EXP HOLD", "EXP HOLD"), ("OUTPUT", "OUTPUT"), ("LOOP", "LOOP"),
        ("MEMORY EXTENT", "MEMORY EXTENT"), ("DISPLAY", "DISPLAY"), ("USB", "USB"), ("INFO", nil), ("FACTORY RESET", nil)
    ]

    static var blocks: [String] { menu.compactMap { $0.block } }

    // MARK: Builders

    private static func num(_ block: String, _ label: String, _ min: Int = 0, _ max: Int = 100, initial: Int? = nil,
                            unit: String = "", zero: String? = nil, format: VE22Format = .plain,
                            scope: VE22Scope = .memory, source: String, when: [VE22Condition] = [],
                            id: String? = nil, unverified: Bool = false) -> VE22Parameter {
        VE22Parameter(id: id ?? "\(block)/\(label)", block: block, label: label,
                      kind: .number(min: min, max: max, unit: unit, zero: zero, format: format),
                      initial: initial ?? Swift.max(min, Swift.min(0, max)), scope: scope, source: source,
                      conditions: when, unverifiedSteps: unverified)
    }

    private static func pick(_ block: String, _ label: String, _ values: [String], initial: Int = 0,
                             scope: VE22Scope = .memory, source: String, when: [VE22Condition] = [],
                             id: String? = nil, unverified: Bool = false) -> VE22Parameter {
        VE22Parameter(id: id ?? "\(block)/\(label)", block: block, label: label, kind: .choice(values),
                      initial: initial, scope: scope, source: source, conditions: when, unverifiedSteps: unverified)
    }

    private static func type(_ block: String, _ values: [String]) -> [VE22Condition] {
        [VE22Condition(parameter: "\(block)/TYPE", values: values)]
    }

    // MARK: Blocks

    static let mic: [VE22Parameter] = [
        pick("MIC", "GAIN", ["LOW", "HIGH"], scope: .system, source: "RM p. 5"),
        pick("MIC", "LOW CUT", offOn, scope: .system, source: "RM p. 5"),
        pick("MIC", "NOTE SENS", ["LOW", "MID", "HIGH"], initial: 1, scope: .system, source: "RM p. 5")
    ]

    static let dynamics: [VE22Parameter] = {
        let s = "PG Dynamics"
        var r: [VE22Parameter] = [pick("DYNAMICS", "SW", offOn, source: s)]
        r += ["ENHANCE", "COMP", "DE-ESSER", "NS"].map { num("DYNAMICS", $0, 0, 100, zero: "OFF", source: s) }
        r += [num("DYNAMICS", "EQ LEVEL", -15, 15, unit: "dB", format: .signed, source: s),
               num("DYNAMICS", "LOW GAIN", -15, 15, unit: "dB", format: .signed, source: s),
               num("DYNAMICS", "MID GAIN", -15, 15, unit: "dB", format: .signed, source: s),
               pick("DYNAMICS", "MID FREQ", midFrequencies, initial: 8, source: s),
               num("DYNAMICS", "HIGH GAIN", -15, 15, unit: "dB", format: .signed, source: s)]
        return r
    }()

    private static func voice(_ prefix: String, types: [String], manual: Bool = false) -> [VE22Parameter] {
        let s = "PG Harmony"
        let when = type("HARMONY", types)
        var result: [VE22Parameter] = []
        if manual { result.append(pick("HARMONY", "\(prefix) VOICE", manualVoices, initial: prefix == "V1" ? 6 : 3, source: s, when: when)) }
        result += [num("HARMONY", "\(prefix) PAN", -100, 100, format: .pan, source: s, when: when),
                   num("HARMONY", "\(prefix) LEVEL", initial: 100, source: s, when: when)]
        if manual {
            result += [num("HARMONY", "\(prefix) DELAY", 0, 10, source: s, when: when),
                       num("HARMONY", "\(prefix) ACRCY", 0, 10, initial: 5, source: s, when: when),
                       num("HARMONY", "\(prefix) VIB", -10, 10, format: .signed, source: s, when: when),
                       num("HARMONY", "\(prefix) FRMNT", -50, 50, format: .signed, source: s, when: when),
                       num("HARMONY", "\(prefix) TONE", -50, 50, format: .signed, source: s, when: when)]
        }
        result.append(pick("HARMONY", "\(prefix) DEPTH", depth, initial: 2, source: s, when: when))
        return result
    }

    static let harmony: [VE22Parameter] = {
        let s = "PG Harmony"
        var r: [VE22Parameter] = [pick("HARMONY", "SW", offOn, source: s),
                pick("HARMONY", "TYPE", harmonyTypes, source: s),
                pick("HARMONY", "KEY", keys, source: s),
                num("HARMONY", "E.LEVEL", initial: 100, source: s),
                num("HARMONY", "D.LEVEL", initial: 100, source: s)]
            // Each voice has its own settings per type, so the ids carry the voice name.
        r += voice("V1", types: ["DOUBLE", "TRIPLE"]) + voice("V2", types: ["TRIPLE"])
        r += voice("↓4", types: ["↓4", "↓4+DBL", "↓6 ↓4", "↑3 ↓4"])
        r += voice("↑3", types: ["↑3", "↑3+DBL", "↑3 ↓4", "↑3 ↑5"])
        r += voice("↓6", types: ["↓6 ↓4"]) + voice("↑5", types: ["↑3 ↑5"])
        r += voice("DBL", types: ["↓4+DBL", "↑3+DBL"])
        r += voice("VOICE 1", types: ["MANUAL"], manual: true) + voice("VOICE 2", types: ["MANUAL"], manual: true)
        return r
    }()

    static let effect: [VE22Parameter] = {
        let s = "PG Effect"
        let b = "EFFECT"
        let chorus = ["CHORUS", "DIST+CHO"], flanger = ["FLANGER", "DIST+FL"], phaser = ["PHASER", "DIST+PH"]
        let dist = ["DIST", "DIST+CHO", "DIST+FL", "DIST+PH"]
        var r: [VE22Parameter] = [pick(b, "SW", offOn, source: s), pick(b, "TYPE", effectTypes, initial: 2, source: s)]
        r += [pick(b, "PTC MODE", ["SOFT", "HARD", "ELECTRIC", "ROBOT", "FLAT"], source: s, when: type(b, ["PTC CRCT"])),
               pick(b, "PTC SCALE", ["CHROM", "KEY"], source: s, when: type(b, ["PTC CRCT"])),
               pick(b, "PTC KEY", keys, source: s, when: type(b, ["PTC CRCT"])),
               pick(b, "PTC NOTE", notes, source: s, when: type(b, ["PTC CRCT"])),
               num(b, "PTC SPEED", 0, 10, initial: 5, source: s, when: type(b, ["PTC CRCT"])),
               num(b, "PTC FORMANT", -50, 50, format: .signed, source: s, when: type(b, ["PTC CRCT"])),
               num(b, "PTC SHIFT", -12, 12, format: .signed, source: s, when: type(b, ["PTC CRCT"])),
               num(b, "PTC TONE", -50, 50, format: .signed, source: s, when: type(b, ["PTC CRCT"])),
               num(b, "PTC STABILITY", -10, 10, format: .signed, source: s, when: type(b, ["PTC CRCT"]))]
        r += [num(b, "SDL TIME", 1, 100, initial: 30, unit: "ms", source: s, when: type(b, ["SHORT DL"])),
               num(b, "SDL FEEDBACK", source: s, when: type(b, ["SHORT DL"])),
               num(b, "SDL E.LEVEL", 0, 120, initial: 50, source: s, when: type(b, ["SHORT DL"]))]
        r += [num(b, "D:GAIN", initial: 50, source: s, when: type(b, dist)),
               num(b, "D:TONE", -50, 50, format: .signed, source: s, when: type(b, dist)),
               num(b, "D:E.LEVEL", initial: 50, source: s, when: type(b, dist)),
               num(b, "D:D.LEVEL", source: s, when: type(b, dist))]
        r += [pick(b, "C:MODE", ["MONO", "STEREO"], initial: 1, source: s, when: type(b, chorus)),
               num(b, "C:RATE", initial: 30, source: s, when: type(b, chorus)),
               num(b, "C:DEPTH", initial: 25, source: s, when: type(b, chorus)),
               num(b, "C:E.LEVEL", initial: 50, source: s, when: type(b, chorus)),
               num(b, "C:PRE-DLY", 0, 400, initial: 20, unit: "ms", format: .tenths, source: s, when: type(b, chorus)),
               pick(b, "C:LO CUT", lowCut, source: s, when: type(b, chorus), unverified: true),
               pick(b, "C:HI CUT", highCut, initial: 14, source: s, when: type(b, chorus), unverified: true),
               num(b, "C:D.LEVEL", initial: 100, source: s, when: type(b, chorus))]
        r += [num(b, "F:RATE", initial: 30, source: s, when: type(b, flanger)),
               num(b, "F:DEPTH", initial: 50, source: s, when: type(b, flanger)),
               num(b, "F:RESO", initial: 30, source: s, when: type(b, flanger)),
               num(b, "F:MANUAL", initial: 50, source: s, when: type(b, flanger)),
               pick(b, "F:LO CUT", flangerLowCut, source: s, when: type(b, flanger), unverified: true),
               num(b, "F:E.LEVEL", initial: 50, source: s, when: type(b, flanger)),
               num(b, "F:D.LEVEL", initial: 100, source: s, when: type(b, flanger))]
        r += [num(b, "P:RATE", initial: 30, source: s, when: type(b, phaser)),
               num(b, "P:DEPTH", initial: 50, source: s, when: type(b, phaser)),
               num(b, "P:RESO", initial: 30, source: s, when: type(b, phaser)),
               num(b, "P:MANUAL", initial: 50, source: s, when: type(b, phaser)),
               num(b, "P:E.LEVEL", initial: 50, source: s, when: type(b, phaser)),
               num(b, "P:D.LEVEL", initial: 100, source: s, when: type(b, phaser))]
        r += [num(b, "VIB RATE", initial: 50, source: s, when: type(b, ["VIBRATO"])),
               num(b, "VIB DEPTH", initial: 50, source: s, when: type(b, ["VIBRATO"])),
               pick(b, "VIB TRIGGER", offOn, source: s, when: type(b, ["VIBRATO"])),
               num(b, "VIB RISE TIME", source: s, when: type(b, ["VIBRATO"])),
               num(b, "VIB LEVEL", initial: 100, source: s, when: type(b, ["VIBRATO"]))]
        r += [pick(b, "RING MODE", ["NORMAL", "INTELGENT"], source: s, when: type(b, ["RING MOD"])),
               num(b, "RING FREQ", initial: 50, source: s, when: type(b, ["RING MOD"])),
               num(b, "RING E.LEVEL", initial: 50, source: s, when: type(b, ["RING MOD"])),
               num(b, "RING D.LEVEL", initial: 50, source: s, when: type(b, ["RING MOD"]))]
        r += [num(b, "SLC PATTERN", 1, 20, initial: 1, source: s, when: type(b, ["SLICER"])),
               num(b, "SLC RATE", initial: 50, source: s, when: type(b, ["SLICER"])),
               num(b, "SLC DUTY", 1, 99, initial: 50, source: s, when: type(b, ["SLICER"])),
               num(b, "SLC DEPTH", initial: 100, source: s, when: type(b, ["SLICER"])),
               num(b, "SLC ATTACK", initial: 50, source: s, when: type(b, ["SLICER"])),
               pick(b, "SLC TRIGGER", offOn, source: s, when: type(b, ["SLICER"]))]
        r += [num(b, "RADIO LO-FI", 1, 10, initial: 5, source: s, when: type(b, ["RADIO"])),
               num(b, "RADIO LEVEL", initial: 100, source: s, when: type(b, ["RADIO"]))]
        r += [num(b, "LOFI BIT", 1, 32, initial: 32, unit: "bit", format: .bits, source: s, when: type(b, ["LO-FI"])),
               num(b, "LOFI SAMPLE", 1, 32, initial: 1, format: .sampleRate, source: s, when: type(b, ["LO-FI"])),
               num(b, "LOFI BALANCE", initial: 50, source: s, when: type(b, ["LO-FI"]))]
        return r
    }()

    static let echo: [VE22Parameter] = {
        let s = "PG Echo / Reverb / Delay"
        let b = "ECHO"
        let delay = ["DELAY", "DL+AMB", "DL+ROOM", "DL+HALL", "DL+PLATE"]
        let reverb = ["AMBIENCE", "ROOM", "HALL", "PLATE", "DL+AMB", "DL+ROOM", "DL+HALL", "DL+PLATE"]
        var r: [VE22Parameter] = [pick(b, "SW", offOn, source: s),
                pick(b, "TYPE", echoTypes, initial: 2, source: s),
                num(b, "LEVEL", initial: 50, source: s),
                num(b, "MST LEVEL", initial: 50, scope: .system, source: "PG Echo; RM p. 9 (50 recommended)"),
                pick(b, "DLY TYPE", ["SINGLE", "PAN"], source: s, when: type(b, delay)),
                num(b, "DLY TIME", 1, 2000, initial: 400, unit: "ms", source: s, when: type(b, delay)),
                num(b, "DLY FDBK", initial: 30, source: s, when: type(b, delay)),
                pick(b, "DLY LOW CUT", lowCut, source: s, when: type(b, delay), unverified: true),
                pick(b, "DLY HIGH CUT", highCut, initial: 14, source: s, when: type(b, delay), unverified: true),
                num(b, "DLY LEVEL", 0, 120, initial: 50, source: s, when: type(b, delay)),
                num(b, "REV TIME", 1, 100, initial: 20, unit: "s", format: .tenths, source: s, when: type(b, reverb)),
                num(b, "REV PRE D", 0, 500, initial: 10, unit: "ms", source: s, when: type(b, reverb)),
                pick(b, "REV LOW CUT", lowCut, source: s, when: type(b, reverb), unverified: true),
                pick(b, "REV HIGH CUT", highCut, initial: 14, source: s, when: type(b, reverb), unverified: true),
                num(b, "DENSITY", 0, 10, initial: 5, source: s, when: type(b, reverb)),
                num(b, "REV LEVEL", initial: 50, source: s, when: type(b, reverb))]
        return r
    }()

    static let memorySetting: [VE22Parameter] = [
        num("MEMORY SETTING", "VOLUME", initial: 100, source: "PG Memory Setting; RM p. 10"),
        num("MEMORY SETTING", "OUT LEVEL", 0, 200, initial: 100, source: "PG Memory Setting; RM p. 10"),
        num("MEMORY SETTING", "BPM", 40, 250, initial: 120, source: "PG Memory Setting; RM p. 10"),
        pick("MEMORY SETTING", "BPM HOLD", offOn, source: "PG Memory Setting; RM p. 10")
    ]

    static let pedalFunctions = ["HARMONY", "EFFECT", "ECHO", "BPM TAP", "OFF"]
    static let ctlFunctions = ["MEMORY ↓", "MEMORY ↑", "HARMONY", "EFFECT", "ECHO", "BPM TAP", "LOOP", "LOOP CTL", "OFF"]

    private static func pedal(_ block: String, _ prefix: String, functions: [String], initial: Int, source: String) -> [VE22Parameter] {
        let p = prefix.isEmpty ? "" : "\(prefix) "
        let pref = "\(block)/\(p)PREF"
        return [pick(block, "\(p)FUNCTION", functions, initial: initial, scope: .preference, source: source),
                pick(block, "\(p)MODE", momentaryToggle, initial: 1, scope: .preference, source: source,
                     when: [VE22Condition(parameter: "\(block)/\(p)FUNCTION", values: ["HARMONY", "EFFECT", "ECHO"])]),
                pick(block, "\(p)PREF", preference, scope: .memory, source: source, id: pref)]
    }

    static let memoryPedal = pedal("MEMORY PEDAL", "", functions: pedalFunctions, initial: 0, source: "RM p. 13")
    static let manualPedal: [VE22Parameter] = ["HARMONY", "EFFECT", "ECHO"].enumerated().flatMap { index, name in
        pedal("MANUAL PEDAL", name, functions: pedalFunctions, initial: index, source: "RM pp. 14–15")
    }

    static let control: [VE22Parameter] = {
        let b = "CTL 1,2/EXP"
        let s = "RM pp. 15–16"
        let expOn = [VE22Condition(parameter: "\(b)/EXP FUNCTION", values: ["VOLUME"])]
        var r = pedal(b, "CTL 1", functions: ctlFunctions, initial: 0, source: s)
        r += pedal(b, "CTL 2", functions: ctlFunctions, initial: 1, source: s)
        r += [pick(b, "EXP FUNCTION", ["VOLUME", "OFF"], scope: .preference, source: s),
               num(b, "EXP MIN", initial: 0, scope: .preference, source: s, when: expOn),
               num(b, "EXP MAX", initial: 100, scope: .preference, source: s, when: expOn),
               pick(b, "EXP PREF", preference, source: s)]
        return r
    }()

    static let assignSources = ["MEM.HRM", "MAN.HRM", "MAN.EFX", "MAN.ECHO", "CTL 1", "CTL 2", "EXP"]
    static let assignCategories = ["HARMONY", "EFFECT", "ECHO", "M.SETTING"]

    static func assignId(_ number: Int, _ label: String) -> String { "ASSIGN/\(number) \(label)" }

    static let assign: [VE22Parameter] = (1...8).flatMap { n -> [VE22Parameter] in
        let s = "RM pp. 18–22"
        let category = assignId(n, "CATEGORY")
        return [pick("ASSIGN", "\(n) SW", offOn, source: s),
                pick("ASSIGN", "\(n) SOURCE", assignSources, source: s),
                pick("ASSIGN", "\(n) CATEGORY", assignCategories, source: s),
                pick("ASSIGN", "\(n) HRM TYPE", harmonyTypes, source: s,
                     when: [VE22Condition(parameter: category, values: ["HARMONY"])]),
                pick("ASSIGN", "\(n) EFX TYPE", effectTypes, source: s,
                     when: [VE22Condition(parameter: category, values: ["EFFECT"])]),
                VE22Parameter(id: assignId(n, "TARGET"), block: "ASSIGN", label: "\(n) TARGET", kind: .assignTarget(n),
                              initial: 0, scope: .memory, source: s, conditions: [], unverifiedSteps: false),
                pick("ASSIGN", "\(n) MODE", momentaryToggle, source: s),
                VE22Parameter(id: assignId(n, "MIN"), block: "ASSIGN", label: "\(n) MIN", kind: .assignValue(n),
                              initial: 0, scope: .memory, source: s, conditions: [], unverifiedSteps: true),
                VE22Parameter(id: assignId(n, "MAX"), block: "ASSIGN", label: "\(n) MAX", kind: .assignValue(n),
                              initial: 100, scope: .memory, source: s, conditions: [], unverifiedSteps: true)]
    }

    static let system: [VE22Parameter] = [
        pick("EXP HOLD", "HOLD", offOn, scope: .system, source: "RM p. 23"),
        num("OUTPUT", "MST LEVEL", 0, 200, initial: 100, scope: .system, source: "RM p. 23 (100 recommended)"),
        pick("OUTPUT", "MODE", ["MONO", "STEREO", "FX/DRY"], initial: 1, scope: .system, source: "RM p. 23"),
        pick("LOOP", "TYPE", ["PERFORM", "CHECK"], scope: .system, source: "RM pp. 24–25"),
        num("LOOP", "LEVEL", initial: 100, scope: .system, source: "RM pp. 24–25"),
        pick("MEMORY EXTENT", "MIN", slots, initial: 0, scope: .system, source: "RM p. 26"),
        pick("MEMORY EXTENT", "MAX", slots, initial: slots.count - 1, scope: .system, source: "RM p. 26"),
        pick("DISPLAY", "COLOR", ["TYPE 1", "TYPE 2"], scope: .system, source: "RM p. 26"),
        pick("USB", "MODE", ["VENDOR", "GENERIC"], scope: .system, source: "RM p. 27"),
        num("USB", "OUTPUT", 0, 200, initial: 100, scope: .system, source: "RM p. 27"),
        num("USB", "MIX IN", 0, 200, initial: 100, scope: .system, source: "RM p. 27"),
        pick("USB", "LPBCK SW", offOn, scope: .system, source: "RM p. 27"),
        num("USB", "LPBCK", 0, 200, initial: 100, scope: .system, source: "RM p. 27"),
        num("USB", "DRY OUT", 0, 200, initial: 100, scope: .system, source: "RM p. 27 (VENDOR only)",
            when: [VE22Condition(parameter: "USB/MODE", values: ["VENDOR"])]),
        num("USB", "INPUT", 0, 200, initial: 100, scope: .system, source: "RM p. 27 (VENDOR only)",
            when: [VE22Condition(parameter: "USB/MODE", values: ["VENDOR"])])
    ]

    static let all: [VE22Parameter] = {
        var r: [VE22Parameter] = []
        for part in [mic, dynamics, harmony, effect, echo, memorySetting, memoryPedal, manualPedal, control, assign, system] { r += part }
        return r
    }()

    static let byId: [String: VE22Parameter] = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

    static func parameters(in block: String) -> [VE22Parameter] {
        all.filter { $0.block == block }
    }

    // MARK: Play screen knobs

    /// The parameter the HARMONY, EFFECT and ECHO knobs adjust on the play
    /// screen. Inferred from the play-screen photos of P01–P04.
    static func playParameter(block: String, type: String) -> String {
        switch block {
        case "HARMONY": return type == "DOUBLE" || type == "TRIPLE" ? "HARMONY/V1 DEPTH" : "HARMONY/KEY"
        case "EFFECT":
            switch type {
            case "PTC CRCT": return "EFFECT/PTC MODE"  // seen on the pedal screen: PTC CRCT MODE
            case "SHORT DL": return "EFFECT/SDL E.LEVEL"
            case "CHORUS": return "EFFECT/C:DEPTH"
            case "FLANGER": return "EFFECT/F:DEPTH"
            case "PHASER": return "EFFECT/P:DEPTH"
            case "VIBRATO": return "EFFECT/VIB DEPTH"
            case "RING MOD": return "EFFECT/RING FREQ"
            case "SLICER": return "EFFECT/SLC RATE"  // seen on the pedal screen: SLICER RATE
            case "RADIO": return "EFFECT/RADIO LO-FI"
            case "LO-FI": return "EFFECT/LOFI BALANCE"
            default: return "EFFECT/D:GAIN"
            }
        default: return "ECHO/LEVEL"
        }
    }

    // MARK: ASSIGN targets (RM pp. 18–22)

    static func assignTargets(category: String, type: String) -> [String] {
        switch category {
        case "HARMONY":
            var levels: [String]
            switch type {
            case "DOUBLE": levels = ["V1 LEVEL"]
            case "TRIPLE": levels = ["V1 LEVEL", "V2 LEVEL"]
            case "↓4": levels = ["↓4 LEVEL"]
            case "↑3": levels = ["↑3 LEVEL"]
            case "↓4+DBL": levels = ["↓4 LEVEL", "DBL LEVEL"]
            case "↑3+DBL": levels = ["↑3 LEVEL", "DBL LEVEL"]
            case "↓6 ↓4": levels = ["↓6 LEVEL", "↓4 LEVEL"]
            case "↑3 ↓4": levels = ["↑3 LEVEL", "↓4 LEVEL"]
            case "↑3 ↑5": levels = ["↑3 LEVEL", "↑5 LEVEL"]
            default: levels = ["VOICE 1 LEVEL", "VOICE 2 LEVEL"]
            }
            return (["SW", "KEY", "E.LEVEL", "D.LEVEL"] + levels).map { "HARMONY/\($0)" }
        case "EFFECT":
            let t: [String]
            switch type {
            case "PTC CRCT": t = ["PTC KEY", "PTC NOTE", "PTC SHIFT"]
            case "SHORT DL": t = ["SDL TIME", "SDL FEEDBACK", "SDL E.LEVEL"]
            case "CHORUS": t = ["C:RATE", "C:DEPTH", "C:E.LEVEL", "C:D.LEVEL"]
            case "FLANGER": t = ["F:RATE", "F:DEPTH", "F:RESO", "F:E.LEVEL", "F:D.LEVEL"]
            case "PHASER": t = ["P:RATE", "P:DEPTH", "P:RESO", "P:E.LEVEL", "P:D.LEVEL"]
            case "VIBRATO": t = ["VIB RATE", "VIB DEPTH", "VIB LEVEL", "VIB TRIGGER"]
            case "DIST": t = ["D:GAIN", "D:TONE", "D:E.LEVEL", "D:D.LEVEL"]
            case "DIST+CHO": t = ["D:GAIN", "D:TONE", "D:E.LEVEL", "D:D.LEVEL", "C:RATE", "C:DEPTH", "C:E.LEVEL", "C:D.LEVEL"]
            case "DIST+FL": t = ["D:GAIN", "D:TONE", "D:E.LEVEL", "D:D.LEVEL", "F:RATE", "F:DEPTH", "F:RESO", "F:E.LEVEL", "F:D.LEVEL"]
            case "DIST+PH": t = ["D:GAIN", "D:TONE", "D:E.LEVEL", "D:D.LEVEL", "P:RATE", "P:DEPTH", "P:RESO", "P:E.LEVEL", "P:D.LEVEL"]
            case "RING MOD": t = ["RING FREQ", "RING E.LEVEL", "RING D.LEVEL"]
            case "SLICER": t = ["SLC PATTERN", "SLC RATE", "SLC DUTY", "SLC DEPTH", "SLC ATTACK", "SLC TRIGGER"]
            case "RADIO": t = ["RADIO LO-FI", "RADIO LEVEL"]
            default: t = ["LOFI BIT", "LOFI SAMPLE", "LOFI BALANCE"]
            }
            return (["SW"] + t).map { "EFFECT/\($0)" }
        case "ECHO":
            return ["SW", "LEVEL", "DLY TIME", "DLY FDBK", "DLY LEVEL", "REV TIME", "REV PRE D", "REV LEVEL"].map { "ECHO/\($0)" }
        default:
            return ["MEMORY SETTING/VOLUME", "MEMORY SETTING/OUT LEVEL"]
        }
    }

    /// The PREF parameter that decides whether a .preference parameter uses
    /// the memory's copy or the global copy.
    static func preferenceId(for parameter: VE22Parameter) -> String {
        var words = parameter.label.split(separator: " ")
        words.removeLast()
        let prefix = words.joined(separator: " ")
        return "\(parameter.block)/\(prefix.isEmpty ? "" : prefix + " ")PREF"
    }

    static func range(of id: String) -> ClosedRange<Int> {
        guard let p = byId[id] else { return 0...100 }
        switch p.kind {
        case .number(let min, let max, _, _, _): return min...max
        case .choice(let values): return 0...(values.count - 1)
        default: return 0...100
        }
    }
}
