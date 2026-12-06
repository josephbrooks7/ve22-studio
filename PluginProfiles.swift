import AppKit

// Plug-in compatibility profiles (Dec 5): one record per plug-in (by its id), in
// ~/Documents/VE22 Studio/plugin-profiles.json. What the app worked out about a plug-in's window — how it's made
// bigger (sharp / magnify / native), its own size, its own size steps, the shape setting — so it's never worked out
// twice, plus the plug-in version it was learnt with (a plug-in update throws the window facts away and they're
// learnt again), how long its window took to open, and problems seen. Kept apart from the plug-in's audio
// settings (those live in the chain). Never touched on the audio thread: main thread only, written off it.

struct PluginProfile: Codable {
    var name = ""
    var vendor = ""
    /// The plug-in's version (Audio Unit component version) the window facts were learnt with.
    var version: Int?
    /// mode, size, native, base, shape (see PluginSizing).
    var values: [String: String] = [:]
    var opens = 0
    /// Milliseconds from asking for the window to it being on screen: the first time, and the latest.
    var firstOpenMs: Int?
    var lastOpenMs: Int?
    var problems: [String] = []
    var lastUsed: Date?
}

enum PluginProfiles {
    /// Bump when the meaning of a stored value changes: older files are then started afresh.
    static let format = 1
    private struct File: Codable { var format: Int; var profiles: [String: PluginProfile] }

    /// Test runs use their own file, so your profiles are never touched by a test. Switching files forgets
    /// anything already loaded, so a test never sees (or writes back) your profiles.
    static var overrideURL: URL? {
        didSet { cache = nil }
    }
    static var url: URL {
        overrideURL ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio/plugin-profiles.json")
    }

    private static var cache: [String: PluginProfile]?
    private static var saveQueued = false
    private static let writer = DispatchQueue(label: "ve22.pluginprofiles", qos: .utility)

    static var all: [String: PluginProfile] {
        if let c = cache { return c }
        var loaded: [String: PluginProfile] = [:]
        if let d = try? Data(contentsOf: url) {
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            if let f = try? dec.decode(File.self, from: d), f.format == format { loaded = f.profiles }
            else {
                // Unreadable or from another format: kept aside, started afresh (never shown stale).
                try? FileManager.default.removeItem(at: url.appendingPathExtension("bad"))
                try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("bad"))
                PluginLog.note("profiles: unreadable file set aside, starting afresh")
            }
        }
        cache = loaded
        if loaded.isEmpty && overrideURL == nil { migrate() }
        return cache ?? [:]
    }

    /// The window facts kept in UserDefaults before Dec 5 (0.21.32–0.21.35) move into the profiles once.
    private static func migrate() {
        let old = ["mode": "VE22PluginMode2", "size": "VE22PluginSize2", "native": "VE22PluginNative2", "base": "VE22PluginBase2"]
        var moved = 0
        for (field, key) in old {
            for (plugin, v) in UserDefaults.standard.dictionary(forKey: key) ?? [:] {
                guard let s = v as? String else { continue }
                var p = cache?[plugin] ?? PluginProfile()
                p.values[field] = s
                cache?[plugin] = p
                moved += 1
            }
        }
        if moved > 0 { PluginLog.note("profiles: moved \(moved) saved window settings from the old store"); save() }
    }

    static func value(_ plugin: String, _ field: String) -> String? { all[plugin]?.values[field] }

    static func set(_ plugin: String, _ field: String, _ v: String?) {
        var p = all[plugin] ?? PluginProfile()
        guard p.values[field] != v else { return }
        p.values[field] = v
        cache?[plugin] = p
        save()
    }

    /// Called when a window opens with the plug-in loaded: names it, and if the plug-in has been updated since its
    /// window facts were learnt, forgets them (and its artwork) so they're learnt again. True when that happened.
    @discardableResult
    static func opened(_ plugin: String, name: String, vendor: String, version: Int) -> Bool {
        var p = all[plugin] ?? PluginProfile()
        p.name = name; p.vendor = vendor
        p.opens += 1
        p.lastUsed = Date()
        var updated = false
        if let v = p.version, v != version, !p.values.isEmpty {
            PluginLog.note("profiles: \(name) updated (version \(v) → \(version)); its window settings are learnt again")
            p.values = [:]
            p.firstOpenMs = nil
            p.problems = []
            PluginArt.shared.forget(plugin)
            updated = true
        }
        p.version = version
        cache?[plugin] = p
        save()
        return updated
    }

    /// Names a plug-in's profile without counting an open (the size check). A plug-in updated since its window
    /// facts were learnt has them dropped, as when its window opens.
    static func identify(_ plugin: String, name: String, vendor: String, version: Int) {
        var p = all[plugin] ?? PluginProfile()
        p.name = name; p.vendor = vendor
        if let v = p.version, v != version, !p.values.isEmpty {
            p.values = [:]
            p.problems = []
            PluginArt.shared.forget(plugin)
        }
        p.version = version
        cache?[plugin] = p
        save()
    }

    static func timing(_ plugin: String, ms: Int) {
        guard var p = all[plugin] else { return }
        if p.firstOpenMs == nil { p.firstOpenMs = ms }
        p.lastOpenMs = ms
        cache?[plugin] = p
        save()
    }

    static func problem(_ plugin: String, _ text: String) {
        var p = all[plugin] ?? PluginProfile()
        let line = ISO8601DateFormatter().string(from: Date()) + "  " + text
        p.problems = Array((p.problems + [line]).suffix(10))
        cache?[plugin] = p
        save()
    }

    /// Forget one plug-in's window facts (the next open learns them again).
    static func reset(_ plugin: String) {
        cache?[plugin]?.values = [:]
        cache?[plugin]?.problems = []
        cache?[plugin]?.firstOpenMs = nil
        PluginArt.shared.forget(plugin)
        save()
    }

    static func resetAll() {
        _ = all
        cache = [:]
        for k in ["VE22PluginMode2", "VE22PluginSize2", "VE22PluginNative2", "VE22PluginBase2"] { UserDefaults.standard.removeObject(forKey: k) }
        save()
        PluginLog.note("profiles: all reset")
    }

    /// Written at most twice a second, off the main thread.
    private static func save() {
        // A test run writes only its own file, never yours.
        guard !saveQueued, overrideURL != nil || !Studio.silentTests || PluginSizeCheck.saves else { return }
        saveQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            saveQueued = false
            let snapshot = File(format: format, profiles: cache ?? [:])
            let target = url
            writer.async {
                let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
                guard let d = try? enc.encode(snapshot) else { return }
                try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? d.write(to: target, options: .atomic)
            }
        }
    }

    /// For Diagnostics: one line per plug-in that has a profile.
    static func report() -> String {
        // Profiles moved from the old store have no name until the plug-in opens: take it from the library.
        let library = Dictionary(Studio.shared.plugins.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func title(_ key: String, _ p: PluginProfile) -> String {
            let name = p.name.isEmpty ? library[key]?.name ?? key : p.name
            let vendor = p.vendor.isEmpty ? library[key]?.vendor ?? "" : p.vendor
            return vendor.isEmpty ? name : "\(name) (\(vendor))"
        }
        return all.sorted { title($0.key, $0.value) < title($1.key, $1.value) }.map { key, p in
            let v = p.values
            var line = "\(title(key, p)): \(v["mode"] ?? "not checked yet")"
            if let n = v["native"] { line += ", own size \(n)" }
            if let b = v["base"] { line += ", own size steps from \(b)" }
            if v["shape"] == "free" { line += ", shape unlocked" }
            if let f = p.firstOpenMs, let l = p.lastOpenMs { line += ", opened in \(f) ms first time, \(l) ms last" }
            line += ", opened \(p.opens)×"
            if !p.problems.isEmpty { line += "; problems: " + p.problems.joined(separator: " | ") }
            return line
        }.joined(separator: "\n")
    }
}

// MARK: - Graphics settings

/// How much drawing the app itself does (its meters and animations; a plug-in's own drawing is the plug-in's).
enum GraphicsMode: String, CaseIterable {
    case automatic, highQuality, balanced, performance, live

    var title: String {
        switch self {
        case .automatic: return "Automatic"
        case .highQuality: return "High quality"
        case .balanced: return "Balanced"
        case .performance: return "Performance"
        case .live: return "Live performance"
        }
    }

    static var chosen: GraphicsMode {
        get { GraphicsMode(rawValue: UserDefaults.standard.string(forKey: "VE22GraphicsMode") ?? "") ?? .automatic }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "VE22GraphicsMode") }
    }

    /// Set by the app while Live is on (Automatic then behaves as Live performance).
    static var liveOn = false

    /// The mode in effect now.
    static var effective: GraphicsMode {
        let c = chosen
        if c == .automatic { return liveOn ? .live : .balanced }
        return c
    }

    /// The app's meter refresh, in seconds (made when a page opens).
    static var meterInterval: Double {
        switch effective {
        case .highQuality: return 1.0 / 30
        case .performance: return 1.0 / 8
        default: return 0.1
        }
    }

    /// Background work that only makes things look nicer (plug-in artwork, checking windows ahead of time).
    static var allowsBackgroundGraphics: Bool { effective != .live && effective != .performance }
}

/// Whether a plug-in window keeps the size you gave it after it closes (off: it reopens at the standard size).
enum PluginWindowPrefs {
    /// Test runs change this in memory only, so a test that stops halfway never leaves your setting changed.
    private static var testValue: Bool?
    static var rememberSizes: Bool {
        get { testValue ?? UserDefaults.standard.bool(forKey: "VE22RememberPluginSizes") }
        set {
            if Studio.silentTests { testValue = newValue } else { UserDefaults.standard.set(newValue, forKey: "VE22RememberPluginSizes") }
        }
    }
}

// MARK: - Upkeep

/// Started once at launch: trims the artwork folder (least used first) and lets pictures go from memory when
/// macOS is short of memory.
enum PluginGraphicsUpkeep {
    private static var pressure: DispatchSourceMemoryPressure?

    static func start() {
        guard pressure == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { PluginArt.trim() }
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        src.setEventHandler {
            PluginArt.shared.dropMemory()
            PluginLog.note("memory pressure: plug-in artwork let go from memory")
        }
        src.resume()
        pressure = src
    }
}

// MARK: - Settings page

import SwiftUI

struct GraphicsSettingsView: View {
    @ObservedObject var m: Studio
    @State private var mode = GraphicsMode.chosen
    @State private var remember = PluginWindowPrefs.rememberSizes
    @State private var cacheKB = PluginArt.sizeOnDisk / 1000
    @State private var confirmReset = false
    @State private var report = ""
    @State private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Graphics & plug-in windows").font(.title2.bold())
            settings
            Divider()
            cache
            Divider()
            diagnostics
        }
        .onAppear { refresh() }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Graphics mode", selection: $mode) {
                ForEach(GraphicsMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .frame(width: 360)
            .onChange(of: mode) { GraphicsMode.chosen = $0 }
            Text("How often the app redraws its own meters (High quality 30 per second, Balanced 10, Performance 8) and whether it does background graphics work. Live performance, and Automatic while Live is on, skips plug-in artwork and window checks. Plug-ins' own drawing is up to each plug-in. Meter speed changes when a page next opens.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("Remember plug-in window sizes", isOn: $remember)
                .onChange(of: remember) { PluginWindowPrefs.rememberSizes = $0 }
            Text("Off: a plug-in you resized opens at the standard size next time. On: it opens at the size you left it.")
                .font(.caption).foregroundColor(.secondary)
        }
    }

    private var cache: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Plug-in artwork: \(cacheKB) kB on disk (pictures for the browser and rack tiles; least-used removed past 60 MB)")
            HStack {
                Button("Clear plug-in artwork") { PluginArt.shared.clearAll(); refresh(); status = "Artwork cleared; it's taken again when each plug-in is shown." }
                Button("Forget all plug-in window settings…") { confirmReset = true }
            }
            .alert(isPresented: $confirmReset) {
                Alert(title: Text("Forget all plug-in window settings?"),
                      message: Text("How each plug-in is sized is learnt again the next time it opens. Plug-in sounds and settings are not touched."),
                      primaryButton: .destructive(Text("Forget")) { PluginProfiles.resetAll(); refresh(); status = "Plug-in window settings forgotten." },
                      secondaryButton: .cancel())
            }
            if !status.isEmpty { Text(status).font(.caption).foregroundColor(.secondary) }
        }
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Plug-in windows").font(.headline)
                Spacer()
                Button("Refresh") { refresh() }
                Button("Export report…") { export() }
            }
            ScrollView {
                Text(report).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 160, maxHeight: 320)
        }
    }

    private func refresh() {
        cacheKB = PluginArt.sizeOnDisk / 1000
        report = Self.fullReport()
    }

    static func fullReport() -> String {
        let open = PluginWindows.report()
        return """
        Graphics mode: \(GraphicsMode.chosen.title) (in effect: \(GraphicsMode.effective.title)); meters every \(Int(GraphicsMode.meterInterval * 1000)) ms
        Remember sizes: \(PluginWindowPrefs.rememberSizes ? "on" : "off")
        Artwork on disk: \(PluginArt.sizeOnDisk / 1000) kB
        Memory in use by the app: \(Self.memoryMB()) MB (measured)

        Open plug-in windows:
        \(open.isEmpty ? "none" : open)

        Plug-in profiles (what was learnt per plug-in):
        \(PluginProfiles.report())
        """
    }

    static func memoryMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return r == KERN_SUCCESS ? Int(info.phys_footprint / 1_000_000) : 0
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "VE22 plug-in windows report.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let log = (try? String(contentsOf: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio/plugin-windows.log"))) ?? ""
        let text = Self.fullReport() + "\n\nRecent window log:\n" + log.split(separator: "\n").suffix(300).joined(separator: "\n")
        try? text.write(to: url, atomically: true, encoding: .utf8)
        status = "Report saved."
    }
}
