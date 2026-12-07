import Foundation

// Engine tests. Run on a Mac with:
//   xcrun swiftc Catalog.swift Factory.swift Engine.swift Tests/main.swift -o /tmp/ve22-tests && /tmp/ve22-tests

var failures = 0
var checks = 0
func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    checks += 1
    if !condition() { failures += 1; print("FAIL line \(line): \(message)") }
}

var encoderDrag = PanelEncoderDrag()
expect(encoderDrag.update(height: -40, fine: false) == 4, "normal drag turns four detents")
expect(encoderDrag.update(height: -40, fine: true) == 0, "holding Shift keeps the knob in place")
expect(encoderDrag.update(height: -55, fine: true) == 0, "fine drag retains a partial detent")
expect(encoderDrag.update(height: -60, fine: false) == 1, "normal drag completes the partial detent")
expect(encoderDrag.update(height: -30, fine: true) == -1, "fine drag can reverse by one detent")

// MARK: Catalog integrity

expect(VE22Catalog.byId.count == VE22Catalog.all.count, "parameter ids are unique")
for p in VE22Catalog.all {
    for c in p.conditions {
        expect(VE22Catalog.byId[c.parameter] != nil, "\(p.id) condition refers to \(c.parameter)")
        if let choices = VE22Catalog.byId[c.parameter]?.choices {
            for v in c.values { expect(choices.contains(v), "\(p.id) condition value \(v)") }
        }
    }
    if p.scope == .preference {
        expect(VE22Catalog.byId[VE22Catalog.preferenceId(for: p)] != nil, "\(p.id) has a PREF parameter")
    }
    expect(VE22Catalog.blocks.contains(p.block), "\(p.id) belongs to a menu block")
    let r = VE22Catalog.range(of: p.id)
    if case .number = p.kind { expect(r.contains(p.initial), "\(p.id) initial value is in range") }
}
for category in VE22Catalog.assignCategories {
    for type in category == "EFFECT" ? VE22Catalog.effectTypes : VE22Catalog.harmonyTypes {
        for target in VE22Catalog.assignTargets(category: category, type: type) {
            expect(VE22Catalog.byId[target] != nil, "ASSIGN target \(target) exists")
        }
    }
}
for t in VE22Catalog.harmonyTypes { expect(VE22Catalog.byId[VE22Catalog.playParameter(block: "HARMONY", type: t)] != nil, "play knob for \(t)") }
for t in VE22Catalog.effectTypes { expect(VE22Catalog.byId[VE22Catalog.playParameter(block: "EFFECT", type: t)] != nil, "play knob for \(t)") }
expect(VE22Catalog.slots.count == 149, "149 memory slots")
expect(VE22Catalog.menu.count == 21, "21 menu items")

// Every type shows only its own parameters.
var d = VE22Device()
for (index, t) in VE22Catalog.effectTypes.enumerated() {
    d.set("EFFECT/TYPE", index)
    let visible = d.visible(in: "EFFECT").map { $0.label }
    expect(visible.count > 2, "\(t) has its own parameters")
}
d.set("HARMONY/TYPE", VE22Catalog.harmonyTypes.firstIndex(of: "MANUAL")!)
expect(d.visible(in: "HARMONY").contains { $0.label == "VOICE 2 FRMNT" }, "MANUAL harmony shows voice 2 formant")
expect(!d.visible(in: "HARMONY").contains { $0.label == "V1 PAN" }, "MANUAL harmony hides DOUBLE voice")

// MARK: Factory memories

d = VE22Device()
expect(d.memories["U04"]?.name == "CATHEDRAL", "U04 is CATHEDRAL")
expect(d.memories["P04"]?.name == "CATHEDRAL", "P04 is CATHEDRAL")
d.select("P01")
expect(d.choice("HARMONY/TYPE") == "↓4", "P01 harmony type from photo")
expect(d.choice("EFFECT/TYPE") == "CHORUS" && d.value("EFFECT/C:DEPTH") == 25, "P01 chorus depth 25")
d.select("P04")
expect(d.choice("ECHO/TYPE") == "DL+HALL", "P04 echo DL+HALL")
d.select("U10")
expect(d.choice("EFFECT/PTC MODE") == "ROBOT", "U10 ROBOT uses pitch correct robot mode")

// MARK: Memory operations

d = VE22Device()
d.select("P02")
expect(!d.write(to: "P02", name: "X"), "P memories are protected")
expect(d.write(to: "U60", name: "MY VERY LONG PRESET NAME"), "write to U60")
expect(d.memories["U60"]?.name == "MY VERY LONG PRE", "names are limited to 16 characters")
expect(d.memories["U60"]?.values["HARMONY/TYPE"] == d.memories["P02"]?.values["HARMONY/TYPE"], "write copies settings")
expect(d.exchange("U60", "U01"), "exchange")
expect(d.memories["U01"]?.name == "MY VERY LONG PRE" && d.memories["U60"]?.name == "↓4 HARMONY", "exchange swaps memories")
expect(d.initialize("U01") && d.memories["U01"]?.name == "INIT MEMORY", "initialize")
d.factoryReset(from: "U01", to: "U99")
expect(d.memories["U01"]?.name == "↓4 HARMONY" && d.memories["U60"]?.name == "INIT MEMORY", "factory reset")

// MARK: Controls: memory mode

d = VE22Device()
d.handle(.footDown(.echo)); d.handle(.footUp(.echo, heldFor: 0.1))
expect(d.current == "U02", "ECHO footswitch: memory up")
d.handle(.footDown(.effect)); d.handle(.footUp(.effect, heldFor: 0.1))
d.handle(.footDown(.effect)); d.handle(.footUp(.effect, heldFor: 0.1))
expect(d.current == "P50", "EFFECT footswitch: memory down wraps")
d.set("MEMORY EXTENT/MIN", 0); d.set("MEMORY EXTENT/MAX", 2)
d.select("U03")
d.handle(.turn(.memory, 1))
expect(d.current == "U01", "MEMORY knob stays within MEMORY EXTENT")

d = VE22Device()
let harmonyWasOn = d.value("HARMONY/SW")
d.handle(.footDown(.harmony)); d.handle(.footUp(.harmony, heldFor: 0.1))
expect(d.value("HARMONY/SW") != harmonyWasOn, "HARMONY footswitch toggles harmony")
d.set("MEMORY PEDAL/MODE", 0)
d.set("HARMONY/SW", 0)
d.handle(.footDown(.harmony))
expect(d.value("HARMONY/SW") == 1, "momentary on while held")
d.handle(.footUp(.harmony, heldFor: 0.5))
expect(d.value("HARMONY/SW") == 0, "momentary off on release")

d.handle(.bypass)
expect(d.bypass, "HARMONY + EFFECT bypasses")
d.handle(.modeToggle)
expect(d.mode == .manual, "EFFECT + ECHO switches to manual")
let effectWasOn = d.value("EFFECT/SW")
d.handle(.footDown(.effect)); d.handle(.footUp(.effect, heldFor: 0.1))
expect(d.value("EFFECT/SW") != effectWasOn, "manual mode: EFFECT footswitch toggles effect")

// MARK: Panel

d = VE22Device()
d.handle(.push(.echo))
expect(d.value("ECHO/SW") == 1, "push ECHO knob toggles echo")
let echoType = d.value("ECHO/TYPE")
d.handle(.pushTurn(.echo, 1))
expect(d.value("ECHO/TYPE") == echoType + 1, "push+turn changes type")
d.handle(.doublePush(.harmony))
expect(d.screen == .edit(block: "HARMONY", page: 0, fromMenu: nil), "double push opens editor")
d.handle(.turn(.effect, 1))
expect(d.choice("HARMONY/TYPE") == "↑3", "second knob edits second parameter on the page")
d.handle(.press(.exit))
expect(d.screen == .play, "EXIT returns to play")
d.handle(.press(.menu)); d.handle(.turn(.memory, 2)); d.handle(.push(.memory))
expect(d.screen == .edit(block: "HARMONY", page: 0, fromMenu: 2), "MENU → HARMONY")
d.handle(.press(.exit))
expect(d.screen == .menu(2), "EXIT returns to the menu")
d.handle(.doublePress(.menu))
expect(d.screen == .edit(block: "DYNAMICS", page: 0, fromMenu: 2), "MENU twice opens DYNAMICS")

d = VE22Device()
d.handle(.hold(.exit))
expect(d.locked, "hold EXIT locks")
d.handle(.turn(.memory, 1))
expect(d.current == "U01", "knobs ignored while locked")
d.handle(.footDown(.echo)); d.handle(.footUp(.echo, heldFor: 0.1))
expect(d.current == "U02", "footswitches still work while locked")
d.handle(.hold(.exit))
expect(!d.locked, "hold EXIT unlocks")

d = VE22Device()
d.select("P03")
d.handle(.write)
d.handle(.turn(.memory, 4))
d.setWriteName("NEW SOUND")
d.handle(.push(.memory))
expect(d.memories["U05"]?.name == "NEW SOUND" && d.current == "U05", "WRITE from the panel")

// MARK: BPM, loop, CTL, EXP, ASSIGN, PREF

d = VE22Device()
d.set("MEMORY PEDAL/FUNCTION", VE22Catalog.pedalFunctions.firstIndex(of: "BPM TAP")!)
for t in [0.0, 0.5, 1.0] { d.handle(.footDown(.harmony), now: t); d.handle(.footUp(.harmony, heldFor: 0.1), now: t + 0.1) }
expect(d.bpm == 120, "BPM TAP")

d = VE22Device()
d.handle(.footDown(.effect)); d.handle(.footUp(.effect, heldFor: 1.2))
expect(d.loop == .ready, "hold EFFECT: loop")
d.handle(.footDown(.echo), now: 10); d.handle(.footUp(.echo, heldFor: 0.1), now: 10)
expect(d.loop == .recording, "loop records")
d.handle(.footDown(.echo), now: 15); d.handle(.footUp(.echo, heldFor: 0.1), now: 15)
expect(d.loop == .playing && d.loopLength == 5, "loop plays a 5 s phrase")
d.handle(.footDoublePress(.echo))
expect(d.loop == .stopped, "ECHO twice stops")
d.handle(.footDown(.echo)); d.handle(.footUp(.echo, heldFor: 1.5))
expect(d.loop == .ready && d.loopLength == 0, "hold ECHO clears")
d.handle(.footDown(.echo), now: 0); d.handle(.footUp(.echo, heldFor: 0.1), now: 0)
d.tick(now: 40)
expect(d.loop == .playing && d.loopLength == VE22Device.loopLimit, "37 s limit")

d = VE22Device()
d.handle(.ctlDown(2)); d.handle(.ctlUp(2))
expect(d.current == "U02", "CTL 2 default: memory up")
d.handle(.expression(50))
d.set("CTL 1,2/EXP/EXP MIN", 20)
expect(d.liveVolume == 60, "EXP volume between MIN and MAX")

d = VE22Device()
d.set(VE22Catalog.assignId(1, "SW"), 1)
d.set(VE22Catalog.assignId(1, "SOURCE"), VE22Catalog.assignSources.firstIndex(of: "CTL 1")!)
d.set(VE22Catalog.assignId(1, "CATEGORY"), VE22Catalog.assignCategories.firstIndex(of: "ECHO")!)
d.set(VE22Catalog.assignId(1, "TARGET"), 1)
d.set(VE22Catalog.assignId(1, "MODE"), 1)
d.set(VE22Catalog.assignId(1, "MIN"), 10)
d.set(VE22Catalog.assignId(1, "MAX"), 90)
expect(d.assignTarget(1) == "ECHO/LEVEL", "ASSIGN target")
let wasEdited = d.edited
d.handle(.ctlDown(1)); d.handle(.ctlUp(1))
expect(d.value("ECHO/LEVEL") == 90, "ASSIGN toggle to MAX")
d.handle(.ctlDown(1)); d.handle(.ctlUp(1))
expect(d.value("ECHO/LEVEL") == 10, "ASSIGN toggle back to MIN")
expect(d.current == "U01", "ASSIGN replaces the CTL function")
expect(d.edited == wasEdited, "pedal changes do not mark the memory edited")
d.set(VE22Catalog.assignId(1, "CATEGORY"), VE22Catalog.assignCategories.firstIndex(of: "M.SETTING")!)
expect(d.value(VE22Catalog.assignId(1, "TARGET")) == 0, "changing CATEGORY resets TARGET")

d = VE22Device()
d.set("MEMORY PEDAL/PREF", 1)
d.set("MEMORY PEDAL/FUNCTION", 2)
expect(d.system["MEMORY PEDAL/FUNCTION"] == 2, "PREF = SYSTEM stores the global copy")
_ = d.write(to: "U02", name: "SYSTEM PEDAL")
d.select("U03")
expect(d.choice("MEMORY PEDAL/FUNCTION") == "HARMONY", "U03 keeps its own pedal function")
d.select("U02")
expect(d.choice("MEMORY PEDAL/FUNCTION") == "ECHO", "U02 uses the global pedal function")

d = VE22Device()
d.set("MEMORY SETTING/BPM", 90)
_ = d.write(to: "U01", name: "A")
d.select("U02"); d.set("MEMORY SETTING/BPM HOLD", 1); _ = d.write(to: "U02", name: "B")
d.select("U01"); d.select("U02")
expect(d.bpm == 90, "BPM HOLD keeps the previous BPM")

// MARK: Persistence

d = VE22Device()
d.handle(.modeToggle)
_ = d.write(to: "U07", name: "SAVED")
let data = try! JSONEncoder().encode(d)
let restored = try! JSONDecoder().decode(VE22Device.self, from: data)
expect(restored == d, "device state round-trips through JSON")


// MARK: Audio analysis

let rate = 48000.0
func shifted(_ x: [Float], by seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * rate)) + x }

let sine = (0..<4800).map { Float(0.5 * sin(2 * Double.pi * 1000 * Double($0) / rate)) }
expect(abs(VE22Analysis.amplitude(sine, start: 0, count: 4800, frequency: 1000, sampleRate: rate) - 0.5) < 0.01, "tone amplitude")

let flat = VE22Analysis.toneResponse(recording: shifted(VE22Analysis.steppedTones(sampleRate: rate), by: 0.015), sampleRate: rate)!
expect(flat.allSatisfy { abs($0.level) < 0.5 }, "flat response reads 0 dB")
expect(abs(VE22Analysis.latency(recording: shifted(VE22Analysis.clickSignal(sampleRate: rate, length: 1), by: 0.015), sampleRate: rate)! - 0.015) < 0.001, "latency")

let highPass = VE22Analysis.steppedTones(sampleRate: rate) { f in pow(f / 200, 2) / sqrt(1 + pow(f / 200, 4)) }
let lowResponse = VE22Analysis.relative(VE22Analysis.toneResponse(recording: shifted(highPass, by: 0.02), sampleRate: rate)!, to: flat)
let lowCut = VE22Analysis.filters(in: lowResponse).first { $0.kind == .lowCut }
expect(lowCut.map { abs($0.cutoff - 200) < 30 } ?? false, "low cut at 200 Hz: \(String(describing: lowCut))")
expect(lowCut.map { (9...13).contains($0.slope) } ?? false, "low cut slope about 12 dB/oct")

let lowPass = VE22Analysis.steppedTones(sampleRate: rate) { f in 1 / sqrt(1 + pow(f / 5000, 2)) }
let highCut = VE22Analysis.filters(in: VE22Analysis.relative(VE22Analysis.toneResponse(recording: lowPass, sampleRate: rate)!, to: flat)).first { $0.kind == .highCut }
expect(highCut.map { abs($0.cutoff - 5000) < 750 } ?? false, "high cut at 5 kHz: \(String(describing: highCut))")
expect(highCut.map { (4...7).contains($0.slope) } ?? false, "high cut slope about 6 dB/oct")

var echoSignal = VE22Analysis.clickSignal(sampleRate: rate, length: 2)
let clickSamples = VE22Analysis.click(sampleRate: rate)
for (delay, gain) in [(0.35, Float(0.5)), (0.70, Float(0.25))] {
    let start = Int((VE22Analysis.clickAt + delay) * rate)
    for (i, v) in clickSamples.enumerated() { echoSignal[start + i] += v * gain }
}
let found = VE22Analysis.echoes(recording: shifted(echoSignal, by: 0.01), sampleRate: rate)
expect(found.count == 2, "two repeats found: \(found)")
expect(found.first.map { abs($0.time - 0.35) < 0.002 && abs($0.level + 6.02) < 1 } ?? false, "first repeat 350 ms at -6 dB")
expect(found.dropFirst().first.map { abs($0.time - 0.70) < 0.002 && abs($0.level + 12.04) < 1 } ?? false, "second repeat 700 ms at -12 dB")

var seed: UInt32 = 12345
func noise() -> Float { seed = seed &* 1664525 &+ 1013904223; return Float(Int32(bitPattern: seed)) / Float(Int32.max) }
var reverb = VE22Analysis.clickSignal(sampleRate: rate, length: 4)
let tailStart = Int(VE22Analysis.clickAt * rate) + 200
for i in tailStart..<reverb.count {
    let t = Double(i - tailStart) / rate
    reverb[i] += 0.3 * noise() * Float(exp(-6.9078 * t / 1.2))
}
let rt60 = VE22Analysis.decayTime(recording: reverb, sampleRate: rate)
expect(rt60.map { abs($0 - 1.2) < 0.12 } ?? false, "RT60 1.2 s: \(String(describing: rt60))")

let measured = VE22Measurement.analyze(.delay, recording: echoSignal, sampleRate: rate, reference: nil, parameter: "ECHO/DLY TIME", setting: "350 ms")
expect(measured.summary.contains("Delay 350"), "measurement summary: \(measured.summary)")
let silent = VE22Measurement.analyze(.reference, recording: [Float](repeating: 0, count: 1000), sampleRate: rate, reference: nil, parameter: nil, setting: "")
expect(silent.failed, "silence is reported as no signal")


// MARK: Automatic learning (simulated pedal)

struct SimulatedPedal {
    let device: UInt8 = 0x10
    let model: [UInt8] = [0, 0, 0, 0x08]
    var memory: [Int: UInt8] = [:]
    var keys: [Int] = []
    var requests = 0

    init(system: UInt8 = 0x00, user: UInt8 = 0x10, preset: UInt8 = 0x11) {
        var mem: [Int: UInt8] = [:]
        var seed: UInt32 = 99
        func random(_ n: Int) -> UInt8 { seed = seed &* 1103515245 &+ 12345; return UInt8(Int(seed >> 16) % n) }
        func put(_ top: UInt8, _ slot: Int, _ name: String, harmony: Int?, effect: Int?, echo: Int?) {
            let base = VE22SysEx.linear([top, UInt8(slot - 1), 0, 0])
            var bytes: [UInt8] = []
            for c in name { bytes.append(c == "↓" ? 0x01 : c == "↑" ? 0x02 : UInt8(c.asciiValue ?? 0x3F)) }
            bytes += [UInt8](repeating: 0x20, count: 16 - bytes.count)
            for _ in 16..<64 { bytes.append(random(128)) }
            bytes[20] = UInt8(harmony ?? Int(random(10)))
            bytes[21] = UInt8(effect ?? Int(random(14)))
            bytes[22] = UInt8(echo ?? Int(random(9)))
            for (i, b) in bytes.enumerated() { mem[base + i] = b }
        }
        for k in 1...99 {
            let slot = String(format: "U%02d", k)
            if k == 60 {
                put(user, k, "MY ↑3 SONG", harmony: 7, effect: 11, echo: 4)
            } else {
                let patch = VE22Factory.patch(for: slot)
                let known = VE22Factory.sound(for: slot)
                let hinted = { (id: String) -> Int? in (known?.fromName[id] != nil || known?.photo[id] != nil) ? patch.values[id] : nil }
                put(user, k, patch.name, harmony: hinted("HARMONY/TYPE"), effect: hinted("EFFECT/TYPE"), echo: hinted("ECHO/TYPE"))
            }
        }
        for k in 1...50 {
            let slot = String(format: "P%02d", k)
            let patch = VE22Factory.patch(for: slot)
            put(preset, k, patch.name, harmony: nil, effect: nil, echo: nil)
        }
        let systemBase = VE22SysEx.linear([system, 0, 0, 0])
        for i in 0..<32 { mem[systemBase + i] = random(128) }
        memory = mem
        keys = mem.keys.sorted()
    }

    mutating func respond(_ m: [UInt8]) -> [[UInt8]] {
        requests += 1
        guard VE22SysEx.isReadRequest(m) else { return [] }
        let n = m.count - 14
        guard m[2] == device || m[2] == 0x7F, Array(m[3..<(3 + n)]) == model else { return [] }
        let start = VE22SysEx.linear(Array(m[(4 + n)..<(8 + n)]))
        let size = VE22SysEx.linear(Array(m[(8 + n)..<(12 + n)]))
        let dev = device, mdl = model
        var frames: [[UInt8]] = []
        var run: [UInt8] = []
        var runStart = 0
        func flush() {
            guard !run.isEmpty else { return }
            let body = VE22SysEx.address(runStart) + run
            frames.append([0xF0, 0x41, dev] + mdl + [0x12] + body + [VE22SysEx.checksum(body), 0xF7])
            run = []
        }
        for key in keys where key >= start && key < start + size {
            if run.isEmpty || runStart + run.count != key || run.count == 128 { flush(); runStart = key }
            run.append(memory[key]!)
        }
        flush()
        return frames
    }
}

let identityReply: [UInt8] = [0xF0, 0x7E, 0x10, 0x06, 0x02, 0x41, 0x08, 0x05, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0xF7]
expect(VE22SysEx.isReadRequest(VE22SysEx.request(device: 0x10, model: [0, 0, 0, 8], address: [0, 0, 0, 0], size: [0, 0, 0, 1])), "RQ1 is a read request")
expect(!VE22SysEx.isReadRequest([0xF0, 0x41, 0x10, 0, 0, 0, 8, 0x12, 0, 0, 0, 0, 0, 0x7F, 0xF7]), "DT1 is not a read request")
expect(!VE22SysEx.isReadRequest([0xF0, 0x7E, 0x7F, 0x06, 0x01, 0xF7]), "identity request is not an RQ1")
var badChecksum = VE22SysEx.request(device: 0x10, model: [0, 0, 0, 8], address: [0, 0, 0, 0], size: [0, 0, 0, 1])
badChecksum[badChecksum.count - 2] ^= 1
expect(!VE22SysEx.isReadRequest(badChecksum), "bad checksum is refused")
expect(VE22SysEx.linear([0x10, 0x01, 0x00, 0x05]) == (0x10 << 21) + (1 << 14) + 5, "7-bit addresses")
expect(VE22SysEx.address(VE22SysEx.linear([0x12, 0x34, 0x56, 0x78])) == [0x12, 0x34, 0x56, 0x78], "address round trip")

var pedalSim = SimulatedPedal()
var learner = VE22Learner(identity: identityReply, ledger: VE22ProbeLedger())
var clock = 0.0
var onlyReads = true
var steps = 0
while learner.running && steps < 5000 {
    steps += 1
    if let request = learner.next(now: clock) {
        onlyReads = onlyReads && VE22SysEx.isReadRequest(request)
        for frame in pedalSim.respond(request) { learner.receive(frame, now: clock) }
    }
    clock += 5
    learner.tick(now: clock)
}
expect(onlyReads, "the learner sends only read requests")
expect(learner.phase == .done, "learning finishes: \(learner.status)")
if let map = learner.map {
    expect(map.model == [0, 0, 0, 8] && map.device == 0x10, "Model ID found")
    expect(map.regions == [0x00, 0x10, 0x11], "regions found: \(map.regions)")
    expect(map.stride == 1 << 14, "memory stride: \(String(describing: map.stride))")
    expect(map.names.count == 149, "all 149 names read: \(map.names.count)")
    expect(map.names["U04"] == "CATHEDRAL" && map.names["P04"] == "CATHEDRAL", "factory names")
    expect(map.names["U01"] == "↓4 HARMONY", "arrow characters learned: \(map.names["U01"] ?? "")")
    expect(map.names["U60"] == "MY ↑3 SONG", "user name with an arrow: \(map.names["U60"] ?? "")")
    expect(map.offsets["HARMONY/TYPE"] == 20 && map.offsets["EFFECT/TYPE"] == 21 && map.offsets["ECHO/TYPE"] == 22, "type bytes found: \(map.offsets)")
    expect(map.values["U60"]?["EFFECT/TYPE"] == 11 && map.values["U60"]?["HARMONY/TYPE"] == 7, "user memory settings read")
}
expect(pedalSim.requests < 400, "bounded number of requests: \(pedalSim.requests)")

var ledger = learner.ledger
expect(ledger.answered.count == 1, "the answering request is recorded")
var history = VE22ProbeLedger()
history.importHistory("2026-01-01T00:00:00Z  TX F0 41 10 00 00 00 08 11 00 00 00 00 00 00 00 01 7F F7\nother line")
expect(history.previous.count == 1, "earlier requests imported from history")
let retry = VE22Learner(identity: identityReply, ledger: history)
var retryCopy = retry
let firstRetry = retryCopy.next(now: 0)
expect(firstRetry.map { VE22SysEx.hex($0) } != "F0 41 10 00 00 00 08 11 00 00 00 00 00 00 00 01 7F F7", "requests tried before are skipped")
ledger.unanswered = []


// MARK: Wider search

var hiddenPedal = SimulatedPedal(system: 0x30, user: 0x31, preset: 0x32)
var wide = VE22Learner(identity: identityReply, ledger: VE22ProbeLedger())
clock = 0
steps = 0
var wideReads = true
while wide.running && steps < 6000 {
    steps += 1
    if let request = wide.next(now: clock) {
        wideReads = wideReads && VE22SysEx.isReadRequest(request)
        for frame in hiddenPedal.respond(request) { wide.receive(frame, now: clock) }
    }
    clock += 5
    wide.tick(now: clock)
}
expect(wideReads, "the wider search sends only read requests")
expect(wide.phase == .done, "wider search finishes: \(wide.status)")
expect(wide.map?.regions == [0x30, 0x31, 0x32], "regions at unusual addresses: \(String(describing: wide.map?.regions))")
expect(wide.map?.names.count == 149, "all names read after a wider search")

var silentPedal = VE22Learner(identity: identityReply, ledger: VE22ProbeLedger())
steps = 0
while silentPedal.running && steps < 6000 {
    steps += 1
    _ = silentPedal.next(now: clock)
    clock += 5
    silentPedal.tick(now: clock)
}
expect(silentPedal.phase == .failed && silentPedal.sent > 1000, "a silent pedal ends after the full bounded search: \(silentPedal.sent)")
var resumed = VE22Learner(identity: identityReply, ledger: silentPedal.ledger)
expect(resumed.next(now: 0) == nil && resumed.phase == .failed, "nothing is retried after a full search")

// MARK: MIDI parsing and control learning

var parser = VE22MIDIParser()
var parsed = parser.feed([0xB0, 7, 100, 7, 90, 0xFE, 0xC1, 5, 0xF0, 0x41, 0x10])
parsed += parser.feed([0x12, 0x01, 0xF7, 0x90, 60, 0])
expect(parsed.count == 5, "parsed messages: \(parsed.map { $0.text })")
expect(parsed[1].kind == .control && parsed[1].value == 90, "running status")
expect(parsed[2].kind == .program && parsed[2].channel == 2 && parsed[2].value == 5, "program change on channel 2")
expect(parsed[3].kind == .sysex && parsed[3].bytes.count == 6, "SysEx split across packets")
expect(parsed[4].kind == .noteOff, "note on with velocity 0 is note off")

var controls = VE22ControlLearner()
controls.record(VE22MIDIMessage(kind: .control, channel: 1, number: 20, value: 1, bytes: [0xB0, 20, 1]))
controls.advance()
for v in [10, 40, 90] { controls.record(VE22MIDIMessage(kind: .control, channel: 1, number: 16, value: v, bytes: [0xB0, 16, UInt8(v)])) }
controls.record(VE22MIDIMessage(kind: .control, channel: 1, number: 20, value: 2, bytes: [0xB0, 20, 2]))
while let step = controls.current {
    if step.id == "foot.down" || step.id == "foot.up" {
        controls.record(VE22MIDIMessage(kind: .program, channel: 1, number: nil, value: step.id == "foot.up" ? 4 : 2, bytes: [0xC0, 3]))
    }
    controls.advance()
}
let controlMap = controls.result()
expect(controlMap.controls["knob.harmony"]?.first?.signature == "Control Change ch1 #16", "HARMONY knob learned")
expect(controlMap.controls["knob.harmony"]?.first.map { $0.lowest == 10 && $0.highest == 90 } ?? false, "value range learned")
expect(controlMap.controls["foot.down"] != nil && controlMap.controls["foot.up"] != nil, "memory up and down share Program Change")
expect(controlMap.background.contains("Control Change ch1 #20"), "messages at rest are background")
expect(controlMap.silent.contains("knob.phones"), "controls that send nothing are listed")
expect(controlMap.control(for: VE22MIDIMessage(kind: .control, channel: 1, number: 16, value: 3, bytes: [0xB0, 16, 3])) == "knob.harmony", "live messages are named")


// MARK: Signal flow and custom presets

var custom = VE22Device()
custom.newPreset(name: "STAGE VOX")
custom.set("HARMONY/SW", 1)
custom.set("HARMONY/TYPE", VE22Catalog.harmonyTypes.firstIndex(of: "↑3")!)
custom.set("HARMONY/KEY", VE22Catalog.keys.firstIndex(of: "G/Em")!)
custom.set("ECHO/SW", 1)
custom.set("ECHO/TYPE", VE22Catalog.echoTypes.firstIndex(of: "PLATE")!)
let flow = custom.signalFlow
expect(flow.map { $0.name } == ["MIC", "DYNAMICS", "HARMONY", "EFFECT", "VOLUME", "ECHO", "OUT LEVEL", "OUTPUT"], "signal flow order")
expect(flow[2].on && flow[2].detail.hasPrefix("↑3 • KEY G/Em"), "harmony block: \(flow[2].detail)")
expect(!flow[3].on && flow[5].on && flow[5].detail.hasPrefix("PLATE"), "effect off, echo plate")
let sheet = custom.dialInSheet(writeTo: "U12")
expect(sheet.contains { $0.contains("MENU → HARMONY") && $0.contains("TYPE ↑3") && $0.contains("KEY G/Em") }, "dial-in sheet lists harmony settings: \(sheet)")
expect(sheet.last?.contains("U12") == true && sheet.last?.contains("STAGE VOX") == true, "dial-in sheet ends with WRITE")
expect(!sheet.contains { $0.contains("MENU → USB") || $0.contains("MENU → OUTPUT") }, "system settings are not part of a preset")
expect(custom.write(to: "U12", name: "STAGE VOX") && custom.memories["U12"]?.origin == .user, "custom preset written in the app")


// MARK: Virtual pedal DSP

let dspRate = 48000.0
func sine(_ f: Double, seconds: Double, amp: Float = 0.5) -> [Float] {
    (0..<Int(seconds * dspRate)).map { amp * Float(sin(2 * Double.pi * f * Double($0) / dspRate)) }
}
func render(_ p: VE22Processor, _ input: [Float]) -> (l: [Float], r: [Float]) {
    var l = [Float](repeating: 0, count: input.count), r = l
    input.withUnsafeBufferPointer { inp in
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                var i = 0
                while i < input.count {
                    let n = min(512, input.count - i)
                    p.process(input: inp.baseAddress! + i, left: lp.baseAddress! + i, right: rp.baseAddress! + i, frames: n)
                    i += n
                }
            }
        }
    }
    return (l, r)
}
func cleanDevice() -> VE22Device {
    var d = VE22Device()
    d.newPreset()
    for block in ["HARMONY", "EFFECT", "ECHO", "DYNAMICS"] { d.set("\(block)/SW", 0) }
    return d
}
func tail(_ x: [Float], seconds: Double) -> Int { max(0, x.count - Int(seconds * dspRate)) }

expect(VE22Music.diatonic(note: 64, steps: 2, root: 0) == 3, "↑3 from E in C is a minor third")
expect(VE22Music.diatonic(note: 60, steps: 2, root: 0) == 4, "↑3 from C in C is a major third")
expect(VE22Music.diatonic(note: 60, steps: -3, root: 0) == -5, "↓4 from C in C is G below")
expect(VE22Music.diatonic(note: 66, steps: 2, root: 7) == 3, "↑3 from F♯ in G is A")
expect(VE22Music.corrected(note: 61.3, chromatic: false, root: 0) == 60 || VE22Music.corrected(note: 61.3, chromatic: false, root: 0) == 62, "key correction snaps to the scale")
expect(VE22Music.corrected(note: 61.3, chromatic: true, root: 0) == 61, "chromatic correction snaps to the nearest semitone")

let tracker = PitchTracker(sampleRate: dspRate)
for v in sine(220, seconds: 0.5) { tracker.push(v) }
expect(abs(tracker.frequency - 220) < 2, "pitch tracking 220 Hz: \(tracker.frequency)")

let shifter = PitchShifter(sampleRate: dspRate)
let shifted = sine(440, seconds: 1).map { shifter.process($0, ratio: Float(pow(2, 4.0 / 12))) }
let shiftedUp = VE22Analysis.amplitude(shifted, start: 24000, count: 24000, frequency: 554.37, sampleRate: dspRate)
let shiftedOld = VE22Analysis.amplitude(shifted, start: 24000, count: 24000, frequency: 440, sampleRate: dspRate)
expect(shiftedUp > 4 * shiftedOld, "pitch shifter moves 440 Hz up four semitones: \(shiftedUp) vs \(shiftedOld)")

var bypassed = cleanDevice()
bypassed.handle(.bypass)
let bypassProcessor = VE22Processor(sampleRate: dspRate)
bypassProcessor.update(.from(bypassed))
let bypassIn = sine(1000, seconds: 0.1)
let bypassOut = render(bypassProcessor, bypassIn)
expect(zip(bypassIn, bypassOut.l).allSatisfy { abs($0 - $1) < 1e-5 }, "bypass passes the input unchanged")

var delayDevice = cleanDevice()
delayDevice.set("ECHO/SW", 1)
delayDevice.set("ECHO/TYPE", VE22Catalog.echoTypes.firstIndex(of: "DELAY")!)
delayDevice.set("ECHO/DLY TIME", 300)
delayDevice.set("ECHO/DLY FDBK", 0)
delayDevice.set("ECHO/DLY LEVEL", 100)
delayDevice.set("ECHO/LEVEL", 100)
let delayProcessor = VE22Processor(sampleRate: dspRate)
delayProcessor.update(.from(delayDevice))
let delayOut = render(delayProcessor, VE22Analysis.clickSignal(sampleRate: dspRate, length: 1.5)).l
let repeats = VE22Analysis.echoes(recording: delayOut, sampleRate: dspRate)
expect(repeats.first.map { abs($0.time - 0.3) < 0.003 } ?? false, "virtual delay at 300 ms: \(repeats)")

var reverbDevice = cleanDevice()
reverbDevice.set("ECHO/SW", 1)
reverbDevice.set("ECHO/TYPE", VE22Catalog.echoTypes.firstIndex(of: "HALL")!)
reverbDevice.set("ECHO/REV TIME", 20)
reverbDevice.set("ECHO/REV LEVEL", 100)
reverbDevice.set("ECHO/LEVEL", 100)
let reverbProcessor = VE22Processor(sampleRate: dspRate)
reverbProcessor.update(.from(reverbDevice))
let reverbOut = render(reverbProcessor, VE22Analysis.clickSignal(sampleRate: dspRate, length: 5)).l
let virtualRT = VE22Analysis.decayTime(recording: reverbOut, sampleRate: dspRate)
expect(virtualRT.map { (1.0...3.5).contains($0) } ?? false, "virtual hall decays in about 2 s: \(String(describing: virtualRT))")

var distDevice = cleanDevice()
distDevice.set("EFFECT/SW", 1)
distDevice.set("EFFECT/TYPE", VE22Catalog.effectTypes.firstIndex(of: "DIST")!)
distDevice.set("EFFECT/D:GAIN", 80)
distDevice.set("EFFECT/D:TONE", 50)
distDevice.set("EFFECT/D:E.LEVEL", 100)
distDevice.set("EFFECT/D:D.LEVEL", 0)
let distProcessor = VE22Processor(sampleRate: dspRate)
distProcessor.update(.from(distDevice))
let distOut = render(distProcessor, sine(200, seconds: 0.5)).l
let third = VE22Analysis.amplitude(distOut, start: 4800, count: 9600, frequency: 600, sampleRate: dspRate)
let fundamental = VE22Analysis.amplitude(distOut, start: 4800, count: 9600, frequency: 200, sampleRate: dspRate)
expect(third > 0.1 * fundamental, "distortion adds harmonics: \(third / max(fundamental, 1e-9))")

var harmonyDevice = cleanDevice()
harmonyDevice.set("HARMONY/SW", 1)
harmonyDevice.set("HARMONY/TYPE", VE22Catalog.harmonyTypes.firstIndex(of: "↑3")!)
harmonyDevice.set("HARMONY/KEY", 0)
harmonyDevice.set("HARMONY/D.LEVEL", 0)
harmonyDevice.set("HARMONY/E.LEVEL", 100)
harmonyDevice.set("HARMONY/↑3 DEPTH", 0)
let harmonyProcessor = VE22Processor(sampleRate: dspRate)
harmonyProcessor.update(.from(harmonyDevice))
let harmonyOut = render(harmonyProcessor, sine(329.63, seconds: 2)).l
let start = tail(harmonyOut, seconds: 1)
let g4 = VE22Analysis.amplitude(harmonyOut, start: start, count: 48000, frequency: 392.0, sampleRate: dspRate)
let e4 = VE22Analysis.amplitude(harmonyOut, start: start, count: 48000, frequency: 329.63, sampleRate: dspRate)
expect(g4 > 3 * e4, "↑3 harmony on E in C sings G: \(g4) vs \(e4)")

var compDevice = cleanDevice()
compDevice.set("DYNAMICS/SW", 1)
compDevice.set("DYNAMICS/COMP", 80)
let compProcessor = VE22Processor(sampleRate: dspRate)
compProcessor.update(.from(compDevice))
let loud = render(compProcessor, sine(500, seconds: 0.5, amp: 0.8)).l
let compProcessor2 = VE22Processor(sampleRate: dspRate)
compProcessor2.update(.from(compDevice))
let quiet = render(compProcessor2, sine(500, seconds: 0.5, amp: 0.05)).l
let loudPeak = loud.suffix(4800).map { abs($0) }.max() ?? 0, quietPeak = quiet.suffix(4800).map { abs($0) }.max() ?? 1
expect(loudPeak / quietPeak < 0.8 / 0.05 * 0.5, "compressor narrows the level range: \(loudPeak / quietPeak)")

for (index, type) in VE22Catalog.effectTypes.enumerated() {
    var d = cleanDevice()
    d.set("EFFECT/SW", 1)
    d.set("EFFECT/TYPE", index)
    let p = VE22Processor(sampleRate: dspRate)
    p.update(.from(d))
    let out = render(p, sine(300, seconds: 0.3)).l
    expect(out.allSatisfy { $0.isFinite } && out.contains { abs($0) > 0.001 }, "\(type) produces sound")
}
for (index, type) in VE22Catalog.harmonyTypes.enumerated() {
    var d = cleanDevice()
    d.set("HARMONY/SW", 1)
    d.set("HARMONY/TYPE", index)
    let p = VE22Processor(sampleRate: dspRate)
    p.update(.from(d))
    let out = render(p, sine(300, seconds: 0.3)).l
    expect(out.allSatisfy { $0.isFinite } && out.contains { abs($0) > 0.001 }, "harmony \(type) produces sound")
}
for (index, type) in VE22Catalog.echoTypes.enumerated() {
    var d = cleanDevice()
    d.set("ECHO/SW", 1)
    d.set("ECHO/TYPE", index)
    let p = VE22Processor(sampleRate: dspRate)
    p.update(.from(d))
    let out = render(p, sine(300, seconds: 0.3)).l
    expect(out.allSatisfy { $0.isFinite }, "echo \(type) stays finite")
}


// MARK: Plug-in scanning

let moduleInfo = """
{
  // written by the plug-in's build
  "Name": "Vox",
  "Factory Info": { "Vendor": "Acme Audio", },
  "Classes": [
    { "Category": "Audio Module Class", "Name": "Vox Comp", "Version": "1.2", "Sub Categories": ["Fx", "Dynamics"], },
    { "Category": "Component Controller Class", "Name": "Vox Comp Controller" },
  ],
  /* end */
}
"""
let vstClasses = VST3Scanner.audioClasses(moduleInfo)
expect(vstClasses?.count == 1 && vstClasses?.first?.name == "Vox Comp" && vstClasses?.first?.vendor == "Acme Audio", "moduleinfo audio classes")
expect(vstClasses?.first?.category == "Fx | Dynamics", "moduleinfo sub-categories")
expect((VST3Scanner.lenientJSON("{\"a\": \"http://x // kept\",}") as? [String: String]) == ["a": "http://x // kept"], "comments inside strings are kept")

let scanRoot = FileManager.default.temporaryDirectory.appendingPathComponent("vst3-test-\(UUID().uuidString)")
let voxResources = scanRoot.appendingPathComponent("Acme/Vox.vst3/Contents/Resources")
try! FileManager.default.createDirectory(at: voxResources, withIntermediateDirectories: true)
try! moduleInfo.write(to: voxResources.appendingPathComponent("moduleinfo.json"), atomically: true, encoding: .utf8)
let plainContents = scanRoot.appendingPathComponent("Plain.vst3/Contents")
try! FileManager.default.createDirectory(at: plainContents, withIntermediateDirectories: true)
let plist: [String: Any] = ["CFBundleName": "Plain Reverb", "CFBundleIdentifier": "com.plainaudio.reverb", "CFBundleShortVersionString": "2.0"]
try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: plainContents.appendingPathComponent("Info.plist"))
let foundPlugins = VST3Scanner.scan([scanRoot])
expect(foundPlugins.map { $0.name } == ["Plain Reverb", "Vox Comp"], "VST3 bundles found, including vendor folders: \(foundPlugins.map { $0.name })")
expect(foundPlugins.first?.vendor == "plainaudio" && foundPlugins.first?.version == "2.0", "bundle without moduleinfo uses Info.plist")
expect(foundPlugins.allSatisfy { $0.format == .vst3 && !$0.hostable }, "VST3 plug-ins are listed")
try? FileManager.default.removeItem(at: scanRoot)

let chainItem = VE22ChainItem(plugin: foundPlugins[0], position: .after, bypassed: true, state: Data([1, 2, 3]))
let chainData = try! JSONEncoder().encode(VE22ChainFile(name: "Test", items: [chainItem]))
let chainBack = try! JSONDecoder().decode(VE22ChainFile.self, from: chainData)
expect(chainBack.items == [chainItem] && chainBack.name == "Test", "chain files round-trip")


// MARK: Friendly names

VE22Names.pedalNames = false
expect(VE22Names.value("PTC CRCT", block: "EFFECT") == "Pitch Correct", "effect type names")
expect(VE22Names.value("DL+HALL", block: "ECHO") == "Delay + Hall", "echo type names")
expect(VE22Names.value("↓4", block: "HARMONY") == "4th below", "harmony type names")
expect(VE22Names.label(VE22Catalog.byId["EFFECT/C:E.LEVEL"]!) == "Effect level", "chorus effect level: \(VE22Names.label(VE22Catalog.byId["EFFECT/C:E.LEVEL"]!))")
expect(VE22Names.label(VE22Catalog.byId["ECHO/DLY FDBK"]!) == "Delay feedback", "delay feedback: \(VE22Names.label(VE22Catalog.byId["ECHO/DLY FDBK"]!))")
expect(VE22Names.label(VE22Catalog.byId["HARMONY/↑3 LEVEL"]!) == "3rd above level", "harmony voice level: \(VE22Names.label(VE22Catalog.byId["HARMONY/↑3 LEVEL"]!))")
expect(VE22Names.label(VE22Catalog.byId["DYNAMICS/NS"]!) == "Noise gate", "noise gate")
for p in VE22Catalog.all {
    let name = VE22Names.label(p)
    expect(!name.isEmpty && !name.contains(":"), "friendly label for \(p.id): \(name)")
}
VE22Names.pedalNames = true
expect(VE22Names.value("PTC CRCT", block: "EFFECT") == "PTC CRCT", "pedal names in hardware mode")
expect(VE22Names.label(VE22Catalog.byId["EFFECT/C:E.LEVEL"]!) == "C:E.LEVEL", "pedal labels in hardware mode")
VE22Names.pedalNames = false

// MARK: Live safety (output stage, emergency bypass)

OutputStage.selfTest { ok, message in expect(ok, message) }
DryBypass.selfTest { ok, message in expect(ok, message) }
FaderLaw.selfTest { ok, message in expect(ok, message) }
LiveOutput.selfTest { ok, message in expect(ok, message) }
LiveStateTests.selfTest { ok, message in expect(ok, message) }
OutputStage.liveSelfTest { ok, message in expect(ok, message) }

print("\(checks - failures)/\(checks) checks passed")
exit(failures == 0 ? 0 : 1)
