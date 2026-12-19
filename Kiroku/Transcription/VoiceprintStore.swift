import AVFoundation
import Foundation

/// 名前をつけた話者の声紋。次の会議から、声が一致した話者に自動でその名前をつける。
struct Voiceprint: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    /// 登録した声紋の平均（長さ 1 にそろえたもの）。
    var embedding: [Float]
    /// 平均に使った回数。
    var sampleCount: Int
    var updatedAt: Date
    /// サンプルの声（数秒）を切り出した動画のパス。動画が消えてもサンプルは残る。
    var sampleSourcePath: String?
    /// サンプルを切り出した会議の日時。
    var sampleDate: Date?
    /// サンプルの長さ（秒）。
    var sampleDuration: Double?
}

/// 声紋の保存先（~/Library/Application Support/Kiroku/Voiceprints.json）。Mac の外には出さない。
/// サンプルの声は同じフォルダの VoiceSamples/<ID>.m4a に置く。
@MainActor
final class VoiceprintStore: ObservableObject {

    static let shared = VoiceprintStore()

    /// これ以上似ていれば同じ人とみなす（コサイン類似度）。
    /// WeSpeaker の声紋は、同じ人でおおむね 0.7 以上、別の人で 0.3 以下になる。
    static let matchThreshold: Float = 0.6

    @Published private(set) var voiceprints: [Voiceprint] = []

    private let fileURL: URL
    private let samplesDirectory: URL

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kiroku", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        fileURL = support.appendingPathComponent("Voiceprints.json")
        samplesDirectory = support.appendingPathComponent("VoiceSamples", isDirectory: true)
        if let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode([Voiceprint].self, from: data) {
            voiceprints = stored
        }
    }

    /// いちばん似ている登録済みの声紋（しきい値以上のときだけ）。
    func bestMatch(for embedding: [Float], excluding excluded: Set<UUID> = []) -> (Voiceprint, Float)? {
        let normalized = Self.normalized(embedding)
        let scored = voiceprints
            .filter { !excluded.contains($0.id) }
            .map { ($0, Self.dot(normalized, $0.embedding)) }
        guard let best = scored.max(by: { $0.1 < $1.1 }), best.1 >= Self.matchThreshold else { return nil }
        return best
    }

    /// 名前をつけた話者の声紋を登録する。すでにある声紋なら、名前を変えて声紋を平均に足し込む。
    @discardableResult
    func register(name: String, embedding: [Float], existingID: UUID?) -> UUID {
        let normalized = Self.normalized(embedding)
        if let existingID, let index = voiceprints.firstIndex(where: { $0.id == existingID }) {
            var voiceprint = voiceprints[index]
            let count = Float(voiceprint.sampleCount)
            let merged = zip(voiceprint.embedding, normalized).map { ($0 * count + $1) / (count + 1) }
            voiceprint.embedding = Self.normalized(merged)
            voiceprint.sampleCount += 1
            voiceprint.name = name
            voiceprint.updatedAt = Date()
            voiceprints[index] = voiceprint
            save()
            return voiceprint.id
        }

        // 同じ名前の声紋があればそこへ足し込む（別の会議で同じ人に名前をつけ直した場合）。
        if let sameName = voiceprints.first(where: { $0.name == name }) {
            return register(name: name, embedding: embedding, existingID: sameName.id)
        }

        let voiceprint = Voiceprint(id: UUID(), name: name, embedding: normalized, sampleCount: 1, updatedAt: Date())
        voiceprints.append(voiceprint)
        save()
        return voiceprint.id
    }

    /// 名前を変える。この声紋がついた過去の文字起こしの話者名も変える。
    func rename(_ id: UUID, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = voiceprints.firstIndex(where: { $0.id == id }) else { return }
        voiceprints[index].name = name
        voiceprints[index].updatedAt = Date()
        save()
        updateTranscripts(replacing: [id], with: id, name: name)
    }

    /// 同じ人の声紋を 1 つにまとめる（`source` を `target` に足し込んで消す）。
    func merge(_ source: UUID, into target: UUID) {
        guard source != target,
              let sourceIndex = voiceprints.firstIndex(where: { $0.id == source }),
              let targetIndex = voiceprints.firstIndex(where: { $0.id == target })
        else { return }
        let from = voiceprints[sourceIndex]
        var into = voiceprints[targetIndex]
        let a = Float(into.sampleCount), b = Float(from.sampleCount)
        into.embedding = Self.normalized(zip(into.embedding, from.embedding).map { ($0 * a + $1 * b) / (a + b) })
        into.sampleCount += from.sampleCount
        into.updatedAt = Date()
        // サンプルが無ければ、まとめる側のものを引き継ぐ。
        if sampleURL(for: into.id) == nil, let fromSample = sampleURL(for: from.id) {
            try? FileManager.default.moveItem(at: fromSample, to: sampleFileURL(for: into.id))
            into.sampleSourcePath = from.sampleSourcePath
            into.sampleDate = from.sampleDate
            into.sampleDuration = from.sampleDuration
        }
        voiceprints[targetIndex] = into
        removeSample(for: source)
        voiceprints.removeAll { $0.id == source }
        save()
        updateTranscripts(replacing: [source, target], with: target, name: into.name)
    }

    func remove(_ id: UUID) {
        voiceprints.removeAll { $0.id == id }
        removeSample(for: id)
        save()
        updateTranscripts(replacing: [id], with: nil, name: nil)
    }

    /// 声紋どうしの似ている度合い（同じ人を別の名前で登録していないかの目安）。
    func similarity(_ a: Voiceprint, _ b: Voiceprint) -> Float {
        Self.dot(a.embedding, b.embedding)
    }

    // MARK: - サンプルの声

    private func sampleFileURL(for id: UUID) -> URL {
        samplesDirectory.appendingPathComponent("\(id.uuidString).m4a")
    }

    /// サンプルの声のファイル（あれば）。
    func sampleURL(for id: UUID) -> URL? {
        let url = sampleFileURL(for: id)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func removeSample(for id: UUID) {
        try? FileManager.default.removeItem(at: sampleFileURL(for: id))
    }

    /// 文字起こしの話者の声から、サンプル（5 秒ほど）を切り出して声紋に付ける。
    /// - Parameter replacing: false ならサンプルがすでにあるときは何もしない。
    func attachSample(to id: UUID, from videoURL: URL, transcript: Transcript, speakerKey: String, replacing: Bool = false) async {
        guard replacing || sampleURL(for: id) == nil,
              let range = VoiceSampleClipper.bestRange(for: speakerKey, in: transcript)
        else { return }
        try? FileManager.default.createDirectory(at: samplesDirectory, withIntermediateDirectories: true)
        // 書き出しに失敗しても前のサンプルが残るように、別の名前で書き出してから置き換える。
        let destination = sampleFileURL(for: id)
        let temporary = samplesDirectory.appendingPathComponent("\(id.uuidString).new.m4a")
        do {
            try await VoiceSampleClipper.export(from: videoURL, range: range, to: temporary)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return
        }
        guard let index = voiceprints.firstIndex(where: { $0.id == id }) else {
            removeSample(for: id)
            return
        }
        voiceprints[index].sampleSourcePath = videoURL.path
        voiceprints[index].sampleDate = HistoryStore.shared.items.first { $0.url.standardizedFileURL == videoURL.standardizedFileURL }?.date
            ?? (try? videoURL.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        voiceprints[index].sampleDuration = range.upperBound - range.lowerBound
        save()
    }

    /// サンプルの選び方を変えたら上げる。前の選び方で切り出したサンプルは、`fillMissingSamples()` で 1 度だけ切り出し直す。
    /// 2: 他の人の声が混ざらない区間を選ぶようにした（それまでは混ざることがあった）。
    private static let sampleVersion = 2
    private static let sampleVersionKey = "voiceSampleVersion"

    /// サンプルの無い声紋に、履歴の文字起こしからサンプルを付ける（サンプルの仕組みができる前に登録したもの）。
    /// 前の選び方で切り出したサンプルは、同じ会議から切り出し直す。
    func fillMissingSamples() async {
        let outdated = UserDefaults.standard.integer(forKey: Self.sampleVersionKey) < Self.sampleVersion
        let missing = voiceprints.filter { sampleURL(for: $0.id) == nil }
        guard outdated || !missing.isEmpty else { return }
        HistoryStore.shared.reload()

        if outdated {
            // 先に印をつける（窓を続けて開いても 2 度は走らせない）。
            UserDefaults.standard.set(Self.sampleVersion, forKey: Self.sampleVersionKey)
            for voiceprint in voiceprints where sampleURL(for: voiceprint.id) != nil {
                guard let path = voiceprint.sampleSourcePath else { continue }
                let videoURL = URL(fileURLWithPath: path)
                guard let transcript = HistoryStore.shared.loadTranscript(for: videoURL),
                      let speaker = transcript.speakers.first(where: { $0.voiceprintID == voiceprint.id })
                else { continue }
                // 混ざらない区間が見つからなければ、前のサンプルを残す。
                await attachSample(to: voiceprint.id, from: videoURL, transcript: transcript, speakerKey: speaker.key, replacing: true)
            }
        }

        let videos = HistoryStore.shared.transcribedVideos
        for voiceprint in missing {
            for video in videos {
                guard let transcript = HistoryStore.shared.loadTranscript(for: video.url),
                      let speaker = transcript.speakers.first(where: { $0.voiceprintID == voiceprint.id })
                else { continue }
                await attachSample(to: voiceprint.id, from: video.url, transcript: transcript, speakerKey: speaker.key)
                if sampleURL(for: voiceprint.id) != nil { break }
            }
        }
    }

    /// 履歴で動画の名前を変えたとき、サンプルの出どころを付け替える。
    func videoDidMove(from oldURL: URL, to newURL: URL) {
        var changed = false
        for index in voiceprints.indices where voiceprints[index].sampleSourcePath == oldURL.path {
            voiceprints[index].sampleSourcePath = newURL.path
            changed = true
        }
        if changed { save() }
    }

    // MARK: - 保存

    /// 過去の文字起こしで `ids` の声紋がついた話者を、`newID`・`name` に付け替える（nil なら声紋の印だけ外す）。
    private func updateTranscripts(replacing ids: Set<UUID>, with newID: UUID?, name: String?) {
        let history = HistoryStore.shared
        for video in history.transcribedVideos {
            guard var transcript = history.loadTranscript(for: video.url) else { continue }
            var changed = false
            for index in transcript.speakers.indices {
                guard let current = transcript.speakers[index].voiceprintID, ids.contains(current) else { continue }
                transcript.speakers[index].voiceprintID = newID
                if let name { transcript.speakers[index].name = name }
                changed = true
            }
            if changed {
                history.saveTranscript(transcript, for: video.url)
                TranscriptWindowController.reload(for: video.url)
            }
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(voiceprints) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    static func normalized(_ vector: [Float]) -> [Float] {
        let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard length > 0 else { return vector }
        return vector.map { $0 / length }
    }

    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
    }
}

/// 話者のサンプルの声を、動画から切り出す。
enum VoiceSampleClipper {

    /// サンプルの長さの上限（秒）。
    static let maximumLength = 6.0

    /// サンプルの長さの下限（秒）。これより短い区間しか無ければ、その会議からは切り出さない。
    static let minimumLength = 0.8

    /// 他の人の声から、これだけ（秒）離す。話者分離の境目は 0.1〜0.2 秒ほどずれることがある。
    static let otherSpeakerMargin = 0.3

    /// その話者だけが話している、いちばん長い区間（最大 6 秒）。
    ///
    /// その話者の発言（前後を少し広げ、切れ目が 0.6 秒未満ならひと続き）から、他の人の声の時間を前後に余裕を持たせて
    /// 取り除いた残りから選ぶ。他の人の声の時間には、文字起こしの区切りと、話者分離の結果の両方を使う
    /// （区切りは単語ごとに話者を決めるため、短い相づちや声の重なりが前の話者の区切りに含まれることがある）。
    /// サンプルは相手側のトラックから切り出すので、マイクの声（自分）は数えない。
    static func bestRange(for speakerKey: String, in transcript: Transcript) -> ClosedRange<Double>? {
        // 同じ声紋がついた話者は同じ人（話者分離が 1 人を 2 人に分けて、同じ名前をつけ直した場合）。
        let voiceprintID = transcript.speaker(for: speakerKey)?.voiceprintID
        func isSamePerson(_ key: String) -> Bool {
            key == speakerKey || (voiceprintID != nil && transcript.speaker(for: key)?.voiceprintID == voiceprintID)
        }
        func isOtherRemote(_ key: String) -> Bool {
            !isSamePerson(key) && transcript.speaker(for: key)?.isMe != true
        }

        // その話者の発言。
        var own: [ClosedRange<Double>] = []
        for segment in transcript.segments.sorted(by: { $0.start < $1.start }) where isSamePerson(segment.speakerKey) {
            let start = max(0, segment.start - 0.15)
            let end = max(start, segment.end + 0.2)
            if let last = own.last, start - last.upperBound < 0.6 {
                own[own.count - 1] = last.lowerBound...max(last.upperBound, end)
            } else {
                own.append(start...end)
            }
        }

        // 他の人の声。
        var others = transcript.segments
            .filter { isOtherRemote($0.speakerKey) }
            .map { ($0.start, $0.end) }
        others += (transcript.speakerSpans ?? [])
            .filter { isOtherRemote($0.speakerKey) }
            .map { ($0.start, $0.end) }
        let cuts = others.map { ($0.0 - otherSpeakerMargin)...max($0.0, $0.1) + otherSpeakerMargin }

        let clean = subtracting(cuts, from: own)
        guard let longest = clean.max(by: { ($0.upperBound - $0.lowerBound) < ($1.upperBound - $1.lowerBound) }),
              longest.upperBound - longest.lowerBound >= minimumLength
        else { return nil }
        return longest.lowerBound...min(longest.upperBound, longest.lowerBound + maximumLength)
    }

    /// `ranges` から `cuts` と重なる部分を取り除く。
    static func subtracting(_ cuts: [ClosedRange<Double>], from ranges: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        var pieces = ranges
        for cut in cuts {
            pieces = pieces.flatMap { piece -> [ClosedRange<Double>] in
                guard cut.upperBound > piece.lowerBound, cut.lowerBound < piece.upperBound else { return [piece] }
                var rest: [ClosedRange<Double>] = []
                if cut.lowerBound > piece.lowerBound { rest.append(piece.lowerBound...cut.lowerBound) }
                if cut.upperBound < piece.upperBound { rest.append(cut.upperBound...piece.upperBound) }
                return rest
            }
        }
        return pieces
    }

    /// 相手の声のトラック（Mac の音）から、範囲を m4a に書き出す。
    static func export(from videoURL: URL, range: ClosedRange<Double>, to destination: URL) async throws {
        let asset = AVURLAsset(url: videoURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        // Kiroku の収録は Mac の音 → マイクの順なので、先頭が相手の声。
        guard let track = tracks.first else { throw TranscriptionError.noAudio }

        let composition = AVMutableComposition()
        guard let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw TranscriptionError.noAudio
        }
        let timescale: CMTimeScale = 600
        let timeRange = CMTimeRange(
            start: CMTime(seconds: range.lowerBound, preferredTimescale: timescale),
            end: CMTime(seconds: range.upperBound, preferredTimescale: timescale)
        )
        try audio.insertTimeRange(timeRange, of: track, at: .zero)

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw TranscriptionError.noAudio
        }
        try? FileManager.default.removeItem(at: destination)
        session.outputURL = destination
        session.outputFileType = .m4a
        let box = ExportSessionBox(session: session)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            box.session.exportAsynchronously {
                if let error = box.session.error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}

/// 書き出しの完了ハンドラへ渡すための入れ物（完了後に読むだけなので競合しない）。
private final class ExportSessionBox: @unchecked Sendable {
    let session: AVAssetExportSession
    init(session: AVAssetExportSession) { self.session = session }
}
