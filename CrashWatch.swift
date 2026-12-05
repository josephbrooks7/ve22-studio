import Foundation
import AppKit
import SwiftUI

// Crash and freeze reporting.
//
// While the app runs it keeps running.json in ~/Documents/VE22 Studio: when it started and
// what it is doing ("Loading plug-in Pro-Q 3", "Chain test: part 2"…). A clean quit removes
// it. A watchdog checks the main thread every second; if it stops answering for 5 s, that's
// a freeze: it samples the app's threads (/usr/bin/sample) and records what was happening.
//
// On the next launch: macOS's crash report (DiagnosticReports/VE22Studio-*.ips) gives the
// reason and the code that crashed; with no report, a running.json left behind means the app
// was force-quit, killed or froze. Each problem is saved in crash-reports.json, shared
// (kind "crash") and shown at the top of the window.

struct CrashRecord: Codable, Identifiable {
    var id = UUID()
    /// "crash", "freeze" (recovered), "froze and was closed", or "quit unexpectedly".
    var kind: String
    var date: String
    var version: String
    /// What the app was doing (the last thing it noted).
    var activity: String
    var reason: String
    /// The top of the stuck or crashed thread.
    var frames: [String]
    var file: String?

    var summary: String {
        let what = kind == "crash" ? "VE22 Studio crashed" : kind == "freeze" ? "VE22 Studio froze" : "VE22 Studio " + kind
        return what + (activity.isEmpty ? "" : " while: " + activity) + (reason.isEmpty ? "" : " (" + reason + ")")
    }
}

final class CrashWatch {
    static let shared = CrashWatch()

    private let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/VE22 Studio")
    private var runningURL: URL { folder.appendingPathComponent("running.json") }
    private var reportsURL: URL { folder.appendingPathComponent("crash-reports.json") }
    private let lock = NSLock()
    private var activity = ""
    private var started = Date()
    private var version = ""
    private var tracking = false
    private var lastPong = Date()
    private var frozenSince: Date?
    private var freezeRecord: CrashRecord?
    /// Headless test runs (one launch per plug-in) don't sample: hundreds of /usr/bin/sample runs
    /// during a sweep weighed on the Mac (466 freeze files on Dec 4, 2026). Otherwise once per 5 min.
    private var headless = false
    private var lastSample = Date.distantPast
    /// Problems found at launch (from the previous run) and since: for the banner and sharing.
    private(set) var found: [CrashRecord] = []

    /// Call first thing at launch. `headless` runs (one plug-in per launch, killed on purpose
    /// when stuck) don't leave a running marker, but their crashes are still reported later.
    func start(version: String, headless: Bool) {
        self.version = version
        let previous = (try? Data(contentsOf: runningURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        found = reportsSinceLastLaunch(previous: previous)
        if !found.isEmpty { save(found) }
        tracking = !headless
        self.headless = headless
        if tracking {
            write()
            atexit { CrashWatch.shared.stopCleanly() }
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
                CrashWatch.shared.stopCleanly()
            }
        }
        startWatchdog()
    }

    /// What the app is doing now, kept in case it crashes or freezes. Any thread, not the audio thread.
    func note(_ what: String) {
        lock.lock(); activity = what; lock.unlock()
        if tracking { write() }
    }

    var currentActivity: String { lock.lock(); defer { lock.unlock() }; return activity }

    func stopCleanly() {
        guard tracking else { return }
        tracking = false
        try? FileManager.default.removeItem(at: runningURL)
    }

    private func write() {
        var fields: [String: Any] = ["pid": ProcessInfo.processInfo.processIdentifier, "version": version,
                                     "started": started.timeIntervalSince1970, "activity": currentActivity,
                                     "updated": Date().timeIntervalSince1970]
        lock.lock()
        if let since = frozenSince { fields["frozenSince"] = since.timeIntervalSince1970 }
        if let r = freezeRecord { fields["freezeFrames"] = r.frames }
        lock.unlock()
        if let data = try? JSONSerialization.data(withJSONObject: fields) { try? data.write(to: runningURL, options: .atomic) }
    }

    // MARK: Freezes

    private func startWatchdog() {
        let thread = Thread { [self] in
            while true {
                Thread.sleep(forTimeInterval: 1)
                DispatchQueue.main.async { [self] in
                    lock.lock(); lastPong = Date(); let wasFrozen = frozenSince; let record = freezeRecord
                    frozenSince = nil; freezeRecord = nil; lock.unlock()
                    // It came back: record how long it was stuck.
                    if let since = wasFrozen, var r = record {
                        r.reason = String(format: "the window didn't respond for %.0f s", Date().timeIntervalSince(since))
                        found.append(r)
                        save([r])
                        NotificationCenter.default.post(name: CrashWatch.problem, object: r)
                        if tracking { write() }
                    }
                }
                lock.lock(); let silent = Date().timeIntervalSince(lastPong); let already = frozenSince != nil; lock.unlock()
                if silent > 5 && !already {
                    // Mark the freeze first (sampling takes a few seconds), then add where it's stuck.
                    let since = Date().addingTimeInterval(-silent)
                    var r = CrashRecord(kind: "freeze", date: ISO8601DateFormatter().string(from: since), version: version,
                                        activity: currentActivity, reason: "the window stopped responding", frames: [], file: nil)
                    lock.lock(); frozenSince = since; freezeRecord = r; lock.unlock()
                    if tracking { write() }
                    let mayCost = !headless && Date().timeIntervalSince(lastSample) > 300
                    if mayCost { lastSample = Date() }
                    let (frames, file) = mayCost ? sampleMainThread() : ([], nil)
                    r.frames = frames
                    r.file = file
                    lock.lock(); let stillFrozen = frozenSince != nil
                    if stillFrozen { freezeRecord = r }
                    lock.unlock()
                    if !stillFrozen {
                        // It came back while sampling: update the saved record with the frames.
                        DispatchQueue.main.async { [self] in
                            if let i = found.lastIndex(where: { $0.id == r.id }) { found[i].frames = frames; found[i].file = file }
                            update(r.id, frames: frames, file: file)
                        }
                    }
                    if tracking { write() }
                }
            }
        }
        thread.name = "VE22 freeze watchdog"
        thread.start()
    }

    static let problem = Notification.Name("VE22CrashWatchProblem")

    /// Samples this process for 1 s and keeps the main thread's busiest frames.
    private func sampleMainThread() -> ([String], String?) {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = folder.appendingPathComponent("freeze-\(stamp).txt")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        p.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "1", "-mayDie", "-file", url.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return ([], nil) }
        p.waitUntilExit()
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return ([], nil) }
        // The main thread's call tree: the deepest frames (where it's stuck) are the last lines of its section.
        let lines = text.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.contains("com.apple.main-thread") || $0.contains("Thread_") && $0.contains("main") }) else { return ([], url.lastPathComponent) }
        // Its call tree, root first; the busiest branch comes first at each level, so following
        // each next deeper line from the top leads down to where it's stuck.
        var path: [String] = []
        var depth = -1
        for line in lines[(start + 1)...] {
            if line.contains("Thread_") || line.trimmingCharacters(in: .whitespaces).isEmpty { break }
            guard let first = line.firstIndex(where: { $0.isNumber }) else { continue }
            let indent = line.distance(from: line.startIndex, to: first)
            if indent <= depth { break }
            depth = indent
            // "  12 ??? (in VE22Studio) ..." → drop the sample count.
            let text = line[first...].drop { $0.isNumber }.trimmingCharacters(in: .whitespaces)
            path.append(String(text.prefix(160)))
        }
        return (Array(path.suffix(14).reversed()), url.lastPathComponent)
    }

    // MARK: Crashes found at launch

    private func reportsSinceLastLaunch(previous: [String: Any]?) -> [CrashRecord] {
        let defaults = UserDefaults.standard
        let lastCheck = defaults.double(forKey: "VE22CrashCheck")
        defaults.set(Date().timeIntervalSince1970, forKey: "VE22CrashCheck")
        var records: [CrashRecord] = []
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let previousPID = previous?["pid"] as? Int
        var matchedPrevious = false
        for url in files where url.lastPathComponent.hasPrefix("VE22Studio") && url.pathExtension == "ips" {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
            guard lastCheck > 0, modified > lastCheck, var r = parseCrash(url) else { continue }
            if let pid = r.pid, pid == previousPID {
                matchedPrevious = true
                r.record.activity = previous?["activity"] as? String ?? ""
            } else {
                r.record.activity = "a test or another copy of the app (process \(r.pid.map(String.init) ?? "?"))"
            }
            records.append(r.record)
        }
        // Left running.json behind with no crash report: froze and was closed, or was killed —
        // unless that copy of the app is still running (a test launched beside it).
        let stillRunning = previousPID.map { pid -> Bool in
            pid != Int(ProcessInfo.processInfo.processIdentifier) && kill(pid_t(pid), 0) == 0
                && NSRunningApplication(processIdentifier: pid_t(pid))?.bundleIdentifier == Bundle.main.bundleIdentifier
        } ?? false
        if let previous = previous, !matchedPrevious, !stillRunning {
            let frozen = previous["frozenSince"] != nil
            let when = (previous["updated"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
            records.append(CrashRecord(kind: frozen ? "froze and was closed" : "quit unexpectedly",
                                       date: ISO8601DateFormatter().string(from: when), version: previous["version"] as? String ?? "",
                                       activity: previous["activity"] as? String ?? "",
                                       reason: frozen ? "it stopped responding and was force-quit" : "no crash report: force-quit, killed or the Mac shut down",
                                       frames: previous["freezeFrames"] as? [String] ?? [], file: nil))
        }
        return records
    }

    /// The reason and the crashed thread's top frames from a macOS crash report (.ips).
    private func parseCrash(_ url: URL) -> (record: CrashRecord, pid: Int?)? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let parts = text.split(separator: "\n", maxSplits: 1).map(String.init)
        guard parts.count == 2, let body = try? JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: Any] else { return nil }
        let header = (try? JSONSerialization.jsonObject(with: Data(parts[0].utf8)) as? [String: Any]) ?? [:]
        var reason: [String] = []
        if let e = body["exception"] as? [String: Any] { reason.append([e["type"], e["signal"]].compactMap { $0 as? String }.joined(separator: " ")) }
        if let asi = body["asi"] as? [String: [String]] { reason += asi.values.flatMap { $0 } }
        if let t = body["termination"] as? [String: Any], let rs = t["reasons"] as? [String] { reason += rs }
        var frames: [String] = []
        if let images = body["usedImages"] as? [[String: Any]], let threads = body["threads"] as? [[String: Any]] {
            let index = body["faultingThread"] as? Int ?? 0
            if threads.indices.contains(index), let fs = threads[index]["frames"] as? [[String: Any]] {
                frames = fs.prefix(14).map { f in
                    let image = (f["imageIndex"] as? Int).flatMap { images.indices.contains($0) ? images[$0]["name"] as? String : nil } ?? "?"
                    return image + " " + (f["symbol"] as? String ?? "")
                }
            }
        }
        let record = CrashRecord(kind: "crash", date: header["timestamp"] as? String ?? "", version: header["app_version"] as? String ?? "",
                                 activity: "", reason: reason.filter { !$0.isEmpty }.joined(separator: "; "), frames: frames, file: url.lastPathComponent)
        return (record, body["pid"] as? Int)
    }

    private func update(_ id: UUID, frames: [String], file: String?) {
        var all = (try? Data(contentsOf: reportsURL)).flatMap { try? JSONDecoder().decode([CrashRecord].self, from: $0) } ?? []
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        all[i].frames = frames
        all[i].file = file
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: reportsURL, options: .atomic) }
    }

    private func save(_ new: [CrashRecord]) {
        var all = (try? Data(contentsOf: reportsURL)).flatMap { try? JSONDecoder().decode([CrashRecord].self, from: $0) } ?? []
        all = Array((all + new).suffix(100))
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: reportsURL, options: .atomic) }
    }
}

/// The line at the top of the window after a crash or freeze.
struct CrashBanner: View {
    @ObservedObject var m: Studio
    var body: some View {
        if let notice = m.crashNotice {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                Text(notice).font(.system(size: 11)).lineLimit(1).help(notice)
                Spacer()
                Text("Report shared").font(.caption).foregroundColor(.secondary)
                Button("Dismiss") { m.crashNotice = nil }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(NSColor.windowBackgroundColor).opacity(0.97)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.6)))
            .padding(10)
        }
    }
}
