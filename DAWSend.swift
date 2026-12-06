import AppKit
import SwiftUI
import CoreAudio

// Send to DAW (Dec 5, 2026): VE-22 Studio as a virtual console, like UAD Console's REC/MON inserts but with
// no interface DSP: the Mac does the processing.
//
//   REC  the DAW records the processed vocal (your plug-in chain and the VE-22 effects printed on the take).
//   MON  the DAW records the dry mic; you still hear the processing from VE-22 Studio while you track.
//
// Audio goes to the DAW through a virtual audio device (Pro Tools Audio Bridge, BlackHole, Loopback…):
// pick it here, and pick the same device as the track's input in the DAW. You listen to VE-22 Studio's own
// output (headphones), so the DAW's input monitoring for that track stays off.
//
// The audio is taken at the same two points as the app's own recorder (TakeRecorder.dry / .wet), passed
// through a ring buffer (it follows the virtual device's clock and sample rate), and played to the device.

final class DAWSend: ObservableObject {
    static let shared = DAWSend()

    enum Mode: String { case rec, mon }

    @Published var on: Bool { didSet { save(); apply() } }
    @Published var mode: Mode { didSet { save(); apply() } }
    @Published var deviceUID: String { didSet { save(); apply() } }
    @Published var pair: Int { didSet { save(); apply() } }
    @Published private(set) var status = ""
    @Published private(set) var devices: [AudioDevice] = []

    /// Audio thread reads these: 0 off, 1 dry (MON), 2 processed (REC).
    private let tap = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    private var ring: AudioRing?
    private var playback: AudioPlayback?
    /// The playing send's silence switch (1 = play silence), read by its audio callback.
    private var silence: UnsafeMutablePointer<Int32>?
    private var rates = (dry: 0.0, wet: 0.0)
    private var generation = 0

    private init() {
        let d = UserDefaults.standard
        on = d.bool(forKey: "VE22DAWSendOn")
        mode = Mode(rawValue: d.string(forKey: "VE22DAWSendMode") ?? "") ?? .rec
        deviceUID = d.string(forKey: "VE22DAWSendDevice") ?? ""
        pair = d.integer(forKey: "VE22DAWSendPair")
        tap.initialize(to: 0)
        refreshDevices()
        if deviceUID.isEmpty, let v = devices.first(where: { Self.isVirtual($0) }) { deviceUID = v.uid }
    }

    private func save() {
        guard !Studio.silentTests else { return }
        let d = UserDefaults.standard
        d.set(on, forKey: "VE22DAWSendOn")
        d.set(mode.rawValue, forKey: "VE22DAWSendMode")
        d.set(deviceUID, forKey: "VE22DAWSendDevice")
        d.set(pair, forKey: "VE22DAWSendPair")
    }

    /// Devices made for passing audio between apps.
    static func isVirtual(_ d: AudioDevice) -> Bool {
        let n = d.name.lowercased()
        return ["ve-22 studio", "audio bridge", "blackhole", "loopback", "soundflower", "virtual", "vb-cable", "existential"].contains { n.contains($0) }
    }

    func refreshDevices() {
        let outs = AudioDevices.all().filter { $0.outputChannels > 0 }
        // Two-channel virtual devices first ("Pro Tools Audio Bridge 2-A", "BlackHole 2ch"): a clean stereo
        // input in Logic Pro, instead of 16 or 64 inputs to pick from.
        // Our own "VE-22 Studio" device first: the DAW then shows where the audio comes from.
        func rank(_ d: AudioDevice) -> Int { d.name == Self.ownName ? 0 : d.outputChannels == 2 ? 1 : 2 }
        let virtual = outs.filter(Self.isVirtual).sorted { a, b in (rank(a), a.name) < (rank(b), b.name) }
        devices = virtual + outs.filter { !Self.isVirtual($0) }
    }

    var device: AudioDevice? { devices.first { $0.uid == deviceUID } }

    // MARK: The "VE-22 Studio" audio device

    static let ownName = "VE-22 Studio"
    static let installedDriver = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/VE22StudioAudio.driver")
    static var bundledDriver: URL? { Bundle.main.url(forResource: "VE22StudioAudio", withExtension: "driver") }
    @Published private(set) var installing = false
    @Published private(set) var installMessage = ""
    var ownDeviceInstalled: Bool { FileManager.default.fileExists(atPath: Self.installedDriver.path) }
    var ownDevice: AudioDevice? { devices.first { $0.name == Self.ownName } }

    /// Puts the "VE-22 Studio" device in /Library/Audio/Plug-Ins/HAL (macOS asks for your password) and restarts
    /// the Mac's audio service so it appears. Audio stops for a few seconds while that happens.
    func installOwnDevice(remove: Bool = false) {
        guard !installing else { return }
        guard remove || Self.bundledDriver != nil else { status = "This copy of the app doesn't include the audio device."; return }
        let dest = Self.installedDriver.path
        var steps = "rm -rf '\(dest)'"
        if !remove, let src = Self.bundledDriver?.path {
            steps += " && mkdir -p /Library/Audio/Plug-Ins/HAL && ditto '\(src)' '\(dest)' && chown -R root:wheel '\(dest)'"
        }
        steps += " && (launchctl kickstart -k system/com.apple.audio.coreaudiod || killall coreaudiod)"
        let script = "do shell script \"\(steps)\" with administrator privileges"
        installing = true
        installMessage = remove ? "Removing the VE-22 Studio audio device…" : "Installing the VE-22 Studio audio device…"
        DispatchQueue.global(qos: .userInitiated).async {
            var error: NSDictionary?
            NSAppleScript(source: script)?.executeAndReturnError(&error)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                self.installing = false
                if let e = error {
                    self.installMessage = (e[NSAppleScript.errorNumber] as? Int) == -128 ? "Cancelled." : "Couldn't \(remove ? "remove" : "install") it: \(e[NSAppleScript.errorMessage] as? String ?? "unknown error")"
                    return
                }
                self.refreshDevices()
                if !remove, let d = self.ownDevice {
                    self.deviceUID = d.uid
                    self.installMessage = "Installed: pick “VE-22 Studio” as the input in your DAW."
                } else if !remove {
                    self.installMessage = "Installed. If it isn't listed yet, restart the Mac."
                } else {
                    self.installMessage = "Removed."
                }
                PluginLog.note("audio device: \(self.installMessage)")
            }
        }
    }

    // MARK: Audio thread (called from TakeRecorder's taps)

    func dry(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) {
        if tap.pointee == 1, let ring = ring { ring.write(left: l, right: r, frames: n) }
    }

    func wet(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) {
        if tap.pointee == 2, let ring = ring { ring.write(left: l, right: r, frames: n) }
    }

    /// The running audio path's rates (it just started or changed).
    func rates(dry: Double, wet: Double) {
        DispatchQueue.main.async {
            guard self.rates.dry != dry || self.rates.wet != wet || self.playback == nil else { return }
            self.rates = (dry, wet)
            self.apply()
        }
    }

    // MARK: Starting and stopping (main thread)

    private func apply() {
        generation += 1
        let gen = generation
        // The audio thread stops feeding the old ring first. Its player keeps going a moment, playing silence
        // once its ring runs dry: a virtual device repeats the last audio it was given after its player stops,
        // so stopping straight away left a looping scrap of sound in the DAW.
        tap.pointee = 0
        let old = playback
        silence?.pointee = 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            // A newer change handles the old player.
            guard let self = self, gen == self.generation else { return }
            // Off: the player keeps running, playing silence. Some virtual devices (Pro Tools Audio Bridge 2-A)
            // repeat the last audio they were given once nothing plays to them, even after silence.
            guard self.on else { self.status = "Off"; return }
            old?.stop()
            self.playback = nil
            self.ring = nil
            self.refreshDevices()
            guard let dev = self.device else { self.status = "Pick the virtual device your DAW records from."; return }
            let rate = self.mode == .rec ? self.rates.wet : self.rates.dry
            guard rate > 0 else { self.status = "Ready: starts when audio is on."; return }
            do {
                let out = try AudioPlayback(device: dev)
                let ring = AudioRing(inputRate: rate, outputRate: out.sampleRate, targetFrames: 256)
                out.pair = max(0, min(self.pair, max(0, dev.outputChannels / 2 - 1)))
                let quiet = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
                quiet.initialize(to: 0)
                out.source = { l, r, n, _ in
                    if quiet.pointee != 0 { for i in 0..<n { l[i] = 0; r[i] = 0 } } else { ring.read(left: l, right: r, frames: n) }
                }
                self.silence = quiet
                try out.start()
                self.ring = ring
                self.playback = out
                self.tap.pointee = self.mode == .rec ? 2 : 1
                let ch = "\(out.pair * 2 + 1)–\(out.pair * 2 + 2)"
                self.status = self.mode == .rec
                    ? "REC: processed vocal → \(dev.name) \(ch)"
                    : "MON: dry mic → \(dev.name) \(ch) (you hear the processing here)"
                PluginLog.note("DAW send: \(self.status)")
            } catch {
                self.status = "Couldn't open \(dev.name): \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Panel

/// The Send-to-DAW strip in the Output panel: on/off, REC / MON, and the device the DAW records from.
struct DAWSendPanel: View {
    @ObservedObject var send = DAWSend.shared
    @ObservedObject var m: Studio

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("SEND TO DAW").font(.system(size: 11, weight: .heavy)).foregroundColor(Face.ink)
                Spacer(minLength: 0)
                Toggle("", isOn: $send.on).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .help("Sends your vocal to a DAW through a virtual audio device, like a console's insert REC / MON.")
            }
            HStack(spacing: 6) {
                modeButton(.rec, "REC", Color(red: 0.9, green: 0.2, blue: 0.2),
                           "REC: the DAW records the processed vocal (plug-ins and VE-22 effects printed on the take).")
                modeButton(.mon, "MON", Color(red: 0.2, green: 0.55, blue: 0.95),
                           "MON: the DAW records the dry mic; you hear the processing from VE-22 Studio while you track.")
            }
            .opacity(send.on ? 1 : 0.55)
            HStack(spacing: 6) {
                Picker("", selection: $send.deviceUID) {
                    if send.device == nil { Text("Choose a device…").tag(send.deviceUID) }
                    ForEach(send.devices, id: \.uid) { d in
                        Text(DAWSend.isVirtual(d) ? d.name : "\(d.name) (not virtual)").tag(d.uid)
                    }
                }
                .labelsHidden()
                if let d = send.device, d.outputChannels > 2 {
                    Picker("", selection: $send.pair) {
                        ForEach(0..<(d.outputChannels / 2), id: \.self) { p in Text("\(p * 2 + 1)–\(p * 2 + 2)").tag(p) }
                    }
                    .labelsHidden().frame(width: 74)
                }
                Button(action: { send.refreshDevices() }) { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).foregroundColor(Face.ink).help("Look for audio devices again")
            }
            if !send.ownDeviceInstalled || send.ownDevice == nil {
                Button(action: { send.installOwnDevice() }) {
                    Label(send.installing ? "Installing…" : "Install the “VE-22 Studio” audio device", systemImage: "arrow.down.circle")
                        .font(.system(size: 11, weight: .semibold)).foregroundColor(.white)
                        .padding(.horizontal, 10).frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.8)))
                }
                .buttonStyle(.plain).disabled(send.installing || m.live.on)
                .help("Adds an audio device named “VE-22 Studio”, so your DAW shows the audio as coming from this app. macOS asks for your password; audio stops for a few seconds. Built on BlackHole (open source, GPL-3.0).")
            } else {
                Button("Remove the VE-22 Studio audio device") { send.installOwnDevice(remove: true) }
                    .buttonStyle(.plain).font(.system(size: 10)).foregroundColor(Face.dim).disabled(send.installing || m.live.on)
            }
            if !send.installMessage.isEmpty {
                Text(send.installMessage).font(.system(size: 10, weight: .semibold)).foregroundColor(Face.ink).fixedSize(horizontal: false, vertical: true)
            }
            Text(send.on ? send.status : "Logic Pro: Settings ▸ Audio ▸ Devices: Input Device = this device, Output Device = your headphones or interface. On the vocal track pick input 1 (or 1–2 for stereo) and leave input monitoring off: you listen through VE-22 Studio.")
                .font(.system(size: 10)).foregroundColor(Face.dim).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Face.plate))
    }

    private func modeButton(_ mode: DAWSend.Mode, _ title: String, _ colour: Color, _ help: String) -> some View {
        let picked = send.mode == mode
        return Button(action: { send.mode = mode }) {
            Text(title).font(.system(size: 12, weight: .black))
                .foregroundColor(picked ? .white : Face.ink)
                .frame(maxWidth: .infinity).frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(picked ? colour : Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain).help(help)
    }
}

// MARK: - --dawsendtest

extension DAWSend {
    /// Sends a tone through a virtual device and listens on the same device's input (Pro Tools Audio Bridge,
    /// BlackHole and Loopback pass their output back to their input): REC must carry the processed side, MON the
    /// dry side, and nothing when off. Silent: nothing goes to speakers. Settings aren't saved.
    static func selfTest() {
        NSApp.setActivationPolicy(.prohibited)
        var failures = 0
        func say(_ check: String, _ pass: Bool, _ detail: String) {
            if !pass { failures += 1 }
            print("{\"check\": \"\(check)\", \"pass\": \(pass), \"detail\": \"\(detail)\"}")
            fflush(stdout)
        }
        func finish() { print("{\"done\": true, \"failures\": \(failures)}"); fflush(stdout); exit(failures == 0 ? 0 : 1) }
        func after(_ t: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        let send = DAWSend.shared
        let saved = (send.on, send.mode, send.deviceUID, send.pair)
        guard let dev = send.devices.first(where: { DAWSend.isVirtual($0) && $0.inputChannels >= 2 && $0.outputChannels >= 2 }) else {
            say("a virtual device to send through", false, "none found"); return finish()
        }
        // Listen on the device's input.
        var heard: Float = 0
        let lock = NSLock()
        guard let capture = try? AudioCapture(device: dev) else { say("listen on \(dev.name)", false, "couldn't open its input"); return finish() }
        capture.onAudio = { buffers, n, _ in
            guard let p = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            var peak: Float = 0
            for i in 0..<n { peak = max(peak, abs(p[i])) }
            lock.lock(); heard = max(heard, peak); lock.unlock()
        }
        try? capture.start()
        // Feed: a 0.5 tone on the processed side, 0.1 on the dry side, as the audio thread would.
        let rate = 48000.0, block = 256
        let wet = UnsafeMutablePointer<Float>.allocate(capacity: block), dry = UnsafeMutablePointer<Float>.allocate(capacity: block)
        var phase = 0.0
        let feeder = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dawsendtest", qos: .userInteractive))
        feeder.schedule(deadline: .now(), repeating: Double(block) / rate)
        feeder.setEventHandler {
            for i in 0..<block { let s = Float(sin(phase + Double(i) * 2 * .pi * 440 / rate)); wet[i] = 0.5 * s; dry[i] = 0.1 * s }
            phase += Double(block) * 2 * .pi * 440 / rate
            send.dry(dry, dry, block)
            send.wet(wet, wet, block)
        }
        feeder.resume()
        func measure(_ then: @escaping (Float) -> Void) {
            after(0.6) { lock.lock(); heard = 0; lock.unlock()
                after(0.8) { lock.lock(); let h = heard; lock.unlock(); then(h) } }
        }
        send.deviceUID = dev.uid
        send.pair = 0
        send.mode = .rec
        send.rates(dry: rate, wet: rate)
        send.on = true
        measure { rec in
            say("REC sends the processed vocal to the DAW device", rec > 0.35 && rec < 0.65, "\(dev.name): heard \(rec) (processed 0.5, dry 0.1); status \(send.status)")
            send.mode = .mon
            measure { mon in
                say("MON sends the dry mic to the DAW device", mon > 0.05 && mon < 0.2, "heard \(mon) (dry 0.1); status \(send.status)")
                send.on = false
                measure { off in
                    say("off sends nothing", off < 0.01, "heard \(off)")
                    feeder.cancel()
                    capture.stop()
                    send.on = saved.0; send.mode = saved.1; send.deviceUID = saved.2; send.pair = saved.3
                    after(0.3, finish)
                }
            }
        }
    }
}
