import Foundation

// Engine tests. Run on a Mac with:
//   xcrun swiftc Catalog.swift Factory.swift Engine.swift Tests/main.swift -o /tmp/ve22-tests && /tmp/ve22-tests

var failures = 0
var checks = 0
func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    checks += 1
    if !condition() { failures += 1; print("FAIL line \(line): \(message)") }
}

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

print("\(checks - failures)/\(checks) checks passed")
exit(failures == 0 ? 0 : 1)
