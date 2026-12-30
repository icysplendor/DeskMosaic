import Foundation

// Only recorded frames can enter this unlinked temporary file. All other frames
// remain in the rolling memory buffer. Positions use 16 kHz mono samples.
final class SessionAudio: @unchecked Sendable {
    static let shared = SessionAudio()
    private struct Block {
        let start: Int
        let count: Int
        let samples: Data?
        let offset: UInt64?
        var end: Int { start + count }
    }
    private let lock = NSLock()
    private var tracks: [String: [Block]] = [:]
    private var spool: FileHandle?
    private var origin = 0
    private var latest = 0
    private var recording = false
    private var enabled = true
    private var active = false
    private var minutes = 10
    private var session = UUID().uuidString
    private var outputs: [String] = []
    var key: String { lock.withLock { session } }

    func configure(_ enabled: Bool, _ minutes: Int) {
        lock.withLock {
            self.enabled = enabled
            self.minutes = minutes
            if !enabled { reset() }
        }
    }
    func begin(_ record: Bool) {
        lock.withLock {
            reset()
            recording = record
            active = true
            origin = 0
            outputs = []
        }
    }
    func setRecording(_ value: Bool) { lock.withLock { recording = value } }
    func setOutputs(_ names: [String]) { lock.withLock { outputs = names } }
    func stop() { lock.withLock { active = false } }
    func clear() { lock.withLock { reset() } }
    private func reset() {
        session = UUID().uuidString
        tracks.removeAll()
        latest = 0
        try? spool?.close()
        spool = nil
    }
    private func appendRecorded(_ data: Data) -> UInt64? {
        guard recording else { return nil }
        do {
            if spool == nil {
                guard let temp = tmpfile() else { return nil }
                let fd = dup(fileno(temp))
                fclose(temp)
                guard fd >= 0 else { return nil }
                spool = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            }
            guard let spool else { return nil }
            let offset = try spool.seekToEnd()
            try spool.write(contentsOf: data)
            return offset
        } catch { return nil }
    }
    func push(_ track: String, _ packet: Data) {
        let state = lock.withLock { (enabled && active, session, recording) }
        guard packet.count >= 16, state.0 else { return }
        let rate = packet.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
        guard rate >= 8000 else { return }
        let count = (packet.count - 12) / 4 * 16000 / rate
        guard count > 0 else { return }
        var pcm = Data(count: count * 2)
        pcm.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            let samples = bytes.bindMemory(to: Int16.self)
            packet.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                for i in 0..<count {
                    let from = i * rate / 16000
                    let to = max(from + 1, (i + 1) * rate / 16000)
                    var total: Float = 0
                    for j in from..<to { total += raw.loadUnaligned(fromByteOffset: 12 + j * 4, as: Float.self) }
                    let v = total / Float(to - from)
                    samples[i] = v.isFinite ? Int16(min(1, max(-1, v)) * 32767) : 0
                }
            }
        }
        lock.withLock {
            guard enabled, active, state.1 == session else { return }
            let now = Int(ProcessInfo.processInfo.systemUptime * 1000)
            if origin == 0 { origin = now - count / 16 }
            let cursor = tracks[track]?.last?.end ?? 0
            var start = max(cursor, (now - origin) * 16 - count)
            if start - cursor < 1280 { start = cursor }
            let offset = state.2 ? appendRecorded(pcm) : nil
            tracks[track, default: []].append(Block(start: start, count: count, samples: offset == nil ? pcm : nil, offset: offset))
            latest = max(latest, start + count)
            if tracks[track, default: []].count % 64 == 0 { trim(track) }
        }
    }
    private func trim(_ name: String) {
        let floor = latest - minutes * 960000
        tracks[name]?.removeAll { $0.samples != nil && $0.end <= floor }
    }
    func status() -> [String: Any] {
        lock.withLock {
            var ranges: [String: [[Int]]] = [:]
            for name in Array(tracks.keys) {
                trim(name)
                var spans: [[Int]] = []
                for b in tracks[name] ?? [] {
                    if spans.last?.last == b.start / 16 { spans[spans.count - 1][1] = b.end / 16 }
                    else { spans.append([(b.start + 15) / 16, b.end / 16]) }
                }
                ranges[name] = spans
            }
            return ["session": session, "duration_ms": latest / 16, "outputs": outputs, "ranges": ranges, "mix": "union of system and mic"]
        }
    }
    func clip(_ args: [String: Any]) -> Data? {
        guard let a = args["start_ms"] as? Int, let b = args["end_ms"] as? Int,
              a >= 0, b > a, b < Int.max / 16, b - a <= 60000, let name = args["track"] as? String else { return nil }
        let start = a * 16, end = b * 16
        var sums = [Int](repeating: 0, count: end - start)
        var counts = [Int](repeating: 0, count: sums.count)
        lock.lock()
        guard args["session"] as? String == session else { lock.unlock(); return nil }
        for track in name == "mix" ? ["mic", "system"] : [name] {
            trim(track)
            for block in tracks[track] ?? [] {
                let left = max(start, block.start), right = min(end, block.end)
                guard right > left else { continue }
                var data = block.samples
                if let offset = block.offset, let spool {
                    do {
                        try spool.seek(toOffset: offset)
                        data = try spool.read(upToCount: block.count * 2)
                    } catch { continue }
                }
                guard let data, data.count == block.count * 2 else { continue }
                data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    for i in left..<right {
                        sums[i-start] += Int(raw.loadUnaligned(fromByteOffset: (i-block.start)*2, as: Int16.self))
                        counts[i-start] += 1
                    }
                }
            }
        }
        lock.unlock()
        guard !counts.contains(0) else { return nil }
        let size = UInt32(sums.count * 2)
        let header: [UInt32] = [0x46464952, size+36, 0x45564157, 0x20746d66, 16, 65537, 16000, 32000, 1048578, 0x61746164, size]
        var result = header.withUnsafeBytes { Data($0) }
        let pcm = sums.indices.map { Int16(sums[$0] / counts[$0]) }
        pcm.withUnsafeBytes { result.append(contentsOf: $0) }
        return result
    }
}
