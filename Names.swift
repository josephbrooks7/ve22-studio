import Foundation

// Friendly names for what the pedal abbreviates, for everything a
// customer sees. The pedal's own screen keeps its short forms.

enum VE22Names {
    /// In Hardware mode the app uses the pedal's own names, so it matches
    /// the VE-22's screen. Software mode uses friendly names.
    static var pedalNames = false

    static let effectTypes: [String: String] = [
        "PTC CRCT": "Pitch Correct", "SHORT DL": "Short Delay", "CHORUS": "Chorus", "FLANGER": "Flanger",
        "PHASER": "Phaser", "VIBRATO": "Vibrato", "DIST": "Distortion", "DIST+CHO": "Distortion + Chorus",
        "DIST+FL": "Distortion + Flanger", "DIST+PH": "Distortion + Phaser", "RING MOD": "Ring Mod",
        "SLICER": "Slicer", "RADIO": "Radio", "LO-FI": "Lo-Fi"
    ]

    static let echoTypes: [String: String] = [
        "AMBIENCE": "Ambience", "ROOM": "Room", "HALL": "Hall", "PLATE": "Plate", "DELAY": "Delay",
        "DL+AMB": "Delay + Ambience", "DL+ROOM": "Delay + Room", "DL+HALL": "Delay + Hall", "DL+PLATE": "Delay + Plate"
    ]

    static let harmonyTypes: [String: String] = [
        "DOUBLE": "Double", "TRIPLE": "Triple", "↓4": "4th below", "↑3": "3rd above",
        "↓4+DBL": "4th below + double", "↑3+DBL": "3rd above + double", "↓6 ↓4": "6th & 4th below",
        "↑3 ↓4": "3rd above & 4th below", "↑3 ↑5": "3rd & 5th above", "MANUAL": "Custom voices"
    ]

    static let voices: [String: String] = [
        "↓OCT": "Octave below", "↓6": "6th below", "↓5": "5th below", "↓4": "4th below", "↓3": "3rd below",
        "UNISON": "Unison", "↑3": "3rd above", "↑4": "4th above", "↑5": "5th above", "↑6": "6th above", "↑OCT": "Octave above"
    ]

    static let blocks: [String: String] = [
        "HARMONY": "Harmony", "EFFECT": "Effect", "ECHO": "Echo", "DYNAMICS": "Dynamics & EQ",
        "MEMORY SETTING": "Level & tempo", "MIC": "Mic input"
    ]

    /// A type or choice value as a customer would say it.
    static func value(_ text: String, block: String) -> String {
        if pedalNames { return text }
        switch block {
        case "EFFECT": if let n = effectTypes[text] { return n }
        case "ECHO": if let n = echoTypes[text] { return n }
        case "HARMONY": if let n = harmonyTypes[text] ?? voices[text] { return n }
        default: break
        }
        return words(text)
    }

    static func type(_ device: VE22Device, _ block: String) -> String {
        value(device.choice("\(block)/TYPE"), block: block)
    }

    /// Words in their usual capitalization, keeping notes, units and
    /// short codes such as EQ, BPM and USB.
    static func words(_ text: String) -> String {
        let keep: Set<String> = ["EQ", "BPM", "USB", "CTL", "EXP", "LFO", "OFF", "ON"]
        if ["OFF", "ON"].contains(text) { return text == "ON" ? "On" : "Off" }
        if text.contains("Hz") || text.contains("/") || text.contains("♭") || text.contains("♯") { return text }
        return text.split(separator: " ").map { word -> String in
            let w = String(word)
            if keep.contains(w) || w.rangeOfCharacter(from: .decimalDigits) != nil || w.count <= 1 { return w }
            return w.prefix(1) + w.dropFirst().lowercased()
        }.joined(separator: " ")
    }

    private static let expansions: [(String, String)] = [
        ("DLY TYPE", "delay type"), ("DLY TIME", "delay time"), ("DLY LEVEL", "delay level"), ("DLY FDBK", "delay feedback"),
        ("DLY LOW CUT", "delay low cut"), ("DLY HIGH CUT", "delay high cut"),
        ("REV TIME", "reverb time"), ("REV LEVEL", "reverb level"), ("REV PRE D", "reverb pre-delay"),
        ("REV LOW CUT", "reverb low cut"), ("REV HIGH CUT", "reverb high cut"),
        ("E.LEVEL", "effect level"), ("D.LEVEL", "dry level"), ("FDBK", "feedback"), ("FEEDBACK", "feedback"),
        ("RESO", "resonance"), ("PRE-DLY", "pre-delay"), ("PRE D", "pre-delay"), ("ACRCY", "accuracy"),
        ("FRMNT", "formant"), ("MST LEVEL", "master level"), ("LPBCK SW", "loopback"), ("LPBCK", "loopback level"),
        ("OUT LEVEL", "output level"), ("LO CUT", "low cut"), ("HI CUT", "high cut"), ("DE-ESSER", "de-esser"),
        ("NS", "noise gate"), ("COMP", "compressor"), ("ENHANCE", "enhancer"), ("NOTE SENS", "note sensitivity"),
        ("VIB", "vibrato"), ("SW", "on"), ("PREF", "use for"), ("MIX IN", "computer mix")
    ]

    /// A parameter's label without the pedal's prefixes and abbreviations.
    static func label(_ p: VE22Parameter) -> String {
        if pedalNames { return p.label }
        var text = p.label
        for prefix in ["C:", "F:", "P:", "D:", "SDL ", "VIB ", "RING ", "SLC ", "LOFI ", "RADIO ", "PTC "] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
            if prefix == "D:" { text = "distortion " + text }
            break
        }
        if p.block == "HARMONY", let space = text.firstIndex(of: " ") {
            let voice = String(text[..<space])
            if let name = voices[voice] { text = name + text[space...] }
            else if voice == "DBL" { text = "double" + text[space...] }
            else if voice == "V1" || voice == "V2" { text = "voice \(voice.dropFirst())" + text[space...] }
        }
        for (short, long) in expansions {
            if text == short { text = long; break }
            if text.hasSuffix(" " + short) { text = String(text.dropLast(short.count)) + long; break }
        }
        let sentence = text.lowercased() == text ? text : words(text).lowercased()
        return sentence.prefix(1).uppercased() + sentence.dropFirst()
    }

    /// A parameter's current value, as shown to a customer.
    static func display(_ device: VE22Device, _ p: VE22Parameter) -> String {
        let raw = device.text(p.id)
        if pedalNames { return raw }
        if p.label.hasSuffix("TYPE") || p.label.hasSuffix("VOICE") { return value(raw, block: p.block) }
        if p.choices != nil { return words(raw) }
        return raw
    }

    static func category(_ text: String) -> String { words(text) }
}
