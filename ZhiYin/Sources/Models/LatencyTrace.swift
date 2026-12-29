import Foundation

/// The clock starts at key-down, separately from the release-to-paste trace.
/// No speech content is recorded. An absent firstPreviewMS means no live text.
struct PreviewTiming {
    let engine: SpeechEngine
    let started: TimeInterval
    private(set) var firstPreviewMS: Double?

    init(engine: SpeechEngine, started: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.engine = engine
        self.started = started
    }

    mutating func receivedText(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard firstPreviewMS == nil else { return }
        firstPreviewMS = ((now - started) * 1000).rounded()
    }
}

/// Local metadata only. The ID joins client stages to server inference timings.
final class LatencyTrace {
    let id = UUID().uuidString
    private let mode: String
    private let preview: PreviewTiming
    private let started = ProcessInfo.processInfo.systemUptime
    private var previous: TimeInterval
    private var stages: [String: Double] = [:]
    private var finished = false
    private let lock = NSLock()
    private static let writer = DispatchQueue(label: "com.zhiyin.latency-log", qos: .utility)

    init(mode: String, preview: PreviewTiming) {
        self.preview = preview
        self.mode = mode
        previous = started
    }

    func mark(_ stage: String) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        let now = ProcessInfo.processInfo.systemUptime
        stages[stage + "_ms"] = ((now - previous) * 1_000_000).rounded() / 1_000
        previous = now
    }

    func finish(_ outcome: String) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        var metadata: [String: Any] = [
            "engine": preview.engine.rawValue,
            "timestamp": Date().timeIntervalSince1970, "request_id": id,
            "mode": mode, "outcome": outcome, "stages": stages,
            "total_ms": ((ProcessInfo.processInfo.systemUptime - started) * 1_000_000).rounded() / 1_000,
        ]
        metadata["first_preview_ms"] = preview.firstPreviewMS
        let row = metadata
        lock.unlock()
        Self.writer.async {
            // Logging is best-effort and never blocks text injection.
            let fm = FileManager.default
            let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".zhiyin/logs")
            let file = dir.appendingPathComponent("client-latency.jsonl")
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let size = (try? fm.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
                if size >= 1_048_576 {
                    for index in stride(from: 2, through: 1, by: -1) {
                        let target = dir.appendingPathComponent("client-latency.jsonl.\(index)")
                        let source = index == 1 ? file : dir.appendingPathComponent("client-latency.jsonl.1")
                        try? fm.removeItem(at: target)
                        if fm.fileExists(atPath: source.path) { try fm.moveItem(at: source, to: target) }
                    }
                }
                var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
                data.append(0x0A)
                if !fm.fileExists(atPath: file.path) { fm.createFile(atPath: file.path, contents: nil) }
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                print("LatencyTrace: unable to write timing log")
            }
        }
    }
}
