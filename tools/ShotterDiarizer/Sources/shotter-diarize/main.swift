import FluidAudio
import Foundation

// Shotter から呼ばれる話者分離の補助ツール。
//
//   shotter-diarize <音声ファイル> <結果の JSON> [--similarity <0〜1>] [--known <話者の声紋の JSON>] [--debug]
//
// 音声（形式は問わない。中で 16kHz モノラルに変換する）を解析し、
// 「いつ・誰が話したか」と話者ごとの声紋（埋め込みベクトル）を JSON に書く。
//
// 1. 「いつ・誰が」は Sortformer（NVIDIA、FluidAudio 経由）で決める。80 ミリ秒ごとに、最大 4 人の
//    だれが話しているかを直接推定するので、短いやり取りや相づちでも話者の切り替わりが出る。
//    以前の方式（pyannote の 10 秒の窓ごとに声紋をとってまとめる）は、窓の中を 1 人と見誤ると
//    声紋が何人もの声の混ざったものになり、テンポよく話す会話が丸ごと 1 人になってしまった（Issue #32）。
// 2. 声紋は、決まった区間ごとに WeSpeaker でとり直す。登録済みの声紋との照合や、収録中に
//    聞き分け直すときの「前と同じ人か」の判断に使う。
// 3. Sortformer が使えないとき（モデルを取得できないなど）は、以前の方式で分ける。
//
// 結果を stdout ではなくファイルに書くのは、ライブラリのログと混ざらないようにするため。
// 進み具合は stderr に「progress <済んだ数> <全体>」の形で出す。
// 初回はモデル（Sortformer 約 250MB、声紋 約 30MB）を Hugging Face からダウンロードし、
// ~/Library/Application Support/FluidAudio/Models に置く。以降は通信しない。

struct Output: Encodable {
    struct Segment: Encodable {
        let speaker: String
        let start: Double
        let end: Double
    }
    let segments: [Segment]
    let speakers: [String: [Float]]
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error \(message)\n".utf8))
    exit(1)
}

func report(_ line: String) {
    FileHandle.standardError.write(Data("\(line)\n".utf8))
}

// MARK: - 引数

var positional: [String] = []
/// 声紋のコサイン類似度がこれ以上なら同じ人とみなす。
/// 実際の収録では、同じ人で 0.8〜0.98、別の人で 0.1〜0.45 ほどだったが、
/// 似た声の人どうしでは 0.55 前後になることもある（Issue #32 の録画）。
var mergeSimilarity: Float = 0.55
/// 収録中に聞き分け直すとき、すでに分かっている話者（名前 → 声紋）。
/// 聞き分けを毎回やり直すと、結果が少し変わっただけで別々だった人が 1 人に混ざってしまう。
/// そこで、この声紋に近い話者はその名前で返し、残りだけを新しい話者（N1, N2…）にする。
var knownSpeakers: [String: [Float]] = [:]
/// 調べるための詳しい出力を stderr に出す。
var debug = false
var rest = CommandLine.arguments.dropFirst()
while let argument = rest.popFirst() {
    if argument == "--similarity", let value = rest.popFirst().flatMap(Float.init) {
        mergeSimilarity = value
    } else if argument == "--known", let path = rest.popFirst() {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let decoded = try? JSONDecoder().decode([String: [Float]].self, from: data) {
            knownSpeakers = decoded
        }
    } else if argument == "--debug" {
        debug = true
    } else {
        positional.append(argument)
    }
}
guard positional.count == 2 else {
    fail("usage: shotter-diarize <audio> <output.json> [--similarity <0-1>] [--known <speakers.json>] [--debug]")
}
let inputURL = URL(fileURLWithPath: positional[0])
let outputURL = URL(fileURLWithPath: positional[1])

func log(_ message: @autoclosure () -> String) {
    if debug { report("debug \(message())") }
}

// MARK: - 声紋の計算

func normalized(_ vector: [Float]) -> [Float] {
    let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
    return length > 0 ? vector.map { $0 / length } : vector
}

func dot(_ a: [Float], _ b: [Float]) -> Float {
    var sum: Float = 0
    for index in 0..<min(a.count, b.count) { sum += a[index] * b[index] }
    return sum
}

func isUsable(_ vector: [Float]) -> Bool {
    !vector.isEmpty && !vector.contains(where: { $0.isNaN || $0.isInfinite })
}

/// 重みつきの平均（長さ 1 にそろえる）。
func centroid(_ vectors: [(vector: [Float], weight: Double)]) -> [Float]? {
    guard let first = vectors.first else { return nil }
    var sum = [Float](repeating: 0, count: first.vector.count)
    for (vector, weight) in vectors {
        for index in sum.indices where index < vector.count { sum[index] += vector[index] * Float(weight) }
    }
    return normalized(sum)
}

/// 新しい話者の声紋を、分かっている話者に対応づける（1 人に 1 人。似ている順に決める）。
/// - Returns: 新しい話者の番号 → 分かっている話者の名前。
func matchKnown(_ centroids: [Int: [Float]]) -> [Int: String] {
    var pairs: [(speaker: Int, name: String, score: Float)] = []
    for (speaker, vector) in centroids {
        for (name, known) in knownSpeakers where isUsable(known) {
            let score = dot(vector, normalized(known))
            log("known \(speaker) ~ \(name): \(score)")
            if score >= mergeSimilarity { pairs.append((speaker, name, score)) }
        }
    }
    var result: [Int: String] = [:]
    for pair in pairs.sorted(by: { $0.score > $1.score })
    where result[pair.speaker] == nil && !result.values.contains(pair.name) {
        result[pair.speaker] = pair.name
    }
    return result
}

// MARK: - Sortformer による話者分離

/// Sortformer の 1 区間（ある時刻に、ある枠の話者が話していた）と、その声紋。
struct Turn {
    var slot: Int
    var start: Double
    var end: Double
    /// 区間全体の声紋。区間ごとに話者を確かめ直すのに使う。
    var voiceprint: [Float]? = nil
    /// 区間を 6 秒以下に切り分けてとった声紋と、その長さ。話者ごとの声紋（重心）を作るのに使う。
    var pieces: [(vector: [Float], seconds: Double)] = []
    var duration: Double { end - start }
}

/// フレームごとの確率から、重ならない話者の区間を作る。
///
/// 同時に話している時刻は、確率のいちばん高い人にする（文字起こしの単語は 1 人にしか割り当てられないため）。
/// ごく短い区間（0.24 秒未満）は、直前の人の続きとみなすか、捨てる。同じ人の 0.4 秒未満の間はつなぐ。
func turns(predictions: [Float], speakers: Int, frameDuration: Double) -> [Turn] {
    let frames = predictions.count / speakers
    var labels = [Int](repeating: -1, count: frames)
    for frame in 0..<frames {
        let row = predictions[(frame * speakers)..<((frame + 1) * speakers)]
        if let best = row.indices.max(by: { row[$0] < row[$1] }), row[best] >= 0.5 {
            labels[frame] = best - frame * speakers
        }
    }

    var runs: [Turn] = []
    var frame = 0
    while frame < frames {
        var end = frame
        while end < frames, labels[end] == labels[frame] { end += 1 }
        if labels[frame] >= 0 {
            runs.append(Turn(slot: labels[frame], start: Double(frame) * frameDuration, end: Double(end) * frameDuration))
        }
        frame = end
    }

    var result: [Turn] = []
    for run in runs {
        if let last = result.last, last.slot == run.slot, run.start - last.end < 0.4 {
            result[result.count - 1].end = run.end
        } else if run.duration < 0.24 {
            if let last = result.last, run.start - last.end < 0.01 {
                result[result.count - 1].end = run.end
            }
        } else {
            result.append(run)
        }
    }
    return result
}

/// 1. Sortformer で「いつ・どの枠の人が」話したかを決める。
func sortformerTurns(samples: [Float]) async throws -> [Turn] {
    // 文脈の長いモデル。一度に約 27 秒ずつ処理するので、ファイル全体をまとめて解析するなら速く
    // （10 分の音声で約 4 秒。0.5 秒ずつ処理する balancedV2_1 は約 65 秒）、話者の聞き分けも同じかそれ以上。
    // メモリが 8GB 未満の Mac では、FluidAudio が CPU だけで動かす（遅くなるが動く）。
    let config = SortformerConfig.highContextV2_1
    let models = try await SortformerModels.loadFromHuggingFace(config: config)
    let diarizer = SortformerDiarizer(config: config, timelineConfig: .sortformerDefault)
    diarizer.initialize(models: models)

    report("status analyzing")
    let timeline = try diarizer.processComplete(samples) { processed, total, _ in
        // 声紋をとる分を残して、全体の 9 割までを Sortformer にあてる。
        report("progress \(processed * 9) \(max(total, 1) * 10)")
    }
    // Sortformer の区間は、実際の声より 2 フレーム（0.16 秒）ほど遅れて出る。そのままだと文字起こしの
    // 単語に割り当てたとき「発 / 注してる」のように語の頭が前の人に残るので、その分だけ前へずらす
    // （Issue #32 の録画で 0〜0.32 秒を比べ、語の切れ目といちばん合った値）。
    let frameDuration = Double(config.frameDurationSeconds)
    let latency = 2 * frameDuration
    var found = turns(
        predictions: timeline.finalizedPredictions + timeline.tentativePredictions,
        speakers: config.numSpeakers,
        frameDuration: frameDuration
    ).map { Turn(slot: $0.slot, start: max(0, $0.start - latency), end: max(0, $0.end - latency)) }

    // 収録全体で 1 秒も話していない枠は、たいてい同じ人が一瞬だけ別の枠に出たもの。
    // すぐ後ろ（なければすぐ前）に続けて話している人の区間にする。
    var speech: [Int: Double] = [:]
    for turn in found { speech[turn.slot, default: 0] += turn.duration }
    for index in found.indices where speech[found[index].slot]! < 1.0 {
        let next = index + 1 < found.count ? found[index + 1] : nil
        let previous = index > 0 ? found[index - 1] : nil
        if let next, speech[next.slot]! >= 1.0, next.start - found[index].end < 0.3 {
            found[index].slot = next.slot
        } else if let previous, speech[previous.slot]! >= 1.0, found[index].start - previous.end < 0.3 {
            found[index].slot = previous.slot
        }
    }
    return found
}

/// 2. 区間ごとの声紋を WeSpeaker でとる。
/// 1 秒以上の区間は 6 秒以下に切り分けた声紋もとる（境目の 0.1 秒は、前後の人の声が混ざりやすいので除く）。
func attachVoiceprints(to turns: inout [Turn], samples: [Float]) async throws {
    var pieces: [(turn: Int, span: Range<TimeInterval>)] = []
    for (index, turn) in turns.enumerated() where turn.duration >= 1.0 {
        let start = turn.start + 0.1
        let end = turn.end - 0.1
        let count = Int(((end - start) / 6).rounded(.up))
        for piece in 0..<count {
            let pieceStart = start + (end - start) * Double(piece) / Double(count)
            let pieceEnd = start + (end - start) * Double(piece + 1) / Double(count)
            pieces.append((index, pieceStart..<pieceEnd))
        }
    }
    guard !pieces.isEmpty else { return }

    var config = OfflineDiarizerConfig.default
    config.exposeChunkEmbeddings = false
    let manager = OfflineDiarizerManager(config: config)
    try await manager.prepareModels()
    let embeddings = try await manager.embedSpans(
        audioSource: ArrayAudioSampleSource(samples: samples),
        spans: pieces.map(\.span) + turns.map { $0.start..<$0.end }
    )
    let vectors = embeddings.map { isUsable($0) ? normalized($0) : nil }
    for (piece, vector) in zip(pieces, vectors) {
        guard let vector else { continue }
        turns[piece.turn].pieces.append((vector, piece.span.upperBound - piece.span.lowerBound))
    }
    for (index, vector) in vectors.dropFirst(pieces.count).enumerated() {
        turns[index].voiceprint = vector
    }
}

/// 枠ごとの声紋（切り分けた声紋の、長さで重みをつけた平均）。
func slotCentroids(of turns: [Turn]) -> [Int: [Float]] {
    var vectors: [Int: [(vector: [Float], weight: Double)]] = [:]
    for turn in turns {
        vectors[turn.slot, default: []] += turn.pieces.map { ($0.vector, $0.seconds) }
    }
    return vectors.compactMapValues { centroid($0) }
}

/// 3. Sortformer は、似た声の人どうしを 1〜2 秒ごとに取り違えることがある（1 人の発言が途中で別の人になる）。
/// そこで、区間ごとの声紋で話者を確かめ直す。
func recheckSpeakers(_ turns: inout [Turn]) {
    var centroids = slotCentroids(of: turns)
    guard !centroids.isEmpty else { return }
    func score(_ turn: Turn, _ slot: Int) -> Float {
        guard let voiceprint = turn.voiceprint, let centroid = centroids[slot] else { return 0 }
        return dot(voiceprint, centroid)
    }

    // 0.8 秒以上の区間は、声紋がはっきり近い（0.05 以上の差）別の話者がいれば、その人にする。
    // （どの話者にも似ていない区間を新しい話者にするのは、笑い声などで人が増えてしまうのでしない）
    for index in turns.indices where turns[index].duration >= 0.8 {
        guard let best = centroids.keys.max(by: { score(turns[index], $0) < score(turns[index], $1) }) else { continue }
        if best != turns[index].slot, score(turns[index], best) - score(turns[index], turns[index].slot) >= 0.05 {
            turns[index].slot = best
        }
    }
    centroids = slotCentroids(of: turns)

    // 同じ人に挟まれた 0.8 秒未満の区間は、その区間の声紋がはっきり別の人（0.3 以上で、挟んでいる人より
    // 0.15 以上近い）でなければ、挟んでいる人の続きとみなす（短い区間の声紋はぶれやすい）。
    for index in turns.indices.dropFirst().dropLast() where turns[index].duration < 0.8 {
        let previous = turns[index - 1]
        let next = turns[index + 1]
        guard previous.slot == next.slot, previous.slot != turns[index].slot,
              turns[index].start - previous.end < 0.3, next.start - turns[index].end < 0.3
        else { continue }
        let own = score(turns[index], turns[index].slot)
        if own < 0.3 || own - score(turns[index], previous.slot) < 0.15 {
            turns[index].slot = previous.slot
        }
    }

    // 隣り合う同じ話者の区間はつなぐ（区間全体の声紋は、もう使わないので最初の区間のものを残す）。
    var joined: [Turn] = []
    for turn in turns {
        if let last = joined.last, last.slot == turn.slot, turn.start - last.end < 0.4 {
            joined[joined.count - 1].end = turn.end
            joined[joined.count - 1].pieces += turn.pieces
        } else {
            joined.append(turn)
        }
    }
    turns = joined
}

func describe(_ turns: [Turn]) -> String {
    turns.map { String(format: "S%d %.2f-%.2f", $0.slot, $0.start, $0.end) }.joined(separator: ", ")
}

func diarizeWithSortformer(samples: [Float]) async throws -> Output {
    report("status preparing")
    var found = try await sortformerTurns(samples: samples)
    log("sortformer: " + describe(found))
    guard !found.isEmpty else { return Output(segments: [], speakers: [:]) }

    try await attachVoiceprints(to: &found, samples: samples)
    report("progress 1 1")
    recheckSpeakers(&found)
    log("checked: " + describe(found))

    let centroids = slotCentroids(of: found)
    for a in centroids.keys.sorted() {
        for b in centroids.keys.sorted() where b > a { log("slot \(a) ~ slot \(b): \(dot(centroids[a]!, centroids[b]!))") }
    }

    // 4. 名前。分かっている話者に近い枠はその名前、残りは最初に話した順に N1, N2…。
    var names = matchKnown(centroids)
    var next = 1
    for turn in found where names[turn.slot] == nil {
        names[turn.slot] = "N\(next)"
        next += 1
    }

    let segments = found.map { Output.Segment(speaker: names[$0.slot]!, start: $0.start, end: $0.end) }
    var speakers: [String: [Float]] = [:]
    for (slot, vector) in centroids { speakers[names[slot]!] = vector }
    return Output(segments: segments, speakers: speakers)
}

// MARK: - 以前の方式（pyannote の分割 + 声紋のクラスタリング）

/// 声紋の区間（どこかの窓で、ある 1 人が話していた範囲と、その声紋）。
struct Observation {
    let start: Double
    let end: Double
    let embedding: [Float]
    var cluster = 0
}

/// 似た声紋どうしをまとめる。
/// 1. 長い会議でも速いよう、まず似たもの（0.75 以上）を貪欲に小さなまとまりにする
/// 2. まとまりどうしを平均連結の階層的クラスタリングで、似ているかぎりまとめていく
func cluster(_ observations: inout [Observation]) -> [[Float]] {
    // 1. 小さなまとまり（重心は長さ 1 にそろえた和）。
    var sums: [[Float]] = []
    var members: [[Int]] = []
    for index in observations.indices {
        let embedding = observations[index].embedding
        if let (best, score) = sums.indices.map({ ($0, dot(normalized(sums[$0]), embedding)) }).max(by: { $0.1 < $1.1 }),
           score >= 0.75 {
            sums[best] = zip(sums[best], embedding).map(+)
            members[best].append(index)
        } else {
            sums.append(embedding)
            members.append([index])
        }
    }

    // 2. 平均連結。まとまり間の類似度は、メンバーどうしの類似度の平均（重みつき）で近似する。
    var groups = members
    var centroids = sums.map(normalized)
    while groups.count > 1 {
        var best: (Int, Int, Float)?
        for i in groups.indices {
            for j in groups.indices where j > i {
                let score = dot(centroids[i], centroids[j])
                if best == nil || score > best!.2 { best = (i, j, score) }
            }
        }
        guard let (i, j, score) = best, score >= mergeSimilarity else { break }
        groups[i] += groups[j]
        let merged = groups[i].reduce(into: [Float](repeating: 0, count: centroids[i].count)) { total, member in
            total = zip(total, observations[member].embedding).map(+)
        }
        centroids[i] = normalized(merged)
        groups.remove(at: j)
        centroids.remove(at: j)
    }

    for (label, group) in groups.enumerated() {
        for member in group { observations[member].cluster = label }
    }
    return centroids
}

/// 話している区間を 0.25 秒ずつに分け、そこにかかる声紋の区間の多数決で話者を決める。
/// 短い区間ほどその時刻の話者を正しく表しているので、重みを大きくする。
func label(segments: [TimedSpeakerSegment], observations: [Observation], names: [String]) -> [Output.Segment] {
    let step = 0.25
    var result: [Output.Segment] = []
    for segment in segments {
        var time = Double(segment.startTimeSeconds)
        let end = Double(segment.endTimeSeconds)
        var current: (cluster: Int, start: Double)?
        var last: Int?
        while time < end {
            let middle = min(time + step / 2, end)
            var votes: [Int: Double] = [:]
            for observation in observations where observation.start <= middle && middle <= observation.end {
                votes[observation.cluster, default: 0] += 1 / max(observation.end - observation.start, 0.5)
            }
            let winner = votes.max(by: { $0.value < $1.value })?.key ?? last ?? 0
            if current == nil {
                current = (winner, time)
            } else if current!.cluster != winner {
                result.append(.init(speaker: names[current!.cluster], start: current!.start, end: time))
                current = (winner, time)
            }
            last = winner
            time += step
        }
        if let current {
            result.append(.init(speaker: names[current.cluster], start: current.start, end: end))
        }
    }
    // 隣り合う同じ話者はつなぎ、0.5 秒未満で前後と同じ話者に挟まれた切り替わりは、ならす。
    var smoothed: [Output.Segment] = []
    for (index, segment) in result.enumerated() {
        let next = index + 1 < result.count ? result[index + 1] : nil
        if let previous = smoothed.last, abs(previous.end - segment.start) < 0.01,
           previous.speaker == segment.speaker
            || (segment.end - segment.start < 0.5 && previous.speaker == next?.speaker) {
            smoothed[smoothed.count - 1] = .init(speaker: previous.speaker, start: previous.start, end: segment.end)
        } else {
            smoothed.append(segment)
        }
    }
    return smoothed
}

func diarizeWithPyannote(samples: [Float]) async throws -> Output {
    report("status preparing")
    var config = OfflineDiarizerConfig.default
    config.exposeChunkEmbeddings = true
    let manager = OfflineDiarizerManager(config: config)
    try await manager.prepareModels()

    report("status analyzing")
    let result = try await manager.process(audio: samples) { done, total in
        report("progress \(done) \(total)")
    }

    var observations = (result.chunkEmbeddings ?? []).compactMap { chunk -> Observation? in
        guard chunk.endTimeSeconds > chunk.startTimeSeconds, isUsable(chunk.embedding256) else { return nil }
        return Observation(start: chunk.startTimeSeconds, end: chunk.endTimeSeconds, embedding: normalized(chunk.embedding256))
    }

    guard !observations.isEmpty else {
        // 区間ごとの声紋が取れなかったときは、FluidAudio の結果をそのまま使う。
        return Output(
            segments: result.segments.map {
                .init(speaker: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds))
            },
            speakers: result.speakerDatabase ?? [:]
        )
    }

    // 1. 分かっている話者の声紋に近い区間は、その人にする。
    let knownLabels = knownSpeakers.keys.sorted()
    let knownCentroids = knownLabels.map { normalized(knownSpeakers[$0]!) }
    var unassigned: [Int] = []
    for index in observations.indices {
        let scores = knownCentroids.map { dot($0, observations[index].embedding) }
        if let best = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[best] >= mergeSimilarity {
            observations[index].cluster = best
        } else {
            unassigned.append(index)
        }
    }
    // 2. 残りは、まとめて新しい話者（N1, N2…）にする。
    var remaining = unassigned.map { observations[$0] }
    let newCentroids = remaining.isEmpty ? [] : cluster(&remaining)
    for (position, index) in unassigned.enumerated() {
        observations[index].cluster = knownLabels.count + remaining[position].cluster
    }
    let names = knownLabels + newCentroids.indices.map { "N\($0 + 1)" }

    let segments = label(segments: result.segments, observations: observations, names: names)
    let used = Set(segments.map(\.speaker))
    var sums: [Int: [Float]] = [:]
    for observation in observations {
        sums[observation.cluster] = zip(sums[observation.cluster] ?? [Float](repeating: 0, count: observation.embedding.count), observation.embedding).map(+)
    }
    var speakers: [String: [Float]] = [:]
    for (index, name) in names.enumerated() where used.contains(name) {
        if let sum = sums[index] { speakers[name] = normalized(sum) }
    }
    return Output(segments: segments, speakers: speakers)
}

// MARK: - 実行

do {
    let samples = try AudioConverter(sampleRate: 16000).resampleAudioFile(inputURL)
    let output: Output
    do {
        output = try await diarizeWithSortformer(samples: samples)
    } catch {
        report("status fallback \(error.localizedDescription)")
        output = try await diarizeWithPyannote(samples: samples)
    }
    try JSONEncoder().encode(output).write(to: outputURL, options: .atomic)
} catch {
    fail(error.localizedDescription)
}
