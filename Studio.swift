import SwiftUI
import AppKit
import Combine
import Foundation
import CryptoKit
import Darwin

final class Studio: ObservableObject {
    static let shared = Studio()
    @Published var status = "Disconnected"
    @Published var log: [String] = []
    @Published var values = [50.0,50,50,50]
    @Published var enabled = [false,false,false]
    @Published var memory = 1
    @Published var menu = false
    @Published var presets: [Preset] = []
    @Published var name = "My vocal preset"
    struct Preset: Codable, Identifiable { var id = UUID(); var name: String; var values: [Double]; var enabled: [Bool]; var memory: Int; var details: [String: Double]?; var types: [String: String]? }
    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio")
    init(){ try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); if let data = try? Data(contentsOf: folder.appendingPathComponent("presets.json")), let p = try? JSONDecoder().decode([Preset].self, from: data) { presets = p.filter{$0.values.count == 4 && $0.enabled.count == 3} } }
    @Published var running = false
    @Published var checks = 0
    @Published var replies = 0
    @Published var page = "Pedal"
    @Published var details: [String:Double] = [:]
    @Published var types: [String:String] = [:]
    let installedVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.3.6"
    let updateURL = "https://github.com/josephbrooks7/ve22-studio/releases/latest/download/manifest.json"
    @Published var updateStatus = "No release feed configured"
    private var connectionMonitor: AnyCancellable?
    struct Knowledge: Codable { var menus: [String]; var slots: [String]; var identity: String?; var completed: Bool; var blocked: String; var priorRequests: Int }
    @Published var knowledge = Knowledge(menus: [], slots: [], identity: nil, completed: false, blocked: "Not started", priorRequests: 0)
    @Published var search = ""
    @Published private(set) var memoryNames = UserDefaults.standard.dictionary(forKey: "VE22UserMemoryNames") as? [String: String] ?? [:]

    func saveMemoryName(_ name: String, for slot: String) {
        guard slot.hasPrefix("U") else { return }
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        memoryNames[slot] = cleaned.isEmpty ? nil : cleaned
        UserDefaults.standard.set(memoryNames, forKey: "VE22UserMemoryNames")
    }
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
    func learn(){guard !running, identityRequest == nil, observationStart == nil else{return};running=true;stage="Loading documented device catalog";knowledge.menus=["MIC","DYNAMICS","HARMONY","EFFECT","ECHO","MEMORY SETTING","MEMORY WRITE","MEMORY ORDER","MEMORY INITIALIZE","MEMORY PEDAL","MANUAL PEDAL","CTL 1,2/EXP","ASSIGN","EXP HOLD","OUTPUT","LOOP","MEMORY EXTENT","DISPLAY","USB","INFO","FACTORY RESET"];knowledge.slots=(1...50).map{String(format:"P%02d",$0)}+(1...99).map{String(format:"U%02d",$0)};knowledge.priorRequests=26;knowledge.completed=false;knowledge.blocked="Checking connection";persistKnowledge();record("Catalog imported. 26 distinct previous speculative requests excluded; no verified new read commands.");stage="Verifying hardware identity";identify()}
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
    }
    func save(){presets.append(Preset(name:name,values:values,enabled:enabled,memory:memory,details:details.filter { !$0.key.hasPrefix("System/") && $0.key != "Echo/master" },types:types.filter { !$0.key.hasPrefix("System/") })); do {try JSONEncoder().encode(presets).write(to:folder.appendingPathComponent("presets.json"),options:.atomic);record("Local preset saved")} catch {record(error.localizedDescription)} }
    func load(_ p:Preset){values=p.values;enabled=p.enabled;memory=p.memory;name=p.name;details=details.filter { $0.key.hasPrefix("System/") || $0.key == "Echo/master" };details.merge(p.details ?? [:]) { _, saved in saved };types=types.filter { $0.key.hasPrefix("System/") };types.merge(p.types ?? [:]) { _, saved in saved };record("Local preset loaded")}
    func export(){let url=folder.appendingPathComponent("diagnostic-\(Int(Date().timeIntervalSince1970)).txt");do{try log.joined(separator:"\n").write(to:url,atomically:true,encoding:.utf8);NSWorkspace.shared.activateFileViewerSelecting([url])}catch{record(error.localizedDescription)}}
}
struct Pedal: View {
    @ObservedObject var m:Studio
    let photo = NSImage(contentsOf:Bundle.main.url(forResource:"Pedal",withExtension:"jpg")!)!
    var body: some View { GeometryReader { g in
        let w=g.size.width; let h=g.size.height
        ZStack {
            Image(nsImage:photo).resizable().frame(width:w,height:h)
            VStack(alignment:.leading,spacing:4){Text(m.menu ? "LOCAL MENU" : String(format:"U%02d",m.memory)).font(.system(size:w*0.038,weight:.bold,design:.monospaced));Text(m.menu ? "Editor preview" : "LOCAL PREVIEW").font(.system(size:w*0.014,design:.monospaced));Text("H \(Int(m.values[1]))  F \(Int(m.values[2]))  E \(Int(m.values[3]))").font(.system(size:w*0.017,design:.monospaced))}.foregroundColor(.cyan).frame(width:w*0.23,height:h*0.27).background(Color.black).position(x:w*0.371,y:h*0.267)
            knob(0,0.15,0.15,w,h); knob(1,0.595,0.325,w,h);knob(2,0.732,0.325,w,h);knob(3,0.865,0.325,w,h)
            Button(action:{m.memory=m.memory%99+1}){Color.clear}.buttonStyle(.plain).frame(width:w*0.075,height:h*0.12).position(x:w*0.595,y:h*0.16).help("Next local memory")
            Button(action:{m.menu=false}){Color.clear}.buttonStyle(.plain).frame(width:w*0.05,height:h*0.07).position(x:w*0.75,y:h*0.18).help("Exit local menu")
            Button(action:{m.menu.toggle()}){Color.clear}.buttonStyle(.plain).frame(width:w*0.05,height:h*0.07).position(x:w*0.83,y:h*0.18).help("Local menu")
            ForEach(0..<3){i in Button(action:{m.enabled[i].toggle()}){Circle().strokeBorder(m.enabled[i] ? Color.cyan : Color.clear,lineWidth:5).background(Circle().fill(Color.black.opacity(0.001)))}.buttonStyle(.plain).frame(width:w*0.145,height:w*0.145).position(x:w*[0.15,0.51,0.86][i],y:h*0.79).help("Toggle local effect")}
        }
    }.aspectRatio(805.0/515.0,contentMode:.fit) }
    func knob(_ i:Int,_ x:Double,_ y:Double,_ w:CGFloat,_ h:CGFloat)->some View { ZStack {Circle().fill(LinearGradient(colors:[Color.gray,Color.black],startPoint:.topLeading,endPoint:.bottomTrailing));Capsule().fill(Color.white).frame(width:3,height:w*0.022).offset(y:-w*0.025).rotationEffect(.degrees(-135+270*m.values[i]/100));Circle().trim(from:0,to:m.values[i]/100).stroke(Color.cyan.opacity(0.85),lineWidth:3).rotationEffect(.degrees(-90))}.frame(width:w*0.085,height:w*0.085).contentShape(Circle()).gesture(DragGesture(minimumDistance:0).onChanged{v in m.values[i]=min(100,max(0,m.values[i]-Double(v.translation.height)*0.008))}).position(x:w*x,y:h*y).help("Drag vertically to adjust local value") }
}
struct OldContent:View {
    @ObservedObject var m=Studio.shared
    var body:some View { VStack(alignment:.leading,spacing:12){HStack{Text("VE-22 Studio").font(.largeTitle.bold());Spacer();Text(m.status).foregroundColor(.secondary);Button("Connect / Refresh"){m.connect()};Button("Identify"){m.identify()}};Text("LOCAL PREVIEW • Effect changes are not sent to hardware").font(.caption.bold()).foregroundColor(.orange)
        HStack(alignment:.top,spacing:18){Pedal(m:m).frame(minWidth:420,maxWidth:800); VStack(alignment:.leading){Text("Local editor").font(.title2.bold());Stepper("Memory U\(m.memory)",value:$m.memory,in:1...99);ForEach(0..<4){i in VStack(alignment:.leading){Text(["Phones / Line","Harmony","Effect","Echo"][i]+"  \(Int(m.values[i]))");Slider(value:$m.values[i],in:0...100)}};ForEach(0..<3){i in Toggle(["Harmony","Effect","Echo"][i],isOn:$m.enabled[i])};Divider();TextField("Preset name",text:$m.name);Button("Save local preset"){m.save()};ScrollView{ForEach(m.presets){p in Button(p.name){m.load(p)}.frame(maxWidth:.infinity,alignment:.leading)}}.frame(maxHeight:100)}.frame(width:240)}
        Divider();HStack{Text("Hardware diagnostics").font(.headline);Spacer();Button("Export log"){m.export()}};ScrollView{Text(m.log.joined(separator:"\n")).font(.system(size:11,design:.monospaced)).frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled)}.frame(minHeight:90,maxHeight:150)
    }.padding(20).frame(minWidth:760,minHeight:620).onAppear{m.connect()} }
}
@main struct VE22App:App {var body:some Scene {WindowGroup{Dashboard()}}}
struct Dashboard: View {
 @ObservedObject var m=Studio.shared
 @State private var presetSearch = ""
 @State private var namedSlot = ""
 @State private var slotName = ""
 let pages=["Pedal","Harmony","Effect","Echo","Dynamics","Memory Setting","Presets","System","Learn Device","Updates"]
 var body: some View {
 VStack(alignment:.leading,spacing:12){
 HStack{Text("VE-22 STUDIO").font(.title.bold());Text(m.installedVersion).foregroundColor(.secondary);Spacer();Text(m.status).foregroundColor(.green);Button("Reconnect"){m.connect()}.disabled(m.observationStart != nil)}
 Text("LOCAL PREVIEW — no effect or preset changes are sent to hardware").font(.caption.bold()).foregroundColor(.orange)
 HStack(spacing:0){VStack(alignment:.leading,spacing:6){ForEach(pages,id:\.self){p in Button(action:{m.page=p}){Text(p).frame(maxWidth:.infinity,alignment:.leading).padding(9).background(m.page==p ? Color.accentColor.opacity(0.22):Color.clear).cornerRadius(6)}.buttonStyle(.plain)};Spacer()}.frame(width:145);Divider().padding(.horizontal,12)
 ScrollView{VStack(alignment:.leading,spacing:16){switch m.page {
 case "Pedal": Pedal(m:m).frame(maxWidth:800);HStack{Stepper("Local memory U\(m.memory)",value:$m.memory,in:1...99);Spacer();Button("Menu"){m.menu.toggle()}};if m.menu {ForEach(["Harmony","Effect","Echo","Dynamics","Memory Setting","System"],id:\.self){p in Button(p){m.page=p}}}
 case "Presets": presetLibrary()
 case "Learn Device": learningView()

 case "Updates":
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
  Link("Official BOSS firmware and drivers",destination:URL(string:"https://www.boss.info/global/support/by_product/ve-22/updates_drivers/")!)
 case "System": editor("System")
 default: editor(m.page)
 };Spacer(minLength:12)}.frame(maxWidth:.infinity,alignment:.leading).padding(4)}
 }
 }.padding(20).frame(minWidth:900,minHeight:650).onAppear{m.startConnectionMonitor();if !m.updateURL.isEmpty{m.checkUpdate()}}
 }
 func learningView()->some View { VStack(alignment:.leading,spacing:12){
 Group { Text("Hardware discovery").font(.title2.bold());Text(m.stage);HStack{Button("Check connection and load catalog"){m.learn()}.disabled(m.running || m.checkingIdentity || m.observationStart != nil);Button("Pause"){m.pause()}.disabled(!m.running);Button("Open knowledge file"){m.revealKnowledge()}.disabled(m.knowledge.slots.isEmpty);Button("Export session"){m.export()}}
 if m.running {ProgressView()};Text("Documented menus: \(m.knowledge.menus.count)  •  Known slots: \(m.knowledge.slots.count)  •  Retrieved presets: 0");Text("Identity replies: \(m.replies)  •  Verified parameter addresses: 0");Text(m.knowledge.blocked).foregroundColor(.orange)
 }
 memoryObservation()
 Group { Text("Menu catalog — documentation only").font(.headline);Text(m.knowledge.menus.joined(separator:"  •  ")).textSelection(.enabled)
 Text("Memory inventory").font(.headline)
 TextField("Search slot, name, or category", text: $m.search)
 ForEach(VE22MemoryCatalog.slots.filter { matchesMemory($0, query: m.search) }, id: \.self) { slot in
  memoryRow(slot)
 }
 }
 Group { Link("Reference manual used for catalog",destination:URL(string:"https://manuals.plus/m/b21a113516f4b9dd5fb0ad9c3a4b5a8325aa7602eed1e8b98fd652e11b94bf60")!);Text("No preset changes or speculative hardware writes are sent. Discovery stops when no verified read method is available.").foregroundColor(.secondary);Text(m.log.suffix(40).joined(separator:"\n")).font(.system(size:11,design:.monospaced)).textSelection(.enabled) }
 }}
 private func presetLibrary() -> some View {
  VStack(alignment: .leading, spacing: 12) {
   Text("Saved presets").font(.title2.bold())
   TextField("Preset name", text: $m.name)
   Button("Save local preset") { m.save() }
   ForEach(m.presets) { preset in
    Button("\(preset.name) • \(String(format: "U%02d", preset.memory))") { m.load(preset) }
   }
   Divider()
   Text("Memory catalog").font(.title2.bold())
   Text("Factory names come from the BOSS sound list. Preset settings have not been read from your pedal.")
    .foregroundColor(.secondary)
   TextField("Search slot, name, or category", text: $presetSearch)
   if !namedSlot.isEmpty {
    HStack {
     Text(namedSlot)
     TextField("Local name (blank clears it)", text: $slotName)
      .onSubmit { saveSlotName() }
     Button("Save name") { saveSlotName() }
     Button("Cancel") { namedSlot = "" }
    }
   }
   LazyVStack(alignment: .leading, spacing: 8) {
    ForEach(VE22MemoryCatalog.slots.filter { matchesMemory($0, query: presetSearch) }, id: \.self) { slot in
     HStack {
      memoryRow(slot)
      Spacer()
      if slot.hasPrefix("U") {
       Button("Edit local name") {
        namedSlot = slot
        slotName = m.memoryNames[slot] ?? ""
       }
      }
     }
    }
   }
  }
 }

 private func saveSlotName() {
  m.saveMemoryName(slotName, for: namedSlot)
  namedSlot = ""
 }

 private func matchesMemory(_ slot: String, query: String) -> Bool {
  let terms = query.trimmingCharacters(in: .whitespacesAndNewlines)
  let reference = VE22MemoryCatalog.factory[slot]
  return terms.isEmpty || [slot, m.memoryNames[slot] ?? "", reference?.name ?? "", reference?.category ?? ""]
   .contains { $0.localizedCaseInsensitiveContains(terms) }
 }

 private func memoryRow(_ slot: String) -> some View {
  let reference = VE22MemoryCatalog.factory[slot]
  let name = m.memoryNames[slot] ?? reference?.name ?? "Name unavailable"
  return VStack(alignment: .leading, spacing: 3) {
   HStack(alignment: .firstTextBaseline, spacing: 12) {
    Text(slot).font(.system(.body, design: .monospaced)).frame(width: 36, alignment: .leading)
    Text(name)
    if m.memoryNames[slot] != nil {
     Text("Local name").font(.caption).foregroundColor(.secondary)
    } else if let reference = reference {
     Text("\(reference.category) • BOSS factory name").font(.caption).foregroundColor(.secondary)
    }
   }
   if let summary = VE22MemoryCatalog.photoSummary[slot] {
    Text(summary).font(.caption).foregroundColor(.secondary).padding(.leading, 48)
   }
  }
 }

 func memoryObservation() -> some View {
  VStack(alignment: .leading, spacing: 8) {
   Text("Automatic MIDI monitoring").font(.headline)
   Text("\(m.packetsReceived) incoming packets outside identity checks. Monitoring starts when the pedal connects.")
   Text("Label an example").font(.headline)
   Text("To label an example, start a sample, change one memory, and enter the transition shown on the pedal. Repeat the same transition to check for a matching message.")
   TextField("Observed transition, e.g. U01 → U02", text: $m.observationLabel)
   if m.observationStart == nil {
    Button("Start labeled sample") { m.startMemoryObservation() }
     .disabled(m.checkingIdentity || !m.midiConnected)
   } else {
    Button("Finish labeled sample") { m.finishMemoryObservation() }
   }
   Text(m.observationResult)
  }
 }

 func editor(_ page: String) -> some View {
  let variants = VE22Controls.types[page] ?? []
  let selected = m.types[page] ?? variants.first ?? ""
  return VStack(alignment: .leading, spacing: 14) {
   Text(page).font(.title2.bold())
   Text("BOSS control reference • local preview").foregroundColor(.secondary)
   if let index = ["Harmony", "Effect", "Echo"].firstIndex(of: page) {
    Toggle("Enabled", isOn: $m.enabled[index])
   }
   if !variants.isEmpty {
    Picker("Type", selection: Binding(get: { selected }, set: { m.types[page] = $0 })) {
     ForEach(variants, id: \.self) { Text($0).tag($0) }
    }
   }
   ForEach(VE22Controls.common(page)) { field in
    if field.id == "harmonyLevel" {
     control(field, value: $m.values[1])
    } else if field.id == "echoLevel" {
     control(field, value: $m.values[3])
    } else {
     catalogControl(field, page: page)
    }
   }
   ForEach(VE22Controls.fields(page, selected)) { field in
    catalogControl(field, page: "\(page)/\(selected)")
   }
  }
 }

 private func catalogControl(_ field: VE22Control, page: String) -> some View {
  let key = "\(page)/\(field.id)"
  return control(field, value: Binding(
   get: { m.details[key] ?? field.initial },
   set: { m.details[key] = $0 }
  ))
 }

 @ViewBuilder
 private func control(_ field: VE22Control, value: Binding<Double>) -> some View {
  if let choices = field.choices {
   Picker(field.label, selection: value) {
    ForEach(choices.indices, id: \.self) { index in
     Text(choices[index]).tag(Double(index))
    }
   }
  } else {
   VStack(alignment: .leading, spacing: 4) {
    Text("\(field.label)  \(field.display(value.wrappedValue))")
    Slider(value: value, in: field.range, step: field.step)
     .accessibilityLabel(field.label)
   }
  }
 }
}

private struct VE22Control: Identifiable {
 let id: String
 let label: String
 let range: ClosedRange<Double>
 let step: Double
 let initial: Double
 let choices: [String]?
 let unit: String

 static func number(_ label: String, _ range: ClosedRange<Double> = 0...100,
                    initial: Double? = nil, step: Double = 1, unit: String = "",
                    id: String? = nil) -> Self {
  Self(id: id ?? label, label: label, range: range, step: step,
       initial: initial ?? range.lowerBound, choices: nil, unit: unit)
 }

 static func choice(_ label: String, _ values: [String]) -> Self {
  Self(id: label, label: label, range: 0...1, step: 1, initial: 0, choices: values, unit: "")
 }

 func display(_ value: Double) -> String {
  if unit == "off", value == 0 { return "Off" }
  if unit == "pan" {
   if value == 0 { return "Center" }
   return "\(value < 0 ? "L" : "R")\(Int(abs(value)))"
  }
  if unit == "sample" { return "1/\(Int(value))" }
  let number = step == 1 ? String(Int(value)) : String(format: "%.1f", value)
  return unit.isEmpty || unit == "off" ? number : "\(number) \(unit)"
 }
}

private enum VE22Controls {
 typealias Field = VE22Control
 static let types: [String: [String]] = [
  "Harmony": ["Double", "Triple", "↓4", "↑3", "↓4 + Double", "↑3 + Double", "↓6, ↓4", "↑3, ↓4", "↑3, ↑5", "Manual"],
  "Effect": ["Pitch Correct", "Short Delay", "Chorus", "Flanger", "Phaser", "Vibrato", "Distortion", "Distortion + Chorus", "Distortion + Flanger", "Distortion + Phaser", "Ring Mod", "Slicer", "Radio", "Lo-Fi"],
  "Echo": ["Ambience", "Room", "Hall", "Plate", "Delay", "Delay + Ambience", "Delay + Room", "Delay + Hall", "Delay + Plate"]
 ]

 static let keys = ["C/Am", "D♭/B♭m", "D/Bm", "E♭/Cm", "E/C♯m", "F/Dm", "F♯/D♯m", "G/Em", "A♭/Fm", "A/F♯m", "B♭/Gm", "B/G♯m"]
 static let notes = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
 static let offOn = ["Off", "On"]
 static let depth = ["Off", "Light", "Normal", "Deep"]

 static func common(_ page: String) -> [Field] {
  switch page {
  case "Harmony": return [.choice("Key", keys), .number("Harmony level", id: "harmonyLevel"), .number("Direct level", initial: 100)]
  case "Echo": return [.number("Memory echo level", id: "echoLevel"), .number("Master echo level (all memories)", initial: 50, id: "master")]
  case "Dynamics":
   return [.choice("Dynamics", offOn)] + ["Enhance", "Compressor", "De-esser", "Noise suppressor"].map { .number($0, unit: "off") }
    + [.number("EQ level", -15...15, initial: 0, unit: "dB"),
       .number("Low gain", -15...15, initial: 0, unit: "dB"),
       .number("Mid gain", -15...15, initial: 0, unit: "dB"),
       .choice("Mid frequency", [160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000].map { "\($0) Hz" }),
       .number("High gain", -15...15, initial: 0, unit: "dB")]
  case "Memory Setting":
   return [.number("Memory volume", initial: 100), .number("Output level", 0...200, initial: 100), .number("Tempo", 40...250, initial: 120, unit: "BPM"), .choice("BPM hold", offOn)]
  case "System":
   return [.choice("Mic gain", ["Low", "High"]), .choice("Mic low cut", offOn), .choice("Harmony note sensitivity", ["Low", "Mid", "High"]), .choice("USB mode", ["Vendor", "Generic"])]
  default: return []
  }
 }

 static func fields(_ page: String, _ type: String) -> [Field] {
  switch page {
  case "Harmony": return harmony(type)
  case "Effect": return effect(type)
  case "Echo":
   if type == "Delay" { return delay }
   if type.hasPrefix("Delay +") { return delay + reverb }
   return reverb
  default: return []
  }
 }

 static func harmony(_ type: String) -> [Field] {
  let voices: [String]
  switch type {
  case "Double": voices = ["Voice 1"]
  case "Triple", "Manual": voices = ["Voice 1", "Voice 2"]
  default: voices = type.components(separatedBy: type.contains(" + ") ? " + " : ", ")
  }
  return voices.flatMap { voice -> [Field] in
   let base: [Field] = [.number("\(voice) pan", -100...100, initial: 0, unit: "pan"),
                        .number("\(voice) level"), .choice("\(voice) doubling depth", depth)]
   guard type == "Manual" else { return base }
   return [.choice("\(voice) interval", ["↓ Octave", "↓6", "↓5", "↓4", "↓3", "Unison", "↑3", "↑4", "↑5", "↑6", "↑ Octave"])]
    + base + [.number("\(voice) delay", 0...10), .number("\(voice) accuracy", 0...10),
              .number("\(voice) vibrato", -10...10, initial: 0),
              .number("\(voice) formant", -50...50, initial: 0), .number("\(voice) tone", -50...50, initial: 0)]
  }
 }

 static let distortion: [Field] = [.number("Distortion gain"), .number("Distortion tone", -50...50, initial: 0),
                                   .number("Distortion level"), .number("Distortion direct level")]
 static let chorus: [Field] = [.choice("Chorus mode", ["Mono", "Stereo"]), .number("Chorus rate"),
                               .number("Chorus depth"), .number("Chorus level"),
                               .number("Chorus pre-delay", 0...40, step: 0.1, unit: "ms"), .number("Chorus direct level")]
 static func modulation(_ name: String) -> [Field] {
  [.number("\(name) rate"), .number("\(name) depth"), .number("\(name) resonance"),
   .number("\(name) center"), .number("\(name) effect level"), .number("\(name) direct level")]
 }

 static func effect(_ type: String) -> [Field] {
  switch type {
  case "Pitch Correct":
   return [.choice("Mode", ["Soft", "Hard", "Electric", "Robot", "Flat"]),
           .choice("Scale", ["Chromatic", "Key"]), .choice("Key", keys), .choice("Robot note", notes),
           .number("Speed", 0...10), .number("Formant", -50...50, initial: 0),
           .number("Shift", -12...12, initial: 0, unit: "semitones"),
           .number("Tone", -50...50, initial: 0), .number("Stability", -10...10, initial: 0)]
  case "Short Delay": return [.number("Delay time", 1...100, unit: "ms"), .number("Feedback"), .number("Effect level", 0...120)]
  case "Chorus": return chorus
  case "Flanger", "Phaser": return modulation(type)
  case "Vibrato": return [.number("Rate"), .number("Depth"), .choice("Trigger", offOn), .number("Rise time"), .number("Level")]
  case "Distortion": return distortion
  case "Distortion + Chorus": return distortion + chorus
  case "Distortion + Flanger": return distortion + modulation("Flanger")
  case "Distortion + Phaser": return distortion + modulation("Phaser")
  case "Ring Mod": return [.choice("Mode", ["Normal", "Intelligent"]), .number("Frequency"), .number("Effect level"), .number("Direct level")]
  case "Slicer": return [.number("Pattern", 1...20), .number("Rate"), .number("Duty", 1...99), .number("Depth"), .number("Attack"), .choice("Trigger", offOn)]
  case "Radio": return [.number("Lo-Fi", 1...10), .number("Level")]
  case "Lo-Fi": return [.number("Bit depth", 1...32, initial: 32, unit: "bit"), .number("Sample division", 1...32, unit: "sample"), .number("Balance")]
  default: return []
  }
 }

 static let delay: [Field] = [.choice("Delay type", ["Single", "Pan"]), .number("Delay time", 1...2000, unit: "ms"),
                              .number("Delay feedback"), .number("Delay level", 0...120)]
 static let reverb: [Field] = [.number("Reverb time", 0.1...10, step: 0.1, unit: "s"),
                               .number("Reverb pre-delay", 0...500, unit: "ms"),
                               .number("Density", 0...10), .number("Reverb level")]
}

private enum VE22MemoryCatalog {
 static let slots = (1...99).map { String(format: "U%02d", $0) } + (1...50).map { String(format: "P%02d", $0) }
 // BOSS VE-22 Parameter Guide, Sound list, p. 15. Only slot/name pairs explicitly listed there.
 static let publishedUserFactory: [String: (category: String, name: String)] = [
  "U01": ("HARMONY", "↓4 HARMONY"),
  "U02": ("HARMONY", "↑3, ↓4 HARMONY"),
  "U03": ("HARMONY", "TRIPLE VOICE"),
  "U04": ("ECHO", "CATHEDRAL"),
  "U05": ("ECHO", "HAZY WRAPPED"),
  "U06": ("MUSIC", "UK GARAGE"),
  "U07": ("MUSIC", "HYPER POP"),
  "U08": ("EFFECT", "FLANGER"),
  "U09": ("EFFECT", "DIST+FLANGER"),
  "U10": ("SFX", "ROBOT"),
  "U11": ("SFX", "RING MOD"),
  "U12": ("SFX", "HAUNTED"),
  "U13": ("HARMONY", "↑3 HARMONY"),
  "U14": ("HARMONY", "↓6, ↓4 HARMONY"),
  "U15": ("HARMONY", "↑3, ↑5 HARMONY"),
  "U16": ("HARMONY", "↑3, ↑5 ELECTRIC"),
  "U17": ("HARMONY", "DOUBLE VOICE"),
  "U18": ("HARMONY", "6 VOICE"),
  "U19": ("HARMONY", "↓4 + DOUBLE"),
  "U20": ("HARMONY", "↑3 + DOUBLE"),
  "U21": ("ECHO", "ROCK"),
  "U22": ("ECHO", "POP"),
  "U23": ("ECHO", "BALLAD"),
  "U24": ("ECHO", "OLDIES"),
  "U25": ("ECHO", "ROOM"),
  "U26": ("ECHO", "HALL"),
  "U27": ("ECHO", "ARENA"),
  "U28": ("ECHO", "SNOWY"),
  "U29": ("ECHO", "CAVE"),
  "U30": ("MUSIC", "HIP HOP"),
  "U31": ("MUSIC", "BEAT BOX"),
  "U32": ("MUSIC", "RAP"),
  "U33": ("MUSIC", "TRAP"),
  "U34": ("MUSIC", "DIGICORE"),
  "U35": ("EFFECT", "LIGHT ENHANCE"),
  "U36": ("EFFECT", "BRIGHT ENHANCE"),
  "U37": ("EFFECT", "VIBRATO"),
  "U38": ("EFFECT", "CHORUS"),
  "U39": ("EFFECT", "PHASER"),
  "U40": ("EFFECT", "DISTORTION"),
  "U41": ("EFFECT", "PITCH CORRECT"),
  "U42": ("EFFECT", "CHROMATIC"),
  "U43": ("INSTRUMENT", "HARMONICA"),
  "U44": ("INSTRUMENT", "HORN SOLO"),
  "U45": ("INSTRUMENT", "HORN SOLO 2"),
  "U46": ("SFX", "RADIO"),
  "U47": ("SFX", "LO-FI"),
  "U48": ("SFX", "SLICER"),
  "U49": ("SFX", "HIGH to LOW"),
  "U50": ("SFX", "LOW to HIGH")
 ]

 // The BOSS sound-list note maps preset memories P01–P50 to the factory
 // sounds listed for U01–U50. The supplied pedal photos confirm P01–P04.
 static let factory: [String: (category: String, name: String)] = {
  var result = publishedUserFactory
  for number in 1...50 {
   let user = String(format: "U%02d", number)
   let preset = String(format: "P%02d", number)
   result[preset] = publishedUserFactory[user]
  }
  return result
 }()

 // Settings visible on the play screens in the supplied P01–P04 photos.
 // These are summary-screen values, not complete preset dumps.
 static let photoSummary: [String: String] = [
  "P01": "↓4 • Key C/Am  |  Chorus depth 25  |  Hall level 50",
  "P02": "↑3, ↓4 • Key C/Am  |  Chorus depth 25  |  Hall level 50",
  "P03": "Triple • Voice 1 depth Light  |  Chorus depth 25  |  Hall level 50",
  "P04": "↓4 • Key C/Am  |  Chorus depth 25  |  DL+Hall level 50"
 ]
}
