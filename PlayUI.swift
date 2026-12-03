import SwiftUI
import AppKit
import UniformTypeIdentifiers

// The Play page: a drawn, live pedal with big tiles for the three main
// blocks and a strip of presets. The pedal follows the VE-22's control
// layout with its own look; it is not a picture of the product.

enum Theme {
    static let body = LinearGradient(colors: [Color(red: 0.20, green: 0.20, blue: 0.23), Color(red: 0.09, green: 0.09, blue: 0.11)],
                                     startPoint: .top, endPoint: .bottom)
    static let panel = LinearGradient(colors: [Color(red: 0.27, green: 0.27, blue: 0.31), Color(red: 0.17, green: 0.17, blue: 0.20)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing)
    static let accent = Color(red: 0.95, green: 0.27, blue: 0.33)
    static let glow = Color(red: 0.36, green: 0.86, blue: 1.0)
    static let label = Color.white.opacity(0.75)
}

struct Card: ViewModifier {
    var highlighted = false
    func body(content: Content) -> some View {
        content
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 18).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(highlighted ? Theme.accent : Color.secondary.opacity(0.15), lineWidth: highlighted ? 2 : 1))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
    }
}

extension View {
    func card(highlighted: Bool = false) -> some View { modifier(Card(highlighted: highlighted)) }
}

// MARK: - Rendered pedal

struct KnobVisual: View {
    let value: Double
    let label: String
    var accent: Color = Theme.glow

    var body: some View {
        GeometryReader { g in
            let size = min(g.size.width, g.size.height)
            ZStack {
                Circle()
                    .trim(from: 0, to: 0.75)
                    .stroke(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: size * 0.06, lineCap: .round))
                    .rotationEffect(.degrees(135))
                Circle()
                    .trim(from: 0, to: 0.75 * min(1, max(0, value)))
                    .stroke(accent, style: StrokeStyle(lineWidth: size * 0.06, lineCap: .round))
                    .rotationEffect(.degrees(135))
                    .shadow(color: accent.opacity(0.6), radius: 4)
                Circle()
                    .fill(RadialGradient(colors: [Color(white: 0.42), Color(white: 0.12)], center: .topLeading, startRadius: 1, endRadius: size * 0.7))
                    .frame(width: size * 0.72, height: size * 0.72)
                    .shadow(color: .black.opacity(0.6), radius: 4, y: 3)
                Capsule().fill(Color.white)
                    .frame(width: size * 0.05, height: size * 0.2)
                    .offset(y: -size * 0.22)
                    .rotationEffect(.degrees(-135 + 270 * min(1, max(0, value))))
            }
            .frame(width: size, height: size)
            .position(x: g.size.width / 2, y: g.size.height / 2)
        }
    }
}

struct FootswitchVisual: View {
    let lit: Bool
    var color: Color = Theme.glow

    var body: some View {
        GeometryReader { g in
            let size = min(g.size.width, g.size.height)
            ZStack {
                Circle().fill(Color.black.opacity(0.55)).frame(width: size, height: size)
                Circle().stroke(lit ? color : Color.white.opacity(0.18), lineWidth: size * 0.05)
                    .frame(width: size * 0.86, height: size * 0.86)
                    .shadow(color: lit ? color : .clear, radius: lit ? 10 : 0)
                Circle()
                    .fill(RadialGradient(colors: [Color(white: 0.55), Color(white: 0.16)], center: .topLeading, startRadius: 2, endRadius: size * 0.6))
                    .frame(width: size * 0.66, height: size * 0.66)
                    .shadow(color: .black.opacity(0.7), radius: 6, y: 4)
            }
            .frame(width: size, height: size)
            .position(x: g.size.width / 2, y: g.size.height / 2)
        }
    }
}

struct RenderedPedal: View {
    @ObservedObject var m: Studio

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            ZStack {
                surface(w, h)
                screen(w, h)
                knobs(w, h)
                buttons(w, h)
                footswitches(w, h)
                labels(w, h)
            }
        }
        .aspectRatio(1236.0 / 791.0, contentMode: .fit)
    }

    private func normalized(_ id: String) -> Double {
        let r = m.device.range(id)
        guard r.upperBound > r.lowerBound else { return 0 }
        return Double(m.device.value(id) - r.lowerBound) / Double(r.upperBound - r.lowerBound)
    }

    private func knobValue(_ knob: VE22Knob) -> Double {
        let d = m.device
        switch knob {
        case .phones: return Double(d.phones) / 100
        case .memory: return Double(VE22Catalog.slots.firstIndex(of: d.current) ?? 0) / Double(VE22Catalog.slots.count - 1)
        case .harmony: return normalized(VE22Catalog.playParameter(block: "HARMONY", type: d.choice("HARMONY/TYPE")))
        case .effect: return normalized(VE22Catalog.playParameter(block: "EFFECT", type: d.choice("EFFECT/TYPE")))
        case .echo: return normalized(VE22Catalog.playParameter(block: "ECHO", type: d.choice("ECHO/TYPE")))
        }
    }

    private func blockOn(_ block: String) -> Bool { m.device.value("\(block)/SW") == 1 && !m.device.bypass }

    private func surface(_ w: CGFloat, _ h: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: w * 0.035).fill(Theme.body)
                .shadow(color: .black.opacity(0.35), radius: 14, y: 8)
            RoundedRectangle(cornerRadius: w * 0.025).fill(Theme.panel)
                .frame(width: w * 0.95, height: h * 0.5)
                .position(x: w / 2, y: h * 0.28)
            Rectangle().fill(Theme.accent).frame(width: w * 0.95, height: 2).position(x: w / 2, y: h * 0.545)
        }
    }

    private func screen(_ w: CGFloat, _ h: CGFloat) -> some View {
        LCD(device: m.device)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.15)))
            .shadow(color: Theme.glow.opacity(0.25), radius: 10)
            .frame(width: w * 0.27, height: h * 0.32)
            .position(x: w * 0.37, y: h * 0.27)
    }

    private func knob(_ knob: VE22Knob, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, accent: Color = Theme.glow) -> some View {
        ZStack {
            KnobVisual(value: knobValue(knob), label: knob.rawValue, accent: accent)
            KnobHotspot(m: m, knob: knob, outlined: false)
        }
        .frame(width: size, height: size)
        .position(x: x, y: y)
    }

    private func knobs(_ w: CGFloat, _ h: CGFloat) -> some View {
        ZStack {
            knob(.phones, w * 0.13, h * 0.2, w * 0.08, accent: .white)
            knob(.memory, w * 0.6, h * 0.17, w * 0.08, accent: .white)
            knob(.harmony, w * 0.6, h * 0.37, w * 0.1, accent: blockOn("HARMONY") ? Theme.glow : .gray)
            knob(.effect, w * 0.73, h * 0.37, w * 0.1, accent: blockOn("EFFECT") ? Theme.glow : .gray)
            knob(.echo, w * 0.86, h * 0.37, w * 0.1, accent: blockOn("ECHO") ? Theme.glow : .gray)
        }
    }

    private func buttons(_ w: CGFloat, _ h: CGFloat) -> some View {
        ZStack {
            ForEach([("EXIT", VE22Button.exit, CGFloat(0.75)), ("MENU", VE22Button.menu, CGFloat(0.84))], id: \.0) { title, button, x in
                ZStack {
                    Circle().fill(RadialGradient(colors: [Color(white: 0.35), Color(white: 0.08)], center: .topLeading, startRadius: 1, endRadius: w * 0.03))
                        .shadow(color: .black.opacity(0.6), radius: 3, y: 2)
                    PressHotspot(help: title == "EXIT" ? "EXIT • hold to lock" : "MENU • press twice for DYNAMICS", outlined: false) { m.button(button, released: $0) }
                }
                .frame(width: w * 0.04, height: w * 0.04)
                .position(x: w * x, y: h * 0.17)
            }
        }
    }

    private func footswitches(_ w: CGFloat, _ h: CGFloat) -> some View {
        ZStack {
            ForEach(Array(VE22Footswitch.allCases.enumerated()), id: \.offset) { index, f in
                ZStack {
                    FootswitchVisual(lit: footswitchLit(f), color: f == .harmony ? Theme.glow : Theme.accent)
                    FootswitchHotspot(m: m, footswitch: f, lit: false)
                }
                .frame(width: w * 0.16, height: w * 0.16)
                .position(x: w * [0.17, 0.5, 0.83][index], y: h * 0.78)
            }
        }
    }

    private func footswitchLit(_ f: VE22Footswitch) -> Bool {
        let d = m.device
        guard !d.bypass else { return false }
        if d.mode == .manual {
            let function = d.choice("MANUAL PEDAL/\(f.rawValue.uppercased()) FUNCTION")
            return ["HARMONY", "EFFECT", "ECHO"].contains(function) && d.value("\(function)/SW") == 1
        }
        switch f {
        case .harmony:
            let function = d.choice("MEMORY PEDAL/FUNCTION")
            return ["HARMONY", "EFFECT", "ECHO"].contains(function) && d.value("\(function)/SW") == 1
        case .effect: return d.loop != .off
        case .echo: return d.loop == .recording || d.loop == .overdubbing
        }
    }

    private func labels(_ w: CGFloat, _ h: CGFloat) -> some View {
        let small = w * 0.014, big = w * 0.017
        return ZStack {
          ZStack {
            Text("PHONES/LINE").font(.system(size: small, weight: .semibold)).foregroundColor(Theme.label).position(x: w * 0.13, y: h * 0.09)
            Text("MEMORY").font(.system(size: small, weight: .semibold)).foregroundColor(Theme.label).position(x: w * 0.6, y: h * 0.07)
            Text("EXIT").font(.system(size: small, weight: .semibold)).foregroundColor(Theme.label).position(x: w * 0.75, y: h * 0.11)
            Text("MENU").font(.system(size: small, weight: .semibold)).foregroundColor(Theme.label).position(x: w * 0.84, y: h * 0.11)
            Text("HARMONY").font(.system(size: big, weight: .bold)).foregroundColor(.white).position(x: w * 0.6, y: h * 0.48)
            Text("EFFECT").font(.system(size: big, weight: .bold)).foregroundColor(.white).position(x: w * 0.73, y: h * 0.48)
            Text("ECHO").font(.system(size: big, weight: .bold)).foregroundColor(.white).position(x: w * 0.86, y: h * 0.48)
          }
          ZStack {
            Text("HARMONY").font(.system(size: big, weight: .bold)).foregroundColor(.white).position(x: w * 0.17, y: h * 0.61)
            Text("▼  EFFECT  •  LOOP: HOLD").font(.system(size: small, weight: .bold)).foregroundColor(.white).position(x: w * 0.5, y: h * 0.61)
            Text("▲  ECHO").font(.system(size: big, weight: .bold)).foregroundColor(.white).position(x: w * 0.83, y: h * 0.61)
            Text("— BYPASS —").font(.system(size: small)).foregroundColor(Theme.label).position(x: w * 0.335, y: h * 0.78)
            Text("— MEMORY / MANUAL —").font(.system(size: small)).foregroundColor(Theme.label).position(x: w * 0.665, y: h * 0.78)
            Text("VE-22 STUDIO").font(.system(size: w * 0.022, weight: .heavy)).foregroundColor(Theme.accent).position(x: w * 0.13, y: h * 0.42)
          }
        }
    }
}

// MARK: - Play page

struct PlayView: View {
    @ObservedObject var m: Studio
    @State private var dropTargeted = false
    private let meters = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            PresetBrowser(m: m).frame(width: 270)
                .onReceive(meters) { _ in m.updateLevels() }
            VStack(alignment: .leading, spacing: 14) {
                PresetBar(m: m)
                HStack(alignment: .center, spacing: 12) {
                    if m.audioMode == .pedal { LevelMeter(level: m.sourceLevel, label: "IN").frame(height: 300) }
                    RenderedPedal(m: m)
                        .overlay(RoundedRectangle(cornerRadius: 30).stroke(Theme.glow, lineWidth: dropTargeted ? 4 : 0))
                        .onDrop(of: [UTType.plainText], isTargeted: $dropTargeted) { providers in
                            guard let provider = providers.first else { return false }
                            _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                                guard let slot = object as? String, VE22Catalog.slots.contains(slot) else { return }
                                DispatchQueue.main.async { m.device.select(slot); m.scheduleSave() }
                            }
                            return true
                        }
                    LevelMeter(level: m.audioMode == .pedal ? m.returnLevel : m.sourceLevel, label: "OUT").frame(height: 300)
                }
                BlockPanel(m: m)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(m.device.buffer.name).font(.system(size: 26, weight: .bold))
                Text("\(m.device.current)\(m.device.edited ? " • edited" : "") • \(m.appMode == .software ? "Virtual VE-22" : "VE-22 pedal")")
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button(action: { m.device.step(-1); m.scheduleSave() }) { Image(systemName: "chevron.left").font(.title2) }
                .buttonStyle(.borderless).help("Previous preset")
            Button(action: { m.device.step(1); m.scheduleSave() }) { Image(systemName: "chevron.right").font(.title2) }
                .buttonStyle(.borderless).help("Next preset")
            Button(action: { m.toggleAudio() }) {
                Label(m.audioRunning ? "Listening" : "Listen", systemImage: m.audioRunning ? "waveform" : "play.fill")
                    .font(.headline).padding(.horizontal, 16).padding(.vertical, 8)
                    .background(Capsule().fill(m.audioRunning ? Color.green.opacity(0.85) : Theme.accent))
                    .foregroundColor(.white)
            }
            .buttonStyle(.plain)
            .help(m.audioRunning ? m.audioStatus : "Play your mic through the \(m.appMode == .software ? "virtual VE-22" : "pedal")")
        }
    }
}

/// Big switch for one block, with quick controls.
struct BlockTile: View {
    @ObservedObject var m: Studio
    let block: String
    let icon: String
    @State private var showControls = false

    private var on: Bool { m.device.value("\(block)/SW") == 1 }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.title3).foregroundColor(on ? Theme.accent : .secondary).frame(width: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(VE22Names.blocks[block] ?? block).font(.caption).foregroundColor(.secondary)
                Text(VE22Names.type(m.device, block)).font(.headline).lineLimit(1).minimumScaleFactor(0.7)
            }
            Spacer(minLength: 4)
            Button(action: { showControls = true }) { Image(systemName: "slider.horizontal.3") }
                .buttonStyle(.borderless)
                .popover(isPresented: $showControls, arrowEdge: .bottom) { QuickControls(m: m, block: block).frame(width: 360) }
            Toggle("", isOn: Binding(get: { on }, set: { m.setParameter("\(block)/SW", $0 ? 1 : 0) }))
                .toggleStyle(.switch).labelsHidden()
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(on ? Theme.accent : Color.secondary.opacity(0.15), lineWidth: on ? 2 : 1))
        .frame(maxWidth: .infinity)
    }
}

/// The few settings that matter most for a block.
struct QuickControls: View {
    @ObservedObject var m: Studio
    let block: String

    private var types: [String] { VE22Catalog.byId["\(block)/TYPE"]?.choices ?? [] }

    private var sliders: [VE22Parameter] {
        var main = [VE22Catalog.playParameter(block: block, type: m.device.choice("\(block)/TYPE"))]
        if block == "HARMONY" { main = ["HARMONY/E.LEVEL", "HARMONY/D.LEVEL"] }
        if block == "ECHO" { main = ["ECHO/LEVEL", "ECHO/DLY TIME", "ECHO/DLY FDBK", "ECHO/REV TIME"] }
        let visible = Set(m.device.visible(in: block).map { $0.id })
        var result = main.filter { visible.contains($0) }.compactMap { VE22Catalog.byId[$0] }
        for p in m.device.visible(in: block) where result.count < 3 && !result.contains(p) && p.label != "SW" && p.label != "TYPE" && p.choices == nil {
            result.append(p)
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(VE22Names.blocks[block] ?? block).font(.title3.bold())
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 6)], spacing: 6) {
                ForEach(types.indices, id: \.self) { i in
                    Button(action: { m.setParameter("\(block)/TYPE", i) }) {
                        Text(VE22Names.value(types[i], block: block)).font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth: .infinity).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8).fill(m.device.value("\(block)/TYPE") == i ? Theme.accent : Color.secondary.opacity(0.15)))
                            .foregroundColor(m.device.value("\(block)/TYPE") == i ? .white : .primary)
                    }.buttonStyle(.plain)
                }
            }
            if block == "HARMONY" { keyPicker }
            ForEach(sliders) { p in
                VStack(alignment: .leading, spacing: 2) {
                    HStack { Text(VE22Names.label(p)).font(.caption.bold()); Spacer(); Text(VE22Names.display(m.device, p)).font(.caption).monospacedDigit() }
                    let r = m.device.range(p.id)
                    Slider(value: Binding(get: { Double(m.device.value(p.id)) }, set: { m.setParameter(p.id, Int($0.rounded())) }),
                           in: Double(r.lowerBound)...Double(max(r.upperBound, r.lowerBound + 1)))
                }
            }
            Button("More \((VE22Names.blocks[block] ?? block).lowercased()) settings…") { m.page = block }.buttonStyle(.link)
        }
        .padding(16)
    }

    private var keyPicker: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: 4)], spacing: 4) {
            ForEach(VE22Catalog.keys.indices, id: \.self) { i in
                Button(action: { m.setParameter("HARMONY/KEY", i) }) {
                    Text(VE22Catalog.keys[i]).font(.caption2.bold()).frame(maxWidth: .infinity).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(m.device.value("HARMONY/KEY") == i ? Theme.glow.opacity(0.8) : Color.secondary.opacity(0.12)))
                }.buttonStyle(.plain)
            }
        }
    }
}

/// Preset browser in the style of a synth library: search, categories,
/// and a list. Double-click or drag onto the pedal to load.
struct PresetBrowser: View {
    @ObservedObject var m: Studio
    @State private var query = ""
    @State private var category = "All"
    @State private var highlighted: String?

    private static let categories = ["All", "My presets", "HARMONY", "ECHO", "EFFECT", "MUSIC", "SFX", "INSTRUMENT"]

    private var slots: [String] {
        VE22Catalog.slots.filter { slot in
            let patch = m.device.memories[slot]
            let factory = VE22Factory.sound(for: slot)
            switch category {
            case "All": break
            case "My presets": if !(patch?.origin == .user || patch?.origin == .imported || patch?.origin == .pedal) { return false }
            default: if factory?.category != category || patch?.origin != .factory { return false }
            }
            let q = query.trimmingCharacters(in: .whitespaces)
            return q.isEmpty || [slot, patch?.name ?? "", factory?.category ?? ""].contains { $0.localizedCaseInsensitiveContains(q) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                TextField("Search presets", text: $query).textFieldStyle(.plain)
                if !query.isEmpty { Button(action: { query = "" }) { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless) }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12)))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 78), spacing: 4)], spacing: 4) {
                ForEach(Self.categories, id: \.self) { c in
                    Button(action: { category = c }) {
                        Text(c == "All" || c == "My presets" ? c : VE22Names.category(c)).font(.caption.bold()).lineLimit(1)
                            .frame(maxWidth: .infinity).padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 6).fill(category == c ? Theme.accent : Color.secondary.opacity(0.12)))
                            .foregroundColor(category == c ? .white : .primary)
                    }.buttonStyle(.plain)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(slots, id: \.self) { slot in row(slot).id(slot) }
                    }
                }
                .frame(minHeight: 300, maxHeight: 640)
                .onAppear { proxy.scrollTo(m.device.current, anchor: .center) }
            }
            Text("Double-click or drag a preset onto the pedal to load it.").font(.caption2).foregroundColor(.secondary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.15)))
    }

    private func row(_ slot: String) -> some View {
        let loaded = m.device.current == slot
        let lit = loaded || highlighted == slot
        return HStack(spacing: 8) {
            Text(slot).font(.caption.monospaced()).foregroundColor(loaded ? .white.opacity(0.85) : .secondary).frame(width: 30, alignment: .leading)
            Text(m.device.memories[slot]?.name ?? "—").font(.callout).lineLimit(1)
            Spacer()
            if loaded { Image(systemName: "speaker.wave.2.fill").font(.caption) }
        }
        .padding(.vertical, 5).padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 6).fill(loaded ? Theme.accent : (lit ? Theme.accent.opacity(0.15) : Color.clear)))
        .foregroundColor(loaded ? .white : .primary)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { m.device.select(slot); m.scheduleSave() }
        .onTapGesture { highlighted = slot }
        .onDrag { NSItemProvider(object: slot as NSString) }
    }
}

// MARK: - Plug-in style controls

/// A knob with a value arc, label above and value below. Drag up or down to
/// turn it; double-click to return to its starting value.
struct ValueKnob: View {
    @ObservedObject var m: Studio
    let parameter: VE22Parameter
    var size: CGFloat = 64
    @State private var dragStart: Int?

    var body: some View {
        let range = m.device.range(parameter.id)
        let value = m.device.value(parameter.id)
        let span = max(1, range.upperBound - range.lowerBound)
        let fraction = Double(value - range.lowerBound) / Double(span)
        return VStack(spacing: 6) {
            Text(VE22Names.label(parameter)).font(.caption).foregroundColor(.secondary).lineLimit(1)
            KnobVisual(value: fraction, label: parameter.label, accent: Theme.glow)
                .frame(width: size, height: size)
                .contentShape(Circle())
                .gesture(DragGesture(minimumDistance: 1)
                    .onChanged { g in
                        if dragStart == nil { dragStart = value }
                        let delta = Int((-g.translation.height / 150 * Double(span)).rounded())
                        m.setParameter(parameter.id, min(range.upperBound, max(range.lowerBound, (dragStart ?? value) + delta)))
                    }
                    .onEnded { _ in dragStart = nil })
                .onTapGesture(count: 2) { m.setParameter(parameter.id, parameter.initial) }
                .help("Drag up or down to change • double-click to reset")
            Text(VE22Names.display(m.device, parameter)).font(.callout.bold()).foregroundColor(Theme.glow).monospacedDigit().lineLimit(1)
        }
        .frame(width: max(size + 30, 92))
    }
}

/// Segmented level meter with a green target zone, red at the top, and a
/// peak readout that resets when clicked.
struct LevelMeter: View {
    let level: Float
    let label: String
    @State private var peak: Float = 0

    private static let segments = 24
    /// Segment i lights at this level (0 dB at the top, -48 dB at the bottom).
    private func threshold(_ i: Int) -> Float { pow(10, (-48 + 48 * Float(Self.segments - 1 - i) / Float(Self.segments - 1)) / 20) }
    private func color(_ i: Int) -> Color {
        let db = -48 + 48 * Float(Self.segments - 1 - i) / Float(Self.segments - 1)
        if db > -3 { return .red }
        if db >= -18 { return .green }
        return Theme.glow
    }

    var body: some View {
        VStack(spacing: 6) {
            Text(label).font(.caption2.bold()).foregroundColor(.secondary)
            GeometryReader { g in
                VStack(spacing: 2) {
                    ForEach(0..<Self.segments, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(level >= threshold(i) ? color(i) : color(i).opacity(0.12))
                            .frame(height: max(2, g.size.height / CGFloat(Self.segments) - 2))
                    }
                }
            }
            .frame(width: 12)
            Button(action: { peak = 0 }) {
                Text(peak > 0.00001 ? String(format: "%.0f", 20 * log10(peak)) : "–∞").font(.caption2.monospacedDigit())
                    .foregroundColor(peak >= 1 ? .red : .secondary)
            }
            .buttonStyle(.plain).help("Peak level in dB. Click to reset. Aim for the green zone.")
        }
        .frame(width: 36)
        .onChange(of: level) { value in if value > peak { peak = value } }
    }
}

/// Tabs for Harmony, Effect and Echo with that block's type and knobs.
struct BlockPanel: View {
    @ObservedObject var m: Studio
    @State private var block = "HARMONY"
    private static let order = [("DYNAMICS", "speedometer"), ("HARMONY", "person.3.fill"), ("EFFECT", "wand.and.stars"), ("ECHO", "dot.radiowaves.right")]

    private var knobs: [VE22Parameter] {
        m.device.visible(in: block).filter { $0.label != "SW" && $0.label != "TYPE" && $0.choices == nil && !$0.label.contains("PAN") }
            .prefix(block == "DYNAMICS" ? 9 : 6).map { $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ForEach(Self.order, id: \.0) { b, icon in
                    tab(b, icon)
                    if b != "ECHO" { Image(systemName: "chevron.right").font(.caption2).foregroundColor(.secondary) }
                }
                Spacer()
                if let types = VE22Catalog.byId["\(block)/TYPE"]?.choices {
                    Picker("", selection: Binding(get: { m.device.value("\(block)/TYPE") }, set: { m.setParameter("\(block)/TYPE", $0) })) {
                        ForEach(types.indices, id: \.self) { Text(VE22Names.value(types[$0], block: block)).tag($0) }
                    }
                    .labelsHidden().frame(width: 210)
                }
                if block == "HARMONY" {
                    Picker("", selection: Binding(get: { m.device.value("HARMONY/KEY") }, set: { m.setParameter("HARMONY/KEY", $0) })) {
                        ForEach(VE22Catalog.keys.indices, id: \.self) { Text("Key \(VE22Catalog.keys[$0])").tag($0) }
                    }
                    .labelsHidden().frame(width: 120)
                }
                Button("More…") { m.page = block }.buttonStyle(.link)
            }
            HStack(alignment: .top, spacing: 10) {
                ForEach(knobs) { p in ValueKnob(m: m, parameter: p) }
                Spacer(minLength: 0)
            }
            .opacity(m.device.value("\(block)/SW") == 1 ? 1 : 0.45)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.black.opacity(0.35)))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.08)))
    }

    private func tab(_ b: String, _ icon: String) -> some View {
        let on = m.device.value("\(b)/SW") == 1
        return HStack(spacing: 6) {
            Button(action: { m.setParameter("\(b)/SW", on ? 0 : 1) }) {
                Image(systemName: "power").font(.caption.bold()).foregroundColor(on ? Theme.glow : .secondary)
            }.buttonStyle(.borderless).help(on ? "Turn off" : "Turn on")
            Button(action: { block = b }) {
                HStack(spacing: 5) {
                    Image(systemName: icon)
                    Text(VE22Names.blocks[b] ?? b).font(.callout.bold())
                }
                .foregroundColor(block == b ? .white : .secondary)
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Capsule().fill(block == b ? Theme.accent.opacity(0.85) : Color.white.opacity(0.06)))
    }
}

/// Plug-in style bar: preset arrows and name, A/B, undo/redo, save, listen.
struct PresetBar: View {
    @ObservedObject var m: Studio
    @State private var showSave = false

    var body: some View {
        HStack(spacing: 8) {
            group {
                Button(action: { m.device.step(-1); m.scheduleSave() }) { Image(systemName: "chevron.left") }
                Button(action: { m.device.step(1); m.scheduleSave() }) { Image(systemName: "chevron.right") }
            }
            HStack(spacing: 6) {
                Text(m.device.current).font(.caption.monospaced()).foregroundColor(.secondary)
                Text(m.device.buffer.name).font(.headline).lineLimit(1)
                if m.device.edited { Circle().fill(Color.orange).frame(width: 6, height: 6).help("Changed") }
                Spacer()
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: 360)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.07)))
            group {
                Button(m.showingB ? "B" : "A") { m.toggleCompare() }.help("Compare two versions of this preset")
            }
            group {
                Button(action: { m.undo() }) { Image(systemName: "arrow.uturn.backward") }.disabled(!m.canUndo).help("Undo")
                Button(action: { m.redo() }) { Image(systemName: "arrow.uturn.forward") }.disabled(!m.canRedo).help("Redo")
            }
            group { Button("Save") { showSave = true } }
            Spacer()
            Button(action: { m.toggleAudio() }) {
                Label(m.audioRunning ? "Listening" : "Listen", systemImage: m.audioRunning ? "waveform" : "play.fill")
                    .font(.headline).padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Capsule().fill(m.audioRunning ? Color.green.opacity(0.85) : Theme.accent))
                    .foregroundColor(.white)
            }
            .buttonStyle(.plain)
        }
        .sheet(isPresented: $showSave) { SaveSheet(m: m, isPresented: $showSave) }
    }

    private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 0) { content() }
            .buttonStyle(.borderless)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.07)))
    }
}
