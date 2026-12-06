import SwiftUI
import AVFoundation
import AppKit
import UniformTypeIdentifiers

// The app window: grouped sidebar, header with the current preset and quick
// actions, and the Presets page for browsing, building, importing,
// exporting and sending presets.

@main struct VE22App: App {
    init() {
        // Crash and freeze reporting (CrashWatch.swift), before anything else can go wrong.
        let headless = ["--plugintest-one", "--plugintest-chain", "--plugintest-list", "--sizecheck-one", "--sizecheck-list"].contains(where: CommandLine.arguments.contains)
        // Automated test runs make no sound (Studio.silentTests): everything sent to the output is silence.
        LoopTest.startSilent = Studio.silentTests
        CrashWatch.shared.start(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "", headless: headless)
        if !headless && CommandLine.arguments.count > 1 {
            for r in CrashWatch.shared.found { print("{\"previousProblem\": \"\(r.summary.replacingOccurrences(of: "\"", with: "'"))\"}") }
        }
        // `VE22Studio --selftest [seconds]`: runs input monitoring, prints a JSON
        // report of the mic and audio path to the terminal, and quits.
        if let i = CommandLine.arguments.firstIndex(of: "--selftest") {
            let seconds = CommandLine.arguments.dropFirst(i + 1).first.flatMap(Double.init) ?? 6
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { Studio.shared.runSelfTest(seconds: seconds) }
        }
        // `VE22Studio --chaintest [--parts 1,2,4] [--plugins "Orion,L2"]`: the chain test (ChainTest.swift).
        if CommandLine.arguments.contains("--chaintest") {
            let args = CommandLine.arguments
            func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { args.dropFirst($0 + 1).first } }
            let parts = Set((value("--parts") ?? "1,2,3,4,5,6,7,8,9").split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) })
            let names = (value("--plugins") ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { Studio.shared.runChainTest(parts: parts, names: names, quit: true) }
        }
        // One plug-in or chain per launch, with no window (scripts/plugin-sweep.py runs these).
        if ["--plugintest-one", "--plugintest-chain", "--plugintest-list", "--hovertest", "--settingstimetest", "--feedbacktest", "--noisetest", "--recordtest"].contains(where: CommandLine.arguments.contains) {
            NSApplication.shared.setActivationPolicy(.prohibited)
        }
        // `VE22Studio --plugwintest`: opens Apple plug-ins' windows through `PluginWindows.makeWindow`, prints
        // built-in size, zoom and window size, checks a resize keeps the zoom, and saves snapshots. Saves no zoom.
        if CommandLine.arguments.contains("--plugwintest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { PluginWindows.selfTest() }
        }
        // `VE22Studio --boardtest`: the Pedalboard with FabFilter Pro-Q 3 and Klanghelm MJUCjr (not saved).
        if CommandLine.arguments.contains("--auxtest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { AuxRack.selfTest() }
        }
        if CommandLine.arguments.contains("--dawsendtest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { DAWSend.selfTest() }
        }
        if CommandLine.arguments.contains("--boardtest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { Pedalboard.selfTest() }
        }
        // `VE22Studio --sizecheck-list` / `--sizecheck-one ID`: how each plug-in can be resized, learnt and saved
        // (scripts/size-check.py runs one launch per plug-in). The check window shows briefly, top left.
        if CommandLine.arguments.contains("--sizecheck-list") {
            NSApplication.shared.setActivationPolicy(.prohibited)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { PluginSizeCheck.list() }
        } else if let i = CommandLine.arguments.firstIndex(of: "--sizecheck-one"), let id = CommandLine.arguments.dropFirst(i + 1).first {
            NSApplication.shared.setActivationPolicy(.accessory)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { PluginSizeCheck.one(id) }
        }
        if CommandLine.arguments.contains("--plugintest-list") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { Studio.shared.runPluginSweep(maxPlugins: nil, listOnly: true) }
        } else if let i = CommandLine.arguments.firstIndex(of: "--plugintest-one"), let id = CommandLine.arguments.dropFirst(i + 1).first {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { Studio.shared.runPluginSweep(maxPlugins: nil, only: id) }
        } else if let i = CommandLine.arguments.firstIndex(of: "--plugintest-chain"), let ids = CommandLine.arguments.dropFirst(i + 1).first {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { Studio.shared.runPluginSweep(maxPlugins: nil, chainIDs: ids.components(separatedBy: ",")) }
        } else if let i = CommandLine.arguments.firstIndex(of: "--plugintest-all") {
            let limit = CommandLine.arguments.dropFirst(i + 1).first.flatMap(Int.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { Studio.shared.runPluginSweep(maxPlugins: limit) }
        } else if CommandLine.arguments.contains("--plugintest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { Studio.shared.runPluginTestOnly() }
        }
        // `VE22Studio --noisetest`: noise removal on fan noise and a voice, offline (also part of --selftest).
        if CommandLine.arguments.contains("--noisetest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NoiseReducer.selfTest(); fflush(stdout); _exit(0) }
        }
        // `VE22Studio --feedbacktest`: the feedback guard on made-up signals (silent, no audio devices).
        if CommandLine.arguments.contains("--feedbacktest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { FeedbackGuard.selfTest(); fflush(stdout); _exit(0) }
        }
        if CommandLine.arguments.contains("--outputtest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let ring = AudioRing.selfTest()
                let line: [String: Any] = ["check": "hand-off buffer: identical sides stay identical while it follows the clocks", "pass": ring.ok, "detail": ring.detail]
                if let d = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]), let t = String(data: d, encoding: .utf8) { print(t) }
                OutputFinish.selfTest(); fflush(stdout); _exit(0)
            }
        }
        // `VE22Studio --livetest`: Live and Record on the real audio path, silent (needs `open` for the mic).
        if CommandLine.arguments.contains("--livetest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { Studio.shared.runLiveTest() }
        }
        // `VE22Studio --recordtest`: the background recorder offline (no audio device), and the outputs Live would offer.
        if CommandLine.arguments.contains("--recordtest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                TakeRecorder.selfTest { check, ok, detail in
                    let line: [String: Any] = ["check": check, "pass": ok, "detail": detail]
                    if let d = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]), let t = String(data: d, encoding: .utf8) { print(t) }
                }
                for o in Studio.shared.liveOutputs { print("{\"liveOutput\": \"\(o.name)\", \"kind\": \"\(o.kind.rawValue)\", \"pair\": \(o.pair)}") }
                fflush(stdout)
                _exit(0)
            }
        }
        // `VE22Studio --settingstimetest`: how long each Settings page takes to appear (build, lay out, draw), in a
        // window the size of the app's, Header and sidebar included. Nothing is saved.
        if CommandLine.arguments.contains("--settingstimetest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                let m = Studio.shared
                let size = CGSize(width: 1280, height: 800)
                let w = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
                let pages = ["HARMONY", "EFFECT", "ECHO", "DYNAMICS", "MEMORY SETTING", "MIC", "Graphics", "Updates", "Learn Device"] + Navigation.settingsPages.sorted()
                var seen = Set<String>()
                for page in pages where seen.insert(page).inserted {
                    m.page = page
                    // The work behind the rows, without any views.
                    var c = [Double](repeating: 0, count: 6)
                    var t = CFAbsoluteTimeGetCurrent()
                    func lap(_ i: Int) { let n = CFAbsoluteTimeGetCurrent(); c[i] += n - t; t = n }
                    let ps = m.device.visible(in: page); lap(0)
                    _ = VE22Catalog.parameters(in: page).map { $0.scope }; lap(1)
                    for p in ps {
                        _ = VE22Names.label(p); lap(2)
                        _ = VE22Names.display(m.device, p); lap(3)
                        _ = m.device.range(p.id); lap(4)
                        _ = m.device.value(p.id); lap(5)
                    }
                    print(String(format: "{\"page\": \"%@\", \"rows\": %d, \"visibleMs\": %.0f, \"scopesMs\": %.0f, \"labelMs\": %.0f, \"displayMs\": %.0f, \"rangeMs\": %.0f, \"valueMs\": %.0f}", page, ps.count, c[0]*1000, c[1]*1000, c[2]*1000, c[3]*1000, c[4]*1000, c[5]*1000))
                    let t0 = CFAbsoluteTimeGetCurrent()
                    let host = NSHostingView(rootView: HStack(spacing: 0) {
                        Sidebar(m: m).frame(width: 210)
                        VStack(spacing: 0) { Header(m: m); ScrollView { SettingsView(m: m).padding(20) } }
                    }.frame(width: size.width, height: size.height))
                    host.frame = CGRect(origin: .zero, size: size)
                    w.contentView = host
                    host.layoutSubtreeIfNeeded()
                    let t1 = CFAbsoluteTimeGetCurrent()
                    host.display()
                    let t2 = CFAbsoluteTimeGetCurrent()
                    // Then a second appearance (SwiftUI caches what it can).
                    let again = NSHostingView(rootView: SettingsView(m: m).frame(width: 1000, height: 760))
                    again.frame = CGRect(x: 0, y: 0, width: 1000, height: 760)
                    w.contentView = again
                    again.layoutSubtreeIfNeeded(); again.display()
                    let t3 = CFAbsoluteTimeGetCurrent()
                    print(String(format: "{\"page\": \"%@\", \"layoutMs\": %.0f, \"drawMs\": %.0f, \"settingsOnlyMs\": %.0f}", page, (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000))
                    fflush(stdout)
                }
                _exit(0)
            }
        }
        // `VE22Studio --hovertest`: draws the hover card of a few plug-ins (one that passed, a stereo
        // version, a UAD-2 one) to PNGs in the temporary folder, to check what the card shows.
        if CommandLine.arguments.contains("--hovertest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                let m = Studio.shared
                if m.audioDevices.isEmpty { m.refreshDevices() }
                m.syncInputChannels()
                let picks = [m.plugins.first { PluginLicenses.skipReason($0) == nil && m.pluginTestResult($0)?.status == "pass" && PluginInfo.icon($0) != nil },
                             m.plugins.first { PluginLicenses.channelReason($0) != nil },
                             m.plugins.first { PluginInfo.needsUADHardware($0) }].compactMap { $0 }
                for (n, p) in picks.enumerated() {
                    let view = NSHostingView(rootView: PluginHoverCard(plugin: p, m: m).background(Color(NSColor.windowBackgroundColor)))
                    view.frame = CGRect(origin: .zero, size: view.fittingSize)
                    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ve22-hover-\(n).png")
                    try? rep.representation(using: .png, properties: [:])?.write(to: url)
                    print("{\"plugin\": \"\(p.name)\", \"card\": \"\(url.path)\"}")
                }
                // The Play page's output section, and the whole Play page at the window's minimum size and at
                // 1440×900, with example meter levels so the meters show.
                m.sourceLevel = 0.2; m.outLeftLevel = 0.35; m.outRightLevel = 0.33
                func draw<V: View>(_ v: V, _ size: CGSize, _ name: String) {
                    let host = NSHostingView(rootView: v.frame(width: size.width, height: size.height).background(Color(white: 0.06)))
                    host.frame = CGRect(origin: .zero, size: size)
                    let w = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
                    w.contentView = host
                    host.layoutSubtreeIfNeeded()
                    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
                    host.layoutSubtreeIfNeeded()
                    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
                    host.cacheDisplay(in: host.bounds, to: rep)
                    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ve22-\(name).png")
                    try? rep.representation(using: .png, properties: [:])?.write(to: url)
                    let frames = ScrollSteps.frames.map { "\"\($0.key)\": \"\(Int($0.value.minX)),\(Int($0.value.minY)) \(Int($0.value.width))x\(Int($0.value.height))\"" }.sorted().joined(separator: ", ")
                    print("{\"\(name)\": \"\(url.path)\"" + (frames.isEmpty ? "" : ", " + frames) + "}")
                    ScrollSteps.frames = [:]
                }
                draw(OutputSection(m: m), CGSize(width: 330, height: 1100), "output")
                draw(GraphicsSettingsView(m: m).padding(20).background(Color(NSColor.windowBackgroundColor)), CGSize(width: 760, height: 640), "graphics")
                // The right column with Live and Record on (display only: no audio, no device settings).
                m.live.on = true
                m.live.output = LiveOutput(deviceUID: "x", deviceName: "Built-in Output", pair: 0, name: "MacBook headphone jack", kind: .jack)
                m.live.meter = 0.3; m.live.note = "Your interface's monitor knob controls the level to the mixer. Set it where you set it during sound check and leave it there."
                m.recording.on = true; m.recording.started = Date().addingTimeInterval(-83); m.recording.dryPeak = 0.12; m.recording.wetPeak = 0.4
                draw(OutputSection(m: m), CGSize(width: 330, height: 760), "output-live")
                m.recording = RecordingUI(); m.recording.lastFiles = [URL(fileURLWithPath: "/x/2026-12-04 21.30.00 Dry.wav")]
                m.recording.message = "Saved 2026-12-04 21.30.00 Dry.wav and 2026-12-04 21.30.00 Processed.wav in Documents ▸ VE22 Studio ▸ Recordings."
                draw(OutputSection(m: m), CGSize(width: 330, height: 1300), "output-saved")
                m.live = LiveUI(); m.recording = RecordingUI()
                draw(PluginWindow(m: m), CGSize(width: 1040, height: 720), "play-1040x720")
                draw(PluginWindow(m: m), CGSize(width: 1440, height: 900), "play-1440x900")
                // The pedal alone at the photo's size, with all three blocks on (lit rings) — in memory only, never saved.
                draw(Faceplate(m: m), CGSize(width: Faceplate.width, height: Faceplate.height), "pedal-off")
                for b in ["HARMONY", "EFFECT", "ECHO"] { m.device.set("\(b)/SW", 1) }
                draw(Faceplate(m: m), CGSize(width: Faceplate.width, height: Faceplate.height), "pedal-on")
                fflush(stdout)
                _exit(0)
            }
        }
        // `VE22Studio --freezetest`: blocks the window for 7 s, to check freeze reporting.
        if CommandLine.arguments.contains("--freezetest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                CrashWatch.shared.note("Freeze test (blocking the window for 7 s)")
                Thread.sleep(forTimeInterval: 7)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { exit(0) }
        }
        // `VE22Studio --checklist`: the testing checklist items that need no clicking.
        if CommandLine.arguments.contains("--checklist") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { Studio.shared.runChecklist() }
        }
    }

    var body: some Scene {
        WindowGroup { Dashboard().preferredColorScheme(.dark) }
    }
}

/// The big "Talk now…" countdown while Check audio or the mic test listens, with a live level meter.
struct TalkNowOverlay: View {
    @ObservedObject var m: Studio

    private var active: Bool { m.checking || m.deviceTest == .getReady || m.deviceTest == .recording }
    private var listening: Bool { m.checking ? m.checkListening : m.deviceTest == .recording }
    private var seconds: Int { m.checking ? m.checkSecondsLeft : m.deviceTestSecondsLeft }
    private var level: Float { m.checking ? m.sourceLevel : m.deviceTestLevel }

    var body: some View {
        Group {
            if active {
                VStack(spacing: 10) {
                    Image(systemName: listening ? "mic.fill" : "bell.fill")
                        .font(.system(size: 40)).foregroundColor(listening ? .orange : .secondary)
                    Text(listening ? "Talk now…" : "Get ready…").font(.system(size: 46, weight: .bold))
                    Text(listening ? "\(seconds)" : " ")
                        .font(.system(size: 84, weight: .heavy, design: .rounded).monospacedDigit())
                    LevelBar(level: listening ? level : 0).frame(width: 280, height: 12)
                    Text(listening ? "Talk, sing or clap into the mic" : "Listening starts after the chime")
                        .font(.title3).foregroundColor(.secondary)
                    Button("Stop") { if m.checking { m.finishCheck(note: "Stopped early.") } else { m.finishMicTest() } }
                }
                .padding(36)
                .background(RoundedRectangle(cornerRadius: 22).fill(Color.black.opacity(0.85)))
                .shadow(radius: 20)
            }
        }
    }
}

/// A horizontal mic meter: −60 to 0 dBFS, green, then yellow, red near the top.
struct LevelBar: View {
    var level: Float

    private var fraction: CGFloat {
        guard level > 0 else { return 0 }
        return CGFloat(max(0, min(1, (20 * log10(Double(level)) + 60) / 60)))
    }

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12))
                Capsule().fill(fraction > 0.9 ? Color.red : fraction > 0.75 ? Color.yellow : Color.green)
                    .frame(width: g.size.width * fraction)
            }
        }
    }
}

// MARK: - Navigation

struct NavItem: Hashable {
    let page: String
    let title: String
    let icon: String
}

struct NavSection {
    let title: String
    let items: [NavItem]
}

enum Navigation {
    /// The main places, always visible.
    static let primary: [NavItem] = [
        NavItem(page: "Play", title: "Play", icon: "play.circle.fill"),
        NavItem(page: "Presets", title: "Presets", icon: "square.stack.3d.up.fill"),
        NavItem(page: "Chain", title: "Vocal chain", icon: "square.stack.3d.forward.dottedline"),
        NavItem(page: "Audio", title: "Audio", icon: "waveform"),
        NavItem(page: "Settings", title: "Settings", icon: "gearshape.fill")
    ]

    /// Every page inside Settings.
    static var settingsPages: Set<String> { Set(sections.flatMap { $0.items.map { $0.page } }) }

    /// Detailed pedal settings, shown inside Settings. Sections marked
    /// `more` start collapsed.
    static let sections: [NavSection] = [
        NavSection(title: "Sound", items: [
            NavItem(page: "HARMONY", title: "Harmony", icon: "person.3"),
            NavItem(page: "EFFECT", title: "Effect", icon: "wand.and.stars"),
            NavItem(page: "ECHO", title: "Echo", icon: "dot.radiowaves.right"),
            NavItem(page: "DYNAMICS", title: "Dynamics & EQ", icon: "speedometer"),
            NavItem(page: "MEMORY SETTING", title: "Level & tempo", icon: "slider.vertical.3"),
            NavItem(page: "MIC", title: "Mic", icon: "mic")
        ]),
        NavSection(title: "Pedal", items: [
            NavItem(page: "MEMORY PEDAL", title: "Footswitch (memory mode)", icon: "switch.2"),
            NavItem(page: "MANUAL PEDAL", title: "Footswitches (manual mode)", icon: "switch.2"),
            NavItem(page: "LOOP", title: "Looper", icon: "repeat"),
            NavItem(page: "OUTPUT", title: "Output", icon: "speaker.wave.2")
        ]),
        NavSection(title: "Accessories", items: [
            NavItem(page: "CTL 1,2/EXP", title: "Footswitches & expression", icon: "gamecontroller"),
            NavItem(page: "EXP HOLD", title: "Expression hold", icon: "hand.raised")
        ]),
        NavSection(title: "More", items: [
            NavItem(page: "ASSIGN", title: "Assign", icon: "link"),
            NavItem(page: "MEMORY EXTENT", title: "Memory range", icon: "list.number"),
            NavItem(page: "DISPLAY", title: "Display", icon: "display"),
            NavItem(page: "USB", title: "USB", icon: "cable.connector"),
            NavItem(page: "Pedal", title: "Pedal controls", icon: "slider.horizontal.3"),
            NavItem(page: "Learn Device", title: "Learn the pedal", icon: "antenna.radiowaves.left.and.right"),
            NavItem(page: "Graphics", title: "Graphics & plug-in windows", icon: "rectangle.on.rectangle"),
            NavItem(page: "Updates", title: "Updates", icon: "arrow.down.circle")
        ])
    ]

    /// Pages that only apply to the physical pedal.
    static let hardwareOnly: Set<String> = ["Learn Device", "USB"]

    static func title(of page: String) -> String {
        (primary + sections.flatMap { $0.items }).first { $0.page == page }?.title ?? page
    }
}

struct Dashboard: View {
    @ObservedObject var m = Studio.shared
    private let tick = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        Group {
            if m.page == "Play" { PluginWindow(m: m) } else { pages }
        }
        .frame(minWidth: 1040, minHeight: 720)
        .overlay(TalkNowOverlay(m: m))
        .overlay(CrashBanner(m: m), alignment: .top)
        .onAppear {
            m.reportCrashes()
            if m.page == "Memories" { m.page = "Play" }
            m.startConnectionMonitor()
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { m.requestMicrophoneAccess() }
            m.resumeAfterMicRestart()
            m.checkLicenses(); m.syncInputChannels()
            m.checkUpdate()
            m.shareOnLaunch()
            DAWSend.shared.setUpOwnDeviceIfNeeded()
        }
        .onReceive(tick) { _ in m.tick() }
        .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
            m.importDropped(providers)
            return true
        }
    }

    private var pages: some View {
        HStack(spacing: 0) {
            Sidebar(m: m).frame(width: 210)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Header(m: m)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        content
                        Spacer(minLength: 12)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        if Navigation.settingsPages.contains(m.page) {
            SettingsView(m: m)
        } else {
            mainContent
        }
    }

    @ViewBuilder private var mainContent: some View {
        switch m.page {
        case "Play": PlayView(m: m)
        case "Pedal":
            if m.appMode == .software {
                HStack {
                    Image(systemName: "waveform.circle.fill").foregroundColor(.accentColor)
                    Text(m.audioRunning ? "Virtual VE-22 is playing: \(m.audioStatus)" : "Virtual VE-22: press Audio off/on at the top to play your mic through it.")
                        .font(.callout)
                }
            }
            RenderedPedal(m: m).frame(maxWidth: 900)
            ControlSurface(m: m)
        case "Presets", "Memories": PresetsView(m: m)
        case "Audio": AudioView(m: m)
        case "Chain": ChainView(m: m)
        case "Learn Device": LearnView(m: m)
        case "Updates": UpdatesView(m: m)
        case "Graphics": GraphicsSettingsView(m: m)
        default: BlockEditor(m: m, block: m.page)
        }
    }
}

struct Sidebar: View {
    @ObservedObject var m: Studio

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("VE-22 Studio").font(.title2.bold())
                    Text(m.appMode == .hardware ? "Hardware • VE-22 pedal" : "Software • Virtual VE-22")
                        .font(.caption.bold()).foregroundColor(m.appMode == .hardware ? .orange : Theme.accent)
                }
                .padding(.horizontal, 10)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Navigation.primary, id: \.self) { item in row(item, large: true) }
                }
                Spacer(minLength: 0)
                Text("Version \(m.installedVersion)").font(.caption2).foregroundColor(.secondary).padding(.horizontal, 10)
            }
            .padding(.vertical, 16).padding(.horizontal, 6)
        }
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.6))
    }

    private func selected(_ item: NavItem) -> Bool {
        item.page == m.page || (item.page == "Settings" && Navigation.settingsPages.contains(m.page))
    }

    private func row(_ item: NavItem, large: Bool) -> some View {
        Button(action: { m.page = item.page == "Settings" ? m.lastSettingsPage : item.page }) {
            HStack(spacing: 10) {
                Image(systemName: item.icon).font(large ? .title3 : .body).frame(width: 24)
                    .foregroundColor(selected(item) ? .white : (large ? Theme.accent : .secondary))
                Text(item.title).font(large ? .headline : .callout)
                Spacer()
            }
            .padding(.vertical, large ? 9 : 5).padding(.horizontal, 10)
            .background(RoundedRectangle(cornerRadius: 10).fill(selected(item) ? Theme.accent : Color.clear))
            .foregroundColor(selected(item) ? .white : .primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct Header: View {
    @ObservedObject var m: Studio

    var body: some View {
        HStack(spacing: 14) {
            if Navigation.settingsPages.contains(m.page) {
                Text("Settings").font(.title2.bold()).foregroundColor(.secondary)
                Image(systemName: "chevron.right").foregroundColor(.secondary)
            }
            Text(Navigation.title(of: m.page)).font(.title2.bold())
            Spacer()
            MonitorWarning(m: m)
            HStack(spacing: 2) {
                InputMonitorButton(m: m)
                DeviceMenu(m: m)
            }
            MicModeSwitch(m: m, width: 160)
            NoiseQuickToggle(m: m)
            LowDelayToggle(m: m)
            Picker("Mode", selection: Binding(get: { m.appMode }, set: { m.setAppMode($0) })) {
                ForEach(AppMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 200)
            .help("Hardware: use your VE-22. Software: the virtual VE-22 runs on this Mac, no pedal needed.")
            if m.appMode == .hardware {
                Circle().fill(m.status.contains("verified") || m.status.contains("connected") ? Color.green : Color.secondary)
                    .frame(width: 9, height: 9).help(m.status)
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 12)
    }
}

// MARK: - Presets

enum PresetFilter: String, CaseIterable {
    case all = "All"
    case mine = "My presets"
    case factory = "Factory"
    case library = "Library"
}

enum PresetAction { case none, save }

struct PresetCard: View {
    let slot: String
    let name: String
    let detail: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Text(slot).font(.caption.monospaced()).foregroundColor(selected ? .white.opacity(0.8) : .secondary)
                Text(name).font(.callout.bold()).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Text(detail).font(.caption2).lineLimit(1).foregroundColor(selected ? .white.opacity(0.85) : .secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, minHeight: 92, maxHeight: 92, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 14).fill(selected ? Theme.accent : Color(nsColor: .controlBackgroundColor)))
            .foregroundColor(selected ? .white : .primary)
            .shadow(color: .black.opacity(selected ? 0.25 : 0.08), radius: 5, y: 2)
        }
        .buttonStyle(.plain)
    }
}

struct PresetsView: View {
    @ObservedObject var m: Studio
    @State private var query = ""
    @State private var filter = PresetFilter.all

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TextField("Search presets", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 280)
                    Picker("", selection: $filter) {
                        ForEach(PresetFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 340)
                }
                if filter == .library { libraryGrid } else { presetGrid }
            }
            PresetInspector(m: m).frame(width: 330)
        }
    }

    private var columns: [GridItem] { [GridItem(.adaptive(minimum: 140), spacing: 10)] }

    private func summary(_ patch: VE22Patch?) -> String {
        guard let patch = patch else { return "" }
        let on = ["HARMONY", "EFFECT", "ECHO"].filter { patch.value("\($0)/SW") == 1 }
            .map { VE22Names.value(patch.choice("\($0)/TYPE"), block: $0) }
        return on.isEmpty ? "Dry" : on.joined(separator: " • ")
    }

    private var presetGrid: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(VE22Catalog.slots.filter(matches), id: \.self) { slot in
                PresetCard(slot: slot, name: m.device.memories[slot]?.name ?? "—", detail: summary(m.device.memories[slot]),
                           selected: m.device.current == slot) {
                    m.device.select(slot)
                    m.scheduleSave()
                }
            }
        }
    }

    private var libraryGrid: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(Array(m.library.enumerated()), id: \.offset) { index, patch in
                PresetCard(slot: "Library", name: patch.name, detail: summary(patch), selected: false) { m.loadFromLibrary(patch) }
                    .contextMenu { Button("Remove from library") { m.removeFromLibrary(at: index) } }
            }
        }
        .overlay(Group {
            if m.library.isEmpty { Text("Presets you save to your library or import appear here.").foregroundColor(.secondary) }
        })
    }

    private func matches(_ slot: String) -> Bool {
        let patch = m.device.memories[slot]
        switch filter {
        case .mine: if !(patch?.origin == .user || patch?.origin == .imported || patch?.origin == .pedal) { return false }
        case .factory: if patch?.origin != .factory { return false }
        default: break
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || [slot, patch?.name ?? "", VE22Factory.sound(for: slot)?.category ?? ""].contains { $0.localizedCaseInsensitiveContains(q) }
    }
}

struct PresetInspector: View {
    @ObservedObject var m: Studio
    @State private var showSave = false
    @State private var showSteps = false
    @State private var confirmReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(m.device.buffer.name).font(.title2.bold())
                Text("\(m.device.current)\(m.device.edited ? " • changed" : "")").foregroundColor(.secondary)
            }
            ForEach([("HARMONY", "person.3.fill"), ("EFFECT", "wand.and.stars"), ("ECHO", "dot.radiowaves.right")], id: \.0) { block, icon in
                blockRow(block, icon)
            }
            HStack {
                Button(action: { showSave = true }) {
                    Text("Save").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.accent)).foregroundColor(.white)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("s", modifiers: .command)
                moreMenu
            }
            Button("Play this preset") { m.page = "Play" }.buttonStyle(.link)
            if !m.fileStatus.isEmpty { Text(m.fileStatus).font(.caption).foregroundColor(.secondary) }
        }
        .card()
        .sheet(isPresented: $showSave) { SaveSheet(m: m, isPresented: $showSave) }
        .sheet(isPresented: $showSteps) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Put \(m.device.buffer.name) on your VE-22").font(.title3.bold())
                PedalSheetView(lines: m.device.dialInSheet(writeTo: m.device.current.hasPrefix("U") ? m.device.current : "U51"))
                HStack { Spacer(); Button("Done") { showSteps = false }.keyboardShortcut(.defaultAction) }
            }
            .padding(20).frame(width: 520)
        }
        .alert("Reset \(m.device.current)?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { m.device.initialize(m.device.current); m.scheduleSave() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This clears the preset in the app. Your pedal isn't changed.") }
    }

    private func blockRow(_ block: String, _ icon: String) -> some View {
        let on = m.device.value("\(block)/SW") == 1
        return HStack {
            Image(systemName: icon).foregroundColor(on ? Theme.accent : .secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(VE22Names.blocks[block] ?? block).font(.caption).foregroundColor(.secondary)
                Text(VE22Names.type(m.device, block)).font(.headline)
            }
            Spacer()
            Toggle("", isOn: Binding(get: { on }, set: { m.setParameter("\(block)/SW", $0 ? 1 : 0) }))
                .toggleStyle(.switch).labelsHidden()
        }
    }

    private var moreMenu: some View {
        Menu {
            Button("New preset") { m.device.newPreset(); m.scheduleSave() }
            Button("Undo changes") { m.device.select(m.device.current); m.scheduleSave() }.disabled(!m.device.edited)
            Button("Add to library") { m.saveToLibrary(name: m.device.buffer.name) }
            Divider()
            Button("Export preset…") { m.exportPreset() }
            Button("Export all my presets…") { m.exportBank() }
            Button("Import…") { m.importPanel() }
            Divider()
            Button("How to put it on the pedal…") { showSteps = true }
            Button("Reset preset…") { confirmReset = true }.disabled(m.device.isProtected)
        } label: {
            Image(systemName: "ellipsis.circle").font(.title2)
        }
        .menuStyle(.borderlessButton)
        .frame(width: 40)
    }
}

struct SaveSheet: View {
    @ObservedObject var m: Studio
    @Binding var isPresented: Bool
    @State private var name = ""
    @State private var slot = "U01"
    @State private var withChain = true
    @State private var confirmReplace = false

    private var userSlots: [String] { VE22Catalog.slots.filter { $0.hasPrefix("U") } }

    /// What the pedal's screen will show once it is saved.
    private var preview: VE22Device {
        var d = m.device
        d.current = slot
        d.buffer.name = name.isEmpty ? m.device.buffer.name : String(name.prefix(VE22Device.nameLength))
        d.edited = false
        d.message = ""
        d.screen = .play
        return d
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save preset").font(.title3.bold())
            PedalHomeScreen(device: preview)
                .aspectRatio(4.0 / 3.0, contentMode: .fit)
                .frame(height: 220)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .frame(maxWidth: .infinity)
            TextField("Preset name", text: $name).textFieldStyle(.roundedBorder).font(.title3)
            Picker("Save to", selection: $slot) {
                ForEach(userSlots, id: \.self) { s in Text(label(s)).tag(s) }
            }
            if m.slotInUse(slot) && !editingOwn {
                Text("\(slot) already holds your preset \"\(m.device.memories[slot]?.name ?? "")\". Saving replaces it — or pick a free number.")
                    .font(.caption).foregroundColor(.orange)
            }
            if m.appMode == .software {
                Toggle("Save my plug-in chain with this preset (\(m.chain.count) plug-in\(m.chain.count == 1 ? "" : "s"))", isOn: $withChain)
            }
            Text("Up to \(VE22Device.nameLength) characters. New presets go to the next free number, so none of yours get replaced by accident.").font(.caption).foregroundColor(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    if m.slotInUse(slot) && !editingOwn { confirmReplace = true; return }
                    save()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .alert(isPresented: $confirmReplace) {
            Alert(title: Text("Replace \(slot)?"),
                  message: Text("\(slot) holds \"\(m.device.memories[slot]?.name ?? "")\". Saving here replaces it."),
                  primaryButton: .destructive(Text("Replace")) { save() },
                  secondaryButton: .cancel())
        }
        .onAppear {
            name = m.device.buffer.name
            // Keep editing your own preset in place; anything else goes to a free number.
            let current = m.device.current
            let own = current.hasPrefix("U") && (m.slotInUse(current) || m.device.memories[current]?.origin == .initialized)
            slot = own ? current : (m.nextFreeSlot() ?? "U99")
        }
        .onChange(of: name) { n in if n.count > VE22Device.nameLength { name = String(n.prefix(VE22Device.nameLength)) } }
    }

    /// The loaded preset is one of yours (or a fresh blank on a free number), so Save updates it.
    private var editingOwn: Bool {
        let current = m.device.current
        return current.hasPrefix("U") && current == slot && (m.slotInUse(current) || m.device.memories[current]?.origin == .initialized)
    }

    private func label(_ s: String) -> String {
        guard let patch = m.device.memories[s] else { return s }
        switch patch.origin {
        case .initialized: return "\(s)   — free —"
        case .factory: return "\(s)   \(patch.name)  (factory sound)"
        default: return "\(s)   \(patch.name)  • yours"
        }
    }

    private func save() {
                    m.device.write(to: slot, name: name)
                    if m.appMode == .software && withChain { m.storeChain(for: slot) }
                    m.scheduleSave()
                    isPresented = false
    }
}

// MARK: - Import and export

/// A file holding the user memories U01–U99.
struct VE22Bank: Codable {
    var format = "ve22bank"
    var version = 1
    var exported = Date()
    var memories: [String: VE22Patch]
}

extension Studio {
    private func savePanel(_ name: String, _ ext: String) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(name).\(ext)"
        if let type = UTType(filenameExtension: ext) { panel.allowedContentTypes = [type] }
        return panel.runModal() == .OK ? panel.url : nil
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    func exportPreset() {
        let safe = device.buffer.name.replacingOccurrences(of: "/", with: "-")
        guard let url = savePanel(safe, "ve22preset") else { return }
        do {
            try Self.encoder.encode(device.buffer).write(to: url, options: .atomic)
            fileStatus = "Exported \(device.buffer.name) to \(url.lastPathComponent)."
        } catch { fileStatus = "Export failed: \(error.localizedDescription)" }
    }

    func exportBank() {
        guard let url = savePanel("VE-22 user presets", "ve22bank") else { return }
        let bank = VE22Bank(memories: device.memories.filter { $0.key.hasPrefix("U") })
        do {
            try Self.encoder.encode(bank).write(to: url, options: .atomic)
            fileStatus = "Exported U01–U99 to \(url.lastPathComponent)."
        } catch { fileStatus = "Export failed: \(error.localizedDescription)" }
    }

    func importPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = ["ve22preset", "ve22bank", "json"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { importFile(url) }
    }

    func importDropped(_ providers: [NSItemProvider]) {
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                DispatchQueue.main.async { self.importFile(url) }
            }
        }
    }

    /// Imports a preset into the edit buffer and the library, or a bank into
    /// U01–U99 after saving a backup of the current user memories.
    func importFile(_ url: URL) {
        guard let data = try? Data(contentsOf: url) else { fileStatus = "Couldn't read \(url.lastPathComponent)."; return }
        if let bank = try? JSONDecoder().decode(VE22Bank.self, from: data), bank.format == "ve22bank" {
            let backup = folder.appendingPathComponent("backup-before-import-\(Int(Date().timeIntervalSince1970)).ve22bank")
            try? Self.encoder.encode(VE22Bank(memories: device.memories.filter { $0.key.hasPrefix("U") })).write(to: backup, options: .atomic)
            var count = 0
            for (slot, patch) in bank.memories where slot.hasPrefix("U") && device.memories[slot] != nil {
                var p = patch
                p.values = p.values.filter { VE22Catalog.byId[$0.key] != nil }
                p.origin = .imported
                device.memories[slot] = p
                count += 1
            }
            device.select(device.current)
            scheduleSave()
            fileStatus = "Imported \(count) presets from \(url.lastPathComponent). Your previous U01–U99 were backed up first."
            record(fileStatus)
            page = "Presets"
            return
        }
        if var patch = try? JSONDecoder().decode(VE22Patch.self, from: data) {
            patch.values = patch.values.filter { VE22Catalog.byId[$0.key] != nil }
            patch.origin = .imported
            library.append(patch)
            persistLibrary()
            loadFromLibrary(patch)
            fileStatus = "Opened \(patch.name). Save it to a memory to keep it there; it's also in your library."
            record("Imported \(patch.name)")
            page = "Presets"
            return
        }
        fileStatus = "\(url.lastPathComponent) isn't a VE-22 Studio preset or bank."
    }
}

// MARK: - Vocal chain

struct ChainView: View {
    @ObservedObject var m: Studio
    @State private var query = ""
    @State private var format = "All"
    @State private var vendor = "All"
    @State private var selected: Set<String> = []
    @State private var anchor: String?
    @State private var showManager = false

    private var vendors: [String] { Array(Set(m.usablePlugins.map { $0.vendor.isEmpty ? "Unknown" : $0.vendor })).sorted { $0.lowercased() < $1.lowercased() } }

    private var visible: [VE22Plugin] {
        // Only the channel versions that fit the input: with a mono mic, no "(s)" or surround versions.
        m.usablePlugins.filter { p in
            PluginLicenses.channelReason(p) == nil &&
            (format == "All" || p.format.rawValue == format) &&
            (vendor == "All" || (p.vendor.isEmpty ? "Unknown" : p.vendor) == vendor) &&
            (query.isEmpty || [p.name, p.vendor, p.category].contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            rack
            ChainTestCard(m: m).card()
            library
        }
        .onAppear {
            m.fixLayout()
            if m.plugins.isEmpty { m.scanPlugins() }
        }
        .sheet(isPresented: $showManager) { PluginManager(m: m, isPresented: $showManager) }
    }

    // MARK: Rack

    private var rack: some View {
        ChainRack(m: m, title: "Vocal chain").card()
    }

    // MARK: Library

    private var library: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("Plug-in library").font(.title3.bold())
                Text("\(m.usablePlugins.count)").font(.caption).foregroundColor(.secondary)
                Spacer()
                if !selected.isEmpty {
                    Button("Add \(selected.count) to chain") { m.addPlugins(ordered(selected)); selected = [] }
                }
                Button(action: { m.scanPlugins() }) { Label(m.scanning ? "Scanning…" : "Scan", systemImage: "arrow.clockwise") }
                    .disabled(m.scanning)
                Button("Plug-In Manager…") { showManager = true }
            }
            HStack(alignment: .top, spacing: 12) {
                vendorList.frame(width: 190)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        TextField("Search plug-ins", text: $query).textFieldStyle(.roundedBorder)
                        Picker("Format", selection: $format) {
                            ForEach(["All", "AU", "VST3"], id: \.self) { Text($0).tag($0) }
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 180)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 6)], spacing: 6) {
                        ForEach(visible) { p in row(p) }
                    }
                    Text("Double-click to add. ⌘-click or ⇧-click to pick several, then drag them into the chain together."
                         + (PluginLicenses.monoInput ? " The mic is mono, so stereo and surround versions are hidden; turn on Stereo input with an interface to see them." : ""))
                        .font(.caption2).foregroundColor(.secondary)
                }
            }
        }
        .card()
    }

    private var vendorList: some View {
        VStack(alignment: .leading, spacing: 2) {
            vendorRow("All", title: "Show All", icon: "tray.full")
            Text("Manufacturer").font(.caption.bold()).foregroundColor(.secondary).padding(.top, 8).padding(.leading, 6)
            ForEach(vendors, id: \.self) { v in vendorRow(v, title: v, icon: "list.bullet") }
        }
    }

    private func vendorRow(_ v: String, title: String, icon: String) -> some View {
        Button(action: { vendor = v }) {
            HStack(spacing: 6) {
                Image(systemName: icon).frame(width: 16)
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4).padding(.horizontal, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(vendor == v ? Color.accentColor : Color.clear))
            .foregroundColor(vendor == v ? .white : .primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func row(_ p: VE22Plugin) -> some View {
        let on = selected.contains(p.id)
        // Greyed with the reason when its license or hardware isn't on this Mac.
        let reason = PluginLicenses.skipReason(p)
        return HStack(spacing: 8) {
            PluginIcon(plugin: p, size: 22)
            Text(p.format.rawValue).font(.caption2.bold()).padding(.horizontal, 4).padding(.vertical, 1)
                .background(p.format == .au ? Color.blue.opacity(0.25) : Color.purple.opacity(0.25)).cornerRadius(3)
            VStack(alignment: .leading, spacing: 1) {
                Text(p.name).lineLimit(1)
                Text([p.vendor, p.category].filter { !$0.isEmpty }.joined(separator: " • ")).font(.caption2).foregroundColor(on ? .white.opacity(0.8) : .secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let reason = reason {
                Text(reason).font(.caption2.bold()).foregroundColor(.orange).lineLimit(1)
            }
        }
        .opacity(reason == nil ? 1 : 0.45)
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 8).fill(on ? Color.accentColor : Color.secondary.opacity(0.08)))
        .foregroundColor(on ? .white : .primary)
        .contentShape(Rectangle())
        .pluginHoverCard(p, m)
        .onTapGesture(count: 2) { m.addPlugins([p.id]) }
        .onTapGesture { click(p) }
        .onDrag {
            let ids = selected.contains(p.id) ? ordered(selected) : [p.id]
            return NSItemProvider(object: ("plugins:" + ids.joined(separator: "\n")) as NSString)
        }
    }

    private func ordered(_ ids: Set<String>) -> [String] { visible.map { $0.id }.filter { ids.contains($0) } }

    private func click(_ p: VE22Plugin) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            if selected.contains(p.id) { selected.remove(p.id) } else { selected.insert(p.id) }
            anchor = p.id
        } else if flags.contains(.shift), let a = anchor, let i = visible.firstIndex(where: { $0.id == a }),
                  let j = visible.firstIndex(where: { $0.id == p.id }) {
            selected = Set(visible[min(i, j)...max(i, j)].map { $0.id })
        } else {
            selected = selected == [p.id] ? [] : [p.id]
            anchor = p.id
        }
    }
}

/// Blinks when audio reaches a chain slot (brighter when louder); grey while monitoring runs and
/// nothing arrives; hidden when monitoring is off.
struct SlotActivityDot: View {
    let level: Float?
    let running: Bool

    var body: some View {
        let l = level ?? 0
        let lit = l > 0 ? min(1, max(0.35, Double(1 + log10(Double(max(l, 1e-4))) / 4))) : 0
        Circle()
            .fill(lit > 0 ? Color.green.opacity(lit) : Color.gray.opacity(running ? 0.5 : 0))
            .frame(width: 7, height: 7)
            .help(lit > 0 ? "Audio is reaching this plug-in" : running ? "No audio reaching this plug-in" : "")
    }
}

/// "Chain: 2 plug-ins processing" or "Chain: not in audio path" while monitoring runs.
struct ChainLiveLabel: View {
    @ObservedObject var m: Studio

    var body: some View {
        if !m.chainLive.isEmpty {
            Text(m.chainLive).font(.caption.bold())
                .foregroundColor(m.chainLive.contains("not in") ? .orange : .green)
        }
    }
}

/// The vocal chain as rounded-square slots, used on Play and Vocal chain.
struct ChainRack: View {
    @ObservedObject var m: Studio
    var title = "Vocal chain"
    @StateObject private var drag = RackDragState()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.title3.bold())
                ChainLiveLabel(m: m)
                if !m.chainStatus.isEmpty { Text(m.chainStatus).font(.caption).foregroundColor(.secondary).lineLimit(1) }
                Spacer()
                Button(action: { m.openAllPlugins() }) { Label("Pedalboard", systemImage: "rectangle.split.3x1") }
                    .help("Every plug-in on one board, side by side or stacked like a rack, all on screen and adjustable")
                Button(action: { m.blankPreset() }) { Label("Blank preset", systemImage: "doc") }
                    .help("New preset with every block off and an empty chain")
                Button(action: { m.clearAllSlots() }) { Label("Clear all", systemImage: "xmark.circle") }
                    .help("Remove every plug-in from the chain")
                Button(action: { m.loadChainFile() }) { Label("Open…", systemImage: "folder") }
                Button(action: { m.saveChainFile() }) { Label("Save…", systemImage: "square.and.arrow.down") }
            }
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 10) {
                    endPill("Input", "mic.fill")
                    arrow
                    ForEach(visibleCells, id: \.self) { index in
                        RackCell(m: m, index: index, cell: m.chainLayout[index], drag: drag)
                        arrow
                    }
                    if m.chainLayout.last?.isEmpty != true {
                        addSlotButton
                        arrow
                    }
                    endPill("Output", "headphones")
                }
                .padding(.vertical, 8).padding(.horizontal, 4)
                .coordinateSpace(name: RackDragState.space)
            }
            Text("Click Add plug-in to pick one, or drag plug-ins in from the library. Drag slots to reorder. Plug-ins left of the VE-22 run before it, right of it after.")
                .font(.caption).foregroundColor(.secondary)
        }
        .onAppear {
            m.fixLayout()
            if m.plugins.isEmpty { m.scanPlugins() }
            // Plug-in windows ready before you open them (once per plug-in; later launches find them done).
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { m.preparePluginWindows() }
        }
    }

    /// The rack's cells, with each run of empty slots shown as one "Add plug-in" slot: filling it shows the
    /// next one, so the chain grows as plug-ins are added. (The layout keeps its empty cells: they mark
    /// where a plug-in goes before or after the VE-22.)
    private var visibleCells: [Int] {
        m.chainLayout.indices.filter { i in !m.chainLayout[i].isEmpty || i == 0 || !m.chainLayout[i - 1].isEmpty }
    }

    private var arrow: some View {
        Image(systemName: "chevron.right").font(.caption.bold()).foregroundColor(.secondary)
    }

    private func endPill(_ title: String, _ icon: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon).font(.title3)
            Text(title).font(.caption.bold())
        }
        .foregroundColor(.secondary)
        .frame(width: 64, height: 128)
    }

    private var addSlotButton: some View {
        Button(action: { m.addSlot() }) {
            Image(systemName: "plus").font(.system(size: 14, weight: .bold)).foregroundColor(.white)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Color.black.opacity(0.85)))
                .overlay(Circle().stroke(Color.white.opacity(0.25)))
        }
        .buttonStyle(.plain)
        .help("Add another plug-in slot")
        .onDrop(of: [UTType.plainText], isTargeted: nil) { RackDrop.handle($0, m: m, at: m.chainLayout.count) }
    }
}

/// Search the library and pick a plug-in for one slot.
struct PluginPicker: View {
    @ObservedObject var m: Studio
    let index: Int
    @Binding var isPresented: Bool
    @State private var query = ""

    private var rows: [VE22Plugin] {
        m.pickablePlugins.filter { p in query.isEmpty || [p.name, p.vendor, p.category].contains { $0.localizedCaseInsensitiveContains(query) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search plug-ins", text: $query).textFieldStyle(.roundedBorder)
            if m.pickablePlugins.isEmpty {
                Text(m.scanning ? "Scanning…" : "No plug-ins yet.").foregroundColor(.secondary)
                Button("Scan for plug-ins") { m.scanPlugins() }.disabled(m.scanning)
            }
            if !m.pedalInChain {
                Button(action: { m.placePedal(at: index); isPresented = false }) {
                    HStack {
                        Text("VE-22").font(.system(size: 13, weight: .black)).italic().foregroundColor(Theme.accent)
                        Text(m.appMode == .hardware ? "Your pedal" : "Virtual pedal").foregroundColor(.secondary)
                        Spacer()
                    }
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.accent.opacity(0.12)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(rows) { p in
                        Button(action: { m.dropPlugins([p.id], at: index); isPresented = false }) {
                            HStack {
                                PluginArtThumb(plugin: p)
                                Text(p.format.rawValue).font(.caption2.bold()).foregroundColor(.secondary).frame(width: 34, alignment: .leading)
                                Text(p.name).lineLimit(1)
                                Spacer()
                                Text(p.vendor).font(.caption).foregroundColor(.secondary).lineLimit(1)
                            }
                            .padding(.vertical, 4).padding(.horizontal, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .pluginHoverCard(p, m)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 380, height: 420)
    }
}

/// Drops onto a rack slot: plug-ins from the library, or another slot being moved.
enum RackDrop {
    static func handle(_ providers: [NSItemProvider], m: Studio, at index: Int) -> Bool {
        guard let provider = providers.first else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String else { return }
            DispatchQueue.main.async {
                if text.hasPrefix("cell:"), let from = Int(text.dropFirst(5)) {
                    m.moveCell(from: from, to: index)
                } else if text.hasPrefix("plugins:") {
                    m.dropPlugins(text.dropFirst(8).components(separatedBy: "\n"), at: index)
                }
            }
        }
        return true
    }
}

/// One rounded-square slot in the chain rack.
struct RackCell: View {
    @ObservedObject var m: Studio
    let index: Int
    let cell: String
    @ObservedObject var drag: RackDragState
    @State private var targeted = false
    @State private var offset: CGSize = .zero

    private var item: VE22ChainItem? { m.chain.first { $0.id.uuidString == cell } }
    private var lit: Bool { targeted || (drag.target == index && drag.from != nil && drag.from != index) }

    var body: some View {
        content
            .frame(width: 128, height: 128)
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(Theme.glow, lineWidth: lit ? 3 : 0))
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { drag.frames[index] = g.frame(in: .named(RackDragState.space)) }
                    .onChange(of: g.frame(in: .named(RackDragState.space))) { f in if drag.from == nil { drag.frames[index] = f } }
            })
            .offset(offset)
            .zIndex(drag.from == index ? 1 : 0)
            .shadow(color: .black.opacity(drag.from == index ? 0.5 : 0), radius: 10)
            // Moving a slot: a plain mouse drag (a system drag never starts on macOS 12 when the tile
            // also takes clicks). Clicks, the power button and the x still work: it needs 6 pt of movement.
            .highPriorityGesture(move, including: cell.isEmpty ? .subviews : .all)
            // Plug-ins dragged in from the library.
            .onDrop(of: [UTType.plainText], isTargeted: $targeted) { RackDrop.handle($0, m: m, at: index) }
    }

    private var move: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(RackDragState.space))
            .onChanged { v in
                offset = v.translation
                drag.from = index
                drag.target = drag.slot(at: v.location)
            }
            .onEnded { v in
                let to = drag.slot(at: v.location) ?? drag.endSlot(after: v.location, count: m.chainLayout.count)
                offset = .zero
                drag.from = nil
                drag.target = nil
                if let to = to, to != index { m.moveCell(from: index, to: to) }
            }
    }

    @ViewBuilder private var content: some View {
        if cell == Studio.pedalCell {
            pedal
        } else if let item = item {
            plugin(item)
        } else {
            empty
        }
    }

    @State private var picking = false

    private var empty: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22).fill(Color.secondary.opacity(0.06))
            RoundedRectangle(cornerRadius: 22).stroke(Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
            VStack(spacing: 6) {
                Image(systemName: "plus").font(.title2)
                Text("Add plug-in").font(.caption)
            }
            .foregroundColor(.secondary)
        }
        .contentShape(RoundedRectangle(cornerRadius: 22))
        .onTapGesture { picking = true }
        .popover(isPresented: $picking, arrowEdge: .bottom) { PluginPicker(m: m, index: index, isPresented: $picking) }
        .contextMenu { Button("Remove slot") { m.removeSlot(index) } }
    }

    private var pedal: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22).fill(LinearGradient(colors: [Theme.accent, Theme.accent.opacity(0.7)], startPoint: .top, endPoint: .bottom))
            VStack(spacing: 4) {
                Text("VE-22").font(.system(size: 24, weight: .black)).italic()
                Text(m.audioMode == .pedal ? "Pedal" : (m.audioMode == .virtual ? "Virtual" : "Off (dry)")).font(.caption.bold())
                Text(m.device.buffer.name).font(.caption2).lineLimit(1).opacity(0.85)
            }
            .foregroundColor(.white)
            .padding(8)
        }
        .overlay(pedalRemoveBadge, alignment: .topLeading)
        .help("The VE-22. Drag it to choose which plug-ins run before and after it.")
    }

    private var pedalRemoveBadge: some View {
        Button(action: { m.removePedalFromChain() }) {
            Image(systemName: "xmark").font(.system(size: 9, weight: .heavy)).foregroundColor(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color(white: 0.35)))
                .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .offset(x: -6, y: -6)
        .help("Take the VE-22 out of the chain. Add it back from any empty slot.")
    }

    /// Small round x on the corner, like removing an app on an iPad.
    private var removeBadge: some View {
        Button(action: { m.clearCell(index) }) {
            Image(systemName: "xmark").font(.system(size: 9, weight: .heavy)).foregroundColor(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color(white: 0.35)))
                .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .offset(x: -6, y: -6)
        .help("Remove from the chain")
    }

    private func plugin(_ item: VE22ChainItem) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22).fill(LinearGradient(colors: [Color(white: 0.24), Color(white: 0.12)], startPoint: .top, endPoint: .bottom))
                .onTapGesture { m.openPlugin(item.id) }
            RackArtBackdrop(plugin: item.plugin)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(item.plugin.format.rawValue).font(.system(size: 9, weight: .heavy)).foregroundColor(.white.opacity(0.6))
                    SlotActivityDot(level: m.slotActivity[item.id], running: m.audioRunning)
                    SlotDelayLabel(ms: m.slotDelays[item.id] ?? m.knownDelays[item.plugin.id])
                    Spacer()
                    Button(action: { m.setBypass(item.id, !item.bypassed) }) {
                        Image(systemName: "power").font(.caption.bold()).foregroundColor(item.bypassed ? .gray : Theme.glow)
                    }
                    .buttonStyle(.plain).help(item.bypassed ? "Turn on" : "Bypass")
                }
                // The whole area under the top row opens the plug-in.
                VStack(alignment: .leading, spacing: 4) {
                    Spacer(minLength: 0)
                    Text(item.plugin.name).font(.system(size: 13, weight: .bold)).foregroundColor(.white).lineLimit(2)
                    if let note = m.slotNotes[item.id] {
                        // Why it isn't processing: a bypass the app made, or a load/render failure.
                        Text(note).font(.caption2.bold()).foregroundColor(.orange).lineLimit(3)
                            .help(note)
                    } else {
                        Text(item.plugin.hostable ? item.plugin.vendor : "Needs its AU version").font(.caption2).foregroundColor(.white.opacity(0.6)).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .contentShape(Rectangle())
                .onTapGesture { m.openPlugin(item.id) }
            }
            .padding(12)
            .opacity(item.bypassed ? 0.5 : 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 22))
        .onTapGesture { m.openPlugin(item.id) }
        .overlay(removeBadge, alignment: .topLeading)
        .pluginHoverCard(item.plugin, m)
    }
}

/// Every scanned plug-in in one table, like a DAW's plug-in manager. Switch one
/// off to hide it from the library.
struct PluginManager: View {
    @ObservedObject var m: Studio
    @Binding var isPresented: Bool
    @State private var query = ""
    @State private var vendor = "All"

    private var rows: [VE22Plugin] {
        m.plugins.filter { p in
            (vendor == "All" || (p.vendor.isEmpty ? "Unknown" : p.vendor) == vendor) &&
            (query.isEmpty || [p.name, p.vendor, p.category].contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: { m.scanPlugins() }) { Label(m.scanning ? "Scanning…" : "Rescan", systemImage: "arrow.clockwise") }.disabled(m.scanning)
                Button("Use all") { for p in m.plugins { m.setPluginUse(p.id, true) } }
                Spacer()
                TextField("Search plug-ins", text: $query).textFieldStyle(.roundedBorder).frame(width: 260)
            }
            .padding(12)
            HStack(spacing: 0) {
                List {
                    vendorButton("All", "Show All")
                    Section(header: Text("Manufacturer")) {
                        ForEach(Array(Set(m.plugins.map { $0.vendor.isEmpty ? "Unknown" : $0.vendor })).sorted(), id: \.self) { v in vendorButton(v, v) }
                    }
                }
                .frame(width: 210)
                table
            }
            HStack {
                Text("\(m.plugins.count) plug-ins • \(m.usablePlugins.count) in use").font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("Done") { isPresented = false }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 980, height: 620)
    }

    private func vendorButton(_ v: String, _ title: String) -> some View {
        Button(action: { vendor = v }) {
            Text(title).foregroundColor(vendor == v ? .accentColor : .primary).frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private var table: some View {
        Table(rows) {
            TableColumn("Name", value: \.name)
            TableColumn("Type", value: \.category)
            TableColumn("Manufacturer", value: \.vendor)
            TableColumn("Version", value: \.version)
            TableColumn("Format") { p in Text(p.format.rawValue) }
            TableColumn("Compatibility") { p in Text(p.hostable ? "Runs in chain" : "Listed (hosting later)").foregroundColor(p.hostable ? .primary : .secondary) }
            TableColumn("Use") { p in
                Toggle("", isOn: Binding(get: { !m.pluginsOff.contains(p.id) }, set: { m.setPluginUse(p.id, $0) })).labelsHidden()
            }
        }
    }
}

struct ChainSlotRow: View {
    @ObservedObject var m: Studio
    let item: VE22ChainItem

    var body: some View {
        HStack {
            Image(systemName: "arrow.down").foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.plugin.name).bold().opacity(item.bypassed ? 0.5 : 1)
                Text("\(item.plugin.vendor) • \(item.plugin.format.rawValue)").font(.caption2).foregroundColor(.secondary)
            }
            .pluginHoverCard(item.plugin, m)
            Spacer()
            Toggle("On", isOn: Binding(get: { !item.bypassed }, set: { m.setBypass(item.id, !$0) }))
                .toggleStyle(.switch).labelsHidden()
            Button("Open") { m.openPlugin(item.id) }
            Button(action: { m.moveInChain(item.id, by: -1) }) { Image(systemName: "chevron.up") }.buttonStyle(.borderless)
            Button(action: { m.moveInChain(item.id, by: 1) }) { Image(systemName: "chevron.down") }.buttonStyle(.borderless)
            Button(action: { m.removeFromChain(item.id) }) { Image(systemName: "trash") }.buttonStyle(.borderless)
        }
        .padding(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
    }
}

// MARK: - Settings

/// Every detailed pedal setting, in one place.
struct SettingsView: View {
    @ObservedObject var m: Studio

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            list.frame(width: 230)
            VStack(alignment: .leading, spacing: 16) {
                detail
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { m.lastSettingsPage = m.page }
        .onChange(of: m.page) { page in if Navigation.settingsPages.contains(page) { m.lastSettingsPage = page } }
    }

    @State private var showMore = false

    private func items(_ section: NavSection) -> [NavItem] {
        section.items.filter { item in
            if m.appMode == .software && Navigation.hardwareOnly.contains(item.page) { return false }
            if item.page == "CTL 1,2/EXP" { return m.useFootswitches || m.useExpression }
            if item.page == "EXP HOLD" { return m.useExpression }
            return true
        }
    }

    private func row(_ item: NavItem) -> some View {
        Button(action: { m.page = item.page }) {
            HStack(spacing: 8) {
                Image(systemName: item.icon).frame(width: 20)
                Text(item.title)
                Spacer()
            }
            .padding(.vertical, 7).padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(m.page == item.page ? Theme.accent.opacity(0.18) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Navigation.sections.filter { $0.title != "More" && !items($0).isEmpty }, id: \.title) { section in
                VStack(alignment: .leading, spacing: 2) {
                    Text(section.title.uppercased()).font(.caption2.bold()).foregroundColor(.secondary).padding(.horizontal, 8)
                    ForEach(items(section), id: \.self) { row($0) }
                }
            }
            if let more = Navigation.sections.first(where: { $0.title == "More" }) {
                DisclosureGroup(isExpanded: $showMore) {
                    VStack(alignment: .leading, spacing: 2) { ForEach(items(more), id: \.self) { row($0) } }
                } label: { Text("More").font(.callout.bold()).foregroundColor(.secondary) }
                .padding(.horizontal, 8)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Toggle("I use CTL footswitches", isOn: $m.useFootswitches)
                Toggle("I use an expression pedal", isOn: $m.useExpression)
            }
            .font(.caption).padding(.horizontal, 8)
        }
        .card()
        .onAppear { showMore = Navigation.sections.first { $0.title == "More" }?.items.contains { $0.page == m.page } ?? false }
    }

    @ViewBuilder private var detail: some View {
        switch m.page {
        case "Pedal":
            RenderedPedal(m: m).frame(maxWidth: 820)
            ControlSurface(m: m)
        case "Learn Device": LearnView(m: m)
        case "Updates": UpdatesView(m: m)
        case "Graphics": GraphicsSettingsView(m: m)
        default: BlockEditor(m: m, block: m.page)
        }
    }
}

/// "Test chain": proves audio passes the chain correctly (Apple plug-ins with known
/// results, then the plug-ins in your rack) and shows ✓ or ✗ for each check.
struct ChainTestCard: View {
    @ObservedObject var m: Studio
    @State private var showAll = false

    private var shown: [ChainCheck] {
        let failed = m.chainTestChecks.filter { !$0.pass && !$0.skipped }
        return showAll ? m.chainTestChecks : (failed.isEmpty ? Array(m.chainTestChecks.suffix(6)) : failed)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button(m.chainTesting ? "Testing…" : "Test chain") { m.runChainTest(parts: [1, 2], useChain: true) }
                    .disabled(m.chainTesting)
                Text(m.chainTestStatus.isEmpty ? "Checks that audio passes through the chain correctly: Apple plug-ins with known results, then the plug-ins in your rack." : m.chainTestStatus)
                    .font(.caption).foregroundColor(.secondary)
                Spacer()
                if !m.chainTestChecks.isEmpty {
                    Button(showAll ? "Show less" : "Show all \(m.chainTestChecks.count)") { showAll.toggle() }.buttonStyle(.link)
                }
            }
            ForEach(shown) { c in ChainCheckRow(check: c) }
        }
    }
}

struct ChainCheckRow: View {
    let check: ChainCheck
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(check.skipped ? "–" : check.pass ? "✓" : "✗").bold().foregroundColor(check.skipped ? .secondary : check.pass ? .green : .red)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(check.group): \(check.name)").font(.callout)
                Text(check.detail).font(.caption2).foregroundColor(.secondary)
            }
        }
    }
}


/// A plug-in's delay on its tile: "0 ms", "+1.5 ms", or orange over 10 ms (too late to sing along to).
/// Before it has been measured (it is when monitoring starts): "delay: –".
struct SlotDelayLabel: View {
    let ms: Double?

    private var text: String {
        guard let ms = ms else { return "delay –" }
        return ms < 0.05 ? "0 ms" : String(format: "+%.1f ms", ms)
    }

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .bold).monospacedDigit())
            .foregroundColor((ms ?? 0) > 10 ? .orange : .white.opacity(0.6))
            .help(ms == nil ? "How late this plug-in makes your voice. It's measured when monitoring starts."
                  : (ms ?? 0) > 10 ? String(format: "This plug-in holds your voice back %.1f ms — you'll hear yourself late, but the audience hears every effect. To get it down, use the plug-in's own low-latency setting (Auto-Tune: Low Latency).", ms ?? 0)
                  : String(format: "This plug-in delays your voice by %.1f ms (measured when it loaded). The app lines everything up around it.", ms ?? 0))
    }
}


/// Moving slots in the rack by dragging: where each slot is, which one is being dragged and
/// which one it's over.
final class RackDragState: ObservableObject {
    static let space = "VE22Rack"
    @Published var from: Int?
    @Published var target: Int?
    var frames: [Int: CGRect] = [:]

    /// The slot under a point (rack coordinates).
    func slot(at p: CGPoint) -> Int? {
        frames.first { $0.key != from && $0.value.insetBy(dx: -5, dy: -10).contains(p) }?.key
    }

    /// Past the last slot: the end of the chain.
    func endSlot(after p: CGPoint, count: Int) -> Int? {
        guard let last = frames.filter({ $0.key < count }).max(by: { $0.value.maxX < $1.value.maxX })?.value,
              p.x > last.maxX, abs(p.y - last.midY) < last.height else { return nil }
        return count
    }
}

/// A rack tile's background: the plug-in's own artwork, darkened at the bottom so the name stays readable.
struct RackArtBackdrop: View {
    let plugin: VE22Plugin
    @ObservedObject private var art = PluginArt.shared

    var body: some View {
        Group {
            if let image = art.image(for: plugin) {
                ZStack {
                    Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                        .frame(width: 128, height: 128).opacity(0.75)
                    LinearGradient(colors: [Color.black.opacity(0.15), Color.black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
                }
                .frame(width: 128, height: 128)
                .clipShape(RoundedRectangle(cornerRadius: 22))
            }
        }
        .allowsHitTesting(false)
    }
}
