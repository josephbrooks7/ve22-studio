import AppKit
import ImageIO
import SwiftUI
import AVFoundation
import Combine
import UniformTypeIdentifiers

// The Pedalboard (Dec 5, 2026): every plug-in in the chain on one board, like Logic's Pedalboard or a
// studio rack. No title bars or boxes around each plug-in: they sit on the board side by side (Row) or
// stacked (Rack), all scaled so the whole chain fits in the window, and every control stays live.
// A routing strip on top shows the order (with the VE-22) and a browser on the right shows each
// plug-in's artwork.
//
// Each plug-in is still drawn in its own window (FabFilter stays blank when several plug-ins share one
// window): `PluginWindows.openWindow(board: true)` makes it borderless and frameless (same view handling,
// reload after re-initialising, teardown), and the board adds it as a child window laid over the board area,
// so they move with the board and read as one surface.

// MARK: - Plug-in artwork

/// Pictures of each plug-in's own panel, for the browser, the rack tiles and the hover card. Taken when a
/// plug-in is shown (its own window, the board, or the ahead-of-time check), at most once per launch, and
/// kept in ~/Documents/VE22 Studio/Plugin Art/.
final class PluginArt: ObservableObject {
    static let shared = PluginArt()
    @Published private(set) var version = 0
    private var images: [String: NSImage] = [:]
    private var missing: Set<String> = []
    private var taken: Set<String> = []

    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio/Plugin Art")
    }

    /// A file name from a plug-in id (VST3 ids hold whole paths): letters and digits, plus a hash so long ids stay apart.
    static func fileName(_ id: String) -> String {
        var hash: UInt64 = 5381
        for b in id.utf8 { hash = (hash &* 33) &+ UInt64(b) }
        let safe = String(id.map { $0.isLetter || $0.isNumber ? $0 : "_" }.suffix(60))
        return safe + "-" + String(hash, radix: 36) + ".png"
    }

    /// Every saved picture, read and decoded off the main thread at launch, so the browser shows them at once
    /// instead of loading each from disk as it scrolls (Dec 5: "make them show faster").
    private var onDisk: [String: NSImage] = [:]
    private var preloaded = false
    init() {
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            var found: [String: NSImage] = [:]
            for u in (try? fm.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? [] where u.pathExtension == "png" {
                guard let src = CGImageSourceCreateWithURL(u as CFURL, nil),
                      let cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { continue }
                found[u.lastPathComponent] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            DispatchQueue.main.async {
                self.onDisk = found
                self.preloaded = true
                self.missing = []
                self.aliasCache = [:]
                self.version += 1
            }
        }
    }

    func image(_ id: String) -> NSImage? {
        if let i = images[id] { return i }
        if let i = onDisk[Self.fileName(id)] { images[id] = i; return i }
        if missing.contains(id) || preloaded { return nil }
        if let i = NSImage(contentsOf: Self.folder.appendingPathComponent(Self.fileName(id))) { images[id] = i; return i }
        missing.insert(id)
        return nil
    }

    /// The same plug-in's picture from another format or variant (AU and VST3, mono and stereo, "(m)" and "(s)"):
    /// they look the same, so one picture serves them all. Many library tiles had no picture only because the
    /// other format had been opened (Dec 5).
    private var aliasCache: [String: String] = [:]
    /// The maker and name with the differences between formats taken out: VST3 makers are often spelt
    /// differently ("fabfilter", "plugin-alliance", "Valhalla DSP, LLC" vs "ValhallaDSP", "WavesAudio").
    static func family(_ p: VE22Plugin) -> String {
        var n = p.name.lowercased()
        for cut in [" (m->s)", " (m)", " (s)", " mono", " stereo", " (mono)", " (stereo)", " m->s", " mono/stereo"] where n.hasSuffix(cut) { n = String(n.dropLast(cut.count)) }
        n = String(n.filter { $0.isLetter || $0.isNumber })
        var v = String(p.vendor.lowercased().filter { $0.isLetter || $0.isNumber })
        if v.hasPrefix("universalaudio") || v == "uaudio" { v = "universalaudio" }
        for suffix in ["llc", "inc", "ltd", "gmbh"] where v.hasSuffix(suffix) && v.count > suffix.count + 2 { v = String(v.dropLast(suffix.count)) }
        if v.hasSuffix("audio") && v.count > 7 && v != "universalaudio" { v = String(v.dropLast(5)) }
        return v + "|" + n
    }
    /// Plug-in ids grouped by family, built once per list of plug-ins.
    private var families: [String: [String]] = [:]
    private var familiesCount = -1
    func image(for p: VE22Plugin) -> NSImage? {
        if let i = image(p.id) { return i }
        if let a = aliasCache[p.id] { return a.isEmpty ? nil : image(a) }
        let all = Studio.shared.plugins
        if familiesCount != all.count {
            families = Dictionary(grouping: all.map { (Self.family($0), $0.id) }, by: { $0.0 }).mapValues { $0.map { $0.1 } }
            familiesCount = all.count
        }
        let other = families[Self.family(p)]?.first { $0 != p.id && image($0) != nil }
        aliasCache[p.id] = other ?? ""
        return other.flatMap { image($0) }
    }

    /// Drops a plug-in's picture (it was updated, or its profile was reset): taken again next time it's shown.
    func forget(_ id: String) {
        images[id] = nil
        onDisk[Self.fileName(id)] = nil
        aliasCache = [:]
        missing.remove(id)
        taken.remove(id)
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(Self.fileName(id)))
        version += 1
    }

    /// Pictures kept in memory are let go when macOS runs short of memory (they're reloaded from disk when shown).
    func dropMemory() { images = [:]; onDisk = [:]; preloaded = false; missing = [] }

    /// Keeps the artwork folder under `limitMB`: the least recently used pictures go first. Off the main thread.
    static func trim(limitMB: Int = 60) {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.contentAccessDateKey, .contentModificationDateKey, .fileSizeKey]
            guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return }
            var entries = files.compactMap { u -> (URL, Date, Int)? in
                guard let v = try? u.resourceValues(forKeys: Set(keys)) else { return nil }
                return (u, v.contentAccessDate ?? v.contentModificationDate ?? .distantPast, v.fileSize ?? 0)
            }.sorted { $0.1 < $1.1 }
            var total = entries.reduce(0) { $0 + $1.2 }
            var removed = 0
            while total > limitMB * 1_000_000, let e = entries.first {
                try? fm.removeItem(at: e.0); total -= e.2; entries.removeFirst(); removed += 1
            }
            if removed > 0 { PluginLog.note("artwork cache: removed \(removed) least-used pictures, now \(total / 1000) kB") }
        }
    }

    static var sizeOnDisk: Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    func clearAll() {
        try? FileManager.default.removeItem(at: Self.folder)
        images = [:]; onDisk = [:]; missing = []; taken = []; aliasCache = [:]
        version += 1
    }

    /// Keeps a picture of the plug-in's view as it looks now. Once per plug-in per launch.
    func capture(_ view: NSView, id: String) {
        guard !Studio.silentTests || PluginSizeCheck.saves, GraphicsMode.allowsBackgroundGraphics, !taken.contains(id), view.window != nil,
              view.bounds.width > 40, view.bounds.height > 40, let cg = Self.picture(of: view) else { return }
        taken.insert(id)
        let small = Self.shrink(Self.cropBorders(cg), maxSide: 520)
        guard let data = NSBitmapImageRep(cgImage: small).representation(using: .png, properties: [:]) else { return }
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try? data.write(to: Self.folder.appendingPathComponent(Self.fileName(id)), options: .atomic)
        images[id] = NSImage(cgImage: small, size: NSSize(width: small.width, height: small.height))
        onDisk[Self.fileName(id)] = images[id]
        missing.remove(id)
        aliasCache = [:]
        version += 1
    }

    /// Drawn from the views first (works while hidden). Plug-ins that draw straight to the GPU come out
    /// blank that way: then the app's own window on screen (no Screen Recording permission needed for it).
    static func picture(of view: NSView) -> CGImage? {
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            if let cg = rep.cgImage, !blank(cg) { return cg }
        }
        guard let w = view.window, w.isVisible, w.alphaValue > 0.5, w.windowNumber > 0 else { return nil }
        let onScreen = w.convertToScreen(view.convert(view.bounds, to: nil))
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let r = CGRect(x: onScreen.minX, y: top - onScreen.maxY, width: onScreen.width, height: onScreen.height)
        guard let cg = CGWindowListCreateImage(r, .optionIncludingWindow, CGWindowID(w.windowNumber), [.boundsIgnoreFraming, .bestResolution]),
              !blank(cg) else { return nil }
        return cg
    }

    /// All about one colour: nothing drawn.
    static func blank(_ cg: CGImage) -> Bool {
        let n = 24
        guard let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return true }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        guard let d = ctx.data?.bindMemory(to: UInt8.self, capacity: n * n * 4) else { return true }
        var lo = 255 * 3, hi = 0
        for i in 0..<(n * n) {
            let s = Int(d[i * 4]) + Int(d[i * 4 + 1]) + Int(d[i * 4 + 2])
            lo = min(lo, s); hi = max(hi, s)
        }
        return hi - lo < 24
    }

    /// Cuts plain margins (black or any one colour) off the edges, so thumbnails show the plug-in, not empty space.
    static func cropBorders(_ cg: CGImage) -> CGImage {
        let w = cg.width, h = cg.height
        guard w > 20, h > 20, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let _ = { ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h)); return true }(),
              let d = ctx.data?.bindMemory(to: UInt8.self, capacity: w * h * 4) else { return cg }
        func px(_ x: Int, _ y: Int) -> (Int, Int, Int) { let i = (y * w + x) * 4; return (Int(d[i]), Int(d[i + 1]), Int(d[i + 2])) }
        let bg = px(0, 0)
        func plain(_ x: Int, _ y: Int) -> Bool { let p = px(x, y); return abs(p.0 - bg.0) + abs(p.1 - bg.1) + abs(p.2 - bg.2) < 30 }
        func rowPlain(_ y: Int) -> Bool { stride(from: 0, to: w, by: 2).allSatisfy { plain($0, y) } }
        func colPlain(_ x: Int) -> Bool { stride(from: 0, to: h, by: 2).allSatisfy { plain(x, $0) } }
        var top = 0, bottom = h - 1, left = 0, right = w - 1
        while top < bottom && rowPlain(top) { top += 1 }
        while bottom > top && rowPlain(bottom) { bottom -= 1 }
        while left < right && colPlain(left) { left += 1 }
        while right > left && colPlain(right) { right -= 1 }
        // Only when there was a real margin and enough is left (rows count from the top in this buffer).
        guard right - left > w / 4, bottom - top > h / 4, (top + left + (h - 1 - bottom) + (w - 1 - right)) > 4 else { return cg }
        return cg.cropping(to: CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)) ?? cg
    }

    static func shrink(_ cg: CGImage, maxSide: Int) -> CGImage {
        let s = min(1, Double(maxSide) / Double(max(cg.width, cg.height)))
        guard s < 1 else { return cg }
        let w = max(1, Int(Double(cg.width) * s)), h = max(1, Int(Double(cg.height) * s))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return cg }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? cg
    }
}

/// The plug-in's artwork, or a coloured card with its icon and name until it has been opened once.
struct PluginArtwork: View {
    let plugin: VE22Plugin
    @ObservedObject private var art = PluginArt.shared

    var body: some View {
        Group {
            if let image = art.image(for: plugin) {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
            } else {
                placeholder
            }
        }
    }

    /// Until it has been opened once: a plain dark panel with the name and maker (no made-up colours or logos).
    private var placeholder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(LinearGradient(colors: [Color(white: 0.22), Color(white: 0.13)], startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.12)))
            VStack(spacing: 3) {
                Text(plugin.name).font(.system(size: 11, weight: .bold)).multilineTextAlignment(.center).lineLimit(3).minimumScaleFactor(0.75)
                Text(plugin.vendor).font(.system(size: 9)).opacity(0.75).lineLimit(1)
            }
            .foregroundColor(.white)
            .padding(6)
        }
        .aspectRatio(1.5, contentMode: .fit)
    }
}

// MARK: - Board window

/// The Pedalboard (rebuilt Dec 5): compact pedals, one per plug-in, in chain order with the VE-22 between them.
/// A pedal shows the plug-in's picture, name, maker, a status light and a footswitch (bypass). Clicking the picture
/// opens the real plug-in in its own window. The plug-in is never drawn inside the board any more: embedding it
/// gave a second, broken copy, a pedal as big as the plug-in, and a crash when clicked (Waves).
final class Pedalboard: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = Pedalboard()

    enum Layout: String { case row, rack }

    /// Row: pedals side by side, wrapping onto more rows. Rack: one slim unit per line, like a studio rack.
    @Published var layout: Layout = Layout(rawValue: UserDefaults.standard.string(forKey: "VE22BoardLayout") ?? "") ?? .row {
        didSet { UserDefaults.standard.set(layout.rawValue, forKey: "VE22BoardLayout") }
    }
    @Published var showBrowser: Bool = UserDefaults.standard.object(forKey: "VE22BoardBrowser") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showBrowser, forKey: "VE22BoardBrowser") }
    }

    private(set) var window: NSWindow?
    var isOpen: Bool { window != nil }

    func open(_ studio: Studio) {
        if let w = window { w.makeKeyAndOrderFront(nil); return }
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 860)
        let size = NSSize(width: min(screen.width - 48, max(900, screen.width * 0.66)), height: min(screen.height - 48, max(480, screen.height * 0.56)))
        let start = NSRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2, width: size.width, height: size.height).integral
        let w = NSWindow(contentRect: start, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = "Pedalboard"
        w.appearance = NSAppearance(named: .darkAqua)
        w.titlebarAppearsTransparent = true
        w.backgroundColor = NSColor(white: 0.07, alpha: 1)
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 640, height: 380)
        w.delegate = self
        w.contentView = NSHostingView(rootView: PedalboardView(m: studio, board: self))
        w.setFrame(start, display: false)
        w.setFrameAutosaveName("VE22Pedalboard3")
        window = w
        w.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        window = nil
    }

    // Kept for the plug-in windows' old board slots (no longer used).
    func pluginResized(_ id: UUID) {}
    func relayout() {}

    struct Cell: Hashable { let index: Int; let cell: String }

    /// The rack's cells in order, without empty slots: plug-in ids, and the VE-22 when it's in the chain.
    static func sequence(_ m: Studio) -> [Cell] {
        let ids = Set(m.chain.map { $0.id.uuidString })
        var out: [Cell] = []
        for (i, c) in m.chainLayout.enumerated() where !c.isEmpty {
            if c == Studio.pedalCell ? m.pedalInChain : ids.contains(c) { out.append(Cell(index: i, cell: c)) }
        }
        return out
    }

    /// Where a plug-in added "at the end" goes: right after the last filled slot.
    static func endIndex(_ m: Studio) -> Int { (m.chainLayout.lastIndex { !$0.isEmpty } ?? -1) + 1 }

    /// The maker's colour for a pedal's casing (same for every plug-in from one maker).
    static func hue(_ vendor: String) -> Double {
        var h: UInt32 = 7
        for b in vendor.lowercased().utf8 { h = h &* 31 &+ UInt32(b) }
        return Double(h % 360) / 360
    }
}

// MARK: - Board views

struct PedalboardView: View {
    @ObservedObject var m: Studio
    @ObservedObject var board: Pedalboard

    var body: some View {
        VStack(spacing: 0) {
            BoardRoutingStrip(m: m, board: board)
            HStack(spacing: 0) {
                BoardSurface(m: m, board: board)
                if board.showBrowser {
                    PedalBrowser(m: m).frame(width: 380)
                }
            }
        }
        .frame(minWidth: 640, minHeight: 360)
        .background(Color(white: 0.07))
    }
}

/// The board: a carpet surface with the pedals on it, wrapping onto more rows as needed.
struct BoardSurface: View {
    @ObservedObject var m: Studio
    @ObservedObject var board: Pedalboard
    @State private var targeted = false

    var body: some View {
        let seq = Pedalboard.sequence(m)
        ZStack {
            LinearGradient(colors: [Color(white: 0.14), Color(white: 0.07)], startPoint: .top, endPoint: .bottom)
            if seq.isEmpty {
                Text("Click or drag plug-ins from the browser to put them on the board")
                    .font(.system(size: 15, weight: .semibold)).foregroundColor(.white.opacity(0.6))
            } else {
                ScrollView {
                    if board.layout == .row {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 168, maximum: 168), spacing: 18)], spacing: 22) {
                            ForEach(seq, id: \.cell) { c in PedalTile(m: m, cell: c) }
                        }
                        .padding(24)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(seq, id: \.cell) { c in RackUnit(m: m, cell: c) }
                        }
                        .padding(20)
                    }
                }
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.glow, lineWidth: targeted ? 2 : 0))
        .onDrop(of: [UTType.plainText], isTargeted: $targeted) { RackDrop.handle($0, m: m, at: Pedalboard.endIndex(m)) }
    }
}

/// The parts every pedal and rack unit share: the chain item, its menu, dragging and dropping.
private struct CellBehaviour: ViewModifier {
    @ObservedObject var m: Studio
    let cell: Pedalboard.Cell
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.glow, lineWidth: targeted ? 2 : 0))
            .onDrag { NSItemProvider(object: "cell:\(cell.index)" as NSString) }
            .onDrop(of: [UTType.plainText], isTargeted: $targeted) { RackDrop.handle($0, m: m, at: cell.index) }
            .contextMenu {
                if let item = m.chain.first(where: { $0.id.uuidString == cell.cell }) {
                    Button("Open \(item.plugin.name)") { m.openPlugin(item.id) }
                    Button(item.bypassed ? "Turn on" : "Bypass") { m.setBypass(item.id, !item.bypassed) }
                    Divider()
                }
                Button(cell.cell == Studio.pedalCell ? "Take the VE-22 out of the chain" : "Remove from the board") {
                    if cell.cell == Studio.pedalCell { m.removePedalFromChain() } else { m.clearCell(cell.index) }
                }
            }
    }
}

/// One plug-in as a compact pedal: picture (click to open the plug-in), name, maker, light and footswitch.
struct PedalTile: View {
    @ObservedObject var m: Studio
    let cell: Pedalboard.Cell

    private var item: VE22ChainItem? { m.chain.first { $0.id.uuidString == cell.cell } }

    var body: some View {
        Group {
            if let item = item { pedal(item) } else { ve22 }
        }
        .modifier(CellBehaviour(m: m, cell: cell))
    }

    private func pedal(_ item: VE22ChainItem) -> some View {
        let on = !item.bypassed
        let hue = Pedalboard.hue(item.plugin.vendor)
        return VStack(spacing: 7) {
            Button(action: { m.openPlugin(item.id) }) {
                PluginArtwork(plugin: item.plugin)
                    .frame(width: 140, height: 92)
                    .background(Color.black.opacity(0.35))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.black.opacity(0.5)))
                    .opacity(on ? 1 : 0.5)
            }
            .buttonStyle(.plain).help("Open \(item.plugin.name)")
            VStack(spacing: 1) {
                Text(item.plugin.name).font(.system(size: 12, weight: .heavy)).foregroundColor(.white)
                    .lineLimit(2).multilineTextAlignment(.center).minimumScaleFactor(0.8)
                Text(item.plugin.vendor).font(.system(size: 10, weight: .medium)).foregroundColor(.white.opacity(0.75)).lineLimit(1)
            }
            .frame(height: 40)
            Circle().fill(on ? Color(red: 1, green: 0.2, blue: 0.15) : Color(red: 0.3, green: 0.06, blue: 0.06))
                .frame(width: 9, height: 9).shadow(color: on ? .red : .clear, radius: 5)
            Button(action: { m.setBypass(item.id, on) }) {
                ZStack {
                    Circle().fill(LinearGradient(colors: [Color(white: 0.88), Color(white: 0.3)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    Circle().fill(LinearGradient(colors: [Color(white: 0.45), Color(white: 0.92)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .padding(6)
                }
                .frame(width: 38, height: 38)
            }
            .buttonStyle(.plain).help(on ? "Bypass \(item.plugin.name)" : "Turn \(item.plugin.name) on")
        }
        .padding(.vertical, 12).padding(.horizontal, 12)
        .frame(width: 168)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(LinearGradient(colors: [Color(hue: hue, saturation: 0.45, brightness: on ? 0.5 : 0.3),
                                              Color(hue: hue, saturation: 0.5, brightness: on ? 0.3 : 0.18)],
                                     startPoint: .top, endPoint: .bottom))
                .shadow(color: .black.opacity(0.6), radius: 6, y: 4)
        )
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.15)))
    }

    private var ve22: some View {
        VStack(spacing: 6) {
            Text("VE-22").font(.system(size: 20, weight: .black)).italic().foregroundColor(.white)
            Text("Vocal Performer").font(.system(size: 10, weight: .semibold)).foregroundColor(.white.opacity(0.8))
            Text("Plug-ins before it run first, after it run last").font(.system(size: 9)).foregroundColor(.white.opacity(0.75))
                .multilineTextAlignment(.center)
        }
        .padding(12)
        .frame(width: 168, height: 230)
        .background(RoundedRectangle(cornerRadius: 10).fill(LinearGradient(colors: [Color(red: 0.85, green: 0.15, blue: 0.2), Color(red: 0.5, green: 0.05, blue: 0.1)], startPoint: .top, endPoint: .bottom)))
    }
}

/// One plug-in as a slim rack unit: picture, name, maker, light, bypass switch, and Open.
struct RackUnit: View {
    @ObservedObject var m: Studio
    let cell: Pedalboard.Cell

    private var item: VE22ChainItem? { m.chain.first { $0.id.uuidString == cell.cell } }

    var body: some View {
        Group {
            if let item = item {
                let on = !item.bypassed
                HStack(spacing: 12) {
                    Circle().fill(on ? Color(red: 1, green: 0.2, blue: 0.15) : Color(red: 0.3, green: 0.06, blue: 0.06))
                        .frame(width: 9, height: 9).shadow(color: on ? .red : .clear, radius: 4)
                    Button(action: { m.openPlugin(item.id) }) {
                        PluginArtwork(plugin: item.plugin).frame(width: 96, height: 44).opacity(on ? 1 : 0.5)
                    }.buttonStyle(.plain)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.plugin.name).font(.system(size: 13, weight: .bold)).foregroundColor(.white).lineLimit(1)
                        Text(item.plugin.vendor).font(.system(size: 10)).foregroundColor(.white.opacity(0.75)).lineLimit(1)
                    }
                    Spacer()
                    Button(on ? "Bypass" : "Turn on") { m.setBypass(item.id, on) }
                    Button("Open") { m.openPlugin(item.id) }
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(white: on ? 0.18 : 0.12)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.12)))
            } else {
                HStack {
                    Text("VE-22").font(.system(size: 15, weight: .black)).italic().foregroundColor(.white)
                    Text("Vocal Performer").font(.system(size: 11)).foregroundColor(.white.opacity(0.8))
                    Spacer()
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(red: 0.7, green: 0.1, blue: 0.15)))
            }
        }
        .modifier(CellBehaviour(m: m, cell: cell))
    }
}

struct BoardRoutingStrip: View {
    @ObservedObject var m: Studio
    @ObservedObject var board: Pedalboard

    var body: some View {
        HStack(spacing: 10) {
            Text("PEDALBOARD").font(.system(size: 12, weight: .black)).foregroundColor(Theme.accent).fixedSize()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    end("Input", "mic.fill")
                    ForEach(Pedalboard.sequence(m), id: \.cell) { c in
                        wire
                        BoardRouteChip(m: m, index: c.index, cell: c.cell)
                    }
                    wire
                    end("Output", "headphones")
                }
                .padding(.vertical, 6)
            }
            // Two clear buttons (the segmented control's unselected label was hard to read on the dark bar).
            HStack(spacing: 2) {
                ForEach([(Pedalboard.Layout.row, "Pedals"), (.rack, "Rack")], id: \.0) { l, title in
                    Button(action: { board.layout = l }) {
                        Text(title).font(.system(size: 11, weight: .semibold))
                            .foregroundColor(board.layout == l ? .black : .white.opacity(0.85))
                            .padding(.horizontal, 12).padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 5).fill(board.layout == l ? Color.white : Color.white.opacity(0.1)))
                    }.buttonStyle(.plain)
                }
            }
            .help("Pedals: compact pedals side by side. Rack: one slim unit per line.")
            Button(action: { board.showBrowser.toggle() }) {
                Image(systemName: "sidebar.right").foregroundColor(board.showBrowser ? .white : .secondary)
            }
            .buttonStyle(.plain).help(board.showBrowser ? "Hide the plug-in browser" : "Show the plug-in browser")
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(Color(white: 0.11))
        .overlay(statusLine, alignment: .bottomLeading)
    }

    private var statusLine: some View {
        Text(m.chainStatus).font(.system(size: 9)).foregroundColor(.white.opacity(0.7)).lineLimit(1)
            .padding(.leading, 116).padding(.bottom, 1)
    }

    private var wire: some View {
        Rectangle().fill(Color.white.opacity(0.25)).frame(width: 14, height: 1.5)
    }

    private func end(_ title: String, _ icon: String) -> some View {
        Label(title, systemImage: icon).font(.system(size: 11, weight: .semibold)).foregroundColor(.white.opacity(0.85)).fixedSize()
    }
}

struct BoardRouteChip: View {
    @ObservedObject var m: Studio
    let index: Int
    let cell: String
    @State private var targeted = false

    private var item: VE22ChainItem? { m.chain.first { $0.id.uuidString == cell } }

    var body: some View {
        chip
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.glow, lineWidth: targeted ? 2 : 0))
            .onDrag { NSItemProvider(object: "cell:\(index)" as NSString) }
            .onDrop(of: [UTType.plainText], isTargeted: $targeted) { RackDrop.handle($0, m: m, at: index) }
            .contextMenu {
                Button("Move left") { move(-1) }
                Button("Move right") { move(1) }
                Divider()
                Button(cell == Studio.pedalCell ? "Take the VE-22 out of the chain" : "Remove from the board") {
                    if cell == Studio.pedalCell { m.removePedalFromChain() } else { m.clearCell(index) }
                }
            }
    }

    @ViewBuilder private var chip: some View {
        if let item = item {
            HStack(spacing: 6) {
                Button(action: { m.setBypass(item.id, !item.bypassed) }) {
                    Image(systemName: "power").font(.system(size: 10, weight: .bold)).foregroundColor(item.bypassed ? .gray : Theme.glow)
                }
                .buttonStyle(.plain).help(item.bypassed ? "Turn on" : "Bypass")
                Text(item.plugin.name).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    .foregroundColor(item.bypassed ? .white.opacity(0.5) : .white)
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.55)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.18)))
            .fixedSize()
        } else {
            Text("VE-22").font(.system(size: 11, weight: .black)).italic().foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.accent))
                .fixedSize()
                .help("The VE-22. Plug-ins left of it run before it, right of it after.")
        }
    }

    /// Swaps with the next filled cell to the left or right.
    private func move(_ direction: Int) {
        let filled = Pedalboard.sequence(m).map { $0.index }
        guard let at = filled.firstIndex(of: index) else { return }
        let to = at + direction
        guard filled.indices.contains(to) else { return }
        m.moveCell(from: index, to: filled[to])
    }
}

/// Every plug-in you can use, as artwork tiles. Click one to put it at the end of the board, or drag it onto the
/// board or the routing strip to put it somewhere else.
struct PedalBrowser: View {
    @ObservedObject var m: Studio
    @State private var query = ""
    @State private var vendor = ""

    private var vendors: [String] { Array(Set(m.pickablePlugins.map { $0.vendor })).sorted() }

    private var shown: [VE22Plugin] {
        m.pickablePlugins.filter { p in
            (vendor.isEmpty || p.vendor == vendor)
                && (query.isEmpty || [p.name, p.vendor, p.category].contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Menu(vendor.isEmpty ? "Show All" : vendor) {
                    Button("Show All") { vendor = "" }
                    Divider()
                    ForEach(vendors, id: \.self) { v in Button(v) { vendor = v } }
                }
                .frame(width: 120)
                TextField("Search", text: $query).textFieldStyle(.roundedBorder)
            }
            if m.pickablePlugins.isEmpty {
                Button(m.scanning ? "Scanning…" : "Scan for plug-ins") { m.scanPlugins() }.disabled(m.scanning)
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120, maximum: 170), spacing: 10)], spacing: 12) {
                    ForEach(shown) { p in BrowserTile(m: m, plugin: p) }
                }
                .padding(.vertical, 4)
            }
            Text("Pictures appear once a plug-in has been opened.").font(.caption2).foregroundColor(.secondary)
        }
        .padding(10)
        .background(Color(white: 0.1))
    }
}

struct BrowserTile: View {
    @ObservedObject var m: Studio
    let plugin: VE22Plugin
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            PluginArtwork(plugin: plugin).frame(height: 96).frame(maxWidth: .infinity)
            Text(plugin.name).font(.system(size: 10, weight: .semibold)).lineLimit(2).multilineTextAlignment(.center).frame(height: 26, alignment: .top).foregroundColor(.white)
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(hovering ? 0.12 : 0.04)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { m.dropPlugins([plugin.id], at: Pedalboard.endIndex(m)) }
        .onDrag { NSItemProvider(object: "plugins:\(plugin.id)" as NSString) }
        .help("\(plugin.name) — \(plugin.vendor). Click to add it at the end, or drag it into place.")
    }
}

/// A small picture of the plug-in for lists: its artwork once known, else its icon.
struct PluginArtThumb: View {
    let plugin: VE22Plugin
    @ObservedObject private var art = PluginArt.shared

    var body: some View {
        Group {
            if let image = art.image(for: plugin) {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
            } else {
                PluginIcon(plugin: plugin, size: 18)
            }
        }
        .frame(width: 34, height: 24)
    }
}


// MARK: - --boardtest

extension Pedalboard {
    /// The board with two non-Waves plug-ins (Waves stays out of automatic runs): it opens at a moderate size,
    /// shows compact pedals (no plug-in windows on the board), and opening a pedal's plug-in gives exactly one window.
    static func selfTest() {
        let m = Studio.shared
        PluginProfiles.overrideURL = FileManager.default.temporaryDirectory.appendingPathComponent("ve22-boardtest-profiles.json")
        NSApp.setActivationPolicy(.accessory)
        var failures = 0
        func say(_ check: String, _ pass: Bool, _ detail: String) {
            if !pass { failures += 1 }
            print("{\"check\": \"\(check)\", \"pass\": \(pass), \"detail\": \"\(detail)\"}")
            fflush(stdout)
        }
        func finish() { print("{\"done\": true, \"failures\": \(failures)}"); fflush(stdout); _exit(failures == 0 ? 0 : 1) }
        func after(_ t: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        let list: [(String, String, UInt32, UInt32, UInt32)] = [("Pro-Q 3", "FabFilter", 1635085670, 1179726704, 1180787270),
                                                                 ("MJUCjr", "Klanghelm", 1635083896, 1296717162, 1265387629)]
        let items = list.map { n, v, t, s, mf in
            VE22ChainItem(plugin: VE22Plugin(format: .au, name: n, vendor: v, version: "", category: "", path: nil,
                                             auType: t, auSubtype: s, auManufacturer: mf, hostable: true), position: .before)
        }
        m.chain = items
        m.chainLayout = items.map { $0.id.uuidString }
        let board = Pedalboard.shared
        board.open(m)
        after(2) {
            guard let w = board.window else { say("board opens", false, "no window"); return finish() }
            let v = NSScreen.main?.visibleFrame ?? .zero
            say("the board opens at a moderate size, not the whole screen", w.frame.width <= v.width * 0.75 && w.frame.height <= v.height * 0.7,
                "window \(Int(w.frame.width))x\(Int(w.frame.height)) on a screen \(Int(v.width))x\(Int(v.height))")
            say("the board holds compact pedals, not copies of the plug-ins", (w.childWindows ?? []).isEmpty && PluginWindows.open.isEmpty,
                "plug-in windows on the board \((w.childWindows ?? []).count), plug-in windows open \(PluginWindows.open.count)")
            m.setBypass(items[0].id, true)
            let off = m.chain[0].bypassed
            m.setBypass(items[0].id, false)
            say("a pedal's footswitch bypasses and turns on its plug-in", off && !m.chain[0].bypassed, "bypassed \(off), back on \(!m.chain[0].bypassed)")
            m.openPlugin(items[0].id)
            after(4) {
                say("opening a pedal shows one window of the real plug-in", PluginWindows.open.count == 1, "plug-in windows open \(PluginWindows.open.count)")
                m.openPlugin(items[0].id)
                after(1.5) {
                    say("opening it again doesn't make a second copy", PluginWindows.open.count == 1, "plug-in windows open \(PluginWindows.open.count)")
                    PluginWindows.closeAll()
                    w.close()
                    after(0.5) { finish() }
                }
            }
        }
    }
}
