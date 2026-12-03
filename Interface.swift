import SwiftUI
import AppKit
import UniformTypeIdentifiers

// The app window: grouped sidebar, header with the current preset and quick
// actions, and the Presets page for browsing, building, importing,
// exporting and sending presets.

@main struct VE22App: App {
    var body: some Scene {
        WindowGroup { Dashboard().preferredColorScheme(.dark) }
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
        .onAppear {
            if m.page == "Memories" { m.page = "Play" }
            m.startConnectionMonitor()
            m.checkUpdate()
            m.shareOnLaunch()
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

    private var userSlots: [String] { VE22Catalog.slots.filter { $0.hasPrefix("U") } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save preset").font(.title3.bold())
            TextField("Name", text: $name).textFieldStyle(.roundedBorder)
            Picker("Save to", selection: $slot) {
                ForEach(userSlots, id: \.self) { s in Text("\(s)   \(m.device.memories[s]?.name ?? "")").tag(s) }
            }
            Text("Up to \(VE22Device.nameLength) characters. Saving replaces what's in that slot in the app.").font(.caption).foregroundColor(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    m.device.write(to: slot, name: name)
                    m.scheduleSave()
                    isPresented = false
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            name = m.device.buffer.name
            slot = m.device.current.hasPrefix("U") ? m.device.current
                : (userSlots.first { m.device.memories[$0]?.origin == .initialized } ?? "U51")
        }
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

    private var visible: [VE22Plugin] {
        m.plugins.filter { p in
            (format == "All" || p.format.rawValue == format) &&
            (query.isEmpty || [p.name, p.vendor, p.category].contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            library.frame(width: 360)
            chainList
        }
        .onAppear { if m.plugins.isEmpty { m.scanPlugins() } }
    }

    private var library: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Installed plug-ins").font(.headline)
                Spacer()
                Button(action: { m.scanPlugins() }) { Label(m.scanning ? "Scanning…" : "Scan", systemImage: "arrow.clockwise") }
                    .disabled(m.scanning)
            }
            TextField("Search name, maker or type", text: $query)
            Picker("Format", selection: $format) {
                ForEach(["All", "AU", "VST3"], id: \.self) { Text($0).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            Text("\(visible.count) shown. Scans /Library/Audio/Plug-Ins (Components and VST3) and the same folders in your user Library, plus AUv3 plug-ins from apps.")
                .font(.caption2).foregroundColor(.secondary)
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(visible) { plugin in
                    PluginRow(m: m, plugin: plugin)
                }
            }
        }
    }

    private var chainList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Your chain").font(.headline)
                Spacer()
                Button(action: { m.loadChainFile() }) { Label("Open…", systemImage: "folder") }
                Button(action: { m.saveChainFile() }) { Label("Save…", systemImage: "square.and.arrow.down") }
            }
            stage("Input", "mic", m.audioRunning ? m.audioStatus : "Start audio on the Audio page to hear the chain")
            ForEach(m.chain.filter { $0.position == .before }) { ChainSlotRow(m: m, item: $0) }
            stage(m.audioMode == .pedal ? "VE-22 pedal" : (m.audioMode == .virtual ? "Virtual VE-22" : "VE-22 (off in Direct mode)"),
                  "slider.horizontal.3", "\(m.device.current) \(m.device.buffer.name)")
            ForEach(m.chain.filter { $0.position == .after }) { ChainSlotRow(m: m, item: $0) }
            stage("Output", "headphones", "")
            if !m.chainStatus.isEmpty { Text(m.chainStatus).font(.caption).foregroundColor(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stage(_ title: String, _ icon: String, _ detail: String) -> some View {
        HStack {
            Image(systemName: icon).frame(width: 20)
            Text(title).bold()
            Text(detail).font(.caption).foregroundColor(.secondary).lineLimit(1)
            Spacer()
        }
        .padding(8)
        .background(Color.accentColor.opacity(0.12))
        .cornerRadius(8)
    }
}

struct PluginRow: View {
    @ObservedObject var m: Studio
    let plugin: VE22Plugin

    var body: some View {
        HStack(alignment: .top) {
            Text(plugin.format.rawValue).font(.caption2.bold()).padding(.horizontal, 4).padding(.vertical, 1)
                .background(plugin.format == .au ? Color.blue.opacity(0.2) : Color.purple.opacity(0.2)).cornerRadius(3)
            VStack(alignment: .leading, spacing: 1) {
                Text(plugin.name).lineLimit(1)
                Text([plugin.vendor, plugin.category, plugin.version].filter { !$0.isEmpty }.joined(separator: " • "))
                    .font(.caption2).foregroundColor(.secondary).lineLimit(1)
            }
            Spacer()
            if plugin.hostable {
                Menu("Add") {
                    Button("Before the VE-22") { m.addToChain(plugin, .before) }
                    Button("After the VE-22") { m.addToChain(plugin, .after) }
                }
                .frame(width: 70)
            } else {
                Text("Hosting soon").font(.caption2).foregroundColor(.secondary)
                    .help("VST3 plug-ins are found and listed. Running them in the chain comes in the next update; use the AU version of the same plug-in for now.")
            }
        }
        .padding(6)
        .background(Color.secondary.opacity(0.06))
        .cornerRadius(6)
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
        default: BlockEditor(m: m, block: m.page)
        }
    }
}
