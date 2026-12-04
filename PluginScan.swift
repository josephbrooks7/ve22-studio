import Foundation

// Finding installed plug-ins and describing a vocal chain.
// Foundation only, so it runs in the tests.

struct VE22Plugin: Codable, Hashable, Identifiable {
    enum Format: String, Codable { case au = "AU", vst3 = "VST3" }

    var format: Format
    var name: String
    var vendor: String
    var version: String
    var category: String
    /// Bundle path (VST3).
    var path: String?
    /// Audio Unit component description (AU).
    var auType: UInt32?
    var auSubtype: UInt32?
    var auManufacturer: UInt32?
    /// Whether this version of the app can run it in the chain.
    var hostable: Bool
    /// Copy protection: "iLok", "eLicenser", "Steinberg Licensing", "" none; nil until checked (saved, checked once).
    var protection: String? = nil

    var id: String {
        switch format {
        case .au: return "AU:\(auType ?? 0)-\(auSubtype ?? 0)-\(auManufacturer ?? 0)"
        case .vst3: return "VST3:\(path ?? ""):\(name)"
        }
    }
}

/// One plug-in in the chain, before or after the VE-22.
struct VE22ChainItem: Codable, Hashable, Identifiable {
    enum Position: String, Codable, CaseIterable { case before = "Before the VE-22", after = "After the VE-22" }
    var id = UUID()
    var plugin: VE22Plugin
    var position: Position
    var bypassed = false
    /// The plug-in's saved settings (property list), when available.
    var state: Data?
    /// Keep it in the live audio even when its delay is over 10 ms (Auto-Tune: you want to hear it).
    var keepWhileMonitoring: Bool?
}

/// A saved chain file (.ve22chain).
struct VE22ChainFile: Codable {
    var format = "ve22chain"
    var version = 1
    var name: String
    var items: [VE22ChainItem]
    /// The rack layout (slots and where the VE-22 sits), when saved by the app.
    var layout: [String]?
    /// Noise removal saved with a preset.
    var noise: NoiseSettings?
}

enum VST3Scanner {
    static var folders: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [URL(fileURLWithPath: "/Library/Audio/Plug-Ins/VST3"), home.appendingPathComponent("Library/Audio/Plug-Ins/VST3")]
    }

    /// Every .vst3 bundle under the folders, including vendor subfolders.
    static func scan(_ roots: [URL] = folders) -> [VE22Plugin] {
        var found: [VE22Plugin] = []
        let files = FileManager.default
        for root in roots {
            guard let walker = files.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in walker where url.pathExtension.lowercased() == "vst3" {
                walker.skipDescendants()
                found += plugins(in: url)
            }
        }
        return found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// The effect classes in one bundle, from moduleinfo.json, or the bundle
    /// itself when it has none.
    static func plugins(in bundle: URL) -> [VE22Plugin] {
        let info = (try? Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] } ?? [:]
        let bundleName = (info["CFBundleName"] as? String) ?? bundle.deletingPathExtension().lastPathComponent
        let bundleVersion = (info["CFBundleShortVersionString"] as? String) ?? (info["CFBundleVersion"] as? String) ?? ""
        if let text = try? String(contentsOf: bundle.appendingPathComponent("Contents/Resources/moduleinfo.json"), encoding: .utf8),
           let classes = audioClasses(text), !classes.isEmpty {
            return classes.map {
                VE22Plugin(format: .vst3, name: $0.name, vendor: $0.vendor, version: $0.version.isEmpty ? bundleVersion : $0.version,
                           category: $0.category, path: bundle.path, auType: nil, auSubtype: nil, auManufacturer: nil, hostable: false)
            }
        }
        let identifier = (info["CFBundleIdentifier"] as? String) ?? ""
        let vendor = identifier.split(separator: ".").dropFirst().first.map(String.init) ?? ""
        return [VE22Plugin(format: .vst3, name: bundleName, vendor: vendor, version: bundleVersion, category: "",
                           path: bundle.path, auType: nil, auSubtype: nil, auManufacturer: nil, hostable: false)]
    }

    /// Audio processor classes listed in a moduleinfo.json.
    static func audioClasses(_ text: String) -> [(name: String, vendor: String, version: String, category: String)]? {
        guard let root = lenientJSON(text) as? [String: Any] else { return nil }
        let factoryVendor = (root["Factory Info"] as? [String: Any])?["Vendor"] as? String ?? ""
        let classes = root["Classes"] as? [[String: Any]] ?? []
        return classes.filter { ($0["Category"] as? String) == "Audio Module Class" }.map { c in
            let subs = (c["Sub Categories"] as? [String]) ?? []
            return ((c["Name"] as? String) ?? "", (c["Vendor"] as? String) ?? factoryVendor, (c["Version"] as? String) ?? "", subs.joined(separator: " | "))
        }
    }

    /// Parses JSON that may contain comments and trailing commas, as
    /// moduleinfo.json files can.
    static func lenientJSON(_ text: String) -> Any? {
        var out = ""
        var chars = Array(text)
        var i = 0
        var inString = false
        while i < chars.count {
            let c = chars[i]
            if inString {
                out.append(c)
                if c == "\\" && i + 1 < chars.count { out.append(chars[i + 1]); i += 2; continue }
                if c == "\"" { inString = false }
                i += 1
                continue
            }
            if c == "\"" { inString = true; out.append(c); i += 1; continue }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2
                continue
            }
            if c == "," {
                var j = i + 1
                while j < chars.count && chars[j].isWhitespace { j += 1 }
                if j < chars.count && (chars[j] == "}" || chars[j] == "]") { i += 1; continue }
            }
            out.append(c)
            i += 1
        }
        chars = []
        return try? JSONSerialization.jsonObject(with: Data(out.utf8))
    }
}

// Noise removal settings (NoiseSuppression.swift does the processing); here so presets can save them.

/// How much noise to take away.
enum NoiseLevel: String, Codable, CaseIterable {
    case off = "Off", low = "Low", medium = "Medium", high = "High", auto = "Auto"

    /// The most the reduction turns any frequency down, in dB.
    var reductionDB: Float {
        switch self {
        case .off: return 0
        case .low: return 9
        case .medium: return 15
        case .high, .auto: return 25
        }
    }

    /// Auto: the level for a measured noise floor (dBFS).
    static func forFloor(_ db: Double) -> NoiseLevel { db < -66 ? .low : db < -50 ? .medium : .high }
}

/// Saved per input device and per preset.
struct NoiseSettings: Codable, Equatable {
    var level: NoiseLevel = .off
    var lowCut = false
    var lowCutHz: Double = 80
    /// The level the quick toggle next to the "I" turns back on.
    var lastOn: NoiseLevel = .low
}
