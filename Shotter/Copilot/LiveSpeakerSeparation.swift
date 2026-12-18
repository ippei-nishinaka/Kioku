import AVFoundation
import Foundation

/// 収録中に、相手の声を話者ごとに分けるための部品。
///
/// 話者分離の補助ツールは「できあがった音声ファイルを丸ごと解析する」作りなので、収録中は
/// 相手の音声を時間軸のとおりにためておき、定期的に直近の部分を渡して、結果を話者の区間として受け取る。

/// ある話者が話していた区間。`key` は収録の間ずっと同じ人に同じ値（"speaker-1" など）。
struct LiveSpan: Equatable {
    var key: String
    var start: Double
    var end: Double
}

enum LiveSpeakerSeparation {

    /// 話者分離の結果を、これまでの区間につなげる。
    ///
    /// 補助ツールには、これまでに分かった話者の声紋を渡してあるので、結果の名前は
    /// 分かっている話者ならその `key`（"speaker-2" など）、新しい話者なら "N1", "N2"…で返ってくる。
    /// 新しい話者には、最初に話した順に新しい番号を振る。
    /// - Parameters:
    ///   - offset: 渡した音声の先頭が、収録の何秒目にあたるか。
    ///   - nextIndex: 新しい話者に振る番号。
    /// - Returns: つなげた区間と、補助ツールの名前から `key` への対応。
    static func merge(
        previous: [LiveSpan],
        output: DiarizationOutput,
        offset: Double,
        nextIndex: inout Int
    ) -> (spans: [LiveSpan], keyForLabel: [String: String]) {
        let fresh = output.segments
            .map { (label: $0.speaker, start: $0.start + offset, end: $0.end + offset) }
            .sorted { $0.start < $1.start }

        var keyForLabel: [String: String] = [:]
        for segment in fresh where keyForLabel[segment.label] == nil {
            if segment.label.hasPrefix("speaker-") {
                keyForLabel[segment.label] = segment.label
            } else {
                keyForLabel[segment.label] = "speaker-\(nextIndex)"
                nextIndex += 1
            }
        }

        // 解析した範囲より前の区間は残す。範囲の中でも、新しい結果が話者を見つけなかった時間は、前の区間を残す
        // （解析のたびに結果が変わっても、いったん分かった話者が消えてしまわないように）。
        var covered: [(start: Double, end: Double)] = []
        for segment in fresh {
            if let last = covered.last, segment.start <= last.end {
                covered[covered.count - 1].end = max(last.end, segment.end)
            } else {
                covered.append((segment.start, segment.end))
            }
        }
        var spans: [LiveSpan] = []
        for old in previous {
            spans += subtract(covered, from: (old.start, old.end))
                .filter { $0.end - $0.start >= 0.3 }
                .map { LiveSpan(key: old.key, start: $0.start, end: $0.end) }
        }
        spans += fresh.map { LiveSpan(key: keyForLabel[$0.label]!, start: $0.start, end: $0.end) }
        return (spans.sorted { $0.start < $1.start }, keyForLabel)
    }

    /// `piece` から、`covers`（並んだ区間）に重なる部分を除いた残り。
    private static func subtract(
        _ covers: [(start: Double, end: Double)],
        from piece: (start: Double, end: Double)
    ) -> [(start: Double, end: Double)] {
        var pieces = [piece]
        for cover in covers {
            pieces = pieces.flatMap { piece -> [(start: Double, end: Double)] in
                guard cover.start < piece.end, cover.end > piece.start else { return [piece] }
                var rest: [(start: Double, end: Double)] = []
                if piece.start < cover.start { rest.append((piece.start, cover.start)) }
                if cover.end < piece.end { rest.append((cover.end, piece.end)) }
                return rest
            }
        }
        return pieces
    }

    /// 時間がいちばん重なる話者。重なりがなければ、いちばん近い区間の話者。区間がなければ nil。
    static func speaker(start: Double, end: Double, in spans: [LiveSpan]) -> String? {
        guard !spans.isEmpty else { return nil }
        var overlaps: [String: Double] = [:]
        for span in spans {
            let overlap = min(end, span.end) - max(start, span.start)
            if overlap > 0 { overlaps[span.key, default: 0] += overlap }
        }
        if let best = overlaps.max(by: { $0.value < $1.value }) { return best.key }

        let middle = (start + end) / 2
        return spans.min { distance(middle, to: $0) < distance(middle, to: $1) }?.key
    }

    private static func distance(_ time: Double, to span: LiveSpan) -> Double {
        time < span.start ? span.start - time : max(0, time - span.end)
    }

    /// "speaker-3" → 3。
    static func number(of key: String) -> Int {
        Int(key.split(separator: "-").last ?? "") ?? 0
    }
}

/// 相手の音声を、収録の時間軸のとおりに（音が届かなかった間は無音で埋めて）ためておく。
/// 16bit のモノラルで一時ファイルに書き足し、解析のときに直近の部分だけを WAV にして渡す。
final class LiveAudioArchive: @unchecked Sendable {

    private let lock = NSLock()
    private let url: URL
    private var handle: FileHandle?
    private var sampleRate: Double = 0
    private var written = 0

    init() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("Shotter-LiveAudio-\(UUID().uuidString).pcm")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
    }

    deinit { discard() }

    /// ためた音声の長さ（秒）。
    var duration: Double {
        lock.lock(); defer { lock.unlock() }
        return sampleRate > 0 ? Double(written) / sampleRate : 0
    }

    /// - Parameter seconds: この音が、収録の何秒目から始まるか。
    func append(_ buffer: AVAudioPCMBuffer, atSeconds seconds: Double) {
        let frames = Int(buffer.frameLength)
        guard frames > 0, seconds.isFinite else { return }

        var data = Data(count: frames * 2)
        if let channels = buffer.int16ChannelData {
            data.withUnsafeMutableBytes { raw in
                raw.baseAddress!.copyMemory(from: channels[0], byteCount: frames * 2)
            }
        } else if let channels = buffer.floatChannelData {
            data.withUnsafeMutableBytes { raw in
                let samples = raw.bindMemory(to: Int16.self)
                for index in 0..<frames {
                    samples[index] = Int16(max(-1, min(1, channels[0][index])) * 32_767)
                }
            }
        } else {
            return
        }

        lock.lock(); defer { lock.unlock() }
        guard let handle else { return }
        if sampleRate == 0 { sampleRate = buffer.format.sampleRate }
        let index = Int((seconds * sampleRate).rounded())
        // 音が届かなかった間（無音）は、0 で埋めて時間をそろえる。重なったときは、そのまま続きに書く。
        let gap = min(index - written, Int(sampleRate * 3_600))
        if gap > 0 {
            try? handle.write(contentsOf: Data(count: gap * 2))
            written += gap
        }
        try? handle.write(contentsOf: data)
        written += frames
    }

    /// 直近の `lastSeconds` 秒を WAV にして `directory` に書く。
    /// - Returns: そのファイルと、その先頭が収録の何秒目にあたるか。
    func snapshotWAV(lastSeconds: Double, into directory: URL) -> (url: URL, offset: Double)? {
        lock.lock()
        let rate = sampleRate
        let total = written
        lock.unlock()
        guard rate > 0, total > Int(rate * 3) else { return nil }

        let start = max(0, total - Int(rate * lastSeconds))
        guard let reader = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? reader.close() }
        try? reader.seek(toOffset: UInt64(start * 2))
        guard let pcm = try? reader.read(upToCount: (total - start) * 2), !pcm.isEmpty else { return nil }

        let wav = AudioTrackExtractor.header(dataSize: UInt32(pcm.count), sampleRate: rate) + pcm

        let wavURL = directory.appendingPathComponent("live-remote.wav")
        guard (try? wav.write(to: wavURL)) != nil else { return nil }
        return (wavURL, Double(start) / rate)
    }

    func discard() {
        lock.lock(); defer { lock.unlock() }
        try? handle?.close()
        handle = nil
        try? FileManager.default.removeItem(at: url)
    }
}
