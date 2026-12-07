import Foundation

// Learning the pedal's controls by listening, the way a game emulator maps
// a controller: the app asks for one control at a time and records what
// the VE-22 sends. Nothing is sent to the pedal.

struct VE22MIDIMessage: Codable, Equatable {
    enum Kind: String, Codable { case noteOff = "Note Off", noteOn = "Note On", pressure = "Poly Pressure",
                                 control = "Control Change", program = "Program Change",
                                 channelPressure = "Channel Pressure", pitch = "Pitch Bend", sysex = "SysEx", other = "Other" }
    var kind: Kind
    var channel: Int?
    var number: Int?
    var value: Int?
    var bytes: [UInt8]

    /// What identifies the control, without the value it carries.
    var signature: String {
        switch kind {
        case .control, .noteOn, .noteOff, .pressure: return "\(kind.rawValue) ch\(channel ?? 0) #\(number ?? 0)"
        case .program, .channelPressure, .pitch: return "\(kind.rawValue) ch\(channel ?? 0)"
        case .sysex:
            // A Roland Data Set ends with value, checksum and F7. Keep the
            // part before the value, which holds the model and address.
            let head = bytes.count > 9 ? Array(bytes.prefix(bytes.count - 3)) : bytes
            return "SysEx " + VE22SysEx.hex(head)
        case .other: return "Other " + VE22SysEx.hex(bytes)
        }
    }

    var text: String {
        switch kind {
        case .control: return "CC \(number ?? 0) = \(value ?? 0) (ch \(channel ?? 0))"
        case .program: return "Program \(value ?? 0) (ch \(channel ?? 0))"
        case .noteOn, .noteOff: return "\(kind.rawValue) \(number ?? 0) vel \(value ?? 0) (ch \(channel ?? 0))"
        case .pitch: return "Pitch Bend \(value ?? 0) (ch \(channel ?? 0))"
        case .sysex: return "SysEx \(VE22SysEx.hex(Array(bytes.prefix(20))))\(bytes.count > 20 ? " …" : "")"
        default: return "\(kind.rawValue) \(VE22SysEx.hex(bytes))"
        }
    }
}

/// Turns raw MIDI bytes into messages. Handles running status and SysEx
/// split across packets, and skips clock and active sensing.
struct VE22MIDIParser {
    private var status: UInt8 = 0
    private var data: [UInt8] = []
    private var sysex: [UInt8] = []
    private var inSysex = false

    mutating func feed(_ bytes: [UInt8]) -> [VE22MIDIMessage] {
        var out: [VE22MIDIMessage] = []
        for b in bytes {
            if b >= 0xF8 { continue }
            if b == 0xF0 { inSysex = true; sysex = [b]; continue }
            if inSysex {
                if b == 0xF7 {
                    sysex.append(b)
                    out.append(VE22MIDIMessage(kind: .sysex, channel: nil, number: nil, value: nil, bytes: sysex))
                    inSysex = false
                    sysex = []
                } else if b >= 0x80 {
                    inSysex = false
                    sysex = []
                } else if sysex.count < 70_000 {
                    sysex.append(b)
                }
                if inSysex || b == 0xF7 { continue }
            }
            if b >= 0x80 {
                status = b < 0xF0 ? b : 0
                data = []
                continue
            }
            guard status != 0 else { continue }
            data.append(b)
            let kindBits = status & 0xF0
            let needed = (kindBits == 0xC0 || kindBits == 0xD0) ? 1 : 2
            guard data.count == needed else { continue }
            let channel = Int(status & 0x0F) + 1
            let message: VE22MIDIMessage
            switch kindBits {
            case 0x80: message = .init(kind: .noteOff, channel: channel, number: Int(data[0]), value: Int(data[1]), bytes: [status] + data)
            case 0x90: message = .init(kind: data[1] == 0 ? .noteOff : .noteOn, channel: channel, number: Int(data[0]), value: Int(data[1]), bytes: [status] + data)
            case 0xA0: message = .init(kind: .pressure, channel: channel, number: Int(data[0]), value: Int(data[1]), bytes: [status] + data)
            case 0xB0: message = .init(kind: .control, channel: channel, number: Int(data[0]), value: Int(data[1]), bytes: [status] + data)
            case 0xC0: message = .init(kind: .program, channel: channel, number: nil, value: Int(data[0]), bytes: [status] + data)
            case 0xD0: message = .init(kind: .channelPressure, channel: channel, number: nil, value: Int(data[0]), bytes: [status] + data)
            default: message = .init(kind: .pitch, channel: channel, number: nil, value: Int(data[0]) | Int(data[1]) << 7, bytes: [status] + data)
            }
            out.append(message)
            data = []
        }
        return out
    }
}

struct VE22ControlStep: Equatable {
    let id: String
    let prompt: String
}

/// What one control sent while it was being learned.
struct VE22LearnedSignal: Codable, Equatable {
    var signature: String
    var count: Int
    var lowest: Int?
    var highest: Int?
    var example: String
}

struct VE22ControlMap: Codable, Equatable {
    var date = Date()
    /// Step id → the signals only that control sent.
    var controls: [String: [VE22LearnedSignal]] = [:]
    var silent: [String] = []
    var background: [String] = []

    /// The control a message belongs to, if it was learned.
    func control(for message: VE22MIDIMessage) -> String? {
        controls.first { $0.value.contains { $0.signature == message.signature } }?.key
    }

    var summary: String {
        let learned = controls.count
        return learned == 0 ? "The pedal sent nothing for any control." : "\(learned) control(s) learned; \(silent.count) sent nothing."
    }
}

struct VE22ControlLearner {
    static let baseline = VE22ControlStep(id: "baseline", prompt: "Don't touch the pedal for a few seconds.")
    static let steps: [VE22ControlStep] = [
        .init(id: "knob.harmony", prompt: "Turn the HARMONY knob back and forth."),
        .init(id: "knob.effect", prompt: "Turn the EFFECT knob back and forth."),
        .init(id: "knob.echo", prompt: "Turn the ECHO knob back and forth."),
        .init(id: "knob.memory", prompt: "Turn the MEMORY knob a few steps."),
        .init(id: "push.harmony", prompt: "Push the HARMONY knob (turns HARMONY on or off). Push it again to put it back."),
        .init(id: "push.effect", prompt: "Push the EFFECT knob, then push it again."),
        .init(id: "push.echo", prompt: "Push the ECHO knob, then push it again."),
        .init(id: "button.menu", prompt: "Press MENU, then EXIT."),
        .init(id: "foot.harmony", prompt: "Press the HARMONY footswitch twice."),
        .init(id: "foot.down", prompt: "Press the EFFECT (▼) footswitch to go down one memory."),
        .init(id: "foot.up", prompt: "Press the ECHO (▲) footswitch to go up one memory."),
        .init(id: "foot.bypass", prompt: "Press HARMONY and EFFECT together for bypass, then again to return."),
        .init(id: "foot.mode", prompt: "Press EFFECT and ECHO together for manual mode, then again to return."),
        .init(id: "knob.phones", prompt: "Turn the PHONES/LINE knob a little."),
        .init(id: "ctl.1", prompt: "If a footswitch is connected to CTL 1, press it. Otherwise press Skip."),
        .init(id: "ctl.2", prompt: "If a footswitch is connected to CTL 2, press it. Otherwise press Skip."),
        .init(id: "exp", prompt: "If an expression pedal is connected, rock it. Otherwise press Skip.")
    ]

    private(set) var index = -1
    private(set) var captures: [String: [String: VE22LearnedSignal]] = [:]
    private(set) var done = false

    var current: VE22ControlStep? {
        if done { return nil }
        return index < 0 ? Self.baseline : Self.steps[safe: index]
    }

    var stepNumber: Int { index + 1 }

    mutating func record(_ message: VE22MIDIMessage) {
        guard let step = current else { return }
        var signals = captures[step.id] ?? [:]
        var s = signals[message.signature] ?? VE22LearnedSignal(signature: message.signature, count: 0, lowest: nil, highest: nil, example: message.text)
        s.count += 1
        if let v = message.value {
            s.lowest = min(s.lowest ?? v, v)
            s.highest = max(s.highest ?? v, v)
        }
        signals[message.signature] = s
        captures[step.id] = signals
    }

    /// Messages captured for the step on screen.
    var currentCount: Int { current.map { captures[$0.id]?.values.reduce(0) { $0 + $1.count } ?? 0 } ?? 0 }

    mutating func advance() {
        index += 1
        if index >= Self.steps.count { done = true }
    }

    /// Keeps, for each control, only what it sent and nothing else sent:
    /// messages seen at rest or under several controls are background.
    func result() -> VE22ControlMap {
        var map = VE22ControlMap()
        let background = Set(captures[Self.baseline.id]?.keys.map { $0 } ?? [])
        var owners: [String: Int] = [:]
        for step in Self.steps { for signature in (captures[step.id] ?? [:]).keys { owners[signature, default: 0] += 1 } }
        for step in Self.steps where step.id != Self.baseline.id {
            let own = (captures[step.id] ?? [:]).values.filter { !background.contains($0.signature) && owners[$0.signature] == 1 }
            if own.isEmpty { map.silent.append(step.id) } else { map.controls[step.id] = own.sorted { $0.count > $1.count } }
        }
        // Memory changes often share one message (Program Change) for up and down.
        for (a, b) in [("foot.down", "foot.up"), ("knob.memory", "foot.up"), ("knob.memory", "foot.down")] {
            let shared = Set(captures[a]?.keys.map { $0 } ?? []).intersection(captures[b]?.keys.map { $0 } ?? []).subtracting(background)
            for signature in shared {
                if let s = captures[a]?[signature], !(map.controls[a]?.contains(s) ?? false) {
                    map.controls[a, default: []].append(s)
                    map.silent.removeAll { $0 == a }
                }
                if let s = captures[b]?[signature], !(map.controls[b]?.contains(s) ?? false) {
                    map.controls[b, default: []].append(s)
                    map.silent.removeAll { $0 == b }
                }
            }
        }
        map.background = background.sorted()
        return map
    }

    static func name(of id: String) -> String {
        switch id {
        case "knob.harmony": return "HARMONY knob"
        case "knob.effect": return "EFFECT knob"
        case "knob.echo": return "ECHO knob"
        case "knob.memory": return "MEMORY knob"
        case "push.harmony": return "HARMONY knob push"
        case "push.effect": return "EFFECT knob push"
        case "push.echo": return "ECHO knob push"
        case "button.menu": return "MENU / EXIT"
        case "foot.harmony": return "HARMONY footswitch"
        case "foot.down": return "Memory down"
        case "foot.up": return "Memory up"
        case "foot.bypass": return "Bypass"
        case "foot.mode": return "Memory/manual mode"
        case "knob.phones": return "PHONES/LINE knob"
        case "ctl.1": return "CTL 1"
        case "ctl.2": return "CTL 2"
        case "exp": return "Expression pedal"
        default: return id
        }
    }
}

/// What has been confirmed on a real VE-22, with the date and the evidence.
enum VE22Findings {
    static let items: [(date: String, finding: String)] = [
        ("2026-12-02", "USB MIDI answers the universal identity request (Roland, family 08 05)."),
        ("2026-12-02", "No answer to Roland data requests (RQ1) for the Model ID guesses at the usual addresses."),
        ("2026-12-02", "The wider read-only search (every top-level address for each Model ID guess) also got no answer."),
        ("2026-12-02", "Learn controls: none of 17 controls sent any USB MIDI message, and nothing arrived at rest. The pedal doesn't report knob, button, footswitch, CTL or EXP use over USB."),
        ("2026-12-02", "Official macOS driver: USB 0582:0301, generic Roland USB MIDI/audio transport, no SysEx or parameter map.")
    ]

    static let conclusion = "Over USB the VE-22 identifies itself and carries audio, but sends no control messages and hasn't answered any data request. To learn presets, use the Audio page. To operate the pedal from the app, use its CTL 1,2 jack (see docs/CTL-BRIDGE.md when available)."
}

extension VE22ControlMap {
    /// True when nothing the pedal did produced a message.
    var allSilent: Bool { controls.isEmpty && background.isEmpty }
}

/// Counts panel encoder detents using the sensitivity of each new drag movement.
struct PanelEncoderDrag {
    private var lastHeight: CGFloat = 0
    private var travel: CGFloat = 0
    private var emitted = 0

    mutating func update(height: CGFloat, fine: Bool) -> Int {
        // One detent is 30 fine points or 10 normal points.
        travel += (lastHeight - height) * (fine ? 1 : 3)
        lastHeight = height
        let position = Int(travel / 30)
        let delta = position - emitted
        emitted = position
        return delta
    }
}
