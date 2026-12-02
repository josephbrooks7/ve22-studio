import SwiftUI
import AppKit
import Combine
import Foundation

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
    struct Preset: Codable, Identifiable { var id = UUID(); var name: String; var values: [Double]; var enabled: [Bool]; var memory: Int }
    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio")
    init(){ try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); if let data = try? Data(contentsOf: folder.appendingPathComponent("presets.json")), let p = try? JSONDecoder().decode([Preset].self, from: data) { presets = p.filter{$0.values.count == 4 && $0.enabled.count == 3} } }
    @Published var running = false
    @Published var checks = 0
    @Published var replies = 0
    @Published var page = "Pedal"
    @Published var details: [String:Double] = [:]
    @Published var types: [String:String] = [:]
    @Published var updateURL = UserDefaults.standard.string(forKey:"releaseURL").flatMap { $0.isEmpty ? nil : $0 } ?? "https://github.com/josephbrooks7/ve22-studio/releases/latest/download/manifest.json"
    @Published var updateStatus = "No release feed configured"
    private var timer: AnyCancellable?
    struct Knowledge: Codable { var menus: [String]; var slots: [String]; var identity: String?; var completed: Bool; var blocked: String; var priorRequests: Int }
    @Published var knowledge = Knowledge(menus: [], slots: [], identity: nil, completed: false, blocked: "Not started", priorRequests: 0)
    @Published var search = ""
    @Published var stage = "Ready"
    private var work: DispatchWorkItem?
    func persistKnowledge(){ do { try JSONEncoder().encode(knowledge).write(to:folder.appendingPathComponent("knowledge-v03.json"),options:.atomic) } catch {record("Knowledge save failed: \(error.localizedDescription)")} }
    func restoreKnowledge(){if let data=try? Data(contentsOf:folder.appendingPathComponent("knowledge-v03.json")),let k=try? JSONDecoder().decode(Knowledge.self,from:data){knowledge=k}}
    func finishLearning(){running=false;knowledge.completed=true;knowledge.blocked="No verified parameter or preset read command. Hardware contents remain unknown.";stage="Catalog complete; hardware reads blocked";persistKnowledge();record(stage)}
    func revealKnowledge(){NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent("knowledge-v03.json")])}

    func record(_ s:String){let line = "\(ISO8601DateFormatter().string(from: Date()))  \(s)"; log.append(line); let url=folder.appendingPathComponent("discovery-history.txt"); if !FileManager.default.fileExists(atPath:url.path){FileManager.default.createFile(atPath:url.path,contents:nil)}; if let f=try? FileHandle(forWritingTo:url){f.seekToEndOfFile();f.write(Data((line+"\n").utf8));f.closeFile()}}
    func learn(){guard !running else{return};running=true;stage="Loading documented device catalog";knowledge.menus=["MIC","DYNAMICS","HARMONY","EFFECT","ECHO","MEMORY SETTING","MEMORY WRITE","MEMORY ORDER","MEMORY INITIALIZE","MEMORY PEDAL","MANUAL PEDAL","CTL 1,2/EXP","ASSIGN","EXP HOLD","OUTPUT","LOOP","MEMORY EXTENT","DISPLAY","USB","INFO","FACTORY RESET"];knowledge.slots=(1...50).map{String(format:"P%02d",$0)}+(1...99).map{String(format:"U%02d",$0)};knowledge.priorRequests=26;knowledge.completed=false;knowledge.blocked="Checking connection";persistKnowledge();record("Catalog imported. 26 distinct previous speculative requests excluded; no verified new read commands.");stage="Verifying hardware identity";checks += 1;identify();let item=DispatchWorkItem{[weak self] in self?.finishLearning()};work=item;DispatchQueue.main.asyncAfter(deadline:.now()+5,execute:item)}
    func pause(){work?.cancel();work=nil;timer?.cancel();timer=nil;running=false;stage="Paused";persistKnowledge();record("Learning paused")}
    func checkUpdate(){UserDefaults.standard.set(updateURL,forKey:"releaseURL");guard let url=URL(string:updateURL),url.scheme=="https" else{updateStatus="Enter an HTTPS release manifest URL";return};updateStatus="Checking…";URLSession.shared.dataTask(with:url){data,_,error in DispatchQueue.main.async{guard let data=data,let release=try? JSONDecoder().decode(Release.self,from:data),let link=URL(string:release.url),link.scheme=="https" else{self.updateStatus=error?.localizedDescription ?? "Invalid release manifest";return};self.release=release;self.updateStatus=release.version.compare("0.3.0",options:.numeric) == .orderedDescending ? "Update available: \(release.version)" : "No newer release"}}.resume()}
    struct Release: Codable {let version:String;let url:String;let notes:String}
    @Published var release:Release?

    func connect(){let result = ve_open { ptr in guard let ptr = ptr else{return}; let s = String(cString:ptr); DispatchQueue.main.async { let m = Studio.shared; m.record(s); if s.hasPrefix("RX F0 7E 10 06 02 41 08 05") {m.status = "VE-22 identity verified"; m.replies += 1; m.knowledge.identity=s; m.persistKnowledge()} } }; status = result == 0 ? "MIDI connected; identity pending" : "Connection failed (\(result))"; record(status); if result == 0 {identify()} }
    func identify(){record("TX F0 7E 7F 06 01 F7");record("Send status: \(ve_identity())")}
    func save(){presets.append(Preset(name:name,values:values,enabled:enabled,memory:memory)); do {try JSONEncoder().encode(presets).write(to:folder.appendingPathComponent("presets.json"),options:.atomic);record("Local preset saved")} catch {record(error.localizedDescription)} }
    func load(_ p:Preset){values=p.values;enabled=p.enabled;memory=p.memory;name=p.name;record("Local preset loaded")}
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
 let pages=["Pedal","Harmony","Effect","Echo","Dynamics","Presets","System","Learn Device","Updates"]
 var body: some View {
 VStack(alignment:.leading,spacing:12){
 HStack{Text("VE-22 STUDIO").font(.title.bold());Text("0.3").foregroundColor(.secondary);Spacer();Text(m.status).foregroundColor(.green);Button("Reconnect"){m.connect()}}
 Text("LOCAL PREVIEW — no effect or preset changes are sent to hardware").font(.caption.bold()).foregroundColor(.orange)
 HStack(spacing:0){VStack(alignment:.leading,spacing:6){ForEach(pages,id:\.self){p in Button(action:{m.page=p}){Text(p).frame(maxWidth:.infinity,alignment:.leading).padding(9).background(m.page==p ? Color.accentColor.opacity(0.22):Color.clear).cornerRadius(6)}.buttonStyle(.plain)};Spacer()}.frame(width:145);Divider().padding(.horizontal,12)
 ScrollView{VStack(alignment:.leading,spacing:16){switch m.page {
 case "Pedal": Pedal(m:m).frame(maxWidth:800);HStack{Stepper("Local memory U\(m.memory)",value:$m.memory,in:1...99);Spacer();Button("Menu"){m.menu.toggle()}};if m.menu {ForEach(["Harmony","Effect","Echo","Dynamics","System"],id:\.self){p in Button(p){m.page=p}}}
 case "Presets": Text("Local preset library").font(.title2.bold());TextField("Preset name",text:$m.name);Button("Save local preset"){m.save()};ForEach(m.presets){p in Button(p.name+" • U\(p.memory)"){m.load(p)}};Text("Hardware factory and user presets have not been retrieved.").foregroundColor(.secondary)
 case "Learn Device": learningView()

 case "Updates": Text("Software updates").font(.title2.bold());Text("Installed version 0.3.0");TextField("HTTPS release manifest URL",text:$m.updateURL);Button("Check for updates"){m.checkUpdate()};Text(m.updateStatus);if let r=m.release {Text(r.notes);Button("Open release download"){if let u=URL(string:r.url),u.scheme=="https"{NSWorkspace.shared.open(u)}}};Text("A release feed must be configured. Downloads require manual installation; automatic installation is not enabled.").foregroundColor(.secondary);Link("Official BOSS firmware and drivers",destination:URL(string:"https://www.boss.info/global/support/by_product/ve-22/updates_drivers/")!)
 case "System": Text("System • local planning").font(.title2.bold());parameter("Phones / Line",$m.values[0]);Text("USB and footswitch hardware settings are not readable yet.")
 default: editor(m.page)
 };Spacer(minLength:12)}.frame(maxWidth:.infinity,alignment:.leading).padding(4)}
 }
 }.padding(20).frame(minWidth:900,minHeight:650).onAppear{m.restoreKnowledge();if m.status=="Disconnected"{m.connect()};if !m.updateURL.isEmpty{m.checkUpdate()}}
 }
 func learningView()->some View { VStack(alignment:.leading,spacing:12){
 Text("Learn Entire Device").font(.title2.bold());Text(m.stage);HStack{Button("Learn Entire Device"){m.learn()}.disabled(m.running);Button("Pause"){m.pause()}.disabled(!m.running);Button("Open knowledge file"){m.revealKnowledge()}.disabled(m.knowledge.slots.isEmpty);Button("Export session"){m.export()}}
 if m.running {ProgressView()};Text("Documented menus: \(m.knowledge.menus.count)  •  Known slots: \(m.knowledge.slots.count)  •  Retrieved presets: 0");Text("Identity replies: \(m.replies)  •  Verified parameter addresses: 0");Text(m.knowledge.blocked).foregroundColor(.orange)
 Text("Menu catalog — documentation only").font(.headline);Text(m.knowledge.menus.joined(separator:"  •  ")).textSelection(.enabled)
 Text("Memory inventory — names and contents not retrieved").font(.headline);TextField("Filter memory slots",text:$m.search);LazyVGrid(columns:[GridItem(.adaptive(minimum:95))]){ForEach(m.knowledge.slots.filter{m.search.isEmpty || $0.localizedCaseInsensitiveContains(m.search)},id:\.self){slot in VStack{Text(slot).font(.headline);Text("Not read").font(.caption).foregroundColor(.secondary)}.frame(maxWidth:.infinity).padding(6).background(Color.gray.opacity(0.12)).cornerRadius(5)}}
 Link("Reference manual used for catalog",destination:URL(string:"https://manuals.plus/m/b21a113516f4b9dd5fb0ad9c3a4b5a8325aa7602eed1e8b98fd652e11b94bf60")!);Text("No preset changes or speculative hardware writes are sent. Discovery stops when no verified read method is available.").foregroundColor(.secondary);Text(m.log.suffix(40).joined(separator:"\n")).font(.system(size:11,design:.monospaced)).textSelection(.enabled)
 }}
 func parameter(_ name:String,_ value:Binding<Double>)->some View{VStack(alignment:.leading){Text("\(name)  \(Int(value.wrappedValue))");Slider(value:value,in:0...100,step:1)}}
 func editor(_ page:String)->some View{VStack(alignment:.leading,spacing:16){Text(page+" editor").font(.title2.bold());Text("Concept controls • local only; ranges are not verified hardware specifications").foregroundColor(.secondary);if let i=["Harmony","Effect","Echo"].firstIndex(of:page){Toggle("Enabled",isOn:$m.enabled[i]);parameter("Level",$m.values[i+1])};ForEach(fields(page),id:\.self){key in parameter(key,Binding(get:{m.details[page+key] ?? 50},set:{m.details[page+key]=$0}))}}}
 func fields(_ page:String)->[String]{switch page{case "Harmony":return ["Balance","Humanize"];case "Effect":return ["Intensity","Tone","Mix"];case "Echo":return ["Delay time (normalized)","Feedback","Reverb mix"];default:return ["Compression","Threshold (normalized)","Output"]}}
}
