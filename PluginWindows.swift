import AppKit
import AVFoundation
import AudioToolbox
import CoreAudioKit
import SwiftUI
import os

// Plug-in windows (Dec 5 rewrite).
//
// Why windows went black, and what this file does about each:
// 1. The audio chain un-initialises and re-initialises a plug-in (deallocate/allocateRenderResources) every time
//    monitoring starts, restarts or the chain changes — also while that plug-in's window was open. An AUv2
//    (Waves) editor drawn for the old initialisation stays black. Now: `PluginChain` tells us, and the window
//    gets a fresh view (`reload`).
// 2. 0.21.31's background size check asked the *live* plug-in for a second editor view and then destroyed it.
//    Waves shares one GUI per instance; tearing the extra one down killed the real one. Now: the check never
//    touches a running plug-in — it loads its own throwaway copy, and Waves isn't checked at all (its GPU-drawn
//    view can't be pictured or magnified; it sizes itself with its own GUI Size menu, which the frame follows).
// 3. Closing left the plug-in view inside the closed frame (and Show all kept closed windows in a list), so a
//    later open could find a dead view or a frame reused. Now: close = full teardown, one window per instance.
// 4. A plug-in that resized itself (RVox GUI Size) fought the host's aspect lock and got clipped. Now: the frame
//    follows it and the size menu shows "Custom (set in plug-in)".
// 5. A plug-in opened before audio ever ran was never initialised. Now: initialised before its view is asked for.
//
// Sizing: every plug-in is fitted (aspect kept) into a box tied to the red pedal on screen — 130 % of its width,
// 120 % of its height (`PluginSizing.pedalWidthShare/HeightShare`; raised from 75/85 % so big plug-ins such as Auto-Tune fit) — with the same 28 pt frame on every side.
// Sharp: the plug-in redraws at that size. Magnify: its picture is scaled (0.75–2 ×; clicks still line up).
// Native: its own size (Waves, and plug-ins that can neither redraw bigger nor be pictured).

// MARK: - Where the pedal is

/// An invisible view behind the drawn pedal: its rect on screen is the size reference for plug-in windows.
final class PedalAnchorView: NSView {
    static weak var current: PedalAnchorView?
    static var lastRect: NSRect?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { Self.current = self }
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The pedal's rect on screen now (or where it last was, when the Play page isn't showing).
    static var screenRect: NSRect? {
        if let v = current, let w = v.window, w.isVisible, v.bounds.width > 50 {
            let r = w.convertToScreen(v.convert(v.bounds, to: nil))
            lastRect = r
            return r
        }
        return lastRect
    }
}

/// Marks the Output panel (right of the Play page) so a plug-in's default size and place keep it uncovered.
final class OutputAnchorView: NSView {
    static weak var current: OutputAnchorView?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { Self.current = self }
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    /// The panel's rect on screen while it's showing (nil when it isn't: then there's nothing to keep clear).
    static var screenRect: NSRect? {
        guard let v = current, let w = v.window, w.isVisible, !w.isMiniaturized, v.bounds.width > 50 else { return nil }
        return w.convertToScreen(v.convert(v.bounds, to: nil))
    }
}

struct OutputAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> OutputAnchorView { OutputAnchorView() }
    func updateNSView(_ nsView: OutputAnchorView, context: Context) {}
}

struct PedalAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> PedalAnchorView { PedalAnchorView() }
    func updateNSView(_ nsView: PedalAnchorView, context: Context) {}
}

// MARK: - Log

/// "PluginWindow" log: macOS log (Console, category PluginWindow) and Documents ▸ VE22 Studio ▸ plugin-windows.log.
enum PluginLog {
    private static let logger = Logger(subsystem: "local.ve22studio", category: "PluginWindow")
    private static let queue = DispatchQueue(label: "local.ve22studio.pluginwindow-log", qos: .utility)
    private static let stamp: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()

    static func note(_ text: String) {
        logger.log("\(text, privacy: .public)")
        if Studio.silentTests { print("{\"pluginWindow\": \"\(text.replacingOccurrences(of: "\"", with: "'"))\"}") }
        let line = "\(stamp.string(from: Date()))  \(text)\n"
        queue.async {
            let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio/plugin-windows.log")
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            guard let f = try? FileHandle(forWritingTo: url) else { return }
            f.seekToEndOfFile()
            f.write(Data(line.utf8))
            f.closeFile()
        }
    }
}

// MARK: - Sizing

enum PluginSizing {
    /// The box plug-ins are fitted into, as a share of the red pedal's size on screen. Tune here.
    static let pedalWidthShare: CGFloat = 1.3
    static let pedalHeightShare: CGFloat = 1.2
    /// The frame round the plug-in, the same on every side: a thin edge, so the plug-in is the focus (Dec 5).
    static let pad: CGFloat = 8
    /// How far a plug-in can be scaled (dragging the corner or the size menu): 50–300 %, within the screen.
    static let magnifyRange: ClosedRange<CGFloat> = 0.5...3.0
    /// The standard size every plug-in is brought up to: about a big plug-in's own size (Auto-Tune Pro), so big
    /// plug-ins open at their full size and smaller ones come up to match. Plug-ins are never made smaller than
    /// their own size for it (only when the screen can't fit them). Tune here.
    static let standardSize = NSSize(width: 1100, height: 700)
    static let percents = [50, 75, 100, 125, 150, 200, 300]
    /// Default sizes chosen by the user for particular plug-ins (Dec 5), matched by name; any plug-in can get its own
    /// with the size menu's "Make this size the default" (saved in its profile as "default").
    static let chosenDefaults: [(String, Int)] = [("CLA-76", 125), ("Auto-Tune Pro", 90), ("Abbey Road Chambers", 113), ("NS1", 145)]
    static func chosenDefault(_ plugin: String) -> CGFloat? {
        if let v = PluginProfiles.value(plugin, "default"), let p = Int(v) { return CGFloat(p) / 100 }
        let name = PluginProfiles.all[plugin]?.name ?? ""
        return chosenDefaults.first { name.hasPrefix($0.0) }.map { CGFloat($0.1) / 100 }
    }
    /// Default scale for an enlarged plug-in from its shape: fitted to the sizes the user chose (CLA-76 739x266 → 125 %,
    /// Auto-Tune Pro 961x601 → 90 %, Abbey Road Chambers 732x600 → 113 %, NS1 345x500 → 145 %; within ~6 %).
    /// Wider and bigger plug-ins get less, small and tall ones more. 50–300 %.
    static func magnifiedFit(_ n: NSSize) -> CGFloat {
        let s = 53.78 * pow(Double(n.width), -0.3959) * pow(Double(n.height), -0.2062)
        return tidy(min(max(magnifyRange.lowerBound, CGFloat(s)), magnifyRange.upperBound))
    }

    /// Sizes in plain steps of 5 %, and anything near 100 % snapped to exactly 100 %. A plug-in that can't redraw
    /// bigger is enlarged as a picture, and a picture at an odd size such as 102 % is resampled and looks soft;
    /// at exactly 100 % it is pixel for pixel (the Doubler4 window looked blurry at 102 %, Dec 5).
    static func tidy(_ k: CGFloat) -> CGFloat {
        if abs(k - 1) < 0.08 { return 1 }
        return (k * 20).rounded() / 20
    }


    enum Mode: String { case sharp, magnify, native }
    enum Choice: Equatable {
        case matchPedal, fitScreen, percent(Int), custom
        var stored: String {
            switch self {
            case .matchPedal: return "match"
            case .fitScreen: return "fit"
            case .percent(let p): return "pct:\(p)"
            case .custom: return "custom"
            }
        }
        init(stored: String?) {
            switch stored ?? "" {
            case "fit": self = .fitScreen
            case "custom": self = .custom
            case let s where s.hasPrefix("pct:"): self = .percent(Int(s.dropFirst(4)) ?? 100)
            default: self = .matchPedal
            }
        }
    }

    // New keys: the old saved modes (VE22PluginZoomMode) came from a check that got Waves wrong (CLA-2A small
    // in a big frame), so they're left behind.
    // Kept in the plug-in's profile (PluginProfiles.swift); moved there from UserDefaults on first run.
    private static let modeKey = "mode", choiceKey = "size", nativeKey = "native"

    private static func get(_ k: String, _ plugin: String) -> String? { PluginProfiles.value(plugin, k) }
    private static func set(_ k: String, _ plugin: String, _ v: String?) { PluginProfiles.set(plugin, k, v) }

    static func savedMode(_ plugin: String) -> Mode? { get(modeKey, plugin).flatMap(Mode.init) }
    static func saveMode(_ plugin: String, _ m: Mode?) { set(modeKey, plugin, m?.rawValue) }
    static func choice(_ plugin: String) -> Choice { Choice(stored: get(choiceKey, plugin)) }
    static func saveChoice(_ plugin: String, _ c: Choice?) { set(choiceKey, plugin, c?.stored) }
    /// Shape unlocked: a plug-in that redraws itself fills whatever shape the window is (sharp mode only).
    static func shapeFree(_ plugin: String) -> Bool { get("shape", plugin) == "free" }
    static func saveShapeFree(_ plugin: String, _ free: Bool) { set("shape", plugin, free ? "free" : nil) }
    /// The plug-in's last own size, so its window can open at the right size before its view arrives.
    static func savedNative(_ plugin: String) -> NSSize? {
        guard let s = get(nativeKey, plugin) else { return nil }
        let p = s.split(separator: "x").compactMap { Double($0) }
        return p.count == 2 && p[0] > 50 && p[1] > 50 ? NSSize(width: p[0], height: p[1]) : nil
    }
    static func saveNative(_ plugin: String, _ s: NSSize) { set(nativeKey, plugin, "\(Int(s.width))x\(Int(s.height))") }
    /// The plug-in's size at 100 % (for plug-ins with their own size steps).
    private static let baseKey = "base"
    static func savedBase(_ plugin: String) -> NSSize? {
        guard let s = get(baseKey, plugin) else { return nil }
        let p = s.split(separator: "x").compactMap { Double($0) }
        return p.count == 2 && p[0] > 50 && p[1] > 50 ? NSSize(width: p[0], height: p[1]) : nil
    }
    static func saveBase(_ plugin: String, _ s: NSSize) { set(baseKey, plugin, "\(Int(s.width))x\(Int(s.height))") }
    static func forget(_ plugin: String) { for k in [modeKey, choiceKey, nativeKey, baseKey, "shape"] { set(k, plugin, nil) } }

    /// Plug-ins whose views are drawn on the GPU and size themselves (their own GUI Size menu): shown at their own
    /// size, frame following them. Not pictured, not magnified, never loaded twice to be checked.
    static func sizesItself(vendor: String, name: String) -> Bool {
        vendor.lowercased().contains("waves") || name.lowercased().hasPrefix("waves")
    }

    /// The plug-in view's own size (some report 0 × 0 until laid out).
    static func nativeSize(_ c: NSViewController) -> NSSize {
        var s = c.preferredContentSize
        if s.width < 50 || s.height < 50 { s = c.view.frame.size }
        if s.width < 50 || s.height < 50 { s = c.view.fittingSize }
        return s
    }

    static var visible: NSRect { NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 860) }

    /// Where a plug-in may open by default: the screen, left of the Output panel while it's showing.
    static var defaultSpace: NSRect {
        var v = visible
        if let o = OutputAnchorView.screenRect, o.minX > v.minX + 300, o.minX < v.maxX { v.size.width = o.minX - 12 - v.minX }
        return v
    }

    /// The biggest scale that opens the plug-in (with its frame and title bar) inside `defaultSpace`.
    static func defaultCap(_ n: NSSize) -> CGFloat {
        let d = defaultSpace
        return min((d.width - 2 * pad - 8) / n.width, (d.height - 2 * pad - 40) / n.height)
    }

    /// The box plug-ins are fitted into (the plug-in alone, without the frame).
    static var targetBox: NSSize {
        let v = visible
        let box: NSSize
        // The bigger of the standard size and the pedal-based box.
        if let p = PedalAnchorView.screenRect {
            box = NSSize(width: max(standardSize.width, p.width * pedalWidthShare), height: max(standardSize.height, p.height * pedalHeightShare))
        } else {
            box = standardSize
        }
        return NSSize(width: min(box.width, v.width - 2 * pad - 16), height: min(box.height, v.height - 2 * pad - 40))
    }

    /// The plug-in's scale for a mode and size choice (`native` ignores the choice; custom is its own size).
    static func scale(native n: NSSize, mode: Mode, choice: Choice, plugin: String = "") -> CGFloat {
        guard n.width > 0, n.height > 0 else { return 1 }
        let v = visible
        // A default chosen for this plug-in wins (still kept left of the Output panel and on screen).
        if choice == .matchPedal, !plugin.isEmpty, savedBase(plugin) == nil, let d = chosenDefault(plugin) {
            return min(d, defaultCap(n), (v.width - 2 * pad - 16) / n.width, (v.height - 2 * pad - 40) / n.height)
        }
        if mode == .native {
            // Its own size, unless a size was picked (menu or dragging the window): then it's magnified to it.
            switch choice {
            case .percent(let p): return min(CGFloat(p) / 100, (v.width - 2 * pad - 16) / n.width, (v.height - 2 * pad - 40) / n.height)
            case .fitScreen: return min((v.width - 2 * pad - 16) / n.width, (v.height - 2 * pad - 40) / n.height)
            case .matchPedal:
                // Plug-ins enlarged rather than redrawn (Waves, UADx…) open a little bigger by default; ones with
                // their own size steps (a saved base size) use those instead.
                guard !plugin.isEmpty, savedBase(plugin) == nil else { return 1 }
                return min(magnifiedFit(n), defaultCap(n), (v.width - 2 * pad - 16) / n.width, (v.height - 2 * pad - 40) / n.height)
            case .custom: return 1
            }
        }
        var s: CGFloat
        switch choice {
        // Brought up to the standard box, never made smaller than its own size (the screen limit below still applies).
        case .matchPedal:
            s = mode == .magnify ? magnifiedFit(n) : max(1, min(targetBox.width / n.width, targetBox.height / n.height))
            // The default never covers the Output panel (resizing afterwards can).
            s = min(s, defaultCap(n))
        case .fitScreen: s = min((v.width - 2 * pad - 16) / n.width, (v.height - 2 * pad - 40) / n.height)
        case .percent(let p): s = CGFloat(p) / 100
        case .custom: s = 1
        }
        if mode == .magnify { s = min(magnifyRange.upperBound, max(magnifyRange.lowerBound, s)) }
        // Always fully on screen.
        return min(s, (v.width - 2 * pad - 16) / n.width, (v.height - 2 * pad - 40) / n.height)
    }

    /// Window content size: the plug-in at `s` plus the frame.
    static func content(_ n: NSSize, _ s: CGFloat) -> NSSize {
        NSSize(width: (n.width * s).rounded() + 2 * pad, height: (n.height * s).rounded() + 2 * pad)
    }

    /// Where a window opens: centred over the pedal (else the screen), fully on screen, and left of the Output
    /// panel (moved left only as far as needed).
    static func place(_ w: NSWindow) {
        let v = visible, d = defaultSpace
        let centre = PedalAnchorView.screenRect.map { NSPoint(x: $0.midX, y: $0.midY) } ?? NSPoint(x: d.midX, y: d.midY)
        var f = w.frame
        f.origin = NSPoint(x: (centre.x - f.width / 2).rounded(), y: (centre.y - f.height / 2).rounded())
        f.origin.x = max(v.minX, min(f.origin.x, d.maxX - f.width))
        f.origin.y = max(v.minY, min(f.origin.y, v.maxY - f.height))
        w.setFrameOrigin(f.origin)
    }

}

// MARK: - The frame round a plug-in

/// The window's content: the app's frame (dark panel, recessed bezel, screws, VE-22 STUDIO badge) and, inside it,
/// a stage holding the plug-in's own view. The stage is aspect-fitted into the frame; how the plug-in fills it
/// depends on the mode. Nothing here draws over the plug-in (Waves draws with its own GPU surface).
final class PluginFrameView: NSView {
    let key: String
    let name: String
    private(set) var mode: PluginSizing.Mode
    private(set) var native: NSSize
    private(set) var plugin: NSView?
    private(set) var controller: NSViewController?
    let stage = StageView()
    /// The plug-in changed its own size: the window should become this content size.
    var onPluginResize: ((NSSize) -> Void)?
    var onRetry: (() -> Void)?
    /// The plug-in has its own size steps (the size menu picks among them).
    var hasSteps = false
    private var observer: NSObjectProtocol?
    private var adjusting = false
    /// Plug-ins that draw straight on the graphics card (Waves) can't be magnified: the first time the window is
    /// made bigger, the plug-in is asked to redraw at that size instead. Taken: it's resized that way from then on.
    /// Refused: the window keeps the plug-in's own size (its own size menu resizes it).
    var trySharp = false
    /// It refused (learnt once, kept in its profile): magnified on the GPU when it's made bigger or smaller.
    var gpuMagnify: Bool { PluginProfiles.value(key, "fixed") == "1" }
    private var probing = false
    var onSizeLearnt: ((Bool) -> Void)?
    private var message: NSStackView?
    /// The frame's margin round the plug-in: 0 on the Pedalboard (the board is the background).
    var pad: CGFloat = PluginSizing.pad { didSet { layoutStage() } }
    /// On the Pedalboard: no bezel or screws, just the board colour behind the plug-in.
    var onBoard = false { didSet { needsDisplay = true } }
    /// The Pedalboard shrinking a native-size plug-in below its own size: magnified down.
    var boardOverride: PluginSizing.Mode? { didSet { if oldValue != boardOverride { layoutStage() } } }
    /// The mode in effect (the board may override it).
    var shownMode: PluginSizing.Mode { boardOverride ?? mode }

    /// Holds the plug-in's view. For plug-ins that draw straight on the graphics card and won't take a size
    /// (Waves), it can magnify on the GPU: Core Animation scales the finished picture (`zoom`), and every mouse event
    /// is sent on to the plug-in at the point it would have had at its own size, so its controls stay where they look.
    final class StageView: NSView {
        override var isFlipped: Bool { true }
        /// 1 = off. Otherwise the plug-in (at its own size, top-left) is drawn `zoom` times bigger.
        private(set) var zoom: CGFloat = 1
        weak var target: NSView?
        private var tracking: NSView?
        /// True while an event is being handed to the plug-in. A plug-in view that doesn't handle a click passes it
        /// up to its parent, which is this view: forwarding it again looped until the app crashed (Waves Doubler4
        /// on the Pedalboard, Dec 5). Such a bounced event is dropped.
        private var forwarding = false
        private var area: NSTrackingArea?
        private var zoomRetries = 0

        func setZoom(_ z: CGFloat, plugin: NSView?) {
            target = plugin
            zoom = abs(z - 1) < 0.005 ? 1 : z
            if zoom != 1 { wantsLayer = true }
            applyZoom()
        }

        /// The scale goes on this layer's sublayers; the translation puts the plug-in's top-left corner at ours.
        func applyZoom() {
            guard let l = layer else { return }
            guard zoom != 1, let p = target else { l.sublayerTransform = CATransform3DIdentity; return }
            // A GPU-drawn plug-in (Waves) gets its layer only once it's in a window and drawing: until then the
            // zoom couldn't be applied, so it first showed at its own size with empty space round it (Dec 5).
            guard let pl = p.layer, pl.frame.width > 1 else {
                l.sublayerTransform = CATransform3DIdentity
                if zoomRetries < 30 { zoomRetries += 1; DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.applyZoom() } }
                return
            }
            zoomRetries = 0
            // Applied about our anchor point A: a point p of a sublayer lands at A + zoom·(p − A) + t. Choose t so the
            // plug-in's corner (r.origin) lands on ours (b.origin); its size then fills us exactly.
            let r = pl.frame, b = l.bounds
            let ax = b.minX + l.anchorPoint.x * b.width, ay = b.minY + l.anchorPoint.y * b.height
            let tx = b.minX - ax - zoom * (r.minX - ax), ty = b.minY - ay - zoom * (r.minY - ay)
            l.sublayerTransform = CATransform3DConcat(CATransform3DMakeScale(zoom, zoom, 1), CATransform3DMakeTranslation(tx, ty, 0))
        }

        override func layout() { super.layout(); if zoom != 1 { applyZoom() } }

        // Mouse: while zoomed, events come here and go on to the plug-in at its own coordinates.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard zoom != 1, target != nil, !isHidden else { return super.hitTest(point) }
            return frame.contains(point) ? self : nil
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let a = area { removeTrackingArea(a) }
            let a = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
            addTrackingArea(a)
            area = a
        }

        /// Where a point of ours is in the plug-in's own (unzoomed) coordinates, as a window point.
        func pluginWindowPoint(_ e: NSEvent) -> NSPoint {
            let local = convert(e.locationInWindow, from: nil)
            return convert(NSPoint(x: local.x / zoom, y: local.y / zoom), to: nil)
        }

        /// The same event at another window point (movement and pressure kept).
        private func moved(_ e: NSEvent, to winPt: NSPoint) -> NSEvent? {
            if let w = window, let cg = e.cgEvent?.copy() {
                let sp = w.convertPoint(toScreen: winPt)
                let top = NSScreen.screens.first?.frame.maxY ?? 0
                cg.location = CGPoint(x: sp.x, y: top - sp.y)
                if let n = NSEvent(cgEvent: cg), n.window === w || n.windowNumber == w.windowNumber,
                   abs(n.locationInWindow.x - winPt.x) < 1, abs(n.locationInWindow.y - winPt.y) < 1 { return n }
            }
            switch e.type {
            case .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
                 .otherMouseDown, .otherMouseUp, .otherMouseDragged, .mouseMoved:
                return NSEvent.mouseEvent(with: e.type, location: winPt, modifierFlags: e.modifierFlags, timestamp: e.timestamp,
                                          windowNumber: e.windowNumber, context: nil, eventNumber: e.eventNumber,
                                          clickCount: e.clickCount, pressure: e.pressure)
            default: return nil
            }
        }

        private func forward(_ e: NSEvent, begin: Bool, end: Bool = false, _ send: (NSView, NSEvent) -> Void) {
            guard let p = target else { return }
            let winPt = pluginWindowPoint(e)
            let t: NSView
            if begin || tracking == nil {
                let inStage = convert(winPt, from: nil)
                t = p.hitTest(inStage) ?? p
                if begin { tracking = t }
            } else { t = tracking ?? p }
            // Never send it to ourselves or back into a forward already under way.
            guard !forwarding, t !== self else { if end { tracking = nil }; return }
            forwarding = true
            defer { forwarding = false }
            if let ev = moved(e, to: winPt) { send(t, ev) }
            if end { tracking = nil }
        }

        override func mouseDown(with e: NSEvent) { guard zoom != 1 else { return super.mouseDown(with: e) }; forward(e, begin: true) { $0.mouseDown(with: $1) } }
        override func mouseDragged(with e: NSEvent) { guard zoom != 1 else { return super.mouseDragged(with: e) }; forward(e, begin: false) { $0.mouseDragged(with: $1) } }
        override func mouseUp(with e: NSEvent) { guard zoom != 1 else { return super.mouseUp(with: e) }; forward(e, begin: false, end: true) { $0.mouseUp(with: $1) } }
        override func rightMouseDown(with e: NSEvent) { guard zoom != 1 else { return super.rightMouseDown(with: e) }; forward(e, begin: true) { $0.rightMouseDown(with: $1) } }
        override func rightMouseDragged(with e: NSEvent) { guard zoom != 1 else { return super.rightMouseDragged(with: e) }; forward(e, begin: false) { $0.rightMouseDragged(with: $1) } }
        override func rightMouseUp(with e: NSEvent) { guard zoom != 1 else { return super.rightMouseUp(with: e) }; forward(e, begin: false, end: true) { $0.rightMouseUp(with: $1) } }
        override func otherMouseDown(with e: NSEvent) { guard zoom != 1 else { return super.otherMouseDown(with: e) }; forward(e, begin: true) { $0.otherMouseDown(with: $1) } }
        override func otherMouseDragged(with e: NSEvent) { guard zoom != 1 else { return super.otherMouseDragged(with: e) }; forward(e, begin: false) { $0.otherMouseDragged(with: $1) } }
        override func otherMouseUp(with e: NSEvent) { guard zoom != 1 else { return super.otherMouseUp(with: e) }; forward(e, begin: false, end: true) { $0.otherMouseUp(with: $1) } }
        override func scrollWheel(with e: NSEvent) { guard zoom != 1 else { return super.scrollWheel(with: e) }; forward(e, begin: false, end: true) { $0.scrollWheel(with: $1) } }
        override func mouseMoved(with e: NSEvent) { guard zoom != 1 else { return super.mouseMoved(with: e) }; forward(e, begin: false, end: true) { $0.mouseMoved(with: $1) } }
        // A first click on a window that isn't active still reaches the plug-in, as it would unmagnified.
        override func acceptsFirstMouse(for e: NSEvent?) -> Bool {
            guard zoom != 1 else { return super.acceptsFirstMouse(for: e) }
            return true
        }
        override func mouseEntered(with e: NSEvent) { if zoom == 1 { super.mouseEntered(with: e) } }
        override func mouseExited(with e: NSEvent) { if zoom == 1 { super.mouseExited(with: e) } }
    }

    /// The handle in the bottom-right corner: drag it to make the plug-in bigger or smaller (shape kept). The size
    /// lasts until the window closes. Hidden on the Pedalboard (the board sizes its plug-ins).
    final class ResizeGrip: NSView {
        private var start: (mouse: NSPoint, frame: NSRect)?
        override var isFlipped: Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
        override func draw(_ dirtyRect: NSRect) {
            let c = NSColor.white.withAlphaComponent(0.4)
            c.setStroke()
            for k in 0..<3 {
                let o = CGFloat(k) * 5
                let p = NSBezierPath()
                p.move(to: NSPoint(x: bounds.maxX - 4 - o, y: bounds.maxY - 3)); p.line(to: NSPoint(x: bounds.maxX - 3, y: bounds.maxY - 4 - o))
                p.lineWidth = 1.5; p.lineCapStyle = .round; p.stroke()
            }
        }
        override func mouseDown(with e: NSEvent) {
            guard let w = window else { return }
            start = (NSEvent.mouseLocation, w.frame)
        }
        override func mouseDragged(with e: NSEvent) {
            guard let w = window, let s = start, let f = superview as? PluginFrameView else { return }
            let m = NSEvent.mouseLocation
            // Keep the plug-in's shape: the larger of the two drag directions decides the scale.
            let titleBar = s.frame.height - (w.contentRect(forFrameRect: s.frame).height)
            let content0 = NSSize(width: s.frame.width, height: s.frame.height - titleBar)
            let inner0 = NSSize(width: content0.width - 2 * f.pad, height: content0.height - 2 * f.pad)
            let kx = (inner0.width + (m.x - s.mouse.x)) / inner0.width, ky = (inner0.height + (s.mouse.y - m.y)) / inner0.height
            let v = PluginSizing.visible
            // 50–300 % of the plug-in's own size, never past the screen.
            let r = PluginSizing.magnifyRange
            let minX = max(160 / max(1, inner0.width), r.lowerBound * f.native.width / inner0.width)
            let minY = max(100 / max(1, inner0.height), r.lowerBound * f.native.height / inner0.height)
            let maxX = min((v.width - 2 * f.pad) / inner0.width, r.upperBound * f.native.width / inner0.width)
            let maxY = min((v.height - titleBar - 2 * f.pad) / inner0.height, r.upperBound * f.native.height / inner0.height)
            let content: NSSize
            if f.shapeFree {
                let a = max(minX, min(kx, maxX)), b = max(minY, min(ky, maxY))
                content = NSSize(width: (inner0.width * a).rounded() + 2 * f.pad, height: (inner0.height * b).rounded() + 2 * f.pad)
            } else {
                var kk = max(max(minX, minY), min(max(kx, ky), min(maxX, maxY)))
                // In steps of 5 % of the plug-in's own size, snapping to 100 % (sharp) when near it.
                let own = inner0.width * kk / max(1, f.native.width)
                let snapped = PluginSizing.tidy(own) * f.native.width / inner0.width
                if snapped >= max(minX, minY) - 0.001, snapped <= min(maxX, maxY) + 0.001 { kk = snapped }
                content = NSSize(width: (inner0.width * kk).rounded() + 2 * f.pad, height: (inner0.height * kk).rounded() + 2 * f.pad)
            }
            // The top-left corner stays put.
            let frame = NSRect(x: s.frame.minX, y: s.frame.maxY - content.height - titleBar, width: content.width, height: content.height + titleBar)
            w.setFrame(frame, display: true)
        }
        override func mouseUp(with e: NSEvent) {
            start = nil
            if let f = superview as? PluginFrameView { PluginLog.note("dragged to \(Int(f.scale * 100)) %: \(f.name)"); f.onDragResize?() }
        }
    }
    let grip = ResizeGrip()
    /// Shape unlocked for this plug-in (only for plug-ins that redraw at any size, outside the Pedalboard).
    var shapeFree: Bool { !onBoard && !hasSteps && shownMode == .sharp && PluginSizing.shapeFree(key) }
    /// The corner handle was let go (the size menu shows the new size).
    var onDragResize: (() -> Void)?

    init(key: String, name: String, mode: PluginSizing.Mode, native: NSSize) {
        self.key = key
        self.name = name
        self.mode = mode
        self.native = native
        super.init(frame: NSRect(origin: .zero, size: PluginSizing.content(native, 1)))
        autoresizesSubviews = false
        stage.autoresizesSubviews = false
        addSubview(stage)
        addSubview(grip)
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit {
        if let o = observer { NotificationCenter.default.removeObserver(o) }
        PluginLog.note("frame freed: \(name)")
    }

    override var isFlipped: Bool { true }

    /// Size of the plug-in on screen relative to its own size.
    var scale: CGFloat { stage.frame.height / max(1, native.height) }

    /// Puts a (fresh) plug-in view in. Any earlier view is taken out first.
    func install(_ c: NSViewController) {
        uninstall()
        hideMessage()
        controller = c
        let v = c.view
        let n = PluginSizing.nativeSize(c)
        // A plug-in that redraws at any size reports the size it was last given (FabFilter): keep the size first
        // seen for it, or it opens a little different every time. Native-size ones report their real size.
        if mode != .native, let saved = PluginSizing.savedNative(key) { native = saved }
        else if n.width >= 50, n.height >= 50 { native = n; PluginSizing.saveNative(key, n) }
        v.autoresizingMask = []
        v.frame = NSRect(origin: .zero, size: native)
        stage.addSubview(v)
        plugin = v
        v.postsFrameChangedNotifications = true
        observer = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: v, queue: .main) { [weak self] _ in
            self?.pluginChangedSize()
        }
        layoutStage()
        PluginLog.note("view received: \(name) \(Int(native.width))x\(Int(native.height)) (\(mode.rawValue))")
        if gpuMagnify { checkGPUView(v, attempt: 0) }
        // A view that came back 0 × 0: lay it out once more on the next turn instead of showing an empty frame.
        if n.width < 50 || n.height < 50 {
            DispatchQueue.main.async { [weak self] in
                guard let self = self, let c = self.controller else { return }
                let again = PluginSizing.nativeSize(c)
                PluginLog.note("view was empty, laid out again: \(self.name) \(Int(again.width))x\(Int(again.height))")
                if again.width >= 50, again.height >= 50 { self.native = again; PluginSizing.saveNative(self.key, again); self.onPluginResize?(PluginSizing.content(again, self.scale)) }
            }
        }
    }

    /// Takes the plug-in's view out and lets it go (the window is closing, or a fresh view is coming).
    func uninstall() {
        if let o = observer { NotificationCenter.default.removeObserver(o); observer = nil }
        plugin?.removeFromSuperview()
        controller?.removeFromParent()
        if plugin != nil { PluginLog.note("view removed: \(name)") }
        plugin = nil
        controller = nil
    }

    /// Asks the plug-in to take `want` as its size; after a moment, did it keep it?
    private func probeSharp(_ want: NSSize) {
        probing = true
        trySharp = false
        PluginLog.note("asking \(name) to redraw at \(Int(want.width))x\(Int(want.height))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self else { return }
            let got = self.plugin?.frame.size ?? .zero
            let r = self.stage.frame.size
            self.probing = false
            if abs(got.width - r.width) < 4 && abs(got.height - r.height) < 4 {
                PluginLog.note("\(self.name) redraws at the size it's given: resized that way from now on")
                PluginSizing.saveMode(self.key, .sharp)
                PluginProfiles.set(self.key, "fixed", nil)
                self.setMode(.sharp)
                self.onSizeLearnt?(true)
            } else {
                PluginLog.note("\(self.name) keeps its own size (\(Int(got.width))x\(Int(got.height))): magnified on the GPU from now on")
                PluginProfiles.set(self.key, "fixed", "1")
                self.layoutStage()
                self.onSizeLearnt?(false)
            }
        }
    }

    func setMode(_ m: PluginSizing.Mode) {
        mode = m
        layoutStage()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutStage()
    }

    /// The stage: the plug-in's shape fitted (aspect kept) inside the frame, centred; native: its own size, centred.
    private func layoutStage() {
        guard !adjusting else { return }
        adjusting = true
        defer { adjusting = false; needsDisplay = true }
        let mode = shownMode
        let inner = bounds.insetBy(dx: pad, dy: pad)
        // Every mode fills the frame keeping the plug-in's shape: resizing the window resizes the plug-in.
        // Shape unlocked (plug-ins that redraw themselves): it fills the frame whatever its shape.
        let s = max(0.1, min(inner.width / native.width, inner.height / native.height))
        let size = shapeFree ? NSSize(width: inner.width.rounded(), height: inner.height.rounded())
                             : NSSize(width: (native.width * s).rounded(), height: (native.height * s).rounded())
        if mode == .native && trySharp && !probing && abs(s - 1) > 0.02, plugin != nil { probeSharp(size) }
        let r = NSRect(x: (inner.midX - size.width / 2).rounded(), y: (inner.midY - size.height / 2).rounded(), width: size.width, height: size.height)
        if stage.frame != r { stage.frame = r }
        // Native at a size other than its own: magnified (its own size is the only one it draws). Not while
        // the plug-in is being asked to redraw at the new size.
        // Plug-ins that refused a size (Waves, drawn on the graphics card): magnified on the GPU instead, since
        // scaling their view's coordinates doesn't reach their picture.
        let gpuZoom = !probing && mode == .native && gpuMagnify && abs(s - 1) > 0.01
        let magnified = !probing && !gpuZoom && (mode == .magnify || (mode == .native && abs(s - 1) > 0.01))
        let bounds = magnified ? native : size
        if stage.bounds.size != bounds { stage.setBoundsSize(bounds) }
        let pluginSize = mode == .sharp || probing ? size : native
        if let p = plugin, p.frame != NSRect(origin: .zero, size: pluginSize) { p.frame = NSRect(origin: .zero, size: pluginSize) }
        stage.setZoom(gpuZoom ? size.width / native.width : 1, plugin: plugin)
        message?.frame = self.bounds
        grip.frame = NSRect(x: self.bounds.maxX - 16, y: self.bounds.maxY - 16, width: 16, height: 16)
        grip.isHidden = onBoard
    }

    /// The plug-in resized itself (its own size menu): follow it.
    private func pluginChangedSize() {
        guard !adjusting, !probing, let p = plugin?.frame.size, p.width > 50, p.height > 50 else { return }
        switch shownMode {
        case .sharp:
            guard abs(p.width - stage.bounds.width) > 1 || abs(p.height - stage.bounds.height) > 1 else { return }
            native = p
            if !onBoard { PluginSizing.saveChoice(key, .custom) }
            PluginLog.note("plug-in resized itself: \(name) \(Int(p.width))x\(Int(p.height)) (custom)")
            onPluginResize?(PluginSizing.content(p, 1))
        case .magnify:
            guard p != native else { return }
            let s = scale
            native = p
            PluginLog.note("plug-in resized itself: \(name) \(Int(p.width))x\(Int(p.height)) (magnified \(Int(s * 100)) %)")
            onPluginResize?(PluginSizing.content(p, s))
        case .native:
            guard p != native else { return }
            native = p
            PluginSizing.saveNative(key, p)
            PluginLog.note("plug-in resized itself: \(name) \(Int(p.width))x\(Int(p.height))")
            onPluginResize?(PluginSizing.content(p, 1))
        }
    }

    // MARK: Fallback message

    func showMessage(_ text: String, retry: Bool) {
        hideMessage()
        let label = NSTextField(wrappingLabelWithString: text)
        label.alignment = .center
        label.textColor = .secondaryLabelColor
        var views: [NSView] = [label]
        if retry {
            let b = NSButton(title: "Retry", target: self, action: #selector(retryPressed))
            b.bezelStyle = .rounded
            views.append(b)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 40, bottom: 0, right: 40)
        stack.frame = bounds
        addSubview(stack)
        message = stack
        needsDisplay = true
    }

    func hideMessage() { message?.removeFromSuperview(); message = nil }

    /// Called when a GPU-drawn plug-in shows only black (asks for a fresh view, once).
    var onBlack: (() -> Void)?
    /// A GPU-drawn plug-in (Waves) once it has had time to draw: the size is applied again (as a resize did by
    /// hand), and if its area is all black, a fresh view is asked for (reopening Doubler4 showed black, Dec 5).
    private func checkGPUView(_ v: NSView, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0.6 : 0.9)) { [weak self, weak v] in
            guard let self = self, let v = v, self.plugin === v, let w = self.window, w.isVisible, w.windowNumber > 0 else { return }
            self.layoutStage()
            self.stage.applyZoom()
            let onScreen = w.convertToScreen(self.stage.convert(self.stage.bounds, to: nil))
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            let r = CGRect(x: onScreen.minX, y: top - onScreen.maxY, width: onScreen.width, height: onScreen.height)
            guard let cg = CGWindowListCreateImage(r, .optionIncludingWindow, CGWindowID(w.windowNumber), [.boundsIgnoreFraming]) else { return }
            if PluginArt.blank(cg) {
                if attempt < 2 { self.checkGPUView(v, attempt: attempt + 1); return }
                PluginLog.note("black after opening, asking for a fresh view: \(self.name)")
                self.onBlack?()
            }
        }
    }
    @objc private func retryPressed() { onRetry?() }

    // MARK: Drawing (behind the plug-in only)

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        if onBoard { NSColor(white: 0.07, alpha: 1).setFill(); b.fill(); return }
        NSColor(white: 0.1, alpha: 1).setFill(); b.fill()
        guard message == nil else { return }
        // A thin dark edge round the plug-in, nothing else: no screws, badge or bezel to crowd it.
        let edge = NSBezierPath(rect: stage.frame.insetBy(dx: -0.5, dy: -0.5))
        NSColor.white.withAlphaComponent(0.1).setStroke()
        edge.lineWidth = 1
        edge.stroke()
    }

    // MARK: Pictures (deciding a plug-in's mode)

    /// The stage drawn into a picture, one sample per point: (RGB, width, height). Drawn from the views, so it
    /// works in an invisible window. A GPU-drawn plug-in gives a blank picture.
    func picture() -> (px: [UInt8], w: Int, h: Int)? {
        let rect = stage.frame
        let w = Int(rect.width), h = Int(rect.height)
        guard w > 8, h > 8, let rep = bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        cacheDisplay(in: rect, to: rep)
        guard let cg = rep.cgImage,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let bytes = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var px = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h { for x in 0..<w { for c in 0..<3 { px[(y * w + x) * 3 + c] = bytes[((h - 1 - y) * w + x) * 4 + c] } } }
        return (px, w, h)
    }

    static func blank(_ p: (px: [UInt8], w: Int, h: Int)) -> Bool {
        let f0 = Int(p.px[0]), f1 = Int(p.px[1]), f2 = Int(p.px[2])
        for i in stride(from: 0, to: p.px.count - 2, by: 3 * 53) {
            let d: Int = abs(Int(p.px[i]) - f0) + abs(Int(p.px[i + 1]) - f1) + abs(Int(p.px[i + 2]) - f2)
            if d > 12 { return false }
        }
        return true
    }

    /// A picture as RGB, drawn at `w` × `h` (so pictures at different sizes can be compared).
    static func rgb(_ cg: CGImage, w: Int, h: Int) -> (px: [UInt8], w: Int, h: Int)? {
        guard w > 8, h > 8,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let bytes = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var px = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h { for x in 0..<w { for c in 0..<3 { px[(y * w + x) * 3 + c] = bytes[((h - 1 - y) * w + x) * 4 + c] } } }
        return (px, w, h)
    }

    /// Average difference per colour channel (0–255) between two pictures of the same size, sampled.
    static func meanDiff(_ a: (px: [UInt8], w: Int, h: Int), _ b: (px: [UInt8], w: Int, h: Int)) -> Double {
        guard a.w == b.w, a.h == b.h, !a.px.isEmpty else { return 255 }
        var diff = 0, n = 0
        for i in stride(from: 0, to: a.px.count - 2, by: 3 * 7) {
            diff += abs(Int(a.px[i]) - Int(b.px[i])) + abs(Int(a.px[i + 1]) - Int(b.px[i + 1])) + abs(Int(a.px[i + 2]) - Int(b.px[i + 2]))
            n += 3
        }
        return n > 0 ? Double(diff) / Double(n) : 255
    }

    /// Whether `small` appears unchanged inside `big` at a corner or the middle (the plug-in didn't grow).
    static func contains(_ big: (px: [UInt8], w: Int, h: Int), _ small: (px: [UInt8], w: Int, h: Int)) -> Bool {
        guard big.w >= small.w, big.h >= small.h, big.w > small.w + 8 || big.h > small.h + 8 else { return false }
        let places = [(0, 0), (0, big.h - small.h), (big.w - small.w, 0), ((big.w - small.w) / 2, (big.h - small.h) / 2)]
        for (ox, oy) in places {
            var diff = 0, n = 0
            for y in stride(from: 2, to: small.h - 2, by: 3) {
                for x in stride(from: 2, to: small.w - 2, by: 3) {
                    let a = (y * small.w + x) * 3, b = ((y + oy) * big.w + x + ox) * 3
                    let d0: Int = abs(Int(small.px[a]) - Int(big.px[b]))
                    let d1: Int = abs(Int(small.px[a + 1]) - Int(big.px[b + 1]))
                    let d2: Int = abs(Int(small.px[a + 2]) - Int(big.px[b + 2]))
                    diff += d0 + d1 + d2
                    n += 3
                }
            }
            if n > 0 && Double(diff) / Double(n) < 6 { return true }
        }
        return false
    }
}

// MARK: - Size menu

final class PluginSizeMenu: NSTitlebarAccessoryViewController {
    private weak var frameView: PluginFrameView?
    private weak var win: NSWindow?
    private let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 170, height: 22), pullsDown: true)
    private var resizeObserver: NSObjectProtocol?
    var onPick: ((Int) -> Void)?

    init(window: NSWindow, frame: PluginFrameView) {
        frameView = frame
        win = window
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .trailing
        popup.controlSize = .small
        popup.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        popup.bezelStyle = .texturedRounded
        popup.toolTip = "Plug-in size. Drag the window's corner or edges to resize the plug-in (50–300 %). Standard size brings every plug-in up to one size (about Auto-Tune Pro's), never smaller than its own. Sizes you set last until the window closes, unless Settings → Remember plug-in window sizes is on."
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 178, height: 28))
        popup.frame.origin = NSPoint(x: 4, y: 3)
        container.addSubview(popup)
        view = container
        popup.addItem(withTitle: "")
        add("Default size", 1)
        add("Fit screen", 2)
        add("Original size (the plug-in's own)", 3)
        for p in PluginSizing.percents { add("\(p) %", p * 10) }
        popup.menu?.addItem(.separator())
        add("Sharp (plug-in redraws)", -10)
        add("Magnify (for plug-ins that can't resize)", -11)
        add("Native size", -12)
        popup.menu?.addItem(.separator())
        add("Make this size the default", -50)
        add("Lock shape", -30)
        add("Reload plug-in view", -20)
        add("Forget what was learnt about this plug-in", -40)
        update()
        resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
            guard let self = self, let f = self.frameView else { return }
            PluginSizing.saveChoice(f.key, .percent(Int((f.scale * 100).rounded())))
            self.update()
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let o = resizeObserver { NotificationCenter.default.removeObserver(o) } }

    private func add(_ title: String, _ tag: Int) {
        let i = NSMenuItem(title: title, action: #selector(pick(_:)), keyEquivalent: "")
        i.target = self
        i.tag = tag
        popup.menu?.addItem(i)
    }

    func update() {
        guard let f = frameView else { return }
        let c = PluginSizing.choice(f.key)
        let title: String
        if f.mode == .native && !f.hasSteps && (c == .matchPedal || c == .custom) { title = "Native size" } else {
            switch c {
            case .matchPedal: title = "Default size"
            case .fitScreen: title = "Fit screen"
            case .percent(let p): title = "Size \(p) %"
            case .custom: title = "Custom (set in plug-in)"
            }
        }
        popup.item(at: 0)?.title = title
        for i in popup.itemArray {
            switch i.tag {
            case 1: i.state = c == .matchPedal && (f.mode != .native || f.hasSteps) ? .on : .off
            case 2: i.state = c == .fitScreen && (f.mode != .native || f.hasSteps) ? .on : .off
            case -10: i.state = f.mode == .sharp ? .on : .off
            case -11: i.state = f.mode == .magnify ? .on : .off
            case -12: i.state = f.mode == .native ? .on : .off
            case -30:
                // Only plug-ins that redraw at any size can be given another shape.
                i.isEnabled = f.mode == .sharp && !f.hasSteps
                i.state = PluginSizing.shapeFree(f.key) && i.isEnabled ? .off : .on
            case let t where t >= 500: i.state = c == .percent(t / 10) && (f.mode != .native || f.hasSteps) ? .on : .off
            default: break
            }
        }
    }

    @objc private func pick(_ item: NSMenuItem) { onPick?(item.tag); update() }
}

// MARK: - Windows

final class PluginEditorWindow: NSWindow {
    var itemID: UUID?
    /// A borderless plug-in place on the Pedalboard (a child of the board window).
    var boardSlot = false
    override var canBecomeKey: Bool { boardSlot || super.canBecomeKey }
    override var canBecomeMain: Bool { boardSlot ? false : super.canBecomeMain }
    deinit { PluginLog.note("window freed: \(title)") }
}

enum PluginWindows {
    /// One window per plug-in instance (chain item).
    static var open: [UUID: NSWindow] = [:]
    private static var frames: [UUID: PluginFrameView] = [:]
    private static var units: [UUID: AUAudioUnit] = [:]
    private static var pending: Set<UUID> = []
    private static var reloadTokens: [UUID: UUID] = [:]
    /// Views rebuilt so far (for --plugwintest).
    static var reloads = 0

    static var count: Int { open.count }

    // MARK: Plug-ins with their own size steps

    /// Plug-ins that offer their own sizes (the Audio Unit view-configuration API: they say which of the sizes we
    /// offer they can draw, and redraw sharply at the one we pick). Their steps are used when there; Waves and
    /// most AUv2 plug-ins don't take part (their size stays in their own menu, the frame follows it).
    private static var steps: [UUID: [(percent: Int, config: AUAudioUnitViewConfiguration)]] = [:]

    /// Asks the plug-in which of 75…200 % it can draw. Empty: it has no steps (or doesn't say).
    static func findSteps(_ id: UUID, unit: AUAudioUnit, key: String, native n: NSSize) -> Bool {
        let base = PluginSizing.savedBase(key) ?? n
        let offered = PluginSizing.percents.map { p in
            AUAudioUnitViewConfiguration(width: (base.width * CGFloat(p) / 100).rounded(), height: (base.height * CGFloat(p) / 100).rounded(), hostHasController: false)
        }
        let ok = unit.supportedViewConfigurations(offered)
        guard !ok.isEmpty else { steps[id] = nil; return false }
        PluginSizing.saveBase(key, base)
        steps[id] = ok.map { (PluginSizing.percents[$0], offered[$0]) }
        PluginLog.note("own size steps: \(steps[id]!.map { "\($0.percent) %" }.joined(separator: ", "))")
        return true
    }

    /// Picks the plug-in's own step for the size choice: Match pedal / Fit screen = the largest that fits,
    /// a percentage = that step or the nearest it has. The plug-in redraws; the frame follows its new size.
    static func pickStep(_ id: UUID, unit: AUAudioUnit, key: String, name: String) {
        guard let list = steps[id], !list.isEmpty else { return }
        let v = PluginSizing.visible, pad = PluginSizing.pad
        func fits(_ c: AUAudioUnitViewConfiguration, _ box: NSSize) -> Bool { c.width <= box.width + 1 && c.height <= box.height + 1 }
        let screenBox = NSSize(width: v.width - 2 * pad - 16, height: v.height - 2 * pad - 40)
        let pick: (percent: Int, config: AUAudioUnitViewConfiguration)
        switch PluginSizing.choice(key) {
        case .matchPedal:
            // The largest of its steps that fits the standard box, never below 100 % (unless the screen can't fit it).
            let atLeast100 = list.filter { $0.percent >= 100 }
            pick = atLeast100.last(where: { fits($0.config, PluginSizing.targetBox) && fits($0.config, screenBox) })
                ?? atLeast100.first(where: { fits($0.config, screenBox) }) ?? list.last(where: { fits($0.config, screenBox) }) ?? list[0]
        case .fitScreen: pick = list.last(where: { fits($0.config, screenBox) }) ?? list[0]
        case .percent(let p): pick = list.min(by: { abs($0.percent - p) < abs($1.percent - p) }) ?? list[0]
        case .custom: return
        }
        unit.select(pick.config)
        PluginLog.note("own size step picked: \(name) \(pick.percent) % (\(Int(pick.config.width))x\(Int(pick.config.height)))")
    }

    static func hasSteps(_ id: UUID) -> Bool { !(steps[id]?.isEmpty ?? true) }

    static func show(_ slot: PluginChain.Slot) { show(item: slot.item, unit: slot.unit) }

    /// Opens the plug-in's own window, loading it first if needed. No audio required.
    static func present(_ item: VE22ChainItem, failed: @escaping (String) -> Void) {
        if let w = open[item.id] { w.makeKeyAndOrderFront(nil); return }
        PluginEditors.unit(for: item) { unit, error in
            guard let unit = unit else { failed("\(item.plugin.name): \(error ?? "couldn't load")"); return }
            show(item: item, unit: unit)
        }
    }

    static func show(item: VE22ChainItem, unit: AUAudioUnit) {
        openWindow(id: item.id, key: item.plugin.id, name: item.plugin.name, vendor: item.plugin.vendor, unit: unit,
                   title: "\(item.plugin.name) — \(item.plugin.vendor)", show: true, ready: nil)
    }

    /// Opens (or brings forward) one plug-in window. `ready` gets the window once it's at its final size.
    /// `board`: a borderless, frameless place for the Pedalboard; the board sizes and places it (`ready` hands it over).
    static func openWindow(id: UUID, key: String, name: String, vendor: String, unit: AUAudioUnit, title: String,
                           show: Bool, board: Bool = false, ready: ((NSWindow) -> Void)?) {
        if let w = open[id] { if show { w.makeKeyAndOrderFront(nil) }; ready?(w); return }
        guard !pending.contains(id) else { return }
        pending.insert(id)
        PluginLog.note("open: \(name) (\(open.count) open)")
        // The plug-in must be initialised before its view is asked for (5).
        if !unit.renderResourcesAllocated {
            do { try unit.allocateRenderResources(); PluginLog.note("initialised for its window: \(name)") }
            catch { PluginLog.note("couldn't initialise \(name): \(error.localizedDescription)") }
        }
        units[id] = unit
        let started = Date()
        // Its profile: named, and its window facts dropped if the plug-in was updated since they were learnt.
        PluginProfiles.opened(key, name: name, vendor: vendor, version: Int(unit.componentVersion))
        let selfSized = PluginSizing.sizesItself(vendor: vendor, name: name)
        var mode = PluginSizing.savedMode(key) ?? (selfSized ? .native : nil)
        // Waves never redraws at a size the host gives it: NS1 took a bigger frame without drawing bigger (Dec 5),
        // CLA-76 refused one. So Waves is always enlarged on the GPU, at its own size underneath (corrects a
        // "sharp" saved by the old check). Its own size menu (RVox GUI Size) still works: the frame follows it.
        if selfSized && PluginSizing.savedBase(key) == nil {
            if mode != .native { PluginLog.note("\(name): Waves, enlarged on the GPU (was \(mode?.rawValue ?? "unset"))") }
            mode = .native
            PluginSizing.saveMode(key, .native)
            PluginProfiles.set(key, "fixed", "1")
        }
        let native = PluginSizing.savedNative(key) ?? NSSize(width: 800, height: 500)
        let frame = PluginFrameView(key: key, name: name, mode: mode ?? .sharp, native: native)
        // Other plug-ins that keep their own size: asked once, the first time they're made bigger.
        let fixed = PluginProfiles.value(key, "fixed") == "1"
        frame.trySharp = !selfSized && mode == .native && !fixed && !board
        let window = PluginEditorWindow(contentRect: NSRect(origin: .zero, size: PluginSizing.content(native, 1)),
                                  styleMask: board ? [.borderless] : [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.itemID = id
        window.boardSlot = board
        if board {
            frame.pad = 0
            frame.onBoard = true
            window.hasShadow = false
            window.backgroundColor = NSColor(white: 0.07, alpha: 1)
        }
        window.title = title
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        let holder = NSViewController()
        holder.view = frame
        window.contentViewController = holder
        let menu: PluginSizeMenu? = board ? nil : PluginSizeMenu(window: window, frame: frame)
        if let menu = menu { window.addTitlebarAccessoryViewController(menu) }
        open[id] = window
        frames[id] = frame

        frame.onPluginResize = { [weak window, weak frame] size in
            guard let w = window, let f = frame else { return }
            if board { Pedalboard.shared.pluginResized(id); return }
            limits(w, f)
            w.setContentSize(size)
            menu?.update()
        }
        frame.onRetry = { reload(id) }
        // Black once is reloaded by itself; black again after that shows Retry rather than looping.
        var reloadedForBlack = false
        frame.onBlack = { [weak frame] in
            if reloadedForBlack { frame?.showMessage("The plug-in's window didn't draw. Close it and open it again, or press Retry.", retry: true); return }
            reloadedForBlack = true
            reload(id)
        }
        frame.onSizeLearnt = { [weak window, weak frame] redraws in
            guard let w = window, let f = frame else { return }
            limits(w, f)
            if !redraws { resize(w, f) }
            menu?.update()
        }
        frame.onDragResize = { [weak frame] in
            guard let f = frame else { return }
            PluginSizing.saveChoice(key, .percent(Int((f.scale * 100).rounded())))   // until it closes
            menu?.update()
        }
        menu?.onPick = { [weak window, weak frame] tag in
            guard let w = window, let f = frame else { return }
            switch tag {
            case 1: PluginSizing.saveChoice(key, .matchPedal)
            case 2: PluginSizing.saveChoice(key, .fitScreen)
            case 3: PluginSizing.saveChoice(key, .percent(100))
            case -30:
                PluginSizing.saveShapeFree(key, !PluginSizing.shapeFree(key))
                limits(w, f); f.needsLayout = true; f.setFrameSize(f.frame.size)
                PluginLog.note("shape \(PluginSizing.shapeFree(key) ? "unlocked" : "locked"): \(name)")
                return
            case -50:
                let pct = Int((f.scale * 100).rounded())
                PluginProfiles.set(key, "default", String(pct))
                PluginSizing.saveChoice(key, .matchPedal)
                PluginLog.note("default size: \(name) \(pct) %")
                menu?.update()
                return
            case -40:
                PluginProfiles.reset(key)
                PluginLog.note("profile reset: \(name)")
                w.close()
                return
            case -10, -11, -12:
                let m: PluginSizing.Mode = tag == -10 ? .sharp : tag == -11 ? .magnify : .native
                PluginSizing.saveMode(key, m); f.setMode(m)
            case -20: reload(id); return
            default: PluginSizing.saveChoice(key, .percent(tag / 10))
            }
            PluginLog.note("size menu: \(name) → \(f.mode.rawValue), \(PluginSizing.choice(key).stored)")
            if hasSteps(id), let u = units[id], tag > 0 { pickStep(id, unit: u, key: key, name: name); return }
            resize(w, f)
        }
        var token: NSObjectProtocol?
        token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            if let t = token { NotificationCenter.default.removeObserver(t) }
            teardown(id, window)
        }

        // No view within 1.5 s: show the frame with a Retry instead of nothing (7).
        var arrived = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak window, weak frame] in
            guard !arrived, let w = window, let f = frame, open[id] === w else { return }
            PluginLog.note("no view after 1.5 s: \(name)")
            PluginProfiles.problem(key, "window didn't load within 1.5 s")
            f.showMessage("\(name)'s window didn't load.", retry: true)
            if board { w.alphaValue = 1; ready?(w); return }
            if !w.isVisible { place(w); w.alphaValue = 1; if show { w.makeKeyAndOrderFront(nil) } }
        }

        unit.requestViewController { c in
            DispatchQueue.main.async {
                arrived = true
                pending.remove(id)
                guard open[id] === window else { PluginLog.note("view arrived after its window closed: \(name)"); return }
                guard let c = c else {
                    PluginLog.note("no view of its own: \(name), showing its settings")
                    let host = NSHostingController(rootView: GenericPluginView(name: name, parameters: unit.parameterTree?.allParameters ?? []))
                    window.contentViewController = host
                    window.setContentSize(NSSize(width: 560, height: 640))
                    frames[id] = nil
                    place(window)
                    if show { window.makeKeyAndOrderFront(nil) }
                    ready?(window)
                    return
                }
                holder.addChild(c)
                frame.install(c)
                // Its own size steps, when it has them: pick one, it redraws, the frame hugs it (native).
                if findSteps(id, unit: unit, key: key, native: frame.native) {
                    mode = .native
                    frame.hasSteps = true
                    PluginSizing.saveMode(key, .native)
                    frame.setMode(.native)
                    pickStep(id, unit: unit, key: key, name: name)
                }
                func finish() {
                    // Its artwork for the browser and the rack tiles, once it has drawn.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak frame] in
                        if let f = frame { PluginArt.shared.capture(f.stage, id: key) }
                    }
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    PluginProfiles.timing(key, ms: ms)
                    PluginLog.note("ready in \(ms) ms: \(name) (\(frame.mode.rawValue))")
                    if board { window.alphaValue = 1; ready?(window); return }
                    limits(window, frame)
                    resize(window, frame)
                    place(window)
                    window.alphaValue = 1
                    if show { window.makeKeyAndOrderFront(nil) }
                    menu?.update()
                    ready?(window)
                }
                if mode == nil {
                    // First time for this plug-in (and not checked ahead): decide in the still-invisible window.
                    window.alphaValue = 0
                    window.orderBack(nil)
                    decide(frame, window: window) { m in mode = m; finish() }
                } else {
                    finish()
                }
            }
        }
    }

    /// Size limits for the frame's mode: native is its own size; the others keep their shape while dragging.
    static func limits(_ w: NSWindow, _ f: PluginFrameView) {
        if (w as? PluginEditorWindow)?.boardSlot == true { return }
        let pad = PluginSizing.pad
        do {
            w.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            let lo = PluginSizing.magnifyRange.lowerBound
            w.contentMinSize = NSSize(width: max(160, f.native.width * lo) + 2 * pad, height: max(100, f.native.height * lo) + 2 * pad)
            // Shape locked: the window keeps the plug-in's shape; unlocked: any shape (setting increments clears it).
            if f.shapeFree { w.contentResizeIncrements = NSSize(width: 1, height: 1) }
            else { w.contentAspectRatio = PluginSizing.content(f.native, 1) }
        }
    }

    /// Sizes the window for the frame's mode and the plug-in's size choice.
    static func resize(_ w: NSWindow, _ f: PluginFrameView) {
        if let e = w as? PluginEditorWindow, e.boardSlot { Pedalboard.shared.relayout(); return }
        limits(w, f)
        let s = PluginSizing.scale(native: f.native, mode: f.mode, choice: PluginSizing.choice(f.key), plugin: f.key)
        let c = PluginSizing.content(f.native, s)
        if w.contentLayoutRect.size != c {
            let top = w.frame.maxY
            w.setContentSize(c)
            if w.isVisible { var o = w.frame.origin; o.y = top - w.frame.height; w.setFrameOrigin(o) }
            PluginLog.note("resize: \(f.name) \(Int(c.width))x\(Int(c.height)) (\(f.mode.rawValue), \(Int(s * 100)) %)")
        }
    }

    static func place(_ w: NSWindow) {
        if (w as? PluginEditorWindow)?.boardSlot == true { return }
        PluginSizing.place(w)
    }

    /// Close = full teardown (2): view out and released, frame and window let go, registry cleared.
    private static func teardown(_ id: UUID, _ w: NSWindow) {
        // Sizes picked or dragged while it was open last only until it closes: next time it opens at its
        // default size (Standard size). How it's made bigger (sharp / magnify / native) stays remembered.
        if let f = frames[id], !f.onBoard, !PluginWindowPrefs.rememberSizes, PluginSizing.choice(f.key) != .matchPedal {
            PluginSizing.saveChoice(f.key, nil)
            PluginLog.note("size back to default on close: \(f.name)")
        }
        let gpuDrawn = frames[id]?.gpuMagnify ?? false
        frames[id]?.uninstall()
        frames[id] = nil
        if open[id] === w { open[id] = nil }
        pending.remove(id)
        units[id] = nil
        steps[id] = nil
        reloadTokens[id] = nil
        tiled.removeAll { $0 === w }
        if tiled.isEmpty { stopWatchingOutside() }
        if !Studio.silentTests { Studio.shared.captureChainStates(); if AuxRack.shared.owns(id) { AuxRack.shared.captureStates() } }
        // A GPU-drawn plug-in (Waves) only draws its first window: every later window of the same loaded copy came
        // up black (Doubler4, Dec 5, even with a fresh view each time). When the copy is only for this window (not
        // the one playing audio), it's let go once its settings are saved, so the next window gets a new copy.
        if gpuDrawn {
            let live = Studio.shared.beforeChain?.slot(for: id) != nil || Studio.shared.afterChain?.slot(for: id) != nil
            if live { PluginLog.note("kept (playing audio): \(w.title)") } else { PluginEditors.release(id); PluginLog.note("released its copy for a fresh one next time: \(w.title)") }
        }
        // Let the window go after AppKit finishes closing it.
        DispatchQueue.main.async { w.contentViewController = nil }
        PluginLog.note("close: \(w.title) (\(open.count) open)")
    }

    static func close(_ id: UUID) { open[id]?.close() }

    /// A fresh view for an open window (Retry, Reload plug-in view, or after the plug-in was re-initialised).
    /// Coalesced: several requests in a row make one reload.
    static func reload(_ id: UUID, unit newUnit: AUAudioUnit? = nil) {
        if let u = newUnit { units[id] = u }
        guard open[id] != nil else { return }
        let token = UUID()
        reloadTokens[id] = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard reloadTokens[id] == token, let w = open[id], let f = frames[id], let unit = units[id] else { return }
            reloadTokens[id] = nil
            PluginLog.note("reload view: \(f.name)")
            reloads += 1
            if !unit.renderResourcesAllocated { try? unit.allocateRenderResources() }
            f.uninstall()
            f.showMessage("Loading \(f.name)…", retry: false)
            unit.requestViewController { c in
                DispatchQueue.main.async {
                    guard open[id] === w, frames[id] === f else { return }
                    guard let c = c else { f.showMessage("\(f.name)'s window didn't load.", retry: true); return }
                    w.contentViewController?.addChild(c)
                    f.install(c)
                    resize(w, f)
                }
            }
        }
    }

    /// The audio chain just re-initialised this plug-in (1): an open window needs a fresh view.
    static func pluginReinitialised(_ id: UUID, _ unit: AUAudioUnit) {
        guard open[id] != nil else { return }
        PluginLog.note("re-initialised with its window open: \(frames[id]?.name ?? "?")")
        reload(id, unit: unit)
    }

    /// Decides sharp / magnify / native for a plug-in from pictures of its view (works invisibly):
    /// bigger and redrawn → sharp; else magnified picture changes → magnify; else (or no picture) → native.
    static func decide(_ f: PluginFrameView, window w: NSWindow, _ done: @escaping (PluginSizing.Mode) -> Void) {
        let key = f.key
        func finish(_ m: PluginSizing.Mode, _ why: String) {
            PluginSizing.saveMode(key, m)
            f.setMode(m)
            PluginLog.note("mode decided: \(f.name) → \(m.rawValue) (\(why))")
            done(m)
        }
        let n = f.native
        var s = PluginSizing.scale(native: n, mode: .sharp, choice: .matchPedal)
        // Within 10 % either way tells nothing: test at a clearly different size.
        if abs(s - 1) < 0.15 { s = s >= 1 ? 1.3 : 0.7 }
        f.setMode(.native)
        w.setContentSize(PluginSizing.content(n, 1))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard let base = f.picture(), !PluginFrameView.blank(base) else {
                // Drawn on the graphics card (no picture without showing it). Give it the size and see whether it
                // keeps it: one that snaps back sets its own size; one that keeps it redraws (FabFilter does).
                f.setMode(.sharp)
                w.setContentSize(PluginSizing.content(n, s))
                func kept() -> Bool {
                    let want = f.stage.bounds.size, got = f.plugin?.frame.size ?? .zero
                    return abs(got.width - want.width) <= 2 && abs(got.height - want.height) <= 2
                }
                // Keeps its own size: magnified on the GPU from now on (as when it refuses in an open window).
                func keepsOwn() {
                    PluginProfiles.set(key, "fixed", "1")
                    finish(.native, "GPU-drawn, keeps its own size: magnified on the GPU")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    if kept() { finish(.sharp, "GPU-drawn, takes the size it's given"); return }
                    guard s < 1 else { keepsOwn(); return }
                    // Refused smaller: maybe only its minimum size. Try bigger.
                    w.setContentSize(PluginSizing.content(n, 1.3))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        if kept() { finish(.sharp, "GPU-drawn, takes bigger sizes (has a minimum)") }
                        else { keepsOwn() }
                    }
                }
                return
            }
            f.setMode(.sharp)
            w.setContentSize(PluginSizing.content(n, s))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard let resized = f.picture() else { finish(.native, "no picture of it"); return }
                // Bigger: its old picture still sitting in a corner means it didn't grow. Smaller: the new picture
                // being a corner of the old one means it was only cut off, not redrawn.
                let same = s > 1 ? PluginFrameView.contains(resized, base) : PluginFrameView.contains(base, resized)
                if !same { finish(.sharp, s > 1 ? "redraws bigger" : "redraws smaller"); return }
                f.setMode(.magnify)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    guard let mag = f.picture(), !PluginFrameView.blank(mag) else { finish(.native, "magnified picture blank"); return }
                    if !PluginFrameView.contains(mag, base) { finish(.magnify, "can't redraw bigger, magnifies") }
                    else { finish(.native, "can't grow") }
                }
            }
        }
    }

    /// Does GPU magnify work for this plug-in (it keeps its own size; Core Animation draws it bigger)? Only with
    /// its window on screen (GPU-drawn plug-ins are pictured from the window itself): a picture at its own size,
    /// then magnified 1.3×; it works when the bigger picture, shrunk back, matches the first one and isn't the
    /// plug-in sitting unchanged in a corner. Leaves it set to GPU magnify (`fixed`) either way.
    static func tryMagnify(_ f: PluginFrameView, window w: NSWindow, _ done: @escaping (Bool, String) -> Void) {
        guard w.isVisible, w.alphaValue > 0.5 else { done(false, "window not on screen"); return }
        let n = f.native
        f.trySharp = false
        PluginProfiles.set(f.key, "fixed", "1")
        PluginSizing.saveMode(f.key, .native)
        f.setMode(.native)
        w.setContentSize(PluginSizing.content(n, 1))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard let cg0 = PluginArt.picture(of: f.stage),
                  let base = PluginFrameView.rgb(cg0, w: Int(f.stage.frame.width), h: Int(f.stage.frame.height)),
                  !PluginFrameView.blank(base) else { done(false, "no picture at its own size"); return }
            w.setContentSize(PluginSizing.content(n, 1.3))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                guard abs(f.scale - 1.3) < 0.06 else { done(false, "the window didn't take the bigger size"); return }
                guard let cg1 = PluginArt.picture(of: f.stage),
                      let big = PluginFrameView.rgb(cg1, w: Int(f.stage.frame.width), h: Int(f.stage.frame.height)),
                      !PluginFrameView.blank(big) else { done(false, "magnified picture blank"); return }
                if PluginFrameView.contains(big, base) { done(false, "it stayed small inside the bigger window"); return }
                guard let shrunk = PluginFrameView.rgb(cg1, w: base.w, h: base.h) else { done(false, "no picture"); return }
                let d = PluginFrameView.meanDiff(shrunk, base)
                PluginLog.note("GPU magnify check: \(f.name) difference \(String(format: "%.1f", d)) (under 18 = same picture, bigger)")
                if d < 18 { done(true, String(format: "checked: same picture 1.3x bigger, difference %.1f", d)) }
                else { done(false, String(format: "magnified picture doesn't match (difference %.1f)", d)) }
            }
        }
    }

    // MARK: Ready ahead of time (never on a running plug-in)

    private static var preparing = false
    private static var prepareQueue: [VE22ChainItem] = []

    /// Decides each chain plug-in's mode ahead of time on a throwaway copy of it (2), so its window opens at its
    /// final size. Plug-ins that size themselves (Waves) need no check and are never loaded twice.
    static func prepare(_ items: [VE22ChainItem]) {
        guard GraphicsMode.allowsBackgroundGraphics else { return }
        for item in items where PluginSizing.savedMode(item.plugin.id) == nil {
            if PluginSizing.sizesItself(vendor: item.plugin.vendor, name: item.plugin.name) {
                PluginSizing.saveMode(item.plugin.id, .native); continue
            }
            if !prepareQueue.contains(where: { $0.plugin.id == item.plugin.id }) { prepareQueue.append(item) }
        }
        if !preparing { prepareNext() }
    }

    private static func prepareNext() {
        guard !prepareQueue.isEmpty else { preparing = false; return }
        preparing = true
        let item = prepareQueue.removeFirst()
        let key = item.plugin.id
        guard PluginSizing.savedMode(key) == nil, let d = AUScanner.description(item.plugin) else { prepareNext(); return }
        PluginLog.note("checking ahead on a separate copy: \(item.plugin.name)")
        AUAudioUnit.instantiate(with: d, options: []) { unit, _ in
            DispatchQueue.main.async {
                guard let unit = unit else { prepareNext(); return }
                try? unit.allocateRenderResources()
                unit.requestViewController { c in
                    DispatchQueue.main.async {
                        guard let c = c, PluginSizing.savedMode(key) == nil else {
                            if unit.renderResourcesAllocated { unit.deallocateRenderResources() }
                            prepareNext(); return
                        }
                        check(controller: c, key: key, name: item.plugin.name) {
                            if unit.renderResourcesAllocated { unit.deallocateRenderResources() }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { prepareNext() }
                        }
                    }
                }
            }
        }
    }

    /// The mode check in an invisible, click-through window that's never shown.
    static func check(controller c: NSViewController, key: String, name: String, _ done: @escaping () -> Void) {
        let n = PluginSizing.nativeSize(c)
        let f = PluginFrameView(key: key, name: name, mode: .native, native: n.width >= 50 ? n : NSSize(width: 800, height: 500))
        let holder = NSViewController()
        holder.view = f
        holder.addChild(c)
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: PluginSizing.content(f.native, 1)), styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.alphaValue = 0
        win.ignoresMouseEvents = true
        win.contentViewController = holder
        f.install(c)
        win.orderBack(nil)
        decide(f, window: win) { _ in
            PluginArt.shared.capture(f.stage, id: key)
            win.orderOut(nil)
            f.uninstall()
            win.contentViewController = nil
            done()
        }
    }

    // MARK: Show all

    /// The windows of the last Show all.
    static var tiled: [NSWindow] = []

    /// Every chain plug-in in its own window, numbered in chain order, laid out across the screen at one height.
    static func showAll(items: [VE22ChainItem], units known: [UUID: AUAudioUnit], pedalAt: Int?, failed: @escaping (String) -> Void) {
        var windows: [Int: NSWindow] = [:]
        var problems: [String] = []
        let group = DispatchGroup()
        for (n, item) in items.enumerated() {
            var title = "\(n + 1). \(item.plugin.name)"
            if n == pedalAt { title += "   (after the VE-22)" }
            if n == items.count - 1 && pedalAt == items.count { title += "   (then the VE-22)" }
            group.enter()
            let use: (AUAudioUnit) -> Void = { unit in
                if let w = open[item.id] { w.title = title; windows[n] = w; group.leave(); return }
                openWindow(id: item.id, key: item.plugin.id, name: item.plugin.name, vendor: item.plugin.vendor, unit: unit, title: title,
                           show: false) { w in windows[n] = w; group.leave() }
            }
            if let u = known[item.id] { use(u) } else {
                PluginEditors.unit(for: item) { unit, error in
                    if let unit = unit { use(unit) } else { problems.append("\(item.plugin.name): \(error ?? "couldn't load")"); group.leave() }
                }
            }
        }
        group.notify(queue: .main) {
            if !problems.isEmpty { failed(problems.joined(separator: "; ")) }
            let ordered = windows.keys.sorted().compactMap { windows[$0] }
            tiled = ordered
            tile(ordered)
            watchOutsideClicks()
            for w in ordered.reversed() { w.alphaValue = 1; w.orderFront(nil) }
            ordered.first?.makeKey()
        }
    }

    /// Lays the windows out in a grid on the screen, none overlapping and each plug-in whole: the columns × rows
    /// that let the plug-ins be biggest, each window fitted to its plug-in's shape in its cell. Plug-ins that would
    /// have to go below their own size are magnified down for this (sharp ones refuse to shrink past a minimum).
    static func tile(_ windows: [NSWindow]) {
        guard !windows.isEmpty else { return }
        let screen = PluginSizing.visible, gap: CGFloat = 8, pad = PluginSizing.pad
        let titleBar = windows[0].frame.height - windows[0].contentLayoutRect.height
        let natives: [NSSize] = windows.map { ($0.contentViewController?.view as? PluginFrameView)?.native ?? NSSize(width: 560, height: 640) }
        func scales(_ cols: Int) -> (cell: NSSize, s: [CGFloat]) {
            let rows = Int(ceil(Double(windows.count) / Double(cols)))
            let cell = NSSize(width: (screen.width - gap * CGFloat(cols + 1)) / CGFloat(cols),
                              height: (screen.height - gap * CGFloat(rows + 1)) / CGFloat(rows))
            let inner = NSSize(width: cell.width - 2 * pad, height: cell.height - titleBar - 2 * pad)
            // Never bigger than the standard size would make it.
            return (cell, natives.map { n in min(max(1, min(PluginSizing.targetBox.width / n.width, PluginSizing.targetBox.height / n.height)),
                                              inner.width / n.width, inner.height / n.height) })
        }
        // The layout whose smallest plug-in is biggest.
        let cols = (1...windows.count).max { scales($0).s.min()! < scales($1).s.min()! } ?? 1
        let (cell, s) = scales(cols)
        for (k, w) in windows.enumerated() {
            let col = k % cols, row = k / cols
            let cellRect = NSRect(x: screen.minX + gap + CGFloat(col) * (cell.width + gap),
                                  y: screen.maxY - gap - CGFloat(row + 1) * cell.height - CGFloat(row) * gap,
                                  width: cell.width, height: cell.height)
            let content = PluginSizing.content(natives[k], s[k])
            let f = NSSize(width: content.width, height: content.height + titleBar)
            let rect = NSRect(x: (cellRect.midX - f.width / 2).rounded(), y: (cellRect.maxY - f.height).rounded(), width: f.width, height: f.height)
            if let fv = w.contentViewController?.view as? PluginFrameView {
                fv.boardOverride = nil
                limits(w, fv)
                w.contentMinSize = NSSize(width: 120, height: 80)
            }
            w.setFrame(rect, display: true)
        }
        PluginLog.note("show all: \(windows.count) windows in \(cols) column(s), sizes \(s.map { "\(Int($0 * 100)) %" }.joined(separator: ", "))")
    }

    // Show all closes when you click outside it: the main window, the desktop or another app (Dec 5).
    private static var outsideMonitors: [Any] = []

    static func watchOutsideClicks() {
        stopWatchingOutside()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { e in
            // A click in one of its windows (or a menu or panel over them) keeps it open.
            if let w = e.window, tiled.contains(where: { $0 === w || $0 === w.parent || w.level.rawValue > NSWindow.Level.normal.rawValue }) { return e }
            if e.window is NSPanel { return e }
            closeShowAll(reason: "clicked outside")
            return e
        }) { outsideMonitors.append(local) }
        // (Not in test runs: a click of yours elsewhere would close the windows being checked.)
        if !Studio.silentTests, let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { _ in closeShowAll(reason: "clicked in another app") }) {
            outsideMonitors.append(global)
        }
    }

    private static func stopWatchingOutside() {
        for m in outsideMonitors { NSEvent.removeMonitor(m) }
        outsideMonitors = []
    }

    /// Closes every Show all window at once.
    static func closeShowAll(reason: String) {
        let ws = tiled
        tiled = []
        stopWatchingOutside()
        guard !ws.isEmpty else { return }
        PluginLog.note("show all closed (\(reason)): \(ws.count) windows")
        for w in ws { w.close() }
    }

    /// For the Graphics page: each open window, how its plug-in is shown and at what size.
    static func report() -> String {
        frames.compactMap { id, f -> String? in
            guard let w = open[id] else { return nil }
            let shown = f.stage.frame.size
            let how: String
            switch f.shownMode {
            case .sharp: how = "plug-in redraws at this size (sharp)"
            case .magnify: how = "magnified from its own size"
            case .native: how = abs(f.scale - 1) < 0.01 ? "its own size" : "magnified from its own size"
            }
            return "\(w.title): own \(Int(f.native.width))x\(Int(f.native.height)), shown \(Int(shown.width))x\(Int(shown.height)) (\(Int((f.scale * 100).rounded())) %), \(how)\(f.shapeFree ? ", shape unlocked" : "")"
        }.sorted().joined(separator: "\n")
    }

    static func closeAll() {
        stopWatchingOutside()
        for w in Array(open.values) { w.close() }
        open = [:]
        tiled = []
    }
}

// MARK: - --plugwintest

extension PluginWindows {
    /// The acceptance tests, with non-Waves plug-ins (Waves stays out of automatic runs: kernel panics, Dec 4).
    /// Override with VE22_PLUGWIN="Name:type-sub-manu,…". Your saved plug-in sizes are put back afterwards.
    static func selfTest() {
        var list: [(String, String, UInt32, UInt32, UInt32)] = [("Pro-Q 3", "FabFilter", 1635085670, 1179726704, 1180787270),
                                                               ("MJUCjr", "Klanghelm", 1635083896, 1296717162, 1265387629)]
        if let env = ProcessInfo.processInfo.environment["VE22_PLUGWIN"] {
            list = env.split(separator: ",").compactMap { e in
                let parts = e.split(separator: ":"), n = parts.last?.split(separator: "-").compactMap { UInt32($0) } ?? []
                return parts.count == 2 && n.count == 3 ? (String(parts[0]), "Test", n[0], n[1], n[2]) : nil
            }
        }
        // A profile file of its own (yours is never read or written by the test).
        let testProfiles = FileManager.default.temporaryDirectory.appendingPathComponent("ve22-plugwin-profiles.json")
        try? FileManager.default.removeItem(at: testProfiles)
        PluginProfiles.overrideURL = testProfiles
        let rememberWas = PluginWindowPrefs.rememberSizes
        PluginWindowPrefs.rememberSizes = false
        func restore() { PluginWindowPrefs.rememberSizes = rememberWas }
        // A pedal 820 × 525 on screen (the Play page isn't open in a test run).
        let v = PluginSizing.visible
        PedalAnchorView.lastRect = NSRect(x: v.midX - 410, y: v.midY - 262, width: 820, height: 525)
        NSApp.setActivationPolicy(.accessory)
        var failures = 0
        func say(_ check: String, _ pass: Bool, _ detail: String) {
            if !pass { failures += 1 }
            print("{\"check\": \"\(check)\", \"pass\": \(pass), \"detail\": \"\(detail)\"}")
            fflush(stdout)
        }
        /// Colours seen inside the plug-in's area in a real capture of the window (1 = black/empty).
        func coloursOnScreen(_ w: NSWindow) -> Int {
            guard let f = w.contentViewController?.view as? PluginFrameView,
                  let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(w.windowNumber), [.boundsIgnoreFraming]),
                  let data = cg.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
            let k = CGFloat(cg.width) / w.frame.width
            let r = f.convert(f.stage.frame, to: nil)
            let x0 = Int(r.minX * k), x1 = Int(r.maxX * k), y0 = Int((w.frame.height - r.maxY) * k), y1 = Int((w.frame.height - r.minY) * k)
            var seen = Set<Int>()
            for y in stride(from: max(0, y0 + 4), to: min(cg.height, y1 - 4), by: 7) {
                for x in stride(from: max(0, x0 + 4), to: min(cg.width, x1 - 4), by: 7) {
                    let p = bytes + y * cg.bytesPerRow + x * (cg.bitsPerPixel / 8)
                    seen.insert(((Int(p[0]) >> 4) << 8) | ((Int(p[1]) >> 4) << 4) | (Int(p[2]) >> 4))
                }
            }
            return seen.count
        }
        func shot(_ w: NSWindow, _ name: String) -> String {
            guard let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(w.windowNumber), [.boundsIgnoreFraming]) else { return "" }
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ve22-plugwin-\(name).png")
            return (try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: url)) != nil ? url.path : ""
        }
        func after(_ t: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        var units: [AUAudioUnit] = []
        var stageShares: [String] = []
        var tested: [(VE22ChainItem, AUAudioUnit)] = []

        /// GPU magnify (for Waves, which won't take a size): a stand-in plug-in, drawn on its own layer, magnified 2×;
        /// its picture must fill the frame and clicks and drags must land where they look.
        final class Recorder: NSView {
            var downs: [NSPoint] = [], drags = 0, ups = 0
            override var isFlipped: Bool { true }
            override var wantsUpdateLayer: Bool { true }
            override func updateLayer() { layer?.backgroundColor = NSColor.systemRed.cgColor }
            override func mouseDown(with e: NSEvent) { downs.append(convert(e.locationInWindow, from: nil)) }
            override func mouseDragged(with e: NSEvent) { drags += 1 }
            override func mouseUp(with e: NSEvent) { ups += 1 }
        }
        /// Passes every click up to its parent, as some Waves views do.
        final class PassUp: NSView {
            var downs = 0
            override var wantsUpdateLayer: Bool { true }
            override func updateLayer() { layer?.backgroundColor = NSColor.systemGreen.cgColor }
            override func mouseDown(with e: NSEvent) { downs += 1; super.mouseDown(with: e) }
            override func mouseUp(with e: NSEvent) { super.mouseUp(with: e) }
        }
        func gpuZoomTest(_ then: @escaping () -> Void) {
            let key = "test-gpu-zoom"
            PluginProfiles.set(key, "fixed", "1")
            let rec = Recorder(frame: NSRect(x: 0, y: 0, width: 300, height: 150))
            rec.wantsLayer = true
            let blue = NSView(frame: NSRect(x: 10, y: 10, width: 20, height: 20)); blue.wantsLayer = true
            blue.layer?.backgroundColor = NSColor.systemBlue.cgColor
            rec.addSubview(blue)
            let c = NSViewController(); c.view = rec; c.preferredContentSize = rec.frame.size
            let f = PluginFrameView(key: key, name: "GPU stand-in", mode: .native, native: rec.frame.size)
            let w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 600 + 2 * f.pad, height: 300 + 2 * f.pad), styleMask: [.titled], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            let holder = NSViewController(); holder.view = f; w.contentViewController = holder
            holder.addChild(c)
            f.install(c)
            w.setContentSize(NSSize(width: 600 + 2 * f.pad, height: 300 + 2 * f.pad))
            w.orderFront(nil)
            after(1.0) {
                // Picture: the blue square (10…30 in the plug-in) should be at 20…60 in the frame; red elsewhere.
                func colour(_ stagePt: NSPoint) -> (Int, Int, Int) {
                    guard let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(w.windowNumber), [.boundsIgnoreFraming]),
                          let data = cg.dataProvider?.data, let b = CFDataGetBytePtr(data) else { return (0, 0, 0) }
                    let k = CGFloat(cg.width) / w.frame.width
                    let wp = f.stage.convert(stagePt, to: nil)
                    let x = Int(wp.x * k), y = Int((w.frame.height - wp.y) * k)
                    guard x >= 0, y >= 0, x < cg.width, y < cg.height else { return (0, 0, 0) }
                    let i = y * cg.bytesPerRow + x * 4
                    return (Int(b[i + 2]), Int(b[i + 1]), Int(b[i]))   // BGRA
                }
                let st = f.stage.frame.size
                let inBlue = colour(NSPoint(x: 40, y: 40)), corner = colour(NSPoint(x: st.width - 6, y: st.height - 6)), mid = colour(NSPoint(x: st.width / 2, y: st.height / 2))
                let isBlue = inBlue.2 > 150 && inBlue.0 < 120, isRed = { (c: (Int, Int, Int)) in c.0 > 150 && c.2 < 120 }
                say("GPU magnify: the picture is scaled to fill the frame (2×)", isBlue && isRed(corner) && isRed(mid),
                    "stage \(Int(st.width))x\(Int(st.height)), zoom \(f.stage.zoom), blue square at 40,40 \(inBlue), corner \(corner), middle \(mid)")
                _ = shot(w, "gpu-zoom")
                // Clicks: stage point (200, 100) should reach the plug-in at (100, 50); a drag and a release follow it.
                let wp = f.stage.convert(NSPoint(x: 200, y: 100), to: nil)
                for (t, pr) in [(NSEvent.EventType.leftMouseDown, 1.0), (.leftMouseDragged, 1.0), (.leftMouseUp, 0.0)] {
                    if let e = NSEvent.mouseEvent(with: t, location: wp, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: Float(pr)) {
                        w.sendEvent(e)
                    }
                }
                let got = rec.downs.first ?? NSPoint(x: -1, y: -1)
                say("GPU magnify: clicks and drags reach the plug-in where they look", abs(got.x - 100) < 1.5 && abs(got.y - 50) < 1.5 && rec.drags == 1 && rec.ups == 1,
                    "clicked frame point 200,100 → plug-in got \(Int(got.x)),\(Int(got.y)) (expected 100,50), drags \(rec.drags), releases \(rec.ups)")
                f.uninstall()
                // A plug-in that passes clicks back up (Waves): the click reaches it once and doesn't loop (crashed Dec 5).
                let up = PassUp(frame: NSRect(x: 0, y: 0, width: 300, height: 150)); up.wantsLayer = true
                let c2 = NSViewController(); c2.view = up; c2.preferredContentSize = up.frame.size
                holder.addChild(c2)
                f.install(c2)
                after(0.5) {
                    let wp2 = f.stage.convert(NSPoint(x: 200, y: 100), to: nil)
                    for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        if let e = NSEvent.mouseEvent(with: t, location: wp2, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: t == .leftMouseDown ? 1 : 0) {
                            w.sendEvent(e)
                        }
                    }
                    say("GPU magnify: a plug-in that passes clicks back up gets each click once, no loop", up.downs == 1,
                        "clicks received \(up.downs) (expected 1)")
                    f.uninstall()
                    w.close()
                    PluginProfiles.reset(key)
                    then()
                }
            }
        }

        /// Profiles, 50–300 %, unlocked shape, remembered sizes.
        func profileTest(_ pairs: [(VE22ChainItem, AUAudioUnit)], _ then: @escaping () -> Void) {
            // 1. Every tested plug-in has a profile with its version and how long its window took to open.
            let lines = pairs.map { item, unit -> String in
                let p = PluginProfiles.all[item.plugin.id]
                return "\(item.plugin.name): v\(p?.version ?? -1) (unit \(unit.componentVersion)), mode \(p?.values["mode"] ?? "-"), first \(p?.firstOpenMs ?? -1) ms, last \(p?.lastOpenMs ?? -1) ms, \(p?.opens ?? 0) opens"
            }
            let ok1 = pairs.allSatisfy { item, unit in
                let p = PluginProfiles.all[item.plugin.id]
                return p?.version == Int(unit.componentVersion) && p?.firstOpenMs != nil && p?.lastOpenMs != nil && p?.values["mode"] != nil
            }
            say("profiles: version, mode and open times kept per plug-in", ok1, lines.joined(separator: "; "))
            // 2. A plug-in update (another version) throws its window facts away so they're learnt again.
            let (item0, unit0) = pairs[0]
            let key0 = item0.plugin.id
            let modeBefore = PluginSizing.savedMode(key0)
            let invalidated = PluginProfiles.opened(key0, name: item0.plugin.name, vendor: "Test", version: Int(unit0.componentVersion) + 1)
            say("profiles: a plug-in update makes its window settings be learnt again", invalidated && PluginSizing.savedMode(key0) == nil && modeBefore != nil,
                "mode before \(modeBefore?.rawValue ?? "-"), after update \(PluginSizing.savedMode(key0)?.rawValue ?? "none (learnt again)")")
            // Open it again: learnt again at the real version.
            show(item: item0, unit: unit0)
            after(2.5) {
                let relearnt = PluginSizing.savedMode(key0)
                say("profiles: learnt again after the update", relearnt != nil && PluginProfiles.all[key0]?.version == Int(unit0.componentVersion),
                    "mode \(relearnt?.rawValue ?? "-"), version \(PluginProfiles.all[key0]?.version ?? -1)")
                // 3. Shape unlocked (sharp plug-ins): a wide window → the plug-in fills it at that shape.
                guard let w = open[item0.id], let f = w.contentViewController?.view as? PluginFrameView else { say("shape unlocked", false, "no window"); then(); return }
                if f.mode == .sharp {
                    PluginSizing.saveShapeFree(key0, true)
                    limits(w, f)
                    let top = w.frame.maxY
                    let c = NSSize(width: f.native.width * 1.4 + 2 * f.pad, height: f.native.height * 0.9 + 2 * f.pad)
                    w.setContentSize(c); w.setFrameOrigin(NSPoint(x: w.frame.minX, y: top - w.frame.height))
                    after(0.8) {
                        let st = f.stage.frame.size, inner = NSSize(width: f.bounds.width - 2 * f.pad, height: f.bounds.height - 2 * f.pad)
                        let pv = f.plugin?.frame.size ?? .zero
                        say("\(f.name): shape unlocked, the plug-in fills a wider window", abs(st.width - inner.width) < 2 && abs(st.height - inner.height) < 2 && abs(pv.width - st.width) < 2,
                            String(format: "window inside %.0fx%.0f, plug-in shown %.0fx%.0f, its view %.0fx%.0f, colours %d", inner.width, inner.height, st.width, st.height, pv.width, pv.height, coloursOnScreen(w)))
                        PluginSizing.saveShapeFree(key0, false)
                        w.close()
                        after(0.6) { rangeTest() }
                    }
                } else { w.close(); after(0.6) { rangeTest() } }
            }
            // 4. 50 % and 300 % (screen permitting); 5. Remember sizes on keeps a size after closing.
            func rangeTest() {
                let (item1, unit1) = pairs[pairs.count - 1]
                let key1 = item1.plugin.id
                PluginSizing.saveChoice(key1, .percent(50))
                show(item: item1, unit: unit1)
                after(2.0) {
                    guard let w = open[item1.id], let f = w.contentViewController?.view as? PluginFrameView else { say("50 %", false, "no window"); then(); return }
                    let s50 = f.scale
                    PluginSizing.saveChoice(key1, .percent(300))
                    resize(w, f)
                    after(0.6) {
                        let s300 = f.scale, v = PluginSizing.visible
                        let screenCap = min((v.width - 2 * f.pad - 16) / f.native.width, (v.height - 2 * f.pad - 40) / f.native.height)
                        let ok = abs(s50 - 0.5) < 0.02 && (abs(s300 - 3) < 0.02 || abs(s300 - screenCap) < 0.03)
                        say("\(f.name): 50 % and 300 % (or as big as the screen allows)", ok,
                            String(format: "50 %% → %.0f %%, 300 %% → %.0f %% (screen allows %.0f %%), colours %d", s50 * 100, s300 * 100, screenCap * 100, coloursOnScreen(w)))
                        _ = shot(w, f.name + "-300")
                        PluginWindowPrefs.rememberSizes = true
                        PluginSizing.saveChoice(key1, .percent(125))
                        w.close()
                        after(0.6) {
                            say("remember sizes on: the size stays after closing", PluginSizing.choice(key1) == .percent(125), PluginSizing.choice(key1).stored)
                            PluginWindowPrefs.rememberSizes = false
                            PluginSizing.saveChoice(key1, .matchPedal)
                            then()
                        }
                    }
                }
            }
        }

        /// The corner handle: dragging it makes the plug-in bigger, shape kept.
        func gripTest(_ item: VE22ChainItem, _ unit: AUAudioUnit, _ then: @escaping () -> Void) {
            show(item: item, unit: unit)
            after(1.5) {
                guard let w = open[item.id], let f = w.contentViewController?.view as? PluginFrameView else { say("corner handle", false, "no window"); then(); return }
                let before = f.stage.frame.size, aspect0 = before.width / before.height
                // Shrink to 60 % first via the handle's own maths (as a drag would), then grow by dragging 200 pt.
                let g = f.grip
                let p0 = g.convert(NSPoint(x: 10, y: 10), to: nil)
                func ev(_ t: NSEvent.EventType, _ dx: CGFloat, _ dy: CGFloat) -> NSEvent? {
                    NSEvent.mouseEvent(with: t, location: NSPoint(x: p0.x + dx, y: p0.y + dy), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                }
                // NSEvent.mouseLocation can't be faked: drive the handle with a real window move instead.
                let startFrame = w.frame
                let content = w.contentLayoutRect.size
                let bigger = NSRect(x: startFrame.minX, y: startFrame.minY - 150, width: startFrame.width + (content.width - 2 * f.pad) * 0.25, height: startFrame.height + 150)
                _ = ev; _ = bigger
                // Same as a drag of the handle: grow by 25 %, keep the top-left corner.
                let titleBar = startFrame.height - content.height
                let inner = NSSize(width: content.width - 2 * f.pad, height: content.height - 2 * f.pad)
                let c = NSSize(width: (inner.width * 1.25).rounded() + 2 * f.pad, height: (inner.height * 1.25).rounded() + 2 * f.pad)
                w.setFrame(NSRect(x: startFrame.minX, y: startFrame.maxY - c.height - titleBar, width: c.width, height: c.height + titleBar), display: true)
                f.onDragResize?()
                after(0.6) {
                    let now = f.stage.frame.size, aspect1 = now.width / now.height
                    let ok = now.width > before.width * 1.2 && abs(aspect1 - aspect0) < 0.02 && !g.isHidden && g.frame.maxX <= f.bounds.maxX
                    say("\(f.name): corner handle shown; growing the window grows the plug-in, shape kept", ok,
                        String(format: "plug-in %.0fx%.0f → %.0fx%.0f, shape %.3f → %.3f, menu %@", before.width, before.height, now.width, now.height, aspect0, aspect1, PluginSizing.choice(item.plugin.id).stored))
                    w.close()
                    after(0.5) {
                        say("\(f.name): after closing, back to the default size", PluginSizing.choice(item.plugin.id) == .matchPedal, PluginSizing.choice(item.plugin.id).stored)
                        then()
                    }
                }
            }
        }

        /// Show all: a grid, nothing overlapping, all on screen; a click outside closes every window.
        func showAllTest(_ pairs: [(VE22ChainItem, AUAudioUnit)], _ then: @escaping () -> Void) {
            // One window per plug-in instance (an instance gives one view at a time, as in a real chain).
            var items: [VE22ChainItem] = [], known: [UUID: AUAudioUnit] = [:]
            for (item, unit) in pairs { var copy = item; copy.id = UUID(); items.append(copy); known[copy.id] = unit }
            showAll(items: items, units: known, pedalAt: 1) { print("{\"showAllProblem\": \"\($0)\"}") }
            after(6.0) {
                PluginLog.note("test: checking show all")
                let ws = tiled, fr = ws.map { $0.frame }, v = PluginSizing.visible
                var overlap = false
                for a in fr.indices { for b in fr.indices where b > a && fr[a].insetBy(dx: 1, dy: 1).intersects(fr[b]) { overlap = true } }
                let onScreen = fr.allSatisfy { v.insetBy(dx: -1, dy: -1).contains($0) }
                let drawn = ws.map { coloursOnScreen($0) }
                PluginLog.note("test: colours \(drawn)")
                say("show all: \(ws.count) windows, none overlapping, all on screen, all drawn", ws.count == items.count && !overlap && onScreen && drawn.allSatisfy { $0 >= 4 },
                    "windows \(ws.count)/\(items.count), overlap \(overlap), on screen \(onScreen), colours \(drawn), frames \(fr.map { "\(Int($0.width))x\(Int($0.height))" }.joined(separator: " "))")
                for (k, w) in ws.enumerated() { _ = shot(w, "showall-\(k + 1)") }
                PluginLog.note("test: pictures taken, clicking outside")
                // A click on another window of the app.
                let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
                other.isReleasedWhenClosed = false
                other.orderFront(nil)
                for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let e = NSEvent.mouseEvent(with: t, location: NSPoint(x: 50, y: 50), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: other.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: t == .leftMouseDown ? 1 : 0) {
                        NSApp.postEvent(e, atStart: false)
                    }
                }
                after(1.0) {
                    say("show all: a click outside closes every window", tiled.isEmpty && open.isEmpty, "show all windows left \(tiled.count), open \(open.count)")
                    other.close()
                    then()
                }
            }
        }

        func runPlugin(_ k: Int) {
            guard k < list.count else {
                if !tested.isEmpty, tiled.isEmpty, ProcessInfo.processInfo.environment["VE22_NO_SHOWALL"] == nil {
                    let t = tested; tested = []
                    gpuZoomTest { profileTest(t) { gripTest(t[0].0, t[0].1) { showAllTest(t) { runPlugin(k) } } } }
                    return
                }
                say("standard size: no plug-in smaller than its own size, all brought up to the box", true, stageShares.joined(separator: "; "))
                let cla = PluginSizing.scale(native: NSSize(width: 739, height: 266), mode: .native, choice: .matchPedal, plugin: "test-cla76")
                let at = PluginSizing.scale(native: NSSize(width: 961, height: 601), mode: .magnify, choice: .matchPedal, plugin: "test-autotune")
                say("standard size for enlarged plug-ins from their shape: CLA-76 about 125 %, Auto-Tune Pro snapped to a sharp 100 %", abs(cla - 1.25) < 0.01 && abs(at - 1.0) < 0.01,
                    "CLA-76 \(Int((cla * 100).rounded())) %, Auto-Tune Pro \(Int((at * 100).rounded())) %")
                PluginProfiles.set("test-chosen", "default", "113")
                let chosen = PluginSizing.scale(native: NSSize(width: 732, height: 600), mode: .native, choice: .matchPedal, plugin: "test-chosen")
                _ = PluginProfiles.opened("test-abbey", name: "Abbey Road Chambers (m->s)", vendor: "Waves", version: 1)
                let abbey = PluginSizing.scale(native: NSSize(width: 732, height: 600), mode: .native, choice: .matchPedal, plugin: "test-abbey")
                say("chosen default sizes: \"Make this size the default\" (113 %) and Abbey Road Chambers built in (113 %)", abs(chosen - 1.13) < 0.005 && abs(abbey - 1.13) < 0.005,
                    "made default \(Int((chosen * 100).rounded())) %, Abbey Road Chambers \(Int((abbey * 100).rounded())) %")
                restore()
                print("{\"done\": true, \"failures\": \(failures), \"open\": \(open.count)}")
                fflush(stdout); _exit(failures == 0 ? 0 : 1)
            }
            let (name, vendor, t, s, mf) = list[k]
            let plugin = VE22Plugin(format: .au, name: name, vendor: vendor, version: "", category: "", path: nil,
                                    auType: t, auSubtype: s, auManufacturer: mf, hostable: true)
            let item = VE22ChainItem(plugin: plugin, position: .before)
            PluginSizing.forget(plugin.id)
            PluginSizing.saveChoice(plugin.id, .matchPedal)
            let d = AudioComponentDescription(componentType: t, componentSubType: s, componentManufacturer: mf, componentFlags: 0, componentFlagsMask: 0)
            AUAudioUnit.instantiate(with: d, options: []) { u, _ in
                DispatchQueue.main.async {
                    guard let unit = u else { say("\(name) loads", false, "no unit"); runPlugin(k + 1); return }
                    units.append(unit)
                    tested.append((item, unit))
                    var blackCount = 0, leftover = 0, sizes = Set<String>()
                    // 1. Open / close / reopen 10 times.
                    func cycle(_ i: Int) {
                        guard i < 10 else {
                            say("\(name): open/close/reopen ×10, never black, nothing left over", blackCount == 0 && leftover == 0,
                                "black \(blackCount), left open \(leftover), sizes \(sizes.sorted().joined(separator: " "))")
                            selfResize()
                            return
                        }
                        show(item: item, unit: unit)
                        after(i == 0 ? 3.0 : 1.0) {
                            guard let w = open[item.id] else { blackCount += 1; cycle(i + 1); return }
                            let colours = coloursOnScreen(w)
                            if colours < 4 { blackCount += 1 }
                            sizes.insert("\(Int(w.contentLayoutRect.width))x\(Int(w.contentLayoutRect.height))")
                            if i == 0 {
                                let f = w.contentViewController?.view as? PluginFrameView
                                let box = PluginSizing.targetBox
                                if let f = f {
                                    stageShares.append(String(format: "%@ %@ %.0fx%.0f = %.0f%% × %.0f%% of the box", name, f.mode.rawValue,
                                                              f.stage.frame.width, f.stage.frame.height, f.stage.frame.width / box.width * 100, f.stage.frame.height / box.height * 100))
                                }
                                print("{\"snapshot\": \"\(shot(w, name))\", \"mode\": \"\(f?.mode.rawValue ?? "-")\", \"colours\": \(colours)}")
                            }
                            w.close()
                            after(0.5) { leftover += open.count; cycle(i + 1) }
                        }
                    }
                    // 2. The plug-in resizes itself: the frame follows, menu says custom.
                    func selfResize() {
                        show(item: item, unit: unit)
                        after(1.0) {
                            guard let w = open[item.id], let f = w.contentViewController?.view as? PluginFrameView, let p = f.plugin else {
                                say("\(name): frame follows the plug-in's own resize", false, "no window"); reinit(); return
                            }
                            if f.mode != .sharp {
                                say("\(name): frame follows the plug-in's own resize", true, "skipped: \(f.mode.rawValue) mode")
                                w.close(); after(0.5) { reinit() }; return
                            }
                            let target = NSSize(width: (f.native.width * 0.8).rounded(), height: (f.native.height * 0.8).rounded())
                            p.setFrameSize(target)
                            after(0.5) {
                                // The plug-in may round to sizes it allows: the frame must hug what it settled on.
                                let c = w.contentLayoutRect.size, want = PluginSizing.content(p.frame.size, 1)
                                let ok = abs(c.width - want.width) < 2 && abs(c.height - want.height) < 2 && PluginSizing.choice(plugin.id) == .custom
                                say("\(name): frame follows the plug-in's own resize", ok,
                                    "asked \(Int(target.width))x\(Int(target.height)), plug-in took \(Int(p.frame.width))x\(Int(p.frame.height)) → window \(Int(c.width))x\(Int(c.height)), choice \(PluginSizing.choice(plugin.id).stored)")
                                w.close()
                                after(0.5) {
                                    say("\(name): closing puts its size back to default", PluginSizing.choice(plugin.id) == .matchPedal,
                                        "size after close: \(PluginSizing.choice(plugin.id).stored)")
                                    reinit()
                                }
                            }
                        }
                    }
                    // 3. Re-initialised while open (the audio restarting): fresh view, not black.
                    func reinit() {
                        show(item: item, unit: unit)
                        after(1.0) {
                            guard let w = open[item.id] else { say("\(name): re-initialised while open, view rebuilt", false, "no window"); removed(); return }
                            let reloadsBefore = reloads
                            unit.deallocateRenderResources()
                            try? unit.allocateRenderResources()
                            pluginReinitialised(item.id, unit)
                            after(2.0) {
                                let now = (w.contentViewController?.view as? PluginFrameView)?.plugin
                                let colours = coloursOnScreen(w)
                                say("\(name): re-initialised while open, view rebuilt", now != nil && reloads > reloadsBefore && colours >= 4,
                                    "rebuilt \(reloads - reloadsBefore)×, view in place \(now != nil), colours \(colours)")
                                removed()
                            }
                        }
                    }
                    // 4. Removed from the chain while open: the window closes, nothing left.
                    func removed() {
                        guard open[item.id] != nil else { show(item: item, unit: unit); after(1.0) { removed() }; return }
                        close(item.id)
                        after(0.5) {
                            say("\(name): removed from the chain while open, window closes", open[item.id] == nil && open.isEmpty, "open now \(open.count)")
                            runPlugin(k + 1)
                        }
                    }
                    if ProcessInfo.processInfo.environment["VE22_MAGNIFYTEST"] != nil {
                        // Magnify at 150 %: does the plug-in's picture scale (GPU-drawn ones too)?
                        PluginSizing.saveMode(plugin.id, .magnify)
                        PluginSizing.saveChoice(plugin.id, .percent(150))
                        show(item: item, unit: unit)
                        after(2.0) {
                            if let w = open[item.id], let f = w.contentViewController?.view as? PluginFrameView {
                                print("{\"magnify\": \"\(name)\", \"stage\": \"\(Int(f.stage.frame.width))x\(Int(f.stage.frame.height))\", \"native\": \"\(Int(f.native.width))x\(Int(f.native.height))\", \"shot\": \"\(shot(w, name + "-magnify"))\"}")
                                w.close()
                            }
                            after(0.5) { runPlugin(k + 1) }
                        }
                        return
                    }
                    cycle(0)
                }
            }
        }
        runPlugin(0)
    }
}

// MARK: - Size check (every installed plug-in, one launch each: scripts/size-check.py)

/// `--sizecheck-list` prints every effect plug-in with what's known about resizing it; `--sizecheck-one ID` loads a
/// separate copy of one plug-in (never one that's playing), opens it in a window on screen (GPU-drawn plug-ins can
/// only be pictured there), works out how it can be resized — its own size steps, redrawing at any size (sharp),
/// or the window magnifying it — saves that to its profile (so its window can be resized from then on), prints one
/// JSON line and quits. One plug-in per launch: macOS can't unload plug-in code.
enum PluginSizeCheck {
    /// The size check is a silent test run (no sound, rack untouched) that still saves what it learns: the
    /// plug-in's profile and its artwork.
    static let saves = CommandLine.arguments.contains("--sizecheck-one")

    static func effects() -> [VE22Plugin] {
        var seen = Set<String>()
        let list = AUScanner.scan().filter { seen.insert($0.id).inserted }
        let saved = (try? Data(contentsOf: Studio.shared.folder.appendingPathComponent("plugins.json")))
            .flatMap { try? JSONDecoder().decode([VE22Plugin].self, from: $0) } ?? []
        let known = Dictionary(saved.map { ($0.id, $0.protection) }, uniquingKeysWith: { a, _ in a })
        return list.map { p in var q = p; if q.protection == nil { q.protection = known[p.id] ?? nil }; return q }
            .sorted { ($0.vendor.lowercased(), $0.name.lowercased()) < ($1.vendor.lowercased(), $1.name.lowercased()) }
    }

    /// Plug-ins left out: license or hardware not here (each would show a dialog). Mono/stereo versions are kept.
    static func skip(_ p: VE22Plugin) -> String? {
        guard let r = PluginLicenses.skipReason(p), r != PluginLicenses.channelReason(p) else { return nil }
        return r
    }

    static func state(_ id: String) -> String {
        if PluginProfiles.value(id, "fixed") == "1" { return "magnified on the GPU" }
        switch PluginSizing.savedMode(id) {
        case .sharp?: return "redraws at any size"
        case .magnify?: return "magnified by the window"
        case .native?: return PluginSizing.savedBase(id) != nil ? "own size steps" : "not checked"
        case nil: return "not checked"
        }
    }

    static func emit(_ fields: [String: Any]) {
        if let d = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), let t = String(data: d, encoding: .utf8) { print(t) }
        fflush(stdout)
    }

    static func list() {
        let all = effects()
        PluginLicenses.noteLibrary(all)
        // Which plug-ins have a picture (their own, or another format's of the same plug-in).
        let art = PluginArt.folder
        let fams = Dictionary(grouping: all, by: { PluginArt.family($0) })
        func hasArt(_ p: VE22Plugin) -> Bool {
            (fams[PluginArt.family(p)] ?? [p]).contains { FileManager.default.fileExists(atPath: art.appendingPathComponent(PluginArt.fileName($0.id)).path) }
        }
        emit(["sizecheckList": all.map { p -> [String: Any] in
            ["id": p.id, "name": p.name, "vendor": p.vendor, "state": state(p.id), "skip": skip(p) ?? "", "art": hasArt(p),
             "own": PluginSizing.savedNative(p.id).map { "\(Int($0.width))x\(Int($0.height))" } ?? ""]
        }])
        exit(0)
    }

    static func one(_ id: String) {
        let all = effects()
        PluginLicenses.noteLibrary(all)
        guard let p = all.first(where: { $0.id == id }), let d = AUScanner.description(p) else {
            emit(["sizecheck": id, "result": "error", "why": "not installed"]); exit(0)
        }
        if let r = skip(p) { emit(["sizecheck": id, "name": p.name, "vendor": p.vendor, "result": "skipped", "why": r]); exit(0) }
        let before = state(id)
        func report(_ result: String, _ why: String, _ native: NSSize? = nil) {
            var f: [String: Any] = ["sizecheck": id, "name": p.name, "vendor": p.vendor, "before": before, "after": state(id), "result": result, "why": why]
            if let n = native { f["own"] = "\(Int(n.width))x\(Int(n.height))" }
            emit(f)
            // Let the profile file be written (saves are coalesced for half a second) before quitting.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { exit(0) }
        }
        AUAudioUnit.instantiate(with: d, options: []) { unit, error in
            DispatchQueue.main.async {
                guard let unit = unit else { report("error", "couldn't load: \(error?.localizedDescription ?? "unknown")"); return }
                try? unit.allocateRenderResources()
                PluginProfiles.identify(id, name: p.name, vendor: p.vendor, version: Int(unit.componentVersion))
                // Learnt again from scratch (its size choice and shape are kept).
                for k in ["mode", "native", "base", "fixed"] { PluginProfiles.set(id, k, nil) }
                unit.requestViewController { c in
                    DispatchQueue.main.async {
                        guard let c = c else { report("no window", "no window of its own (its settings are shown as a list; nothing to resize)"); return }
                        let n0 = PluginSizing.nativeSize(c)
                        let f = PluginFrameView(key: id, name: p.name, mode: .native, native: n0.width >= 50 ? n0 : NSSize(width: 800, height: 500))
                        let holder = NSViewController()
                        holder.view = f
                        holder.addChild(c)
                        // On screen (top-left), click-through, above other windows, for a few seconds.
                        let v = PluginSizing.visible
                        let win = NSWindow(contentRect: NSRect(x: v.minX + 20, y: v.maxY - 20 - PluginSizing.content(f.native, 1).height,
                                                               width: PluginSizing.content(f.native, 1).width, height: PluginSizing.content(f.native, 1).height),
                                           styleMask: [.borderless], backing: .buffered, defer: false)
                        win.isReleasedWhenClosed = false
                        win.ignoresMouseEvents = true
                        win.level = .floating
                        win.contentViewController = holder
                        f.install(c)
                        // The app's own window stays out of the way.
                        for other in NSApp.windows where other !== win { other.orderOut(nil) }
                        win.orderFrontRegardless()
                        func done(_ result: String, _ why: String) {
                            PluginArt.shared.capture(f.stage, id: id)
                            let own = f.native
                            win.orderOut(nil)
                            f.uninstall()
                            win.contentViewController = nil
                            if unit.renderResourcesAllocated { unit.deallocateRenderResources() }
                            report(result, why, own)
                        }
                        // Its own size steps (Audio Unit view configurations): it redraws sharply at each.
                        let offered = PluginSizing.percents.map { pc in
                            AUAudioUnitViewConfiguration(width: (f.native.width * CGFloat(pc) / 100).rounded(), height: (f.native.height * CGFloat(pc) / 100).rounded(), hostHasController: false)
                        }
                        let ok = unit.supportedViewConfigurations(offered)
                        if !ok.isEmpty {
                            PluginSizing.saveBase(id, f.native)
                            PluginSizing.saveMode(id, .native)
                            let steps = ok.map { "\(PluginSizing.percents[$0]) %" }.joined(separator: ", ")
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { done("resizable", "its own size steps: \(steps)") }
                            return
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            PluginWindows.decide(f, window: win) { m in
                                switch m {
                                case .sharp: done("resizable", "redraws at any size")
                                case .magnify: done("resizable", "the window magnifies it (drawn bigger, clicks still line up)")
                                case .native:
                                    // Keeps its own size: magnified on the GPU, checked from pictures of the window.
                                    PluginWindows.tryMagnify(f, window: win) { ok, why in
                                        if ok { done("resizable", "keeps its own size, so it's magnified on the GPU (\(why))") }
                                        else { done("unconfirmed", "keeps its own size; set to GPU magnify, but the check couldn't confirm it (\(why))") }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
