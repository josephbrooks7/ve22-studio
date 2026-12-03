import Foundation

// Read-only automatic learning of the VE-22 over USB MIDI.
//
// BOSS and Roland devices answer a Data Request (RQ1, command 11h) with a
// Data Set (DT1, command 12h) carrying the bytes at the requested address.
// The VE-22's Model ID and address map are not published, so the learner:
//   1. tries a bounded list of Model IDs derived from the identity reply,
//      skipping requests already tried, until one gets a valid answer;
//   2. finds which address regions answer, and reads them;
//   3. finds the factory memory names in what it read, which gives the
//      layout of all 149 memories, and matches factory memories with known
//      types to find which byte holds which setting.
// It only ever sends RQ1 requests. VE22SysEx.isReadRequest is checked before
// sending, and MIDI.c refuses anything else as well.

enum VE22SysEx {
    static func checksum(_ bytes: [UInt8]) -> UInt8 {
        let sum = bytes.reduce(0) { ($0 + Int($1)) % 128 }
        return UInt8((128 - sum) % 128)
    }

    /// RQ1: F0 41 device model… 11 address(4) size(4) checksum F7
    static func request(device: UInt8, model: [UInt8], address: [UInt8], size: [UInt8]) -> [UInt8] {
        let body = address + size
        return [0xF0, 0x41, device] + model + [0x11] + body + [checksum(body), 0xF7]
    }

    /// True only for a well-formed Roland Data Request with a 1–4 byte Model ID.
    static func isReadRequest(_ m: [UInt8]) -> Bool {
        guard (15...18).contains(m.count), m.first == 0xF0, m.last == 0xF7, m[1] == 0x41 else { return false }
        guard m[1..<(m.count - 1)].allSatisfy({ $0 < 0x80 }) else { return false }
        let command = m.count - 11
        guard m[command] == 0x11 else { return false }
        let body = Array(m[(command + 1)..<(m.count - 2)])
        return checksum(body) == m[m.count - 2]
    }

    struct DataSet: Equatable {
        var device: UInt8
        var model: [UInt8]
        var address: [UInt8]
        var data: [UInt8]
    }

    /// Parses a DT1 frame with a Model ID of the given length; nil if it is
    /// not one or its checksum is wrong.
    static func dataSet(_ f: [UInt8], modelLength n: Int) -> DataSet? {
        guard f.count >= 3 + n + 1 + 4 + 1 + 1 + 1, f.first == 0xF0, f.last == 0xF7, f[1] == 0x41, f[3 + n] == 0x12 else { return nil }
        let body = Array(f[(4 + n)..<(f.count - 2)])
        guard checksum(body) == f[f.count - 2], body.allSatisfy({ $0 < 0x80 }) else { return nil }
        return DataSet(device: f[2], model: Array(f[3..<(3 + n)]), address: Array(body[0..<4]), data: Array(body[4...]))
    }

    /// Roland addresses use 7 bits per byte.
    static func linear(_ a: [UInt8]) -> Int { a.reduce(0) { $0 << 7 | Int($1) } }

    static func address(_ value: Int) -> [UInt8] {
        [UInt8(value >> 21 & 0x7F), UInt8(value >> 14 & 0x7F), UInt8(value >> 7 & 0x7F), UInt8(value & 0x7F)]
    }

    static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02X", $0) }.joined(separator: " ") }
}

/// Requests already tried and how they went, kept across sessions.
struct VE22ProbeLedger: Codable, Equatable {
    var unanswered: Set<String> = []
    var answered: Set<String> = []
    /// Requests sent by earlier versions, read from discovery-history.txt.
    var previous: Set<String> = []

    func tried(_ request: [UInt8]) -> Bool {
        let key = VE22SysEx.hex(request)
        return unanswered.contains(key) || previous.contains(key)
    }

    /// Finds "TX F0 41 …" lines logged by earlier versions.
    mutating func importHistory(_ text: String) {
        for line in text.split(separator: "\n") {
            guard let range = line.range(of: "TX F0 41") else { continue }
            let tail = String(line[range.lowerBound...].dropFirst(3))
            let tokens: [String] = tail.components(separatedBy: " ")
            var bytes: [UInt8] = []
            for token in tokens {
                guard token.count == 2, let byte = UInt8(token, radix: 16) else { break }
                bytes.append(byte)
            }
            if bytes.last == 0xF7 { previous.insert(VE22SysEx.hex(bytes)) }
        }
    }
}

/// What the learner found out about the pedal.
struct VE22PedalMap: Codable, Equatable {
    var device: UInt8
    var model: [UInt8]
    var regions: [UInt8] = []
    var bytesRead = 0
    var stride: Int?
    var userBase: Int?
    var presetBase: Int?
    var nameLength = 16
    /// Parameter id → byte offset from the memory's name.
    var offsets: [String: Int] = [:]
    /// Bytes that stand for characters outside plain ASCII, such as ↑ and ↓.
    var characters: [UInt8: String] = [:]
    var names: [String: String] = [:]
    var values: [String: [String: Int]] = [:]

    var summary: String {
        var parts = ["Model ID \(VE22SysEx.hex(model)), device \(String(format: "%02X", device))",
                     "\(bytesRead) bytes read from \(regions.count) region(s)"]
        parts.append("\(names.count) of 149 memory names")
        parts.append(offsets.isEmpty ? "no settings mapped yet" : "settings mapped: \(offsets.keys.sorted().joined(separator: ", "))")
        return parts.joined(separator: " • ")
    }
}

struct VE22Learner {
    enum Phase: String { case findModel = "Finding the pedal's Model ID", regions = "Finding memory regions",
                         reading = "Reading the pedal", analyzing = "Working out the memory layout",
                         done = "Done", failed = "Stopped" }

    struct Request {
        var bytes: [UInt8]
        var model: [UInt8]
        var device: UInt8
        var address: Int
        var timeout: Double
    }

    private(set) var phase = Phase.findModel
    private(set) var ledger: VE22ProbeLedger
    private(set) var log: [String] = []
    private(set) var dump: [Int: UInt8] = [:]
    private(set) var map: VE22PedalMap?
    private(set) var sent = 0
    private(set) var failure: String?

    private var candidates: [Request] = []
    private var deepCandidates: [Request] = []
    private var totalCandidates = 0
    private var widened = false
    private var pending: Request?
    private var deadline = 0.0
    private var quietAfter = 0.0
    private var answered = false
    private var device: UInt8 = 0
    private var model: [UInt8] = []
    private var regionTop = 0
    private var responsiveTops: [UInt8] = []
    private var scanIndex = 0
    private var scanSecond = 0
    private var emptyRun = 0

    static let quiet = 0.35
    static let maxEmpty = 16

    /// - Parameters:
    ///   - identity: the identity reply frame (F0 7E dev 06 02 41 fam fam mem mem …).
    init(identity: [UInt8], ledger: VE22ProbeLedger) {
        self.ledger = ledger
        let reported = identity.count > 2 ? identity[2] : 0x10
        let f0: UInt8 = identity.count > 7 ? identity[6] : 0x08
        let f1: UInt8 = identity.count > 7 ? identity[7] : 0x05
        let models: [[UInt8]] = [[0, 0, 0, f0], [0, 0, f0, f1], [0, 0, f1, f0], [0, 0, 0, f1], [0, f0, f1], [0, 0, f0], [f0, f1], [f0]]
        var devices: [UInt8] = []
        for d in [reported, 0x10, 0x00, 0x7F] where !devices.contains(d) { devices.append(d) }
        let addresses: [[UInt8]] = [[0, 0, 0, 0], [0x10, 0, 0, 0], [0x20, 0, 0, 0], [0x60, 0, 0, 0]]
        for m in models {
            for d in devices {
                for a in addresses {
                    let bytes = VE22SysEx.request(device: d, model: m, address: a, size: [0, 0, 0, 1])
                    if !ledger.tried(bytes) {
                        candidates.append(Request(bytes: bytes, model: m, device: d, address: VE22SysEx.linear(a), timeout: 0.5))
                    }
                }
            }
        }
        // The wider search: every top-level address for each Model ID, on the
        // reported device ID and the broadcast ID 7F.
        var seen = Set(candidates.map { VE22SysEx.hex($0.bytes) })
        for m in models {
            for d in [reported, UInt8(0x7F)] where d == reported || reported != 0x7F {
                for top in 0..<0x7F {
                    let a: [UInt8] = [UInt8(top), 0, 0, 0]
                    let bytes = VE22SysEx.request(device: d, model: m, address: a, size: [0, 0, 0, 1])
                    let key = VE22SysEx.hex(bytes)
                    if ledger.tried(bytes) || seen.contains(key) || addresses.contains(a) { continue }
                    seen.insert(key)
                    deepCandidates.append(Request(bytes: bytes, model: m, device: d, address: VE22SysEx.linear(a), timeout: 0.25))
                }
            }
        }
        totalCandidates = candidates.count + deepCandidates.count
        note("\(candidates.count) quick and \(deepCandidates.count) wider Model ID requests to try; requests tried before are skipped.")
    }

    var running: Bool { phase != .done && phase != .failed }

    var progress: Double {
        switch phase {
        case .findModel: return totalCandidates == 0 ? 0.05 : 0.2 * Double(sent) / Double(totalCandidates)
        case .regions: return 0.05 + 0.15 * Double(regionTop) / 127
        case .reading:
            let tops = max(1, responsiveTops.count)
            return 0.2 + 0.75 * (Double(scanIndex) + Double(scanSecond) / 128) / Double(tops)
        case .analyzing: return 0.97
        case .done, .failed: return 1
        }
    }

    var status: String {
        switch phase {
        case .findModel:
            let left = Double(candidates.count) * 0.5 + Double(deepCandidates.count) * 0.25
            return "\(phase.rawValue)\(widened ? " (wider search)" : "") — \(sent) of \(totalCandidates) requests, about \(Int(left / 60) + 1) min left"
        case .regions: return "\(phase.rawValue) — \(regionTop)/127"
        case .reading: return "\(phase.rawValue) — \(dump.count) bytes"
        default: return failure ?? phase.rawValue
        }
    }

    private mutating func note(_ text: String) { log.append(text) }

    mutating func stop(_ reason: String) {
        failure = reason
        phase = .failed
        pending = nil
        note(reason)
    }

    /// The next request to send, if the learner isn't waiting for an answer.
    mutating func next(now: Double) -> [UInt8]? {
        guard running, pending == nil else { return nil }
        guard let request = makeNext() else { return nil }
        precondition(VE22SysEx.isReadRequest(request.bytes), "The learner only sends read requests")
        pending = request
        answered = false
        deadline = now + request.timeout
        sent += 1
        return request.bytes
    }

    private mutating func makeNext() -> Request? {
        switch phase {
        case .findModel:
            if candidates.isEmpty && !deepCandidates.isEmpty {
                if !widened { widened = true; note("No answer from the quick candidates. Widening the search to every address region.") }
                return deepCandidates.removeFirst()
            }
            guard !candidates.isEmpty else {
                stop("No read request got an answer after \(sent) tries, across every address region. The VE-22 doesn't appear to answer data requests over USB. Try Learn controls instead.")
                return nil
            }
            return candidates.removeFirst()
        case .regions:
            guard regionTop < 0x7F else {
                guard !responsiveTops.isEmpty else { stop("No memory region answered."); return nil }
                phase = .reading
                note("Regions that answer: \(responsiveTops.map { String(format: "%02X", $0) }.joined(separator: ", ")).")
                return makeNext()
            }
            let a = [UInt8(regionTop), 0, 0, 0]
            regionTop += 1
            return Request(bytes: VE22SysEx.request(device: device, model: model, address: a, size: [0, 0, 1, 0]),
                           model: model, device: device, address: VE22SysEx.linear(a), timeout: 0.6)
        case .reading:
            guard scanIndex < responsiveTops.count else {
                phase = .analyzing
                finish()
                return nil
            }
            let a = [responsiveTops[scanIndex], UInt8(scanSecond), 0, 0]
            return Request(bytes: VE22SysEx.request(device: device, model: model, address: a, size: [0, 1, 0, 0]),
                           model: model, device: device, address: VE22SysEx.linear(a), timeout: 4)
        default:
            return nil
        }
    }

    /// A complete SysEx frame from the pedal.
    mutating func receive(_ frame: [UInt8], now: Double) {
        guard let request = pending, frame.count > 4, frame[0] == 0xF0, frame[1] == 0x41 else { return }
        guard let set = VE22SysEx.dataSet(frame, modelLength: request.model.count), set.model == request.model else {
            note("Unrecognized Roland message: \(VE22SysEx.hex(Array(frame.prefix(24))))\(frame.count > 24 ? " …" : "")")
            return
        }
        let start = VE22SysEx.linear(set.address)
        for (i, byte) in set.data.enumerated() { dump[start + i] = byte }
        answered = true
        quietAfter = now + Self.quiet
        if phase == .findModel {
            device = set.device
            model = set.model
            ledger.answered.insert(VE22SysEx.hex(request.bytes))
            note("The pedal answered: Model ID \(VE22SysEx.hex(model)), device \(String(format: "%02X", device)).")
            pending = nil
            phase = .regions
        }
    }

    /// Call regularly. Ends the current request once it has timed out or
    /// its answer has finished arriving.
    mutating func tick(now: Double) {
        guard let request = pending else { return }
        let done = answered ? now >= quietAfter : now >= deadline
        guard done else { return }
        pending = nil
        switch phase {
        case .findModel:
            ledger.unanswered.insert(VE22SysEx.hex(request.bytes))
        case .regions:
            if answered { responsiveTops.append(UInt8(request.address >> 21 & 0x7F)) }
        case .reading:
            emptyRun = answered ? 0 : emptyRun + 1
            scanSecond += 1
            if scanSecond >= 128 || emptyRun >= Self.maxEmpty {
                scanIndex += 1
                scanSecond = 0
                emptyRun = 0
            }
        default: break
        }
    }

    private mutating func finish() {
        var result = VE22Analysis.layout(dump: dump)
        result.device = device
        result.model = model
        result.regions = responsiveTops
        result.bytesRead = dump.count
        map = result
        phase = .done
        note("Read \(dump.count) bytes. \(result.summary)")
    }
}

extension VE22Analysis {
    /// Works out the memory layout from bytes read from the pedal.
    static func layout(dump: [Int: UInt8]) -> VE22PedalMap {
        var map = VE22PedalMap(device: 0, model: [])
        let ascii = VE22Factory.sounds.enumerated().compactMap { index, sound -> (Int, [UInt8])? in
            let bytes = Array(sound.name.utf8)
            return bytes.allSatisfy({ (0x20...0x7E).contains($0) }) && bytes.count >= 4 ? (index + 1, bytes) : nil
        }
        // Every place each factory name appears.
        var hits: [(slot: Int, address: Int)] = []
        let keys = dump.keys.sorted()
        var runs: [(start: Int, bytes: [UInt8])] = []
        for key in keys {
            if let last = runs.last, last.start + last.bytes.count == key {
                runs[runs.count - 1].bytes.append(dump[key]!)
            } else {
                runs.append((key, [dump[key]!]))
            }
        }
        for (slot, name) in ascii {
            for run in runs where run.bytes.count >= name.count {
                var i = 0
                while i + name.count <= run.bytes.count {
                    if run.bytes[i] == name[0], Array(run.bytes[i..<(i + name.count)]) == name {
                        // The whole name, not the end of a longer one ("POP" in "HYPER POP").
                        let before = i == 0 ? 0x20 : run.bytes[i - 1]
                        if before < 0x21 || before > 0x7E { hits.append((slot, run.start + i)) }
                    }
                    i += 1
                }
            }
        }
        // The distance between memories that most pairs of names agree on.
        var strides: [Int: Int] = [:]
        for a in hits {
            for b in hits where b.slot > a.slot && b.slot - a.slot <= 6 && b.address > a.address {
                let d = b.address - a.address
                if d % (b.slot - a.slot) == 0 { strides[d / (b.slot - a.slot), default: 0] += 1 }
            }
        }
        guard let stride = strides.filter({ $0.value >= 3 }).max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) })?.key else { return map }
        map.stride = stride
        var bases: [Int: Int] = [:]
        for hit in hits { bases[hit.address - (hit.slot - 1) * stride, default: 0] += 1 }
        let candidates = bases.filter { $0.value >= 3 }.map { $0.key }
        func slotsPresent(_ base: Int) -> Int {
            (1...99).filter { k in (0..<4).allSatisfy { dump[base + (k - 1) * stride + $0] != nil } }.count
        }
        let ranked = candidates.map { ($0, slotsPresent($0)) }.sorted { $0.1 > $1.1 }
        if let user = ranked.first(where: { $0.1 > 50 }) { map.userBase = user.0 }
        if let preset = ranked.first(where: { $0.0 != map.userBase && $0.1 >= 40 }) { map.presetBase = preset.0 }
        if map.userBase == nil, let only = ranked.first { map.presetBase = only.0 }

        func base(_ slot: String) -> Int? {
            guard let n = Int(slot.dropFirst()) else { return nil }
            let b = slot.hasPrefix("U") ? map.userBase : map.presetBase
            return b.map { $0 + (n - 1) * stride }
        }
        // Characters such as ↑ and ↓, from factory names that contain them.
        for (index, sound) in VE22Factory.sounds.enumerated() {
            let chars = Array(sound.name)
            guard chars.contains(where: { !$0.isASCII }) else { continue }
            for slot in [String(format: "U%02d", index + 1), String(format: "P%02d", index + 1)] {
                guard let b = base(slot) else { continue }
                let bytes = (0..<chars.count).compactMap { dump[b + $0] }
                guard bytes.count == chars.count else { continue }
                var consistent = true
                for (c, byte) in zip(chars, bytes) where c.isASCII && Character(UnicodeScalar(byte)) != c { consistent = false }
                guard consistent else { continue }
                for (c, byte) in zip(chars, bytes) where !c.isASCII { map.characters[byte] = String(c) }
            }
        }
        // Names of every memory.
        for slot in VE22Catalog.slots {
            guard let b = base(slot) else { continue }
            let bytes = (0..<map.nameLength).compactMap { dump[b + $0] }
            guard bytes.count == map.nameLength else { continue }
            var text = ""
            for byte in bytes {
                if byte == 0 { break }
                if let c = map.characters[byte] { text += c } else if (0x20...0x7E).contains(byte) { text += String(UnicodeScalar(byte)) } else { text += "·" }
            }
            let name = text.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { map.names[slot] = name }
        }
        // Settings: offsets whose byte matches every factory memory with a known value.
        guard let userBase = map.userBase ?? map.presetBase else { return map }
        let bank = map.userBase == nil ? "P" : "U"
        let factory = (1...50).map { VE22Factory.patch(for: bank + String(format: "%02d", $0)) }
        let ids = Set(VE22Factory.sounds.flatMap { Array($0.fromName.keys) + Array($0.photo.keys) })
        for id in ids.sorted() {
            let samples = factory.enumerated().compactMap { k, patch -> (Int, Int)? in
                let sound = VE22Factory.sounds[k]
                guard sound.fromName[id] != nil || sound.photo[id] != nil, let v = patch.values[id] else { return nil }
                return (k + 1, v)
            }
            guard samples.count >= 3, Set(samples.map { $0.1 }).count >= 2 else { continue }
            let matches = (-stride / 2..<stride / 2).filter { o in
                samples.allSatisfy { k, v in dump[userBase + (k - 1) * stride + o].map { Int($0) == v } ?? false }
            }
            if matches.count == 1 { map.offsets[id] = matches[0] }
        }
        for slot in VE22Catalog.slots {
            guard let b = base(slot) else { continue }
            var values: [String: Int] = [:]
            for (id, o) in map.offsets { if let v = dump[b + o] { values[id] = Int(v) } }
            if !values.isEmpty { map.values[slot] = values }
        }
        return map
    }
}
