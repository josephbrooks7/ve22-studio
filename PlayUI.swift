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

/// The pedal's play screen: memory badge and number, rainbow rules, the
/// preset name, and the three knob readouts with bars.
struct PedalHomeScreen: View {
    let device: VE22Device

    static let rainbow = LinearGradient(colors: [.red, .purple, .blue, .cyan, .green, .yellow, .orange], startPoint: .leading, endPoint: .trailing)
    /// The backlit panel: cyan and light-blue type on dark blue fading to black.
    static let ink = Color(red: 0.72, green: 0.93, blue: 1.0)
    static let inkOff = Color(red: 0.36, green: 0.52, blue: 0.66)
    static let glass = LinearGradient(colors: [Color(red: 0.03, green: 0.08, blue: 0.20), Color(red: 0.01, green: 0.02, blue: 0.06)],
                                      startPoint: .top, endPoint: .bottom)

    /// The pedal writes harmony intervals as ▲3,▼4.
    static func pedalText(_ text: String) -> String {
        text.replacingOccurrences(of: "↑", with: "▲").replacingOccurrences(of: "↓", with: "▼")
            .replacingOccurrences(of: " ▲", with: ",▲").replacingOccurrences(of: " ▼", with: ",▼")
    }

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            VStack(spacing: h * 0.025) {
                header(h)
                Rectangle().fill(Self.rainbow).frame(height: max(1, h * 0.01))
                Text(Self.pedalText(device.buffer.name))
                    .font(.system(size: h * 0.12, weight: .black))
                    .scaleEffect(x: 1.15, y: 1)
                    .foregroundColor(Self.ink)
                    .multilineTextAlignment(.center)
                    .lineLimit(2).minimumScaleFactor(0.4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Rectangle().fill(Self.rainbow).frame(height: max(1, h * 0.01))
                HStack(spacing: w * 0.035) {
                    column("HARMONY", h)
                    column("EFFECT", h)
                    column("ECHO", h)
                }
                .frame(height: h * 0.3)
            }
            .padding(.horizontal, w * 0.05).padding(.vertical, h * 0.05)
            .frame(width: w, height: h)
            .overlay(message(h), alignment: .bottom)
        }
        .background(Self.glass)
    }

    /// MEMORY or MANUAL, and BYPASS / LOOP when they apply, from the device state.
    private var modeText: String {
        var parts = [device.mode == .memory ? "MEMORY" : "MANUAL"]
        if device.bypass { parts.append("BYPASS") }
        if device.loop != .off { parts.append("LOOP " + device.loop.rawValue.uppercased()) }
        return parts.joined(separator: " · ")
    }

    private func header(_ h: CGFloat) -> some View {
        let user = device.current.hasPrefix("U")
        return HStack(alignment: .bottom, spacing: h * 0.025) {
            Text(user ? "u" : "P").font(.system(size: h * 0.09, weight: .black)).foregroundColor(.white)
                .frame(width: h * 0.12, height: h * 0.12)
                .background(BadgeShape().fill(user ? Color(red: 0.1, green: 0.35, blue: 0.95) : Color(red: 0.92, green: 0.12, blue: 0.12)))
            Text(String(device.current.dropFirst())).font(.system(size: h * 0.26, weight: .black)).foregroundColor(Self.ink)
                .scaleEffect(x: 1.25, y: 1, anchor: .leading)
                .shadow(color: .white.opacity(0.35), radius: h * 0.01)
            if device.edited { Text("*").font(.system(size: h * 0.12, weight: .black)).foregroundColor(Self.ink) }
            Spacer(minLength: 0)
            Text(modeText).font(.system(size: h * 0.06, weight: .heavy)).foregroundColor(device.bypass ? .orange : Color.cyan)
                .lineLimit(1).minimumScaleFactor(0.5)
                .padding(.horizontal, h * 0.02).padding(.vertical, h * 0.006)
                .overlay(RoundedRectangle(cornerRadius: h * 0.01).stroke(Color.cyan.opacity(0.6), lineWidth: 1))
        }
        .frame(height: h * 0.22)
    }

    private func column(_ block: String, _ h: CGFloat) -> some View {
        let type = device.choice("\(block)/TYPE")
        let id = VE22Catalog.playParameter(block: block, type: type)
        let p = VE22Catalog.byId[id]
        let on = device.value("\(block)/SW") == 1
        let r = device.range(id)
        let fraction = r.upperBound > r.lowerBound ? Double(device.value(id) - r.lowerBound) / Double(r.upperBound - r.lowerBound) : 0
        let font = Font.system(size: h * 0.072, weight: .medium)
        return VStack(spacing: 0) {
            Text(Self.pedalText(type)).font(font).lineLimit(1).minimumScaleFactor(0.5)
            Text(Self.shortLabel(p?.label ?? "")).font(font).lineLimit(1).minimumScaleFactor(0.5)
            Text(Self.pedalText(device.text(id))).font(font).lineLimit(1).minimumScaleFactor(0.5)
            GeometryReader { b in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color(red: 0.12, green: 0.2, blue: 0.32))
                    Rectangle().fill(on ? Color.cyan : Self.inkOff).frame(width: b.size.width * CGFloat(fraction))
                }
            }
            .frame(height: h * 0.045)
            .padding(.top, h * 0.01)
        }
        .foregroundColor(on ? Self.ink : Self.inkOff)
        .frame(maxWidth: .infinity)
    }

    /// "C:DEPTH" → "DEPTH", "SLC DEPTH" → "DEPTH"; keeps labels like "V1 DEPTH".
    static func shortLabel(_ label: String) -> String {
        if let colon = label.firstIndex(of: ":") { return String(label[label.index(after: colon)...]) }
        let words = label.split(separator: " ")
        if words.count > 1, ["SLC", "PTC", "VIB", "SDL", "RING", "RADIO", "LOFI"].contains(String(words[0])) {
            return words.dropFirst().joined(separator: " ")
        }
        return label
    }

    @ViewBuilder private func message(_ h: CGFloat) -> some View {
        if !device.message.isEmpty {
            Text(device.message).font(.system(size: h * 0.07, weight: .heavy)).foregroundColor(.black)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Color.white).padding(.bottom, h * 0.03)
        }
    }
}

/// The Pedal page shows the same drawing as the Play page.
struct RenderedPedal: View {
    @ObservedObject var m: Studio

    var body: some View {
        GeometryReader { g in
            let k = g.size.width / Faceplate.width
            Faceplate(m: m).scaleEffect(k, anchor: .topLeading)
                .frame(width: g.size.width, height: Faceplate.height * k, alignment: .topLeading)
        }
        .aspectRatio(Faceplate.width / Faceplate.height, contentMode: .fit)
    }
}

// MARK: - Play page

struct PlayView: View {
    @ObservedObject var m: Studio
    @State private var dropTargeted = false
    private let meters = Timer.publish(every: GraphicsMode.meterInterval, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PresetBar(m: m)
            Color.clear
                .aspectRatio(Faceplate.width / Faceplate.height, contentMode: .fit)
                .frame(maxWidth: Faceplate.width * 1.2)
                .overlay(GeometryReader { g in
                    Faceplate(m: m)
                        .frame(width: Faceplate.width, height: Faceplate.height)
                        .scaleEffect(g.size.width / Faceplate.width)
                        .frame(width: g.size.width, height: g.size.height)
                })
                .overlay(RoundedRectangle(cornerRadius: 22).stroke(Theme.glow, lineWidth: dropTargeted ? 4 : 0))
                .onDrop(of: [UTType.plainText], isTargeted: $dropTargeted) { providers in
                    guard let provider = providers.first else { return false }
                    _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                        guard let slot = object as? String, VE22Catalog.slots.contains(slot) else { return }
                        DispatchQueue.main.async { m.device.select(slot); m.scheduleSave() }
                    }
                    return true
                }
                .frame(maxWidth: .infinity)
        }
        .onReceive(meters) { _ in m.updateLevels() }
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
                Label(m.audioRunning ? "Monitoring on" : "Input monitoring", systemImage: m.audioRunning ? "ear.fill" : "ear")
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
            FaceKnobCap(value: fraction)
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
    /// Width of the lit bar and of the whole meter; `barHeight` nil = as tall as it's given.
    var barWidth: CGFloat = 12
    var width: CGFloat = 36
    var barHeight: CGFloat? = nil
    /// Larger label and peak text, readable from a few feet away (the Output panel).
    var big = false
    @State private var peak: Float = 0

    private static let segments = 24
    /// Segment i lights at this level (0 dB at the top, −60 dB at the bottom, so a quiet mic still shows).
    private static let floorDB: Float = -60
    private func segmentDB(_ i: Int) -> Float { Self.floorDB - Self.floorDB * Float(Self.segments - 1 - i) / Float(Self.segments - 1) }
    private func threshold(_ i: Int) -> Float { pow(10, segmentDB(i) / 20) }
    private func color(_ i: Int) -> Color {
        let db = segmentDB(i)
        if db > -3 { return .red }
        if db >= -18 { return .green }
        return Theme.glow
    }

    var body: some View {
        VStack(spacing: 6) {
            Text(label).font(big ? .system(size: 12, weight: .heavy) : .caption2.bold()).foregroundColor(.secondary)
                .frame(height: big ? 20 : nil)
            GeometryReader { g in
                VStack(spacing: 2) {
                    ForEach(0..<Self.segments, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(level >= threshold(i) ? color(i) : color(i).opacity(0.12))
                            .frame(height: max(2, g.size.height / CGFloat(Self.segments) - 2))
                    }
                }
            }
            .frame(width: barWidth, height: barHeight)
            Button(action: { peak = 0 }) {
                Text(peak > 0.00001 ? String(format: "%.0f", 20 * log10(peak)) : "–∞")
                    .font(big ? .system(size: 12, weight: .bold).monospacedDigit() : .caption2.monospacedDigit())
                    .foregroundColor(peak >= 1 ? .red : .secondary)
                    .frame(height: big ? 16 : nil)
            }
            .buttonStyle(.plain).help("Peak level in dB. Click to reset. Aim for the green zone.")
        }
        .frame(width: width)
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
                Label(m.audioRunning ? "Monitoring on" : "Input monitoring", systemImage: m.audioRunning ? "ear.fill" : "ear")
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

// MARK: - Faceplate
//
// The Play page drawn as one instrument panel: sections around a central
// screen, the way Nexus lays out its synth, in the VE-22's dark body with
// its blocks, knobs, screen and footswitches.

extension VE22Device {
    /// Whether a footswitch's light is on, following the pedal's rules.
    func footswitchLit(_ f: VE22Footswitch) -> Bool {
        guard !bypass else { return false }
        if mode == .manual {
            let function = choice("MANUAL PEDAL/\(f.rawValue.uppercased()) FUNCTION")
            return ["HARMONY", "EFFECT", "ECHO"].contains(function) && value("\(function)/SW") == 1
        }
        switch f {
        case .harmony:
            let function = choice("MEMORY PEDAL/FUNCTION")
            return ["HARMONY", "EFFECT", "ECHO"].contains(function) && value("\(function)/SW") == 1
        case .effect: return loop != .off
        case .echo: return loop == .recording || loop == .overdubbing
        }
    }
}

enum Face {
    static let plate = LinearGradient(colors: [Color(white: 0.19), Color(white: 0.10)], startPoint: .top, endPoint: .bottom)
    static let section = Color.white.opacity(0.035)
    static let ink = Color.white.opacity(0.9)
    static let dim = Color.white.opacity(0.4)
    static let lcd = LinearGradient(colors: [Color(red: 0.70, green: 0.84, blue: 0.96), Color(red: 0.52, green: 0.70, blue: 0.90)],
                                    startPoint: .top, endPoint: .bottom)
    static let lcdInk = Color(red: 0.05, green: 0.12, blue: 0.25)
    static let lcdBar = Color(red: 0.28, green: 0.45, blue: 0.68)
    static let led = Theme.glow
}

/// Section title in a dark tab, with slashes and a rule.
struct FaceHeader: View {
    let title: String
    var more: (() -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 15, weight: .heavy)).foregroundColor(.white)
                .padding(.leading, 10).padding(.trailing, 14).padding(.vertical, 3)
                .background(Color.black.opacity(0.6))
            Text("//").font(.system(size: 15, weight: .heavy)).italic().foregroundColor(Face.dim)
            Rectangle().fill(Color.black.opacity(0.55)).frame(height: 2)
            if let more = more {
                Button(action: more) { Image(systemName: "slider.horizontal.3").foregroundColor(Face.dim) }
                    .buttonStyle(.plain).help("All settings for \(title)")
            }
        }
    }
}

/// Knob with a ring of tick marks that light up to the value.
struct FaceKnobCap: View {
    let value: Double

    var body: some View {
        GeometryReader { g in
            let s = min(g.size.width, g.size.height)
            ZStack {
                ForEach(0..<21, id: \.self) { i in
                    Capsule().fill(Double(i) / 20 <= value + 0.001 ? Face.led : Color.black.opacity(0.65))
                        .frame(width: s * 0.04, height: s * 0.1)
                        .offset(y: -s * 0.45)
                        .rotationEffect(.degrees(-135 + 270 * Double(i) / 20))
                }
                Circle()
                    .fill(RadialGradient(colors: [Color(white: 0.34), Color(white: 0.05)], center: UnitPoint(x: 0.35, y: 0.3),
                                         startRadius: 1, endRadius: s * 0.45))
                    .frame(width: s * 0.72, height: s * 0.72)
                    .shadow(color: .black.opacity(0.7), radius: 4, y: 3)
                Capsule().fill(Color.white)
                    .frame(width: s * 0.05, height: s * 0.2)
                    .offset(y: -s * 0.24)
                    .rotationEffect(.degrees(-135 + 270 * min(1, max(0, value))))
            }
            .frame(width: s, height: s)
            .position(x: g.size.width / 2, y: g.size.height / 2)
        }
    }
}

/// A parameter knob: drag up or down, double-click to reset.
struct FaceKnob: View {
    @ObservedObject var m: Studio
    let parameter: VE22Parameter
    var size: CGFloat = 46
    @State private var dragStart: Int?

    var body: some View {
        let range = m.device.range(parameter.id)
        let value = m.device.value(parameter.id)
        let span = max(1, range.upperBound - range.lowerBound)
        let fraction = Double(value - range.lowerBound) / Double(span)
        return VStack(spacing: 3) {
            FaceKnobCap(value: fraction)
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
                .help("\(VE22Names.label(parameter)) • drag up or down • double-click to reset")
            Text(VE22Names.label(parameter).lowercased()).font(.system(size: 12, weight: .semibold)).foregroundColor(Face.ink)
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(VE22Names.display(m.device, parameter)).font(.system(size: 10, weight: .bold).monospacedDigit())
                .foregroundColor(dragStart == nil ? Face.dim : Face.led).lineLimit(1)
        }
        .frame(width: size + 34)
    }
}

/// Square on/off button with an LED above it.
struct FaceSwitch: View {
    let on: Bool
    let label: String
    let action: () -> Void

    var body: some View {
        VStack(spacing: 5) {
            Circle().fill(on ? Face.led : Color.black.opacity(0.7)).frame(width: 9, height: 9)
                .shadow(color: on ? Face.led : .clear, radius: 5)
            Button(action: action) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(LinearGradient(colors: [Color(white: 0.36), Color(white: 0.17)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 40, height: 40)
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.black.opacity(0.7)))
                    .shadow(color: .black.opacity(0.5), radius: 2, y: 2)
            }
            .buttonStyle(.plain)
            .help(on ? "Turn off" : "Turn on")
            Text(label).font(.system(size: 12, weight: .semibold)).foregroundColor(Face.ink)
        }
    }
}

/// A choice: LED radio list for a few options, a screen-style list otherwise.
struct FaceChoice: View {
    @ObservedObject var m: Studio
    let id: String
    let block: String
    let label: String
    var width: CGFloat = 150
    @State private var open = false

    private var choices: [String] { VE22Catalog.byId[id]?.choices ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if choices.count <= 4 { radios } else { picker }
            Text(label).font(.system(size: 12, weight: .semibold)).foregroundColor(Face.ink)
        }
    }

    private var radios: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(choices.indices, id: \.self) { i in
                Button(action: { m.setParameter(id, i) }) {
                    HStack(spacing: 6) {
                        Circle().fill(i == m.device.value(id) ? Face.led : Color.black.opacity(0.7)).frame(width: 9, height: 9)
                        Text(VE22Names.value(choices[i], block: block).lowercased()).font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Face.ink)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var picker: some View {
        Button(action: { open.toggle() }) {
            HStack(spacing: 4) {
                Text(VE22Names.value(choices[safe: m.device.value(id)] ?? "", block: block)).lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 2)
                Image(systemName: "chevron.up.chevron.down")
            }
            .font(.system(size: 12, weight: .bold))
            .foregroundColor(Face.lcdInk)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(width: width)
            .background(RoundedRectangle(cornerRadius: 4).fill(Face.lcd))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.black.opacity(0.6), lineWidth: 2))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(choices.indices, id: \.self) { i in
                        Button(action: { m.setParameter(id, i); open = false }) {
                            Text(VE22Names.value(choices[i], block: block))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 4).padding(.horizontal, 8)
                                .background(i == m.device.value(id) ? Theme.accent.opacity(0.85) : Color.clear)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(6)
            }
            .frame(width: 220, height: min(360, CGFloat(choices.count) * 26 + 12))
        }
    }
}

/// Dynamics & EQ, Harmony, Effect and Echo settings in one section, to the left of the pedal.
struct SettingsSection: View {
    @ObservedObject var m: Studio

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                FaceBlock(m: m, block: "DYNAMICS", side: true)
                FaceBlock(m: m, block: "HARMONY", side: true)
                FaceBlock(m: m, block: "EFFECT", side: true)
                FaceBlock(m: m, block: "ECHO", side: true)
            }
            .padding(10)
        }
        .background(RoundedRectangle(cornerRadius: 14).fill(Face.plate))
    }
}

/// The output — meters, master fader, trim, mute, bypass and mic gain — to the right of the pedal.
/// (PHONES/LINE is the pedal's own knob, on the pedal; the fader is the app's software master.)
struct OutputSection: View {
    @ObservedObject var m: Studio

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                FaceOutput(m: m).frame(height: 330)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Face.plate))
                LivePanel(m: m)
                RecordPanel(m: m)
                DAWSendPanel(m: m)
                AuxPanel(m: m)
            }
        }
    }
}

/// One effect block as a panel section.
struct FaceBlock: View {
    @ObservedObject var m: Studio
    let block: String
    /// Side panels stack the switch above the knobs; bottom panels put it on the left.
    let side: Bool

    private var on: Bool { m.device.value("\(block)/SW") == 1 }

    private var knobs: [VE22Parameter] {
        m.device.visible(in: block).filter { $0.label != "SW" && $0.label != "TYPE" && $0.choices == nil && !$0.label.contains("PAN") }
            .prefix(block == "DYNAMICS" ? 9 : 6).map { $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FaceHeader(title: VE22Names.blocks[block] ?? block.capitalized, more: { m.page = block })
            if side {
                VStack(alignment: .leading, spacing: 12) {
                    controls
                    grid
                }
            } else {
                HStack(alignment: .top, spacing: 14) {
                    controls
                    grid
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Face.section))
    }

    private var controls: some View {
        HStack(alignment: .top, spacing: 14) {
            FaceSwitch(on: on, label: "on") { m.setParameter("\(block)/SW", on ? 0 : 1) }
            VStack(alignment: .leading, spacing: 10) {
                if VE22Catalog.byId["\(block)/TYPE"] != nil {
                    FaceChoice(m: m, id: "\(block)/TYPE", block: block, label: "type", width: side ? 160 : 140)
                }
                if block == "HARMONY" { FaceChoice(m: m, id: "HARMONY/KEY", block: block, label: "key", width: 160) }
                if block == "DYNAMICS" { FaceChoice(m: m, id: "DYNAMICS/MID FREQ", block: block, label: "mid freq", width: 160) }
            }
        }
    }

    private var grid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 8) {
            ForEach(knobs) { p in FaceKnob(m: m, parameter: p) }
        }
        .opacity(on ? 1 : 0.45)
    }
}

/// The mic's input gain as a knob, beside PHONES: drag up or down (−24 to +12 dB), double-click
/// for 0 dB. Turning it takes over from the automatic mic level; "Auto" hands it back.
struct FaceGainKnob: View {
    @ObservedObject var m: Studio
    @State private var dragStart: Double?

    private static let range = -24.0...12.0
    private var position: Double { (m.inputTrimDB - Self.range.lowerBound) / (Self.range.upperBound - Self.range.lowerBound) }

    var body: some View {
        VStack(spacing: 2) {
            FaceKnobCap(value: position)
                .frame(width: 46, height: 46)
                .opacity(m.autoGain ? 0.6 : 1)
                .contentShape(Circle())
                .gesture(DragGesture(minimumDistance: 1)
                    .onChanged { g in
                        if dragStart == nil {
                            dragStart = m.inputTrimDB
                            if m.autoGain { m.setProtection(gain: false) }
                        }
                        // 150 points of travel covers the whole range.
                        let db = (dragStart ?? 0) - Double(g.translation.height) * 36 / 150
                        m.setInputTrim((min(Self.range.upperBound, max(Self.range.lowerBound, db)) * 2).rounded() / 2)
                    }
                    .onEnded { _ in dragStart = nil })
                .onTapGesture(count: 2) {
                    if m.autoGain { m.setProtection(gain: false) }
                    m.setInputTrim(0)
                }
                .help("Mic gain: drag up or down, double-click for 0 dB. Turning it switches off the automatic mic level.")
            Text("mic gain").font(.system(size: 11, weight: .semibold)).foregroundColor(Face.ink)
            Button(action: { m.setProtection(gain: !m.autoGain) }) {
                Text(m.autoGain ? "Auto" : String(format: "%+.1f dB", m.inputTrimDB))
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundColor(m.autoGain ? Theme.glow : Face.dim)
            }
            .buttonStyle(.plain)
            .help(m.autoGain ? "The app sets the mic level for you. Click to set it yourself." : "Click to let the app set the mic level automatically.")
        }
    }
}

/// Meters and the PHONES knob.
struct FaceOutput: View {
    @ObservedObject var m: Studio

    /// Height of the lit part of the meters and of the fader's travel (twice the old meters).
    static let barHeight: CGFloat = 200

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            FaceHeader(title: "Output")
            HStack(alignment: .top, spacing: 10) {
                VStack(spacing: 10) {
                    FaceGainKnob(m: m)
                    LiveSafetyStrip(m: m)
                }
                .frame(width: 66)
                Spacer(minLength: 0)
                LevelMeter(level: m.sourceLevel, label: "IN", barWidth: 22, width: 40, barHeight: Self.barHeight, big: true)
                OutPairMeter(m: m, barHeight: Self.barHeight)
                MasterStrip(m: m, barHeight: Self.barHeight)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Face.section))
    }
}

// MARK: - The pedal, drawn after the photo of the user's VE-22 (Pedal.jpg, 1236 × 791)
//
// Every position below is in the photo's pixels, so the drawing keeps the pedal's proportions.
// Endless encoders (MEMORY, HARMONY, EFFECT, ECHO) have no pointer, as on the hardware;
// PHONES/LINE is a pot with a white dot and its two end marks.

enum Chassis {
    static let size = CGSize(width: 1236, height: 791)
    static let cyan = Color(red: 0.30, green: 0.88, blue: 1.0)
    static let condensed = "HelveticaNeue-CondensedBold"
    static func print(_ s: String, _ size: CGFloat) -> Text {
        Text(s).font(.custom(condensed, size: size)).foregroundColor(.white)
    }
}

/// Metallic red paint: a base gradient, a sheen and a fixed sprinkle of flakes. No inputs, so SwiftUI
/// draws it once rather than on every meter update.
struct MetallicRed: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.90, green: 0.15, blue: 0.13), Color(red: 0.80, green: 0.08, blue: 0.08),
                                    Color(red: 0.70, green: 0.05, blue: 0.06)], startPoint: .top, endPoint: .bottom)
            LinearGradient(colors: [Color.white.opacity(0.16), .clear, Color.white.opacity(0.06), .clear],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Canvas { ctx, size in
                var seed: UInt32 = 22
                func next() -> CGFloat { seed = seed &* 1_664_525 &+ 1_013_904_223; return CGFloat(seed >> 8) / CGFloat(1 << 24) }
                for _ in 0..<2200 {
                    let p = CGPoint(x: next() * size.width, y: next() * size.height), light = next() > 0.45
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x, y: p.y, width: 1.4, height: 1.4)),
                             with: .color(light ? Color.white.opacity(0.10 + 0.12 * next()) : Color.black.opacity(0.12)))
                }
            }
        }
        .drawingGroup()
    }
}

/// A black knurled plastic cap: ridged rim lit from the upper left, a domed top with machining rings.
struct KnurledCap: View {
    /// 0…1 for PHONES/LINE's dot (−135° … +135°); nil for endless encoders.
    var pointer: Double? = nil

    var body: some View {
        Canvas { ctx, size in
            let r = min(size.width, size.height) / 2, c = CGPoint(x: size.width / 2, y: size.height / 2)
            func circle(_ rr: CGFloat) -> Path { Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: rr * 2, height: rr * 2)) }
            ctx.fill(circle(r), with: .color(Color(white: 0.07)))
            let ribs = 56
            for i in 0..<ribs {
                let a = Double(i) / Double(ribs) * 2 * .pi
                let light = 0.13 + 0.22 * max(0, cos(a - 1.25 * .pi))
                var p = Path()
                p.move(to: CGPoint(x: c.x + r * 0.80 * CGFloat(cos(a)), y: c.y + r * 0.80 * CGFloat(sin(a))))
                p.addLine(to: CGPoint(x: c.x + r * 0.985 * CGFloat(cos(a)), y: c.y + r * 0.985 * CGFloat(sin(a))))
                ctx.stroke(p, with: .color(Color(white: light)), lineWidth: max(0.7, r * 0.045))
            }
            let top = r * 0.78
            ctx.fill(circle(top), with: .radialGradient(Gradient(colors: [Color(white: 0.30), Color(white: 0.11), Color(white: 0.04)]),
                                                        center: CGPoint(x: c.x - top * 0.35, y: c.y - top * 0.4), startRadius: 0, endRadius: top * 1.6))
            for k in stride(from: 0.25, to: 0.95, by: 0.14) {
                ctx.stroke(circle(top * CGFloat(k)), with: .color(Color.white.opacity(0.035)), lineWidth: 0.8)
            }
            ctx.stroke(circle(top), with: .color(Color.black.opacity(0.7)), lineWidth: max(1, r * 0.03))
            if let v = pointer {
                let a = (-225 + 270 * min(1, max(0, v))) * .pi / 180, d = top * 0.68, dot = r * 0.11
                ctx.fill(Path(ellipseIn: CGRect(x: c.x + d * CGFloat(cos(a)) - dot, y: c.y + d * CGFloat(sin(a)) - dot, width: dot * 2, height: dot * 2)),
                         with: .color(.white))
            }
        }
        .shadow(color: .black.opacity(0.55), radius: 4, x: 2, y: 4)
    }
}

/// PHONES/LINE and MEMORY sit in a white plastic collar.
struct CollarKnob: View {
    var pointer: Double? = nil

    var body: some View {
        GeometryReader { g in
            let s = min(g.size.width, g.size.height)
            ZStack {
                Circle().fill(Color.black.opacity(0.35)).frame(width: s, height: s).blur(radius: s * 0.03).offset(y: s * 0.03)
                Circle().fill(RadialGradient(colors: [Color(white: 0.98), Color(white: 0.80)], center: UnitPoint(x: 0.4, y: 0.3),
                                             startRadius: 0, endRadius: s * 0.6))
                    .frame(width: s * 0.98, height: s * 0.98)
                Circle().stroke(Color(white: 0.55), lineWidth: 1).frame(width: s * 0.98, height: s * 0.98)
                KnurledCap(pointer: pointer).frame(width: s * 0.76, height: s * 0.76).offset(y: -s * 0.04)
            }
            .frame(width: s, height: s)
            .position(x: g.size.width / 2, y: g.size.height / 2)
        }
    }
}

/// HARMONY, EFFECT and ECHO: a knurled cap in a light ring that glows cyan while the block is on
/// and is dark when it's off.
struct RingKnob: View {
    let lit: Bool

    var body: some View {
        GeometryReader { g in
            let s = min(g.size.width, g.size.height)
            ZStack {
                Circle().fill(Chassis.cyan.opacity(lit ? 0.55 : 0)).frame(width: s * 1.02, height: s * 1.02).blur(radius: s * 0.08)
                Circle().fill(lit ? RadialGradient(colors: [Color(red: 0.75, green: 0.97, blue: 1), Chassis.cyan], center: .center,
                                                   startRadius: s * 0.3, endRadius: s * 0.5)
                                  : RadialGradient(colors: [Color(white: 0.30), Color(white: 0.17)], center: UnitPoint(x: 0.4, y: 0.3),
                                                   startRadius: 0, endRadius: s * 0.55))
                    .frame(width: s, height: s)
                    .shadow(color: lit ? Chassis.cyan : .clear, radius: s * 0.05)
                Circle().stroke(Color.black.opacity(0.55), lineWidth: s * 0.02).frame(width: s, height: s)
                // The mounting ring under the cap.
                Circle().fill(Color(white: 0.10)).frame(width: s * 0.74, height: s * 0.74)
                Circle().stroke(lit ? Color.white.opacity(0.5) : Color(white: 0.35), lineWidth: s * 0.015).frame(width: s * 0.74, height: s * 0.74)
                KnurledCap().frame(width: s * 0.62, height: s * 0.62).offset(y: -s * 0.025)
            }
            .frame(width: s, height: s)
            .position(x: g.size.width / 2, y: g.size.height / 2)
        }
        .animation(.easeOut(duration: 0.12), value: lit)
    }
}

/// A footswitch as in the photo: black housing with a squared upper-left lobe holding the status LED,
/// a chrome bezel and the black rubber cap, which sinks while it's pressed.
struct PedalFootswitch: View {
    @ObservedObject var m: Studio
    let footswitch: VE22Footswitch
    @State private var downAt: Date?

    var body: some View {
        GeometryReader { g in
            let s = min(g.size.width, g.size.height), lit = m.device.footswitchLit(footswitch), down = downAt != nil
            ZStack {
                housing(s)
                // Status LED on the lobe.
                RoundedRectangle(cornerRadius: s * 0.01)
                    .fill(lit ? Chassis.cyan : Color(white: 0.20))
                    .frame(width: s * 0.11, height: s * 0.035)
                    .rotationEffect(.degrees(-45))
                    .offset(x: -s * 0.37, y: -s * 0.37)
                    .shadow(color: lit ? Chassis.cyan : .clear, radius: s * 0.03)
                Circle().fill(AngularGradient(colors: [Color(white: 0.95), Color(white: 0.45), Color(white: 0.85), Color(white: 0.35), Color(white: 0.95)],
                                              center: .center))
                    .frame(width: s * 0.76, height: s * 0.76)
                Circle().fill(Color(white: 0.03)).frame(width: s * 0.69, height: s * 0.69)
                Circle()
                    .fill(RadialGradient(colors: [Color(white: down ? 0.12 : 0.22), Color(white: 0.04)], center: UnitPoint(x: 0.4, y: 0.35),
                                         startRadius: 1, endRadius: s * 0.4))
                    .frame(width: s * 0.64, height: s * 0.64)
                    .shadow(color: .black.opacity(down ? 0.2 : 0.7), radius: down ? 1 : 6, y: down ? 1 : 4)
                    .scaleEffect(down ? 0.97 : 1)
            }
            .frame(width: s, height: s)
            .position(x: g.size.width / 2, y: g.size.height / 2)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if downAt == nil { downAt = Date(); m.press(.footDown(footswitch)) }
                }
                .onEnded { _ in
                    m.footswitch(footswitch, released: Date().timeIntervalSince(downAt ?? Date()))
                    downAt = nil
                })
            .animation(.easeOut(duration: 0.06), value: down)
        }
        .help(Self.help(footswitch))
        .accessibilityElement()
        .accessibilityLabel("\(footswitch.rawValue.uppercased()) footswitch")
        .accessibilityAddTraits(.isButton)
    }

    private func housing(_ s: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: s * 0.07).fill(Color(white: 0.08))
                .frame(width: s * 0.5, height: s * 0.5).offset(x: -s * 0.24, y: -s * 0.24)
            Circle().fill(LinearGradient(colors: [Color(white: 0.17), Color(white: 0.05)], startPoint: .top, endPoint: .bottom))
                .frame(width: s, height: s)
            Circle().stroke(Color.black.opacity(0.8), lineWidth: s * 0.01).frame(width: s * 0.98, height: s * 0.98)
        }
        .shadow(color: .black.opacity(0.5), radius: s * 0.03, y: s * 0.02)
    }

    /// What the hardware prints for each switch (owner's manual and the panel).
    static func help(_ f: VE22Footswitch) -> String {
        switch f {
        case .harmony: return "HARMONY footswitch: press to switch HARMONY on/off. With EFFECT together: BYPASS (click the printed BYPASS)."
        case .effect: return "EFFECT footswitch (▼): press for EFFECT, or the previous memory in MEMORY mode. Hold 1 s: LOOP."
        case .echo: return "ECHO footswitch (▲): press for ECHO, or the next memory. Looper: REC/PLAY press, STOP press twice, CLEAR hold."
        }
    }
}

/// An encoder or pot on the panel: drag up/down to turn (⇧-drag for fine steps), scroll to turn,
/// click to push, double-click to push twice, ⌥-drag to push and turn. PHONES/LINE has no push.
struct PanelKnob<Face: View>: View {
    @ObservedObject var m: Studio
    let knob: VE22Knob
    let face: Face
    @State private var steps = 0

    init(m: Studio, knob: VE22Knob, @ViewBuilder face: () -> Face) {
        self.m = m
        self.knob = knob
        self.face = face()
    }

    private var hotspotHelp: String {
        knob == .phones ? "PHONES/LINE level (on the pedal): drag or scroll to turn, ⇧ for fine steps."
                        : knob.rawValue.uppercased() + ": drag or scroll to turn (⇧ fine) • click to push • double-click to push twice • ⌥-drag to push and turn"
    }

    var body: some View {
        GeometryReader { g in
            face
                .contentShape(Circle())
                .onTapGesture(count: 2) { if knob != .phones { m.press(.doublePush(knob)) } }
                .onTapGesture { if knob != .phones { m.press(.push(knob)) } }
                .gesture(DragGesture(minimumDistance: 3)
                    .onChanged { v in
                        let fine = NSEvent.modifierFlags.contains(.shift)
                        let now = Int(-v.translation.height / (fine ? 30 : 10))
                        guard now != steps else { return }
                        let delta = now - steps
                        steps = now
                        m.press(NSEvent.modifierFlags.contains(.option) && knob != .phones ? .pushTurn(knob, delta) : .turn(knob, delta))
                    }
                    .onEnded { _ in steps = 0 })
                .background(ScrollSteps(name: "knob-\(knob.rawValue)", frame: g.frame(in: .global)) { n in
                    // The fader's scroll steps are 0.5 dB each; one encoder detent per two of them feels right.
                    m.press(.turn(knob, n > 0 ? max(1, n / 2) : min(-1, n / 2)))
                })
        }
        .help(hotspotHelp)
        .accessibilityElement()
        .accessibilityLabel(knob.rawValue.uppercased())
        .accessibilityAdjustableAction { m.press(.turn(knob, $0 == .increment ? 1 : -1)) }
    }
}

/// A small round push button (EXIT, MENU). Hold and double-press timing is the app's (`Studio.button`).
struct PanelButton: View {
    let help: String
    let released: (Double) -> Void
    @State private var downAt: Date?

    var body: some View {
        ZStack {
            Circle().fill(Color.black.opacity(0.45)).blur(radius: 2).offset(y: 2)
            Circle().fill(Color(white: 0.05))
            Circle().fill(RadialGradient(colors: [Color(white: downAt == nil ? 0.30 : 0.16), Color(white: 0.05)], center: UnitPoint(x: 0.4, y: 0.35),
                                         startRadius: 0, endRadius: 20))
                .scaleEffect(downAt == nil ? 0.84 : 0.8)
        }
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in if downAt == nil { downAt = Date() } }
            .onEnded { _ in released(Date().timeIntervalSince(downAt ?? Date())); downAt = nil })
        .help(help)
    }
}

/// A printed panel marking that also works as the two-switch combination it names (a mouse can't press two at once).
struct ComboMark<Label: View>: View {
    let help: String
    let action: () -> Void
    let label: Label

    init(help: String, action: @escaping () -> Void, @ViewBuilder label: () -> Label) {
        self.help = help
        self.action = action
        self.label = label()
    }

    var body: some View {
        Button(action: action) { label.contentShape(Rectangle()) }.buttonStyle(.plain).help(help)
    }
}

/// The whole pedal at the photo's size; `Faceplate` scales it to fit.
struct PedalChassis: View {
    @ObservedObject var m: Studio
    static let w = Chassis.size.width, h = Chassis.size.height

    private func blockOn(_ block: String) -> Bool { m.device.value("\(block)/SW") == 1 && !m.device.bypass }

    var body: some View {
        ZStack {
            body0
            screen
            encoders
            topControls
            topPrint
            encoderPrint
            deckPrint
            footswitches
        }
        .frame(width: Self.w, height: Self.h)
    }

    /// Thin black housing, the red top panel and the bend where the footswitch deck angles down.
    private var body0: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24).fill(LinearGradient(colors: [Color(white: 0.12), Color(white: 0.03)], startPoint: .top, endPoint: .bottom))
            MetallicRed()
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 8)
            Rectangle().fill(LinearGradient(colors: [Color.white.opacity(0.18), Color.black.opacity(0.22)], startPoint: .top, endPoint: .bottom))
                .frame(width: Self.w - 24, height: 5).position(x: Self.w / 2, y: 392)
            Rectangle().fill(Color.black.opacity(0.06)).frame(width: Self.w - 24, height: Self.h - 402).position(x: Self.w / 2, y: (Self.h + 394) / 2)
        }
        .frame(width: Self.w, height: Self.h)
        .shadow(color: .black.opacity(0.5), radius: 18, y: 10)
    }

    /// The LCD in its black bezel, upper left of centre.
    private var screen: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color(white: 0.04))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.black, lineWidth: 2))
                .frame(width: 348, height: 272)
            LCD(device: m.device).frame(width: 292, height: 219).clipShape(RoundedRectangle(cornerRadius: 2))
            LinearGradient(colors: [Color.white.opacity(0.07), .clear], startPoint: .topLeading, endPoint: .center)
                .frame(width: 292, height: 219).allowsHitTesting(false)
        }
        .position(x: 460, y: 215)
    }

    private var topControls: some View {
        ZStack {
            PanelKnob(m: m, knob: .phones) { CollarKnob(pointer: Double(m.device.phones) / 100) }
                .frame(width: 88, height: 88).position(x: 184, y: 122)
            Circle().fill(Color.white).frame(width: 9, height: 9).position(x: 154, y: 180)
            Circle().fill(Color.white).frame(width: 9, height: 9).position(x: 222, y: 180)
            PanelKnob(m: m, knob: .memory) { CollarKnob() }
                .frame(width: 90, height: 90).position(x: 733, y: 138)
            PanelButton(help: "EXIT • hold: LOCK") { m.button(.exit, released: $0) }.frame(width: 38, height: 38).position(x: 930, y: 143)
            PanelButton(help: "MENU • press twice: DYNAMICS") { m.button(.menu, released: $0) }.frame(width: 38, height: 38).position(x: 1022, y: 145)
        }
        .frame(width: Self.w, height: Self.h)
    }

    private var topPrint: some View {
        ZStack {
            Chassis.print("PHONES/LINE", 17).position(x: 190, y: 68)
            Chassis.print("MEMORY", 17).position(x: 730, y: 67)
            Chassis.print("(ENTER: PUSH)", 12).position(x: 730, y: 85)
            ComboMark(help: "WRITE: EXIT and MENU together", action: { m.press(.write) }) {
                ZStack {
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: 18)); p.addLine(to: CGPoint(x: 0, y: 8)); p.addLine(to: CGPoint(x: 36, y: 8))
                        p.move(to: CGPoint(x: 90, y: 8)); p.addLine(to: CGPoint(x: 126, y: 8)); p.addLine(to: CGPoint(x: 126, y: 18))
                    }
                    .stroke(Color.white, lineWidth: 2)
                    Chassis.print("WRITE", 17).position(x: 63, y: 8)
                }
                .frame(width: 128, height: 20)
            }
            .position(x: 968, y: 78)
            Chassis.print("EXIT", 17).position(x: 928, y: 111)
            Chassis.print("MENU", 17).position(x: 1017, y: 111)
            Chassis.print("(LOCK: HOLD)", 12).position(x: 930, y: 182)
            ComboMark(help: "DYNAMICS: press MENU twice", action: { m.press(.doublePress(.menu)) }) {
                Chassis.print("DYNAMICS", 15).frame(width: 104, height: 26)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(white: 0.07)))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(white: 0.45), lineWidth: 1))
            }
            .position(x: 1028, y: 183)
            Chassis.print(": PUSH TWICE", 12).frame(width: 90, alignment: .leading).position(x: 1128, y: 184)
        }
        .frame(width: Self.w, height: Self.h)
    }

    /// The black band holding the three ringed encoders, with their name tabs.
    private var encoders: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 30).fill(Color(white: 0.06)).frame(width: 340, height: 60).position(x: 895, y: 264)
            ForEach([CGFloat(728), 895, 1062], id: \.self) { x in
                Circle().fill(Color(white: 0.06)).frame(width: 132, height: 132).position(x: x, y: 260)
                Rectangle().fill(Color(white: 0.06)).frame(width: 34, height: 24).position(x: x, y: 328)
            }
            ringKnob(.harmony, "HARMONY", x: 728)
            ringKnob(.effect, "EFFECT", x: 895)
            ringKnob(.echo, "ECHO", x: 1062)
        }
        .frame(width: Self.w, height: Self.h)
    }

    private func ringKnob(_ knob: VE22Knob, _ block: String, x: CGFloat) -> some View {
        PanelKnob(m: m, knob: knob) { RingKnob(lit: blockOn(block)) }
            .frame(width: 112, height: 112).position(x: x, y: 260)
    }

    private var encoderPrint: some View {
        ZStack {
            tab("HARMONY", x: 730, y: 349, w: 136)
            tab("EFFECT", x: 898, y: 351, w: 128)
            tab("ECHO", x: 1066, y: 353, w: 120)
            VStack(alignment: .trailing, spacing: 1) {
                Chassis.print("ON/OFF: PUSH", 11)
                Chassis.print("TYPE: PUSH+TURN", 11)
                Chassis.print("EDIT: PUSH TWICE", 11)
            }
            .frame(width: 120, alignment: .trailing).position(x: 1150, y: 323)
            Text("VE-22 STUDIO").font(.system(size: 34, weight: .black)).italic().foregroundColor(.white).position(x: 190, y: 420)
            HStack(alignment: .lastTextBaseline, spacing: 14) {
                Text("Vocal Performer").font(.system(size: 30, weight: .heavy)).foregroundColor(.white)
                Text("VE-22").font(.system(size: 40, weight: .black)).italic().foregroundColor(.white)
            }
            .frame(width: 560, alignment: .trailing).position(x: 890, y: 434)
        }
        .frame(width: Self.w, height: Self.h)
    }

    private func tab(_ title: String, x: CGFloat, y: CGFloat, w: CGFloat) -> some View {
        Chassis.print(title, 17).frame(width: w, height: 30)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color(white: 0.06)))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color(white: 0.45), lineWidth: 1))
            .position(x: x, y: y)
    }

    /// The printing on the footswitch deck. BYPASS and MEMORY/MANUAL are also clickable as the
    /// two-switch combinations (HARMONY+EFFECT, EFFECT+ECHO).
    private var deckPrint: some View {
        ZStack {
            Chassis.print("HARMONY", 21).position(x: 335, y: 508)
            Chassis.print("▼", 26).position(x: 488, y: 512)
            pill("EFFECT", x: 758, y: 514, w: 100)
            Chassis.print("▲", 26).position(x: 922, y: 517)
            pill("ECHO", x: 1170, y: 517, w: 78)
            ComboMark(help: "BYPASS: HARMONY and EFFECT footswitches together", action: { m.press(.bypass) }) {
                ruled("BYPASS", width: 190)
            }
            .position(x: 410, y: 613)
            ComboMark(help: "MEMORY / MANUAL: EFFECT and ECHO footswitches together", action: { m.press(.modeToggle) }) {
                VStack(spacing: 6) {
                    ruled("MEMORY", width: 190)
                    Text("MANUAL").font(.custom(Chassis.condensed, size: 17)).foregroundColor(Color(red: 0.8, green: 0.08, blue: 0.08))
                        .frame(width: 96, height: 28).background(RoundedRectangle(cornerRadius: 6).fill(Color.white))
                }
            }
            .position(x: 838, y: 628)
            Chassis.print("LOOP: HOLD", 17).position(x: 488, y: 715)
            VStack(alignment: .leading, spacing: 1) {
                Chassis.print("REC/PLAY: PRESS", 12)
                Chassis.print("STOP: PRESS TWICE", 12)
                Chassis.print("CLEAR: HOLD", 12)
            }
            .frame(width: 140, alignment: .leading).position(x: 910, y: 703)
        }
        .frame(width: Self.w, height: Self.h)
    }

    private func pill(_ title: String, x: CGFloat, y: CGFloat, w: CGFloat) -> some View {
        Text(title).font(.custom(Chassis.condensed, size: 17)).foregroundColor(Color(red: 0.8, green: 0.08, blue: 0.08))
            .frame(width: w, height: 28).background(RoundedRectangle(cornerRadius: 6).fill(Color.white))
            .position(x: x, y: y)
    }

    private func ruled(_ title: String, width: CGFloat) -> some View {
        HStack(spacing: 8) {
            Rectangle().fill(Color.white).frame(height: 2)
            Chassis.print(title, 18).fixedSize()
            Rectangle().fill(Color.white).frame(height: 2)
        }
        .frame(width: width, height: 24)
    }

    private var footswitches: some View {
        ZStack {
            PedalFootswitch(m: m, footswitch: .harmony).frame(width: 232, height: 232).position(x: 185, y: 615)
            PedalFootswitch(m: m, footswitch: .effect).frame(width: 232, height: 232).position(x: 630, y: 627)
            PedalFootswitch(m: m, footswitch: .echo).frame(width: 232, height: 232).position(x: 1075, y: 625)
        }
        .frame(width: Self.w, height: Self.h)
    }
}

/// The pedal on the Play page, scaled to fit between the settings (left) and the output (right).
struct Faceplate: View {
    @ObservedObject var m: Studio
    static let width = Chassis.size.width
    static let height = Chassis.size.height

    var body: some View { PedalChassis(m: m) }
}

// MARK: - Plug-in window
//
// Play fills the whole window like an instrument plug-in: one top bar with
// the preset and page buttons, the faceplate, and a thin status line.

struct PluginWindow: View {
    @ObservedObject var m: Studio
    /// Panels the user hid (status line toggles); hiding a panel only removes the view, audio carries on.
    @AppStorage("VE22HideSettings") private var hideSettings = false
    @AppStorage("VE22HideOutput") private var hideOutput = false
    @AppStorage("VE22HideChain") private var hideChain = false
    private let meters = Timer.publish(every: GraphicsMode.meterInterval, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            PluginTopBar(m: m)
            HStack(alignment: .top, spacing: 12) {
                if !hideSettings { SettingsSection(m: m).frame(width: 300) }
                GeometryReader { g in
                    let s = min(g.size.width / Faceplate.width, g.size.height / Faceplate.height)
                    Faceplate(m: m)
                        .frame(width: Faceplate.width, height: Faceplate.height)
                        .scaleEffect(s, anchor: .topLeading)
                        .frame(width: Faceplate.width * s, height: Faceplate.height * s, alignment: .topLeading)
                        // Plug-in windows are sized from where the pedal is on screen.
                        .background(PedalAnchor())
                        .frame(width: g.size.width, height: g.size.height, alignment: .top)
                }
                if !hideOutput { OutputSection(m: m).frame(width: 330).background(OutputAnchor()) }
            }
            .padding(14)
            // Messages float over the top of the pedal area as one small line, and go away by themselves.
            .overlay(ProtectionBanner(m: m, compact: true).padding(.top, 6), alignment: .top)
            if m.appMode == .software && !hideChain {
                ChainRack(m: m, title: "Your vocal chain")
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.05)))
                    .padding(.horizontal, 14).padding(.bottom, 10)
            }
            statusLine
        }
        .background(Color(white: 0.06))
        .onReceive(meters) { _ in m.updateLevels() }
    }

    private var statusLine: some View {
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                Text("\(m.installedVersion)  APP")
                Divider().frame(height: 16)
                Text(m.appMode == .software ? "Virtual VE-22" : "VE-22 pedal")
                Divider().frame(height: 16)
                panelToggle("sidebar.left", "Settings", $hideSettings)
                panelToggle("rectangle.bottomthird.inset.filled", "Chain", $hideChain)
                panelToggle("sidebar.right", "Output", $hideOutput)
            }
            Spacer(minLength: 8)
            if m.audioRunning {
                Text(m.cpuText).font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundColor(m.audioHealth.dspPeak > 0.9 ? .red : (m.audioHealth.dspLoad > 0.6 ? .orange : Face.dim))
                    .help("How much of each audio cycle the processing uses. Near 100% the audio breaks up.")
                if m.micClipping { Text("MIC CLIP").font(.system(size: 10, weight: .heavy)).foregroundColor(.red) }
                Text(m.latencySummary).font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundColor(m.audioHealth.underruns > 0 ? .orange : Face.dim)
                    .help("Delay from the mic to your ears. Sample rate, buffer and tests are on the Audio page.")
            }
            stepper("BPM", "\(m.device.value("MEMORY SETTING/BPM"))", "MEMORY SETTING/BPM")
        }
        .font(.system(size: 11)).foregroundColor(Face.dim)
        .padding(.horizontal, 16).padding(.vertical, 5)
        .background(Color.black.opacity(0.5))
    }

    private func panelToggle(_ icon: String, _ title: String, _ hidden: Binding<Bool>) -> some View {
        Button(action: { hidden.wrappedValue.toggle() }) {
            Image(systemName: icon).foregroundColor(hidden.wrappedValue ? Face.dim : Face.ink)
        }
        .buttonStyle(.plain)
        .help(hidden.wrappedValue ? "Show the \(title) panel" : "Hide the \(title) panel (the audio keeps running)")
    }

    private func stepper(_ title: String, _ value: String, _ id: String) -> some View {
        HStack(spacing: 6) {
            Text(title).foregroundColor(Face.dim)
            Button(action: { m.setParameter(id, m.device.value(id) - 1) }) { Image(systemName: "minus") }.buttonStyle(.plain)
            Text(value).font(.system(size: 12, weight: .bold).monospacedDigit()).foregroundColor(.white).frame(minWidth: 44)
            Button(action: { m.setParameter(id, m.device.value(id) + 1) }) { Image(systemName: "plus") }.buttonStyle(.plain)
        }
        .foregroundColor(Face.ink)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.07)))
    }
}

struct PluginTopBar: View {
    @ObservedObject var m: Studio
    @State private var showSave = false
    /// The bar's own width. Below `compactWidth` the logo hides and Noise / Low delay go into the ⋯ menu,
    /// so nothing wraps or runs off the edge at the window's minimum width (1040).
    @State private var width: CGFloat = 1440
    static let compactWidth: CGFloat = 1360
    private var compact: Bool { width < Self.compactWidth }

    var body: some View {
        HStack(spacing: 10) {
            if !compact {
                HStack(spacing: 4) {
                    Text("VE-22").font(.system(size: 24, weight: .black)).italic().foregroundColor(.white)
                    Text("STUDIO").font(.system(size: 13, weight: .heavy)).foregroundColor(Theme.accent)
                }
                .fixedSize()
                .padding(.trailing, 8)
            }
            presetBox
            box {
                icon("arrow.uturn.backward", "Undo", enabled: m.canUndo) { m.undo() }
                icon("arrow.uturn.forward", "Redo", enabled: m.canRedo) { m.redo() }
            }
            box {
                modeButton(.hardware, "HW")
                modeButton(.software, "SW")
            }
            Spacer(minLength: 8)
            box {
                page("square.stack.3d.up.fill", "LIB", "Presets")
                page("square.stack.3d.forward.dottedline", "CHAIN", "Chain")
                Button(action: { m.openAllPlugins() }) {
                    VStack(spacing: 2) {
                        Image(systemName: "rectangle.split.3x1").font(.system(size: 15))
                        Text("BOARD").font(.system(size: 9, weight: .heavy))
                    }
                    .foregroundColor(.white).frame(width: 44)
                }
                .buttonStyle(.plain)
                .help("Pedalboard: every plug-in in the chain on one board, all adjustable")
                page("waveform", "AUDIO", "Audio")
                page("gearshape.fill", "SYS", "Settings")
            }
            listen
        }
        .lineLimit(1)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(GeometryReader { g in
            Color.clear.onAppear { width = g.size.width }.onChange(of: g.size.width) { width = $0 }
        })
        .background(LinearGradient(colors: [Color(white: 0.16), Color(white: 0.09)], startPoint: .top, endPoint: .bottom))
        .sheet(isPresented: $showSave) { SaveSheet(m: m, isPresented: $showSave) }
    }

    private var presetBox: some View {
        box {
            Text(m.device.current).font(.system(size: 12, weight: .heavy, design: .monospaced))
                .foregroundColor(Face.lcdInk).padding(.horizontal, 6).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.85)))
            Text(m.device.buffer.name).font(.system(size: 18, weight: .semibold)).foregroundColor(.white).lineLimit(1)
                .frame(minWidth: 90, idealWidth: 220, maxWidth: 220, alignment: .leading)
            if m.device.edited { Circle().fill(Color.orange).frame(width: 7, height: 7).help("Changed") }
            icon("arrowtriangle.left.fill", "Previous preset") { m.device.step(-1); m.scheduleSave() }
            icon("arrowtriangle.right.fill", "Next preset") { m.device.step(1); m.scheduleSave() }
            Button(m.showingB ? "B" : "A") { m.toggleCompare() }
                .buttonStyle(.plain).font(.system(size: 13, weight: .heavy)).foregroundColor(.white)
                .frame(width: 24).help("Compare two versions of this preset")
            icon("square.and.arrow.down", "Save preset") { showSave = true }
        }
    }

    private var listen: some View {
        HStack(spacing: 8) {
            MonitorWarning(m: m)
            InputMonitorButton(m: m, size: 34)
            DeviceMenu(m: m)
            MicModeSwitch(m: m, width: compact ? 136 : 150)
            if compact {
                Menu {
                    Button(m.noise.level == .off ? "Turn noise removal on (\(m.noise.lastOn.rawValue))" : "Turn noise removal off (\(m.noise.level.rawValue))") { m.toggleNoise() }
                    Button(m.lowDelayPlugins ? "Turn Low delay off" : "Turn Low delay on") { m.setLowDelayPlugins(!m.lowDelayPlugins) }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Noise removal and Low delay (the window is too narrow to show them)")
            } else {
                NoiseQuickToggle(m: m).fixedSize()
                // Mic-to-ears delay is in the status line; here only the switch.
                LowDelayToggle(m: m, showDelay: false).fixedSize()
            }
        }
    }

    private func box<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) { content() }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.55)))
    }

    private func icon(_ name: String, _ help: String, enabled: Bool = true, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).font(.system(size: 15, weight: .semibold)) }
            .buttonStyle(.plain).foregroundColor(enabled ? .white : Face.dim).disabled(!enabled).help(help)
    }

    private func modeButton(_ mode: AppMode, _ title: String) -> some View {
        Button(action: { m.setAppMode(mode) }) {
            Text(title).font(.system(size: 12, weight: .heavy)).fixedSize()
                .foregroundColor(m.appMode == mode ? .black : Face.ink)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(m.appMode == mode ? Color.white.opacity(0.9) : Color.clear))
        }
        .buttonStyle(.plain)
        .help(mode == .hardware ? "Hardware: use your VE-22" : "Software: the virtual VE-22 on this Mac")
    }

    private func page(_ icon: String, _ caption: String, _ target: String) -> some View {
        Button(action: { m.page = target }) {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 15))
                Text(caption).font(.system(size: 9, weight: .heavy))
            }
            .foregroundColor(.white).frame(width: 44)
        }
        .buttonStyle(.plain)
        .help(Navigation.title(of: target))
    }
}

/// The memory badge on the pedal's screen: a square with the lower-right corner cut.
struct BadgeShape: Shape {
    func path(in r: CGRect) -> Path {
        let c = min(r.width, r.height) * 0.28, rr = min(r.width, r.height) * 0.12
        var p = Path()
        p.move(to: CGPoint(x: r.minX + rr, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - rr, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY + rr), control: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - c))
        p.addLine(to: CGPoint(x: r.maxX - c, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + rr, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - rr), control: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + rr))
        p.addQuadCurve(to: CGPoint(x: r.minX + rr, y: r.minY), control: CGPoint(x: r.minX, y: r.minY))
        p.closeSubpath()
        return p
    }
}


/// Input monitoring, Logic-style: a single "I" that's orange while you can
/// hear yourself. Click to turn it on or off.
struct InputMonitorButton: View {
    @ObservedObject var m: Studio
    var size: CGFloat = 28

    var body: some View {
        Button(action: { m.toggleAudio() }) {
            Text("I").font(.system(size: size * 0.55, weight: .black))
                .foregroundColor(m.audioRunning ? .black : .white)
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: size * 0.22).fill(m.audioRunning ? Color.orange : Color.white.opacity(0.18)))
                .overlay(RoundedRectangle(cornerRadius: size * 0.22).stroke(Color.orange.opacity(m.audioRunning ? 0 : 0.7), lineWidth: 1.5))
                .shadow(color: m.audioRunning ? Color.orange.opacity(0.6) : .clear, radius: 6)
        }
        .buttonStyle(.plain)
        .help(m.audioRunning ? "Input monitoring is on — \(m.audioStatus). Click to turn it off."
                             : "Input monitoring: click to hear your mic through the \(m.appMode == .software ? "virtual VE-22 and your plug-ins" : "VE-22").")
    }
}


/// The output as a linked stereo pair (L and R move together, one bracket), with the mono-sum check.
struct OutPairMeter: View {
    @ObservedObject var m: Studio
    var barHeight: CGFloat? = nil

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 3) {
                LevelMeter(level: m.outLeftLevel, label: "L", barWidth: 22, width: 40, barHeight: barHeight, big: true)
                LevelMeter(level: m.outRightLevel, label: "R", barWidth: 22, width: 40, barHeight: barHeight, big: true)
            }
            Rectangle().fill(Color.secondary.opacity(0.5)).frame(width: 70, height: 1)
            Button(action: { m.setMonoCheck(!m.monoCheck) }) {
                Text(m.monoCheck ? "OUT · L+R" : "OUT").font(.caption2.bold())
                    .foregroundColor(m.monoCheck ? .orange : .secondary)
            }
            .buttonStyle(.plain)
            .help(m.monoCheck ? "Mono check is on: both ears get L+R, as a mono PA plays it. Click to go back to stereo."
                              : "Output, left and right as a linked pair. Click for the mono check (L+R in both ears).")
        }
    }
}


/// Stage controls under the output meters: master mute, emergency bypass, master level and
/// what the safety limiter is doing. Mute: ⌘⇧M. Emergency bypass: ⌘⇧B.
struct LiveSafetyStrip: View {
    @ObservedObject var m: Studio

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
                Button(action: { m.setMasterMuted(!m.masterMuted) }) {
                    Text(m.masterMuted ? "MUTED" : "MUTE").font(.system(size: 10, weight: .heavy))
                        .foregroundColor(m.masterMuted ? .white : Face.ink)
                        .frame(width: 58, height: 22)
                        .background(RoundedRectangle(cornerRadius: 5).fill(m.masterMuted ? Color.red : Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .help("Master mute (⌘⇧M): fades the output out in 10 ms.")
                Button(action: { m.setEmergencyBypass(!m.emergencyBypass) }) {
                    Text(m.emergencyBypass ? "DRY" : "BYPASS").font(.system(size: 10, weight: .heavy))
                        .foregroundColor(m.emergencyBypass ? .black : Face.ink)
                        .frame(width: 58, height: 22)
                        .background(RoundedRectangle(cornerRadius: 5).fill(m.emergencyBypass ? Color.orange : Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .help("Emergency bypass (⌘⇧B): your mic goes around every plug-in with a 20 ms crossfade, and the audio keeps running.")
            Text(m.audioRunning && m.outputStats.reductionDB > 0.1 ? String(format: "Limiter −%.1f dB", m.outputStats.reductionDB)
                 : (m.limiterOn ? String(format: "Limiter %.1f dBFS", m.limiterCeilingDB) : "Limiter off"))
                .font(.system(size: 9, weight: .semibold)).foregroundColor(m.outputStats.reductionDB > 3 ? .orange : Face.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The channel strip next to the L/R meters: output trim on top, the master fader, its value and M (mute).
struct MasterStrip: View {
    @ObservedObject var m: Studio
    let barHeight: CGFloat

    var body: some View {
        VStack(spacing: 6) {
            OutputTrim(m: m).frame(height: 20)
            MasterFader(m: m).frame(width: 64, height: barHeight)
            HStack(spacing: 4) {
                Text(FaderLaw.label(m.masterDB))
                    .font(.system(size: 11, weight: .bold).monospacedDigit()).foregroundColor(Face.ink)
                    .lineLimit(1).fixedSize()
            }
            .frame(height: 18)
        }
        .frame(width: 64)
    }
}

/// The master output level as a console fader: more travel around 0 dB than at the bottom (`FaderLaw`).
/// Drag the cap, Option-drag for fine moves, double-click for 0 dB, scroll for 0.5 dB steps.
struct MasterFader: View {
    @ObservedObject var m: Studio
    @State private var dragPos: Double?
    @State private var lastY: CGFloat = 0
    private static let capW: CGFloat = 30, capH: CGFloat = 18

    var body: some View {
        GeometryReader { g in
            let usable = max(1, g.size.height - Self.capH)
            let slotX = g.size.width - Self.capW / 2 - 1
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 2.5).fill(Color.black.opacity(0.75))
                    .frame(width: 5, height: usable).position(x: slotX, y: g.size.height / 2)
                ForEach(FaderLaw.marks, id: \.self) { db in mark(db, y: y(db, usable)) }
                cap.position(x: slotX, y: y(m.masterDB, usable))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { v in drag(v.translation.height, usable) }
                .onEnded { _ in dragPos = nil })
            .onTapGesture(count: 2) { m.setMasterDB(0) }
            .background(ScrollSteps(name: "fader", frame: g.frame(in: .global)) { steps in
                m.setMasterDB(FaderLaw.snap(m.masterDB + 0.5 * Double(steps)))
            })
        }
        .help("Master output level, after every effect (the limiter comes after it). Double-click for 0 dB, Option-drag for fine moves, scroll for 0.5 dB steps.")
        .accessibilityElement()
        .accessibilityLabel("Master level")
        .accessibilityValue(FaderLaw.label(m.masterDB))
        .accessibilityAdjustableAction { direction in
            m.setMasterDB(FaderLaw.snap(m.masterDB + (direction == .increment ? 0.5 : -0.5)))
        }
    }

    private func y(_ db: Double, _ usable: CGFloat) -> CGFloat { Self.capH / 2 + CGFloat(1 - FaderLaw.position(db)) * usable }

    private func drag(_ translation: CGFloat, _ usable: CGFloat) {
        if dragPos == nil { dragPos = FaderLaw.position(m.masterDB); lastY = 0 }
        let fine = NSEvent.modifierFlags.contains(.option) ? 0.1 : 1
        let pos = min(1, max(0, (dragPos ?? 0) - Double((translation - lastY) / usable) * fine))
        lastY = translation
        dragPos = pos
        m.setMasterDB(FaderLaw.snap(FaderLaw.db(pos)))
    }

    private func mark(_ db: Double, y: CGFloat) -> some View {
        let zero = db == 0
        return ZStack {
            Text(FaderLaw.markLabel(db)).font(.system(size: zero ? 10 : 9, weight: zero ? .heavy : .semibold).monospacedDigit())
                .foregroundColor(zero ? Face.ink : Face.dim)
                .frame(width: 24, alignment: .trailing).position(x: 12, y: y)
            Rectangle().fill(zero ? Face.ink : Face.dim).frame(width: zero ? 8 : 5, height: zero ? 2 : 1).position(x: 30, y: y)
        }
    }

    private var cap: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3)
                .fill(LinearGradient(colors: [Color(white: 0.78), Color(white: 0.42), Color(white: 0.62)], startPoint: .top, endPoint: .bottom))
            Rectangle().fill(Color.white).frame(width: Self.capW - 8, height: 2)
        }
        .frame(width: Self.capW, height: Self.capH)
        .shadow(color: .black.opacity(0.6), radius: 2, y: 1.5)
    }
}

/// Output trim above the fader: the value in a dark box and a small knob with a blue arc. Drag either
/// (Option-drag: 0.1 dB), scroll for 0.5 dB, double-click for 0, click the value to type one.
struct OutputTrim: View {
    @ObservedObject var m: Studio
    @State private var editing = false
    @State private var text = ""
    @State private var dragDB: Double?
    @State private var lastY: CGFloat = 0
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            valueBox
            TrimKnob(value: (m.outputTrimDB + 20) / 40)
                .frame(width: 17, height: 17)
                .contentShape(Circle())
                .gesture(dragGesture)
                .onTapGesture(count: 2) { m.setOutputTrimDB(0) }
        }
        .background(GeometryReader { g in
            ScrollSteps(name: "trim", frame: g.frame(in: .global)) { steps in
                m.setOutputTrimDB(((m.outputTrimDB + 0.5 * Double(steps)) * 2).rounded() / 2)
            }
        })
        .help("Output trim: sets the level going into the fader, so 0 dB on the fader stays your normal level.")
    }

    @ViewBuilder private var valueBox: some View {
        if editing {
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 11, weight: .bold).monospacedDigit()).foregroundColor(.white)
                .multilineTextAlignment(.center)
                .frame(width: 40, height: 18)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.85)))
                .focused($focused)
                .onSubmit {
                    if let v = FaderLaw.parseTrim(text) { m.setOutputTrimDB(v) }
                    editing = false
                }
                .onExitCommand { editing = false }
                .onChange(of: focused) { f in if !f { editing = false } }
        } else {
            Text(FaderLaw.trimLabel(m.outputTrimDB))
                .font(.system(size: 11, weight: .bold).monospacedDigit()).foregroundColor(.white)
                .frame(width: 40, height: 18)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.75)))
                .contentShape(Rectangle())
                .gesture(dragGesture)
                .onTapGesture(count: 2) { m.setOutputTrimDB(0) }
                .onTapGesture {
                    text = FaderLaw.trimLabel(m.outputTrimDB)
                    editing = true
                    DispatchQueue.main.async { focused = true }
                }
        }
    }

    /// 100 points of travel cover 25 dB; Option-drag moves a tenth as fast in 0.1 dB steps.
    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { v in
                if dragDB == nil { dragDB = m.outputTrimDB; lastY = 0 }
                let fine = NSEvent.modifierFlags.contains(.option)
                let db = max(-20, min(20, (dragDB ?? 0) - Double(v.translation.height - lastY) * 0.25 * (fine ? 0.1 : 1)))
                lastY = v.translation.height
                dragDB = db
                m.setOutputTrimDB(fine ? (db * 10).rounded() / 10 : (db * 2).rounded() / 2)
            }
            .onEnded { _ in dragDB = nil }
    }
}

/// The trim's knob: dark, with a blue arc from 0 dB (top) to the setting and a white pointer.
struct TrimKnob: View {
    /// 0 = −20 dB, 0.5 = 0 dB, 1 = +20 dB.
    let value: Double

    var body: some View {
        GeometryReader { g in
            let r = min(g.size.width, g.size.height) / 2
            let c = CGPoint(x: g.size.width / 2, y: g.size.height / 2)
            ZStack {
                Circle().fill(Color(white: 0.16)).overlay(Circle().stroke(Color.black.opacity(0.7), lineWidth: 1))
                arc(c, r - 1.5, from: 0, to: 1).stroke(Color.white.opacity(0.12), lineWidth: 2)
                arc(c, r - 1.5, from: 0.5, to: value).stroke(Color(red: 0.25, green: 0.6, blue: 1), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                Path { p in p.move(to: c); p.addLine(to: point(c, r - 3.5, value)) }.stroke(Color.white, lineWidth: 1.5)
            }
        }
    }

    /// 0 at the lower left, 0.5 at the top, 1 at the lower right (270° of travel).
    private func angle(_ f: Double) -> Double { (-225 + 270 * max(0, min(1, f))) * .pi / 180 }
    private func point(_ c: CGPoint, _ r: CGFloat, _ f: Double) -> CGPoint {
        CGPoint(x: c.x + r * CGFloat(cos(angle(f))), y: c.y + r * CGFloat(sin(angle(f))))
    }
    private func arc(_ c: CGPoint, _ r: CGFloat, from a: Double, to b: Double) -> Path {
        Path { p in
            let steps = max(2, Int(abs(b - a) * 60))
            for i in 0...steps {
                let pt = point(c, r, a + (b - a) * Double(i) / Double(steps))
                if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
        }
    }
}

/// Scroll wheel and trackpad on a SwiftUI control (macOS 12 SwiftUI has no scroll gesture). A local event
/// monitor takes the scroll events whose pointer is inside `frame` — the control's frame in window
/// coordinates, which includes the faceplate's scale — in this view's own window, and turns them into
/// 0.5 dB steps (`FaderLaw.scrollSteps`). The view itself lets every click through.
struct ScrollSteps: NSViewRepresentable {
    let name: String
    let frame: CGRect
    let onStep: (Int) -> Void

    /// Last frame per control, for `--facetest`.
    static var frames: [String: CGRect] = [:]

    func makeNSView(context: Context) -> Catcher { let v = Catcher(); update(v); return v }
    func updateNSView(_ v: Catcher, context: Context) { update(v) }
    private func update(_ v: Catcher) { v.target = frame; v.onStep = onStep; Self.frames[name] = frame }

    final class Catcher: NSView {
        var target: CGRect = .zero
        var onStep: ((Int) -> Void)?
        private var monitor: Any?
        private var carry = 0.0

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
                guard let self = self, let w = self.window, e.window === w, let content = w.contentView else { return e }
                let p = content.convert(e.locationInWindow, from: nil)
                let point = content.isFlipped ? p : CGPoint(x: p.x, y: content.bounds.height - p.y)
                guard self.target.contains(point) else { return e }
                // Up (pushing the wheel away, or two fingers up) raises the level, whatever the scroll setting.
                let up = Double(e.scrollingDeltaY) * (e.isDirectionInvertedFromDevice ? -1 : 1)
                let steps = FaderLaw.scrollSteps(up, precise: e.hasPreciseScrollingDeltas, carry: &self.carry)
                if steps != 0 { self.onStep?(steps) }
                return nil
            }
        }

        deinit { if let m = monitor { NSEvent.removeMonitor(m) } }
    }
}
