import SwiftUI
import AppKit
import Combine
import Foundation
import CryptoKit
import Darwin
import AVFoundation
import CoreAudio
import Accelerate

final class Studio: ObservableObject {
    static let shared = Studio()
    @Published var status = "Disconnected"
    @Published var log: [String] = []
    @Published var page = "Play"
    /// The Settings page shown last, so Settings reopens where you left it.
    @Published var lastSettingsPage = "HARMONY"
    /// Accessories the user owns. Their settings stay hidden until turned on.
    @Published var useFootswitches = UserDefaults.standard.bool(forKey: "VE22UseCTL") {
        didSet { UserDefaults.standard.set(useFootswitches, forKey: "VE22UseCTL") }
    }
    @Published var useExpression = UserDefaults.standard.bool(forKey: "VE22UseEXP") {
        didSet { UserDefaults.standard.set(useExpression, forKey: "VE22UseEXP") }
    }

    // MARK: Device model

    /// The modeled pedal: all memories, system settings and control state.
    @Published var device = VE22Device() {
        didSet { virtualPedal?.update(.from(device)) }
    }
    /// Saved local presets that are not stored in a pedal memory.
    @Published var library: [VE22Patch] = []
    /// Result of the last import or export.
    @Published var fileStatus = "" { didSet { if !fileStatus.isEmpty { fadeOut("file") { $0.fileStatus = "" } } } }

    // MARK: Messages go away by themselves (Dec 5: "they keep lingering")

    /// How long a passing message stays on screen.
    static let messageSeconds = 6.0
    private var fadeTokens: [String: UUID] = [:]
    /// Whether the warning on screen is waiting for you (Unmute, or the microphone fix buttons): those stay.
    var noticeNeedsAction: Bool {
        feedbackMuted || micSilenced || protectionNotice.hasPrefix("Microphone permission reset")
    }
    /// Clears a message after `messageSeconds` (or `after`), unless a newer one replaced it meanwhile.
    func fadeOut(_ slot: String, after seconds: Double = Studio.messageSeconds, _ clear: @escaping (Studio) -> Void) {
        let token = UUID()
        fadeTokens[slot] = token
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self = self, self.fadeTokens[slot] == token else { return }
            self.fadeTokens[slot] = nil
            clear(self)
        }
    }
    /// Set by the header's Save button so the Presets page prepares saving.
    @Published var presetAction = PresetAction.none
    /// What happened when the last control or parameter was offered to the hardware.
    @Published var bridgeStatus = "Local model. No hardware commands are sent."
    var bridge: VE22HardwareBridge { VE22LocalBridge(connected: midiConnected) }

    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio")
    private var stateURL: URL { folder.appendingPathComponent("device-state-v04.json") }
    private var libraryURL: URL { folder.appendingPathComponent("library-v04.json") }
    private var pendingSave: DispatchWorkItem?

    init() {
        PluginGraphicsUpkeep.start()
        VE22Names.pedalNames = (UserDefaults.standard.string(forKey: "VE22AppMode") ?? AppMode.hardware.rawValue) == AppMode.hardware.rawValue
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: stateURL), let saved = try? JSONDecoder().decode(VE22Device.self, from: data) {
            device = saved
            device.screen = .play
            device.message = ""
        } else {
            importLegacyMemoryNames()
        }
        if let data = try? Data(contentsOf: libraryURL), let saved = try? JSONDecoder().decode([VE22Patch].self, from: data) {
            library = saved
        } else {
            importLegacyPresets()
        }
        applyOutputSettings()
        deviceWatch.onChange = { [weak self] change in self?.audioHardwareChanged(change) }
        deviceWatch.start()
        recoverLiveAfterCrash()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            self?.liveAppWillQuit()
        }
    }

    /// Sends one physical-control action through the model and the bridge.
    func press(_ input: VE22Input) {
        device.handle(input)
        report(bridge.send(input), input.label)
        scheduleSave()
    }

    // MARK: Undo, redo and A/B

    private var undoStack: [VE22Patch] = []
    private var redoStack: [VE22Patch] = []
    private var lastUndoMark = Date.distantPast
    @Published var compareB: VE22Patch?
    @Published var showingB = false
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    /// Records the edit buffer before a change. Changes within half a
    /// second (one knob drag) become one undo step.
    private func markUndo() {
        if Date().timeIntervalSince(lastUndoMark) > 0.5 {
            undoStack.append(device.buffer)
            if undoStack.count > 100 { undoStack.removeFirst() }
            redoStack.removeAll()
        }
        lastUndoMark = Date()
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(device.buffer)
        device.buffer = previous
        device.edited = true
        objectWillChange.send()
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(device.buffer)
        device.buffer = next
        device.edited = true
        objectWillChange.send()
    }

    /// Swaps between two versions of the preset to compare them.
    func toggleCompare() {
        let current = device.buffer
        device.buffer = compareB ?? current
        compareB = current
        showingB.toggle()
        device.edited = true
    }

    func setParameter(_ id: String, _ value: Int) {
        guard device.value(id) != value else { return }
        markUndo()
        device.set(id, value)
        report(bridge.send(parameter: id, value: device.value(id)), "\(id) = \(device.text(id))")
        scheduleSave()
    }

    private func report(_ result: VE22BridgeResult, _ action: String) {
        switch result {
        case .sent: bridgeStatus = "Sent to VE-22: \(action)"
        case .notVerified: bridgeStatus = "Local only: \(action). No verified VE-22 command yet."
        case .disconnected: bridgeStatus = "Local only: \(action). VE-22 not connected."
        }
    }

    private var lastMicStatus: AVAuthorizationStatus?

    /// Notices when you change the microphone permission (in the prompt or in
    /// System Settings) and clears the warnings that no longer apply.
    private func followMicrophonePermission() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        guard status != lastMicStatus else { return }
        let before = lastMicStatus
        lastMicStatus = status
        objectWillChange.send()
        guard status == .authorized, before != nil else { return }
        micSilenced = false
        if protectionNotice.contains("mic") || protectionNotice.contains("Microphone") { protectionNotice = "" }
        if audioCheck.contains("silence") || audioCheck.contains("didn't start") { audioCheck = "" }
        if audioStatus.contains("Microphone access is off") { audioStatus = "Microphone allowed. Turn on input monitoring (the I) to hear yourself." }
        if inputOpenedBeforeAllowed && !selfTesting {
            // This run already opened the mic while it wasn't allowed: it would stay silent.
            notice("Microphone allowed. Restarting VE22 Studio so macOS passes the mic to it…")
            let resume = audioRunning
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in restartApp(resumeMonitoring: resume) }
            return
        }
        notice("Microphone allowed. Turn on input monitoring (the I) to hear yourself. If the mic stays silent, the app restarts itself once to pick it up.")
    }

    func tick() {
        followMicrophonePermission()
        followPresetChain()
        guard device.loop == .recording else { return }
        device.tick(now: Date().timeIntervalSinceReferenceDate)
    }

    // MARK: Footswitch and button timing

    private var lastRelease: [String: Date] = [:]
    static let doublePressWindow = 0.4

    func footswitch(_ f: VE22Footswitch, released held: Double) {
        let key = "foot-\(f.rawValue)"
        let now = Date()
        if f == .echo, device.loop != .off, held < VE22Device.holdTime,
           let last = lastRelease[key], now.timeIntervalSince(last) < Self.doublePressWindow {
            lastRelease[key] = nil
            press(.footDoublePress(.echo))
            return
        }
        lastRelease[key] = now
        press(.footUp(f, heldFor: held))
    }

    func button(_ b: VE22Button, released held: Double) {
        let key = "button-\(b.rawValue)"
        let now = Date()
        if held >= VE22Device.holdTime { press(.hold(b)); return }
        if let last = lastRelease[key], now.timeIntervalSince(last) < Self.doublePressWindow {
            lastRelease[key] = nil
            press(.doublePress(b))
            return
        }
        lastRelease[key] = now
        press(.press(b))
    }

    // MARK: Memories and library

    func saveToLibrary(name: String) {
        var patch = device.buffer
        patch.name = name.isEmpty ? patch.name : name
        patch.origin = .user
        library.append(patch)
        persistLibrary()
        record("Saved \(patch.name) to local library")
    }

    func loadFromLibrary(_ patch: VE22Patch) {
        device.buffer.values = patch.values
        device.buffer.name = patch.name
        device.edited = true
        bridgeStatus = "Loaded \(patch.name) into the edit buffer. Write it to a memory to keep it."

        scheduleSave()
    }

    func removeFromLibrary(at index: Int) {
        guard library.indices.contains(index) else { return }
        library.remove(at: index)
        persistLibrary()
    }

    func exportCatalog() {
        let url = folder.appendingPathComponent("ve22-parameter-catalog.json")
        let rows: [[String: String]] = VE22Catalog.all.map { p in
            var row = ["id": p.id, "block": p.block, "label": p.label, "scope": p.scope.rawValue, "source": p.source,
                       "initial": p.display(p.initial)]
            switch p.kind {
            case .number(let min, let max, let unit, let zero, _):
                row["range"] = "\(zero ?? p.display(min))…\(p.display(max))"
                row["unit"] = unit
            case .choice(let values): row["values"] = values.joined(separator: ", ")
            case .assignTarget: row["values"] = "Depends on CATEGORY and TYPE"
            case .assignValue: row["range"] = "Range of the selected TARGET"
            }
            if !p.conditions.isEmpty {
                row["when"] = p.conditions.map { "\($0.parameter) is \($0.values.joined(separator: " / "))" }.joined(separator: "; ")
            }
            if p.unverifiedSteps { row["note"] = "Steps not listed in the manuals" }
            return row
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(rows).write(to: url, options: .atomic)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch { record("Catalog export failed: \(error.localizedDescription)") }
    }

    // MARK: Persistence

    func scheduleSave() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.persistDevice() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func persistDevice() {
        do { try JSONEncoder().encode(device).write(to: stateURL, options: .atomic) }
        catch { record("Device state save failed: \(error.localizedDescription)") }
    }

    func persistLibrary() {
        do { try JSONEncoder().encode(library).write(to: libraryURL, options: .atomic) }
        catch { record("Library save failed: \(error.localizedDescription)") }
    }

    /// Presets saved by v0.3.x (presets.json). The file itself is left in place.
    private struct LegacyPreset: Decodable {
        var name: String
        var values: [Double]
        var enabled: [Bool]
        var types: [String: String]?
    }

    private func importLegacyPresets() {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("presets.json")),
              let old = try? JSONDecoder().decode([LegacyPreset].self, from: data) else { return }
        let oldTypes: [String: [String]] = [
            "Harmony": ["Double", "Triple", "↓4", "↑3", "↓4 + Double", "↑3 + Double", "↓6, ↓4", "↑3, ↓4", "↑3, ↑5", "Manual"],
            "Effect": ["Pitch Correct", "Short Delay", "Chorus", "Flanger", "Phaser", "Vibrato", "Distortion", "Distortion + Chorus", "Distortion + Flanger", "Distortion + Phaser", "Ring Mod", "Slicer", "Radio", "Lo-Fi"],
            "Echo": ["Ambience", "Room", "Hall", "Plate", "Delay", "Delay + Ambience", "Delay + Room", "Delay + Hall", "Delay + Plate"]
        ]
        library = old.filter { $0.values.count == 4 && $0.enabled.count == 3 }.map { preset in
            var patch = VE22Patch(name: preset.name, values: [:], origin: .imported)
            patch.values["HARMONY/E.LEVEL"] = Int(preset.values[1])
            patch.values["ECHO/LEVEL"] = Int(preset.values[3])
            for (index, block) in ["HARMONY", "EFFECT", "ECHO"].enumerated() {
                patch.values["\(block)/SW"] = preset.enabled[index] ? 1 : 0
                let page = block.capitalized
                if let type = preset.types?[page], let i = oldTypes[page]?.firstIndex(of: type) {
                    patch.values["\(block)/TYPE"] = i
                }
            }
            return patch
        }
        if !library.isEmpty {
            persistLibrary()
            record("Imported \(library.count) preset(s) from v0.3")
        }
    }

    /// Local names given to user memories in v0.3.x.
    private func importLegacyMemoryNames() {
        let names = UserDefaults.standard.dictionary(forKey: "VE22UserMemoryNames") as? [String: String] ?? [:]
        for (slot, name) in names where slot.hasPrefix("U") {
            device.memories[slot]?.name = name
            device.memories[slot]?.origin = .user
        }
        if device.current == "U01", let first = device.memories["U01"] { device.buffer = first }
    }

    // MARK: Discovery

    @Published var running = false
    @Published var checks = 0
    @Published var replies = 0
    let installedVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.21.58"
    let updateURL = "https://github.com/josephbrooks7/ve22-studio/releases/latest/download/manifest.json"
    @Published var updateStatus = "No release feed configured"
    private var connectionMonitor: AnyCancellable?
    struct Knowledge: Codable { var menus: [String]; var slots: [String]; var identity: String?; var completed: Bool; var blocked: String; var priorRequests: Int }
    @Published var knowledge = Knowledge(menus: [], slots: [], identity: nil, completed: false, blocked: "Not started", priorRequests: 0)
    @Published var search = ""

    @Published var stage = "Ready"
    private var identityRequest: UUID?
    var checkingIdentity: Bool { identityRequest != nil }
    private(set) var midiConnected = false
    private var identityFrame: [UInt8] = []
    func persistKnowledge(){ do { try JSONEncoder().encode(knowledge).write(to:folder.appendingPathComponent("knowledge-v03.json"),options:.atomic) } catch {record("Knowledge save failed: \(error.localizedDescription)")} }
    func restoreKnowledge(){if let data=try? Data(contentsOf:folder.appendingPathComponent("knowledge-v03.json")),let k=try? JSONDecoder().decode(Knowledge.self,from:data){knowledge=k}}
    private func finishLearning(_ outcome: String) {
        running = false
        knowledge.completed = true
        knowledge.blocked = "No verified parameter or preset read command."
        stage = "Catalog complete. " + outcome
        persistKnowledge()
        record(stage)
    }
    func revealKnowledge(){NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent("knowledge-v03.json")])}

    func record(_ s:String){let line = "\(ISO8601DateFormatter().string(from: Date()))  \(s)"; log.append(line); let url=folder.appendingPathComponent("discovery-history.txt"); if !FileManager.default.fileExists(atPath:url.path){FileManager.default.createFile(atPath:url.path,contents:nil)}; if let f=try? FileHandle(forWritingTo:url){f.seekToEndOfFile();f.write(Data((line+"\n").utf8));f.closeFile()}}
    func learn(){guard !running, identityRequest == nil, observationStart == nil else{return};running=true;stage="Loading documented device catalog";knowledge.menus=VE22Catalog.menu.map{$0.title};knowledge.slots=VE22Catalog.slots;knowledge.priorRequests=26;knowledge.completed=false;knowledge.blocked="Checking connection";persistKnowledge();record("Catalog imported: \(VE22Catalog.all.count) documented parameters. 26 distinct previous speculative requests excluded; no verified new read commands.");stage="Verifying hardware identity";identify()}
    func startConnectionMonitor() {
        guard connectionMonitor == nil else { return }
        restoreKnowledge()
        pollConnection()
        connectionMonitor = Timer.publish(every: 5, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            self?.pollConnection()
        }
    }

    private func pollConnection() {
        let endpoints = ve_endpoint_state()
        if midiConnected && endpoints != 2 {
            ve_close()
            midiConnected = false
            identityRequest = nil
            identityFrame.removeAll()
            if running { finishLearning("VE-22 disconnected.") }
            if autoLearning { learner?.stop("The VE-22 was disconnected.") }
            observationStart = nil
            samplePackets.removeAll()
            status = "Waiting for VE-22 USB MIDI"
            record(status)
        }
        if !midiConnected && endpoints == 1 { connect() }
        if !midiConnected && status == "Disconnected" { status = "Waiting for VE-22 USB MIDI" }
    }

    func pause() {
        identityRequest = nil
        identityFrame.removeAll()
        running = false
        stage = "Paused"
        status = "Identity check paused"
        knowledge.blocked = "Discovery paused"
        persistKnowledge()
        record(stage)
    }

    @Published var checkingUpdate = false
    @Published var installingUpdate = false
    @Published var release: Release?

    struct Release: Decodable {
        let version: String
        let notes: String
        let appURL: String?
        let appSHA256: String?

        var installer: (URL, String)? {
            guard version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
                  let hash = appSHA256?.lowercased(),
                  hash.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil,
                  let url = URL(string: "https://github.com/josephbrooks7/ve22-studio/releases/download/v\(version)/VE22-Studio-App-v\(version).zip"),
                  url.absoluteString == appURL else { return nil }
            return (url, hash)
        }
    }

    func checkUpdate() {
        guard !checkingUpdate, !installingUpdate, let url = URL(string: updateURL) else { return }
        checkingUpdate = true
        release = nil
        updateStatus = "Checking for updates…"
        URLSession.shared.dataTask(with: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)) { data, response, error in
            DispatchQueue.main.async {
                self.checkingUpdate = false
                guard (response as? HTTPURLResponse)?.statusCode == 200, let data = data,
                      let candidate = try? JSONDecoder().decode(Release.self, from: data) else {
                    self.updateStatus = error?.localizedDescription ?? "Could not read the update feed."
                    return
                }
                guard candidate.version.compare(self.installedVersion, options: .numeric) == .orderedDescending else {
                    self.updateStatus = "You're up to date."
                    return
                }
                self.release = candidate
                self.updateStatus = candidate.installer == nil
                    ? "Version \(candidate.version) has no in-app installer."
                    : "Update available: \(candidate.version)"
            }
        }.resume()
    }

    func installUpdate() {
        guard !installingUpdate, let release = release, let (url, hash) = release.installer else { return }
        let installedApp = Bundle.main.bundleURL
        installingUpdate = true
        updateStatus = "Downloading \(release.version)…"
        URLSession.shared.downloadTask(with: url) { file, response, error in
            do {
                if let error = error { throw error }
                guard (response as? HTTPURLResponse)?.statusCode == 200, let file = file else {
                    throw UpdateError("The release download failed.")
                }
                DispatchQueue.main.async { self.updateStatus = "Verifying and installing…" }
                try Self.replaceApp(at: installedApp, withArchive: file, version: release.version, hash: hash)
                DispatchQueue.main.async {
                    self.release = nil
                    self.updateStatus = "Installed \(release.version). Restarting…"
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.createsNewApplicationInstance = true
                    NSWorkspace.shared.openApplication(at: installedApp, configuration: configuration) { app, _ in
                        DispatchQueue.main.async {
                            if app != nil {
                                NSApplication.shared.terminate(nil)
                            } else {
                                self.installingUpdate = false
                                self.updateStatus = "Installed \(release.version). Quit and reopen VE-22 Studio."
                            }
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.installingUpdate = false
                    self.updateStatus = "Update failed: \(error.localizedDescription)"
                }
            }
        }.resume()
    }

    private struct UpdateError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private static func replaceApp(at installedApp: URL, withArchive archive: URL, version: String, hash: String) throws {
        let files = FileManager.default
        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == hash else { throw UpdateError("The download checksum did not match.") }

        let parent = installedApp.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".ve22-update-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }
        let unpack = Process()
        unpack.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unpack.arguments = ["-x", "-k", archive.path, staging.path]
        try unpack.run()
        unpack.waitUntilExit()
        guard unpack.terminationStatus == 0 else { throw UpdateError("The app archive could not be extracted.") }

        let stagedApp = staging.appendingPathComponent("VE22 Studio.app", isDirectory: true)
        guard let bundle = Bundle(url: stagedApp),
              bundle.bundleIdentifier == Bundle.main.bundleIdentifier,
              bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version,
              let executable = bundle.executableURL, files.isExecutableFile(atPath: executable.path) else {
            throw UpdateError("The archive did not contain the expected VE-22 Studio app.")
        }

        let backup = parent.appendingPathComponent("VE22 Studio previous \(UUID().uuidString).app", isDirectory: true)
        try files.moveItem(at: stagedApp, to: backup)
        // Exchange the two bundles atomically. The running app becomes the backup.
        let result = installedApp.path.withCString { current in
            backup.path.withCString { replacement in
                renameatx_np(AT_FDCWD, current, AT_FDCWD, replacement, UInt32(RENAME_SWAP))
            }
        }
        guard result == 0 else {
            let reason = String(cString: strerror(errno))
            try? files.removeItem(at: backup)
            throw UpdateError("The installed app could not be replaced (\(reason)).")
        }
    }

    func connect() {
        guard identityRequest == nil, observationStart == nil else { return }
        let result = ve_open { ptr in
            guard let ptr = ptr else { return }
            let packet = String(cString: ptr)
            DispatchQueue.main.async { Studio.shared.receiveIdentityPacket(packet) }
        }
        midiConnected = result == 0
        status = midiConnected ? "MIDI connected" : "VE-22 MIDI unavailable (\(result))"
        record(status)
        if midiConnected {
            record("Automatic passive MIDI monitoring started")
            learn()
        }
    }

    func identify() {
        guard identityRequest == nil, observationStart == nil else { return }
        guard midiConnected else {
            completeIdentityCheck("VE-22 MIDI unavailable. Check USB MODE = VENDOR and the BOSS driver.")
            return
        }
        let request = UUID()
        identityRequest = request
        identityFrame.removeAll()
        checks += 1
        status = "Checking VE-22 identity"
        record("TX F0 7E 7F 06 01 F7")
        let result = ve_identity()
        guard result == 0 else {
            completeIdentityCheck("Identity request failed to send (\(result)).")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self = self, self.identityRequest == request else { return }
            self.completeIdentityCheck("No VE-22 identity reply within 5 seconds.")
        }
    }

    @Published var observationLabel = ""
    @Published var observationStart: Int?
    @Published var observationResult = ""
    @Published var packetsReceived = 0
    private var samplePackets: [String] = []
    private var evidenceURL: URL { folder.appendingPathComponent("memory-observations.json") }

    private struct MemoryObservation: Codable {
        let label: String
        let packet: String
        let date: Date
    }

    private func saveObservation(label: String, packet: String) {
        do {
            var observations: [MemoryObservation] = []
            if FileManager.default.fileExists(atPath: evidenceURL.path) {
                observations = try JSONDecoder().decode([MemoryObservation].self, from: Data(contentsOf: evidenceURL))
            }
            observations.append(MemoryObservation(label: label, packet: packet, date: Date()))
            try JSONEncoder().encode(observations).write(to: evidenceURL, options: .atomic)
            let matching = observations.filter { $0.label == label && $0.packet == packet }.count
            if matching >= 2 {
                observationResult += " Same packet seen in \(matching) labeled examples."
            }
        } catch {
            record("Could not save observation: \(error.localizedDescription)")
        }
    }

    func startMemoryObservation() {
        samplePackets.removeAll()
        observationStart = packetsReceived
        observationResult = ""
        record("Passive memory observation started")
    }

    func finishMemoryObservation() {
        guard let start = observationStart else { return }
        let packets = packetsReceived - start
        let label = observationLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        observationResult = "\(packets) incoming MIDI packet(s). Active memory unverified."
        if !label.isEmpty, packets == 1, let packet = samplePackets.first {
            saveObservation(label: label, packet: packet)
        }
        record("Passive observation \(label): \(observationResult)")
        samplePackets.removeAll()
        observationStart = nil
    }

    private func receiveIdentityPacket(_ packet: String) {
        let bytes = packet.split(separator: " ").dropFirst().compactMap { UInt8($0, radix: 16) }
        if autoLearning {
            feedLearner(bytes)
            return
        }
        if identityRequest == nil {
            for message in midiParser.feed(bytes) { handleIncoming(message) }
        }
        guard bytes.contains(where: { $0 < 0xF8 }) else { return }
        if identityRequest == nil {
            packetsReceived += 1
            if observationStart != nil && samplePackets.isEmpty { samplePackets.append(packet) }
        }
        record(packet)
        guard identityRequest != nil else { return }
        for token in packet.split(separator: " ").dropFirst() {
            guard let byte = UInt8(token, radix: 16) else {
                identityFrame.removeAll()
                return
            }
            if byte == 0xF0 {
                identityFrame = [byte]
            } else if byte >= 0xF8 {
                continue
            } else if !identityFrame.isEmpty {
                identityFrame.append(byte)
                if byte == 0xF7 {
                    if matchesVE22Identity(identityFrame) {
                        replies += 1
                        knowledge.identity = "RX " + identityFrame.map { String(format: "%02X", $0) }.joined(separator: " ")
                        completeIdentityCheck("VE-22 identity verified.")
                        return
                    }
                    identityFrame.removeAll()
                } else if byte >= 0x80 || identityFrame.count >= 15 {
                    identityFrame.removeAll()
                }
            }
        }
    }

    private func matchesVE22Identity(_ frame: [UInt8]) -> Bool {
        // Roland manufacturer, VE-22 family and member IDs from the captured reply.
        frame.count == 15 && frame[0] == 0xF0 && frame[1] == 0x7E &&
        frame[2] < 0x80 && Array(frame[3...9]) == [0x06, 0x02, 0x41, 0x08, 0x05, 0x00, 0x00] &&
        frame[10...13].allSatisfy { $0 < 0x80 } && frame[14] == 0xF7
    }

    private func completeIdentityCheck(_ outcome: String) {
        identityRequest = nil
        identityFrame.removeAll()
        status = outcome
        record(outcome)
        if running { finishLearning(outcome) } else { persistKnowledge() }
        if learnAfterIdentity {
            learnAfterIdentity = false
            if identityBytes.isEmpty { learnStatus = outcome } else { DispatchQueue.main.async { self.startAutoLearn() } }
        }
    }

    // MARK: Audio

    @Published var audioDevices: [AudioDevice] = []
    @Published var sourceUID = UserDefaults.standard.string(forKey: "VE22AudioSource") ?? ""
    @Published var pedalUID = UserDefaults.standard.string(forKey: "VE22AudioPedal") ?? ""
    @Published var monitorUID = UserDefaults.standard.string(forKey: "VE22AudioMonitor") ?? ""
    @Published var sourceChannel = 0
    @Published var returnPair = 0
    @Published var monitorPair = 0
    @Published var audioMode: AudioMode = UserDefaults.standard.object(forKey: "VE22PedalInChain") as? Bool == false ? .direct
        : (UserDefaults.standard.string(forKey: "VE22AppMode") == AppMode.software.rawValue ? .virtual : .pedal) {
        didSet { if (audioMode != .direct) != pedalInChain { pedalInChain = audioMode != .direct } }
    }
    /// Whether the VE-22 is part of the chain. Taking it out leaves only your plug-ins.
    @Published var pedalInChain = UserDefaults.standard.object(forKey: "VE22PedalInChain") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(pedalInChain, forKey: "VE22PedalInChain")
            if pedalInChain != (audioMode != .direct) { audioMode = pedalInChain ? (appMode == .hardware ? .pedal : .virtual) : .direct }
        }
    }
    @Published var appMode: AppMode = AppMode(rawValue: UserDefaults.standard.string(forKey: "VE22AppMode") ?? "") ?? .hardware

    /// Switches between the real pedal and the virtual one.
    func setAppMode(_ mode: AppMode) {
        guard mode != appMode else { return }
        VE22Names.pedalNames = mode == .hardware
        appMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "VE22AppMode")
        let wasRunning = audioRunning
        if wasRunning { stopAudio() }
        audioMode = !pedalInChain ? .direct : (mode == .hardware ? .pedal : .virtual)
        if mode == .software, ["Learn Device"].contains(page) { page = "Pedal" }
        if wasRunning { startAudio() }
    }

    func toggleAudio() {
        if audioRunning { waitingSetup = nil; waitingForDevices = []; stopAudio(); return }
        if audioDevices.isEmpty { refreshDevices() }
        startAudio()
    }
    /// The software VE-22, running while Audio is in virtual mode.
    private(set) var virtualPedal: VE22Processor?
    @Published var audioRunning = false
    @Published var audioStatus = "Stopped"
    @Published var sourceLevel: Float = 0
    @Published var returnLevel: Float = 0
    /// Audio reaching each chain slot since the last look (input peak; 0: no render), why a slot
    /// isn't processing (a bypass the app made, a load or render failure), and the chain's state
    /// for the status bar ("Chain: 2 plug-ins processing" / "Chain: not in audio path").
    /// Noise removal for the current input (saved per input device and with presets).
    @Published var noise = NoiseSettings()
    @Published var noiseStats = NoiseStats()
    /// Seconds left while learning the room noise (nil: not learning).
    @Published var noiseLearnCountdown: Int?
    @Published var noiseStatus = ""
    var noiseStore = NoiseStore.load()
    var noiseInputUID = ""
    @Published var slotActivity: [UUID: Float] = [:]
    /// Each plug-in's delay in ms (measured or reported, whichever is longer), for its tile.
    @Published var slotDelays: [UUID: Double] = [:]
    /// "Low delay": switch on each plug-in's own low-latency setting when it has one (Auto-Tune Pro's
    /// Latency Removal: 60.8 → 2.8 ms measured). On by default; applied when the plug-in loads.
    @Published var lowDelayPlugins = UserDefaults.standard.object(forKey: "VE22LowDelayPlugins") as? Bool ?? true
    func setLowDelayPlugins(_ on: Bool) {
        lowDelayPlugins = on
        PluginChain.lowDelayPlugins = on
        UserDefaults.standard.set(on, forKey: "VE22LowDelayPlugins")
        record("Low delay plug-in settings \(on ? "on" : "off")")
        restartAudioIfRunning()
    }
    /// Tile note for a plug-in over 10 ms: whether its delay can be lowered, and faster ones you have.
    func lateNote(_ s: PluginChain.Slot, _ ms: Double) -> String {
        if !s.lowDelaySet.isEmpty && !lowDelayPlugins {
            return String(format: "+%.0f ms — turn on ⚡ Low delay (it has %@)", ms, s.lowDelaySet[0])
        }
        var note = s.lowDelaySet.isEmpty
            ? String(format: "+%.0f ms look-ahead built into it (no low-latency setting) — late for live monitoring", ms)
            : String(format: "+%.0f ms even in its low-latency mode", ms)
        let faster = fasterAlternatives(to: s.item.plugin)
        if !faster.isEmpty {
            note += ". Faster ones you have: " + faster.map { String(format: "%@ (%.1f ms)", $0.name, $0.ms) }.joined(separator: ", ")
        }
        return note
    }

    /// Delays measured by the plug-in tests (plugin-audio-tests.json), by plug-in id.
    private static var testedDelays: [String: Double] = {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio/plugin-audio-tests.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let plugins = json["plugins"] as? [String: [String: Any]] else { return [:] }
        var out: [String: Double] = [:]
        for (id, r) in plugins where (r["status"] as? String) == "pass" || (r["status"] as? String) == "warn" {
            if let ms = (r["measuredDelayMs"] as? Double) ?? (r["latencyMs"] as? Double) { out[id] = ms }
        }
        return out
    }()
    private var alternativesCache: [String: [(name: String, ms: Double)]] = [:]

    /// Up to 3 plug-ins of the same kind you can use here that add under 5 ms.
    func fasterAlternatives(to plugin: VE22Plugin) -> [(name: String, ms: Double)] {
        if let cached = alternativesCache[plugin.id] { return cached }
        let kind = Self.pluginType(plugin)
        var seen = Set<String>()
        let found = pickablePlugins
            .filter { $0.id != plugin.id && $0.name != plugin.name && Self.pluginType($0) == kind }
            .compactMap { p -> (name: String, ms: Double)? in
                guard let ms = Self.testedDelays[p.id] ?? knownDelays[p.id], ms < 5, seen.insert(p.name).inserted else { return nil }
                return (p.name, ms)
            }
            .sorted { $0.ms < $1.ms }
        let best = Array(found.prefix(3))
        alternativesCache[plugin.id] = best
        return best
    }

    /// What you hear: mic to ears, in ms (devices, buffers and plug-ins), while monitoring.
    var totalDelayMs: Double? {
        guard audioRunning else { return nil }
        let h = audioHealth
        return (h.hardware + h.buffering) * 1000 + ((router.before?.latency ?? 0) + (router.after?.latency ?? 0)) * 1000
    }
    /// The last delay measured for each plug-in (by plug-in id), kept between runs so the tile
    /// shows it before monitoring starts.
    @Published var knownDelays: [String: Double] = (UserDefaults.standard.dictionary(forKey: "VE22KnownDelays") as? [String: Double]) ?? [:]
    @Published var slotNotes: [UUID: String] = [:]
    @Published var chainLive = ""
    private var lastRenders: [UUID: Int] = [:]
    private var chainTimer: Timer?
    private var chainLogged = Date.distantPast
    /// Prints the chain's state every second while monitoring (started from Terminal, or `--chainlog`).
    static let chainLog = CommandLine.arguments.contains("--chainlog") || isatty(1) != 0

    /// What the running audio does with the chain, 10 times a second (a timer, so it runs without a window too).
    func watchChain() {
        guard audioRunning else { return }
        followPluginDelays()
        followSpeakerSetup()
        if let n = router.noise, noise.level != .off || noise.lowCut { noiseStats = n.left.stats }
        let slots = (router.before?.slots ?? []) + (router.after?.slots ?? [])
        var activity: [UUID: Float] = [:], notes: [UUID: String] = [:]
        for s in slots {
            let id = s.item.id
            let fresh = s.renders != lastRenders[id]
            lastRenders[id] = s.renders
            activity[id] = fresh ? max(s.inputPeak, 1e-6) : 0
            s.inputPeak = 0
            if s.bypassed, let reason = s.bypassReason { notes[id] = reason }
            else if s.lastStatus != noErr { notes[id] = "Can't process: error \(s.lastStatus) — audio passes untouched" }
        }
        let hostable = chain.filter { AUScanner.description($0.plugin) != nil }
        for item in hostable where !slots.contains(where: { $0.item.id == item.id }) { notes[item.id] = "Didn't load — not in the audio path" }
        let processing = slots.filter { !$0.bypassed && $0.lastStatus == noErr && (activity[$0.item.id] ?? 0) > 0 }.count
        var delays: [UUID: Double] = [:]
        var slowest: (name: String, ms: Double)?
        for c in [router.before, router.after].compactMap({ $0 }) {
            for s in c.slots {
                let ms = Double(s.delayFrames(sampleRate: c.sampleRate)) / c.sampleRate * 1000
                delays[s.item.id] = ms
                guard !s.bypassed else { continue }
                if ms > (slowest?.ms ?? 0) { slowest = (s.item.plugin.name, ms) }
                // Each plug-in in the chain on its own: over 10 ms, say why and what to do about it.
                if ms > 10 && notes[s.item.id] == nil { notes[s.item.id] = lateNote(s, ms) }
            }
        }
        if delays != slotDelays {
            slotDelays = delays
            var known = knownDelays
            for c in [router.before, router.after].compactMap({ $0 }) {
                for s in c.slots { known[s.item.plugin.id] = Double(s.delayFrames(sampleRate: c.sampleRate)) / c.sampleRate * 1000 }
            }
            if known != knownDelays { knownDelays = known; UserDefaults.standard.set(known, forKey: "VE22KnownDelays") }
        }
        let total = ((router.before?.latency ?? 0) + (router.after?.latency ?? 0)) * 1000
        var live = hostable.isEmpty ? "" : processing == 0 ? "Chain: not in audio path" : "Chain: \(processing) plug-in\(processing == 1 ? "" : "s") processing"
        if !live.isEmpty && total >= 0.5 {
            live += String(format: " · plug-ins make you %.0f ms late", total)
            if let s = slowest, s.ms >= 5, s.ms < total - 0.5 || slots.count > 1 { live += String(format: " (most from %@, %.0f ms)", s.name, s.ms) }
        }
        if activity != slotActivity { slotActivity = activity }
        if notes != slotNotes { slotNotes = notes }
        if live != chainLive { chainLive = live }
        guard Self.chainLog, Date().timeIntervalSince(chainLogged) >= 1 else { return }
        chainLogged = Date()
        func describe(_ c: PluginChain?) -> String {
            guard let c = c else { return "nil" }
            return "\(c.slots.count) slot\(c.slots.count == 1 ? "" : "s")"
        }
        var line = "[chain] path \(router.path) mode \(audioMode.rawValue) before \(describe(router.before)) after \(describe(router.after))"
        for s in slots {
            let rate = router.before?.slots.contains { $0 === s } == true ? router.before!.sampleRate : router.after?.sampleRate ?? 44100
            line += String(format: " | %@ bypassed %@ renders %d in %.1f dB backlog %d delay %.1f ms (reports %.1f, measured %@)", s.item.plugin.name, s.bypassed ? "yes" : "no", s.renders,
                           20 * log10(max(activity[s.item.id] ?? 0, 1e-9)), s.backlog, Double(s.delayFrames(sampleRate: rate)) / rate * 1000, s.unit.latency * 1000,
                           s.measuredFrames < 0 ? "–" : String(format: "%.1f", Double(s.measuredFrames) / rate * 1000))
            let sides = s.takeSides()
            func db(_ x: Float) -> String { x > 1e-7 ? String(format: "%.0f", 20 * log10(x)) : "-inf" }
            line += " out L \(db(sides.l)) R \(db(sides.r)) dB, L/R differ \(db(sides.diff)) dB"
            if let note = notes[s.item.id] { line += " (\(note))" }
        }
        let outDiff = router.finish.takeDiff()
        line += outDiff > 1e-7 ? String(format: " | at the output L/R differ %.0f dB", 20 * log10(outDiff)) : " | at the output L = R"
        if router.feedback.muted { line += " | MUTED by the feedback guard" }
        let badChain = router.afterChainCheck.takeBlocks(), badOut = router.outputCheck.takeBlocks()
        if badChain + badOut > 0 {
            line += String(format: " | IMPOSSIBLE AUDIO silenced: %d block(s) right after the plug-ins, %d at the output (worst %.0f dB)",
                           badChain, badOut, 20 * log10(max(router.afterChainCheck.worst, router.outputCheck.worst, 1e-6)))
        }
        let fb = router.feedback
        line += String(format: " | ringing check: out %.0f dB, level wobble %.0f%%, pitch wobble %.0f%%, notches %d%@",
                       20 * log10(max(fb.lastLevel, 1e-6)), fb.lastLevelSpread * 100, fb.lastPitchSpread * 100, fb.notchCount, fb.notchMode ? "" : " (mute mode)")
        if let t = totalDelayMs { line += String(format: " | mic to ears %.0f ms", t) }
        let health = router.currentHealth()
        line += " | dropouts \(health.underruns), skips \(health.drops), CPU \(Int((health.dspLoad * 100).rounded()))% (peak \(Int((health.dspPeak * 100).rounded()))%)"
        if router.path == "voice" { line += ", voice engine restarted \(router.voiceRestarts)×" }
        print(line + " | " + (live.isEmpty ? "no plug-ins in the chain" : live))
        fflush(stdout)
    }
    @Published var measurements: [VE22Measurement] = []
    @Published var measuring = false
    /// Sample rate for every device, or 0 to match the output device.
    @Published var sampleRateChoice: Double = UserDefaults.standard.double(forKey: "VE22SampleRate")
    /// Hardware buffer in frames. Smaller is less delay but more work for the Mac.
    @Published var bufferChoice: Int = {
        let v = UserDefaults.standard.integer(forKey: "VE22BufferFrames")
        return v > 0 ? v : 128
    }()
    /// Grow the buffers after a dropout and shrink them while clean; lower them when the measured delay is high.
    @Published var autoLatency = UserDefaults.standard.object(forKey: "VE22AutoLatency") as? Bool ?? true
    /// Bypass plug-ins that add look-ahead delay while monitoring, like Logic's Low Latency Mode.
    @Published var lowLatencyMode = UserDefaults.standard.bool(forKey: "VE22LowLatency")
    @Published var audioHealth = AudioHealth()
    /// Lower the Mac's input level when the mic clips.
    @Published var autoGain = UserDefaults.standard.object(forKey: "VE22AutoGain") as? Bool ?? true
    /// Mute the output when feedback is heard.
    @Published var feedbackProtection = UserDefaults.standard.object(forKey: "VE22FeedbackGuard") as? Bool ?? true
    /// Raise the buffer or bypass the heaviest plug-in instead of breaking up.
    @Published var cpuGuard = UserDefaults.standard.object(forKey: "VE22CPUGuard") as? Bool ?? true
    /// The app's own input gain in dB, applied right after the mic.
    @Published var inputTrimDB: Double = UserDefaults.standard.double(forKey: "VE22InputTrim")
    /// Warnings fade after a few seconds too, except the ones waiting for you: the feedback mute (Unmute) and
    /// a microphone that macOS silenced (its fix buttons). A warning that's still true is shown again when it recurs.
    @Published var protectionNotice = "" {
        didSet {
            guard !protectionNotice.isEmpty, protectionNotice != oldValue else { return }
            fadeOut("protection", after: 8) { m in
                if !m.feedbackMuted, !m.micSilenced, !m.protectionNotice.hasPrefix("Microphone permission reset") { m.protectionNotice = "" }
            }
        }
    }
    @Published var feedbackMuted = false
    @Published var micClipping = false
    private var overloadStreak = 0
    private var lastClip = Date.distantPast
    private var lastVolumeChange = Date.distantPast
    private var silentChecks = 0
    @Published var micSilenced = false

    /// Saves and shares what the mic path looks like when it goes silent, so
    /// the cause can be found without more testing.
    func sendMicReport() {
        var report = router.micReport()
        report["date"] = ISO8601DateFormatter().string(from: Date())
        report["permission"] = microphoneStatus
        report["bundlePath"] = Bundle.main.bundlePath
        report["appMode"] = appMode.rawValue
        report["audioMode"] = audioMode.rawValue
        report["inputTrimDB"] = inputTrimDB
        report["micMode"] = micMode.rawValue
        report["overRangePeakDB"] = overRangePeak > 0 ? 20 * log10(Double(overRangePeak)) : -999
        report["feedbackMuted"] = router.feedback.muted
        report["feedbackTrips"] = router.feedback.tripped
        report["outputBuiltInSpeakers"] = outputIsBuiltInSpeakers
        if let d = audioDevice(sourceUID) {
            report["device"] = d.name
            report["deviceRate"] = d.sampleRate
            report["deviceInputs"] = d.inputChannels
            report["channel"] = sourceChannel
            report["inputVolume"] = AudioDevices.inputVolume(d.id).map { Double($0) } ?? -1
            report["inputMuted"] = AudioDevices.inputMuted(d.id).map { $0 ? "yes" : "no" } ?? "unknown"
            report["dataSource"] = AudioDevices.inputDataSource(d.id) ?? "none"
            report["heldByOtherApp"] = AudioDevices.isHeldByOtherApp(d.id)
        }
        report["output"] = audioDevice(monitorUID)?.name ?? ""
        let url = folder.appendingPathComponent("mic-report.json")
        if JSONSerialization.isValidJSONObject(report),
           let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
        record("Mic report: \(report)")
        uploadResults("mic")
    }

    /// Headless check for the terminal: turns on input monitoring, waits, then
    /// prints the mic report, the audio health and any problems as JSON, and quits.
    func runSelfTest(seconds: Double) {
        selfTesting = true
        // `--voice` / `--performance` pick the mic mode for this run only.
        if CommandLine.arguments.contains("--voice") { micMode = .voice }
        if CommandLine.arguments.contains("--performance") { micMode = .performance }
        refreshDevices()
        // Noise removal, offline first (fan noise and a voice through each level).
        NoiseReducer.selfTest()
        // `--noise Low|Medium|High|Auto`: noise removal on for this run only (not saved).
        if let i = CommandLine.arguments.firstIndex(of: "--noise"), i + 1 < CommandLine.arguments.count,
           let level = NoiseLevel(rawValue: CommandLine.arguments[i + 1]) {
            refreshDevices()
            noise.level = level
            router.setNoise(noise)
        }
        print("VE22 Studio \(installedVersion) self-test: \(Int(seconds)) s, mic \(audioDevice(sourceUID)?.name ?? "none") → \(audioDevice(monitorUID)?.name ?? "none"), permission \(microphoneStatus)")
        fflush(stdout)
        // Start chime, then listen once it has died away; done chime when listening stops.
        chime(Self.startChime) { [self] in
        print("Listening — talk or sing now.")
        fflush(stdout)
        startAudio()
        router.inputWatch.resetSession()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [self] in
            var report = router.micReport()
            let h = router.currentHealth()
            report["version"] = installedVersion
            report["permission"] = microphoneStatus
            report["audioStatus"] = audioStatus
            report["device"] = audioDevice(sourceUID)?.name ?? ""
            report["output"] = audioDevice(monitorUID)?.name ?? ""
            report["silent"] = Self.silentTests
            if let n = router.noise {
                let s = n.left.stats
                report["noiseLevel"] = noise.level.rawValue
                report["noiseRemovedDB"] = s.removedDB
                report["noiseFloorBeforeDB"] = s.floorBeforeDB
                report["noiseFloorAfterDB"] = s.floorAfterDB
                report["noiseCPU"] = s.cpu
                report["noiseDelayMs"] = Double(n.latencyFrames) / n.left.sampleRate * 1000
            }
            report["outputPeakSentDB"] = router.loopTest.map { Double(20 * log10(max($0.sentPeak, 1e-12))) } ?? -240
            if let id = audioDevice(sourceUID)?.id {
                report["inputVolume"] = AudioDevices.inputVolume(id).map { Double($0) } ?? -1
                report["inputMuted"] = AudioDevices.inputMuted(id).map { $0 ? "yes" : "no" } ?? "unknown"
                report["dataSource"] = AudioDevices.inputDataSource(id) ?? "none"
            }
            report["sampleRate"] = h.sampleRate
            report["bufferFrames"] = h.bufferFrames
            report["delayMs"] = h.total * 1000
            report["dropouts"] = h.underruns
            report["dspLoad"] = h.dspLoad
            report["micPeakDB"] = report["rawPeak"].flatMap { $0 as? Double }.map { $0 > 0 ? 20 * log10($0) : -999 } ?? -999
            report["notice"] = protectionNotice
            report["micMode"] = micMode.rawValue
            report["voiceProcessing"] = h.voice
            report["feedbackMuted"] = router.feedback.muted
            report["feedbackTrips"] = router.feedback.tripped
            report["outputBuiltInSpeakers"] = outputIsBuiltInSpeakers
            report["inputTrimDB"] = inputTrimDB
            if JSONSerialization.isValidJSONObject(report),
               let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
               let text = String(data: data, encoding: .utf8) {
                print(text)
            }
            fflush(stdout)
            stopAudio()
            chime(Self.doneChime) { exit(0) }
        }
        }
    }

    // MARK: Speaker and mic test (like Zoom's)

    @Published var deviceTest: DeviceTestPhase = .idle
    @Published var deviceTestSecondsLeft = 5
    /// Live mic level during the mic test (linear peak).
    @Published var deviceTestLevel: Float = 0
    @Published var speakerTestResult = ""
    @Published var micTestResult = ""
    private var samplePlayer: SamplePlayer?
    private var micRecorder: MicRecorder?
    private var micTestUsedVoice = false
    static let micTestSeconds = 5.0

    /// Plays a ringtone through the chosen output, then asks whether you heard it.
    func testSpeaker() {
        guard deviceTest == .idle, !checking, !measuring else { return }
        guard let out = audioDevice(monitorUID) else { speakerTestResult = "Choose an output first."; return }
        if audioRunning { stopAudio() }
        do {
            let rate = 44100.0
            let player = try SamplePlayer(device: out, pair: monitorPair, samples: Self.ringtone(sampleRate: rate), sampleRate: rate)
            try player.start()
            samplePlayer = player
            deviceTest = .ringing
            speakerTestResult = "Playing a ringtone through \(out.name)…"
            DispatchQueue.main.asyncAfter(deadline: .now() + player.duration + 0.2) { [self] in
                samplePlayer?.stop()
                samplePlayer = nil
                guard deviceTest == .ringing else { return }
                deviceTest = .askHeard
                speakerTestResult = "Did you hear the ringtone from \(out.name)?"
            }
        } catch {
            speakerTestResult = "Couldn't play through \(out.name): \(error.localizedDescription)"
        }
    }

    func answerSpeakerTest(heard: Bool) {
        guard deviceTest == .askHeard else { return }
        deviceTest = .idle
        let name = audioDevice(monitorUID)?.name ?? "the output"
        if heard {
            triedOutputs = []
            speakerTestResult = "✓ Speaker works: you heard the ringtone from \(name)."
        } else if let next = nextOutput() {
            saveDeviceTest(["kind": "speaker", "output": name, "outputPair": monitorPair, "heard": false])
            chooseOutput(next.uid)
            speakerTestResult = "Nothing heard from \(name) — switched to \(next.name). Playing the ringtone there…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in testSpeaker() }
            return
        } else {
            let channels = "\(monitorPair * 2 + 1)–\(monitorPair * 2 + 2)"
            speakerTestResult = "Nothing heard from \(name). Check that it's the output you're listening to (choose another above if not), "
                + "turn up the Mac's volume and the volume on the speakers, headphones or interface, and make sure nothing is muted. "
                + "With an interface, check you're listening to outputs \(channels). Then test again."
        }
        saveDeviceTest(["kind": "speaker", "output": name, "outputPair": monitorPair, "heard": heard])
    }

    /// The output after the current one (each tried once per round, the VE-22 left out).
    private var triedOutputs: Set<String> = []
    private func nextOutput() -> AudioDevice? {
        triedOutputs.insert(monitorUID)
        let outputs = audioDevices.filter { $0.outputChannels > 0 && !$0.isVE22 }
        guard let i = outputs.firstIndex(where: { $0.uid == monitorUID }) ?? outputs.indices.first else { return nil }
        for k in 1..<max(1, outputs.count) {
            let d = outputs[(i + k) % outputs.count]
            if !triedOutputs.contains(d.uid) { return d }
        }
        triedOutputs = []
        return nil
    }

    /// A short phone-like ring: two bursts of a fast two-note trill.
    static func ringtone(sampleRate: Double) -> [Float] {
        var out: [Float] = []
        var phase = 0.0
        for _ in 0..<2 {
            let n = Int(0.9 * sampleRate)
            for k in 0..<n {
                let t = Double(k) / sampleRate
                let frequency = Int(t * 16) % 2 == 0 ? 1046.5 : 1318.5
                phase += 2 * Double.pi * frequency / sampleRate
                let envelope = min(1, t / 0.01, (0.9 - t) / 0.03)
                out.append(Float(0.3 * envelope * sin(phase)))
            }
            out += [Float](repeating: 0, count: Int(0.4 * sampleRate))
        }
        return out
    }

    /// Start chime, "Talk now" with a meter and a 5-second countdown, done chime,
    /// then plays back what the app heard and judges the level.
    func testMic() {
        guard deviceTest == .idle, !checking, !measuring else { return }
        guard let input = audioDevice(sourceUID) else { micTestResult = "Choose an input first."; return }
        if audioRunning { stopAudio() }
        // Through the built-in speakers the playback would reach the mic: Voice keeps that clean.
        let voice = !lowLatencyMode && (voiceProcessingActive || outputIsBuiltInSpeakers)
        micTestUsedVoice = voice
        deviceTest = .getReady
        micTestResult = "Get ready — talk after the chime."
        chime(Self.startChime) { [self] in
            guard deviceTest == .getReady else { return }
            do {
                let recorder = try MicRecorder(device: input, channel: sourceChannel, voice: voice, seconds: Self.micTestSeconds)
                try recorder.start()
                micRecorder = recorder
            } catch {
                deviceTest = .idle
                micTestResult = "Couldn't record from \(input.name): \(error.localizedDescription)"
                chime(Self.doneChime)
                return
            }
            deviceTest = .recording
            deviceTestSecondsLeft = Int(Self.micTestSeconds)
            micTestResult = "Talk now…"
            micTestTick(started: Date())
        }
    }

    private func micTestTick(started: Date) {
        guard deviceTest == .recording, let recorder = micRecorder else { return }
        let level = recorder.meter.take()
        deviceTestLevel = max(level, deviceTestLevel * 0.7)
        let elapsed = Date().timeIntervalSince(started)
        deviceTestSecondsLeft = max(1, Int((Self.micTestSeconds - elapsed).rounded(.up)))
        if elapsed >= Self.micTestSeconds { finishMicTest(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in micTestTick(started: started) }
    }

    /// Ends the recording (by itself after 5 s, or from Stop), then plays it back.
    func finishMicTest() {
        if deviceTest == .getReady { deviceTest = .idle; micTestResult = "Mic test stopped."; return }
        guard deviceTest == .recording, let recorder = micRecorder else { return }
        micRecorder = nil
        let samples = recorder.stop()
        let rate = recorder.sampleRate
        let peak = recorder.watch.sessionPeak
        let clipped = recorder.watch.sessionClipped
        deviceTestLevel = 0
        let input = audioDevice(sourceUID)?.name ?? "the mic"
        let peakDB = peak > 0 ? 20 * log10(Double(peak)) : -999
        let rms = samples.isEmpty ? 0 : (samples.reduce(0) { $0 + Double($1 * $1) } / Double(samples.count)).squareRoot()
        let rmsDB = rms > 0 ? 20 * log10(rms) : -999
        var verdict: String
        var text: String
        if peak == 0 {
            verdict = "silent"
            text = "The recording is silent — the Mac gave the app no sound from \(input). The mic report was sent."
        } else {
            if clipped >= 4 { verdict = "clipping"; text = String(format: "Clipping: your voice peaked at %+.0f dB and hit the top. ", peakDB) }
            else if peakDB > 0 { verdict = "over range"; text = String(format: "Too hot: peaks at %+.0f dB, above full scale (logged as a bug). ", peakDB) }
            else if peakDB < -30 { verdict = "too quiet"; text = String(format: "Too quiet: peaks at %.0f dB. Move closer or turn the mic up. ", peakDB) }
            else { verdict = "good"; text = String(format: "Good level: peaks at %.0f dB. ", peakDB) }
            if micTestUsedVoice {
                text += "Recorded with Voice processing (it sets its own level), so the mic level was left alone."
            } else if let note = setMicLevel(peak: Double(peak)) {
                text += note
            }
        }
        var entry: [String: Any] = ["kind": "mic", "input": input, "output": audioDevice(monitorUID)?.name ?? "",
                                     "voiceProcessing": micTestUsedVoice, "sampleRate": rate, "seconds": Double(samples.count) / max(1, rate),
                                     "peakDB": peakDB, "rmsDB": rmsDB, "clippedSamples": clipped, "verdict": verdict, "result": text]
        entry["inputVolume"] = audioDevice(sourceUID).flatMap { AudioDevices.inputVolume($0.id) }.map { Double($0) } ?? -1
        entry["inputTrimDB"] = inputTrimDB
        saveDeviceTest(entry)
        if peak == 0 { micGaveSilence() }
        chime(Self.doneChime) { [self] in
            guard peak > 0, let out = audioDevice(monitorUID) else { deviceTest = .idle; micTestResult = text; return }
            // Played back as recorded; only turned down if it would go past full scale.
            let scale: Float = peak > 0.9 ? 0.9 / peak : 1
            do {
                let player = try SamplePlayer(device: out, pair: monitorPair, samples: scale == 1 ? samples : samples.map { $0 * scale }, sampleRate: rate)
                try player.start()
                samplePlayer = player
                deviceTest = .playingBack
                micTestResult = "Playing back what the app heard…"
                playbackTick(player, until: Date().addingTimeInterval(player.duration + 0.2)) { [self] in
                    deviceTest = .askSoundRight
                    micTestResult = text + (scale < 1 ? " (Played back turned down so it wouldn't distort.)" : "")
                }
            } catch {
                deviceTest = .idle
                micTestResult = text + " Couldn't play it back: \(error.localizedDescription)"
            }
        }
    }

    /// Moves the meter with the playback, then stops it.
    private func playbackTick(_ player: SamplePlayer, until end: Date, done: @escaping () -> Void) {
        guard samplePlayer === player else { return }
        deviceTestLevel = max(player.meter.take(), deviceTestLevel * 0.7)
        if Date() >= end {
            player.stop()
            samplePlayer = nil
            deviceTestLevel = 0
            done()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in playbackTick(player, until: end, done: done) }
    }

    /// "Sound right?" after the playback.
    func answerMicTest(soundsRight: Bool) {
        guard deviceTest == .askSoundRight else { return }
        deviceTest = .idle
        if !soundsRight {
            micTestResult += "\nIf it sounded wrong: pick another input (the menu next to the I), move closer to the mic, "
                + (micMode == .performance ? "or try Voice mode for talking." : "or try Performance mode for the untouched sound.")
        }
        saveDeviceTest(["kind": "mic-answer", "input": audioDevice(sourceUID)?.name ?? "", "soundsRight": soundsRight,
                        "result": soundsRight ? "sounds right" : "sounds wrong"])
    }

    /// Keeps speaker and mic test results in mic-tests.json and shares them like the audio check.
    private func saveDeviceTest(_ entry: [String: Any]) {
        let url = folder.appendingPathComponent("mic-tests.json")
        var all = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
        var e = entry
        e["date"] = ISO8601DateFormatter().string(from: Date())
        e["version"] = installedVersion
        all.append(e)
        if all.count > 200 { all.removeFirst(all.count - 200) }
        if let data = try? JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: url, options: .atomic) }
        record("\((entry["kind"] as? String) == "speaker" ? "Speaker" : "Mic") test: " + ((entry["result"] as? String) ?? ((entry["heard"] as? Bool) == true ? "heard" : "not heard")))
        uploadResults("mictest")
    }

    // MARK: Mic mode (Performance / Voice)

    /// Performance: the untouched mic, lowest delay — for singing through the VE-22 and plug-ins.
    /// Voice: Apple's voice processing, so the built-in mic and speakers work together without feedback.
    @Published var micMode: MicMode = MicMode(rawValue: UserDefaults.standard.string(forKey: "VE22MicMode") ?? "") ?? .performance

    /// Performance only: Apple's echo cancellation without its automatic level. Off by default.
    @Published var echoCancellation = UserDefaults.standard.bool(forKey: "VE22EchoCancel")
    /// Two input channels as left and right (multi-channel interfaces only). Off by default.
    @Published var stereoInput = UserDefaults.standard.bool(forKey: "VE22StereoInput")

    func setEchoCancellation(_ on: Bool) {
        echoCancellation = on
        UserDefaults.standard.set(on, forKey: "VE22EchoCancel")
        restartAudioIfRunning()
    }

    func setStereoInput(_ on: Bool) {
        stereoInput = on
        UserDefaults.standard.set(on, forKey: "VE22StereoInput")
        syncInputChannels()
        if on { sourceChannel = sourceChannel / 2 * 2 }
        restartAudioIfRunning()
    }

    /// Picks the input or output (from the menu next to the "I") and restarts monitoring if it's on.
    func chooseInput(_ uid: String) {
        guard uid != sourceUID else { return }
        sourceUID = uid
        sourceChannel = 0
        syncInputChannels()
        restartAudioIfRunning()
    }

    func chooseOutput(_ uid: String) {
        guard uid != monitorUID else { return }
        monitorUID = uid
        monitorPair = 0
        restartAudioIfRunning()
    }

    /// The input is an interface with several channels (not the Mac's built-in mic).
    var inputIsMultichannel: Bool {
        guard let d = audioDevice(sourceUID) else { return false }
        return d.inputChannels >= 2 && !AudioDevices.isBuiltIn(d.id)
    }

    var stereoActive: Bool { stereoInput && inputIsMultichannel }

    // MARK: Mono, stereo and dual mono (docs/audio/mono-vs-stereo.md)

    /// Two input channels that are unrelated (a vocal on 1, a bass on 2): each side keeps its own gain.
    @Published var dualMonoInput = UserDefaults.standard.bool(forKey: "VE22DualMono")
    /// The right input's own gain in dual mono (dB, against the left).
    @Published var rightInputTrimDB = UserDefaults.standard.double(forKey: "VE22RightTrim")
    /// Mono-sum check: both ears get L+R, to hear the stereo effects as a mono PA plays them.
    @Published var monoCheck = false
    /// Output levels, left and right (a linked pair), and how wide the output is (side vs mid, dB).
    @Published var outLeftLevel: Float = 0
    @Published var outRightLevel: Float = 0
    @Published var outWidthDB: Float = -120

    func setDualMono(_ on: Bool) {
        dualMonoInput = on
        UserDefaults.standard.set(on, forKey: "VE22DualMono")
        applyRightTrim()
    }
    func setRightInputTrim(_ db: Double) {
        rightInputTrimDB = max(-24, min(12, db))
        UserDefaults.standard.set(rightInputTrimDB, forKey: "VE22RightTrim")
        applyRightTrim()
    }
    /// Linked stereo: both sides move together (trim 0 dB). Dual mono: the right side's own gain.
    func applyRightTrim() {
        router.rightInputTrim = stereoActive && dualMonoInput ? Float(pow(10, rightInputTrimDB / 20)) : 1
    }
    func setMonoCheck(_ on: Bool) {
        monoCheck = on
        router.finish.monoSum = on
    }

    /// The input as a path label: Mono, Stereo (linked) or Dual mono (independent).
    var inputPathLabel: String { !stereoActive ? "Mono" : dualMonoInput ? "Dual mono (independent)" : "Stereo (linked)" }
    /// The output as a path label: a single channel or the mono check is mono (L+R summed).
    var outputPathLabel: String {
        if monoCheck { return "Mono check (L+R)" }
        if let o = audioDevice(monitorUID), o.outputChannels < monitorPair * 2 + 2 { return "Mono (L+R summed)" }
        return "Stereo (linked)"
    }

    /// Mono input: the library, picker, chain and tests use the mono versions of plug-ins
    /// (PluginLicenses.channelReason); plug-ins already in the chain switch to the version that fits.
    func syncInputChannels() {
        PluginLicenses.monoInput = !stereoActive
        loadNoiseForInput()
        PluginLicenses.noteLibrary(plugins)
        fitChainVersions()
    }

    /// Picks each chain plug-in's channel version from the signal reaching it, in chain order: the mic's
    /// mono voice gets mono versions ("SSLEQ (s)" → "(m)"); once a plug-in makes it stereo (a reverb,
    /// delay, doubler, "(m->s)"…) the ones after it get their stereo version ("(m)" → "(s)"), so the
    /// effect keeps its width. Settings, bypass and place in the chain are kept.
    func fittedChain() -> (chain: [VE22ChainItem], swapped: [String]) {
        guard !plugins.isEmpty else { return (chain, []) }
        var updated = chain, swapped: [String] = []
        for side in [VE22ChainItem.Position.before, .after] {
            // The VE-22 (pedal or software) sends stereo on to the chain after it.
            var stereo = !PluginLicenses.monoInput || (side == .after && audioMode != .direct)
            for i in updated.indices where updated[i].position == side {
                let p = updated[i].plugin
                var fit: VE22Plugin?
                if stereo {
                    let v = PluginLicenses.channelVersion(p)
                    if v == "m" || v == "mono" || v?.hasPrefix("m->") == true { fit = PluginLicenses.stereoVersion(p, in: plugins) }
                } else if PluginLicenses.channelReason(p) != nil {
                    fit = PluginLicenses.fittingVersion(p, in: plugins)
                }
                if let fit = fit, fit.id != p.id {
                    swapped.append("\(p.name) → \(fit.name)")
                    PluginEditors.forget(updated[i].id)
                    updated[i].plugin = fit
                }
                if !updated[i].bypassed && PluginLicenses.makesStereo(updated[i].plugin) { stereo = true }
            }
        }
        return (updated, swapped)
    }

    func fitChainVersions() {
        let (updated, swapped) = fittedChain()
        guard !swapped.isEmpty else { return }
        chain = updated
        chainChanged()
        noteVersionSwaps(swapped)
    }

    private func noteVersionSwaps(_ swapped: [String]) {
        let note = "Versions follow the signal (mono voice → mono versions, after a stereo effect → stereo versions): " + swapped.joined(separator: ", ")
        chainStatus = note
        record(note)
    }

    /// Apple's voice processing runs: Voice mode, or echo cancellation in Performance.
    /// Never in Low Latency Mode or with the VE-22 pedal.
    var voiceProcessingActive: Bool {
        audioMode != .pedal && voiceDevicesMatch && (speakerEchoCancellation || (!lowLatencyMode && (micMode == .voice || echoCancellation)))
    }

    /// Apple's voice processing always uses the Mac's default input and output (System Settings ▸ Sound),
    /// whatever the app picked. When those differ (Pro Tools Aggregate I/O as the default output, Dec 4)
    /// it gives silence, so Voice mode only runs when they match the app's mic and output.
    var voiceDevicesMatch: Bool {
        guard let s = audioDevice(sourceUID), let o = audioDevice(monitorUID) else { return false }
        return AudioDevices.defaultDevice(input: true) == s.id && AudioDevices.defaultDevice(input: false) == o.id
    }

    /// Why Voice mode can't run here (nil when it can).
    var voiceModeProblem: String? {
        guard !voiceDevicesMatch else { return nil }
        let name = { (input: Bool) -> String in
            let id = AudioDevices.defaultDevice(input: input)
            return self.audioDevices.first { $0.id == id }?.name ?? "another device"
        }
        return "Voice mode uses the Mac's default sound devices, and they're \(name(true)) in / \(name(false)) out — not the mic and output chosen here. Staying in Performance mode. To use Voice mode, pick \(audioDevice(sourceUID)?.name ?? "your mic") and \(audioDevice(monitorUID)?.name ?? "your output") in System Settings ▸ Sound."
    }

    // MARK: Speaker mode

    /// Built-in mic with the built-in speakers: the app switches on echo cancellation (Apple's voice
    /// processing, with what the app plays as its reference, keeping your level) and notches feedback
    /// pitches instead of muting. Headphones or an interface: Performance, untouched.
    @Published var speakerMode = UserDefaults.standard.object(forKey: "VE22SpeakerMode") as? Bool ?? true
    func setSpeakerMode(_ on: Bool) {
        speakerMode = on
        UserDefaults.standard.set(on, forKey: "VE22SpeakerMode")
        restartAudioIfRunning()
    }

    /// The built-in mic and the built-in speakers (not the headphone jack) are in use.
    var speakerSetup: Bool {
        guard let s = audioDevice(sourceUID), audioMode != .pedal else { return false }
        return AudioDevices.isBuiltIn(s.id) && outputIsBuiltInSpeakers
    }
    var speakerModeActive: Bool { speakerMode && speakerSetup }
    /// The feedback guard notches ringing pitches (instead of muting) in speaker mode and whenever the
    /// built-in mic is the input (headphones leak into it too). The audio start and the speaker-mode
    /// watcher both use this, so they agree (they didn't: the audio restarted every 30 s, Dec 5).
    var wantsFeedbackNotches: Bool { speakerModeActive || (audioDevice(sourceUID).map { AudioDevices.isBuiltIn($0.id) } ?? false) }
    /// Voice processing runs on the Mac's default input and output, so speaker mode's echo
    /// cancellation needs those to be the built-in mic and speakers too (the notches work regardless).
    var speakerEchoCancellation: Bool {
        guard speakerModeActive, let s = audioDevice(sourceUID), let o = audioDevice(monitorUID) else { return false }
        return AudioDevices.defaultDevice(input: true) == s.id && AudioDevices.defaultDevice(input: false) == o.id
    }

    /// Once a second while monitoring: headphones plugged in or out, or another output chosen,
    /// switches speaker mode on or off by itself.
    private var speakerChecked = Date.distantPast
    private var notchesSeen = 0
    private var loopStepsSeen = 0
    private var speakerSwitchTried: (voice: Bool, notch: Bool, at: Date)?
    func followSpeakerSetup() {
        guard audioRunning, Date().timeIntervalSince(speakerChecked) >= 1 else { return }
        speakerChecked = Date()
        let count = router.feedback.notchCount
        if count > notchesSeen {
            let hz = router.feedback.notchFrequencies[count - 1]
            info(String(format: "Feedback at %@ was notched out, so the sound carries on (speaker mode, %d notch%@ in use).",
                        hz >= 1000 ? String(format: "%.1f kHz", hz / 1000) : String(format: "%.0f Hz", hz), count, count == 1 ? "" : "es"), key: "notch")
        }
        notchesSeen = count
        let steps = router.feedback.loopSteps
        if steps > loopStepsSeen {
            notice(router.feedback.muted
                   ? "A feedback loop (the mic hearing the speakers) kept going, so the output was muted. Use headphones, turn the volume down, or switch the mic to Voice, then unmute."
                   : String(format: "A feedback loop (the mic hearing the speakers) was turned down %.0f dB. Headphones stop it; so does a lower volume.", -router.feedback.loopDB))
        }
        loopStepsSeen = steps
        guard !checking, !measuring, !selfTesting, deviceTest == .idle, !chainTesting else { return }
        let wantVoice = voiceProcessingActive, wantNotch = speakerModeActive
        guard wantVoice != (router.path == "voice") || wantsFeedbackNotches != router.feedback.notchMode else { return }
        // One try per change: if voice processing can't start, don't restart the audio every second.
        if let last = speakerSwitchTried, last.voice == wantVoice, last.notch == wantNotch, Date().timeIntervalSince(last.at) < 30 { return }
        speakerSwitchTried = (wantVoice, wantNotch, Date())
        record(wantNotch ? "Speaker mode on: built-in mic and speakers" : "Speaker mode off: headphones or another output")
        stopAudio()
        startAudio()
        // Going back to normal (headphones or another output) needs no message; speaker mode is mentioned once.
        if wantNotch {
            info(wantVoice ? "Playing through the speakers: speaker mode is on — echo cancellation and feedback notches. Headphones still sound best."
                           : "Playing through the speakers: feedback notches are on. Make the built-in mic and speakers the Mac's defaults for echo cancellation too.",
                 key: "speaker mode")
        } else if protectionNotice.hasPrefix("Playing through the speakers") {
            protectionNotice = ""
        }
    }

    func setMicMode(_ mode: MicMode) {
        guard mode != micMode else { return }
        micMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "VE22MicMode")
        record("Mic mode: \(mode.rawValue)")
        if (mode == .voice || echoCancellation), let problem = voiceModeProblem { notice(problem) }
        if audioRunning { stopAudio(); startAudio() }
    }

    /// The output plays through the Mac's own speakers, which the built-in mic hears.
    var outputIsBuiltInSpeakers: Bool { audioDevice(monitorUID).map { AudioDevices.isBuiltInSpeakers($0.id) } ?? false }

    /// A line about the mic mode for the current setup, shown under the switch.
    var micModeAdvice: String {
        if micMode == .voice, let problem = voiceModeProblem { return problem }
        if lowLatencyMode && (micMode == .voice || echoCancellation) {
            return "Low Latency Mode is on, so voice processing is off: the mic is untouched, at 48 kHz when the devices allow it."
        }
        if micMode == .voice {
            if audioMode == .pedal { return "Voice mode works with the virtual VE-22 or dry; with the VE-22 pedal the mic stays untouched." }
            return "Voice: echo cancellation, noise reduction and automatic level, so the built-in mic and speakers work together. It adds a little delay and reshapes your voice — not for singing through the effects. Uses the Mac's default input and output."
        }
        if echoCancellation { return "Performance with echo cancellation: removes the speakers from the mic, without changing your level. It adds a little delay — turn it off only with headphones." }
        if speakerModeActive { return "Speaker mode: the built-in mic and speakers are in use, so echo cancellation (your level untouched) and feedback notches are on. It adds a little delay; plug in headphones and it switches back to Performance by itself." }
        if outputIsBuiltInSpeakers { return "Use headphones to hear yourself. The mic hears the built-in speakers and can feed back — or switch to Voice for talking." }
        return "Performance: your mic untouched — no echo cancellation, noise reduction or automatic level — with the lowest delay."
    }

    /// `VE22Studio --checklist`: runs the testing checklist items that need no
    /// clicking — audio check, click test, plug-in scan, a plug-in window with
    /// audio off — prints one JSON line per step, and quits. Leaves your chain
    /// and presets alone.
    func runChecklist() {
        selfTesting = true
        // `--page Audio` shows that page, so the window snapshot pictures it.
        if let i = CommandLine.arguments.firstIndex(of: "--page"), i + 1 < CommandLine.arguments.count { page = CommandLine.arguments[i + 1] }
        if CommandLine.arguments.contains("--voice") { micMode = .voice }
        if CommandLine.arguments.contains("--performance") { micMode = .performance }
        refreshDevices()
        stopAudio()
        var steps: [() -> Void] = []
        func next() { if steps.isEmpty { fflush(stdout); exit(0) } else { steps.removeFirst()() } }
        func report(_ step: String, _ ok: Bool, _ fields: [String: Any]) {
            var r = fields
            r["step"] = step
            r["ok"] = ok
            if let data = try? JSONSerialization.data(withJSONObject: r, options: [.sortedKeys]), let text = String(data: data, encoding: .utf8) { print(text) }
            fflush(stdout)
        }
        func wait(_ seconds: Double, until done: @escaping () -> Bool, then: @escaping (Double) -> Void) {
            let start = Date()
            func poll() {
                let t = Date().timeIntervalSince(start)
                if done() || t > seconds { then(t) } else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll() } }
            }
            poll()
        }
        print("VE22 Studio \(installedVersion) checklist: mic \(audioDevice(sourceUID)?.name ?? "none") → \(audioDevice(monitorUID)?.name ?? "none"), permission \(microphoneStatus)")
        steps.append { [self] in
            let volumeBefore = audioDevice(sourceUID).flatMap { AudioDevices.inputVolume($0.id) }
            checkAudio()
            // Two seconds in, picture the app's own window, to see the "Talk now" countdown.
            var snapshot = ""
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let view = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && PluginWindows.open.values.contains($0) == false })?.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                view.cacheDisplay(in: view.bounds, to: rep)
                let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ve22-checklist-countdown.png")
                if (try? rep.representation(using: .png, properties: [:])?.write(to: url)) != nil { snapshot = url.path }
            }
            wait(10, until: { !self.checking }) { t in
                let volume = self.audioDevice(self.sourceUID).flatMap { AudioDevices.inputVolume($0.id) }
                let ok = !self.checking && t <= 8 && !self.audioRunning
                report("audio check", ok, ["seconds": t, "stoppedMonitoring": !self.audioRunning, "result": self.audioCheck,
                                           "inputVolumeBefore": volumeBefore ?? -1, "inputVolumeAfter": volume ?? -1, "inputTrimDB": self.inputTrimDB,
                                           "countdownSnapshot": snapshot])
                next()
            }
        }
        steps.append { [self] in
            clickTest()
            wait(6, until: { !self.measuring }) { t in
                let ok = !self.measuring && self.audioCheck.contains(" ms from ")
                report("click test", ok, ["seconds": t, "result": self.audioCheck, "waveformPoints": self.lastClickWave.count,
                                          "beepMarked": self.lastClickMarker != nil])
                if self.audioRunning { self.stopAudio() }
                next()
            }
        }
        steps.append { [self] in
            // The ringtone plays; the "did you hear it?" answer is yours, so it isn't saved here.
            testSpeaker()
            wait(6, until: { self.deviceTest != .ringing }) { t in
                let asked = self.deviceTest == .askHeard
                report("speaker test", asked, ["seconds": t, "result": self.speakerTestResult])
                self.deviceTest = .idle
                next()
            }
        }
        steps.append { [self] in
            print("Mic test: talk after the chime.")
            fflush(stdout)
            testMic()
            wait(20, until: { self.deviceTest == .idle || self.deviceTest == .askSoundRight }) { t in
                // The "sound right?" answer is yours, so it isn't given here.
                if self.deviceTest == .askSoundRight { self.deviceTest = .idle }
                report("mic test", self.deviceTest == .idle && !self.micTestResult.isEmpty,
                       ["seconds": t, "voiceProcessing": self.micTestUsedVoice, "result": self.micTestResult])
                next()
            }
        }
        steps.append { [self] in
            scanPlugins()
            wait(120, until: { !self.scanning }) { t in
                report("plug-in scan", !self.scanning && !self.plugins.isEmpty, ["seconds": t, "plugins": self.plugins.count, "result": self.chainStatus])
                next()
            }
        }
        steps.append { [self] in
            // Apple's AUDelay is on every Mac; open its window without adding it to your chain.
            guard let plugin = plugins.first(where: { $0.name.contains("AUDelay") }) ?? plugins.first(where: { $0.format == .au }) else {
                report("plug-in window", false, ["result": "no Audio Unit found"]); next(); return
            }
            let item = VE22ChainItem(plugin: plugin, position: .before)
            var problem: String?
            PluginWindows.present(item) { problem = $0 }
            wait(10, until: { PluginWindows.open[item.id] != nil || problem != nil }) { t in
                let window = PluginWindows.open[item.id]
                report("plug-in window", window?.isVisible == true && !self.audioRunning,
                       ["seconds": t, "plugin": plugin.name, "audioRunning": self.audioRunning, "problem": problem ?? ""])
                window?.close()
                PluginEditors.forget(item.id)
                next()
            }
        }
        steps.append { [self] in
            runPluginAudioTest(report: report, done: next)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { next() }
    }

    /// Checks that audio really passes through hosted plug-ins, with Apple's own
    /// AULowpass and AUDelay (on every Mac): first offline through the same
    /// PluginChain the live audio uses, then live for 2 seconds. Your chain is
    /// left as it was. `report` gets one result per check; `done` is called at the end.
    func runPluginAudioTest(report: @escaping (String, Bool, [String: Any]) -> Void, done: @escaping () -> Void) {
        if plugins.isEmpty { plugins = AUScanner.linkTwins(AUScanner.scan()) }
        guard let lowpass = plugins.first(where: { $0.format == .au && $0.name.contains("AULowpass") }),
              let delay = plugins.first(where: { $0.format == .au && $0.name.contains("AUDelay") }) else {
            report("plug-in audio", false, ["problem": "AULowpass or AUDelay not found"]); done(); return
        }
        let rate = 44100.0
        let lp = VE22ChainItem(plugin: lowpass, position: .before)
        let dl = VE22ChainItem(plugin: delay, position: .before)
        func set(_ chain: PluginChain, _ id: UUID, _ values: [AUParameterAddress: AUValue]) {
            guard let tree = chain.slot(for: id)?.unit.parameterTree else { return }
            for (address, value) in values { tree.parameter(withAddress: address)?.value = value }
        }
        // Runs stereo audio through a chain in blocks, like the audio thread does.
        func run(_ chain: PluginChain, _ left: [Float], _ right: [Float], block: Int = 128) -> ([Float], [Float]) {
            let n = left.count
            let l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
            defer { l.deallocate(); r.deallocate() }
            l.initialize(from: left, count: n)
            r.initialize(from: right, count: n)
            var done = 0
            while done < n {
                let m = min(block, n - done)
                chain.process(left: l + done, right: r + done, frames: m)
                done += m
            }
            return (Array(UnsafeBufferPointer(start: l, count: n)), Array(UnsafeBufferPointer(start: r, count: n)))
        }
        func sine(_ hz: Double, _ seconds: Double, _ amp: Float = 0.25) -> [Float] {
            (0..<Int(seconds * rate)).map { amp * Float(sin(2 * Double.pi * hz * Double($0) / rate)) }
        }
        func rmsDB(_ x: [Float], from: Int = 4096) -> Double {
            let part = x.count > from ? Array(x[from...]) : x
            let ms = part.reduce(0.0) { $0 + Double($1 * $1) } / Double(max(1, part.count))
            return ms > 0 ? 10 * log10(ms) : -999
        }
        func finite(_ x: [Float]) -> Bool { !x.contains { !$0.isFinite } }

        PluginChain.make([lp], sampleRate: rate) { [self] chain, problems in
            guard let chain = chain else {
                report("plug-in audio: load", false, ["problems": problems]); finish(); return
            }
            report("plug-in audio: load", true, ["plugin": lowpass.name, "latencyMs": chain.latency * 1000])
            // AULowpass: cutoff (0) 2 kHz, resonance (1) 0 dB.
            set(chain, lp.id, [0: 2000, 1: 0])
            let silence = [Float](repeating: 0, count: Int(rate))
            let low = sine(1000, 1), high = sine(10000, 1)
            let (lowOut, lowRight) = run(chain, low, silence)
            let (highOut, _) = run(chain, high, silence)
            let lowChange = rmsDB(lowOut) - rmsDB(low), highChange = rmsDB(highOut) - rmsDB(high)
            report("plug-in audio: passes through", abs(lowChange) < 3 && finite(lowOut),
                   ["1kHzChangeDB": lowChange, "finite": finite(lowOut)])
            report("plug-in audio: really processed", highChange < -10,
                   ["10kHzChangeDB": highChange, "expect": "below -10 dB (cut by the 2 kHz low-pass)",
                    "renderStatus": Int(chain.slots.first?.lastStatus ?? 0), "failedRenders": chain.slots.first?.failedRenders ?? 0])
            report("plug-in audio: stereo kept", rmsDB(lowRight) < -80, ["rightFromLeftOnlyDB": rmsDB(lowRight)])
            // Odd and large block sizes.
            let (odd, _) = run(chain, low, silence, block: 441)
            let (big, _) = run(chain, low, silence, block: 4096)
            report("plug-in audio: any block size", abs(rmsDB(odd) - rmsDB(lowOut)) < 0.5 && abs(rmsDB(big) - rmsDB(lowOut)) < 0.5,
                   ["block441DB": rmsDB(odd), "block4096DB": rmsDB(big), "block512DB": rmsDB(lowOut)])
            // Bypass gives back the input exactly.
            chain.slot(for: lp.id)?.bypassed = true; chain.slot(for: lp.id)?.snap()
            let (bypassed, _) = run(chain, high, silence)
            report("plug-in audio: bypass", bypassed == high, ["identical": bypassed == high])
            chain.shutdown()
            PluginEditors.forget(lp.id)

            // Two plug-ins in a row: low-pass, then a 250 ms echo.
            PluginChain.make([lp, dl], sampleRate: rate) { [self] two, problems2 in
                guard let two = two, two.slots.count == 2 else {
                    report("plug-in audio: two in a row", false, ["problems": problems2]); finish(); return
                }
                set(two, lp.id, [0: 6000, 1: 0])
                // AUDelay: wet/dry (0) 50 %, delay (1) 0.25 s, feedback (2) 0, low-pass (3) 15 kHz.
                set(two, dl.id, [0: 50, 1: 0.25, 2: 0, 3: 15000])
                var impulse = [Float](repeating: 0, count: Int(rate))
                impulse[2000] = 0.8
                let (out, _) = run(two, impulse, silence)
                let echoAt = 2000 + Int(0.25 * rate)
                let window = out[(echoAt - 300)...(echoAt + 300)].map { abs($0) }
                let echoPeak = window.max() ?? 0
                let found = (window.firstIndex(of: echoPeak) ?? 0) - 300
                let quietBefore = out[3000..<(echoAt - 400)].map { abs($0) }.max() ?? 0
                report("plug-in audio: two in a row", echoPeak > 0.05 && abs(found) < 100 && quietBefore < echoPeak * 0.2 && finite(out),
                       ["echoPeak": Double(echoPeak), "echoOffsetSamples": found, "betweenPeak": Double(quietBefore)])
                two.shutdown()
                PluginEditors.forget(lp.id)
                PluginEditors.forget(dl.id)
                live()
            }
        }

        // Live: the same two plug-ins on the real audio path for 2 seconds.
        func live() {
            let saved = chain
            let wasRunning = audioRunning
            if wasRunning { stopAudio() }
            chain = [lp, dl]
            startAudio()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                let slots = beforeChain?.slots ?? []
                let (micLevel, outLevel) = router.levels()
                let rendered = slots.map { $0.cost > 0 }
                report("plug-in audio: live", audioRunning && slots.count == 2 && !rendered.contains(false) && outLevel > 0,
                       ["running": audioRunning, "slotsLoaded": slots.count, "renderedOnAudioThread": rendered,
                        "micPeakDB": micLevel > 0 ? 20 * log10(Double(micLevel)) : -999,
                        "outputPeakDB": outLevel > 0 ? 20 * log10(Double(outLevel)) : -999, "status": audioStatus])
                stopAudio()
                chain = saved
                persistChain()
                PluginEditors.forget(lp.id)
                PluginEditors.forget(dl.id)
                if wasRunning { startAudio() }
                done()
            }
        }
        func finish() { PluginEditors.forget(lp.id); PluginEditors.forget(dl.id); done() }
    }

    // MARK: Plug-in sweep: every installed effect, then combinations

    /// `VE22Studio --plugintest-all [max]`: loads every installed effect plug-in and checks audio
    /// passes through it properly, then runs chains of them together. Results go to
    /// plugin-audio-tests.json as they come in; a plug-in that crashes the app is marked when
    /// the sweep is run again, and the sweep carries on after it. Prints "sweep done" at the end.
    ///
    /// `only` (`--plugintest-one <id>`) tests that one plug-in and quits; `chainIDs`
    /// (`--plugintest-chain id,id,…`) tests that one chain and quits. One app launch per
    /// plug-in: macOS can't unload plug-in code, and ~150 in one process ran out of
    /// thread-local-storage keys and crashed. scripts/plugin-sweep.py drives it.
    func runPluginSweep(maxPlugins: Int?, only: String? = nil, chainIDs: [String]? = nil, listOnly: Bool = false) {
        selfTesting = true
        let single = only != nil || chainIDs != nil
        let url = folder.appendingPathComponent("plugin-audio-tests.json")
        var file = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        var results = file["plugins"] as? [String: [String: Any]] ?? [:]
        func save() {
            file["plugins"] = results
            file["updated"] = ISO8601DateFormatter().string(from: Date())
            file["version"] = installedVersion
            if let data = try? JSONSerialization.data(withJSONObject: file, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: url, options: .atomic) }
        }
        func emit(_ fields: [String: Any]) {
            if let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), let text = String(data: data, encoding: .utf8) { print(text) }
            fflush(stdout)
        }
        // What this Mac has for protected plug-ins (iLok, eLicenser, UA hardware), checked before each
        // run, and the input: with a mono mic only the mono versions of plug-ins are tested.
        if audioDevices.isEmpty { refreshDevices() }
        syncInputChannels()
        let licenses = PluginLicenses.refresh()
        file["licenses"] = ["iLok": licenses.iLokText, "eLicenser": licenses.eLicenserText, "uadHardware": licenses.uadText,
                            "steinbergActivationManager": licenses.steinbergActivation]
        // The plug-in being tested when the app last went down crashed it. A copy-protected one
        // most likely hit a license or "Corrupted Binary" dialog: never loaded automatically again.
        if !single, let crashed = file["inProgress"] as? String {
            var r = results[crashed] ?? [:]
            if let p = plugins.first(where: { $0.id == crashed }), PluginLicenses.isProtected(p) {
                PluginLicenses.markLicenseProblem(crashed, "\(PluginLicenses.protection(p)) plug-in stopped the app while loading")
                r["status"] = "skipped"
                r["problems"] = ["License problem: its \(PluginLicenses.protection(p)) copy protection stopped the app — not loaded automatically again"]
            } else {
                r["status"] = "fail"
                r["problems"] = ["crashed or stopped responding while loading or processing"]
            }
            results[crashed] = r
            file["inProgress"] = nil
            emit(["plugin": r["name"] ?? crashed, "status": "fail", "problems": ["crashed the app"]])
            save()
        }
        if !single, let crashedChain = file["chainInProgress"] as? String {
            var chains = file["chains"] as? [String: [String: Any]] ?? [:]
            chains[crashedChain] = ["status": "fail", "problems": ["crashed the app"]]
            file["chains"] = chains
            file["chainInProgress"] = nil
            save()
        }
        // A fresh scan, so the sweep tests what's installed now.
        let scanned = AUScanner.withoutInstruments(AUScanner.linkTwins(AUScanner.scan() + VST3Scanner.scan()))
        plugins = scanned.kept
        mergeProtection()
        file["instrumentsLeftOut"] = scanned.dropped.map { "\($0.vendor) \($0.name)" }
        if !single { print("Instruments left out of the library: " + scanned.dropped.map { "\($0.vendor) \($0.name)" }.joined(separator: ", ")) }
        let effectTypes: Set<UInt32> = [kAudioUnitType_Effect, kAudioUnitType_MusicEffect]
        var seen = Set<String>()
        var effects = plugins.filter { $0.format == .au && effectTypes.contains($0.auType ?? 0) && seen.insert($0.id).inserted }
            .sorted { ($0.vendor.lowercased(), $0.name.lowercased()) < ($1.vendor.lowercased(), $1.name.lowercased()) }
        // VST3s run through their Audio Unit twin; the ones without one can't be hosted yet.
        let vstOnly = plugins.filter { $0.format == .vst3 && AUScanner.description($0) == nil }
        file["vst3WithoutAudioUnit"] = vstOnly.map { "\($0.vendor) \($0.name)" }
        // Plug-ins whose license or hardware isn't here (UAD-2 without UA hardware, iLok or
        // eLicenser without it, a license problem before) aren't loaded at all: each would
        // show a dialog and couldn't process anyway. Earlier results for them don't count.
        let skipped = effects.filter { PluginLicenses.skipReason($0) != nil }
        if !single {
            for p in skipped {
                results[p.id] = ["name": p.name, "vendor": p.vendor, "status": "skipped", "problems": [PluginLicenses.skipReason(p) ?? ""]]
            }
            save()
        }
        if let only = only { results[only] = nil }
        // Copy-protected plug-ins last, so a license dialog can't hold up the rest.
        let todo = effects.filter { results[$0.id] == nil && PluginLicenses.skipReason($0) == nil }
            .sorted { !PluginLicenses.isProtected($0) && PluginLicenses.isProtected($1) }
        // `--plugintest-list`: what's left to test, and what passed (for chains), for the runner script.
        if listOnly {
            let passed = effects.filter { (results[$0.id]?["status"] as? String) == "pass" }
            var reasons: [String: Int] = [:]
            for p in skipped { reasons[PluginLicenses.skipReason(p) ?? "", default: 0] += 1 }
            emit(["effects": effects.count, "skipped": reasons, "licenses": file["licenses"] ?? [:], "monoInput": PluginLicenses.monoInput,
                  "fits": effects.filter { PluginLicenses.skipReason($0) == nil }.map { $0.id },
                  "todo": todo.map { ["id": $0.id, "name": $0.name, "vendor": $0.vendor, "protection": PluginLicenses.protection($0)] },
                  "passed": passed.map { $0.id }])
            exit(0)
        }
        let batch = chainIDs != nil ? [] : only != nil ? todo.filter { $0.id == only } : maxPlugins.map { Array(todo.prefix($0)) } ?? todo
        if !single { print("VE22 Studio \(installedVersion) plug-in sweep: \(effects.count) effect plug-ins" + " (\(skipped.count) skipped: license or hardware not here)" + ", \(effects.count - todo.count) already done, testing \(batch.count) now; \(vstOnly.count) VST3 without an Audio Unit version (not hostable)") }
        fflush(stdout)

        let rate = 44100.0
        // 1 s of noise at about −18 dBFS RMS, then 2 s of silence: tails die away, and anything
        // still sounding at the end (steady) is the plug-in making sound by itself (a beep, noise).
        // With a mono mic both sides get the same signal, as they do live.
        var seed: UInt32 = 12345
        func noise() -> Float { seed = seed &* 1664525 &+ 1013904223; return (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.44 }
        let signalSeconds = 3.0
        let signalLength = Int(signalSeconds * rate), loud = Int(rate)
        let inLeft = (0..<signalLength).map { $0 < loud ? noise() : 0 }
        let inRight = PluginLicenses.monoInput ? inLeft : (0..<signalLength).map { $0 < loud ? noise() : 0 }

        /// Runs a chain on a fresh thread, so a plug-in that hangs can't stop the sweep.
        func render(_ chain: PluginChain, timeout: Double, _ completion: @escaping (([Float], [Float], Double)?) -> Void) {
            let queue = DispatchQueue(label: "plugin-sweep-\(UUID().uuidString)")
            var finished = false
            let lock = NSLock()
            queue.async {
                let n = signalLength
                let l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
                l.initialize(from: inLeft, count: n)
                r.initialize(from: inRight, count: n)
                let began = Date()
                var done = 0
                while done < n {
                    let m = min(512, n - done)
                    chain.process(left: l + done, right: r + done, frames: m)
                    done += m
                }
                let seconds = Date().timeIntervalSince(began)
                let out = (Array(UnsafeBufferPointer(start: l, count: n)), Array(UnsafeBufferPointer(start: r, count: n)), seconds)
                l.deallocate(); r.deallocate()
                DispatchQueue.main.async {
                    lock.lock(); let late = finished; finished = true; lock.unlock()
                    if !late { completion(out) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                lock.lock(); let late = finished; finished = true; lock.unlock()
                if !late { completion(nil) }
            }
        }
        /// Loads a chain, giving up after `timeout` seconds.
        func load(_ items: [VE22ChainItem], timeout: Double, _ completion: @escaping (PluginChain?, [String], Double) -> Void) {
            var finished = false
            let began = Date()
            PluginChain.make(items, sampleRate: rate) { chain, problems in
                guard !finished else { chain?.shutdown(); return }
                finished = true
                completion(chain, problems, Date().timeIntervalSince(began))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                guard !finished else { return }
                finished = true
                completion(nil, ["took longer than \(Int(timeout)) s to load"], timeout)
            }
        }
        /// The checks every plug-in and chain must pass.
        func judge(_ out: ([Float], [Float], Double)?, _ chain: PluginChain) -> (String, [String], [String: Any]) {
            guard let (l, r, seconds) = out else { return ("fail", ["stopped responding while processing (over 20 s)"], [:]) }
            var problems: [String] = [], warnings: [String] = []
            var details: [String: Any] = [:]
            let finite = !l.contains { !$0.isFinite } && !r.contains { !$0.isFinite }
            let peak = Double(max(l.map { abs($0) }.max() ?? 0, r.map { abs($0) }.max() ?? 0))
            let ms = (l.reduce(0.0) { $0 + Double($1 * $1) } + r.reduce(0.0) { $0 + Double($1 * $1) }) / Double(2 * l.count)
            let outDB = ms > 0 ? 10 * log10(ms) : -999
            let load = seconds / signalSeconds
            if !finite { problems.append("outputs NaN or infinity") }
            if finite && peak > 8 { problems.append(String(format: "output far too loud (peak %+.0f dBFS)", 20 * log10(peak))) }
            if load > 1 { problems.append(String(format: "too slow for real time (%.0f%% of the time available)", load * 100)) }
            if finite && outDB < -90 { warnings.append("silent output (might be a gate, analyzer or need settings)") }
            if finite && peak > 2 && peak <= 8 { warnings.append(String(format: "hot output (peak %+.0f dBFS)", 20 * log10(peak))) }
            if load > 0.5 && load <= 1 { warnings.append(String(format: "heavy (%.0f%% CPU of one core)", load * 100)) }
            // Real delay: where the output lines up best with the input (first second), against what
            // the plug-in reports. A plug-in that delays without saying so throws off the timing.
            if finite {
                let seg = Int(0.5 * rate), maxLag = 4096
                let x = Array(inLeft[0..<seg]), y = Array(l[0..<(seg + maxLag)])
                var corr = [Float](repeating: 0, count: maxLag + 1)
                vDSP_conv(y, 1, x, 1, &corr, 1, vDSP_Length(maxLag + 1), vDSP_Length(seg))
                if let best = corr.indices.max(by: { corr[$0] < corr[$1] }), corr[best] > 0 {
                    let measured = Double(best) / rate * 1000
                    let reported = chain.latency * 1000
                    details["measuredDelayMs"] = measured
                    // Reverbs and delays aren't measured (their echo isn't delay): no warning for them.
                    if measured > reported + 3, !chain.slots.contains(where: { $0.measuredFrames < 0 }) {
                        warnings.append(String(format: "delays the audio %.1f ms but reports %.1f ms", measured, reported))
                    }
                }
            }
            // A mono "(m)" plug-in fed the same signal on both sides must give the same on both sides
            // (a side it doesn't fill buzzes or beeps in one ear).
            // Every plug-in on a mono input: how far apart the two sides are, and the layout it runs in.
            if finite, PluginLicenses.monoInput {
                var worst: Float = 0, peakR: Float = 0
                for i in 0..<l.count { worst = max(worst, abs(l[i] - r[i])); peakR = max(peakR, abs(r[i])) }
                details["sidesDifferDB"] = worst > 0 ? 20 * log10(Double(worst)) : -999
                details["rightPeakDB"] = peakR > 0 ? 20 * log10(Double(peakR)) : -999
                if let s = chain.slots.first {
                    details["layout"] = "\(s.input.format.channelCount) in → \(s.output.format.channelCount) out"
                }
            }
            if finite, PluginLicenses.monoInput, chain.slots.count == 1, chain.slots.first.map({ PluginLicenses.channelVersion($0.item.plugin) == "m" }) == true {
                var worst: Float = 0
                for i in 0..<l.count { worst = max(worst, abs(l[i] - r[i])) }
                if worst > 1e-4 { problems.append(String(format: "left and right differ by up to %.1f dB though it's a mono plug-in (a buzz or noise in one ear)", 20 * log10(Double(worst)))) }
            }
            // Sound with no input: a beep or hum holds steady — the last second (1–2 s after the input
            // stopped) in four quarters all within 1.5 dB, above −50 dB, and no quieter than just after
            // the input stopped. Delay repeats pulse and tails fade, so they don't count. One side only
            // (what a broken plug-in sounds like in one ear) fails; both sides is a note.
            if finite {
                let q = Int(0.25 * rate)
                func level(_ x: [Float], _ from: Int) -> Double {
                    10 * log10(max(1e-20, x[from..<(from + q)].reduce(0.0) { $0 + Double($1 * $1) } / Double(q)))
                }
                var steady: [String: Double] = [:]
                for (name, x) in [("left", l), ("right", r)] {
                    let quarters = (1...4).map { level(x, x.count - $0 * q) }
                    let early = level(x, loud + q)
                    if let lo = quarters.min(), let hi = quarters.max(), lo > -50, hi - lo < 1.5, quarters[0] > early - 3 { steady[name] = quarters[0] }
                }
                if steady.count == 1, let (side, db) = steady.first {
                    problems.append(String(format: "makes a steady sound on the %@ only with no input (%.0f dB) — a beep or tone in one ear", side, db))
                } else if steady.count == 2 {
                    warnings.append(String(format: "keeps a steady sound going with no input (%.0f dB) — a drone, hum or endless feedback", steady["left"] ?? 0))
                }
            }
            // Bypassed, the chain must hand back the input untouched.
            for slot in chain.slots { slot.bypassed = true; slot.snap() }
            let n = 4096
            let bl = UnsafeMutablePointer<Float>.allocate(capacity: n), br = UnsafeMutablePointer<Float>.allocate(capacity: n)
            bl.initialize(from: inLeft, count: n); br.initialize(from: inRight, count: n)
            chain.process(left: bl, right: br, frames: n)
            // Bypassed with delay compensation: the input comes back exactly, held back by the
            // plug-ins' delay (so switching them never jumps in time).
            let held = chain.slots.reduce(0) { $0 + $1.dryDelay }
            details["compensatedFrames"] = held
            var bypassOK = held < n
            for i in held..<n where bypassOK {
                if bl[i] != inLeft[i - held] || br[i] != inRight[i - held] { bypassOK = false }
            }
            bl.deallocate(); br.deallocate()
            if !bypassOK { problems.append("bypass changes the audio") }
            let status = !problems.isEmpty ? "fail" : !warnings.isEmpty ? "warn" : "pass"
            details.merge(["outDB": outDB, "peakDB": peak > 0 ? 20 * log10(peak) : -999,
                           "cpuPercent": load * 100, "bypassOK": bypassOK, "latencyMs": chain.latency * 1000]) { a, _ in a }
            return (status, problems + warnings, details)
        }

        var queue = batch
        func nextPlugin() {
            guard !queue.isEmpty else {
                // _exit: skips plug-ins' own teardown, which can crash after the test is done
                // (Guitar Rig 6's Qt cleanup does).
                if only != nil { fflush(stdout); _exit(0) }
                combinations(); return
            }
            let plugin = queue.removeFirst()
            file["inProgress"] = plugin.id
            results[plugin.id] = ["name": plugin.name, "vendor": plugin.vendor, "type": plugin.auType == kAudioUnitType_MusicEffect ? "music effect" : "effect"]
            save()
            let item = VE22ChainItem(plugin: plugin, position: .before)
            load([item], timeout: 15) { chain, problems, loadSeconds in
                var r = results[plugin.id] ?? [:]
                r["loadMs"] = loadSeconds * 1000
                guard let chain = chain else {
                    r["status"] = "fail"
                    r["problems"] = problems.isEmpty ? ["couldn't load"] : problems
                    results[plugin.id] = r
                    file["inProgress"] = nil
                    save()
                    emit(["plugin": "\(plugin.vendor) \(plugin.name)", "status": "fail", "problems": r["problems"] ?? []])
                    PluginEditors.forget(item.id)
                    nextPlugin()
                    return
                }
                render(chain, timeout: 20) { out in
                    let (status, notes, fields) = judge(out, chain)
                    for (k, v) in fields { r[k] = v }
                    r["status"] = status
                    r["problems"] = notes
                    results[plugin.id] = r
                    file["inProgress"] = nil
                    save()
                    var line: [String: Any] = ["plugin": "\(plugin.vendor) \(plugin.name)", "status": status]
                    if !notes.isEmpty { line["problems"] = notes }
                    emit(line)
                    if out != nil { chain.shutdown() }
                    PluginEditors.forget(item.id)
                    DispatchQueue.main.async { nextPlugin() }
                }
            }
        }

        // Chains of plug-ins that each work on their own: random mixes of 2–4, a few of 8,
        // and the same plug-in twice. Fixed seed, so a rerun tests the same chains.
        func combinations() {
            var chains: [[VE22Plugin]] = []
            if let ids = chainIDs {
                chains = [ids.compactMap { id in effects.first { $0.id == id } }]
                if chains[0].count != ids.count {
                    emit(["chain": ids.joined(separator: " → "), "status": "fail", "problems": ["not every plug-in is in the library"]]); _exit(0)
                }
            } else {
                let good = effects.filter { (results[$0.id]?["status"] as? String) == "pass" }
                guard good.count >= 2 else { summary(); return }
                var pick: UInt64 = 2026
                func random(_ n: Int) -> Int { pick = pick &* 6364136223846793005 &+ 1442695040888963407; return Int((pick >> 33) % UInt64(n)) }
                for k in 0..<40 { chains.append((0..<(2 + k % 3)).map { _ in good[random(good.count)] }) }
                for _ in 0..<5 { chains.append((0..<min(8, good.count)).map { _ in good[random(good.count)] }) }
                for _ in 0..<3 { let p = good[random(good.count)]; chains.append([p, p]) }
            }
            var done = file["chains"] as? [String: [String: Any]] ?? [:]
            var pending = chainIDs != nil ? chains : chains.filter { done[$0.map { $0.id }.joined(separator: " → ")] == nil }
            if chainIDs == nil {
                print("Combinations: \(chains.count) chains of plug-ins that passed alone, \(pending.count) to test")
                fflush(stdout)
            }
            func nextChain() {
                guard !pending.isEmpty else {
                    file["chains"] = done; save()
                    if chainIDs != nil { fflush(stdout); _exit(0) }
                    summary(); return
                }
                let list = pending.removeFirst()
                let key = list.map { $0.id }.joined(separator: " → ")
                let names = list.map { $0.name }.joined(separator: " → ")
                file["chainInProgress"] = key
                save()
                let items = list.map { VE22ChainItem(plugin: $0, position: .before) }
                load(items, timeout: 30) { chain, problems, _ in
                    func record(_ status: String, _ notes: [String], _ fields: [String: Any]) {
                        var r = fields
                        r["names"] = names
                        r["status"] = status
                        r["problems"] = notes
                        done[key] = r
                        file["chains"] = done
                        file["chainInProgress"] = nil
                        save()
                        var line: [String: Any] = ["chain": names, "status": status]
                        if !notes.isEmpty { line["problems"] = notes }
                        emit(line)
                        for item in items { PluginEditors.forget(item.id) }
                        DispatchQueue.main.async { nextChain() }
                    }
                    guard let chain = chain, chain.slots.count == items.count else {
                        chain?.shutdown()
                        record("fail", problems.isEmpty ? ["not every plug-in in the chain loaded"] : problems, [:]); return
                    }
                    render(chain, timeout: 30) { out in
                        let (status, notes, fields) = judge(out, chain)
                        if out != nil { chain.shutdown() }
                        record(status, notes, fields)
                    }
                }
            }
            nextChain()
        }

        func summary() {
            let all = effects.compactMap { results[$0.id] }
            let count = { (s: String) in all.filter { ($0["status"] as? String) == s }.count }
            let chains = (file["chains"] as? [String: [String: Any]] ?? [:]).values
            let chainCount = { (s: String) in chains.filter { ($0["status"] as? String) == s }.count }
            let untested = effects.filter { results[$0.id]?["status"] == nil }.count
            emit(["summary": true, "plugins": effects.count, "pass": count("pass"), "warn": count("warn"), "fail": count("fail"), "skipped": count("skipped"),
                  "untested": untested, "chains": chains.count, "chainsPass": chainCount("pass"), "chainsWarn": chainCount("warn"),
                  "chainsFail": chainCount("fail"), "vst3WithoutAudioUnit": vstOnly.count, "file": url.path])
            print(untested == 0 ? "sweep done" : "sweep paused: \(untested) left — run again to continue")
            fflush(stdout)
            exit(0)
        }
        nextPlugin()
    }

    /// The sweep's result for a plug-in (from plugin-audio-tests.json), for the hover card.
    private var pluginTests: (modified: Date, results: [String: [String: Any]]) = (.distantPast, [:])
    func pluginTestResult(_ p: VE22Plugin) -> (status: String, notes: [String])? {
        let url = folder.appendingPathComponent("plugin-audio-tests.json")
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if modified != pluginTests.modified {
            let file = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            pluginTests = (modified, file?["plugins"] as? [String: [String: Any]] ?? [:])
        }
        guard let r = pluginTests.results[PluginInfo.testKey(p)], let status = r["status"] as? String else { return nil }
        return (status, r["problems"] as? [String] ?? [])
    }

    /// `VE22Studio --plugintest`: only the plug-in audio checks, then quits.
    func runPluginTestOnly() {
        selfTesting = true
        refreshDevices()
        print("VE22 Studio \(installedVersion) plug-in audio test")
        runPluginAudioTest(report: { step, ok, fields in
            var r = fields
            r["step"] = step
            r["ok"] = ok
            if let data = try? JSONSerialization.data(withJSONObject: r, options: [.sortedKeys]), let text = String(data: data, encoding: .utf8) { print(text) }
            fflush(stdout)
        }, done: { fflush(stdout); exit(0) })
    }

    /// True while `--selftest` runs: no automatic restarts then.
    var selfTesting = false

    /// Set when this run opened the mic before macOS allowed it. CoreAudio then
    /// gives the app silence for the rest of the run, even after you click Allow.
    private var inputOpenedBeforeAllowed = false

    /// The mic gave pure digital silence. When macOS says the mic is allowed, the
    /// cure is a fresh start of the app (resetting the permission can't help), so
    /// restart by itself — at most once every 10 minutes, so it can never loop.
    private func micGaveSilence() {
        micSilenced = true
        sendMicReport()
        // Voice processing giving silence isn't the permission glitch: restarting the app can't help
        // (it restarted itself on Dec 4 and looked like a crash). Back to Performance, and say why.
        if router.path == "voice" {
            micSilenced = false
            let was = micMode
            if micMode == .voice { micMode = .performance; UserDefaults.standard.set(MicMode.performance.rawValue, forKey: "VE22MicMode") }
            echoCancellation = false
            UserDefaults.standard.set(false, forKey: "VE22EchoCancel")
            notice("\(was == .voice ? "Voice mode" : "Echo cancellation") got no sound from the mic (Apple's voice processing uses the Mac's default sound devices and input level), so the app switched back to Performance mode." + (voiceModeProblem.map { " " + $0 } ?? ""))
            record("Voice processing gave silence: back to Performance")
            if audioRunning { stopAudio(); startAudio() }
            return
        }
        let allowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let lastRestart = UserDefaults.standard.double(forKey: "VE22LastMicRestart")
        if allowed && !selfTesting && Date().timeIntervalSince1970 - lastRestart > 600 {
            notice("The mic is allowed, but this run of the app opened it before macOS allowed it, so the Mac is giving it silence. Restarting VE22 Studio to get the mic back…")
            let resume = audioRunning
            // A moment for the mic report to upload first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in restartApp(resumeMonitoring: resume) }
        } else if allowed {
            notice("The mic is allowed, but the Mac is still giving the app silence. Click Restart VE22 Studio. If it's silent after that too, click Reset microphone permission and allow the mic when it asks.")
        } else {
            notice("The Mac is giving the app silence from the mic: the microphone isn't allowed for VE22 Studio. Click Reset microphone permission, then allow the mic when it asks.")
        }
    }

    /// Quits and reopens the app — a fresh run is what gets a silent but allowed mic back.
    /// Input monitoring comes back on by itself when `resumeMonitoring` is set.
    func restartApp(resumeMonitoring: Bool) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "VE22LastMicRestart")
        UserDefaults.standard.set(resumeMonitoring ? 2 : 1, forKey: "VE22RestartedForMic")
        stopAudio()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { app, _ in
            DispatchQueue.main.async {
                if app != nil { NSApplication.shared.terminate(nil) } else {
                    UserDefaults.standard.set(0, forKey: "VE22RestartedForMic")
                    self.notice("VE22 Studio couldn't reopen by itself. Quit it (⌘Q) and open it again — the mic comes back in a fresh start.")
                }
            }
        }
    }

    /// After `restartApp`: says why the app restarted and turns monitoring back on.
    func resumeAfterMicRestart() {
        let mode = UserDefaults.standard.integer(forKey: "VE22RestartedForMic")
        guard mode > 0 else { return }
        UserDefaults.standard.set(0, forKey: "VE22RestartedForMic")
        notice("VE22 Studio restarted to get the mic back." + (mode == 2 ? " Input monitoring is on again." : ""))
        if mode == 2 { startAudio() }
    }

    /// Clears macOS's microphone decision for this app, so it asks again on the next launch.
    func resetMicrophonePermission() {
        stopAudio()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        task.arguments = ["reset", "Microphone", Bundle.main.bundleIdentifier ?? "local.ve22studio"]
        try? task.run()
        task.waitUntilExit()
        micSilenced = false
        requestMicrophoneAccess()
    }

    /// Where macOS stands on the microphone for this app, in plain words.
    var microphoneStatus: String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return "Allowed"
        case .denied: return "Turned off in System Settings"
        case .restricted: return "Blocked by a device policy"
        case .notDetermined: return "Not asked yet"
        @unknown default: return "Unknown"
        }
    }

    /// The app is running from the disk image or a temporary copy, where macOS
    /// may not list it in Privacy & Security.
    var runningOutsideApplications: Bool {
        let path = Bundle.main.bundlePath
        return path.hasPrefix("/Volumes/") || path.contains("AppTranslocation")
    }

    private var micProbe: AVAudioEngine?

    /// Opens the microphone briefly so macOS registers the app and shows its prompt.
    func touchMicrophone() {
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized { inputOpenedBeforeAllowed = true }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { return }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { _, _ in }
        do {
            try engine.start()
            micProbe = engine
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.micProbe?.inputNode.removeTap(onBus: 0)
                self?.micProbe?.stop()
                self?.micProbe = nil
                self?.objectWillChange.send()
            }
        } catch {
            input.removeTap(onBus: 0)
        }
    }

    /// Asks macOS for the microphone. This is what puts VE22 Studio in
    /// Privacy & Security › Microphone, with the Allow prompt.
    func requestMicrophoneAccess() {
        if runningOutsideApplications {
            notice("VE22 Studio is running from the disk image. Drag it into your Applications folder and open it from there — macOS only lists apps for the microphone once they're installed.")
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    self.objectWillChange.send()
                    if granted {
                        self.notice("Microphone allowed. Turn on input monitoring to hear yourself.")
                    } else {
                        // No prompt appeared: open the mic for a moment, which makes macOS
                        // ask (and list the app) on systems that ignore the request call.
                        self.touchMicrophone()
                        self.notice("Microphone not allowed yet. If macOS asked, click OK; otherwise turn VE22 Studio on in Privacy & Security › Microphone.")
                    }
                }
            }
        case .denied, .restricted:
            openMicrophoneSettings()
            notice("Turn VE22 Studio on in Privacy & Security › Microphone, then come back. If it isn't in the list, click Reset microphone permission.")
        default:
            notice("The microphone is allowed. If the mic meter stays still, click Restart VE22 Studio — a fresh start is what gets the mic back.")
            micSilenced = true
        }
        objectWillChange.send()
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") { NSWorkspace.shared.open(url) }
    }
    /// The app never turns the Mac's input level below this by itself, so the mic can't go silent.
    static let lowestAutoVolume: Float = 0.35

    /// Keeps the level the Mac's input had before the app first changed it.
    private func rememberInputVolume(_ id: AudioDeviceID, _ volume: Float) {
        var saved = UserDefaults.standard.dictionary(forKey: "VE22OriginalInputVolume") as? [String: Double] ?? [:]
        if saved[sourceUID] == nil { saved[sourceUID] = Double(volume) }
        UserDefaults.standard.set(saved, forKey: "VE22OriginalInputVolume")
    }

    /// Earlier versions could turn the Mac's input level almost to zero. If it's
    /// that low when audio starts, put it back (to where it was, or halfway).
    private func repairInputVolume() {
        guard autoGain, let id = audioDevice(sourceUID)?.id, let volume = AudioDevices.inputVolume(id), volume < 0.15 else { return }
        let saved = (UserDefaults.standard.dictionary(forKey: "VE22OriginalInputVolume") as? [String: Double])?[sourceUID]
        let back = Float(max(0.5, saved ?? 0.5))
        if AudioDevices.setInputVolume(id, back) {
            if inputTrimDB < -6 { setInputTrim(0) }
            notice(String(format: "Your Mac's mic input level was almost off (%.0f%%) — an earlier version of this app turned it down too far. It's back at %.0f%%, and Input gain is back at 0 dB.", volume * 100, back * 100))
        }
    }
    private var lastNotice = Date.distantPast
    @Published var audioCheck = ""
    private var healthTicks = 0
    private var findingDelay = false
    let router = AudioRouter()

    // MARK: Live safety (output stage, emergency bypass, device changes, hardware controls)

    /// Master output level in dB (saved), master mute and emergency bypass (never saved: a new
    /// session always starts unmuted and processed), and the safety limiter (saved).
    @Published var masterDB = UserDefaults.standard.object(forKey: "VE22MasterDB") as? Double ?? 0
    @Published var masterMuted = false
    /// Live mode and the background recorder (LiveMode.swift).
    @Published var live = LiveUI() {
        didSet {
            if let n = live.note, n != oldValue.note { fadeOut("liveNote", after: 8) { m in if m.live.note == n { m.live.note = nil } } }
            // Graphics step back while Live is on (Automatic mode): no background artwork or window checks.
            if live.on != oldValue.on { GraphicsMode.liveOn = live.on }
        }
    }
    @Published var recording = RecordingUI() {
        didSet {
            if let t = recording.message, t != oldValue.message { fadeOut("recording", after: 8) { m in if m.recording.message == t { m.recording.message = nil } } }
        }
    }
    let liveWatch = LiveWatch()
    /// Output trim (−20…+20 dB), before the master fader: the level is trim + fader.
    @Published var outputTrimDB = UserDefaults.standard.object(forKey: "VE22OutputTrimDB") as? Double ?? 0
    @Published var emergencyBypass = false
    @Published var limiterOn = UserDefaults.standard.object(forKey: "VE22Limiter") as? Bool ?? true
    @Published var limiterCeilingDB = UserDefaults.standard.object(forKey: "VE22LimiterCeiling") as? Double ?? -1
    /// Output peak after the master level and limiter, deepest limiting, overs and bad samples (last half second).
    @Published var outputStats = OutputStage.Stats(peak: 0, reductionDB: 0, overs: 0, broken: 0)
    /// Totals since monitoring started, for the diagnostics report.
    @Published var outputOversTotal = 0
    @Published var outputBrokenTotal = 0
    /// Controls the input device publishes to the Mac (+48V, phase, high-pass, source, level).
    @Published var hardwareControls: [HardwareControl] = []
    /// A device in use disappeared while monitoring: the setup to bring back when it returns.
    @Published var waitingForDevices: [String] = []
    var waitingSetup: (source: String, monitor: String, pedal: String)?
    let deviceWatch = DeviceWatch()
    var lastAudioStart = Date.distantPast
    private var measurementRun: AudioMeasurementRun?
    private var measurementsURL: URL { folder.appendingPathComponent("measurements.json") }

    func audioDevice(_ uid: String) -> AudioDevice? { audioDevices.first { $0.uid == uid } }
    var pedalDevice: AudioDevice? { audioDevice(pedalUID) }

    func refreshDevices() {
        audioDevices = AudioDevices.all()
        if measurements.isEmpty, let data = try? Data(contentsOf: measurementsURL),
           let saved = try? JSONDecoder().decode([VE22Measurement].self, from: data) { measurements = saved }
        let inputs = audioDevices.filter { $0.inputChannels > 0 }
        let outputs = audioDevices.filter { $0.outputChannels > 0 }
        if audioDevice(pedalUID) == nil, let ve22 = audioDevices.first(where: { $0.isVE22 && $0.inputChannels > 0 && $0.outputChannels > 0 }) {
            pedalUID = ve22.uid
        }
        if audioDevice(sourceUID) == nil {
            let fallback = AudioDevices.defaultDevice(input: true)
            sourceUID = (inputs.first(where: { $0.id == fallback && !$0.isVE22 }) ?? inputs.first(where: { !$0.isVE22 }))?.uid ?? ""
        }
        if audioDevice(monitorUID) == nil {
            let fallback = AudioDevices.defaultDevice(input: false)
            monitorUID = (outputs.first(where: { $0.id == fallback && !$0.isVE22 }) ?? outputs.first(where: { !$0.isVE22 }))?.uid ?? ""
        }
        syncInputChannels()
    }

    /// Asks for microphone access, which macOS requires for any audio input.
    private func withMicrophoneAccess(_ then: @escaping () -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: then()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    if granted { then() } else {
                        self.audioStatus = "Microphone access is off. Turn it on in System Settings → Privacy & Security → Microphone."
                        self.touchMicrophone()
                    }
                }
            }
        default:
            audioStatus = "Microphone access is off. Turn it on in System Settings → Privacy & Security → Microphone."
            micSilenced = true
            notice("Microphone access is off for VE22 Studio. Click Reset microphone permission so macOS asks again, or turn it on in Privacy & Security › Microphone.")
        }
    }

    // MARK: Plug-ins and vocal chain

    @Published var plugins: [VE22Plugin] = {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio/plugins.json")
        let saved = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([VE22Plugin].self, from: $0) } ?? []
        return AUScanner.withoutInstruments(AUScanner.linkTwins(saved)).kept
    }()
    /// Plug-ins switched off in the Plug-In Manager.
    @Published var pluginsOff: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "VE22PluginsOff") ?? [])
    /// The chain rack: a plug-in's chain id, "" for an empty slot, or the VE-22 itself.
    @Published var chainLayout: [String] = UserDefaults.standard.stringArray(forKey: "VE22ChainLayout") ?? []
    static let pedalCell = "VE22"

    /// Plug-in chains saved with user presets, by memory slot.
    @Published var presetChains: [String: VE22ChainFile] = {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio/preset-chains.json")
        return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: VE22ChainFile].self, from: $0) } ?? [:]
    }()
    private var chainSlot = ""

    /// Keeps the current chain (and its rack layout) with a user preset.
    func storeChain(for slot: String) {
        captureChainStates()
        var file = VE22ChainFile(name: device.memories[slot]?.name ?? slot, items: chain)
        file.layout = chainLayout
        file.noise = noise
        presetChains[slot] = file
        chainSlot = slot
        try? JSONEncoder().encode(presetChains).write(to: folder.appendingPathComponent("preset-chains.json"), options: .atomic)
    }

    /// When a preset with a saved chain is loaded, its chain comes with it.
    func followPresetChain() {
        guard device.current != chainSlot else { return }
        chainSlot = device.current
        guard appMode == .software, let file = presetChains[device.current] else { return }
        PluginEditors.forgetAll()
        chain = file.items
        chainLayout = file.layout ?? []
        fixLayout()
        chainStatus = "Loaded the chain saved with \(file.name)."
        if let s = file.noise { setNoise(s) }
        chainChanged()
    }

    /// Plug-ins switched on in the Plug-In Manager, for the library.
    /// Plug-ins the chain's picker offers: switched on, and their license or hardware is here.
    var pickablePlugins: [VE22Plugin] { usablePlugins.filter { PluginLicenses.skipReason($0) == nil } }

    var usablePlugins: [VE22Plugin] {
        plugins.filter { p in
            !pluginsOff.contains(p.id) && !(p.format == .vst3 && p.auType != nil && !pluginsOff.contains("AU:\(p.auType!)-\(p.auSubtype ?? 0)-\(p.auManufacturer ?? 0)"))
        }
    }

    func setPluginUse(_ id: String, _ use: Bool) {
        if use { pluginsOff.remove(id) } else { pluginsOff.insert(id) }
        UserDefaults.standard.set(Array(pluginsOff), forKey: "VE22PluginsOff")
    }

    /// Makes the rack match the chain: every plug-in once, the VE-22 once, at least three plug-in slots.
    func fixLayout() {
        linkChainItems()
        let ids = Set(chain.map { $0.id.uuidString })
        var seen = Set<String>()
        var cells = chainLayout.filter { c in
            guard c.isEmpty || c == Self.pedalCell || ids.contains(c) else { return false }
            return c.isEmpty || seen.insert(c).inserted
        }
        if !pedalInChain {
            cells = cells.map { $0 == Self.pedalCell ? "" : $0 }
        } else if !cells.contains(Self.pedalCell) {
            let before = Set(chain.filter { $0.position == .before }.map { $0.id.uuidString })
            let last = cells.lastIndex { before.contains($0) }
            cells.insert(Self.pedalCell, at: (last ?? -1) + 1)
        }
        for item in chain where !cells.contains(item.id.uuidString) {
            if item.position == .before { cells.insert(item.id.uuidString, at: cells.firstIndex(of: Self.pedalCell) ?? cells.count) }
            else { cells.append(item.id.uuidString) }
        }
        while cells.filter({ $0 != Self.pedalCell }).count < 3 {
            cells.insert("", at: cells.firstIndex(of: Self.pedalCell) ?? cells.count)
        }
        if cells != chainLayout {
            chainLayout = cells
            persistLayout(cells)
        }
    }

    /// Rebuilds the chain from the rack: plug-ins left of the VE-22 run before it.
    func applyLayout(_ cells: [String], added: Bool = false) {
        let pedal = cells.firstIndex(of: Self.pedalCell) ?? cells.count
        var items: [VE22ChainItem] = []
        for (i, c) in cells.enumerated() {
            guard var item = chain.first(where: { $0.id.uuidString == c }) else { continue }
            item.position = i < pedal ? .before : .after
            items.append(item)
        }
        chainLayout = cells
        persistLayout(cells)
        // `added`: new items were appended to `chain` already, so comparing can't see them.
        let changed = added || items != chain
        chain = items
        if changed { chainChanged() } else { persistChain() }
    }

    /// Puts plug-ins into the rack at a slot: an empty slot is filled, otherwise they go in front of it.
    func dropPlugins(_ ids: [String], at index: Int) {
        warnAboutUAD(ids)
        // The version that fits the input (a stereo version dropped with a mono mic goes in as mono).
        let found = ids.compactMap { id in plugins.first { $0.id == id } }.map { PluginLicenses.fittingVersion($0, in: plugins) ?? $0 }
        guard !found.isEmpty else { return }
        var cells = chainLayout
        var i = min(max(0, index), cells.count)
        for plugin in found {
            let item = VE22ChainItem(plugin: plugin, position: .before)
            chain.append(item)
            if i < cells.count && cells[i].isEmpty { cells[i] = item.id.uuidString } else { cells.insert(item.id.uuidString, at: i) }
            i += 1
        }
        applyLayout(cells, added: true)
        chainStatus = found.count == 1 ? "Added \(found[0].name)." : "Added \(found.count) plug-ins."
        openAdded(chain.suffix(found.count).map { $0.id })
    }

    /// UAD-2 plug-ins need UA hardware; without it they show a dialog and pass the audio unprocessed.
    private func warnAboutUAD(_ ids: [String]) {
        guard !PluginInfo.uadHardwareConnected else { return }
        let uad = ids.compactMap { id in plugins.first { $0.id == id } }.filter { PluginInfo.needsUADHardware($0) }
        guard !uad.isEmpty else { return }
        DispatchQueue.main.async { [self] in
            chainStatus = "\(uad.map { $0.name }.joined(separator: ", ")) need\(uad.count == 1 ? "s" : "") Universal Audio hardware (Apollo or UAD-2). With none connected \(uad.count == 1 ? "it" : "they") won't process your voice and may show a dialog — the UADx versions run on the Mac."
        }
    }

    /// Adds plug-ins in the first empty slots.
    func addPlugins(_ ids: [String]) {
        fixLayout()
        let cells = chainLayout
        let pedal = cells.firstIndex(of: Self.pedalCell) ?? cells.count
        let first = cells.indices.first { cells[$0].isEmpty && $0 < pedal } ?? cells.indices.first { cells[$0].isEmpty }
        dropPlugins(ids, at: first ?? cells.count)
    }

    /// Drags a slot: onto an empty slot it swaps, onto a plug-in it moves there.
    func moveCell(from: Int, to: Int) {
        var cells = chainLayout
        guard cells.indices.contains(from), from != to else { return }
        if cells.indices.contains(to) && cells[to].isEmpty {
            cells.swapAt(from, to)
        } else {
            let c = cells.remove(at: from)
            cells.insert(c, at: min(to, cells.count))
        }
        applyLayout(cells)
    }

    func clearCell(_ index: Int) {
        var cells = chainLayout
        guard cells.indices.contains(index) else { return }
        if let id = UUID(uuidString: cells[index]) { PluginEditors.forget(id) }
        cells[index] = ""
        applyLayout(cells)
    }

    func addSlot() { applyLayout(chainLayout + [""]) }

    /// Takes the VE-22 out of the chain: only your plug-ins process the mic.
    func removePedalFromChain() {
        let cells = chainLayout.map { $0 == Self.pedalCell ? "" : $0 }
        let wasRunning = audioRunning
        if wasRunning { stopAudio() }
        pedalInChain = false
        applyLayout(cells)
        if wasRunning { startAudio() }
    }

    /// Puts the VE-22 back into the chain at a slot.
    func placePedal(at index: Int) {
        var cells = chainLayout.filter { $0 != Self.pedalCell }
        let i = min(max(0, index), cells.count)
        if i < cells.count && cells[i].isEmpty { cells[i] = Self.pedalCell } else { cells.insert(Self.pedalCell, at: i) }
        let wasRunning = audioRunning
        if wasRunning { stopAudio() }
        pedalInChain = true
        applyLayout(cells)
        if wasRunning { startAudio() }
    }

    /// Empties every slot: back to three empty slots and the VE-22.
    func clearAllSlots() {
        // Start a new preset on a free number, so the one you had stays as it was.
        if let slot = nextFreeSlot(), slot != device.current {
            device.current = slot
            device.edited = true
        }
        PluginEditors.forgetAll()
        chain = []
        chainLayout = []
        fixLayout()
        chainStatus = "Cleared all slots — this is a new preset on \(device.current). Save it to keep it."
        chainChanged()
    }

    /// The first user memory nobody has used yet (U01–U99 still holding INIT
    /// MEMORY), so new presets never land on a number that's already taken.
    /// Falls back to the first one still holding an unchanged factory sound.
    func nextFreeSlot(excluding taken: Set<String> = []) -> String? {
        let user = VE22Catalog.slots.filter { $0.hasPrefix("U") && !taken.contains($0) }
        return user.first { device.memories[$0]?.origin == .initialized }
            ?? user.first { device.memories[$0]?.origin == .factory }
    }

    /// Whether a user memory already holds a preset you'd lose by saving over it.
    func slotInUse(_ slot: String) -> Bool {
        guard let origin = device.memories[slot]?.origin else { return false }
        return origin == .user || origin == .imported || origin == .pedal
    }

    /// A blank start on the next free number: every block off, an empty chain.
    func blankPreset() {
        markUndo()
        guard let slot = nextFreeSlot() else {
            chainStatus = "Every user memory U01–U99 holds one of your presets. Delete or initialize one first."
            return
        }
        device.current = slot
        device.newPreset(name: "INIT MEMORY")
        for block in ["DYNAMICS", "HARMONY", "EFFECT", "ECHO"] { device.set("\(block)/SW", 0) }
        clearAllSlots()
        scheduleSave()
        chainStatus = "Blank preset on \(device.current): every block off and no plug-ins. Build your chain, then Save."
    }

    func removeSlot(_ index: Int) {
        guard chainLayout.indices.contains(index), chainLayout[index].isEmpty,
              chainLayout.filter({ $0 != Self.pedalCell }).count > 1 else { return }
        var cells = chainLayout
        cells.remove(at: index)
        applyLayout(cells)
    }
    @Published var scanning = false
    @Published var chain: [VE22ChainItem] = {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio/chain.json")
        return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([VE22ChainItem].self, from: $0) } ?? []
    }()
    @Published var chainStatus = "" { didSet { if !chainStatus.isEmpty, chainStatus != oldValue { fadeOut("chain") { $0.chainStatus = "" } } } }
    /// iLok, eLicenser and UA hardware on this Mac (checked at launch and before each test run).
    @Published var licenseStatus = LicenseStatus()

    /// Checks iLok, eLicenser and UA hardware, and which plug-ins use copy protection (once each).
    func checkLicenses() {
        DispatchQueue.global(qos: .utility).async {
            let status = PluginLicenses.refresh()
            var list = DispatchQueue.main.sync { self.plugins }
            let changed = PluginLicenses.mark(&list)
            DispatchQueue.main.async {
                self.licenseStatus = status
                guard changed else { return }
                let protection = Dictionary(list.map { ($0.id, $0.protection) }, uniquingKeysWith: { a, _ in a })
                for i in self.plugins.indices { if let p = protection[self.plugins[i].id] { self.plugins[i].protection = p } }
                try? JSONEncoder().encode(self.plugins).write(to: self.folder.appendingPathComponent("plugins.json"), options: .atomic)
            }
        }
    }

    /// After a fresh scan: keeps what's known about each plug-in's protection, checks the rest, saves.
    func mergeProtection() {
        let url = folder.appendingPathComponent("plugins.json")
        let saved = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([VE22Plugin].self, from: $0) } ?? []
        let known = Dictionary(saved.map { ($0.id, $0.protection) }, uniquingKeysWith: { a, _ in a })
        for i in plugins.indices where plugins[i].protection == nil { plugins[i].protection = known[plugins[i].id] ?? nil }
        if PluginLicenses.mark(&plugins) { try? JSONEncoder().encode(plugins).write(to: url, options: .atomic) }
    }
    /// The chain test (Test chain button and `--chaintest`): every check so far, and whether it runs.
    @Published var chainTestChecks: [ChainCheck] = []
    @Published var chainTesting = false
    @Published var chainTestStatus = "" { didSet { if !chainTestStatus.isEmpty { CrashWatch.shared.note("Chain test: " + chainTestStatus) } } }
    /// "VE22 Studio crashed while…": shown at the top of the window after a crash or freeze.
    @Published var crashNotice: String? { didSet { if crashNotice != nil, crashNotice != oldValue { fadeOut("crash", after: 10) { $0.crashNotice = nil } } } }

    /// Shows and shares what went wrong last time (crash, freeze, force-quit), and freezes from now on.
    func reportCrashes() {
        // Crashes of test runs (one launch per plug-in) are logged and shared, but the banner is
        // for this app's own problems.
        let found = CrashWatch.shared.found
        if !found.isEmpty {
            for r in found { record("Problem: " + r.summary + (r.frames.isEmpty ? "" : " at " + r.frames.prefix(3).joined(separator: " ← "))) }
            uploadResults("crash")
        }
        let own = found.filter { !$0.activity.hasPrefix("a test or another copy") }
        if let last = own.last {
            crashNotice = last.summary + (own.count > 1 ? " — and \(own.count - 1) more since last time" : "")
        }
        NotificationCenter.default.addObserver(forName: CrashWatch.problem, object: nil, queue: .main) { [weak self] note in
            guard let self = self, let r = note.object as? CrashRecord else { return }
            self.crashNotice = r.summary
            self.record("Problem: " + r.summary + (r.frames.isEmpty ? "" : " at " + r.frames.prefix(3).joined(separator: " ← ")))
            self.uploadResults("crash")
        }
    }
    var beforeChain: PluginChain?
    var afterChain: PluginChain?
    private var chainURL: URL { folder.appendingPathComponent("chain.json") }

    func scanPlugins() {
        guard !scanning else { return }
        scanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let (scanned, instruments) = AUScanner.withoutInstruments(AUScanner.linkTwins(AUScanner.scan() + VST3Scanner.scan()))
            let known = Dictionary(self.plugins.map { ($0.id, $0.protection) }, uniquingKeysWith: { a, _ in a })
            var found = scanned.map { p -> VE22Plugin in var p = p; p.protection = known[p.id] ?? nil; return p }
            _ = PluginLicenses.mark(&found)
            DispatchQueue.main.async {
                let added = found.filter { p in !self.plugins.contains { $0.id == p.id } }.count
                self.plugins = found.sorted { ($0.vendor.lowercased(), $0.name.lowercased()) < ($1.vendor.lowercased(), $1.name.lowercased()) }
                self.scanning = false
                try? JSONEncoder().encode(self.plugins).write(to: self.folder.appendingPathComponent("plugins.json"), options: .atomic)
                let au = found.filter { $0.format == .au }.count
                self.chainStatus = "Library: \(au) Audio Unit and \(found.count - au) VST3 plug-ins" + (added > 0 ? " (\(added) new)." : ".")
                    + (instruments.isEmpty ? "" : " Left out \(instruments.count) instrument\(instruments.count == 1 ? "" : "s") (\(instruments.map { $0.name }.joined(separator: ", "))) — they make sound from MIDI and can't process your voice.")
                self.linkChainItems()
                self.persistChain()
            }
        }
    }

    func addToChain(_ plugin: VE22Plugin, _ position: VE22ChainItem.Position) {
        let item = VE22ChainItem(plugin: plugin, position: position)
        chain.append(item)
        chainChanged()
        openAdded([item.id])
    }

    /// A plug-in just added to the chain opens its window straight away (Dec 5), once the live chain has taken it
    /// in (opening it first would have its view rebuilt a moment later). Not in test runs.
    func openAdded(_ ids: [UUID]) {
        // On the Pedalboard a new plug-in already shows as a pedal: a second window of it made a broken duplicate (Dec 5).
        guard !Self.silentTests, !ids.isEmpty, !Pedalboard.shared.isOpen else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + (audioRunning ? 1.5 : 0.3)) { [weak self] in
            for id in ids { self?.openPlugin(id) }
        }
    }

    func removeFromChain(_ id: UUID) {
        PluginEditors.forget(id)
        chain.removeAll { $0.id == id }
        chainChanged()
    }

    func moveInChain(_ id: UUID, by offset: Int) {
        guard let i = chain.firstIndex(where: { $0.id == id }) else { return }
        let position = chain[i].position
        let same = chain.indices.filter { chain[$0].position == position }
        guard let k = same.firstIndex(of: i), same.indices.contains(k + offset) else { return }
        chain.swapAt(i, same[k + offset])
        chainChanged()
    }

    func setBypass(_ id: UUID, _ bypassed: Bool) {
        guard let i = chain.firstIndex(where: { $0.id == id }) else { return }
        chain[i].bypassed = bypassed
        if let slot = beforeChain?.slot(for: id) ?? afterChain?.slot(for: id) {
            slot.bypassed = bypassed
            slot.bypassReason = nil
        }
        beforeChain?.updateCompensation(); afterChain?.updateCompensation()
        persistChain()
    }

    /// Every plug-in on one board, in chain order, with the VE-22 where it sits (the Pedalboard window).
    func openAllPlugins() {
        Pedalboard.shared.open(self)
    }

    /// The older "Show all": each plug-in's own window, tiled across the screen.
    func tileAllPluginWindows() {
        let byID = Dictionary(uniqueKeysWithValues: chain.map { ($0.id.uuidString, $0) })
        var items: [VE22ChainItem] = [], pedalAt: Int?
        for cell in chainLayout {
            if cell == Self.pedalCell { pedalAt = items.count } else if let item = byID[cell] { items.append(item) }
        }
        for item in chain where !items.contains(where: { $0.id == item.id }) { items.append(item) }
        guard !items.isEmpty else { chainStatus = "No plug-ins in the chain yet."; return }
        var units: [UUID: AUAudioUnit] = [:]
        for item in items { if let slot = beforeChain?.slot(for: item.id) ?? afterChain?.slot(for: item.id) { units[item.id] = slot.unit } }
        PluginWindows.showAll(items: items, units: units, pedalAt: pedalInChain ? pedalAt : nil) { [weak self] in self?.chainStatus = $0 }
    }

    /// Gets every chain plug-in's window ready ahead of time (see `PluginWindows.prepare`), so it opens at its
    /// final size. Not during Live or a recording: it briefly opens plug-in views in the background.
    func preparePluginWindows() {
        guard !Self.silentTests, !live.on, !recording.on else { return }
        PluginWindows.prepare(chain)
    }

    func openPlugin(_ id: UUID) {
        if let slot = beforeChain?.slot(for: id) ?? afterChain?.slot(for: id) { PluginWindows.show(slot); return }
        guard let item = chain.first(where: { $0.id == id }) else { return }
        PluginWindows.present(item) { [weak self] problem in self?.chainStatus = problem }
    }

    /// Chain items saved before their VST3 was linked to its Audio Unit pick up the link.
    func linkChainItems() {
        for i in chain.indices where AUScanner.description(chain[i].plugin) == nil {
            if let p = plugins.first(where: { $0.id == chain[i].plugin.id }), AUScanner.description(p) != nil { chain[i].plugin = p }
        }
    }

    /// Keeps each running plug-in's settings in the chain.
    func captureChainStates() {
        var states = PluginEditors.states()
        for chain in [beforeChain, afterChain].compactMap({ $0 }) { states.merge(chain.states()) { a, _ in a } }
        for i in chain.indices { if let s = states[chain[i].id] { chain[i].state = s } }
        persistChain()
    }

    /// Sample rates the current chains were built for (live changes rebuild at the same rates).
    private var chainRates: (Double, Double) = (0, 0)
    private var chainSwapBusy = false, chainSwapAgain = false

    private func chainChanged() {
        // Each plug-in gets the version that fits the signal reaching it (mono until a stereo effect).
        let (fitted, swapped) = fittedChain()
        if !swapped.isEmpty { chain = fitted; noteVersionSwaps(swapped) }
        persistChain()
        guard audioRunning else { return }
        // While the audio runs, a change in the rack goes in live: nothing stops, the plug-ins already
        // running keep running, and a new one joins at the next block once it has loaded.
        guard router.running, chainRates.0 > 0 else { captureChainStates(); stopAudio(); startAudio(); return }
        if chainSwapBusy { chainSwapAgain = true; return }
        chainSwapBusy = true
        chainStatus = ""
        buildChains(sourceRate: chainRates.0, afterRate: chainRates.1, live: true) { [self] in
            chainSwapBusy = false
            record("Chain changed live: \(chain.map { $0.plugin.name }.joined(separator: " → "))")
            if chainSwapAgain { chainSwapAgain = false; chainChanged() }
        }
    }

    func persistChain() {
        // Test runs never save the rack: they run while your app is open and would replace your chain
        // (a plug-in measurement run emptied chain.json on Dec 4 while monitoring).
        guard !Self.silentTests else { return }
        try? JSONEncoder().encode(chain).write(to: chainURL, options: .atomic)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.preparePluginWindows() }
    }
    /// Saves the rack's layout (not in test runs, like persistChain).
    func persistLayout(_ cells: [String]) {
        guard !Self.silentTests else { return }
        UserDefaults.standard.set(cells, forKey: "VE22ChainLayout")
    }

    func saveChainFile() {
        captureChainStates()
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Vocal chain.ve22chain"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let file = VE22ChainFile(name: url.deletingPathExtension().lastPathComponent, items: chain)
        do { try JSONEncoder().encode(file).write(to: url, options: .atomic); chainStatus = "Saved \(url.lastPathComponent)." }
        catch { chainStatus = "Couldn't save: \(error.localizedDescription)" }
    }

    func loadChainFile() {
        let panel = NSOpenPanel()
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(VE22ChainFile.self, from: data) else { return }
        PluginEditors.forgetAll()
        chain = file.items
        chainLayout = []
        fixLayout()
        chainStatus = "Loaded \(file.name)."
        chainChanged()
    }

    /// Loads the chain's plug-ins at the right sample rates, then calls back.
    /// `live`: the audio is running — keep the plug-ins already in it (reused, never restarted), load only
    /// new ones, then swap the new chains in at the next block; removed plug-ins stop afterwards.
    func buildChains(sourceRate: Double, afterRate: Double, monitoring: Bool = true, live: Bool = false, then: @escaping () -> Void) {
        chainRates = (sourceRate, afterRate)
        let oldBefore = beforeChain, oldAfter = afterChain
        var reuseBefore: [UUID: PluginChain.Slot] = [:], reuseAfter: [UUID: PluginChain.Slot] = [:]
        if live {
            // Same plug-in in the same place (and a matching sample rate): keep its running slot.
            for s in oldBefore?.slots ?? [] where oldBefore?.sampleRate == sourceRate { reuseBefore[s.item.id] = s }
            for s in oldAfter?.slots ?? [] where oldAfter?.sampleRate == afterRate { reuseAfter[s.item.id] = s }
        } else {
            oldBefore?.shutdown(); oldAfter?.shutdown()
            beforeChain = nil; afterChain = nil
        }
        let before = chain.filter { $0.position == .before }, after = chain.filter { $0.position == .after }
        // Reused slots follow the rack's bypass switches.
        for item in chain { (reuseBefore[item.id] ?? reuseAfter[item.id])?.bypassed = item.bypassed }
        // Same place and the same plug-in (a version switch, "(m)" → "(s)", loads the other one).
        reuseBefore = reuseBefore.filter { id, slot in before.contains { $0.id == id && $0.plugin.id == slot.item.plugin.id } }
        reuseAfter = reuseAfter.filter { id, slot in after.contains { $0.id == id && $0.plugin.id == slot.item.plugin.id } }
        PluginChain.make(before, sampleRate: sourceRate, reuse: reuseBefore) { first, problems1 in
            PluginChain.make(after, sampleRate: afterRate, reuse: reuseAfter) { second, problems2 in
                if live {
                    let kept = Set(((first?.slots ?? []) + (second?.slots ?? [])).map { $0.item.id })
                    if self.router.swapChains(before: first, after: second) {
                        // Plug-ins taken out stop once the audio has moved past them.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            oldBefore?.shutdown(keeping: kept); oldAfter?.shutdown(keeping: kept)
                        }
                    }
                }
                self.beforeChain = first
                self.afterChain = second
                var problems = problems1 + problems2
                // Live performance: the audience hears every effect, so nothing is ever bypassed for its
                // delay. A plug-in over 10 ms gets a warning (its tile turns orange) and a tip to use its
                // own low-latency setting; the delay is compensated so nothing jumps in time.
                if monitoring {
                    var slow: [String] = []
                    for c in [first, second].compactMap({ $0 }) {
                        for slot in c.slots where !slot.bypassed {
                            let ms = Double(slot.delayFrames(sampleRate: c.sampleRate)) / c.sampleRate * 1000
                            if ms > 10 { slow.append(String(format: "%@ %.0f ms", slot.item.plugin.name, ms)) }
                        }
                    }
                    if !slow.isEmpty {
                        problems.append("Late: " + slow.joined(separator: ", ") + " — use its low-latency setting to hear yourself sooner")
                    }
                }
                if !problems.isEmpty { self.chainStatus = problems.joined(separator: " • ") }
                then()
            }
        }
    }

    func startAudio() {
        CrashWatch.shared.note("Starting audio")
        waitingSetup = nil; waitingForDevices = []
        withMicrophoneAccess { [self] in
            guard let chosenSource = audioDevice(sourceUID), let chosenMonitor = audioDevice(monitorUID) else {
                audioStatus = "Choose an input and an output."
                return
            }
            guard audioMode != .pedal || pedalDevice != nil else {
                audioStatus = "The VE-22 isn't available as an audio device. Connect it by USB and set USB MODE to VENDOR."
                return
            }
            // Use the buffer that worked last time on this setup.
            let remembered = UserDefaults.standard.integer(forKey: "VE22Buffer:" + audioSetupKey)
            if remembered > 0 && remembered != bufferChoice { bufferChoice = remembered }
            // One sample rate everywhere, so nothing has to be converted.
            var wanted = sampleRateChoice > 0 ? sampleRateChoice
                : (audioMode == .pedal ? (pedalDevice?.sampleRate ?? chosenMonitor.sampleRate) : chosenMonitor.sampleRate)
            // Low Latency Mode prefers 48 kHz when every device in use can run at it.
            if lowLatencyMode && sampleRateChoice == 0,
               [chosenSource, chosenMonitor].allSatisfy({ AudioDevices.supports($0.id, rate: 48000) }) { wanted = 48000 }
            var inUse = [chosenSource, chosenMonitor]
            if audioMode == .pedal, let pedal = pedalDevice { inUse.append(pedal) }
            for d in inUse { AudioDevices.setRate(d.id, wanted) }
            refreshDevices()
            let source = audioDevice(sourceUID) ?? chosenSource
            let monitor = audioDevice(monitorUID) ?? chosenMonitor
            var processor: VE22Processor?
            if audioMode == .virtual {
                processor = VE22Processor(sampleRate: AudioRouter.sampleRate(of: source))
                processor?.update(.from(device))
            }
            virtualPedal = processor
            let sourceRate = AudioRouter.sampleRate(of: source)
            let afterRate = audioMode == .pedal ? AudioRouter.sampleRate(of: pedalDevice ?? source) : sourceRate
            buildChains(sourceRate: sourceRate, afterRate: afterRate) { [self] in
            let route = AudioRoute(source: source, sourceChannel: sourceChannel, pedal: pedalDevice ?? source,
                                   returnPair: returnPair, monitor: monitor, monitorPair: monitorPair, mode: audioMode, processor: processor,
                                   before: beforeChain, after: afterChain, bufferFrames: bufferChoice, adaptive: autoLatency,
                                   voice: voiceProcessingActive, voiceAutoLevel: micMode == .voice,
                                   stereo: stereoActive)
            do {
                repairInputVolume()
                if let id = audioDevice(sourceUID)?.id { AudioDevices.unmuteInput(id) }
                // 0.21.2 could push the input gain far down by itself; undo that once.
                if !UserDefaults.standard.bool(forKey: "VE22TrimReset2") {
                    UserDefaults.standard.set(true, forKey: "VE22TrimReset2")
                    if inputTrimDB < -6 { setInputTrim(0) }
                }
                router.inputGain = Float(pow(10, inputTrimDB / 20))
                applyRightTrim()
                router.feedbackProtection = feedbackProtection
                // The built-in mic hears headphones too (a howl at +6 dB input gain, Dec 4): cut ringing
                // pitches instead of muting whenever it's the input, whatever the output.
                router.notchFeedback = wantsFeedbackNotches
                router.loopGuard = wantsFeedbackNotches || outputIsBuiltInSpeakers
                loopStepsSeen = 0
                router.noiseSettings = noise
                router.noiseProfile = noiseStore.profiles[sourceUID]
                notchesSeen = 0
                feedbackMuted = false
                // A new start clears the mute: a feedback message left from before would say otherwise.
                if protectionNotice.hasPrefix("Feedback detected") { protectionNotice = "" }
                try router.start(route)
                audioRunning = true
                lastAudioStart = Date()
                outputOversTotal = 0; outputBrokenTotal = 0
                deviceWatch.watch(([source, monitor] + (audioMode == .pedal ? [pedalDevice].compactMap { $0 } : [])).map(\.id))
                chainTimer?.invalidate()
                chainTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.watchChain() }
                audioHealth = router.currentHealth()
                switch audioMode {
                case .pedal: audioStatus = "\(source.name) → VE-22 → \(monitor.name)"
                case .virtual: audioStatus = "\(source.name) → Virtual VE-22 → \(monitor.name)"
                case .direct: audioStatus = "\(source.name) → \(monitor.name), dry"
                }
                UserDefaults.standard.set(sourceUID, forKey: "VE22AudioSource")
                UserDefaults.standard.set(pedalUID, forKey: "VE22AudioPedal")
                UserDefaults.standard.set(monitorUID, forKey: "VE22AudioMonitor")
                if voiceProcessingActive { audioStatus += micMode == .voice ? " · Voice" : speakerModeActive ? " · speaker mode" : " · echo cancellation" }
                else if speakerModeActive { audioStatus += " · feedback notches" }
                if stereoActive { audioStatus += " · stereo" }
                if !voiceProcessingActive && !speakerModeActive && outputIsBuiltInSpeakers {
                    info("Use headphones to hear yourself. The built-in mic hears the speakers and can feed back — or switch the mic to Voice for talking.", key: "use headphones")
                }
            } catch {
                router.stop()
                audioRunning = false
                audioStatus = error.localizedDescription
            }
            }
        }
    }

    func stopAudio() {
        CrashWatch.shared.note("Stopping audio")
        chainTimer?.invalidate(); chainTimer = nil
        slotActivity = [:]; chainLive = ""; lastRenders = [:]
        if beforeChain != nil || afterChain != nil { captureChainStates() }
        router.stop()
        beforeChain?.shutdown(); afterChain?.shutdown()
        beforeChain = nil; afterChain = nil
        virtualPedal = nil
        audioRunning = false
        deviceWatch.watch([])
        outputStats = OutputStage.Stats(peak: 0, reductionDB: 0, overs: 0, broken: 0)
        sourceLevel = 0
        returnLevel = 0
        audioStatus = "Stopped"
    }

    func updateLevels() {
        guard audioRunning else { return }
        let (source, back) = router.levels()
        sourceLevel = max(source, sourceLevel * 0.7)
        returnLevel = max(back, returnLevel * 0.7)
        outLeftLevel = max(router.finish.left.take(), outLeftLevel * 0.7)
        outRightLevel = max(router.finish.right.take(), outRightLevel * 0.7)
        liveTick()
        healthTicks += 1
        if healthTicks % 5 == 0 {
            outWidthDB = router.finish.takeWidth()
            noteOutputStats()
            audioHealth = router.currentHealth()
            protect()
        }
        if healthTicks % 20 == 0 { findDelayFromSound() }
    }

    func setSampleRate(_ rate: Double) {
        sampleRateChoice = rate
        UserDefaults.standard.set(rate, forKey: "VE22SampleRate")
        restartAudioIfRunning()
    }

    func setBuffer(_ frames: Int) {
        bufferChoice = frames
        UserDefaults.standard.set(frames, forKey: "VE22BufferFrames")
        UserDefaults.standard.set(frames, forKey: "VE22Buffer:" + audioSetupKey)
        restartAudioIfRunning()
    }

    func setAutoLatency(_ on: Bool) {
        autoLatency = on
        UserDefaults.standard.set(on, forKey: "VE22AutoLatency")
        restartAudioIfRunning()
    }

    func setLowLatencyMode(_ on: Bool) {
        lowLatencyMode = on
        UserDefaults.standard.set(on, forKey: "VE22LowLatency")
        restartAudioIfRunning()
    }

    func setProtection(gain: Bool? = nil, feedback: Bool? = nil, cpu: Bool? = nil) {
        if let gain = gain { autoGain = gain; UserDefaults.standard.set(gain, forKey: "VE22AutoGain") }
        if let feedback = feedback {
            feedbackProtection = feedback
            UserDefaults.standard.set(feedback, forKey: "VE22FeedbackGuard")
            router.feedbackProtection = feedback
            router.feedback.enabled = feedback
        }
        if let cpu = cpu { cpuGuard = cpu; UserDefaults.standard.set(cpu, forKey: "VE22CPUGuard") }
    }

    func setInputTrim(_ db: Double) {
        inputTrimDB = max(-24, min(12, db))
        UserDefaults.standard.set(inputTrimDB, forKey: "VE22InputTrim")
        router.inputGain = Float(pow(10, inputTrimDB / 20))
    }

    func unmuteFeedback() {
        router.feedback.unmute()
        feedbackMuted = false
        protectionNotice = ""
    }

    func notice(_ text: String) {
        protectionNotice = text
        lastNotice = Date()
        record("Protection: " + text)
    }

    /// A passing note, not a problem: shown once per launch and gone after 8 s. Warnings (clipping,
    /// feedback mute, mic permission) use `notice` and stay until they're dealt with.
    private var infoShown: Set<String> = []
    func info(_ text: String, key: String? = nil) {
        let k = key ?? text
        record("Note: " + text)
        guard !infoShown.contains(k) else { return }
        infoShown.insert(k)
        protectionNotice = text
        lastNotice = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            if self?.protectionNotice == text { self?.protectionNotice = "" }
        }
    }

    /// Watches the processing load, the mic level and the output twice a
    /// second, and steps in before the audio breaks up, clips or howls.
    private func protect() {
        let h = audioHealth
        // Processing load: the Mac is running out of time for each audio cycle.
        if h.dspPeak > 0.9 || h.dspLoad > 0.7 { overloadStreak += 1 } else { overloadStreak = 0 }
        if overloadStreak >= 3 {
            overloadStreak = 0
            relieveProcessing(h)
        }
        // Mic gain: clipping happens before the app, so turn the input down.
        let (peak, clipped) = router.inputWatch.take()
        // Digital silence for 3 seconds: macOS is withholding the microphone.
        if audioRunning && peak == 0 { silentChecks += 1 } else { silentChecks = 0 }
        if silentChecks == 6 && !micSilenced {
            micGaveSilence()
        } else if peak > 0 && (micSilenced || audioCheck.contains("recorded silence")) {
            // Sound is coming in: the mic warnings are out of date.
            micSilenced = false
            if protectionNotice.hasPrefix("The Mac is giving") || protectionNotice.contains("Microphone") { protectionNotice = "" }
            if audioCheck.contains("recorded silence") { audioCheck = "" }
        }
        // A few flat-topped samples is a real clip; a single one is usually a tap or pop.
        micClipping = clipped >= 4
        if peak > 1 { noteOverRange(peak) }
        if micClipping { lastClip = Date() }
        else if protectionNotice.hasPrefix("Your mic") && Date().timeIntervalSince(lastClip) > 6 { protectionNotice = "" }
        if micClipping && Date().timeIntervalSince(lastNotice) > 3 {
            if autoGain, let id = audioDevice(sourceUID)?.id, let volume = AudioDevices.inputVolume(id),
               volume > Self.lowestAutoVolume + 0.01, Date().timeIntervalSince(lastVolumeChange) > 8 {
                // One step down at a time, never below a usable level, and remember where it was.
                rememberInputVolume(id, volume)
                let wanted = max(Self.lowestAutoVolume, volume * 0.8)
                if AudioDevices.setInputVolume(id, wanted) {
                    lastVolumeChange = Date()
                    notice(String(format: "Your mic was clipping, so the Mac's input level went from %.0f%% to %.0f%%. If it still clips, turn down the gain on your mic or interface.", volume * 100, wanted * 100))
                }
            } else if autoGain && macLevelAvailable && Date().timeIntervalSince(lastVolumeChange) <= 8 {
                // Just turned the Mac's level down: give it a moment before saying more.
            } else if let source = audioDevice(sourceUID), AudioDevices.isBuiltIn(source.id) {
                // The built-in mic has no gain knob: the Mac's level is the control, then the app's input gain.
                let volume = AudioDevices.inputVolume(source.id) ?? 0
                if autoGain && inputTrimDB > -12 {
                    setInputTrim(max(-12, inputTrimDB - 3))
                    notice(String(format: "Your mic is still clipping with the Mac's input level at its lowest (%.0f%%), so Input gain went to %+.0f dB. Sing a little further from the Mac for the cleanest sound.", volume * 100, inputTrimDB))
                } else if autoGain {
                    notice("Your mic is clipping even at the lowest levels. Sing a little further from the Mac — loud sounds this close can't be turned down any more.")
                } else {
                    notice("Your mic is clipping. Turn on \"Automatically adjust mic level\", lower Input gain, or sing a little further from the Mac.")
                }
            } else if autoGain && !macLevelAvailable && Self.trimFor(peak: peak) < inputTrimDB - 1 {
                let target = Self.trimFor(peak: peak)
                // The device has no level the Mac can set: move the app's input gain so the
                // loudest peaks sit around −12 dB going into the effects. Worked out from the
                // peak itself, so it settles at one value instead of creeping down.
                setInputTrim(target)
                notice(String(format: "Your mic is too hot (peaks at %+.0f dB) and its level can't be changed from the Mac, so Input gain went to %+.1f dB. Turn the mic or interface gain down too for the cleanest sound.",
                              20 * log10(Double(max(peak, 0.0001))), inputTrimDB))
            } else {
                notice("Your mic is clipping (peaks at \(peak >= 0.999 ? "0" : String(format: "%.0f", 20 * log10(Double(max(peak, 0.0001))))) dB). Turn down the gain knob on your interface or mic — clipping can't be undone after it happens.")
            }
        }
        // Feedback: the guard has already muted the output on the audio thread.
        if router.feedback.muted && !feedbackMuted {
            feedbackMuted = true
            notice("Feedback detected — the output is muted to protect your ears and speakers. Use headphones or turn the speakers down, then unmute.")
        }
    }

    /// Loudest mic sample above 0 dBFS this run, if any (for the mic report).
    private(set) var overRangePeak: Float = 0
    private var overRangeLogged = Date.distantPast

    /// A mic sample above 0 dBFS is never right: logged as a bug with what was
    /// going on (feedback through the speakers can push floating-point audio there).
    private func noteOverRange(_ peak: Float) {
        overRangePeak = max(overRangePeak, peak)
        guard Date().timeIntervalSince(overRangeLogged) > 10 else { return }
        overRangeLogged = Date()
        let out = audioDevice(monitorUID)
        record(String(format: "Bug: mic samples above 0 dBFS (peak %+.1f dB) from %@, Mac input level %@, input gain %+.1f dB, output %@%@, %@ mode, feedback mute %@.",
                      20 * log10(Double(peak)), audioDevice(sourceUID)?.name ?? "?",
                      audioDevice(sourceUID).flatMap { AudioDevices.inputVolume($0.id) }.map { String(format: "%.0f%%", $0 * 100) } ?? "n/a",
                      inputTrimDB, out?.name ?? "?", outputIsBuiltInSpeakers ? " (built-in speakers: the mic hears them)" : "",
                      micMode.rawValue, router.feedback.muted ? "on" : "off"))
    }

    /// Whether the Mac can change this mic's level itself (then the app's own gain stays put).
    var macLevelAvailable: Bool {
        guard let id = audioDevice(sourceUID)?.id else { return false }
        return AudioDevices.inputVolume(id) != nil
    }

    /// Input gain that puts a raw peak at about −12 dB, in half-dB steps, never above 0 dB.
    static func trimFor(peak: Float) -> Double {
        let peakDB = 20 * log10(Double(max(peak, 0.0001)))
        return max(-24, min(0, ((-12 - peakDB) * 2).rounded() / 2))
    }

    private func relieveProcessing(_ h: AudioHealth) {
        let percent = Int(max(h.dspPeak, h.dspLoad) * 100)
        guard cpuGuard else {
            if Date().timeIntervalSince(lastNotice) > 5 { notice("The Mac is close to its limit (\(percent)% of each audio cycle). Raise the buffer or bypass a plug-in to avoid dropouts.") }
            return
        }
        if bufferChoice < 512 {
            info("The Mac was close to its limit (\(percent)%), so the buffer went up to \(bufferChoice * 2) frames to keep the audio running.")
            setBuffer(bufferChoice * 2)
            return
        }
        let slots = (beforeChain?.slots ?? []) + (afterChain?.slots ?? [])
        if let heaviest = slots.filter({ !$0.bypassed }).max(by: { $0.cost < $1.cost }), heaviest.cost > 0.15 {
            setBypass(heaviest.item.id, true)
            heaviest.bypassReason = String(format: "Bypassed by CPU protection (%.0f%% of each cycle)", heaviest.cost * 100)
            notice(String(format: "%@ was using %.0f%% of each audio cycle, so it's bypassed to keep the audio running. Turn it back on with its power button.", heaviest.item.plugin.name, heaviest.cost * 100))
        } else if Date().timeIntervalSince(lastNotice) > 5 {
            notice("The Mac is close to its limit (\(percent)%). Close other apps or raise the buffer to avoid dropouts.")
        }
    }

    private func restartAudioIfRunning() {
        guard audioRunning else { return }
        stopAudio()
        startAudio()
    }

    /// Share of each audio cycle used for processing, like a plug-in host's CPU meter.
    var cpuText: String { audioRunning ? "CPU \(Int((audioHealth.dspLoad * 100).rounded()))%" + (stereoActive ? " · stereo" : "") : "CPU –" }

    /// The delay you hear, in milliseconds, for the Play page.
    var latencySummary: String {
        guard audioRunning else { return "" }
        let h = audioHealth
        var text = String(format: "≈ %.1f ms", h.total * 1000)
        if h.underruns > 0 { text += " • \(h.underruns) dropout\(h.underruns == 1 ? "" : "s")" }
        return text
    }

    /// Finds the delay from your voice: the same sound at the mic and at the
    /// output (and coming back from the pedal), lined up. Readings shorter
    /// than the buffers and plug-ins allow, or far longer than expected, are
    /// thrown away (a built-in mic hearing the speakers can fool it).
    private func findDelayFromSound() {
        guard !findingDelay, let inLog = router.inLog, let outLog = router.outLog else { return }
        let a = inLog.snapshot(), b = outLog.snapshot(), back = router.backLog?.snapshot()
        let h = router.currentHealth()
        let shortest = Double(h.bufferFrames * 2) / max(1, h.sampleRate) + h.plugins
        let longest = h.total + 0.03
        findingDelay = true
        DispatchQueue.global(qos: .utility).async {
            var total = EnvelopeLog.delay(from: a, to: b)
            if let t = total, t.seconds < shortest * 0.8 || t.seconds > longest || t.match < 0.5 { total = nil }
            let trip = back.flatMap { EnvelopeLog.delay(from: a, to: $0) }
            DispatchQueue.main.async { [self] in
                findingDelay = false
                guard audioRunning else { return }
                router.apply(measured: total?.seconds, pedalRoundTrip: trip?.seconds, adjust: autoLatency)
                if checking, let t = total { checkReadings.append(t.seconds) }
            }
        }
    }

    // MARK: Audio check

    @Published var checking = false
    @Published var audioChecks: [AudioCheckRecord] = {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio/latency-checks.json")
        return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([AudioCheckRecord].self, from: $0) } ?? []
    }()
    private var checkReadings: [Double] = []
    private var checkStarted = Date()
    private var checkStartedAudio = false
    /// False while the start chime plays, true once the check is listening.
    @Published var checkListening = false
    /// Seconds left in the check, for the big countdown.
    @Published var checkSecondsLeft = 6
    private var checkUnderrunsAtStart = 0

    /// Identifies the mic, output and mode, so results are kept per setup.
    var audioSetupKey: String { "\(sourceUID)|\(monitorUID)|\(audioMode.rawValue)" }

    /// The last check for the current setup, so you don't have to test again.
    var lastCheck: AudioCheckRecord? { audioChecks.last { $0.setup == audioSetupKey } }

    /// Listens until the delay has been measured the same way three times
    /// (or 15 seconds pass), then stops by itself, saves and shares the result.
    func checkAudio() {
        guard !checking else { return }
        checking = true
        checkListening = false
        checkSecondsLeft = 6
        audioCheck = "Get ready — listening starts after the chime."
        // The start chime dies away before listening begins, so it's never taken for your voice.
        chime(Self.startChime) { [self] in
            guard checking else { return }
            checkStartedAudio = !audioRunning
            if !audioRunning { startAudio() }
            checkReadings = []
            checkStarted = Date()
            checkUnderrunsAtStart = router.currentHealth().underruns
            router.inputWatch.resetSession()
            checkListening = true
            audioCheck = "Listening… talk, sing or clap into the mic. Finishing by itself in 6 s."
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in checkStep() }
        }
    }

    // MARK: Test chimes

    /// Played when an audio test starts listening ("talk now") and when it stops.
    static let startChime = "Tink"
    static let doneChime = "Glass"
    private var chimeSound: NSSound?

    /// Plays a system sound straight to the Mac's output (so it's heard even with
    /// input monitoring off) and calls `then` once it has died away.
    /// Automated runs from the command line make no sound at all (no chimes, monitored output,
    /// ringtone or playback; the click goes round inside the app). `--with-sound` opts back in.
    static let silentTests: Bool = {
        let args = CommandLine.arguments
        let testFlags = ["--selftest", "--checklist", "--chaintest", "--plugintest", "--plugintest-all", "--plugintest-one",
                         "--plugintest-chain", "--plugintest-list", "--sizecheck-list", "--sizecheck-one", "--freezetest", "--hovertest", "--settingstimetest", "--plugwintest", "--boardtest", "--dawsendtest", "--auxtest", "--feedbacktest", "--noisetest", "--outputtest", "--livetest"]
        return testFlags.contains(where: args.contains) && !args.contains("--with-sound")
    }()

    func chime(_ name: String, then: (() -> Void)? = nil) {
        if Self.silentTests {
            if let then = then { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { then() } }
            return
        }
        let sound = NSSound(named: NSSound.Name(name))
        chimeSound = sound
        sound?.play()
        guard let then = then else { return }
        // The sound's length plus a moment for the room to go quiet again.
        DispatchQueue.main.asyncAfter(deadline: .now() + (sound?.duration ?? 0) + 0.3) { then() }
    }

    private func checkStep() {
        guard checking else { return }
        guard audioRunning else {
            if Date().timeIntervalSince(checkStarted) > 4 { finishCheck(note: "Audio didn't start: \(audioStatus)") }
            else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in checkStep() } }
            return
        }
        findDelayFromSound()
        let elapsed = Date().timeIntervalSince(checkStarted)
        let recent = checkReadings.suffix(2)
        let steady = recent.count == 2 && (recent.max()! - recent.min()!) < 0.004
        // Done as soon as two readings agree, and never longer than 6 seconds:
        // the delay estimate and the dropout count don't need your voice at all.
        if (steady && elapsed > 2) || elapsed >= 6 {
            finishCheck(note: nil)
        } else {
            let left = max(1, Int((6 - elapsed).rounded(.up)))
            checkSecondsLeft = left
            audioCheck = checkReadings.isEmpty
                ? "Listening… talk, sing or clap into the mic. Finishing by itself in \(left) s."
                : "Got a reading — confirming… finishing by itself in \(left) s."
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in checkStep() }
        }
    }

    /// After a check: sets the mic level so your loudest peaks land around
    /// −12 dB — loud enough, with room before clipping. Uses the Mac's input
    /// level when the device has one, otherwise the app's input gain.
    private func setGainFromCheck() -> String? {
        setMicLevel(peak: Double(router.inputWatch.sessionPeak))
    }

    /// Sets the mic level from a measured peak (linear, 1 = 0 dBFS).
    private func setMicLevel(peak: Double) -> String? {
        guard autoGain else {
            return peak > 0.003 ? String(format: "Mic peaked at %.0f dB. Automatic mic level is off, so your levels were left as they are.", 20 * log10(peak)) : nil
        }
        guard peak > 0.003 else { return "Didn't hear enough from the mic to set its level — make some sound during the check." }
        let peakDB = 20 * log10(peak)
        let change = -9 - peakDB
        // An earlier hot reading turned the app's gain down; with peaks under 0 dB the
        // Mac's level takes over again, or the voice would reach the effects far too quiet.
        var trimNote = ""
        if peakDB <= 0 && inputTrimDB < -0.5 && macLevelAvailable {
            setInputTrim(0)
            trimNote = " Input gain is back at 0 dB."
        }
        guard abs(change) >= 3 || (AudioDevices.inputVolume(audioDevice(sourceUID)?.id ?? 0) == nil && abs(change - inputTrimDB) >= 3) else {
            return String(format: "Mic level is good: peaks at %.0f dB.", peakDB) + trimNote
        }
        if peakDB > 0 { noteOverRange(Float(peak)) }
        if let id = audioDevice(sourceUID)?.id, let volume = AudioDevices.inputVolume(id) {
            let wanted = Float(max(Double(Self.lowestAutoVolume), min(1, Double(volume) * pow(10, change / 20))))
            rememberInputVolume(id, volume)
            if abs(wanted - volume) > 0.01, AudioDevices.setInputVolume(id, wanted) {
                let note = String(format: "Mic peaked at %.0f dB, so the Mac's input level went %@ to %.0f%% (aiming for about −9 dB).",
                                  peakDB, wanted < volume ? "down" : "up", wanted * 100)
                if change > 0 && wanted >= 0.999 { return note + trimNote + " It's at the maximum — turn up the gain on the mic or interface for more." }
                return note + trimNote
            }
        }
        if macLevelAvailable {
            return peakDB > -1
                ? String(format: "Mic peaked at %.0f dB and the Mac's level is already as low as the app will set it (35%%). Turn it down in System Settings › Sound if it still clips.", peakDB)
                : String(format: "Mic level is good: peaks at %.0f dB.", peakDB) + trimNote
        }
        // No level the Mac can set: use the app's own gain (it can make quiet mics louder,
        // and give the effects headroom, but can't undo a clip in the mic or interface).
        // The meter reads before the app's gain, so the gain that puts the peaks at −12 dB is `change` itself.
        let trim = max(-12, min(12, change))
        setInputTrim((trim * 2).rounded() / 2)
        var note = String(format: "Mic peaked at %.0f dB, so the app's input gain is now %+.1f dB.", peakDB, inputTrimDB)
        if peakDB > -1 { note += " It also clipped — turn the gain down on the mic or interface." }
        return note
    }

    /// Ends the check now. Called by itself when there's enough, or from Stop.
    func finishCheck(note: String? = nil) {
        guard checking else { return }
        checking = false
        guard checkListening else {
            // Stopped while the start chime played: nothing was recorded.
            audioCheck = "Check stopped before it started listening."
            return
        }
        checkListening = false
        defer { chime(Self.doneChime) }
        let h = router.currentHealth()
        audioHealth = h
        let sorted = checkReadings.sorted()
        let measured = sorted.isEmpty ? nil : sorted[sorted.count / 2]
        let dropouts = max(0, h.underruns - checkUnderrunsAtStart)
        var entry = AudioCheckRecord(setup: audioSetupKey, input: audioDevice(sourceUID)?.name ?? "", output: audioDevice(monitorUID)?.name ?? "",
                                      mode: audioMode.rawValue, sampleRate: h.sampleRate, buffer: bufferChoice, sameDevice: h.sameDevice,
                                      bluetooth: h.bluetooth, converting: h.converting, estimateMs: h.total * 1000,
                                      measuredMs: measured.map { $0 * 1000 }, pedalRoundTripMs: h.pedalRoundTrip.map { $0 * 1000 },
                                      dropouts: dropouts, seconds: Date().timeIntervalSince(checkStarted),
                                      plugins: Dictionary(h.pluginDelays.map { ($0.name, $0.seconds * 1000) }, uniquingKeysWith: { a, _ in a }))
        // Dropouts with automatic adjustment on: use a bigger buffer next time.
        if dropouts > 0 && autoLatency && bufferChoice < 1024 {
            entry.advice = "Buffer raised to \(bufferChoice * 2) frames for this setup."
            setBuffer(bufferChoice * 2)
        }
        UserDefaults.standard.set(bufferChoice, forKey: "VE22Buffer:" + audioSetupKey)
        if let gainNote = setGainFromCheck() { entry.advice = [entry.advice, gainNote].compactMap { $0 }.joined(separator: " ") }
        if let note = note { entry.advice = [entry.advice, note].compactMap { $0 }.joined(separator: " ") }
        audioChecks.append(entry)
        if audioChecks.count > 200 { audioChecks.removeFirst(audioChecks.count - 200) }
        try? JSONEncoder().encode(audioChecks).write(to: folder.appendingPathComponent("latency-checks.json"), options: .atomic)
        audioCheck = entry.report
        record("Audio check: " + entry.report.replacingOccurrences(of: "\n", with: " "))
        uploadResults("latency")
        // The check is done: stop the audio, as asked.
        stopAudio()
        audioCheck += "\nInput monitoring is off again. Turn it on to hear yourself."
    }

    /// What the mic recorded during the last click test, for the little picture on the Audio page.
    @Published var lastClickWave: [Float] = []
    /// Where the beep was found in it (0–1), if it was.
    @Published var lastClickMarker: Double?

    /// Peak level in `points` equal slices, for drawing a recording.
    static func envelope(_ x: [Float], points: Int) -> [Float] {
        guard !x.isEmpty else { return [] }
        let step = max(1, x.count / points)
        return stride(from: 0, to: x.count, by: step).map { i in
            x[i..<min(x.count, i + step)].reduce(0) { max($0, abs($1)) }
        }
    }

    /// A 15 ms, 1.5 kHz tone burst with soft edges: loud enough for laptop speakers.
    static func toneBurst(sampleRate: Double) -> [Float] {
        let n = Int(sampleRate * 0.015)
        return (0..<n).map { i in
            let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1))
            return Float(0.9 * window * sin(2 * Double.pi * 1500 * Double(i) / sampleRate))
        }
    }

    /// Where the tone burst starts in a live recording (index), by matching its shape.
    static func findBurstIndex(in recording: [Float], sampleRate: Double) -> Int? {
        let burst = toneBurst(sampleRate: sampleRate)
        guard recording.count > burst.count * 2 else { return nil }
        let energy = burst.reduce(0) { $0 + $1 * $1 }
        var scores = [Float](repeating: 0, count: recording.count - burst.count)
        for k in 0..<scores.count {
            var dot: Float = 0, power: Float = 0
            var i = 0
            while i < burst.count {
                let x = recording[k + i]
                dot += x * burst[i]
                power += x * x
                i += 1
            }
            scores[k] = power > 1e-9 ? abs(dot) / (energy * power).squareRoot() : 0
        }
        guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }) else { return nil }
        let sorted = scores.sorted()
        guard scores[best] > 0.3, scores[best] > sorted[sorted.count / 2] * 4 else { return nil }
        return best
    }

    /// Finds the tone burst in a recording by matching its shape. Returns the
    /// delay in seconds from when it was sent, or nil if it clearly isn't there.
    static func findBurst(in recording: [Float], sampleRate: Double) -> Double? {
        let burst = toneBurst(sampleRate: sampleRate)
        let sent = Int(sampleRate * VE22Analysis.clickAt)
        let maxLag = min(recording.count - burst.count, sent + Int(sampleRate * 0.5))
        guard maxLag > sent else { return nil }
        var scores = [Float](repeating: 0, count: maxLag - sent)
        let energy = burst.reduce(0) { $0 + $1 * $1 }
        for k in 0..<scores.count {
            let start = sent + k
            var dot: Float = 0, power: Float = 0
            var i = 0
            while i < burst.count {
                let x = recording[start + i]
                dot += x * burst[i]
                power += x * x
                i += 1
            }
            scores[k] = power > 0 ? abs(dot) / (energy * power).squareRoot() : 0
        }
        guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }) else { return nil }
        let sorted = scores.sorted()
        let typical = sorted[sorted.count / 2]
        // The match must stand well clear of everything else.
        guard scores[best] > 0.3, scores[best] > typical * 4 else { return nil }
        return Double(best) / sampleRate
    }

    /// Times a click from the output back into the input: through the VE-22
    /// in Hardware mode, from the speakers into the mic otherwise.
    func clickTest() {
        guard !measuring else { return }
        if audioMode == .pedal {
            measuring = true
            audioCheck = "Get ready — the click goes out after the chime."
            chime(Self.startChime) { [self] in
                measuring = false
                measure(.reference, parameter: nil, setting: "latency click test")
                audioCheck = "Sending a click through the VE-22 — the round trip shows in the results."
                chimeWhenDone { !self.measuring }
            }
            return
        }
        guard let out = audioDevice(monitorUID), let input = audioDevice(sourceUID) else { audioCheck = "Choose an input and an output."; return }
        if micMode == .voice {
            audioCheck = "The click test needs the mic in Performance mode — Voice's echo cancellation removes the beep it listens for."
            return
        }
        measuring = true
        audioCheck = "Get ready — keep the room quiet. The beep plays after the chime."
        // The start chime dies away before the mic starts listening for the beep.
        chime(Self.startChime) { [self] in
        // Uses the same live audio path you listen through, so what it measures is what you hear.
        let startedHere = !audioRunning
        if startedHere { startAudio() }
        audioCheck = "Playing a short beep from \(out.name) into \(input.name)…"
        DispatchQueue.main.asyncAfter(deadline: .now() + (startedHere ? 1.0 : 0.2)) { [self] in
            guard audioRunning, let loop = router.loopTest else {
                measuring = false
                audioCheck = "Click test: audio didn't start — \(audioStatus)"
                chime(Self.doneChime)
                return
            }
            if Self.silentTests {
                // Silent: the beep goes round inside the app (input → plug-ins → output), and the
                // hardware part is what macOS reports for the devices.
                loop.start(Studio.toneBurst(sampleRate: loop.sampleRate), internalLoop: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [self] in
                    let recording = loop.take()
                    measuring = false
                    lastClickWave = Studio.envelope(recording, points: 240)
                    let rate = loop.sampleRate
                    if let k = Studio.findBurstIndex(in: recording, sampleRate: rate), loop.injectedAt > 0, loop.recordStart > 0 {
                        lastClickMarker = Double(k) / Double(max(1, recording.count))
                        let inside = Double(AudioConvertHostTimeToNanos(loop.recordStart)) / 1e9 + Double(k) / rate
                            - Double(AudioConvertHostTimeToNanos(loop.injectedAt)) / 1e9
                        let hardware = audioHealth.hardware
                        audioCheck = String(format: "Click test (silent, inside the app): %.1f ms from the input through the plug-ins to the output, plus %.1f ms the devices report — %.1f ms in all.",
                                            max(0, inside) * 1000, hardware * 1000, (max(0, inside) + hardware) * 1000)
                    } else {
                        audioCheck = "Click test (silent): the beep didn't come round inside the app — the audio path isn't passing it."
                    }
                    if startedHere { stopAudio() }
                }
                return
            }
            loop.start(Studio.toneBurst(sampleRate: loop.sampleRate))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [self] in
                let recording = loop.take()
                measuring = false
                chime(Self.doneChime)
                lastClickWave = Studio.envelope(recording, points: 240)
                lastClickMarker = nil
                let heard = recording.map { abs($0) }.max() ?? 0
                var found: Double?
                if loop.playedAt > 0, loop.recordStart > 0, let k = Studio.findBurstIndex(in: recording, sampleRate: loop.sampleRate) {
                    lastClickMarker = recording.isEmpty ? nil : Double(k) / Double(recording.count)
                    let heardAt = Double(AudioConvertHostTimeToNanos(loop.recordStart)) / 1e9 + Double(k) / loop.sampleRate
                    let playedAt = Double(AudioConvertHostTimeToNanos(loop.playedAt)) / 1e9
                    let outputDelay = Double(AudioDevices.latencyFrames(out.id, input: false)) / max(1, loop.sampleRate)
                    found = max(0, heardAt - playedAt + outputDelay)
                }
                if let l = found {
                    audioCheck = String(format: "Click test: %.1f ms from %@ back into %@. This includes the air between speaker and mic (about 3 ms per metre).",
                                        l * 1000, out.name, input.name)
                    var r = AudioCheckRecord(setup: audioSetupKey, input: input.name, output: out.name, mode: "click test",
                                             sampleRate: loop.sampleRate, buffer: bufferChoice, sameDevice: input.id == out.id,
                                             bluetooth: false, converting: false, estimateMs: audioHealth.total * 1000,
                                             measuredMs: nil, pedalRoundTripMs: nil, dropouts: 0, seconds: 1.2, plugins: [:])
                    r.clickMs = l * 1000
                    audioChecks.append(r)
                    try? JSONEncoder().encode(audioChecks).write(to: folder.appendingPathComponent("latency-checks.json"), options: .atomic)
                    uploadResults("latency")
                } else if recording.isEmpty || heard < 0.0005 {
                    audioCheck = "Click test: the mic recorded silence — macOS isn't passing the mic to the app (see the message above)."
                    micGaveSilence()
                } else {
                    audioCheck = String(format: "Click test: the mic heard sound (peak %.0f dB) but not the beep. Turn the speakers up and keep the room quiet (headphones won't reach the mic), or connect the output to the input with a cable.",
                                        20 * log10(Double(heard)))
                }
                if startedHere { stopAudio() }
            }
        }
        }
    }

    /// Plays the done chime once `finished` turns true (checked twice a second, for up to a minute).
    private func chimeWhenDone(_ finished: @escaping () -> Bool, waited: Double = 0) {
        if finished() || waited > 60 { chime(Self.doneChime); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in chimeWhenDone(finished, waited: waited + 0.5) }
    }

    var latestReference: VE22Measurement? { measurements.last { $0.kind == .reference && !$0.failed } }

    func measure(_ kind: VE22Measurement.Kind, parameter: String?, setting: String) {
        guard !measuring else { return }
        guard let pedal = pedalDevice else {
            audioStatus = "The VE-22 isn't available as an audio device. Connect it by USB and set USB MODE to VENDOR."
            return
        }
        withMicrophoneAccess { [self] in
            let wasRunning = audioRunning
            if wasRunning { stopAudio() }
            do {
                let run = try AudioMeasurementRun(pedal: pedal, returnPair: returnPair) { VE22Measurement.signal(kind, sampleRate: $0) }
                measurementRun = run
                measuring = true
                audioStatus = "Measuring \(kind.rawValue.lowercased())…"
                try run.start()
                let reference = latestReference?.response
                DispatchQueue.main.asyncAfter(deadline: .now() + run.duration + 0.2) { [self] in
                    let recording = run.finish()
                    let rate = run.sampleRate
                    measurementRun = nil
                    DispatchQueue.global(qos: .userInitiated).async {
                        let result = VE22Measurement.analyze(kind, recording: recording, sampleRate: rate, reference: reference,
                                                             parameter: parameter, setting: setting)
                        DispatchQueue.main.async { [self] in
                            measurements.append(result)
                            persistMeasurements()
                            measuring = false
                            audioStatus = result.summary
                            record("Measured \(kind.rawValue): \(result.summary)")
                            uploadResults("measurement")
                            if wasRunning { startAudio() }
                        }
                    }
                }
            } catch {
                measurementRun = nil
                measuring = false
                audioStatus = error.localizedDescription
            }
        }
    }

    func deleteMeasurement(_ id: UUID) {
        measurements.removeAll { $0.id == id }
        persistMeasurements()
    }

    private func persistMeasurements() {
        do { try JSONEncoder().encode(measurements).write(to: measurementsURL, options: .atomic) }
        catch { record("Measurement save failed: \(error.localizedDescription)") }
    }

    // MARK: Automatic learning (read-only)

    @Published var autoLearning = false
    @Published var learnStatus = ""
    @Published var learnProgress = 0.0
    @Published var pedalMap: VE22PedalMap? = {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio/pedal-map.json")
        return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(VE22PedalMap.self, from: $0) }
    }()
    private var learner: VE22Learner?
    private var learnTimer: Timer?
    private var learnAfterIdentity = false
    private var sysexFrame: [UInt8] = []
    private var ledgerURL: URL { folder.appendingPathComponent("probe-ledger.json") }
    private var mapURL: URL { folder.appendingPathComponent("pedal-map.json") }
    private var dumpURL: URL { folder.appendingPathComponent("pedal-dump.json") }

    var identityBytes: [UInt8] {
        (knowledge.identity ?? "").split(separator: " ").dropFirst().compactMap { UInt8($0, radix: 16) }
    }

    /// Reads the pedal on its own: Model ID, memory regions, names and the
    /// settings it can identify. Sends only read requests.
    func startAutoLearn() {
        guard !autoLearning, !running, identityRequest == nil, observationStart == nil else { return }
        guard midiConnected else {
            learnStatus = "Connect the VE-22 by USB with USB MODE = VENDOR, then try again."
            return
        }
        guard !identityBytes.isEmpty else {
            learnAfterIdentity = true
            learnStatus = "Checking the pedal's identity…"
            identify()
            return
        }
        var ledger = (try? Data(contentsOf: ledgerURL)).flatMap { try? JSONDecoder().decode(VE22ProbeLedger.self, from: $0) } ?? VE22ProbeLedger()
        if let history = try? String(contentsOf: folder.appendingPathComponent("discovery-history.txt"), encoding: .utf8) {
            ledger.importHistory(history)
        }
        learner = VE22Learner(identity: identityBytes, ledger: ledger)
        sysexFrame = []
        autoLearning = true
        learnProgress = 0
        record("Automatic learning started. Read requests only.")
        learnTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.learnStep() }
    }

    func stopAutoLearn() {
        learner?.stop("Stopped.")
    }

    private func feedLearner(_ bytes: [UInt8]) {
        let now = Date().timeIntervalSinceReferenceDate
        for byte in bytes {
            if byte == 0xF0 {
                sysexFrame = [byte]
            } else if byte >= 0xF8 {
                continue
            } else if !sysexFrame.isEmpty {
                sysexFrame.append(byte)
                if byte == 0xF7 {
                    learner?.receive(sysexFrame, now: now)
                    sysexFrame = []
                } else if sysexFrame.count > 70_000 {
                    sysexFrame = []
                }
            }
        }
    }

    private func learnStep() {
        guard var l = learner else { return }
        let now = Date().timeIntervalSinceReferenceDate
        l.tick(now: now)
        if let request = l.next(now: now) {
            let result = request.withUnsafeBufferPointer { ve_send_read($0.baseAddress, Int32($0.count)) }
            if result != 0 { l.stop("Sending a read request failed (error \(result)).") }
        }
        learner = l
        learnStatus = l.status
        learnProgress = l.progress
        if !l.running { finishAutoLearn(l) }
    }

    private func finishAutoLearn(_ l: VE22Learner) {
        learnTimer?.invalidate()
        learnTimer = nil
        autoLearning = false
        learner = nil
        for line in l.log { record("Learn: \(line)") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(l.ledger).write(to: ledgerURL, options: .atomic)
        if !l.dump.isEmpty {
            var runs: [[String: String]] = []
            var start = -1, bytes: [UInt8] = []
            for key in l.dump.keys.sorted() {
                if start >= 0 && start + bytes.count == key { bytes.append(l.dump[key]!); continue }
                if start >= 0 { runs.append(["address": VE22SysEx.hex(VE22SysEx.address(start)), "data": VE22SysEx.hex(bytes)]) }
                start = key
                bytes = [l.dump[key]!]
            }
            if start >= 0 { runs.append(["address": VE22SysEx.hex(VE22SysEx.address(start)), "data": VE22SysEx.hex(bytes)]) }
            try? encoder.encode(runs).write(to: dumpURL, options: .atomic)
        }
        if let map = l.map {
            pedalMap = map
            try? encoder.encode(map).write(to: mapURL, options: .atomic)
            learnStatus = "Finished. \(map.summary)"
        } else {
            learnStatus = l.failure ?? "Stopped."
        }
        learnProgress = 1
        uploadResults("learn")
    }

    /// Copies the names and settings read from the pedal into the app's memories.
    func applyPedalMap() {
        guard let map = pedalMap else { return }
        for (slot, name) in map.names {
            device.memories[slot]?.name = name
            device.memories[slot]?.origin = .pedal
        }
        for (slot, values) in map.values {
            for (id, value) in values { device.memories[slot]?.values[id] = value }
        }
        device.select(device.current)
        scheduleSave()
        record("Applied \(map.names.count) names and \(map.offsets.count) mapped settings read from the pedal.")
        learnStatus = "Applied to Memories."
    }

    func revealLearnFiles() {
        let files = [mapURL, dumpURL, ledgerURL].filter { FileManager.default.fileExists(atPath: $0.path) }
        NSWorkspace.shared.activateFileViewerSelecting(files.isEmpty ? [folder] : files)
    }

    // MARK: Control learning (listen only)

    @Published var controlLearner: VE22ControlLearner?
    @Published var controlMap: VE22ControlMap? = {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio/control-map.json")
        return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(VE22ControlMap.self, from: $0) }
    }()
    @Published var liveMessages: [String] = []
    @Published var stepSecondsLeft = 0
    private var midiParser = VE22MIDIParser()
    private var controlTimer: Timer?
    private var controlMapURL: URL { folder.appendingPathComponent("control-map.json") }
    static let stepSeconds = 8

    /// Walks through every control and records what the pedal sends for it.
    func startControlLearning() {
        guard controlLearner == nil, !autoLearning else { return }
        guard midiConnected else {
            learnStatus = "Connect the VE-22 by USB with USB MODE = VENDOR, then try again."
            return
        }
        controlLearner = VE22ControlLearner()
        stepSecondsLeft = 4
        record("Learning controls by listening.")
        controlTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.stepSecondsLeft -= 1
            if self.stepSecondsLeft <= 0 { self.nextControlStep() }
        }
    }

    func nextControlStep() {
        guard controlLearner != nil else { return }
        controlLearner?.advance()
        if controlLearner?.done == true { finishControlLearning() } else { stepSecondsLeft = Self.stepSeconds }
    }

    func stopControlLearning() {
        controlTimer?.invalidate()
        controlTimer = nil
        controlLearner = nil
    }

    private func finishControlLearning() {
        guard let learner = controlLearner else { return }
        let map = learner.result()
        controlMap = map
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(map).write(to: controlMapURL, options: .atomic)
        record("Learn controls: \(map.summary)")
        stopControlLearning()
        uploadResults("controls")
    }

    private func handleIncoming(_ message: VE22MIDIMessage) {
        controlLearner?.record(message)
        let name = controlMap?.control(for: message).map { VE22ControlLearner.name(of: $0) } ?? "Not learned"
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        liveMessages.append("\(time)  \(name): \(message.text)")
        if liveMessages.count > 30 { liveMessages.removeFirst(liveMessages.count - 30) }
    }

    func revealControlMap() {
        NSWorkspace.shared.activateFileViewerSelecting([FileManager.default.fileExists(atPath: controlMapURL.path) ? controlMapURL : folder])
    }

    // MARK: Sharing results

    @Published var shareStatus = ""
    static let resultFiles = ["discovery-history.txt", "probe-ledger.json", "pedal-map.json", "pedal-dump.json", "control-map.json",
                              "measurements.json", "knowledge-v03.json", "memory-observations.json", "latency-checks.json",
                              "mic-tests.json"]

    /// A plain-text summary of everything learned so far.
    func resultsSummary() -> String {
        var lines = ["VE-22 Studio \(installedVersion) results, \(ISO8601DateFormatter().string(from: Date()))"]
        lines.append("Identity: \(knowledge.identity ?? "not checked")")
        if let data = try? Data(contentsOf: ledgerURL), let ledger = try? JSONDecoder().decode(VE22ProbeLedger.self, from: data) {
            lines.append("Read requests: \(ledger.unanswered.count) unanswered, \(ledger.answered.count) answered, \(ledger.previous.count) from earlier versions")
        } else {
            lines.append("Read requests: no log yet")
        }
        lines.append("Pedal map: \(pedalMap?.summary ?? "none")")
        lines.append("Controls: \(controlMap?.summary ?? "not learned")")
        lines.append("Measurements: \(measurements.count)")
        for m in measurements.suffix(10) { lines.append("  \(m.kind.rawValue) \(m.parameter ?? "") \(m.setting): \(m.summary)") }
        lines.append("Confirmed findings:")
        for item in VE22Findings.items { lines.append("  \(item.date) \(item.finding)") }
        return lines.joined(separator: "\n")
    }

    /// Zips every result file and the summary onto the Desktop.
    func shareResults() {
        let stamp = { () -> String in
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd-HHmm"
            return f.string(from: Date())
        }()
        let name = "VE22-Studio-Results-\(stamp)"
        let files = FileManager.default
        let staging = files.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let desktop = files.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        let zip = desktop.appendingPathComponent("\(name).zip")
        do {
            try? files.removeItem(at: staging)
            try files.createDirectory(at: staging, withIntermediateDirectories: true)
            var count = 0
            for file in Self.resultFiles {
                let source = folder.appendingPathComponent(file)
                guard files.fileExists(atPath: source.path) else { continue }
                try files.copyItem(at: source, to: staging.appendingPathComponent(file))
                count += 1
            }
            try resultsSummary().write(to: staging.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
            try? files.removeItem(at: zip)
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            task.arguments = ["-c", "-k", "--keepParent", staging.path, zip.path]
            try task.run()
            task.waitUntilExit()
            try? files.removeItem(at: staging)
            guard task.terminationStatus == 0 else { throw AudioError("The zip file could not be created.") }
            shareStatus = "Saved \(zip.lastPathComponent) to your Desktop with \(count) file(s) and a summary."
            record(shareStatus)
            NSWorkspace.shared.activateFileViewerSelecting([zip])
        } catch {
            shareStatus = "Couldn't save the results: \(error.localizedDescription)"
        }
    }

    /// Opens a pre-filled report on the project's GitHub page.
    func postResults() {
        var parts = URLComponents(string: "https://github.com/josephbrooks7/ve22-studio/issues/new")!
        let body = "```\n\(resultsSummary())\n```\n\nDrag the VE22-Studio-Results zip from the Desktop into this box to attach the files."
        parts.queryItems = [URLQueryItem(name: "title", value: "Pedal results from VE-22 Studio \(installedVersion)"),
                            URLQueryItem(name: "body", value: String(body.prefix(6000)))]
        if let url = parts.url { NSWorkspace.shared.open(url) }
    }

    // MARK: Automatic sharing

    /// Results go to the ve22_results table, which this key can only add to.
    static let resultsEndpoint = URL(string: "https://ihtmurlzfwlwzxrmwtqt.supabase.co/rest/v1/ve22_results")!
    static let resultsKey = "sb_publishable_30tdnZZRBpicllo00yPkhQ_6FUx1hCe"

    @Published var autoShare = UserDefaults.standard.object(forKey: "VE22AutoShare") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoShare, forKey: "VE22AutoShare") }
    }

    private var installID: String {
        if let id = UserDefaults.standard.string(forKey: "VE22InstallID") { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: "VE22InstallID")
        return id
    }

    private var pendingUploads: [String] {
        get { UserDefaults.standard.stringArray(forKey: "VE22PendingUploads") ?? [] }
        set { UserDefaults.standard.set(Array(Set(newValue)), forKey: "VE22PendingUploads") }
    }

    private func fileContents(_ name: String) -> Any? {
        let url = folder.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url), data.count < 1_500_000 else { return nil }
        if name.hasSuffix(".json") { return try? JSONSerialization.jsonObject(with: data) }
        let text = String(decoding: data, as: UTF8.self)
        return text.split(separator: "\n").suffix(400).joined(separator: "\n")
    }

    /// Sends the current results without asking. Kinds: learn, controls,
    /// measurement, summary. If it fails, it is retried on the next launch.
    func uploadResults(_ kind: String) {
        guard autoShare else { return }
        let files: [String]
        switch kind {
        case "learn": files = ["probe-ledger.json", "pedal-map.json", "pedal-dump.json", "knowledge-v03.json", "discovery-history.txt"]
        case "controls": files = ["control-map.json", "discovery-history.txt"]
        case "measurement": files = ["measurements.json"]
        case "latency": files = ["latency-checks.json"]
        case "mic": files = ["mic-report.json", "discovery-history.txt"]
        case "mictest": files = ["mic-tests.json"]
        case "chain": files = ["chain-tests.json"]
        case "crash": files = ["crash-reports.json", "discovery-history.txt"]
        default: files = Self.resultFiles
        }
        var contents: [String: Any] = [:]
        for name in files { if let value = fileContents(name) { contents[name] = value } }
        let row: [String: Any] = ["app_version": installedVersion, "install_id": installID, "kind": kind,
                                  "summary": String(resultsSummary().prefix(20000)), "data": contents]
        guard let body = try? JSONSerialization.data(withJSONObject: row) else { return }
        var request = URLRequest(url: Self.resultsEndpoint)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.resultsKey, forHTTPHeaderField: "apikey")
        request.setValue("return=minimal", forHTTPHeaderField: "Prefer")
        URLSession.shared.dataTask(with: request) { _, response, error in
            let ok = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
            DispatchQueue.main.async {
                if ok {
                    self.pendingUploads = self.pendingUploads.filter { $0 != kind }
                    self.shareStatus = "Results shared automatically (\(kind)) at \(DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short))."
                } else {
                    self.pendingUploads = self.pendingUploads + [kind]
                    self.shareStatus = "Couldn't share results (\(error?.localizedDescription ?? "server error")). They'll be sent next time the app opens."
                }
            }
        }.resume()
    }

    /// On launch: sends anything that failed before, and the first summary.
    func shareOnLaunch() {
        guard autoShare else { return }
        for kind in pendingUploads { uploadResults(kind) }
        if !UserDefaults.standard.bool(forKey: "VE22SharedFirstSummary") {
            UserDefaults.standard.set(true, forKey: "VE22SharedFirstSummary")
            uploadResults("summary")
        }
    }

    func export(){let url=folder.appendingPathComponent("diagnostic-\(Int(Date().timeIntervalSince1970)).txt");do{try (liveDiagnostics + ["", "Log:"] + log).joined(separator:"\n").write(to:url,atomically:true,encoding:.utf8);NSWorkspace.shared.activateFileViewerSelecting([url])}catch{record(error.localizedDescription)}}
}

// MARK: - Pedal

/// The pedal photo with a live screen and clickable controls. Every hotspot
/// sends a VE22Input, so a rendered pedal can replace the photo later
/// without changing how controls work.
/// Drag up/down to turn. Click to push, double-click to push twice.
/// Option-drag turns while pushed.
struct KnobHotspot: View {
    @ObservedObject var m: Studio
    let knob: VE22Knob
    var outlined = true
    @State private var steps = 0

    init(m: Studio, knob: VE22Knob, outlined: Bool = true) {
        self.m = m
        self.knob = knob
        self.outlined = outlined
    }

    /// A plain String: the string-literal form is parsed as Markdown on macOS 12, where it crashed once
    /// (NSAttributedString enumerateAttribute inside .help, Dec 4 2026).
    private var hotspotHelp: String { knob.rawValue.uppercased() + ": drag to turn • click to push • double-click to push twice • ⌥-drag to push and turn" }

    var body: some View {
        Circle().fill(Color.white.opacity(0.001))
            .overlay(Circle().strokeBorder(Color.cyan.opacity(outlined ? 0.35 : 0), lineWidth: 2))
            .contentShape(Circle())
            .onTapGesture(count: 2) { m.press(.doublePush(knob)) }
            .onTapGesture { m.press(.push(knob)) }
            .simultaneousGesture(DragGesture(minimumDistance: 4)
                .onChanged { v in
                    let now = Int(-v.translation.height / 10)
                    guard now != steps else { return }
                    let delta = now - steps
                    steps = now
                    m.press(NSEvent.modifierFlags.contains(.option) ? .pushTurn(knob, delta) : .turn(knob, delta))
                }
                .onEnded { _ in steps = 0 })
            .help(hotspotHelp)
    }
}

/// Reports how long the control was held when it is released.
struct PressHotspot: View {
    let help: String
    var outlined = true
    let released: (Double) -> Void
    @State private var downAt: Date?

    init(help: String, outlined: Bool = true, released: @escaping (Double) -> Void) {
        self.help = help
        self.outlined = outlined
        self.released = released
    }

    var body: some View {
        Circle().fill(Color.white.opacity(0.001))
            .overlay(Circle().strokeBorder(Color.cyan.opacity(outlined ? 0.35 : 0), lineWidth: 2))
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in if downAt == nil { downAt = Date() } }
                .onEnded { _ in
                    released(Date().timeIntervalSince(downAt ?? Date()))
                    downAt = nil
                })
            .help(help)
    }
}

struct FootswitchHotspot: View {
    @ObservedObject var m: Studio
    let footswitch: VE22Footswitch
    let lit: Bool
    @State private var downAt: Date?

    init(m: Studio, footswitch: VE22Footswitch, lit: Bool) {
        self.m = m
        self.footswitch = footswitch
        self.lit = lit
    }

    var body: some View {
        Circle().strokeBorder(lit ? Color.cyan : Color.clear, lineWidth: 5)
            .background(Circle().fill(Color.white.opacity(downAt == nil ? 0.001 : 0.12)))
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if downAt == nil { downAt = Date(); m.press(.footDown(footswitch)) }
                }
                .onEnded { _ in
                    m.footswitch(footswitch, released: Date().timeIntervalSince(downAt ?? Date()))
                    downAt = nil
                })
            .help("\(footswitch.rawValue.uppercased()) footswitch • hold \(Int(VE22Device.holdTime)) s for the hold function")
    }
}

/// The pedal's screen, drawn from the device model.
struct LCD: View {
    let device: VE22Device

    var body: some View {
        Group {
            if case .play = device.screen { PedalHomeScreen(device: device) } else { textScreen }
        }
    }

    private var textScreen: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                Text(line)
                    .font(.system(size: index == 0 ? 13 : 10, weight: index == 0 ? .bold : .regular, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            }
            Spacer(minLength: 0)
            if !device.message.isEmpty {
                Text(device.message).font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundColor(.yellow)
            }
        }
        .foregroundColor(PedalHomeScreen.ink)
        .padding(6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(PedalHomeScreen.glass)
    }

    private var lines: [String] {
        let d = device
        switch d.screen {
        case .play:
            var status = (Studio.shared.appMode == .software ? "SOFT " : "") + (d.mode == .memory ? "MEMORY" : "MANUAL")
            if d.bypass { status += " BYPASS" }
            if d.locked { status += " LOCK" }
            if d.loop != .off { status += " LOOP \(d.loop.rawValue.uppercased())" }
            var result: [String] = ["\(d.current)\(d.edited ? "*" : "") \(d.buffer.name)", status]
            for block in ["HARMONY", "EFFECT", "ECHO"] {
                let id = VE22Catalog.playParameter(block: block, type: d.choice("\(block)/TYPE"))
                let label = VE22Catalog.byId[id]?.label ?? ""
                result.append("\(d.value("\(block)/SW") == 1 ? "●" : "○") \(d.choice("\(block)/TYPE"))  \(label) \(d.text(id))")
            }
            result.append("BPM \(d.bpm)  VOL \(d.liveVolume)")
            return result
        case .menu(let index):
            let items = VE22Catalog.menu.map { $0.title }
            return ["MENU"] + (-2...2).map { offset -> String in
                let i = ((index + offset) % items.count + items.count) % items.count
                return (offset == 0 ? "▶ " : "  ") + items[i]
            }
        case .edit(let block, let page, _):
            let knobs = ["HARMONY", "EFFECT", "ECHO"]
            return ["\(block)  \(page + 1)/\(d.pageCount(block))"]
                + d.page(block, page).enumerated().map { i, p in "\(knobs[i].prefix(3)) \(p.label): \(d.text(p.id))" }
        case .write(let destination, let name):
            return ["MEMORY WRITE", "\(d.current) → \(destination)", name, "ENTER: MEMORY  CANCEL: EXIT"]
        case .order(let destination):
            return ["MEMORY ORDER", "\(d.current) ⇄ \(destination)", "ENTER: MEMORY"]
        case .initialize(let target, let confirm):
            return ["MEMORY INITIALIZE", target, confirm ? "OK? (MEMORY)  CANCEL (EXIT)" : "ENTER: MEMORY"]
        case .factoryReset(let from, let to, let confirm):
            return ["FACTORY RESET", "FROM \(from)  TO \(to)", confirm ? "OK? (MEMORY)  CANCEL (EXIT)" : "ENTER: MEMORY"]
        case .info:
            return ["INFO", "Reference Manual QR code", "EXIT: back"]
        }
    }
}

/// Every physical control as a plain button, including the ones a mouse
/// cannot reach on the photo (pressing two footswitches, CTL and EXP).
struct ControlSurface: View {
    @ObservedObject var m: Studio
    @State private var expression = 100.0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Controls").font(.headline)
            HStack {
                ForEach(VE22Knob.allCases, id: \.self) { knob in
                    VStack(spacing: 2) {
                        Text(knob.rawValue.uppercased()).font(.caption)
                        HStack(spacing: 2) {
                            Button("−") { m.press(.turn(knob, -1)) }
                            Button("+") { m.press(.turn(knob, 1)) }
                        }
                        if knob != .phones {
                            Button("Push") { m.press(.push(knob)) }
                            Button("Push ×2") { m.press(.doublePush(knob)) }
                        }
                    }
                }
            }
            HStack {
                Button("EXIT") { m.press(.press(.exit)) }
                Button("Hold EXIT (lock)") { m.press(.hold(.exit)) }
                Button("MENU") { m.press(.press(.menu)) }
                Button("MENU ×2 (DYNAMICS)") { m.press(.doublePress(.menu)) }
                Button("EXIT + MENU (WRITE)") { m.press(.write) }
            }
            HStack {
                ForEach(VE22Footswitch.allCases, id: \.self) { f in
                    Button(f.rawValue.uppercased()) { m.press(.footDown(f)); m.footswitch(f, released: 0.1) }
                    Button("Hold") { m.press(.footDown(f)); m.footswitch(f, released: VE22Device.holdTime) }
                }
            }
            HStack {
                Button("HARMONY + EFFECT (BYPASS)") { m.press(.bypass) }
                Button("EFFECT + ECHO (MEMORY/MANUAL)") { m.press(.modeToggle) }
                Button("ECHO ×2 (LOOP STOP)") { m.press(.footDoublePress(.echo)) }
            }
            if m.useFootswitches || m.useExpression {
            HStack {
                ForEach([1, 2], id: \.self) { n in
                    Button("CTL \(n)") { m.press(.ctlDown(n)); m.press(.ctlUp(n)) }
                }
                Text("EXP")
                Slider(value: Binding(get: { expression }, set: { expression = $0.rounded() }), in: 0...100).frame(width: 160)
                    .onChange(of: expression) { m.press(.expression(Int($0))) }
                Text("\(Int(expression))").monospacedDigit()
            }
            }
            Text(m.bridgeStatus).font(.caption).foregroundColor(.orange)
        }
    }
}

// MARK: - Parameter editor

struct BlockEditor: View {
    @ObservedObject var m: Studio
    let block: String

    private var parameters: [VE22Parameter] {
        m.device.visible(in: block).filter { p in
            guard block == "CTL 1,2/EXP" else { return true }
            if p.label.hasPrefix("EXP") { return m.useExpression }
            return m.useFootswitches
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(note).font(.callout).foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(parameters) { p in
                    ParameterRow(m: m, parameter: p)
                    Divider()
                }
            }
            .card()
        }
        .frame(maxWidth: 720, alignment: .leading)
    }

    private var note: String {
        let scopes = Set(VE22Catalog.parameters(in: block).map { $0.scope })
        if scopes == [.system] { return "These settings apply to the whole pedal." }
        return "These settings are part of \(m.device.buffer.name). Save the preset to keep them."
    }
}

/// A native pop-up menu. SwiftUI's Picker builds a view per item, which made Settings pages with long lists
/// (effect types, keys, assign targets) take 1–2 s to appear; this builds plain menu items, and only when the
/// list changes.
struct FastPicker: NSViewRepresentable {
    let titles: [String]
    @Binding var selection: Int

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let b = NSPopUpButton(frame: .zero, pullsDown: false)
        b.controlSize = .regular
        b.target = context.coordinator
        b.action = #selector(Coordinator.picked(_:))
        b.setContentHuggingPriority(.defaultLow, for: .horizontal)
        b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return b
    }

    func updateNSView(_ b: NSPopUpButton, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.titles != titles {
            context.coordinator.titles = titles
            let menu = NSMenu()
            menu.autoenablesItems = false
            for t in titles { menu.addItem(NSMenuItem(title: t, action: nil, keyEquivalent: "")) }
            b.menu = menu
        }
        if selection >= 0, selection < titles.count, b.indexOfSelectedItem != selection { b.selectItem(at: selection) }
    }

    final class Coordinator: NSObject {
        var parent: FastPicker
        var titles: [String] = []
        init(_ p: FastPicker) { parent = p }
        @objc func picked(_ b: NSPopUpButton) { parent.selection = b.indexOfSelectedItem }
    }
}

struct ParameterRow: View {
    @ObservedObject var m: Studio
    let parameter: VE22Parameter

    var body: some View {
        HStack(spacing: 14) {
            Text(VE22Names.label(parameter)).frame(width: 200, alignment: .leading)
            control.frame(maxWidth: .infinity, alignment: .leading)
            Text(VE22Names.display(m.device, parameter)).monospacedDigit().foregroundColor(.secondary)
                .frame(width: 110, alignment: .trailing)
        }
        .padding(.vertical, 8)
    }

    private var value: Binding<Int> {
        Binding(get: { m.device.value(parameter.id) }, set: { m.setParameter(parameter.id, $0) })
    }

    @ViewBuilder private var control: some View {
        let range = m.device.range(parameter.id)
        switch parameter.kind {
        case .choice(let choices):
            if choices == VE22Catalog.offOn {
                Toggle("", isOn: Binding(get: { value.wrappedValue == 1 }, set: { value.wrappedValue = $0 ? 1 : 0 }))
                    .toggleStyle(.switch).labelsHidden()
            } else {
                FastPicker(titles: choices.map { VE22Names.value($0, block: parameter.block) }, selection: value)
                    .frame(maxWidth: 260, alignment: .leading)
            }
        case .assignTarget(let n):
            let targets = m.device.assignTargets(n)
            FastPicker(titles: targets.map { t in VE22Catalog.byId[t].map { VE22Names.label($0) } ?? t }, selection: value)
                .frame(maxWidth: 260, alignment: .leading)
        default:
            Slider(value: Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Int($0.rounded()) }),
                   in: Double(range.lowerBound)...Double(max(range.upperBound, range.lowerBound + 1)))
                // No `step:` (rounded in the binding): on macOS a stepped Slider makes a tick mark per step, and a
                // page of them took 1–2 s to appear (24 s for a 0…1000 range).
                .accessibilityLabel(VE22Names.label(parameter))
        }
    }
}

// MARK: - Discovery and updates

struct LearnView: View {
    @ObservedObject var m: Studio

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
          GroupBox("Learn automatically") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Reads the pedal over USB MIDI: its Model ID, memory regions, every memory name, and the settings it can identify. It only sends read requests, so nothing on the pedal changes. It takes a few minutes.")
                    .font(.caption)
                HStack {
                    Button(m.autoLearning ? "Learning…" : "Learn automatically") { m.startAutoLearn() }
                        .disabled(m.autoLearning || m.running || m.observationStart != nil)
                    if m.autoLearning { Button("Stop") { m.stopAutoLearn() } }
                }
                if m.autoLearning { ProgressView(value: m.learnProgress) }
                if !m.learnStatus.isEmpty { Text(m.learnStatus).font(.caption) }
                if let map = m.pedalMap {
                    Text("Last result: \(map.summary)").font(.caption).foregroundColor(.secondary)
                    HStack {
                        Button("Apply names and settings to Memories") { m.applyPedalMap() }.disabled(map.names.isEmpty || m.autoLearning)
                        Button("Show files") { m.revealLearnFiles() }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
          GroupBox("Learn controls (like mapping a game controller)") {
            VStack(alignment: .leading, spacing: 6) {
                Text("The app asks for one control at a time and records what the pedal sends when you use it. It only listens, so nothing is sent to the pedal.")
                    .font(.caption)
                if let learner = m.controlLearner, let step = learner.current {
                    Text(learner.stepNumber == 0 ? "Getting ready" : "Step \(learner.stepNumber) of \(VE22ControlLearner.steps.count)").font(.headline)
                    Text(step.prompt).font(.title3)
                    Text("\(m.stepSecondsLeft) s left • \(learner.currentCount) message(s) received").font(.caption).foregroundColor(.secondary)
                    HStack {
                        Button("Next") { m.nextControlStep() }
                        Button("Skip") { m.nextControlStep() }
                        Button("Stop") { m.stopControlLearning() }
                    }
                } else {
                    Button("Learn controls") { m.startControlLearning() }.disabled(m.autoLearning || !m.midiConnected)
                }
                if let map = m.controlMap, m.controlLearner == nil {
                    Text(map.summary).font(.caption.bold())
                    if map.allSilent {
                        Text("Your VE-22 sent no messages for any control, so it can't be learned by listening. Use the Audio page to learn presets by their sound.")
                            .font(.caption).foregroundColor(.orange)
                    }
                    ForEach(map.controls.keys.sorted(), id: \.self) { id in
                        Text("\(VE22ControlLearner.name(of: id)): \(map.controls[id]?.first?.example ?? "") (\(map.controls[id]?.first?.count ?? 0)×)")
                            .font(.caption)
                    }
                    if !map.silent.isEmpty {
                        Text("Sent nothing: \(map.silent.map { VE22ControlLearner.name(of: $0) }.joined(separator: ", "))").font(.caption).foregroundColor(.secondary)
                    }
                    Button("Show file") { m.revealControlMap() }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
          GroupBox("Live from the pedal") {
            VStack(alignment: .leading, spacing: 2) {
                if m.liveMessages.isEmpty {
                    Text("Nothing received yet. Turn a knob or press a footswitch on the pedal.").font(.caption).foregroundColor(.secondary)
                }
                ForEach(Array(m.liveMessages.reversed().enumerated()), id: \.offset) { _, line in
                    Text(line).font(.system(size: 11, design: .monospaced))
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
          GroupBox("Share results") {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Share results automatically", isOn: $m.autoShare)
                Text("After each learn run, control test and measurement, the results are sent to your Red Velvet Supabase project for review. Nothing else from your Mac is sent.").font(.caption)
                Button("Also save a copy to the Desktop") { m.shareResults() }
                if !m.shareStatus.isEmpty { Text(m.shareStatus).font(.caption) }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
          GroupBox("Confirmed on your VE-22") {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(VE22Findings.items.enumerated()), id: \.offset) { _, item in
                    Text("\(item.date)  \(item.finding)").font(.caption)
                }
                Text(VE22Findings.conclusion).font(.caption.bold())
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
          Group {
            Text("Hardware discovery").font(.title2.bold())
            Text(m.stage)
            HStack {
                Button("Check connection and load catalog") { m.learn() }.disabled(m.running || m.checkingIdentity || m.observationStart != nil)
                Button("Pause") { m.pause() }.disabled(!m.running)
                Button("Open knowledge file") { m.revealKnowledge() }.disabled(m.knowledge.slots.isEmpty)
                Button("Export session") { m.export() }
            }
            if m.running { ProgressView() }
            Text("Documented menus: \(VE22Catalog.menu.count)  •  Documented parameters: \(VE22Catalog.all.count)  •  Memory slots: \(VE22Catalog.slots.count)")
            Text("Identity replies: \(m.replies)  •  Verified parameter addresses: 0  •  Presets read from pedal: 0")
            Text(m.knowledge.blocked).foregroundColor(.orange)
          }
          Group {
            Text("Automatic MIDI monitoring").font(.headline)
            Text("\(m.packetsReceived) incoming packets outside identity checks. Monitoring starts when the pedal connects.")
            Text("To label an example, start a sample, change one memory on the pedal, and enter the transition it shows. Repeat the same transition to check for a matching message.")
            TextField("Observed transition, e.g. U01 → U02", text: $m.observationLabel)
            if m.observationStart == nil {
                Button("Start labeled sample") { m.startMemoryObservation() }.disabled(m.checkingIdentity || !m.midiConnected || m.autoLearning)
            } else {
                Button("Finish labeled sample") { m.finishMemoryObservation() }
            }
            Text(m.observationResult)
            Text("No preset changes or speculative hardware writes are sent. Discovery stops when no verified read method is available.").foregroundColor(.secondary)
            Text(m.log.suffix(40).joined(separator: "\n")).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
          }
        }
    }
}

struct UpdatesView: View {
    @ObservedObject var m: Studio

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Software updates").font(.title2.bold())
            Text("Installed version \(m.installedVersion)")
            Text("Update channel: Stable • GitHub")
            Button("Check for updates") { m.checkUpdate() }.disabled(m.checkingUpdate || m.installingUpdate)
            Text(m.updateStatus)
            if m.installingUpdate { ProgressView() }
            if let release = m.release, release.installer != nil {
                Text(release.notes)
                Button("Download and Install") { m.installUpdate() }.disabled(m.installingUpdate)
            }
            Link("Official BOSS firmware and drivers", destination: URL(string: "https://www.boss.info/global/support/by_product/ve-22/updates_drivers/")!)
        }
    }
}

// MARK: - Audio

struct AudioView: View {
    @ObservedObject var m: Studio
    @State private var kind = VE22Measurement.Kind.reference
    @State private var parameter = ""
    @State private var setting = ""
    @State private var showSetup = false
    @State private var showMeasure = false
    private let meters = Timer.publish(every: GraphicsMode.meterInterval, on: .main, in: .common).autoconnect()

    private var inputs: [AudioDevice] { m.audioDevices.filter { $0.inputChannels > 0 } }
    private var outputs: [AudioDevice] { m.audioDevices.filter { $0.outputChannels > 0 } }
    private var pedals: [AudioDevice] { m.audioDevices.filter { $0.inputChannels > 0 && $0.outputChannels > 0 } }
    private var measurable: [VE22Parameter] { VE22Catalog.all.filter { $0.scope != .system || $0.block == "MIC" } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(m.appMode == .software
                 ? "Choose your mic and where to listen. The virtual VE-22 processes your voice on this Mac."
                 : "Choose your mic and where to listen. Your voice goes through the VE-22 over USB and comes back to this Mac.")
                .font(.callout).foregroundColor(.secondary)
            MicPermissionRow(m: m)
            routing.card()
            VStack(alignment: .leading, spacing: 22) {
                PathLabelRow(m: m).card()
                MicModeCard(m: m).card()
                NoiseCard(m: m).card()
                OutputSafetyCard(m: m).card()
                HardwareControlsCard(m: m).card()
            }
            DeviceTestCard(m: m).card()
            LatencyCard(m: m).card()
            LicenseStatusRow(m: m)
            if m.appMode == .hardware {
                DisclosureGroup(isExpanded: $showSetup) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("On the pedal: MENU → USB → MODE VENDOR, INPUT 100, OUTPUT 100, MIX IN 0, LOOPBACK OFF.")
                        Text("Turn the pedal's MIC SENS down if no mic is plugged in.")
                        Text("Use headphones with the Mac's built-in mic, to avoid feedback.")
                    }.font(.caption).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
                } label: { Text("Pedal setup").font(.callout.bold()) }
                DisclosureGroup(isExpanded: $showMeasure) {
                    VStack(alignment: .leading, spacing: 14) {
                        measurement
                        results
                    }.padding(.top, 6)
                } label: { Text("Measure the pedal").font(.callout.bold()) }
            }
        }
        .frame(maxWidth: 820, alignment: .leading)
        .onAppear { m.refreshDevices() }
        .onReceive(meters) { _ in m.updateLevels() }
    }

    private var routing: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Listen").font(.headline)
            HStack {
                Picker("Mic", selection: $m.sourceUID) {
                    ForEach(inputs) { Text($0.name).tag($0.uid) }
                }.frame(width: 340)
                InputChannelPicker(m: m)
            }
            if m.audioMode == .pedal {
            HStack {
                Picker("VE-22", selection: $m.pedalUID) {
                    Text("Not found").tag("")
                    ForEach(pedals) { Text($0.name).tag($0.uid) }
                }.frame(width: 340)
                Picker("Return", selection: $m.returnPair) {
                    ForEach(0..<max(1, (m.pedalDevice?.inputChannels ?? 2) / 2), id: \.self) { Text("\($0 * 2 + 1)–\($0 * 2 + 2)").tag($0) }
                }.frame(width: 140)
            }
            }
            HStack {
                Picker("Listen on", selection: $m.monitorUID) {
                    ForEach(outputs) { Text($0.name).tag($0.uid) }
                }.frame(width: 340)
                Picker("Channels", selection: $m.monitorPair) {
                    ForEach(0..<max(1, (m.audioDevice(m.monitorUID)?.outputChannels ?? 2) / 2), id: \.self) { Text("\($0 * 2 + 1)–\($0 * 2 + 2)").tag($0) }
                }.frame(width: 140)
            }
            Picker("Through", selection: $m.audioMode) {
                ForEach(AudioMode.allCases.filter { m.appMode == .hardware ? $0 != .virtual : $0 != .pedal }, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(m.audioRunning)

            HStack {
                if m.audioRunning {
                    Button("Turn off input monitoring") { m.stopAudio() }
                } else {
                    Button("Turn on input monitoring") { m.startAudio() }.disabled(m.measuring)
                }
                Button("Refresh") { m.refreshDevices() }.disabled(m.audioRunning)
            }
            meter("Mic", m.sourceLevel)
            meter(m.audioMode == .pedal ? "From VE-22" : "Output", m.returnLevel)
            InputGainRow(m: m)
            VStack(alignment: .leading, spacing: 4) {
                Text(m.audioStatus).font(.caption).foregroundColor(.secondary)
                ChainLiveLabel(m: m)
            }
        }
    }

    private func meter(_ label: String, _ level: Float) -> some View {
        HStack {
            Text(label).frame(width: 90, alignment: .leading)
            ProgressView(value: Double(min(1, level))).frame(width: 260)
                .tint(level > 0.9 ? .red : .green)
            Text(level > 0.0001 ? String(format: "%.0f dB", VE22Analysis.decibels(Double(level))) : "—").monospacedDigit().frame(width: 60)
        }
    }

    private var measurement: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Measure").font(.headline)
            Picker("Test", selection: $kind) {
                ForEach(VE22Measurement.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            Text(kind.instructions).font(.caption)
            if kind != .reference && m.latestReference == nil && kind == .response {
                Text("Measure a reference first, so the response is shown relative to the pedal with effects off.").font(.caption).foregroundColor(.orange)
            }
            HStack {
                Picker("Setting on the pedal", selection: $parameter) {
                    Text("None").tag("")
                    ForEach(measurable) { Text("\($0.block) • \($0.label)").tag($0.id) }
                }.frame(width: 360)
                .onChange(of: parameter) { id in setting = id.isEmpty ? "" : m.device.text(id) }
                TextField("Value shown on the pedal", text: $setting).frame(width: 180)
            }
            HStack {
                Button(m.measuring ? "Measuring…" : "Run test") {
                    m.measure(kind, parameter: parameter.isEmpty ? nil : parameter, setting: setting)
                }.disabled(m.measuring || m.pedalDevice == nil)
                if m.measuring { ProgressView().scaleEffect(0.6) }
                if m.pedalDevice == nil { Text("Connect the VE-22 to run tests.").font(.caption).foregroundColor(.orange) }
            }
        }
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Results").font(.headline)
            if m.measurements.isEmpty { Text("No measurements yet.").foregroundColor(.secondary) }
            ForEach(m.measurements.reversed()) { r in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(r.kind.rawValue).bold()
                        if let id = r.parameter, let p = VE22Catalog.byId[id] { Text("\(p.block) • \(p.label) = \(r.setting)") }
                        Spacer()
                        Text(r.date, style: .date).font(.caption).foregroundColor(.secondary)
                        Button("Delete") { m.deleteMeasurement(r.id) }
                    }
                    Text(r.summary).font(.caption)
                    if !r.response.isEmpty { ResponseChart(points: r.response, relative: r.kind != .reference).frame(height: 140) }
                }
                .padding(8)
                .background(Color.secondary.opacity(0.08))
                .cornerRadius(8)
            }
        }
    }
}

/// Frequency response on a log scale, 20 Hz–20 kHz.
struct ResponseChart: View {
    let points: [VE22ResponsePoint]
    let relative: Bool
    private let top = 6.0
    private let bottom = -42.0

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .topLeading) {
                grid(g.size)
                curve(g.size).stroke(Color.accentColor, lineWidth: 2)
            }
        }
        .background(Color.black.opacity(0.04))
        .cornerRadius(6)
    }

    private func x(_ f: Double, _ size: CGSize) -> CGFloat {
        let t = (log10(f) - log10(20.0)) / (log10(20000.0) - log10(20.0))
        return CGFloat(t) * size.width
    }

    private func y(_ db: Double, _ size: CGSize) -> CGFloat {
        let clamped = min(top, max(bottom, db))
        let t = (top - clamped) / (top - bottom)
        return CGFloat(t) * size.height
    }

    private func curve(_ size: CGSize) -> Path {
        var path = Path()
        for (i, point) in points.enumerated() {
            let c = CGPoint(x: x(point.frequency, size), y: y(point.level, size))
            if i == 0 { path.move(to: c) } else { path.addLine(to: c) }
        }
        return path
    }

    private func line(from a: CGPoint, to b: CGPoint) -> Path {
        var path = Path()
        path.move(to: a)
        path.addLine(to: b)
        return path
    }

    private static let frequencyLines: [Double] = [100, 1000, 10000]
    private static let levelLines: [Double] = [0, -3, -12, -24, -36]

    private func frequencyLabel(_ f: Double) -> String { f >= 1000 ? "\(Int(f / 1000))k" : "\(Int(f))" }

    @ViewBuilder private func grid(_ size: CGSize) -> some View {
        ForEach(Self.frequencyLines, id: \.self) { f in
            line(from: CGPoint(x: x(f, size), y: 0), to: CGPoint(x: x(f, size), y: size.height))
                .stroke(Color.secondary.opacity(0.25))
            Text(frequencyLabel(f)).font(.system(size: 9)).foregroundColor(.secondary)
                .position(x: x(f, size) + 10, y: size.height - 6)
        }
        ForEach(Self.levelLines, id: \.self) { db in
            line(from: CGPoint(x: 0, y: y(db, size)), to: CGPoint(x: size.width, y: y(db, size)))
                .stroke(Color.secondary.opacity(db == 0 ? 0.5 : 0.2), style: StrokeStyle(lineWidth: 1, dash: db == -3 ? [4, 3] : []))
            Text("\(Int(db)) dB").font(.system(size: 9)).foregroundColor(.secondary)
                .position(x: 22, y: y(db, size) - 6)
        }
    }
}

// MARK: - Signal flow and pedal steps

struct SignalFlowView: View {
    let blocks: [VE22FlowBlock]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                    if index > 0 { Image(systemName: "arrow.right").foregroundColor(.secondary) }
                    box(block)
                }
            }.padding(.vertical, 4)
        }
    }

    private func box(_ block: VE22FlowBlock) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(block.name).font(.caption.bold())
            Text(block.detail).font(.system(size: 10)).lineLimit(2).frame(width: 120, alignment: .leading)
        }
        .padding(6)
        .background(block.on ? Color.green.opacity(0.18) : Color.secondary.opacity(0.12))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(block.on ? Color.green.opacity(0.6) : Color.secondary.opacity(0.3)))
        .cornerRadius(6)
        .opacity(block.on ? 1 : 0.6)
    }
}

/// Steps for entering a preset on the pedal by hand. The app can't write
/// to the pedal until a write command is verified.
struct PedalSheetView: View {
    let lines: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("The pedal doesn't accept presets over USB yet, so enter these on the pedal:").font(.caption).foregroundColor(.secondary)
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                Text("\(index + 1). \(line)").font(.caption).textSelection(.enabled)
            }
            Button("Copy steps") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(lines.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n"), forType: .string)
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(8)
    }
}


/// Sample rate, buffer size, delay and dropouts, with tests.
struct LatencyCard: View {
    @ObservedObject var m: Studio
    private static let rates: [Double] = [0, 44100, 48000, 88200, 96000]
    private static let buffers = [32, 64, 128, 256, 512, 1024]

    private var rate: Double { m.audioHealth.sampleRate > 0 ? m.audioHealth.sampleRate : (m.audioDevice(m.monitorUID)?.sampleRate ?? 48000) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sample rate & delay").font(.headline)
            HStack(spacing: 16) {
                Picker("Sample rate", selection: Binding(get: { m.sampleRateChoice }, set: { m.setSampleRate($0) })) {
                    ForEach(Self.rates, id: \.self) { r in Text(r == 0 ? "Match devices" : String(format: "%.1f kHz", r / 1000)).tag(r) }
                }
                .frame(width: 250)
                Picker("Buffer", selection: Binding(get: { m.bufferChoice }, set: { m.setBuffer($0) })) {
                    ForEach(Self.buffers, id: \.self) { b in Text(String(format: "%d (%.1f ms)", b, Double(b) / max(1, rate) * 1000)).tag(b) }
                }
                .frame(width: 230)
            }
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Adjust automatically: fewer dropouts, lowest delay", isOn: Binding(get: { m.autoLatency }, set: { m.setAutoLatency($0) }))
                Toggle("Low Latency Mode: 48 kHz, no voice processing (every plug-in keeps running)", isOn: Binding(get: { m.lowLatencyMode }, set: { m.setLowLatencyMode($0) }))
                Toggle("Automatically adjust mic level (the checks set it, and it goes down when it clips)", isOn: Binding(get: { m.autoGain }, set: { m.setProtection(gain: $0) }))
                Toggle("Mute the output if feedback starts", isOn: Binding(get: { m.feedbackProtection }, set: { m.setProtection(feedback: $0) }))
                Toggle("Keep audio running when the Mac is overloaded (raise the buffer, then bypass the heaviest plug-in)", isOn: Binding(get: { m.cpuGuard }, set: { m.setProtection(cpu: $0) }))
            }
            ProtectionBanner(m: m)
            if m.audioRunning { status }
            HStack {
                if m.checking {
                    ProgressView().controlSize(.small)
                    Button("Stop check") { m.finishCheck(note: "Stopped early.") }
                } else {
                    Button("Check audio") { m.checkAudio() }.disabled(m.measuring)
                }
                Button(m.audioMode == .pedal ? "Click test through the VE-22" : "Click test: speakers → mic") { m.clickTest() }.disabled(m.measuring)
            }
            if !m.audioCheck.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(m.audioCheck).font(.caption).fixedSize(horizontal: false, vertical: true)
                    if !m.lastClickWave.isEmpty && m.audioCheck.hasPrefix("Click test") { ClickWave(wave: m.lastClickWave, marker: m.lastClickMarker) }
                }
            } else if let last = m.lastCheck {
                Text("Last check, \(DateFormatter.localizedString(from: last.date, dateStyle: .short, timeStyle: .short)):\n" + last.report)
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 6) {
            Text(m.appMode == .hardware
                 ? "Direct monitoring: plug your headphones into the VE-22's PHONES jack and turn input monitoring off — you hear the pedal and its effects with no delay. Turn input monitoring on only to hear your plug-ins too, and don't listen both ways at once (it sounds like a chorus)."
                 : "Input monitoring sends your voice through the Mac and your plug-ins, so there's a little delay. If your interface has direct monitoring, turn it off while input monitoring is on, or you'll hear yourself twice (it sounds like a chorus).")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Lowest delay: put the mic and headphones on the same interface, use wired headphones, and the smallest buffer that plays without dropouts. Delay above about 10 ms starts to feel late when singing.")
                .font(.caption2).foregroundColor(.secondary)
            }
        }
    }

    private var status: some View {
        let h = m.audioHealth
        let delay = h.total * 1000
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Circle().fill(delay < 10 && h.underruns == 0 ? Color.green : (delay < 20 ? Color.orange : Color.red)).frame(width: 9, height: 9)
                Text(String(format: "%.1f ms", delay)).font(.title3.bold().monospacedDigit())
                Text("from the mic to your ears").font(.caption).foregroundColor(.secondary)
                if let measured = h.measured {
                    Text(String(format: "• measured from your voice %.1f ms", measured * 1000)).font(.caption).foregroundColor(.secondary)
                }
            }
            ForEach(Array(h.pluginDelays.filter { $0.seconds > 0.001 }.enumerated()), id: \.offset) { item in
                Text(String(format: "%@ adds %.1f ms (look-ahead). Its own low-latency setting or Low Latency Mode removes it.",
                            item.element.name, item.element.seconds * 1000))
                    .font(.caption).foregroundColor(.orange)
            }
            if !m.lowLatencyMode && h.plugins > 0.005 {
                Button("Turn on Low Latency Mode (saves \(Int(h.plugins * 1000)) ms)") { m.setLowLatencyMode(true) }
            }
            Text(String(format: "%d Hz%@ • devices and buffers %.1f ms • between devices %.1f ms • plug-ins %.1f ms • %d dropouts • processing %.0f%% (peak %.0f%%)",
                        Int(h.sampleRate), h.converting ? " (converting)" : "", h.hardware * 1000, h.buffering * 1000, h.plugins * 1000, h.underruns,
                        h.dspLoad * 100, h.dspPeak * 100))
                .font(.caption).foregroundColor(.secondary)
            if h.sameDevice { Text("Mic and headphones share one interface: direct path, nothing waits in between.").font(.caption).foregroundColor(.green) }
            if h.bluetooth { Text("Bluetooth adds delay that can't be removed. Use wired headphones to sing.").font(.caption).foregroundColor(.orange) }
        }
    }
}


/// One saved audio check or click test, kept and shared so a setup only
/// needs testing once.
struct AudioCheckRecord: Codable {
    var date = Date()
    var setup: String
    var input: String
    var output: String
    var mode: String
    var sampleRate: Double
    var buffer: Int
    var sameDevice: Bool
    var bluetooth: Bool
    var converting: Bool
    var estimateMs: Double
    var measuredMs: Double?
    var pedalRoundTripMs: Double?
    var dropouts: Int
    var seconds: Double
    var plugins: [String: Double]
    var clickMs: Double?
    var advice: String?

    var report: String {
        if let click = clickMs { return String(format: "Click test: %.1f ms from %@ back into %@.", click, output, input) }
        // Audio never started, so there's nothing to report but why.
        if sampleRate == 0 { return advice ?? "Audio didn't start, so nothing could be checked." }
        var lines: [String] = []
        lines.append(converting ? "⚠︎ Devices run at different sample rates, so audio is converted."
                                : "✓ \(Int(sampleRate)) Hz on every device, buffer \(buffer) — no sample-rate conversion.")
        lines.append(String(format: "Delay from the mic to your ears: about %.1f ms.", estimateMs))
        if let m = measuredMs { lines.append(String(format: "Measured from your voice: %.1f ms.", m)) }
        else { lines.append("Couldn't measure from your voice — wired headphones help, since a built-in mic hears the speakers.") }
        if let trip = pedalRoundTripMs { lines.append(String(format: "Through the VE-22 and back: %.1f ms.", trip)) }
        lines.append(dropouts == 0 ? "✓ No dropouts." : "⚠︎ \(dropouts) dropout\(dropouts == 1 ? "" : "s").")
        for (name, ms) in plugins.sorted(by: { $0.value > $1.value }) where ms > 1 {
            lines.append(String(format: "%@ adds %.1f ms — use its low-latency setting or Low Latency Mode while singing.", name, ms))
        }
        if sameDevice { lines.append("✓ Mic and headphones share one interface: direct path.") }
        if bluetooth { lines.append("⚠︎ Bluetooth adds delay no setting can remove.") }
        if estimateMs > 10 && !sameDevice && plugins.values.reduce(0, +) < 2 {
            lines.append("For less delay, use an interface with the mic and headphones on the same device.")
        }
        if let advice = advice { lines.append(advice) }
        return lines.joined(separator: "\n")
    }
}


/// Shows what the protection did, with an unmute button after feedback.
struct ProtectionBanner: View {
    @ObservedObject var m: Studio
    /// One small line floating over the page (the Play page), instead of a box that pushes everything down.
    var compact = false

    var body: some View {
        Group {
            if !m.protectionNotice.isEmpty {
                if compact { pill } else { box }
            }
        }
        .animation(.easeOut(duration: 0.2), value: m.protectionNotice)
    }

    private var tint: Color { m.feedbackMuted ? .red : .orange }

    private var pill: some View {
        HStack(spacing: 8) {
            Image(systemName: m.feedbackMuted ? "speaker.slash.fill" : "exclamationmark.triangle.fill").foregroundColor(tint)
            Text(m.protectionNotice).font(.system(size: 11)).lineLimit(1).truncationMode(.tail)
                .help(m.protectionNotice)
            if m.feedbackMuted {
                Button("Unmute") { m.unmuteFeedback() }.controlSize(.small)
            } else if m.noticeNeedsAction {
                Button("Fix…") { m.openMicrophoneSettings() }.controlSize(.small)
                    .help("Opens Microphone settings. More options (restart, reset permission) are in Settings.")
            }
            Button(action: { m.protectionNotice = "" }) { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .frame(maxWidth: 620)
        .background(Capsule().fill(Color(white: 0.12).opacity(0.96)))
        .overlay(Capsule().stroke(tint.opacity(0.7), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 8, y: 2)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var box: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: m.feedbackMuted ? "speaker.slash.fill" : "exclamationmark.triangle.fill").foregroundColor(tint)
            Text(m.protectionNotice).font(.caption).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if m.feedbackMuted {
                Button("Unmute") { m.unmuteFeedback() }
            } else if m.noticeNeedsAction {
                VStack(alignment: .trailing, spacing: 4) {
                    if m.microphoneStatus == "Allowed" {
                        Button("Restart VE22 Studio") { m.restartApp(resumeMonitoring: m.audioRunning) }
                    }
                    Button("Reset microphone permission") { m.resetMicrophonePermission() }
                    Button("Open Microphone settings") { m.openMicrophoneSettings() }.buttonStyle(.link)
                }
            } else {
                Button(action: { m.protectionNotice = "" }) { Image(systemName: "xmark") }.buttonStyle(.borderless)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(tint.opacity(0.15)))
    }
}


/// Microphone permission at a glance, with the buttons to fix it.
struct MicPermissionRow: View {
    @ObservedObject var m: Studio

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: m.microphoneStatus == "Allowed" ? "mic.fill" : "mic.slash.fill")
                .foregroundColor(m.microphoneStatus == "Allowed" ? .green : .orange)
            Text("Microphone access: \(m.microphoneStatus)").font(.callout)
            if m.runningOutsideApplications {
                Text("— running from the disk image; move it to Applications").font(.caption).foregroundColor(.orange)
            }
            Spacer()
            if m.microphoneStatus != "Allowed" {
                Button("Ask for microphone access") { m.requestMicrophoneAccess() }
            }
            Button("Reset microphone permission") { m.resetMicrophonePermission() }
            Button("Open settings") { m.openMicrophoneSettings() }.buttonStyle(.link)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
    }
}


/// What the mic heard during the click test, with the beep marked when found.
struct ClickWave: View {
    let wave: [Float]
    let marker: Double?

    var body: some View {
        GeometryReader { g in
            let peak = max(0.001, wave.max() ?? 0.001)
            ZStack(alignment: .leading) {
                Path { p in
                    let w = g.size.width / CGFloat(max(1, wave.count))
                    for (i, v) in wave.enumerated() {
                        let h = CGFloat(v / peak) * g.size.height / 2
                        let x = CGFloat(i) * w
                        p.move(to: CGPoint(x: x, y: g.size.height / 2 - h))
                        p.addLine(to: CGPoint(x: x, y: g.size.height / 2 + h))
                    }
                }
                .stroke(Color.green.opacity(0.8), lineWidth: 1)
                if let marker = marker {
                    Rectangle().fill(Color.orange).frame(width: 2).offset(x: g.size.width * CGFloat(marker))
                }
            }
        }
        .frame(width: 420, height: 48)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.4)))
        .overlay(Text(marker != nil ? "beep found" : "beep not found").font(.caption2).foregroundColor(marker != nil ? .orange : .secondary).padding(4), alignment: .topTrailing)
    }
}


/// How the mic reaches the effects.
enum MicMode: String, CaseIterable {
    /// The untouched mic: lowest delay, nothing added. For singing through the VE-22 and plug-ins.
    case performance = "Performance"
    /// Apple's voice processing: echo cancellation, noise reduction and automatic level.
    case voice = "Voice"
}

/// Where the speaker and mic test is.
enum DeviceTestPhase: Equatable {
    case idle, ringing, askHeard, getReady, recording, playingBack, askSoundRight
}


/// Performance / Voice: one switch, used next to the "I" and on the Audio page.
struct MicModeSwitch: View {
    @ObservedObject var m: Studio
    var width: CGFloat = 170

    var body: some View {
        Picker("Mic", selection: Binding(get: { m.micMode }, set: { m.setMicMode($0) })) {
            ForEach(MicMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden().frame(width: width)
        .help("Performance: your mic untouched, lowest delay — for singing. Voice: echo cancellation, noise reduction and automatic level, so the built-in mic and speakers work together (adds a little delay; not for singing through the effects).")
    }
}

/// Next to the "I": a red Unmute when the feedback guard muted the output, and the
/// headphones hint when you'd hear yourself through the built-in speakers.
struct MonitorWarning: View {
    @ObservedObject var m: Studio

    var body: some View {
        Group {
            if m.feedbackMuted {
                Button(action: { m.unmuteFeedback() }) {
                    Label("Feedback — muted. Unmute", systemImage: "speaker.slash.fill")
                        .font(.caption.bold()).foregroundColor(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule().fill(Color.red))
                }
                .buttonStyle(.plain)
                .help("The output was muted because the mic was hearing the speakers. Use headphones or switch the mic to Voice, then unmute.")
            } else if m.micMode == .performance && m.outputIsBuiltInSpeakers && !m.speakerModeActive {
                Label("Use headphones to hear yourself", systemImage: "headphones")
                    .font(.caption).foregroundColor(.orange)
                    .help("The built-in mic hears the built-in speakers and can feed back. Plug in headphones, or switch the mic to Voice for talking.")
            }
        }
    }
}

/// The mic mode on the Audio page, with what it means for this setup.
struct MicModeCard: View {
    @ObservedObject var m: Studio

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Microphone mode").font(.headline)
                Spacer()
                MicModeSwitch(m: m, width: 220)
            }
            if m.micMode == .performance {
                Toggle("Echo cancellation — turn off only with headphones", isOn: Binding(get: { m.echoCancellation }, set: { m.setEchoCancellation($0) }))
                Toggle("Speaker mode — built-in mic and speakers: echo cancellation and feedback notches, automatically", isOn: Binding(get: { m.speakerMode }, set: { m.setSpeakerMode($0) }))
            }
            LowLatencyRow(m: m)
            Text(m.micModeAdvice).font(.caption)
                .foregroundColor(m.micMode == .performance && m.outputIsBuiltInSpeakers ? .orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            MonitorWarning(m: m)
        }
    }
}

/// Zoom-style speaker and mic test.
struct DeviceTestCard: View {
    @ObservedObject var m: Studio

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Test speaker and mic").font(.headline)
            HStack(spacing: 10) {
                Button("Test speaker") { m.testSpeaker() }.disabled(m.deviceTest != .idle || m.checking || m.measuring)
                Button("Test mic") { m.testMic() }.disabled(m.deviceTest != .idle || m.checking || m.measuring)
                if m.deviceTest == .askHeard {
                    Text("Did you hear it?").font(.callout.bold())
                    Button("Yes") { m.answerSpeakerTest(heard: true) }
                    Button("No") { m.answerSpeakerTest(heard: false) }
                }
                if m.deviceTest == .askSoundRight {
                    Text("Sound right?").font(.callout.bold())
                    Button("Yes") { m.answerMicTest(soundsRight: true) }
                    Button("No") { m.answerMicTest(soundsRight: false) }
                }
                if m.deviceTest == .ringing { ProgressView().controlSize(.small) }
            }
            if m.deviceTest == .recording || m.deviceTest == .playingBack {
                HStack {
                    Text(m.deviceTest == .recording ? "Recording" : "Playback").font(.caption).frame(width: 70, alignment: .leading)
                    LevelBar(level: m.deviceTestLevel).frame(width: 260, height: 10)
                }
            }
            if !m.speakerTestResult.isEmpty {
                Text(m.speakerTestResult).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            if !m.micTestResult.isEmpty {
                Text(m.micTestResult).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            Text(m.outputIsBuiltInSpeakers
                 ? "The mic test records 5 seconds and plays it back. With the built-in speakers it records through Voice processing, so the playback doesn't echo."
                 : "The mic test records 5 seconds and plays it back, so you hear what the app hears.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}


/// The input channel (or channel pair, with Stereo input on a multi-channel interface).
struct InputChannelPicker: View {
    @ObservedObject var m: Studio

    private var channels: Int { max(1, m.audioDevice(m.sourceUID)?.inputChannels ?? 1) }

    var body: some View {
        HStack {
            if m.stereoActive {
                Picker("Channels", selection: $m.sourceChannel) {
                    ForEach(0..<max(1, channels / 2), id: \.self) { Text("\($0 * 2 + 1)+\($0 * 2 + 2)").tag($0 * 2) }
                }.frame(width: 150)
            } else {
                Picker("Channel", selection: $m.sourceChannel) {
                    ForEach(0..<channels, id: \.self) { Text("\($0 + 1)").tag($0) }
                }.frame(width: 140)
            }
            if m.inputIsMultichannel {
                Toggle("Stereo input", isOn: Binding(get: { m.stereoInput }, set: { m.setStereoInput($0) }))
                    .help("Keeps two input channels as left and right through the plug-in chain (for example the VE-22's stereo output into an interface). Uses more CPU. The virtual VE-22 itself works in mono.")
            }
            if m.stereoActive { DualMonoRow(m: m) }
        }
    }
}

/// The app's input gain, locked to "Auto" while the app adjusts the mic level.
struct InputGainRow: View {
    @ObservedObject var m: Studio

    var body: some View {
        HStack {
            Text("Input gain").frame(width: 90, alignment: .leading)
            Slider(value: Binding(get: { m.inputTrimDB }, set: { m.setInputTrim(($0 * 2).rounded() / 2) }), in: -24...12)
                .frame(width: 260).disabled(m.autoGain)
            Text(m.autoGain ? "Auto" : String(format: "%+.1f dB", m.inputTrimDB)).monospacedDigit().frame(width: 70)
            Toggle("Automatically adjust mic level", isOn: Binding(get: { m.autoGain }, set: { m.setProtection(gain: $0) }))
            if !m.autoGain { Button("0 dB") { m.setInputTrim(0) }.buttonStyle(.borderless) }
        }
        .help(m.autoGain ? "The app sets the mic level from the audio check and mic test, and turns it down when it clips. Turn this off to set it yourself — then nothing changes your levels."
                         : "The app's own gain right after the mic. The mic's real gain is on your interface or in System Settings › Sound.")
    }
}

/// Low Latency Mode with the delay you have now.
struct LowLatencyRow: View {
    @ObservedObject var m: Studio

    private var delayText: String {
        var parts: [String] = []
        if m.audioRunning { parts.append(String(format: "about %.1f ms now", m.audioHealth.total * 1000)) }
        if let check = m.lastCheck, let ms = check.measuredMs ?? check.clickMs { parts.append(String(format: "measured %.1f ms", ms)) }
        return parts.isEmpty ? "Turn on input monitoring or run Check audio to see the delay." : "Delay: " + parts.joined(separator: ", ") + "."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Low Latency Mode: 48 kHz, no voice processing (every plug-in keeps running)",
                   isOn: Binding(get: { m.lowLatencyMode }, set: { m.setLowLatencyMode($0) }))
            Text(delayText).font(.caption).foregroundColor(.secondary)
        }
    }
}

/// A small input/output menu next to the "I".
struct DeviceMenu: View {
    @ObservedObject var m: Studio

    var body: some View {
        Menu {
            Picker("Input", selection: Binding(get: { m.sourceUID }, set: { m.chooseInput($0) })) {
                ForEach(m.audioDevices.filter { $0.inputChannels > 0 }) { Text($0.name).tag($0.uid) }
            }
            Picker("Output", selection: Binding(get: { m.monitorUID }, set: { m.chooseOutput($0) })) {
                ForEach(m.audioDevices.filter { $0.outputChannels > 0 }) { Text($0.name).tag($0.uid) }
            }
            Divider()
            Button("Refresh devices") { m.refreshDevices() }
        } label: {
            Image(systemName: "chevron.down")
        }
        .menuStyle(.borderlessButton)
        .frame(width: 30)
        .help("Input: \(m.audioDevice(m.sourceUID)?.name ?? "none") · Output: \(m.audioDevice(m.monitorUID)?.name ?? "none")")
    }
}

/// iLok, eLicenser and UA hardware on this Mac: protected plug-ins only load when theirs is here.
struct LicenseStatusRow: View {
    @ObservedObject var m: Studio
    var body: some View {
        HStack(spacing: 14) {
            Text("Plug-in licenses").font(.caption.bold())
            Text("iLok: " + m.licenseStatus.iLokText)
            Text("eLicenser: " + m.licenseStatus.eLicenserText)
            Text("UAD hardware: " + m.licenseStatus.uadText)
            Spacer()
            Button("Check again") { m.checkLicenses() }.buttonStyle(.link)
        }
        .font(.caption).foregroundColor(.secondary)
    }
}


// MARK: - Noise removal

extension Studio {
    /// The input changed (or the app started): its own noise settings and profile.
    func loadNoiseForInput() {
        guard sourceUID != noiseInputUID else { return }
        noiseInputUID = sourceUID
        noise = noiseStore.settings[sourceUID] ?? NoiseSettings()
        router.setNoise(noise)
        router.useNoiseProfile(noiseStore.profiles[sourceUID])
    }

    func setNoise(_ s: NoiseSettings) {
        var s = s
        if s.level != .off { s.lastOn = s.level }
        noise = s
        noiseStore.settings[sourceUID] = s
        noiseStore.save()
        router.setNoise(s)
        if s.level == .off && !s.lowCut { noiseStats = NoiseStats() }
    }

    /// The quick toggle next to the "I": off, or back to the last level used.
    func toggleNoise() {
        var s = noise
        s.level = s.level == .off ? s.lastOn : .off
        setNoise(s)
    }

    var noiseProfile: NoiseProfile? { noiseStore.profiles[sourceUID] }

    /// Records 2 s of room noise while you stay quiet (chime, countdown, chime) and keeps it for this input.
    func learnNoise() {
        guard noiseLearnCountdown == nil else { return }
        let startedHere = !audioRunning
        if startedHere { startAudio() }
        noiseLearnCountdown = 3
        noiseStatus = "Stay quiet…"
        let began = Date()
        func finish(_ text: String) {
            noiseLearnCountdown = nil
            noiseStatus = text
            chime(Self.doneChime)
            if startedHere && audioRunning { stopAudio() }
        }
        func waitForAudio() {
            if audioRunning, let n = router.noise {
                chime(Self.startChime) { [self] in learn(n) }
            } else if Date().timeIntervalSince(began) > 6 {
                noiseLearnCountdown = nil
                noiseStatus = "Couldn't start the mic: \(audioStatus)"
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { waitForAudio() }
            }
        }
        func learn(_ n: NoiseChannels) {
            n.left.learn(seconds: 2)
            let learnBegan = Date()
            func poll() {
                let left = 2 - Date().timeIntervalSince(learnBegan)
                noiseLearnCountdown = max(1, Int(left.rounded(.up)))
                if let p = n.left.takeLearned() {
                    noiseStore.profiles[sourceUID] = p
                    noiseStore.save()
                    router.useNoiseProfile(p)
                    if noise.level == .off { var s = noise; s.level = s.lastOn; setNoise(s) }
                    record(String(format: "Noise removal: learned the room noise for %@ (%.0f dBFS)", audioDevice(sourceUID)?.name ?? "the mic", p.floorDB))
                    finish(String(format: "Learned the room noise (%.0f dBFS). Noise removal is on: %@.", p.floorDB, noise.level.rawValue))
                } else if left < -2 {
                    finish("Couldn't learn the noise — is the mic on?")
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll() }
                }
            }
            poll()
        }
        waitForAudio()
    }
}

/// Noise removal on the Audio page: level, low cut, learning the room noise and what it's doing.
struct NoiseCard: View {
    @ObservedObject var m: Studio

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Background noise").font(.headline)
                Spacer()
                Picker("Noise removal", selection: Binding(get: { m.noise.level }, set: { var s = m.noise; s.level = $0; m.setNoise(s) })) {
                    ForEach(NoiseLevel.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 300)
            }
            Text("Takes away steady noise like a computer fan, right after the mic and before the effects. Low is gentle (about 9 dB, best for singing); Medium about 15 dB; High about 25 dB and quiets the gaps between phrases; Auto picks from how noisy the room is. Adds 8–9 ms.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            NoiseLowCutRow(m: m)
            NoiseLearnRow(m: m)
            NoiseMeterRow(m: m)
        }
    }
}

struct NoiseLowCutRow: View {
    @ObservedObject var m: Studio

    var body: some View {
        HStack {
            Toggle("Low cut", isOn: Binding(get: { m.noise.lowCut }, set: { var s = m.noise; s.lowCut = $0; m.setNoise(s) }))
            Slider(value: Binding(get: { m.noise.lowCutHz }, set: { var s = m.noise; s.lowCutHz = $0.rounded(); m.setNoise(s) }), in: 40...150)
                .frame(width: 200).disabled(!m.noise.lowCut)
            Text("\(Int(m.noise.lowCutHz)) Hz").monospacedDigit().frame(width: 60, alignment: .leading)
        }
        .help("Removes rumble below this frequency (desk bumps, traffic, the low part of fan noise). 80 Hz suits most voices.")
    }
}

struct NoiseLearnRow: View {
    @ObservedObject var m: Studio

    private var profileText: String {
        guard let p = m.noiseProfile else { return "No noise learned for this mic yet — it follows the quietest moments instead." }
        return String(format: "Learned %@: room noise %.0f dBFS.", RelativeDateTimeFormatter().localizedString(for: p.learned, relativeTo: Date()), p.floorDB)
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(m.noiseLearnCountdown.map { "Stay quiet… \($0)" } ?? "Learn noise") { m.learnNoise() }
                .disabled(m.noiseLearnCountdown != nil)
                .help("Records 2 seconds of the room while you stay quiet, and keeps it for this mic. Best for a steady fan or hum.")
            Text(m.noiseStatus.isEmpty ? profileText : m.noiseStatus).font(.caption).foregroundColor(.secondary)
            if m.noiseStats.profileOutOfDate {
                Button("Room changed — learn again") { m.learnNoise() }.foregroundColor(.orange)
            }
        }
    }
}

struct NoiseMeterRow: View {
    @ObservedObject var m: Studio

    var body: some View {
        Group {
            if m.audioRunning && m.noise.level != .off {
                let s = m.noiseStats
                Text(String(format: "Removing %.0f dB · noise floor %.0f → %.0f dBFS · CPU %.1f%%%@", s.removedDB, s.floorBeforeDB, s.floorAfterDB, s.cpu * 100,
                            m.noise.level == .auto ? " · Auto chose \(s.autoLevel.rawValue)" : ""))
                    .font(.caption.monospacedDigit()).foregroundColor(.green)
            }
        }
    }
}

/// Next to the "I": noise removal on or off, with how much it takes away.
struct NoiseQuickToggle: View {
    @ObservedObject var m: Studio

    var body: some View {
        Button(action: { m.toggleNoise() }) {
            HStack(spacing: 4) {
                Image(systemName: m.noise.level == .off ? "waveform" : "waveform.path.badge.minus")
                Text(m.noise.level == .off ? "Noise off" : m.audioRunning ? String(format: "−%.0f dB", m.noiseStats.removedDB) : m.noise.level.rawValue)
                    .font(.caption.bold().monospacedDigit())
            }
            .foregroundColor(m.noise.level == .off ? .secondary : .green)
        }
        .buttonStyle(.plain)
        .help(m.noise.level == .off ? "Noise removal is off. Click to turn it on (\(m.noise.lastOn.rawValue))." : "Noise removal: \(m.noise.level.rawValue). Click to turn it off. Settings on the Audio page.")
    }
}


/// With two input channels: linked stereo (one source, both sides together) or dual mono
/// (two unrelated sources, each with its own gain).
struct DualMonoRow: View {
    @ObservedObject var m: Studio

    var body: some View {
        HStack {
            Picker("Channels are", selection: Binding(get: { m.dualMonoInput }, set: { m.setDualMono($0) })) {
                Text("Stereo (linked)").tag(false)
                Text("Dual mono (independent)").tag(true)
            }
            .pickerStyle(.segmented).frame(width: 330)
            if m.dualMonoInput {
                Text("Right gain")
                Slider(value: Binding(get: { m.rightInputTrimDB }, set: { m.setRightInputTrim(($0 * 2).rounded() / 2) }), in: -24...12).frame(width: 140)
                Text(String(format: "%+.1f dB", m.rightInputTrimDB)).monospacedDigit().frame(width: 64)
            }
        }
        .help("Stereo (linked): one stereo source, like the VE-22's output — both sides share one gain. Dual mono: two unrelated sources (a vocal on one channel, an instrument on the other) — each side has its own gain.")
    }
}

/// The audio path as Mono / Stereo (linked) / Dual mono (independent), in and out, with the mono-sum check.
struct PathLabelRow: View {
    @ObservedObject var m: Studio

    private var widthText: String {
        guard m.audioRunning else { return "" }
        if m.outWidthDB < -60 { return "centered (same on both sides)" }
        return String(format: "stereo width: side %.0f dB under the middle", -m.outWidthDB)
    }

    var body: some View {
        HStack(spacing: 10) {
            Text("In: \(m.inputPathLabel)").font(.caption.bold())
            Text("→ Out: \(m.outputPathLabel)").font(.caption.bold())
            Text(widthText).font(.caption).foregroundColor(.secondary)
            Spacer()
            Toggle("Mono check (L+R)", isOn: Binding(get: { m.monoCheck }, set: { m.setMonoCheck($0) }))
                .help("Plays L+R in both ears so you hear the pedal's stereo effects the way a mono PA plays them. Effects that thin out or vanish here will on a mono PA too. Not saved: it turns off when you leave.")
        }
    }
}






extension Studio {
    /// While monitoring: a plug-in whose reported delay changes (Auto-Tune's Low Latency button, a
    /// look-ahead knob) gets its new delay — the click measured at load no longer applies.
    func followPluginDelays() {
        for c in [beforeChain, afterChain].compactMap({ $0 }) {
            var changed = false
            for slot in c.slots where abs(slot.unit.latency - slot.reportedAtLoad) > 0.0005 {
                let was = Double(slot.delayFrames(sampleRate: c.sampleRate)) / c.sampleRate * 1000
                slot.reportedAtLoad = slot.unit.latency
                slot.measuredFrames = -1
                changed = true
                record(String(format: "%@ now delays %.1f ms (was %.1f ms)", slot.item.plugin.name,
                              Double(slot.delayFrames(sampleRate: c.sampleRate)) / c.sampleRate * 1000, was))
            }
            if changed { c.updateCompensation() }
        }
    }
}


/// Next to the "I": your total delay (mic to ears) and the Low delay switch for plug-ins.
struct LowDelayToggle: View {
    @ObservedObject var m: Studio
    var showDelay = true

    private var delayText: String {
        guard showDelay, let ms = m.totalDelayMs else { return m.lowDelayPlugins ? "Low delay" : "Low delay off" }
        return String(format: "%@ · %.0f ms", m.lowDelayPlugins ? "Low delay" : "Low delay off", ms)
    }

    var body: some View {
        Button(action: { m.setLowDelayPlugins(!m.lowDelayPlugins) }) {
            HStack(spacing: 4) {
                Image(systemName: "bolt.fill")
                Text(delayText).font(.caption.bold().monospacedDigit())
            }
            .foregroundColor(m.lowDelayPlugins ? ((m.totalDelayMs ?? 0) > 30 ? .orange : .green) : .secondary)
        }
        .buttonStyle(.plain)
        .help(m.lowDelayPlugins
              ? "Low delay is on: plug-ins that have their own low-latency setting use it (Auto-Tune Pro: Latency Removal, about 3 ms instead of 61). The number is how late you hear yourself, mic to ears. Click to turn it off (best tracking quality, more delay)."
              : "Low delay is off: plug-ins use their normal (higher-quality, slower) settings. Click to turn it on.")
    }
}

// MARK: - Live safety

extension Studio {
    /// Puts the saved master level and limiter settings into the output stage.
    func applyOutputSettings() {
        router.output.gainDB = masterDB <= -60 ? -80 : masterDB
        router.output.trimDB = outputTrimDB
        router.output.muted = masterMuted
        router.output.limiterOn = limiterOn
        router.output.ceilingDB = limiterCeilingDB
        router.emergencyBypass = emergencyBypass
    }

    func setMasterDB(_ db: Double) {
        masterDB = max(-60, min(12, db))
        UserDefaults.standard.set(masterDB, forKey: "VE22MasterDB")
        router.output.gainDB = masterDB <= -60 ? -80 : masterDB
    }

    func setOutputTrimDB(_ db: Double) {
        let limit = live.on ? 6.0 : 20.0   // Live's trim is ±6 dB
        outputTrimDB = (max(-limit, min(limit, db)) * 10).rounded() / 10
        UserDefaults.standard.set(outputTrimDB, forKey: "VE22OutputTrimDB")
        router.output.trimDB = outputTrimDB
    }

    func setMasterMuted(_ on: Bool) {
        masterMuted = on
        router.output.muted = on
        record(on ? "Master mute on" : "Master mute off")
    }

    func setLimiter(on: Bool? = nil, ceilingDB: Double? = nil) {
        if let on = on { limiterOn = on; UserDefaults.standard.set(on, forKey: "VE22Limiter") }
        if let c = ceilingDB { limiterCeilingDB = max(-12, min(0, c)); UserDefaults.standard.set(limiterCeilingDB, forKey: "VE22LimiterCeiling") }
        router.output.limiterOn = limiterOn
        router.output.ceilingDB = limiterCeilingDB
    }

    /// Emergency bypass: the mic goes around every plug-in and the virtual VE-22 (20 ms crossfade),
    /// and they stop being called, while the audio keeps running. With the real pedal in the path,
    /// the pedal keeps processing; only the Mac's plug-ins are skipped.
    func setEmergencyBypass(_ on: Bool) {
        emergencyBypass = on
        router.emergencyBypass = on
        record(on ? "Emergency bypass on: plug-ins\(audioMode == .virtual ? " and the virtual VE-22" : "") skipped" : "Emergency bypass off: processing back in")
    }

    /// Reads the output stage twice a second: limiting, overs, and samples a plug-in broke.
    func noteOutputStats() {
        let s = router.output.take()
        outputStats = s
        outputOversTotal += s.overs
        if s.broken > 0 {
            outputBrokenTotal += s.broken
            notice("A plug-in sent invalid audio (NaN or infinity) — it was replaced with silence to protect your ears and speakers. If it keeps happening, bypass the last plug-in you added, or use Emergency bypass.")
        }
    }

    /// The input device's published controls (+48V, phase, high-pass, input source, level).
    func refreshHardwareControls() {
        hardwareControls = audioDevice(sourceUID).map { HardwareControls.list($0.id) } ?? []
    }

    /// Switches a boolean control. +48V: the output is muted first, the switch is made, and the
    /// sound comes back after the mic has settled, so the switching thump never reaches the speakers.
    func setHardware(_ c: HardwareControl, on: Bool) {
        let name = audioDevice(sourceUID)?.name ?? "the interface"
        guard c.kind == .phantom else {
            if !HardwareControls.set(c, on: on) { notice("\(name) didn't accept the \(c.kind.rawValue.lowercased()) change. Set it on the hardware.") }
            refreshHardwareControls()
            return
        }
        router.output.muted = true
        record("\(c.label) \(on ? "on" : "off") on \(name): output muted while it switches")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [self] in
            if !HardwareControls.set(c, on: on) {
                notice("\(name) didn't accept the +48V change from the Mac. Switch phantom power on the interface itself.")
            }
            // Condenser mics take a moment to charge and settle after +48V changes.
            DispatchQueue.main.asyncAfter(deadline: .now() + (on ? 2.0 : 1.0)) { [self] in
                router.output.muted = masterMuted
                refreshHardwareControls()
            }
        }
    }

    func selectHardware(_ c: HardwareControl, item: UInt32) {
        if !HardwareControls.select(c, item: item) { notice("The interface didn't accept the input source change.") }
        refreshHardwareControls()
    }

    func setHardwareGain(_ c: HardwareControl, dB: Double) {
        HardwareControls.setGain(c, dB: dB)
        refreshHardwareControls()
    }

    /// A device was plugged in or out, or a device in use changed its sample rate.
    func audioHardwareChanged(_ change: DeviceWatch.Change) {
        switch change {
        case .rate(let id):
            guard audioRunning, Date().timeIntervalSince(lastAudioStart) > 3 else { return }
            let name = audioDevices.first { $0.id == id }?.name ?? "A device"
            record(String(format: "%@ changed its sample rate to %.0f Hz while monitoring; restarting audio", name, AudioDevices.currentRate(id)))
            info("\(name) changed its sample rate (another app or the device did it), so the audio restarted to match. Your chain and settings are unchanged.")
            restartAudioIfRunning()
        case .devices:
            let present = AudioDevices.all().filter { DeviceWatch.isAlive($0.id) }
            let uids = Set(present.map(\.uid))
            if audioRunning {
                var needed = [sourceUID, monitorUID]
                if audioMode == .pedal { needed.append(pedalUID) }
                let missing = needed.filter { !$0.isEmpty && !uids.contains($0) }
                if !missing.isEmpty {
                    let names = missing.map { uid in audioDevice(uid)?.name ?? "A device" }
                    let setup = (source: sourceUID, monitor: monitorUID, pedal: pedalUID)
                    stopAudio()
                    waitingSetup = setup
                    waitingForDevices = names
                    record("Disconnected while monitoring: \(names.joined(separator: ", ")); audio stopped, waiting for it to return")
                    notice("\(names.joined(separator: " and ")) disconnected, so monitoring stopped. Your chain and settings are kept — it starts again by itself when \(names.count == 1 ? "it's" : "they're") back.")
                }
            }
            refreshDevices()
            if let w = waitingSetup {
                var needed = [w.source, w.monitor]
                if audioMode == .pedal { needed.append(w.pedal) }
                if needed.allSatisfy({ $0.isEmpty || uids.contains($0) }) {
                    sourceUID = w.source; monitorUID = w.monitor
                    if !w.pedal.isEmpty { pedalUID = w.pedal }
                    let names = waitingForDevices
                    record("Reconnected: \(names.joined(separator: ", ")); restarting monitoring")
                    info("\(names.joined(separator: " and ")) \(names.count == 1 ? "is" : "are") back — monitoring started again with the same chain.")
                    startAudio()
                }
            }
            refreshHardwareControls()
            liveDevicesChanged()
        }
    }

    /// Plain-text diagnostics for the report: devices, routing, latency parts, output safety.
    var liveDiagnostics: [String] {
        var lines: [String] = ["Audio devices:"]
        for d in audioDevices {
            let roles = [(sourceUID, "input"), (monitorUID, "output"), (pedalUID, "VE-22")].filter { $0.0 == d.uid }.map { $0.1 }
            let used = roles.isEmpty ? "" : " [" + roles.joined(separator: ", ") + "]"
            lines.append(String(format: "  %@ — %@, %ld in / %ld out, %.0f Hz%@", d.name, DeviceWatch.transport(d.id), d.inputChannels, d.outputChannels, d.sampleRate, used))
        }
        let h = audioHealth
        lines.append(audioRunning ? "Monitoring: \(audioStatus)" : "Monitoring: off")
        if audioRunning {
            lines.append(String(format: "Delay: hardware %.1f ms, buffering %.1f ms, plug-ins %.1f ms, total ≈ %.1f ms%@", h.hardware * 1000, h.buffering * 1000, h.plugins * 1000, h.total * 1000,
                                h.measured.map { String(format: ", measured %.1f ms", $0 * 1000) } ?? ""))
            lines.append(String(format: "Buffer %ld frames at %.0f Hz%@; dropouts %ld; CPU %.0f%% (peak %.0f%%)", h.bufferFrames, h.sampleRate, h.converting ? " (converting between devices)" : "", h.underruns, h.dspLoad * 100, h.dspPeak * 100))
        }
        lines.append(String(format: "Output: trim %+.1f dB, master %+.1f dB%@, limiter %@ at %.1f dBFS, overs this run %ld, invalid samples %ld, emergency bypass %@",
                            outputTrimDB, masterDB, masterMuted ? " (MUTED)" : "", limiterOn ? "on" : "off", limiterCeilingDB, outputOversTotal, outputBrokenTotal, emergencyBypass ? "ON" : "off"))
        let controls = hardwareControls.map { c -> String in
            if let on = c.isOn { return "\(c.label): \(on ? "on" : "off")\(c.settable ? "" : " (read-only)")" }
            if let db = c.dB { return String(format: "%@: %.1f dB", c.label, db) }
            return "\(c.label): \(c.choices.first { $0.id == c.selected }?.name ?? "?")"
        }
        lines.append("Input hardware controls: " + (controls.isEmpty ? "none published (set +48V, pad and gain on the device)" : controls.joined(separator: "; ")))
        if !waitingForDevices.isEmpty { lines.append("Waiting for: " + waitingForDevices.joined(separator: ", ")) }
        return lines
    }
}

/// Master level, mute, emergency bypass and the safety limiter (Audio page).
struct OutputSafetyCard: View {
    @ObservedObject var m: Studio

    private var limiterText: String {
        guard m.audioRunning else { return "" }
        let s = m.outputStats
        var t = s.reductionDB > 0.1 ? String(format: "limiting %.1f dB", s.reductionDB) : "not limiting"
        if m.outputOversTotal > 0 { t += " · \(m.outputOversTotal) overs caught" }
        return t
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Output safety").font(.headline)
            HStack(spacing: 12) {
                Button(action: { m.setMasterMuted(!m.masterMuted) }) {
                    Text(m.masterMuted ? "MUTED" : "Mute").bold().frame(width: 70)
                }
                .tint(m.masterMuted ? .red : nil)
                .help("Master mute: fades the output to silence in 10 ms. Processing keeps running, so unmuting is instant.")
                Button(action: { m.setEmergencyBypass(!m.emergencyBypass) }) {
                    Text(m.emergencyBypass ? "BYPASSED — dry mic" : "Emergency bypass").bold()
                }
                .tint(m.emergencyBypass ? .orange : nil)
                .help("Routes your mic around every plug-in\(m.appMode == .software ? " and the virtual VE-22" : "") with a 20 ms crossfade and stops calling them, while the audio keeps running. Use it if a plug-in misbehaves on stage. It can't help if the Mac itself stops — keep a hardware backup path (a mic splitter or a direct line to the desk) for shows.")
                Spacer()
            }
            HStack {
                Text("Trim").frame(width: 60, alignment: .leading)
                Slider(value: Binding(get: { m.outputTrimDB }, set: { m.setOutputTrimDB(($0 * 2).rounded() / 2) }), in: -20...20).frame(width: 260)
                Text(FaderLaw.trimLabel(m.outputTrimDB) + " dB").monospacedDigit().frame(width: 70)
            }
            .help("Output trim: sets the level going into the fader, so 0 dB on the fader stays your normal level.")
            HStack {
                Text("Master").frame(width: 60, alignment: .leading)
                Slider(value: Binding(get: { m.masterDB }, set: { m.setMasterDB(($0 * 2).rounded() / 2) }), in: -60...12).frame(width: 260)
                Text(m.masterDB <= -60 ? "−∞" : String(format: "%+.1f dB", m.masterDB)).monospacedDigit().frame(width: 70)
            }
            HStack {
                Toggle("Safety limiter", isOn: Binding(get: { m.limiterOn }, set: { m.setLimiter(on: $0) }))
                    .help("A zero-delay peak limiter at the very end: nothing above the ceiling reaches your ears, the speakers or the front-of-house desk. It adds no delay.")
                Stepper(String(format: "Ceiling %.1f dBFS", m.limiterCeilingDB), value: Binding(get: { m.limiterCeilingDB }, set: { m.setLimiter(ceilingDB: $0) }), in: -12...0, step: 0.5)
                    .disabled(!m.limiterOn).fixedSize()
                Text(limiterText).font(.caption).foregroundColor(m.outputStats.reductionDB > 3 ? .orange : .secondary)
            }
        }
    }
}

/// Controls the input device publishes to the Mac: +48V phantom power, phase, high-pass,
/// input source and level. Shown only when the device really has them.
struct HardwareControlsCard: View {
    @ObservedObject var m: Studio
    @State private var confirmPhantom: HardwareControl?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Input hardware").font(.headline)
                Text(m.audioDevice(m.sourceUID).map { "\($0.name) · \(DeviceWatch.transport($0.id))" } ?? "").font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("Refresh") { m.refreshHardwareControls() }
            }
            if m.hardwareControls.isEmpty {
                Text("This input doesn't let the Mac switch +48V phantom power, pads or preamp gain. Set them on the interface or mixer itself (the computer never makes phantom power — the interface does).")
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(m.hardwareControls) { c in row(c) }
            if !m.waitingForDevices.isEmpty {
                Text("Waiting for \(m.waitingForDevices.joined(separator: " and ")) to come back…").font(.caption.bold()).foregroundColor(.orange)
            }
        }
        .onAppear { m.refreshHardwareControls() }
        .onChange(of: m.sourceUID) { _ in m.refreshHardwareControls() }
        .alert(item: $confirmPhantom) { c in
            Alert(title: Text("Turn on +48V phantom power?"),
                  message: Text("Condenser mics need it. Ribbon mics can be damaged by it, and some older or unbalanced gear doesn't like it. The output is muted while it switches and comes back after 2 seconds."),
                  primaryButton: .destructive(Text("Turn on +48V")) { m.setHardware(c, on: true) },
                  secondaryButton: .cancel())
        }
    }

    @ViewBuilder private func row(_ c: HardwareControl) -> some View {
        if let on = c.isOn {
            Toggle(c.label, isOn: Binding(get: { on }, set: { v in
                if c.kind == .phantom && v { confirmPhantom = c } else { m.setHardware(c, on: v) }
            }))
            .disabled(!c.settable)
            .foregroundColor(c.kind == .phantom && on ? .red : nil)
        } else if !c.choices.isEmpty {
            Picker(c.label, selection: Binding(get: { c.selected ?? 0 }, set: { m.selectHardware(c, item: $0) })) {
                ForEach(c.choices.indices, id: \.self) { i in Text(c.choices[i].name).tag(c.choices[i].id) }
            }
            .frame(width: 360).disabled(!c.settable)
        } else if let db = c.dB, let range = c.range {
            HStack {
                Text(c.label).frame(width: 220, alignment: .leading)
                Slider(value: Binding(get: { db }, set: { m.setHardwareGain(c, dB: ($0 * 2).rounded() / 2) }), in: range).frame(width: 200).disabled(!c.settable)
                Text(String(format: "%.1f dB", db)).monospacedDigit()
            }
        }
    }
}
