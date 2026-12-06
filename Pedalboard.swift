import AppKit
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

    func image(_ id: String) -> NSImage? {
        if let i = images[id] { return i }
        if missing.contains(id) { return nil }
        if let i = NSImage(contentsOf: Self.folder.appendingPathComponent(Self.fileName(id))) { images[id] = i; return i }
        missing.insert(id)
        return nil
    }

    /// Drops a plug-in's picture (it was updated, or its profile was reset): taken again next time it's shown.
    func forget(_ id: String) {
        images[id] = nil
        missing.remove(id)
        taken.remove(id)
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(Self.fileName(id)))
        version += 1
    }

    /// Pictures kept in memory are let go when macOS runs short of memory (they're reloaded from disk when shown).
    func dropMemory() { images = [:]; missing = [] }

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
        images = [:]; missing = []; taken = []
        version += 1
    }

    /// Keeps a picture of the plug-in's view as it looks now. Once per plug-in per launch.
    func capture(_ view: NSView, id: String) {
        guard !Studio.silentTests || PluginSizeCheck.saves, GraphicsMode.allowsBackgroundGraphics, !taken.contains(id), view.window != nil,
              view.bounds.width > 40, view.bounds.height > 40, let cg = Self.picture(of: view) else { return }
        taken.insert(id)
        let small = Self.shrink(cg, maxSide: 520)
        guard let data = NSBitmapImageRep(cgImage: small).representation(using: .png, properties: [:]) else { return }
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try? data.write(to: Self.folder.appendingPathComponent(Self.fileName(id)), options: .atomic)
        images[id] = NSImage(cgImage: small, size: NSSize(width: small.width, height: small.height))
        missing.remove(id)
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
            if let image = art.image(plugin.id) {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
            } else {
                placeholder
            }
        }
    }

    private var hue: Double {
        var h: UInt32 = 7
        for b in plugin.vendor.utf8 { h = h &* 31 &+ UInt32(b) }
        return Double(h % 360) / 360
    }

    private var placeholder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(LinearGradient(colors: [Color(hue: hue, saturation: 0.55, brightness: 0.55), Color(hue: hue, saturation: 0.6, brightness: 0.28)],
                                     startPoint: .top, endPoint: .bottom))
            VStack(spacing: 4) {
                PluginIcon(plugin: plugin, size: 26)
                Text(plugin.name).font(.system(size: 11, weight: .heavy)).multilineTextAlignment(.center).lineLimit(2)
                Text(plugin.vendor).font(.system(size: 9)).opacity(0.7).lineLimit(1)
            }
            .foregroundColor(.white)
            .padding(6)
        }
        .aspectRatio(0.8, contentMode: .fit)
    }
}

// MARK: - Board window

/// The board itself: the dark surface the plug-ins sit on, the VE-22 markers between them, and drops from the browser.
final class BoardArea: NSView {
    var onLayout: (() -> Void)?
    var onDrop: ((String, NSPoint) -> Bool)?
    var markers: [NSRect] = [] { didSet { needsDisplay = true } }
    /// Each plug-in as a pedal: its casing, footswitch and light, drawn round the plug-in's own window.
    struct Pedal {
        let id: UUID
        let name: String
        let on: Bool
        let hue: CGFloat
        let casing: NSRect
        let footswitch: NSRect
        let light: NSRect
        let label: NSRect
    }
    var pedals: [Pedal] = [] { didSet { needsDisplay = true } }
    /// Rails across the board under each row of pedals (Row) or column (Rack).
    var rails: [NSRect] = [] { didSet { needsDisplay = true } }
    var onToggle: ((UUID) -> Void)?
    var empty = true { didSet { if oldValue != empty { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.string])
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); onLayout?() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); DispatchQueue.main.async { [weak self] in self?.onLayout?() } }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        NSGradient(starting: NSColor(white: 0.13, alpha: 1), ending: NSColor(white: 0.06, alpha: 1))?.draw(in: b, angle: -90)
        // Fine carpet grain, like a pedalboard's surface.
        NSColor.white.withAlphaComponent(0.018).setFill()
        var y: CGFloat = 0
        while y < b.height { NSRect(x: 0, y: y, width: b.width, height: 1).fill(); y += 3 }
        for r in rails { drawRail(r) }
        for p in pedals { drawPedal(p) }
        for r in markers { drawPedalMarker(r) }
        if empty {
            let text = NSAttributedString(string: "Click or drag plug-ins from the browser to put them on the board",
                                          attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .semibold),
                                                       .foregroundColor: NSColor.white.withAlphaComponent(0.35)])
            let s = text.size()
            text.draw(at: NSPoint(x: b.midX - s.width / 2, y: b.midY - s.height / 2))
        }
    }

    /// A pedalboard rail: a brushed bar with mounting slots.
    private func drawRail(_ r: NSRect) {
        NSGradient(colors: [NSColor(white: 0.30, alpha: 1), NSColor(white: 0.16, alpha: 1), NSColor(white: 0.24, alpha: 1)])?
            .draw(in: NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3), angle: -90)
        NSColor.black.withAlphaComponent(0.55).setFill()
        var x = r.minX + 18
        while x < r.maxX - 30 {
            NSBezierPath(roundedRect: NSRect(x: x, y: r.midY - 2, width: 26, height: 4), xRadius: 2, yRadius: 2).fill()
            x += 46
        }
    }

    /// A pedal's casing round the plug-in: painted metal in the maker's colour, four screws, the name, a light that
    /// glows while it's on, and a footswitch (click it to turn the plug-in on or off).
    private func drawPedal(_ p: Pedal) {
        let body = NSBezierPath(roundedRect: p.casing, xRadius: 12, yRadius: 12)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.7); shadow.shadowBlurRadius = 10
        shadow.shadowOffset = NSSize(width: 0, height: -4); shadow.set()
        NSColor(calibratedHue: p.hue, saturation: 0.45, brightness: p.on ? 0.42 : 0.26, alpha: 1).setFill()
        body.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(colors: [NSColor.white.withAlphaComponent(0.16), NSColor.clear, NSColor.black.withAlphaComponent(0.28)])?.draw(in: body, angle: -90)
        NSColor.white.withAlphaComponent(0.14).setStroke(); body.lineWidth = 1; body.stroke()
        for (x, y) in [(p.casing.minX + 9, p.casing.minY + 9), (p.casing.maxX - 9, p.casing.minY + 9),
                       (p.casing.minX + 9, p.casing.maxY - 9), (p.casing.maxX - 9, p.casing.maxY - 9)] {
            let r = NSRect(x: x - 3, y: y - 3, width: 6, height: 6)
            NSGradient(starting: NSColor(white: 0.75, alpha: 1), ending: NSColor(white: 0.3, alpha: 1))?.draw(in: NSBezierPath(ovalIn: r), angle: -60)
        }
        // Name.
        let name = NSAttributedString(string: p.name.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .heavy), .foregroundColor: NSColor.white.withAlphaComponent(p.on ? 0.92 : 0.5),
            .kern: 0.6])
        let ns = name.size()
        if ns.width <= p.label.width {
            name.draw(at: NSPoint(x: p.label.midX - ns.width / 2, y: p.label.midY - ns.height / 2))
        } else {
            name.draw(with: p.label, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        // Light.
        let led = NSBezierPath(ovalIn: p.light)
        if p.on {
            NSGraphicsContext.saveGraphicsState()
            let glow = NSShadow(); glow.shadowColor = NSColor.systemRed; glow.shadowBlurRadius = 8; glow.set()
            NSColor(red: 1, green: 0.18, blue: 0.15, alpha: 1).setFill(); led.fill()
            NSGraphicsContext.restoreGraphicsState()
        } else {
            NSColor(red: 0.3, green: 0.05, blue: 0.05, alpha: 1).setFill(); led.fill()
        }
        // Footswitch: a chrome stomp button.
        let f = p.footswitch
        NSGradient(starting: NSColor(white: 0.85, alpha: 1), ending: NSColor(white: 0.28, alpha: 1))?.draw(in: NSBezierPath(ovalIn: f), angle: -70)
        NSGradient(starting: NSColor(white: 0.45, alpha: 1), ending: NSColor(white: 0.9, alpha: 1))?.draw(in: NSBezierPath(ovalIn: f.insetBy(dx: f.width * 0.16, dy: f.height * 0.16)), angle: -70)
    }

    // A footswitch works on the first click, even when the board isn't the active window.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with e: NSEvent) {
        let pt = convert(e.locationInWindow, from: nil)
        if let p = pedals.first(where: { $0.footswitch.insetBy(dx: -6, dy: -6).contains(pt) || $0.light.insetBy(dx: -4, dy: -4).contains(pt) }) {
            onToggle?(p.id)
        } else { super.mouseDown(with: e) }
    }

    /// Where the VE-22 sits in the chain: a red strip with its name.
    private func drawPedalMarker(_ r: NSRect) {
        let path = NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8)
        NSGradient(starting: NSColor(red: 0.85, green: 0.16, blue: 0.22, alpha: 0.9), ending: NSColor(red: 0.5, green: 0.06, blue: 0.1, alpha: 0.9))?.draw(in: path, angle: -90)
        let label = NSAttributedString(string: "VE-22", attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .black),
                                                                    .foregroundColor: NSColor.white])
        let s = label.size()
        NSGraphicsContext.saveGraphicsState()
        if r.height > r.width {
            // Standing strip (Row): the name runs up the strip.
            let t = NSAffineTransform()
            t.translateX(by: r.midX + s.height / 2, yBy: r.midY + s.width / 2)
            t.rotate(byDegrees: -90)
            t.concat()
            label.draw(at: .zero)
        } else {
            label.draw(at: NSPoint(x: r.midX - s.width / 2, y: r.midY - s.height / 2))
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let text = sender.draggingPasteboard.string(forType: .string) else { return false }
        return onDrop?(text, convert(sender.draggingLocation, from: nil)) ?? false
    }
}

struct BoardAreaView: NSViewRepresentable {
    let area: BoardArea
    func makeNSView(context: Context) -> BoardArea { area }
    func updateNSView(_ nsView: BoardArea, context: Context) {}
}

final class Pedalboard: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = Pedalboard()

    enum Layout: String { case row, rack }

    /// Row: side by side, like pedals on a board. Rack: stacked top to bottom, like a studio rack.
    @Published var layout: Layout = Layout(rawValue: UserDefaults.standard.string(forKey: "VE22BoardLayout") ?? "") ?? .row {
        didSet { UserDefaults.standard.set(layout.rawValue, forKey: "VE22BoardLayout"); relayout() }
    }
    @Published var showBrowser: Bool = UserDefaults.standard.object(forKey: "VE22BoardBrowser") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showBrowser, forKey: "VE22BoardBrowser") }
    }

    let area = BoardArea(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
    private(set) var window: NSWindow?
    private weak var m: Studio?

    struct Entry {
        let window: NSWindow
        var resizes = 0
        var frame: PluginFrameView? { window.contentViewController?.view as? PluginFrameView }
        var native: NSSize { frame?.native ?? NSSize(width: 420, height: 520) }
        /// Plug-ins that size themselves (Waves) keep the size set in their own menu: the board can't change it.
        var selfSized: Bool
        /// How far it may grow: ones that redraw 2.5 ×, the rest (magnified, or enlarged on the GPU like Waves) 2 ×.
        var cap: CGFloat {
            guard let f = frame else { return 1.6 }
            return f.mode == .sharp ? 2.5 : 2
        }
    }
    private(set) var entries: [UUID: Entry] = [:]
    private var loading: Set<UUID> = []
    private var failed: Set<UUID> = []
    private var subscriptions: Set<AnyCancellable> = []
    /// The board's cells in chain order (plug-in ids and the VE-22), and where each was put last time.
    private var placed: [(cell: String, rect: NSRect)] = []

    var isOpen: Bool { window != nil }
    /// Whether this plug-in is on the board (loaded or loading).
    func shows(_ id: UUID) -> Bool { entries[id] != nil || loading.contains(id) }
    func bringForward() { window?.makeKeyAndOrderFront(nil) }

    func open(_ studio: Studio) {
        m = studio
        if let w = window { w.makeKeyAndOrderFront(nil); sync(); return }
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 860)
        // A comfortable size, not the whole screen (Dec 5: it opened too big); you can make it bigger.
        let size = NSSize(width: min(screen.width - 48, max(900, screen.width * 0.72)), height: min(screen.height - 48, max(520, screen.height * 0.62)))
        let start = NSRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2, width: size.width, height: size.height).integral
        let w = NSWindow(contentRect: start, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "Pedalboard"
        w.appearance = NSAppearance(named: .darkAqua)
        w.titlebarAppearsTransparent = true
        w.backgroundColor = NSColor(white: 0.07, alpha: 1)
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 720, height: 420)
        w.delegate = self
        w.contentView = NSHostingView(rootView: PedalboardView(m: studio, board: self))
        w.setFrame(start, display: false)
        // A new name: the old one remembered the full-screen size. Your own resizing is kept from now on.
        w.setFrameAutosaveName("VE22Pedalboard2")
        area.onLayout = { [weak self] in self?.relayout() }
        area.onDrop = { [weak self] text, point in self?.drop(text, at: point) ?? false }
        area.onToggle = { [weak self] id in
            guard let m = self?.m, let item = m.chain.first(where: { $0.id == id }) else { return }
            m.setBypass(id, !item.bypassed)
        }
        window = w
        // Any change to the chain (added, removed, moved, bypassed, the VE-22 moved) shows on the board.
        studio.$chain.map { _ in () }.merge(with: studio.$chainLayout.map { _ in () }, studio.$pedalInChain.map { _ in () })
            .sink { [weak self] _ in DispatchQueue.main.async { self?.sync() } }
            .store(in: &subscriptions)
        w.makeKeyAndOrderFront(nil)
        sync()
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        for id in Array(entries.keys) { remove(id) }
        subscriptions.removeAll()
        loading.removeAll(); failed.removeAll(); placed = []
        window = nil
    }

    // MARK: Chain order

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

    // MARK: Keeping the board in step with the chain

    private func sync() {
        guard let m = m, window != nil else { return }
        let items = Self.sequence(m).compactMap { c in m.chain.first { $0.id.uuidString == c.cell } }
        let ids = Set(items.map { $0.id })
        for id in Array(entries.keys) where !ids.contains(id) { remove(id) }
        // A place closed from elsewhere (the plug-in was reloaded or forgotten): put it back.
        for (id, e) in entries where PluginWindows.open[id] !== e.window { window?.removeChildWindow(e.window); entries[id] = nil }
        failed = failed.intersection(ids)
        for item in items where entries[item.id] == nil && !loading.contains(item.id) && !failed.contains(item.id) { load(item) }
        // A bypassed plug-in is dimmed on the board, like a pedal that's off.
        for item in items { entries[item.id]?.window.alphaValue = item.bypassed ? 0.38 : 1 }
        relayout()
    }

    private func load(_ item: VE22ChainItem) {
        guard let m = m else { return }
        loading.insert(item.id)
        // A plug-in shows in one place: its own window closes while it's on the board (the board gets a fresh view).
        var wait = 0.0
        if let own = PluginWindows.open[item.id], (own as? PluginEditorWindow)?.boardSlot != true { own.close(); wait = 0.3 }
        let use: (AUAudioUnit) -> Void = { [weak self] unit in
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                PluginWindows.openWindow(id: item.id, key: item.plugin.id, name: item.plugin.name, vendor: item.plugin.vendor, unit: unit,
                                         title: item.plugin.name, show: false, board: true) { w in self?.attach(item, w) }
            }
        }
        if let running = (m.beforeChain?.slot(for: item.id) ?? m.afterChain?.slot(for: item.id))?.unit {
            use(running)
        } else {
            PluginEditors.unit(for: item) { [weak self] unit, error in
                if let unit = unit { use(unit); return }
                self?.loading.remove(item.id)
                self?.failed.insert(item.id)
                m.chainStatus = "\(item.plugin.name): \(error ?? "couldn't load")"
            }
        }
    }

    /// The plug-in's place is ready (or showing Retry): put it on the board.
    private func attach(_ item: VE22ChainItem, _ w: NSWindow) {
        loading.remove(item.id)
        guard let board = window, let m = m, Self.sequence(m).contains(where: { $0.cell == item.id.uuidString }) else {
            if window == nil || entries[item.id] == nil { w.close() }
            return
        }
        if entries[item.id]?.window === w { relayout(); return }
        entries[item.id] = Entry(window: w, selfSized: PluginSizing.sizesItself(vendor: item.plugin.vendor, name: item.plugin.name))
        w.alphaValue = item.bypassed ? 0.38 : 1
        board.addChildWindow(w, ordered: .above)
        relayout()
    }

    /// A plug-in on the board changed its own size (or its view was reloaded): lay out again, a few times at most
    /// so a plug-in that keeps snapping to its own sizes can't loop.
    func pluginResized(_ id: UUID) {
        guard var e = entries[id], e.resizes < 8 else { return }
        e.resizes += 1
        entries[id] = e
        DispatchQueue.main.async { [weak self] in self?.relayout() }
    }

    private func remove(_ id: UUID) {
        guard let e = entries.removeValue(forKey: id) else { return }
        window?.removeChildWindow(e.window)
        e.window.close()
    }

    // MARK: Layout

    /// Puts every plug-in on the board as big as lets them all fit: one height for all in a Row, one width
    /// for all in a Rack. A plug-in that can't redraw bigger keeps its own size; any that would be smaller
    /// than built-in are scaled down. Centred on the board, in chain order, with the VE-22 between them.
    func relayout() {
        guard let w = window, let m = m, area.window === w else { return }
        let row = layout == .row
        // Each plug-in sits in a pedal casing: a margin round it and a footswitch strip (below in a Row, at the
        // left in a Rack). Every plug-in scales (Waves too, enlarged or shrunk on the GPU) so they all fit at once.
        let pad: CGFloat = 26, gap: CGFloat = 18, mark: CGFloat = row ? 40 : 30
        let edge: CGFloat = 12, foot: CGFloat = row ? 76 : 80
        let box = area.bounds.insetBy(dx: pad, dy: pad)
        let seq = Self.sequence(m).filter { c in
            if c.cell == Studio.pedalCell { return true }
            guard let id = UUID(uuidString: c.cell) else { return false }
            return entries[id] != nil
        }
        area.empty = !seq.contains { $0.cell != Studio.pedalCell } && loading.isEmpty
        guard box.width > 120, box.height > 120 else { return }

        /// The plug-in's own drawing at common height (Row) or width (Rack) `t`.
        func size(_ cell: String, _ t: CGFloat) -> NSSize {
            guard let id = UUID(uuidString: cell), let e = entries[id] else {
                return row ? NSSize(width: mark, height: t) : NSSize(width: t, height: mark)
            }
            let n = e.native
            let k = max(0.3, min(e.cap, row ? t / max(1, n.height) : t / max(1, n.width)))
            return NSSize(width: (n.width * k).rounded(), height: (n.height * k).rounded())
        }
        /// The whole pedal (casing included) along the board.
        func span(_ cell: String, _ t: CGFloat) -> CGFloat {
            let z = size(cell, t)
            guard cell != Studio.pedalCell else { return row ? z.width : z.height }
            return row ? z.width + 2 * edge : z.height + 2 * edge
        }
        func length(_ line: [Cell], _ t: CGFloat) -> CGFloat { line.reduce(0) { $0 + span($1.cell, t) } + gap * CGFloat(max(0, line.count - 1)) }
        let room = row ? box.width : box.height
        let crossRoom = row ? box.height : box.width
        // Like a pedalboard with tiers: the pedals go in as many lines (rows in a Row, columns in a Rack) as makes
        // them biggest, in chain order, each line centred. One common size `t` for all.
        func lines(_ n: Int) -> [[Cell]] {
            let per = Int((Double(seq.count) / Double(n)).rounded(.up))
            return stride(from: 0, to: seq.count, by: max(1, per)).map { Array(seq[$0..<min(seq.count, $0 + per)]) }
        }
        func best(_ ls: [[Cell]]) -> CGFloat {
            let n = CGFloat(ls.count)
            var lo: CGFloat = 30, hi: CGFloat = max(31, (crossRoom - gap * (n - 1)) / n - 2 * edge - foot)
            func fits(_ t: CGFloat) -> Bool { ls.allSatisfy { length($0, t) <= room } }
            if fits(hi) { return hi }
            for _ in 0..<26 { let mid = (lo + hi) / 2; if fits(mid) { lo = mid } else { hi = mid } }
            return lo
        }
        var chosen = lines(1), t = best(chosen)
        if seq.count > 1 {
            for n in 2...seq.count {
                let ls = lines(n), tn = best(ls)
                if tn > t * 1.04 { chosen = ls; t = tn }
            }
        }
        t = t.rounded(.down)
        let block = t + 2 * edge + foot
        let total = CGFloat(chosen.count) * block + gap * CGFloat(chosen.count - 1)
        var crossCursor = (row ? box.minY : box.minX) + max(0, (crossRoom - total) / 2)
        var markers: [NSRect] = [], pedals: [BoardArea.Pedal] = [], rails: [NSRect] = []
        placed = []
        for line in chosen {
          let start = crossCursor
          crossCursor += block + gap
          rails += row ? [NSRect(x: box.minX - 10, y: start + block * 0.22, width: box.width + 20, height: 10),
                          NSRect(x: box.minX - 10, y: start + block * 0.72, width: box.width + 20, height: 10)]
                       : [NSRect(x: start + block * 0.25, y: box.minY - 10, width: 10, height: box.height + 20),
                          NSRect(x: start + block * 0.75, y: box.minY - 10, width: 10, height: box.height + 20)]
          var cursor = (row ? box.minX : box.minY) + max(0, (room - length(line, t)) / 2)
          for s in line {
              let z = size(s.cell, t)
              if s.cell == Studio.pedalCell || UUID(uuidString: s.cell).flatMap({ entries[$0] }) == nil {
                  let r = (row ? NSRect(x: cursor, y: start, width: z.width, height: block)
                               : NSRect(x: start, y: cursor, width: block, height: z.height)).integral
                  cursor += (row ? z.width : z.height) + gap
                  placed.append((s.cell, r))
                  markers.append(r)
                  continue
              }
              guard let id = UUID(uuidString: s.cell), let e = entries[id] else { continue }
              let casing: NSRect, plugin: NSRect, footRect: NSRect
              if row {
                  casing = NSRect(x: cursor, y: start, width: z.width + 2 * edge, height: block)
                  plugin = NSRect(x: casing.minX + edge, y: casing.minY + edge + (t - z.height) / 2, width: z.width, height: z.height)
                  footRect = NSRect(x: casing.minX, y: casing.maxY - foot, width: casing.width, height: foot)
              } else {
                  casing = NSRect(x: start, y: cursor, width: block, height: z.height + 2 * edge)
                  plugin = NSRect(x: casing.minX + foot + edge + (t - z.width) / 2, y: casing.minY + edge, width: z.width, height: z.height)
                  footRect = NSRect(x: casing.minX, y: casing.minY, width: foot, height: casing.height)
              }
              cursor += (row ? casing.width : casing.height) + gap
              let r = plugin.integral
              placed.append((s.cell, casing.integral))
              let item = m.chain.first { $0.id == id }
              // Top to bottom in the strip: light, name, footswitch (none overlapping).
              let sw: CGFloat = 32
              let light = NSRect(x: footRect.midX - 4, y: footRect.minY + 6, width: 8, height: 8)
              let label = NSRect(x: footRect.minX + 6, y: light.maxY + 3, width: footRect.width - 12, height: 14)
              let footswitch = NSRect(x: footRect.midX - sw / 2, y: label.maxY + 6, width: sw, height: sw)
              pedals.append(BoardArea.Pedal(id: id, name: item?.plugin.name ?? "", on: !(item?.bypassed ?? false),
                                            hue: Self.hue(item?.plugin.vendor ?? ""), casing: casing.integral,
                                            footswitch: footswitch.integral, light: light, label: label))
              // Own-size plug-ins that aren't GPU-enlarged (Waves is): magnified to their place by the window.
              if let f = e.frame {
                  // Below its own size every plug-in is magnified down as a whole picture (sharp ones like Pro-Q
                  // refuse to redraw under their minimum and were cut off); GPU-enlarged ones (Waves) scale themselves.
                  let smaller = r.height < f.native.height - 1
                  f.boardOverride = f.gpuMagnify ? nil
                      : (f.mode == .native && abs(r.height - f.native.height) > 1) || (f.mode == .sharp && smaller) ? .magnify : nil
              }
              let frame = w.convertToScreen(area.convert(r, to: nil))
              if abs(e.window.frame.minX - frame.minX) > 0.5 || abs(e.window.frame.minY - frame.minY) > 0.5
                  || abs(e.window.frame.width - frame.width) > 0.5 || abs(e.window.frame.height - frame.height) > 0.5 {
                  e.window.setFrame(frame, display: true)
              }
          }
        }
        area.markers = markers
        area.pedals = pedals
        area.rails = rails
    }

    /// The maker's colour for a pedal's casing (same for every plug-in from one maker).
    static func hue(_ vendor: String) -> CGFloat {
        var h: UInt32 = 7
        for b in vendor.utf8 { h = h &* 31 &+ UInt32(b) }
        return CGFloat(h % 360) / 360
    }

    // MARK: Drops on the board

    /// Plug-ins from the browser (or a cell from the routing strip) dropped on the board go in where they land.
    private func drop(_ text: String, at point: NSPoint) -> Bool {
        guard let m = m else { return false }
        let row = layout == .row
        let before = placed.first { row ? point.x < $0.rect.midX : point.y < $0.rect.midY }
        let index = before.flatMap { b in m.chainLayout.firstIndex(of: b.cell) } ?? Self.endIndex(m)
        if text.hasPrefix("plugins:") {
            m.dropPlugins(text.dropFirst(8).components(separatedBy: "\n"), at: index)
            return true
        }
        if text.hasPrefix("cell:"), let from = Int(text.dropFirst(5)) {
            m.moveCell(from: from, to: from < index ? index - 1 : index)
            return true
        }
        return false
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
                BoardAreaView(area: board.area)
                if board.showBrowser {
                    PedalBrowser(m: m).frame(width: 300)
                }
            }
        }
        .frame(minWidth: 720, minHeight: 400)
        .background(Color(white: 0.07))
    }
}

/// The order of the chain across the top, Logic-style: Input → each plug-in → Output, with the VE-22 where
/// it sits. Each name has its on/off switch; drag names to reorder, right-click to move or remove.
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
            Picker("", selection: $board.layout) {
                Text("Row").tag(Pedalboard.Layout.row)
                Text("Rack").tag(Pedalboard.Layout.rack)
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 120)
            .help("Row: side by side like a pedalboard. Rack: stacked like a studio rack.")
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
        Text(m.chainStatus).font(.system(size: 9)).foregroundColor(.secondary).lineLimit(1)
            .padding(.leading, 116).padding(.bottom, 1)
    }

    private var wire: some View {
        Rectangle().fill(Color.white.opacity(0.25)).frame(width: 14, height: 1.5)
    }

    private func end(_ title: String, _ icon: String) -> some View {
        Label(title, systemImage: icon).font(.system(size: 11, weight: .semibold)).foregroundColor(.secondary).fixedSize()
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
                    .foregroundColor(item.bypassed ? .secondary : .white)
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
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 82, maximum: 140), spacing: 8)], spacing: 10) {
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
            PluginArtwork(plugin: plugin).frame(height: 84).frame(maxWidth: .infinity)
            Text(plugin.name).font(.system(size: 10, weight: .semibold)).lineLimit(1).foregroundColor(.white)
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
            if let image = art.image(plugin.id) {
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
    /// The board with two non-Waves plug-ins (Waves stays out of automatic runs): the window opens at a moderate size,
    /// every plug-in fits on the board at once without overlapping, each sits in a pedal casing, and clicking a
    /// footswitch turns its plug-in off and on. Test runs never save the chain or profiles.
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
        after(7) {
            guard let w = board.window else { say("board opens", false, "no window"); print("{\"done\": true, \"failures\": \(failures + 1)}"); fflush(stdout); _exit(1) }
            let v = NSScreen.main?.visibleFrame ?? .zero
            say("the board opens at a moderate size, not the whole screen", w.frame.width <= v.width * 0.8 && w.frame.height <= v.height * 0.8,
                "window \(Int(w.frame.width))x\(Int(w.frame.height)) on a screen \(Int(v.width))x\(Int(v.height))")
            let area = w.convertToScreen(board.area.convert(board.area.bounds, to: nil))
            let frames = board.entries.values.map { $0.window.frame }
            var overlap = false
            for a in frames.indices { for b in frames.indices where b > a && frames[a].insetBy(dx: 1, dy: 1).intersects(frames[b]) { overlap = true } }
            let inside = frames.allSatisfy { area.insetBy(dx: -1, dy: -1).contains($0) }
            say("every plug-in is on the board at once, none overlapping", frames.count == items.count && inside && !overlap,
                "plug-ins \(frames.count)/\(items.count), inside the board \(inside), overlapping \(overlap), sizes \(frames.map { "\(Int($0.width))x\(Int($0.height))" })")
            let pedals = board.area.pedals
            let wrapped = pedals.count == items.count && pedals.allSatisfy { p in
                guard let e = board.entries[p.id] else { return false }
                let r = board.area.convert(w.convertFromScreen(e.window.frame), from: nil)
                return p.casing.insetBy(dx: -1, dy: -1).contains(r) && p.casing.contains(p.footswitch) && !r.intersects(p.footswitch)
                    && !p.label.intersects(p.footswitch) && !p.label.intersects(p.light)
            }
            say("each plug-in sits in a pedal casing with a footswitch", wrapped, "pedals \(pedals.count)")
            // Picture of the board.
            // Only the board and its plug-ins' windows: never anything else on the screen.
            let ids = ([w] + (w.childWindows ?? [])).map { CGWindowID($0.windowNumber) }
            let array = ids.map { UnsafeRawPointer(bitPattern: UInt($0))! } as CFArray
            if let cg = CGImage(windowListFromArrayScreenBounds: .null, windowArray: array, imageOption: [.boundsIgnoreFraming]) {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("ve22-board.png")
                if let d = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) { try? d.write(to: url) }
                print("{\"boardPicture\": \"\(url.path)\"}")
            }
            // Footswitch: a real click on the first pedal's switch turns it off, another turns it back on.
            guard let p = pedals.first else { print("{\"done\": true, \"failures\": \(failures)}"); fflush(stdout); _exit(failures == 0 ? 0 : 1) }
            func click() {
                let wp = board.area.convert(NSPoint(x: p.footswitch.midX, y: p.footswitch.midY), to: nil)
                for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let e = NSEvent.mouseEvent(with: t, location: wp, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: t == .leftMouseDown ? 1 : 0) {
                        w.sendEvent(e)
                    }
                }
            }
            click()
            after(0.5) {
                let off = m.chain.first { $0.id == p.id }?.bypassed ?? false
                click()
                after(0.5) {
                    let on = !(m.chain.first { $0.id == p.id }?.bypassed ?? true)
                    say("clicking a pedal's footswitch turns the plug-in off and on", off && on, "after one click bypassed \(off), after two on \(on)")
                    w.close()
                    after(0.5) {
                        print("{\"done\": true, \"failures\": \(failures)}")
                        fflush(stdout)
                        _exit(failures == 0 ? 0 : 1)
                    }
                }
            }
        }
    }
}
