import AppKit
import SwiftUI
import AVFoundation

// Aux sends (Dec 5, 2026), like a console's monitor auxes: the processed vocal is sent to two aux buses
// (Aux 1 a reverb, Aux 2 a delay by default), each with its own effects (the built-in one and/or plug-ins),
// and their returns are mixed into what you hear. Monitor only: the auxes are added after the recorder's and
// Send to DAW's taps, so they're never on a recording or in what the DAW records. Plug-ins on an aux should be
// set 100 % wet (the dry vocal is already in the mix).

final class AuxBus: ObservableObject, Identifiable {
    enum BuiltIn: String, Codable, CaseIterable { case reverb = "Reverb", delay = "Delay", none = "None" }

    struct Saved: Codable {
        var name: String, send: Float, level: Float, muted: Bool, builtIn: BuiltIn, items: [VE22ChainItem]
    }

    let id: Int
    @Published var name: String { didSet { AuxRack.shared.save() } }
    /// How much of the vocal goes to the aux (0…1, shown in dB).
    @Published var send: Float { didSet { params[0] = send; AuxRack.shared.save() } }
    /// How loud the aux comes back in your headphones (0…1.4).
    @Published var level: Float { didSet { params[1] = level; AuxRack.shared.save() } }
    @Published var muted: Bool { didSet { params[2] = muted ? 0 : 1; AuxRack.shared.save() } }
    @Published var builtIn: BuiltIn { didSet { params[3] = Float(BuiltIn.allCases.firstIndex(of: builtIn) ?? 2); AuxRack.shared.save() } }
    @Published private(set) var items: [VE22ChainItem]
    @Published private(set) var problems: [String] = []

    /// Audio thread reads: [0] send, [1] level, [2] on, [3] built-in (0 reverb, 1 delay, 2 none), [4] running.
    let params = UnsafeMutablePointer<Float>.allocate(capacity: 5)
    /// The return's peak since the meter last read it (audio thread writes).
    let peak: UnsafeMutablePointer<Float> = { let p = UnsafeMutablePointer<Float>.allocate(capacity: 1); p.initialize(to: 0); return p }()
    private(set) var chain: PluginChain?
    private var reverb: Reverb?
    private var delayL = DelayLine(maxSamples: 1), delayR = DelayLine(maxSamples: 1)
    private var delaySamples: Float = 0
    private let sl = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    private let sr = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    private var rate = 0.0
    private var generation = 0

    init(id: Int, saved: Saved) {
        self.id = id
        name = saved.name; send = saved.send; level = saved.level; muted = saved.muted
        builtIn = saved.builtIn; items = saved.items
        params[0] = send; params[1] = level; params[2] = muted ? 0 : 1
        params[3] = Float(BuiltIn.allCases.firstIndex(of: builtIn) ?? 2); params[4] = 0
    }

    var saved: Saved { Saved(name: name, send: send, level: level, muted: muted, builtIn: builtIn, items: items) }

    // MARK: Audio thread

    /// Adds this aux's return to `l`/`r` (the vocal sent to it is taken from `l`/`r` as they are).
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int) {
        let s = params[0], g = params[1]
        guard params[4] > 0.5, params[2] > 0.5, s > 0.0001, g > 0.0001, n <= 8192 else { return }
        for i in 0..<n { sl[i] = l[i] * s; sr[i] = r[i] * s }
        switch Int(params[3]) {
        case 0:
            if let rv = reverb { for i in 0..<n { let (a, b) = rv.process(0.5 * (sl[i] + sr[i])); sl[i] = a; sr[i] = b } }
        case 1:
            let d = delaySamples, fb: Float = 0.35
            for i in 0..<n {
                let a = delayL.read(d), b = delayR.read(d)
                delayL.write(sl[i] + b * fb)          // ping-pong: each side feeds the other
                delayR.write(sr[i] + a * fb)
                sl[i] = a; sr[i] = b
            }
        default: break
        }
        chain?.process(left: sl, right: sr, frames: n)
        var pk = peak.pointee
        for i in 0..<n {
            let a = sl[i] * g, b = sr[i] * g
            l[i] += a; r[i] += b
            pk = max(pk, abs(a), abs(b))
        }
        peak.pointee = pk
    }

    // MARK: Main thread

    /// The running audio's rate (built again when it changes).
    func start(rate: Double) {
        guard rate != self.rate || params[4] < 0.5 else { return }
        self.rate = rate
        rebuild()
    }

    func add(_ plugin: VE22Plugin) {
        items.append(VE22ChainItem(plugin: plugin, position: .after))
        AuxRack.shared.save()
        rebuild(open: items.last?.id)
    }

    func remove(_ id: UUID) {
        PluginWindows.close(id)
        items.removeAll { $0.id == id }
        AuxRack.shared.save()
        rebuild()
    }

    func open(_ id: UUID) {
        if let slot = chain?.slot(for: id) { PluginWindows.show(slot); return }
        if let item = items.first(where: { $0.id == id }) { PluginWindows.present(item) { _ in } }
    }

    /// Keeps each plug-in's settings (saved with the auxes).
    func captureStates() {
        guard let c = chain else { return }
        for i in items.indices {
            if let st = c.slot(for: items[i].id)?.unit.fullState,
               let data = try? PropertyListSerialization.data(fromPropertyList: st, format: .binary, options: 0) { items[i].state = data }
        }
    }

    private func rebuild(open: UUID? = nil) {
        guard rate > 0 else { return }
        generation += 1
        let gen = generation
        // The audio thread stops using this aux before its parts are replaced.
        params[4] = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self = self, gen == self.generation else { return }
            let rv = Reverb(sampleRate: self.rate)
            rv.configure(rt60: 2.2, size: 0.8, density: 0.7)
            self.reverb = rv
            let max = Int(self.rate * 1.2)
            self.delayL = DelayLine(maxSamples: max); self.delayR = DelayLine(maxSamples: max)
            self.delaySamples = Float(self.rate * 0.32)
            let hosted = self.items.filter { !$0.bypassed }
            guard !hosted.isEmpty else { self.chain = nil; self.problems = []; self.params[4] = 1; return }
            PluginChain.make(hosted, sampleRate: self.rate) { chain, problems in
                DispatchQueue.main.async {
                    guard gen == self.generation else { return }
                    self.chain = chain
                    self.problems = problems
                    self.params[4] = 1
                    if let id = open { self.open(id) }
                }
            }
        }
    }
}

final class AuxRack: ObservableObject {
    static let shared = AuxRack()
    let buses: [AuxBus]
    private var loading = true

    private init() {
        var saved = (try? JSONDecoder().decode([AuxBus.Saved].self, from: UserDefaults.standard.data(forKey: "VE22AuxBuses") ?? Data())) ?? []
        if saved.count < 2 {
            // Two auxes to start with: a reverb and a delay, sent at -12 dB.
            saved = [AuxBus.Saved(name: "Aux 1 · Reverb", send: 0.25, level: 1, muted: false, builtIn: .reverb, items: []),
                     AuxBus.Saved(name: "Aux 2 · Delay", send: 0.0, level: 1, muted: false, builtIn: .delay, items: [])]
        }
        buses = saved.enumerated().map { AuxBus(id: $0.offset, saved: $0.element) }
        loading = false
    }

    func save() {
        guard !loading, !Studio.silentTests else { return }
        if let d = try? JSONEncoder().encode(buses.map { $0.saved }) { UserDefaults.standard.set(d, forKey: "VE22AuxBuses") }
    }

    /// Audio thread, right after the recorder's processed tap.
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int) {
        for b in buses { b.process(l, r, n) }
    }

    func start(rate: Double) {
        DispatchQueue.main.async { for b in self.buses { b.start(rate: rate) } }
    }

    func captureStates() { for b in buses { b.captureStates() }; save() }

    /// Whether this plug-in id belongs to an aux (its window closing saves the auxes).
    func owns(_ id: UUID) -> Bool { buses.contains { $0.items.contains { $0.id == id } } }
}

// MARK: - Panel

struct AuxPanel: View {
    @ObservedObject var m: Studio
    let rack = AuxRack.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("AUX SENDS").font(.system(size: 11, weight: .heavy)).foregroundColor(Face.ink)
                Spacer()
                Text("monitor only").font(.system(size: 10, weight: .semibold)).foregroundColor(Face.dim)
            }
            ForEach(rack.buses) { bus in AuxStrip(m: m, bus: bus) }
            Text("Heard in your headphones only: never recorded, never sent to the DAW. Set plug-ins on an aux to 100 % wet.")
                .font(.system(size: 10)).foregroundColor(Face.dim).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Face.plate))
    }
}

struct AuxStrip: View {
    @ObservedObject var m: Studio
    @ObservedObject var bus: AuxBus
    @State private var picking = false

    private func db(_ v: Float) -> String { v < 0.001 ? "-∞" : String(format: "%+.0f dB", 20 * log10(v)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(bus.name).font(.system(size: 12, weight: .bold)).foregroundColor(.white).lineLimit(1)
                Spacer(minLength: 0)
                Picker("", selection: $bus.builtIn) {
                    ForEach(AuxBus.BuiltIn.allCases, id: \.self) { Text($0 == .none ? "No built-in" : "Built-in \($0.rawValue.lowercased())").tag($0) }
                }
                .labelsHidden().frame(width: 130).help("The app's own effect on this aux (plug-ins below run after it)")
                Button(action: { bus.muted.toggle() }) {
                    Text("M").font(.system(size: 11, weight: .black)).frame(width: 22, height: 20)
                        .foregroundColor(bus.muted ? .black : Face.ink)
                        .background(RoundedRectangle(cornerRadius: 4).fill(bus.muted ? Color.yellow : Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain).help(bus.muted ? "Unmute this aux" : "Mute this aux")
            }
            row("Send", value: $bus.send, range: 0...1)
            row("Return", value: $bus.level, range: 0...1.4)
            ForEach(bus.items) { item in
                HStack(spacing: 6) {
                    Button(action: { bus.open(item.id) }) {
                        HStack(spacing: 5) {
                            PluginIcon(plugin: item.plugin, size: 14)
                            Text(item.plugin.name).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                        }
                        .foregroundColor(.white)
                    }
                    .buttonStyle(.plain).help("Open \(item.plugin.name)")
                    Spacer(minLength: 0)
                    Button(action: { bus.remove(item.id) }) { Image(systemName: "xmark.circle") }
                        .buttonStyle(.plain).foregroundColor(Face.dim).help("Take it off this aux")
                }
            }
            ForEach(bus.problems, id: \.self) { Text($0).font(.system(size: 10)).foregroundColor(.orange) }
            Button(action: { picking = true }) {
                Label("Plug-in", systemImage: "plus").font(.system(size: 11, weight: .semibold)).foregroundColor(Face.ink)
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $picking) { AuxPluginPicker(m: m, bus: bus, done: { picking = false }) }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.04)))
    }

    private func row(_ title: String, value: Binding<Float>, range: ClosedRange<Float>) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 10, weight: .semibold)).foregroundColor(Face.ink).frame(width: 44, alignment: .leading)
            Slider(value: value, in: range).controlSize(.small)
            Text(db(value.wrappedValue)).font(.system(size: 10).monospacedDigit()).foregroundColor(Face.ink).frame(width: 46, alignment: .trailing)
        }
    }
}

/// Choosing a plug-in for an aux: reverbs and delays first, search for anything else.
struct AuxPluginPicker: View {
    @ObservedObject var m: Studio
    let bus: AuxBus
    let done: () -> Void
    @State private var query = ""

    private var shown: [VE22Plugin] {
        let all = m.pickablePlugins
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { return Array(all.filter { "\($0.name) \($0.vendor) \($0.category)".localizedCaseInsensitiveContains(q) }.prefix(200)) }
        let space = ["reverb", "verb", "delay", "echo", "room", "plate", "hall", "chamber", "space", "doubler"]
        return Array(all.filter { p in space.contains { "\(p.name) \(p.category)".lowercased().contains($0) } }.prefix(200))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add a plug-in to \(bus.name)").font(.headline)
            TextField("Search all plug-ins", text: $query).textFieldStyle(.roundedBorder)
            List(shown) { p in
                Button(action: { bus.add(p); done() }) {
                    HStack {
                        PluginIcon(plugin: p, size: 16)
                        Text(p.name)
                        Text(p.vendor).foregroundColor(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
            .frame(minHeight: 320)
            HStack { Spacer(); Button("Cancel", action: done) }
        }
        .padding(14)
        .frame(width: 420, height: 460)
    }
}

// MARK: - --auxtest

extension AuxRack {
    /// The built-in reverb and delay auxes on a click, as the audio thread runs them: Aux 1 at its send returns a
    /// reverb tail, Aux 2 a delayed repeat, a muted or zero-send aux adds nothing, and the input is otherwise
    /// untouched (the dry vocal passes as it was). Nothing is saved.
    static func selfTest() {
        NSApp.setActivationPolicy(.prohibited)
        var failures = 0
        func say(_ check: String, _ pass: Bool, _ detail: String) {
            if !pass { failures += 1 }
            print("{\"check\": \"\(check)\", \"pass\": \(pass), \"detail\": \"\(detail)\"}")
            fflush(stdout)
        }
        let rack = AuxRack.shared
        let rate = 48000.0, block = 256
        for b in rack.buses { b.start(rate: rate) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            let r1 = rack.buses[0], r2 = rack.buses[1]
            func run(_ seconds: Double) -> (head: Float, tail: Float, at: Int) {
                let l = UnsafeMutablePointer<Float>.allocate(capacity: block), r = UnsafeMutablePointer<Float>.allocate(capacity: block)
                defer { l.deallocate(); r.deallocate() }
                var head: Float = 0, tail: Float = 0, at = -1
                let blocks = Int(seconds * rate) / block
                for b in 0..<blocks {
                    for i in 0..<block { l[i] = b == 0 && i == 0 ? 1 : 0; r[i] = l[i] }
                    rack.process(l, r, block)
                    for i in 0..<block {
                        let v = max(abs(l[i]), abs(r[i])), k = b * block + i
                        if k == 0 { head = l[i] } else if v > tail { tail = v; at = k }
                    }
                }
                return (head, tail, at)
            }
            // Aux 1 reverb only.
            r1.send = 0.5; r1.muted = false; r1.builtIn = .reverb; r2.send = 0
            let rv = run(1.0)
            say("Aux 1 (built-in reverb) returns a tail after the vocal", rv.tail > 0.001 && rv.at > 100,
                "the click passes at \(rv.head), loudest return \(rv.tail) at \(rv.at) samples")
            say("the dry vocal passes through the auxes unchanged", abs(rv.head - 1) < 0.02, "click level after the auxes \(rv.head)")
            // Aux 2 delay only: the first repeat at about 320 ms.
            r1.send = 0; r2.send = 0.5; r2.muted = false; r2.builtIn = .delay
            let dl = run(0.6)
            say("Aux 2 (built-in delay) repeats the vocal about 320 ms later", abs(Double(dl.at) / rate - 0.32) < 0.01 && dl.tail > 0.2,
                "repeat \(dl.tail) at \(String(format: "%.0f", Double(dl.at) / rate * 1000)) ms")
            // Muted.
            r2.muted = true
            let muted = run(0.6)
            say("a muted aux adds nothing", muted.tail < 0.0001, "loudest after the click \(muted.tail)")
            print("{\"done\": true, \"failures\": \(failures)}"); fflush(stdout)
            exit(failures == 0 ? 0 : 1)
        }
    }
}


// MARK: - Console return strip

/// One aux on the console: its effect (built-in and plug-ins), mute, and the return fader with a meter.
struct AuxReturnStrip: View {
    @ObservedObject var m: Studio
    @ObservedObject var bus: AuxBus
    @State private var picking = false

    var body: some View {
        VStack(spacing: 6) {
            Text("AUX \(bus.id + 1)").font(.system(size: 10, weight: .heavy)).foregroundColor(.white)
            Menu {
                Picker("Built-in", selection: $bus.builtIn) {
                    ForEach(AuxBus.BuiltIn.allCases, id: \.self) { Text($0 == .none ? "No built-in effect" : "Built-in \($0.rawValue.lowercased())").tag($0) }
                }
                Divider()
                ForEach(bus.items) { item in
                    Menu(item.plugin.name) {
                        Button("Open") { bus.open(item.id) }
                        Button("Remove") { bus.remove(item.id) }
                    }
                }
                Button("Add a plug-in…") { picking = true }
            } label: {
                Text(effectName).font(.system(size: 9, weight: .semibold)).lineLimit(1)
            }
            .menuStyle(.borderlessButton).frame(width: 78)
            .help("This aux's effect: the built-in \(bus.builtIn.rawValue.lowercased()) and any plug-ins (set plug-ins 100 % wet)")
            Button(action: { bus.muted.toggle() }) {
                Text("MUTE").font(.system(size: 9, weight: .black)).frame(width: 44, height: 20)
                    .foregroundColor(bus.muted ? .black : Face.ink)
                    .background(RoundedRectangle(cornerRadius: 4).fill(bus.muted ? Color.yellow : Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain).help(bus.muted ? "Unmute this aux" : "Mute this aux in your headphones")
            ConsoleFader(gain: $bus.level, height: 140, meter: bus.peak, tint: Color(red: 0.3, green: 0.8, blue: 1))
            Text(ConsoleLaw.label(bus.level) + " dB").font(.system(size: 9).monospacedDigit()).foregroundColor(Face.ink)
            Text("MONITOR").font(.system(size: 8, weight: .bold)).foregroundColor(Face.dim)
            ForEach(bus.problems, id: \.self) { Text($0).font(.system(size: 8)).foregroundColor(.orange).lineLimit(2) }
        }
        .padding(6)
        .frame(minWidth: 86)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
        .sheet(isPresented: $picking) { AuxPluginPicker(m: m, bus: bus, done: { picking = false }) }
    }

    private var effectName: String {
        let names = (bus.builtIn == .none ? [] : [bus.builtIn.rawValue]) + bus.items.map { $0.plugin.name }
        return names.isEmpty ? "No effect" : names.joined(separator: " + ")
    }
}
