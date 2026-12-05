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
    var color: Color = .white

    var body: some View {
        GeometryReader { g in
            let size = min(g.size.width, g.size.height)
            ZStack {
                // Housing: round, with a squared lobe at the upper left.
                RoundedRectangle(cornerRadius: size * 0.08).fill(Color(white: 0.07))
                    .frame(width: size * 0.5, height: size * 0.5)
                    .offset(x: -size * 0.22, y: -size * 0.22)
                Circle().fill(Color(white: 0.07)).frame(width: size, height: size)
                // The LED lens on the lobe.
                RoundedRectangle(cornerRadius: size * 0.02)
                    .fill(lit ? Color.white : Color(white: 0.22))
                    .frame(width: size * 0.16, height: size * 0.055)
                    .rotationEffect(.degrees(-45))
                    .offset(x: -size * 0.36, y: -size * 0.36)
                    .shadow(color: lit ? .white : .clear, radius: lit ? size * 0.04 : 0)
                    .shadow(color: lit ? .white.opacity(0.6) : .clear, radius: lit ? size * 0.1 : 0)
                // Chrome rim and the rubber top.
                Circle().stroke(Color(white: 0.55), lineWidth: size * 0.02).frame(width: size * 0.74, height: size * 0.74)
                Circle()
                    .fill(RadialGradient(colors: [Color(white: 0.24), Color(white: 0.03)], center: UnitPoint(x: 0.4, y: 0.35), startRadius: 2, endRadius: size * 0.4))
                    .frame(width: size * 0.66, height: size * 0.66)
                    .shadow(color: .black.opacity(0.7), radius: 5, y: 3)
            }
            .frame(width: size, height: size)
            .position(x: g.size.width / 2, y: g.size.height / 2)
        }
    }
}

/// A main knob with the pedal's light ring: bright white and glowing when
/// the block is on, grey when it is off.
struct GlowKnob: View {
    let lit: Bool
    var value: Double = 0
    /// The three block knobs sit in a light ring; MEMORY and PHONES do not.
    var ring = true
    /// PHONES/LINE has a white dot on its cap; the endless knobs have none.
    var dot = false

    static let warm = Color(red: 1.0, green: 0.97, blue: 0.88)

    var body: some View {
        GeometryReader { g in
            let s = min(g.size.width, g.size.height)
            ZStack {
                // Halo the light throws onto the red panel.
                Circle().fill(Self.warm.opacity(lit ? 0.55 : 0)).frame(width: s * 1.05, height: s * 1.05).blur(radius: s * 0.1)
                // Black socket.
                Circle().fill(Color(white: 0.06)).frame(width: s * 0.98, height: s * 0.98).opacity(ring ? 1 : 0)
                // Light ring: glowing when on, grey when off.
                Circle().fill(lit ? Self.warm : Color(white: 0.55)).frame(width: s * 0.86, height: s * 0.86)
                    .shadow(color: lit ? Self.warm : .clear, radius: s * 0.06)
                    .opacity(ring ? 1 : 0)
                // White collar under the knob; lit from below it merges with the ring
                // into one wide glowing band, unlit it shows inside a thin grey ring.
                Circle()
                    .fill(lit ? RadialGradient(colors: [Self.warm, Self.warm], center: .center, startRadius: 0, endRadius: s)
                              : RadialGradient(colors: [Color(white: 0.97), Color(white: 0.84)], center: .center, startRadius: s * 0.2, endRadius: s * 0.38))
                    .frame(width: s * 0.76, height: s * 0.76)
                    .shadow(color: .black.opacity(lit ? 0 : 0.35), radius: s * 0.02)
                // Black ribbed cap.
                Circle().fill(Color(white: 0.07)).frame(width: s * 0.54, height: s * 0.54)
                ForEach(0..<36, id: \.self) { i in
                    Rectangle().fill(Color(white: 0.24))
                        .frame(width: s * 0.012, height: s * 0.05)
                        .offset(y: -s * 0.245)
                        .rotationEffect(.degrees(Double(i) * 10))
                }
                Circle()
                    .fill(RadialGradient(colors: [Color(white: 0.2), Color(white: 0.03)], center: UnitPoint(x: 0.4, y: 0.35), startRadius: 1, endRadius: s * 0.25))
                    .frame(width: s * 0.42, height: s * 0.42)
                // Min and max marks printed on the panel beside PHONES/LINE.
                ForEach([-135.0, 135.0], id: \.self) { angle in
                    Circle().fill(Color.white.opacity(dot ? 0.9 : 0))
                        .frame(width: s * 0.08, height: s * 0.08)
                        .offset(y: -s * 0.56)
                        .rotationEffect(.degrees(angle))
                }
                Circle().fill(Color.white.opacity(dot ? 0.95 : 0))
                    .frame(width: s * 0.06, height: s * 0.06)
                    .offset(y: -s * 0.14)
                    .rotationEffect(.degrees(-135 + 270 * min(1, max(0, value))))
            }
            .frame(width: s, height: s)
            .position(x: g.size.width / 2, y: g.size.height / 2)
        }
    }
}

/// The pedal's play screen: memory badge and number, rainbow rules, the
/// preset name, and the three knob readouts with bars.
struct PedalHomeScreen: View {
    let device: VE22Device

    static let rainbow = LinearGradient(colors: [.red, .purple, .blue, .cyan, .green, .yellow, .orange], startPoint: .leading, endPoint: .trailing)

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
                    .foregroundColor(.white)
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
        .background(Color(white: 0.07))
    }

    private func header(_ h: CGFloat) -> some View {
        let user = device.current.hasPrefix("U")
        return HStack(alignment: .bottom, spacing: h * 0.025) {
            Text(user ? "u" : "P").font(.system(size: h * 0.09, weight: .black)).foregroundColor(.white)
                .frame(width: h * 0.12, height: h * 0.12)
                .background(BadgeShape().fill(user ? Color(red: 0.1, green: 0.35, blue: 0.95) : Color(red: 0.92, green: 0.12, blue: 0.12)))
            Text(String(device.current.dropFirst())).font(.system(size: h * 0.26, weight: .black)).foregroundColor(.white)
                .scaleEffect(x: 1.25, y: 1, anchor: .leading)
                .shadow(color: .white.opacity(0.35), radius: h * 0.01)
            if device.edited { Text("*").font(.system(size: h * 0.12, weight: .black)).foregroundColor(.white) }
            Spacer(minLength: 0)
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
                    Rectangle().fill(Color(white: 0.45))
                    Rectangle().fill(on ? Color.white : Color(white: 0.75)).frame(width: b.size.width * CGFloat(fraction))
                }
            }
            .frame(height: h * 0.045)
            .padding(.top, h * 0.01)
        }
        .foregroundColor(on ? .white : Color(white: 0.6))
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
            .frame(width: w * 0.24, height: h * 0.34)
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

    private func plainKnob(_ knob: VE22Knob, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, dot: Bool) -> some View {
        ZStack {
            GlowKnob(lit: false, value: knobValue(knob), ring: false, dot: dot)
            KnobHotspot(m: m, knob: knob, outlined: false)
        }
        .frame(width: size, height: size)
        .position(x: x, y: y)
    }

    private func glowKnob(_ knob: VE22Knob, _ block: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat) -> some View {
        ZStack {
            GlowKnob(lit: blockOn(block), value: knobValue(knob))
            KnobHotspot(m: m, knob: knob, outlined: false)
        }
        .frame(width: size, height: size)
        .position(x: x, y: y)
    }

    private func knobs(_ w: CGFloat, _ h: CGFloat) -> some View {
        ZStack {
            plainKnob(.phones, w * 0.13, h * 0.2, w * 0.08, dot: true)
            plainKnob(.memory, w * 0.6, h * 0.17, w * 0.08, dot: false)
            glowKnob(.harmony, "HARMONY", w * 0.6, h * 0.37, w * 0.11)
            glowKnob(.effect, "EFFECT", w * 0.73, h * 0.37, w * 0.11)
            glowKnob(.echo, "ECHO", w * 0.86, h * 0.37, w * 0.11)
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
                    FootswitchVisual(lit: m.device.footswitchLit(f))
                    FootswitchHotspot(m: m, footswitch: f, lit: false)
                }
                .frame(width: w * 0.16, height: w * 0.16)
                .position(x: w * [0.17, 0.5, 0.83][index], y: h * 0.78)
            }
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

/// The output — meters, master fader, trim, mute, bypass, mic gain and phones — to the right of the pedal.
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

/// Category and preset lists on a backlit screen, with the loaded name below.
struct FaceScreen: View {
    @ObservedObject var m: Studio
    @State private var tab = "pedal"
    @State private var category = "All"
    @State private var query = ""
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
        HStack(spacing: 0) {
            VStack(spacing: 6) {
                sideTab("library")
                sideTab("pedal")
                Spacer()
            }
            .padding(.top, 40)
            VStack(spacing: 0) {
                HStack {
                    Text("VE-22").font(.system(size: 22, weight: .black)).italic().foregroundColor(.white)
                    Text("STUDIO").font(.system(size: 13, weight: .heavy)).foregroundColor(Face.dim)
                    Spacer()
                    Circle().fill(m.audioRunning ? Face.led : Color.black.opacity(0.7)).frame(width: 9, height: 9)
                    Text(m.appMode == .software ? "virtual" : "pedal").font(.system(size: 13, weight: .semibold)).foregroundColor(Face.ink)
                }
                .padding(.horizontal, 6).padding(.bottom, 8)
                glass
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16).fill(LinearGradient(colors: [Color(white: 0.24), Color(white: 0.13)],
                                                                          startPoint: .top, endPoint: .bottom)))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.08)))
        .shadow(color: .black.opacity(0.5), radius: 8, y: 4)
    }

    private func sideTab(_ name: String) -> some View {
        Button(action: { tab = name }) {
            Text(name).font(.system(size: 11, weight: .semibold))
                .foregroundColor(tab == name ? Face.lcdInk : Face.ink)
                .frame(width: 58).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 3).fill(tab == name ? Color.white.opacity(0.85) : Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .padding(.trailing, 6)
    }

    private var glass: some View {
        ZStack {
            if tab == "library" {
                Face.lcd
                library
            } else {
                pedalScreen
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.black))
    }

    private var pedalScreen: some View {
        LCD(device: m.device)
            .aspectRatio(4.0 / 3.0, contentMode: .fit)
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
    }

    private var library: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    barTitle("category")
                    categoryList
                }
                .frame(width: 170)
                VStack(alignment: .leading, spacing: 4) {
                    searchBar
                    presetList
                }
            }
            nameBar
        }
        .padding(10)
    }

    private func barTitle(_ text: String) -> some View {
        HStack(spacing: 4) {
            Text(text).font(.system(size: 12, weight: .semibold)).foregroundColor(.white)
            Text("///").font(.system(size: 12, weight: .heavy)).italic().foregroundColor(.white.opacity(0.4))
            Spacer()
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Face.lcdBar)
    }

    private var categoryList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Self.categories, id: \.self) { c in
                    Button(action: { category = c }) {
                        HStack(spacing: 6) {
                            Image(systemName: c == "My presets" ? "person.crop.circle" : "folder")
                            Text(c == "All" || c == "My presets" ? c : VE22Names.category(c)).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(category == c ? .white : Face.lcdInk)
                        .padding(.vertical, 3).padding(.horizontal, 6)
                        .background(category == c ? Face.lcdBar : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Text("preset").font(.system(size: 12, weight: .semibold)).foregroundColor(.white)
            Text("///").font(.system(size: 12, weight: .heavy)).italic().foregroundColor(.white.opacity(0.4))
            Spacer()
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundColor(.white.opacity(0.8))
            TextField("search", text: $query).textFieldStyle(.plain).font(.system(size: 12)).foregroundColor(.white).frame(width: 120)
            if !query.isEmpty {
                Button(action: { query = "" }) { Image(systemName: "xmark.circle.fill").foregroundColor(.white.opacity(0.8)) }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Face.lcdBar)
    }

    private var presetList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(slots, id: \.self) { slot in row(slot).id(slot) }
                }
            }
            .onAppear { proxy.scrollTo(m.device.current, anchor: .center) }
        }
    }

    private func row(_ slot: String) -> some View {
        let loaded = m.device.current == slot
        let lit = loaded || highlighted == slot
        return HStack(spacing: 8) {
            Text(slot).font(.system(size: 11, design: .monospaced)).frame(width: 28, alignment: .leading).opacity(0.7)
            Text(m.device.memories[slot]?.name ?? "—").font(.system(size: 14, weight: .medium)).lineLimit(1)
            Spacer(minLength: 0)
            if loaded { Image(systemName: "speaker.wave.2.fill").font(.system(size: 10)) }
        }
        .foregroundColor(lit ? .white : Face.lcdInk)
        .padding(.vertical, 3).padding(.horizontal, 6)
        .background(lit ? Face.lcdBar.opacity(loaded ? 1 : 0.6) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { m.device.select(slot); m.scheduleSave() }
        .onTapGesture { highlighted = slot }
        .onDrag { NSItemProvider(object: slot as NSString) }
        .help("Double-click to load")
    }

    private var nameBar: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                barTitle("name")
                Button(action: { m.device.step(-1); m.scheduleSave() }) { Image(systemName: "arrowtriangle.left.fill") }
                    .buttonStyle(.plain).foregroundColor(Face.lcdInk).help("Previous preset")
                Button(action: { m.device.step(1); m.scheduleSave() }) { Image(systemName: "arrowtriangle.right.fill") }
                    .buttonStyle(.plain).foregroundColor(Face.lcdInk).help("Next preset")
                barTitle("info").frame(width: 150)
            }
            HStack(alignment: .lastTextBaseline) {
                Text(m.device.buffer.name).font(.system(size: 30, weight: .regular)).foregroundColor(Face.lcdInk).lineLimit(1)
                if m.device.edited { Text("edited").font(.system(size: 12, weight: .semibold)).foregroundColor(.orange) }
                Spacer()
                VStack(alignment: .trailing, spacing: 1) {
                    Text("memory \(m.device.current)")
                    Text("key \(VE22Catalog.keys[safe: m.device.value("HARMONY/KEY")] ?? "–")")
                }
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundColor(Face.lcdInk.opacity(0.75))
                .frame(width: 150, alignment: .trailing)
            }
        }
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
                    phones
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

    private var phones: some View {
        VStack(spacing: 2) {
            ZStack {
                FaceKnobCap(value: Double(m.device.phones) / 100)
                KnobHotspot(m: m, knob: .phones, outlined: false)
            }
            .frame(width: 46, height: 46)
            Text("phones").font(.system(size: 11, weight: .semibold)).foregroundColor(Face.ink)
            Text("\(m.device.phones)").font(.system(size: 10, weight: .bold).monospacedDigit()).foregroundColor(Face.dim)
        }
    }
}

/// The pedal's MEMORY knob and EXIT / MENU buttons, beside the screen.
struct FacePedalButtons: View {
    @ObservedObject var m: Studio

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 5) {
                ZStack {
                    GlowKnob(lit: false, value: Double(VE22Catalog.slots.firstIndex(of: m.device.current) ?? 0) / Double(max(1, VE22Catalog.slots.count - 1)), ring: false)
                    KnobHotspot(m: m, knob: .memory, outlined: false)
                }
                .frame(width: 62, height: 62)
                Text("MEMORY").font(.system(size: 11, weight: .heavy)).foregroundColor(.white)
            }
            HStack(spacing: 14) {
                pedalButton("EXIT", .exit, "EXIT • hold to lock")
                pedalButton("MENU", .menu, "MENU • press twice for DYNAMICS")
            }
        }
    }

    private func pedalButton(_ title: String, _ button: VE22Button, _ help: String) -> some View {
        VStack(spacing: 4) {
            ZStack {
                Circle().fill(RadialGradient(colors: [Color(white: 0.35), Color(white: 0.06)], center: .topLeading, startRadius: 1, endRadius: 26))
                    .shadow(color: .black.opacity(0.6), radius: 3, y: 2)
                PressHotspot(help: help, outlined: false) { m.button(button, released: $0) }
            }
            .frame(width: 32, height: 32)
            Text(title).font(.system(size: 10, weight: .heavy)).foregroundColor(.white)
        }
    }
}

/// The pedal's lower deck: HARMONY, EFFECT and ECHO, each knob above its footswitch. As on the pedal,
/// the footswitches are the largest controls (about 1.5× a knob with its light ring).
struct FacePedalDeck: View {
    @ObservedObject var m: Studio

    static let red = LinearGradient(colors: [Color(red: 0.86, green: 0.1, blue: 0.1), Color(red: 0.62, green: 0.05, blue: 0.06)],
                                    startPoint: .top, endPoint: .bottom)

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            column(.harmony, "HARMONY", .harmony, "HARMONY", "BYPASS")
            Spacer(minLength: 20)
            column(.effect, "EFFECT", .effect, "▼ EFFECT", "LOOP: HOLD")
            Spacer(minLength: 20)
            column(.echo, "ECHO", .echo, "▲ ECHO", "MEMORY / MANUAL")
        }
        .padding(.horizontal, 56).padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Self.red))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black.opacity(0.4), lineWidth: 2))
    }

    private func column(_ knob: VE22Knob, _ block: String, _ f: VE22Footswitch, _ title: String, _ hint: String) -> some View {
        VStack(spacing: 6) {
            mainKnob(knob, block)
            Spacer(minLength: 10)
            ZStack {
                FootswitchVisual(lit: m.device.footswitchLit(f))
                FootswitchHotspot(m: m, footswitch: f, lit: false)
            }
            .frame(width: 112, height: 112)
            Text(title).font(.system(size: 12, weight: .heavy)).foregroundColor(.white)
            Text(hint).font(.system(size: 9, weight: .semibold)).foregroundColor(.white.opacity(0.75))
        }
        .frame(width: 140)
    }

    /// HARMONY, EFFECT and ECHO with the pedal's light rings.
    private func mainKnob(_ knob: VE22Knob, _ block: String) -> some View {
        let id = VE22Catalog.playParameter(block: block, type: m.device.choice("\(block)/TYPE"))
        let r = m.device.range(id)
        let f = r.upperBound > r.lowerBound ? Double(m.device.value(id) - r.lowerBound) / Double(r.upperBound - r.lowerBound) : 0
        return VStack(spacing: 5) {
            ZStack {
                GlowKnob(lit: m.device.value("\(block)/SW") == 1 && !m.device.bypass, value: f)
                KnobHotspot(m: m, knob: knob, outlined: false)
            }
            .frame(width: 74, height: 74)
            Text(block).font(.system(size: 10, weight: .heavy)).foregroundColor(.white)
                .padding(.horizontal, 12).padding(.vertical, 2)
                .background(Capsule().fill(Color.black.opacity(0.85)))
        }
    }
}

/// The pedal: its screen, MEMORY / EXIT / MENU, and the knobs over the footswitches, drawn at a fixed
/// size and scaled to fit. Block settings are in `SettingsSection` (left), the output in `OutputSection` (right).
struct Faceplate: View {
    @ObservedObject var m: Studio
    static let width: CGFloat = 860
    static let height: CGFloat = 660

    var body: some View {
        VStack(spacing: 14) {
            HStack(alignment: .center, spacing: 18) {
                FacePedalButtons(m: m).frame(width: 142)
                FaceScreen(m: m).frame(width: 640, height: 330)
            }
            FacePedalDeck(m: m).frame(height: 256)
        }
        .padding(.horizontal, 30).padding(.vertical, 20)
        .frame(width: Self.width, height: Self.height)
        .background(plate)
    }

    private var plate: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22).fill(Face.plate)
            RoundedRectangle(cornerRadius: 22).stroke(Color.white.opacity(0.1), lineWidth: 1)
            VStack {
                HStack { screw; Spacer(); screw }
                Spacer()
                HStack { screw; Spacer(); screw }
            }
            .padding(10)
        }
        .shadow(color: .black.opacity(0.45), radius: 16, y: 8)
    }

    private var screw: some View {
        Circle().fill(RadialGradient(colors: [Color(white: 0.5), Color(white: 0.15)], center: .topLeading, startRadius: 1, endRadius: 10))
            .frame(width: 13, height: 13)
            .overlay(Rectangle().fill(Color.black.opacity(0.6)).frame(width: 8, height: 1.5).rotationEffect(.degrees(35)))
    }
}

// MARK: - Plug-in window
//
// Play fills the whole window like an instrument plug-in: one top bar with
// the preset and page buttons, the faceplate, and a thin status line.

struct PluginWindow: View {
    @ObservedObject var m: Studio
    private let meters = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            PluginTopBar(m: m)
            HStack(alignment: .top, spacing: 12) {
                SettingsSection(m: m).frame(width: 300)
                GeometryReader { g in
                    let s = min(g.size.width / Faceplate.width, g.size.height / Faceplate.height)
                    Faceplate(m: m)
                        .frame(width: Faceplate.width, height: Faceplate.height)
                        .scaleEffect(s, anchor: .topLeading)
                        .frame(width: Faceplate.width * s, height: Faceplate.height * s, alignment: .topLeading)
                        .frame(width: g.size.width, height: g.size.height, alignment: .top)
                }
                OutputSection(m: m).frame(width: 330)
            }
            .padding(14)
            ProtectionBanner(m: m).padding(.horizontal, 14)
            if m.appMode == .software {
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
            }
            Spacer(minLength: 8)
            pill(.harmony, "Harmony")
            pill(.effect, "Effect")
            pill(.echo, "Echo")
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
                        stepper("Key", VE22Catalog.keys[safe: m.device.value("HARMONY/KEY")] ?? "–", "HARMONY/KEY")
            stepper("BPM", "\(m.device.value("MEMORY SETTING/BPM"))", "MEMORY SETTING/BPM")
        }
        .font(.system(size: 11)).foregroundColor(Face.dim)
        .padding(.horizontal, 16).padding(.vertical, 5)
        .background(Color.black.opacity(0.5))
    }

    /// One of the pedal's three main knobs, as a small pill like a macro control.
    private func pill(_ knob: VE22Knob, _ title: String) -> some View {
        let block = title.uppercased()
        let id = VE22Catalog.playParameter(block: block, type: m.device.choice("\(block)/TYPE"))
        let r = m.device.range(id)
        let f = r.upperBound > r.lowerBound ? Double(m.device.value(id) - r.lowerBound) / Double(r.upperBound - r.lowerBound) : 0
        return HStack(spacing: 8) {
            Image(systemName: "arrow.up.and.down.and.arrow.left.and.right").font(.system(size: 10))
            Text(title).font(.system(size: 12, weight: .medium)).foregroundColor(Face.ink).frame(width: 56, alignment: .leading)
            ZStack {
                Circle().stroke(Color.white.opacity(0.12), lineWidth: 3)
                Circle().trim(from: 0, to: 0.75 * f).stroke(Face.led, style: StrokeStyle(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(135))
                KnobHotspot(m: m, knob: knob, outlined: false)
            }
            .frame(width: 20, height: 20)
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(Capsule().fill(Color.white.opacity(0.07)))
        .help("The pedal's \(title.uppercased()) knob: drag to turn")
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

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Text("VE-22").font(.system(size: 24, weight: .black)).italic().foregroundColor(.white)
                Text("STUDIO").font(.system(size: 13, weight: .heavy)).foregroundColor(Theme.accent)
            }
            .padding(.trailing, 8)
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
                page("waveform", "AUDIO", "Audio")
                page("gearshape.fill", "SYS", "Settings")
            }
            VStack(spacing: 2) {
                ZStack {
                    FaceKnobCap(value: Double(m.device.phones) / 100)
                    KnobHotspot(m: m, knob: .phones, outlined: false)
                }
                .frame(width: 30, height: 30)
                Text("Output").font(.system(size: 9, weight: .semibold)).foregroundColor(Face.ink)
            }
            .help("PHONES/LINE level: drag to turn")
            listen
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(LinearGradient(colors: [Color(white: 0.16), Color(white: 0.09)], startPoint: .top, endPoint: .bottom))
        .sheet(isPresented: $showSave) { SaveSheet(m: m, isPresented: $showSave) }
    }

    private var presetBox: some View {
        box {
            Text(m.device.current).font(.system(size: 12, weight: .heavy, design: .monospaced))
                .foregroundColor(Face.lcdInk).padding(.horizontal, 6).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.85)))
            Text(m.device.buffer.name).font(.system(size: 18, weight: .semibold)).foregroundColor(.white).lineLimit(1)
                .frame(width: 220, alignment: .leading)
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
            MicModeSwitch(m: m, width: 150)
            NoiseQuickToggle(m: m)
            LowDelayToggle(m: m)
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
            Text(title).font(.system(size: 12, weight: .heavy))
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
                Button(action: { m.setMasterMuted(!m.masterMuted) }) {
                    Text("M").font(.system(size: 11, weight: .black))
                        .foregroundColor(m.masterMuted ? .white : Face.ink)
                        .frame(width: 20, height: 18)
                        .background(RoundedRectangle(cornerRadius: 4).fill(m.masterMuted ? Color.red : Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .help(m.masterMuted ? "Muted. Click to unmute (⌘⇧M)." : "Mute the output (⌘⇧M): fades out in 10 ms.")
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
