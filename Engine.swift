import Foundation

// A software model of the VE-22's controls and behavior.
//
// Every physical control is an input (VE22Input). The app's UI, a future
// rendered pedal, and a future hardware link all drive the same model
// through VE22Device.handle(_:now:). See docs/DEVICE-MODEL.md.

struct VE22Patch: Codable, Equatable {
    enum Origin: String, Codable { case factory, user, initialized, imported, pedal }
    var name: String
    var values: [String: Int]
    var origin: Origin

    static func initial(name: String) -> VE22Patch {
        VE22Patch(name: name, values: [:], origin: .initialized)
    }

    /// A memory-scoped value, or the parameter's initial value if unset.
    func value(_ id: String) -> Int { values[id] ?? VE22Catalog.byId[id]?.initial ?? 0 }

    func choice(_ id: String) -> String { VE22Catalog.byId[id]?.choices?[safe: value(id)] ?? "" }
}

enum VE22Knob: String, Codable, CaseIterable { case phones, memory, harmony, effect, echo }
enum VE22Button: String, Codable, CaseIterable { case exit, menu }
enum VE22Footswitch: String, Codable, CaseIterable { case harmony, effect, echo }

/// Everything a performer can do with the pedal's hardware.
enum VE22Input: Equatable, Codable {
    case turn(VE22Knob, Int)
    case push(VE22Knob)
    case pushTurn(VE22Knob, Int)
    case doublePush(VE22Knob)
    case press(VE22Button)
    case hold(VE22Button)
    case doublePress(VE22Button)
    /// EXIT and MENU together.
    case write
    case footDown(VE22Footswitch)
    case footUp(VE22Footswitch, heldFor: Double)
    case footDoublePress(VE22Footswitch)
    /// HARMONY and EFFECT footswitches together.
    case bypass
    /// EFFECT and ECHO footswitches together.
    case modeToggle
    case ctlDown(Int)
    case ctlUp(Int)
    /// Expression pedal position, 0–100.
    case expression(Int)

    var label: String {
        switch self {
        case .turn(let k, let d): return "Turn \(k.rawValue.uppercased()) \(d > 0 ? "+" : "")\(d)"
        case .push(let k): return "Push \(k.rawValue.uppercased())"
        case .pushTurn(let k, let d): return "Push+turn \(k.rawValue.uppercased()) \(d > 0 ? "+" : "")\(d)"
        case .doublePush(let k): return "Double-push \(k.rawValue.uppercased())"
        case .press(let b): return "Press \(b.rawValue.uppercased())"
        case .hold(let b): return "Hold \(b.rawValue.uppercased())"
        case .doublePress(let b): return "Double-press \(b.rawValue.uppercased())"
        case .write: return "EXIT + MENU (WRITE)"
        case .footDown(let f): return "\(f.rawValue.uppercased()) footswitch down"
        case .footUp(let f, let held): return "\(f.rawValue.uppercased()) footswitch up (\(String(format: "%.1f", held)) s)"
        case .footDoublePress(let f): return "\(f.rawValue.uppercased()) footswitch double press"
        case .bypass: return "HARMONY + EFFECT (BYPASS)"
        case .modeToggle: return "EFFECT + ECHO (MEMORY/MANUAL)"
        case .ctlDown(let n): return "CTL \(n) down"
        case .ctlUp(let n): return "CTL \(n) up"
        case .expression(let v): return "EXP \(v)"
        }
    }
}

/// Result of offering an input or parameter change to the hardware.
enum VE22BridgeResult: Equatable {
    case sent
    case notVerified
    case disconnected
}

/// The only place the app may talk to the pedal about controls and
/// parameters. Each method must refuse anything without a verified command.
protocol VE22HardwareBridge {
    func send(_ input: VE22Input) -> VE22BridgeResult
    func send(parameter id: String, value: Int) -> VE22BridgeResult
}

/// The bridge in use until a VE-22 command is verified on hardware.
/// It never sends anything.
struct VE22LocalBridge: VE22HardwareBridge {
    var connected: Bool
    func send(_ input: VE22Input) -> VE22BridgeResult { connected ? .notVerified : .disconnected }
    func send(parameter id: String, value: Int) -> VE22BridgeResult { connected ? .notVerified : .disconnected }
}

struct VE22Device: Codable, Equatable {
    enum PedalMode: String, Codable { case memory, manual }

    enum Screen: Codable, Equatable {
        case play
        case menu(Int)
        case edit(block: String, page: Int, fromMenu: Int?)
        case write(destination: String, name: String)
        case order(destination: String)
        case initialize(target: String, confirm: Bool)
        case factoryReset(from: String, to: String, confirm: Bool)
        case info
    }

    enum LoopState: String, Codable { case off, ready, recording, playing, overdubbing, stopped }

    static let loopLimit = 37.0
    static let nameLength = 16
    static let holdTime = 1.0

    var memories: [String: VE22Patch]
    var system: [String: Int] = [:]
    var current = "U01"
    var buffer: VE22Patch
    var edited = false
    var mode = PedalMode.memory
    var bypass = false
    var locked = false
    var screen = Screen.play
    var phones = 50
    var expression = 100
    var loop = LoopState.off
    var loopLength = 0.0
    var loopStarted = 0.0
    var taps: [Double] = []
    var assignToggled: [Int: Bool] = [:]
    var message = ""

    init() {
        var all: [String: VE22Patch] = [:]
        for slot in VE22Catalog.slots { all[slot] = VE22Factory.patch(for: slot) }
        memories = all
        buffer = all["U01"]!
    }

    // MARK: Parameter values

    func value(_ id: String) -> Int {
        guard let p = VE22Catalog.byId[id] else { return 0 }
        switch p.scope {
        case .system: return system[id] ?? p.initial
        case .memory: return buffer.values[id] ?? p.initial
        case .preference:
            return usesSystemCopy(p) ? (system[id] ?? p.initial) : (buffer.values[id] ?? p.initial)
        }
    }

    func text(_ id: String) -> String {
        guard let p = VE22Catalog.byId[id] else { return "" }
        switch p.kind {
        case .assignTarget(let n):
            let targets = assignTargets(n)
            let index = value(id)
            guard targets.indices.contains(index), let target = VE22Catalog.byId[targets[index]] else { return "—" }
            return target.label
        case .assignValue(let n):
            guard let target = assignTarget(n), let t = VE22Catalog.byId[target] else { return String(value(id)) }
            return t.display(value(id))
        default:
            return p.display(value(id))
        }
    }

    func choice(_ id: String) -> String {
        VE22Catalog.byId[id]?.choices?[safe: value(id)] ?? ""
    }

    private func usesSystemCopy(_ p: VE22Parameter) -> Bool {
        let pref = VE22Catalog.preferenceId(for: p)
        return (buffer.values[pref] ?? 0) == 1
    }

    func range(_ id: String) -> ClosedRange<Int> {
        guard let p = VE22Catalog.byId[id] else { return 0...0 }
        switch p.kind {
        case .assignTarget(let n): return 0...max(0, assignTargets(n).count - 1)
        case .assignValue(let n):
            guard let target = assignTarget(n) else { return 0...100 }
            return VE22Catalog.range(of: target)
        default: return VE22Catalog.range(of: id)
        }
    }

    mutating func set(_ id: String, _ newValue: Int) {
        guard let p = VE22Catalog.byId[id] else { return }
        let r = range(id)
        let clamped = min(r.upperBound, max(r.lowerBound, newValue))
        switch p.scope {
        case .system: system[id] = clamped
        case .memory:
            buffer.values[id] = clamped
            edited = true
        case .preference:
            if usesSystemCopy(p) { system[id] = clamped } else { buffer.values[id] = clamped; edited = true }
        }
        if case .assignTarget(let n) = p.kind { clampAssignRange(n) }
        if id.hasSuffix(" CATEGORY") || id.hasSuffix(" HRM TYPE") || id.hasSuffix(" EFX TYPE"),
           let n = Int(id.dropFirst("ASSIGN/".count).prefix { $0.isNumber }) {
            buffer.values[VE22Catalog.assignId(n, "TARGET")] = 0
            clampAssignRange(n)
        }
    }

    mutating func adjust(_ id: String, by delta: Int) { set(id, value(id) + delta) }

    func isVisible(_ p: VE22Parameter) -> Bool {
        p.conditions.allSatisfy { c in c.values.contains(choice(c.parameter)) }
    }

    func visible(in block: String) -> [VE22Parameter] {
        VE22Catalog.parameters(in: block).filter(isVisible)
    }

    // MARK: ASSIGN

    func assignTargets(_ n: Int) -> [String] {
        let category = choice(VE22Catalog.assignId(n, "CATEGORY"))
        let type = category == "EFFECT" ? choice(VE22Catalog.assignId(n, "EFX TYPE")) : choice(VE22Catalog.assignId(n, "HRM TYPE"))
        return VE22Catalog.assignTargets(category: category, type: type)
    }

    func assignTarget(_ n: Int) -> String? {
        assignTargets(n)[safe: value(VE22Catalog.assignId(n, "TARGET"))]
    }

    private mutating func clampAssignRange(_ n: Int) {
        guard let target = assignTarget(n) else { return }
        let r = VE22Catalog.range(of: target)
        for label in ["MIN", "MAX"] {
            let id = VE22Catalog.assignId(n, label)
            if let v = buffer.values[id] { buffer.values[id] = min(r.upperBound, max(r.lowerBound, v)) }
        }
    }

    /// The type an ASSIGN targets must match the block's current type to act.
    private func assignApplies(_ n: Int) -> Bool {
        switch choice(VE22Catalog.assignId(n, "CATEGORY")) {
        case "HARMONY": return choice(VE22Catalog.assignId(n, "HRM TYPE")) == choice("HARMONY/TYPE")
        case "EFFECT": return choice(VE22Catalog.assignId(n, "EFX TYPE")) == choice("EFFECT/TYPE")
        default: return true
        }
    }

    private func assigns(for source: String) -> [Int] {
        (1...8).filter { n in
            choice(VE22Catalog.assignId(n, "SW")) == "ON" && choice(VE22Catalog.assignId(n, "SOURCE")) == source
        }
    }

    /// Applies ASSIGNs for a source. Returns false if none are set, so the
    /// control keeps its normal function.
    private mutating func applyAssigns(_ source: String, down: Bool) -> Bool {
        let numbers = assigns(for: source)
        guard !numbers.isEmpty else { return false }
        for n in numbers where assignApplies(n) {
            guard let target = assignTarget(n) else { continue }
            let low = value(VE22Catalog.assignId(n, "MIN")), high = value(VE22Catalog.assignId(n, "MAX"))
            if choice(VE22Catalog.assignId(n, "MODE")) == "MOMENTARY" {
                setLive(target, down ? high : low)
            } else if down {
                let on = !(assignToggled[n] ?? false)
                assignToggled[n] = on
                setLive(target, on ? high : low)
            }
        }
        return true
    }

    private mutating func applyExpressionAssigns() -> Bool {
        let numbers = assigns(for: "EXP")
        guard !numbers.isEmpty else { return false }
        for n in numbers where assignApplies(n) {
            guard let target = assignTarget(n) else { continue }
            let low = value(VE22Catalog.assignId(n, "MIN")), high = value(VE22Catalog.assignId(n, "MAX"))
            setLive(target, low + (high - low) * expression / 100)
        }
        return true
    }

    /// Live changes from pedals do not mark the memory as edited.
    private mutating func setLive(_ id: String, _ v: Int) {
        let wasEdited = edited
        set(id, v)
        edited = wasEdited
    }

    // MARK: Derived state

    var memoryName: String { buffer.name }
    var isProtected: Bool { current.hasPrefix("P") }

    /// Memory volume after the expression pedal (CTL 1,2/EXP FUNCTION = VOLUME).
    var liveVolume: Int {
        guard choice("CTL 1,2/EXP/EXP FUNCTION") == "VOLUME" else { return value("MEMORY SETTING/VOLUME") }
        let low = value("CTL 1,2/EXP/EXP MIN"), high = value("CTL 1,2/EXP/EXP MAX")
        return low + (high - low) * expression / 100
    }

    var extent: [String] {
        let a = value("MEMORY EXTENT/MIN"), b = value("MEMORY EXTENT/MAX")
        let range = min(a, b)...max(a, b)
        return Array(VE22Catalog.slots[range])
    }

    var bpm: Int { value("MEMORY SETTING/BPM") }

    // MARK: Memory operations

    mutating func select(_ slot: String) {
        guard let patch = memories[slot] else { return }
        let previousBPM = bpm
        current = slot
        buffer = patch
        edited = false
        assignToggled = [:]
        if choice("MEMORY SETTING/BPM HOLD") == "ON" { buffer.values["MEMORY SETTING/BPM"] = previousBPM }
        if choice("EXP HOLD/HOLD") == "OFF" { _ = applyExpressionAssigns() }
    }

    mutating func step(_ delta: Int) {
        let list = extent
        guard !list.isEmpty else { return }
        let index = list.firstIndex(of: current) ?? 0
        let next = ((index + delta) % list.count + list.count) % list.count
        select(list[next])
    }

    @discardableResult
    mutating func write(to slot: String, name: String) -> Bool {
        guard slot.hasPrefix("U"), memories[slot] != nil else { message = "P01–P50 are protected"; return false }
        var patch = buffer
        patch.name = String(name.trimmingCharacters(in: .whitespaces).prefix(Self.nameLength))
        if patch.name.isEmpty { patch.name = buffer.name }
        patch.origin = .user
        memories[slot] = patch
        current = slot
        buffer = patch
        edited = false
        message = "WRITE \(slot) COMPLETE"
        return true
    }

    @discardableResult
    mutating func exchange(_ a: String, _ b: String) -> Bool {
        guard a.hasPrefix("U"), b.hasPrefix("U"), let first = memories[a], let second = memories[b] else { return false }
        memories[a] = second
        memories[b] = first
        if current == a { buffer = second; edited = false } else if current == b { buffer = first; edited = false }
        message = "\(a) ⇄ \(b)"
        return true
    }

    @discardableResult
    mutating func initialize(_ slot: String) -> Bool {
        guard slot.hasPrefix("U"), memories[slot] != nil else { return false }
        memories[slot] = VE22Patch.initial(name: "INIT MEMORY")
        if current == slot { buffer = memories[slot]!; edited = false }
        message = "\(slot) INITIALIZED"
        return true
    }

    /// Restores the user memories between two slots to their factory names
    /// and known settings. System settings are not changed.
    mutating func factoryReset(from: String, to: String) {
        guard let a = VE22Catalog.slots.firstIndex(of: from), let b = VE22Catalog.slots.firstIndex(of: to) else { return }
        for slot in VE22Catalog.slots[min(a, b)...max(a, b)] where slot.hasPrefix("U") {
            memories[slot] = VE22Factory.patch(for: slot)
        }
        if current.hasPrefix("U") { buffer = memories[current]!; edited = false }
        message = "FACTORY RESET COMPLETE"
    }

    // MARK: Inputs

    mutating func handle(_ input: VE22Input, now: Double = Date().timeIntervalSinceReferenceDate) {
        message = ""
        switch input {
        case .turn(.phones, let d): phones = min(100, max(0, phones + d))
        case .expression(let v):
            expression = min(100, max(0, v))
            _ = applyExpressionAssigns()
        case .hold(.exit) where locked:
            locked = false
            message = "UNLOCKED"
        case _ where locked && isPanelInput(input):
            message = "LOCKED"
        case .footDown(let f): footDown(f, now: now)
        case .footUp(let f, let held): footUp(f, held: held, now: now)
        case .footDoublePress(let f):
            if loop != .off && f == .echo { loop = .stopped; message = "LOOP STOP" }
        case .bypass:
            bypass.toggle()
            message = bypass ? "BYPASS" : ""
        case .modeToggle:
            mode = mode == .memory ? .manual : .memory
            message = mode == .memory ? "MEMORY MODE" : "MANUAL MODE"
        case .ctlDown(let n): ctl(n, down: true, now: now)
        case .ctlUp(let n): ctl(n, down: false, now: now)
        default: panel(input)
        }
    }

    private func isPanelInput(_ input: VE22Input) -> Bool {
        switch input {
        case .turn, .push, .pushTurn, .doublePush, .press, .hold, .doublePress, .write: return true
        default: return false
        }
    }

    private static let knobBlocks: [VE22Knob: String] = [.harmony: "HARMONY", .effect: "EFFECT", .echo: "ECHO"]
    private static let knobColumn: [VE22Knob: Int] = [.harmony: 0, .effect: 1, .echo: 2]

    private mutating func panel(_ input: VE22Input) {
        switch screen {
        case .play: playScreen(input)
        case .menu(let index): menuScreen(input, index)
        case .edit(let block, let page, let fromMenu): editScreen(input, block, page, fromMenu)
        case .write(let destination, let name): writeScreen(input, destination, name)
        case .order(let destination): orderScreen(input, destination)
        case .initialize(let target, let confirm): initializeScreen(input, target, confirm)
        case .factoryReset(let from, let to, let confirm): factoryResetScreen(input, from, to, confirm)
        case .info: if case .press(.exit) = input { screen = .menu(19) }
        }
    }

    private mutating func playScreen(_ input: VE22Input) {
        switch input {
        case .turn(.memory, let d): step(d)
        case .turn(let knob, let d):
            guard let block = Self.knobBlocks[knob] else { return }
            adjust(VE22Catalog.playParameter(block: block, type: choice("\(block)/TYPE")), by: d)
        case .push(let knob):
            if let block = Self.knobBlocks[knob] { set("\(block)/SW", value("\(block)/SW") == 1 ? 0 : 1) }
        case .pushTurn(let knob, let d):
            if let block = Self.knobBlocks[knob] { adjust("\(block)/TYPE", by: d) }
        case .doublePush(let knob):
            if let block = Self.knobBlocks[knob] { screen = .edit(block: block, page: 0, fromMenu: nil) }
        case .press(.menu): screen = .menu(0)
        case .doublePress(.menu): screen = .edit(block: "DYNAMICS", page: 0, fromMenu: nil)
        case .hold(.exit): locked = true; message = "LOCKED"
        case .write: screen = .write(destination: firstWritable, name: buffer.name)
        default: break
        }
    }

    private var firstWritable: String { current.hasPrefix("U") ? current : "U01" }

    private mutating func menuScreen(_ input: VE22Input, _ index: Int) {
        let count = VE22Catalog.menu.count
        switch input {
        case .turn(.memory, let d): screen = .menu(((index + d) % count + count) % count)
        case .push(.memory): open(menuItem: index)
        case .press(.exit): screen = .play
        case .doublePress(.menu): screen = .edit(block: "DYNAMICS", page: 0, fromMenu: index)
        case .write: screen = .write(destination: firstWritable, name: buffer.name)
        default: break
        }
    }

    mutating func open(menuItem index: Int) {
        let item = VE22Catalog.menu[index]
        if let block = item.block { screen = .edit(block: block, page: 0, fromMenu: index); return }
        switch item.title {
        case "MEMORY WRITE": screen = .write(destination: firstWritable, name: buffer.name)
        case "MEMORY ORDER": screen = .order(destination: firstWritable)
        case "MEMORY INITIALIZE": screen = .initialize(target: firstWritable, confirm: false)
        case "FACTORY RESET": screen = .factoryReset(from: "U01", to: "U99", confirm: false)
        default: screen = .info
        }
    }

    /// Parameters on a page of the edit screen, one per HARMONY/EFFECT/ECHO knob.
    func page(_ block: String, _ page: Int) -> [VE22Parameter] {
        let all = visible(in: block)
        let start = page * 3
        guard start < all.count else { return [] }
        return Array(all[start..<min(all.count, start + 3)])
    }

    func pageCount(_ block: String) -> Int { max(1, (visible(in: block).count + 2) / 3) }

    private mutating func editScreen(_ input: VE22Input, _ block: String, _ page: Int, _ fromMenu: Int?) {
        switch input {
        case .turn(.memory, let d):
            let count = pageCount(block)
            screen = .edit(block: block, page: ((page + d) % count + count) % count, fromMenu: fromMenu)
        case .turn(let knob, let d), .pushTurn(let knob, let d):
            guard let column = Self.knobColumn[knob], let p = self.page(block, page)[safe: column] else { return }
            if case .pushTurn = input { adjust(p.id, by: d * 10) } else { adjust(p.id, by: d) }
            let count = pageCount(block)
            if page >= count { screen = .edit(block: block, page: count - 1, fromMenu: fromMenu) }
        case .press(.exit):
            if let index = fromMenu { screen = .menu(index) } else { screen = .play }
        case .write: screen = .write(destination: firstWritable, name: buffer.name)
        default: break
        }
    }

    private static var userSlots: [String] { VE22Catalog.slots.filter { $0.hasPrefix("U") } }

    private func moved(_ slot: String, _ d: Int, in list: [String]) -> String {
        let i = list.firstIndex(of: slot) ?? 0
        return list[((i + d) % list.count + list.count) % list.count]
    }

    private mutating func writeScreen(_ input: VE22Input, _ destination: String, _ name: String) {
        switch input {
        case .turn(.memory, let d), .turn(.harmony, let d): screen = .write(destination: moved(destination, d, in: Self.userSlots), name: name)
        case .pushTurn(.memory, let d), .pushTurn(.harmony, let d): screen = .write(destination: moved(destination, d * 10, in: Self.userSlots), name: name)
        case .push(.memory):
            if write(to: destination, name: name) { screen = .play }
        case .press(.exit): screen = .play
        default: break
        }
    }

    /// Sets the name typed for the WRITE screen.
    mutating func setWriteName(_ name: String) {
        if case .write(let destination, _) = screen {
            screen = .write(destination: destination, name: String(name.prefix(Self.nameLength)))
        }
    }

    private mutating func orderScreen(_ input: VE22Input, _ destination: String) {
        switch input {
        case .turn(.harmony, let d), .turn(.memory, let d): screen = .order(destination: moved(destination, d, in: Self.userSlots))
        case .pushTurn(.harmony, let d): screen = .order(destination: moved(destination, d * 10, in: Self.userSlots))
        case .push(.memory):
            if exchange(firstWritable, destination) { select(destination); screen = .play }
        case .press(.exit): screen = .menu(7)
        default: break
        }
    }

    private mutating func initializeScreen(_ input: VE22Input, _ target: String, _ confirm: Bool) {
        switch input {
        case .turn(.harmony, let d), .turn(.memory, let d):
            if !confirm { screen = .initialize(target: moved(target, d, in: Self.userSlots), confirm: false) }
        case .push(.memory):
            if confirm { initialize(target); screen = .play } else { screen = .initialize(target: target, confirm: true) }
        case .press(.exit): screen = confirm ? .initialize(target: target, confirm: false) : .menu(8)
        default: break
        }
    }

    private mutating func factoryResetScreen(_ input: VE22Input, _ from: String, _ to: String, _ confirm: Bool) {
        switch input {
        case .turn(.harmony, let d) where !confirm:
            screen = .factoryReset(from: moved(from, d, in: Self.userSlots), to: to, confirm: false)
        case .turn(.effect, let d) where !confirm:
            screen = .factoryReset(from: from, to: moved(to, d, in: Self.userSlots), confirm: false)
        case .push(.memory):
            if confirm { factoryReset(from: from, to: to); screen = .play } else { screen = .factoryReset(from: from, to: to, confirm: true) }
        case .press(.exit): screen = confirm ? .factoryReset(from: from, to: to, confirm: false) : .menu(20)
        default: break
        }
    }

    // MARK: Footswitches

    private mutating func footDown(_ f: VE22Footswitch, now: Double) {
        if mode == .memory {
            if f == .harmony {
                if !applyAssigns("MEM.HRM", down: true) { pedalFunction("MEMORY PEDAL/FUNCTION", "MEMORY PEDAL/MODE", down: true, now: now) }
            }
        } else {
            let source = ["harmony": "MAN.HRM", "effect": "MAN.EFX", "echo": "MAN.ECHO"][f.rawValue]!
            if loop != .off && f == .echo { return }
            if !applyAssigns(source, down: true) {
                let name = f.rawValue.uppercased()
                pedalFunction("MANUAL PEDAL/\(name) FUNCTION", "MANUAL PEDAL/\(name) MODE", down: true, now: now)
            }
        }
    }

    private mutating func footUp(_ f: VE22Footswitch, held: Double, now: Double) {
        if f == .effect && held >= Self.holdTime {
            loop = loop == .off ? .ready : .off
            message = loop == .off ? "LOOP OFF" : "LOOP"
            return
        }
        if f == .echo && loop != .off {
            if held >= Self.holdTime { loop = .ready; loopLength = 0; message = "LOOP CLEAR" } else { loopControl(now: now) }
            return
        }
        if mode == .memory {
            switch f {
            case .harmony:
                if !applyAssigns("MEM.HRM", down: false) { pedalFunction("MEMORY PEDAL/FUNCTION", "MEMORY PEDAL/MODE", down: false, now: now) }
            case .effect: step(-1)
            case .echo: step(1)
            }
        } else {
            let source = ["harmony": "MAN.HRM", "effect": "MAN.EFX", "echo": "MAN.ECHO"][f.rawValue]!
            if !applyAssigns(source, down: false) {
                let name = f.rawValue.uppercased()
                pedalFunction("MANUAL PEDAL/\(name) FUNCTION", "MANUAL PEDAL/\(name) MODE", down: false, now: now)
            }
        }
    }

    private mutating func pedalFunction(_ functionId: String, _ modeId: String, down: Bool, now: Double) {
        let function = choice(functionId)
        switch function {
        case "HARMONY", "EFFECT", "ECHO":
            let id = "\(function)/SW"
            if choice(modeId) == "MOMENTARY" { setLive(id, down ? 1 : 0) } else if down { setLive(id, value(id) == 1 ? 0 : 1) }
        case "BPM TAP": if down { tap(now: now) }
        case "MEMORY ↓": if down { step(-1) }
        case "MEMORY ↑": if down { step(1) }
        case "LOOP": if down { loop = loop == .off ? .ready : .off }
        case "LOOP CTL": if down, loop != .off { loopControl(now: now) }
        default: break
        }
    }

    private mutating func ctl(_ n: Int, down: Bool, now: Double) {
        if applyAssigns("CTL \(n)", down: down) { return }
        pedalFunction("CTL 1,2/EXP/CTL \(n) FUNCTION", "CTL 1,2/EXP/CTL \(n) MODE", down: down, now: now)
    }

    mutating func tap(now: Double) {
        taps = taps.filter { now - $0 < 2.5 } + [now]
        guard taps.count >= 2 else { return }
        let intervals = zip(taps.dropFirst(), taps).map { $0 - $1 }
        let average = intervals.reduce(0, +) / Double(intervals.count)
        setLive("MEMORY SETTING/BPM", Int((60 / average).rounded()))
        message = "BPM \(bpm)"
    }

    private mutating func loopControl(now: Double) {
        switch loop {
        case .off: return
        case .ready:
            loop = .recording
            loopStarted = now
        case .stopped where loopLength == 0:
            loop = .recording
            loopStarted = now
        case .recording:
            loopLength = min(Self.loopLimit, now - loopStarted)
            loop = .playing
        case .playing: loop = .overdubbing
        case .overdubbing, .stopped: loop = .playing
        }
        message = "LOOP \(loop.rawValue.uppercased())"
    }

    /// Ends recording automatically at the 37-second limit.
    mutating func tick(now: Double) {
        if loop == .recording && now - loopStarted >= Self.loopLimit {
            loopLength = Self.loopLimit
            loop = .playing
            message = "LOOP FULL"
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: Signal flow and custom presets

struct VE22FlowBlock: Equatable {
    var name: String
    var on: Bool
    var detail: String
}

extension VE22Device {
    /// The signal path of the edit buffer, in the order the Reference Manual
    /// gives: MIC → DYNAMICS (with EQ) → HARMONY → EFFECT → memory VOLUME →
    /// ECHO → OUT LEVEL → OUTPUT. USB audio from the computer joins at the
    /// last stage (MIX IN). USB INPUT feeds the effects in VENDOR mode.
    var signalFlow: [VE22FlowBlock] {
        var blocks: [VE22FlowBlock] = []
        blocks.append(VE22FlowBlock(name: "MIC", on: true, detail: "GAIN \(choice("MIC/GAIN")) • LOW CUT \(choice("MIC/LOW CUT"))"))
        let dynamics = ["ENHANCE", "COMP", "DE-ESSER", "NS"].filter { value("DYNAMICS/\($0)") > 0 }
            .map { "\($0) \(value("DYNAMICS/\($0)"))" }
        let eq = ["EQ LEVEL", "LOW GAIN", "MID GAIN", "HIGH GAIN"].contains { value("DYNAMICS/\($0)") != 0 }
        blocks.append(VE22FlowBlock(name: "DYNAMICS", on: value("DYNAMICS/SW") == 1,
                                    detail: (dynamics + (eq ? ["EQ"] : [])).joined(separator: " • ").ifEmpty("No processing set")))
        blocks.append(VE22FlowBlock(name: "HARMONY", on: value("HARMONY/SW") == 1,
                                    detail: "\(choice("HARMONY/TYPE")) • KEY \(choice("HARMONY/KEY")) • E.LEVEL \(value("HARMONY/E.LEVEL"))"))
        let effectType = choice("EFFECT/TYPE")
        let effectMain = VE22Catalog.playParameter(block: "EFFECT", type: effectType)
        blocks.append(VE22FlowBlock(name: "EFFECT", on: value("EFFECT/SW") == 1,
                                    detail: "\(effectType) • \(VE22Catalog.byId[effectMain]?.label ?? "") \(text(effectMain))"))
        blocks.append(VE22FlowBlock(name: "VOLUME", on: true, detail: "\(liveVolume)"))
        blocks.append(VE22FlowBlock(name: "ECHO", on: value("ECHO/SW") == 1,
                                    detail: "\(choice("ECHO/TYPE")) • LEVEL \(value("ECHO/LEVEL")) • MASTER \(value("ECHO/MST LEVEL"))"))
        blocks.append(VE22FlowBlock(name: "OUT LEVEL", on: true, detail: "\(value("MEMORY SETTING/OUT LEVEL"))"))
        blocks.append(VE22FlowBlock(name: "OUTPUT", on: !bypass,
                                    detail: "\(choice("OUTPUT/MODE")) • MASTER \(value("OUTPUT/MST LEVEL"))\(bypass ? " • BYPASS" : "")"))
        return blocks
    }

    /// Starts a new preset from initial settings in the edit buffer.
    mutating func newPreset(name: String = "NEW PRESET") {
        buffer = VE22Patch(name: name, values: [:], origin: .user)
        edited = true
        screen = .play
    }

    /// Steps to enter the edit buffer on the pedal by hand and write it to
    /// a memory. Lists each block's switch and type, and every setting that
    /// differs from its initial value.
    func dialInSheet(writeTo slot: String) -> [String] {
        var lines = ["On the pedal, select any memory. Changes stay temporary until you write them."]
        for block in ["DYNAMICS", "HARMONY", "EFFECT", "ECHO", "MEMORY SETTING", "MEMORY PEDAL", "MANUAL PEDAL", "CTL 1,2/EXP"] {
            let settings = visible(in: block).filter { p in
                p.scope != .system && (p.label == "SW" || p.label == "TYPE" || value(p.id) != p.initial)
            }
            guard !settings.isEmpty else { continue }
            let list = settings.map { "\($0.label) \(text($0.id))" }.joined(separator: ", ")
            let hint = ["HARMONY", "EFFECT", "ECHO"].contains(block) ? " (push the knob for on/off, push and turn it for TYPE)" : ""
            lines.append("MENU → \(block): \(list)\(hint)")
        }
        for n in 1...8 where choice(VE22Catalog.assignId(n, "SW")) == "ON" {
            let parts = ["SOURCE", "CATEGORY", "TARGET", "MODE", "MIN", "MAX"].map { "\($0) \(text(VE22Catalog.assignId(n, $0)))" }
            lines.append("MENU → ASSIGN \(n): SW ON, \(parts.joined(separator: ", "))")
        }
        lines.append("Press EXIT and MENU together (WRITE). Turn MEMORY to \(slot), enter the name \"\(buffer.name)\", then press MEMORY to write.")
        return lines
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
