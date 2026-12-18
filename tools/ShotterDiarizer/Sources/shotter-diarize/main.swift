import FluidAudio
import Foundation

// Shotter から呼ばれる話者分離の補助ツール。
//
//   shotter-diarize <音声ファイル> <結果の JSON> [--similarity <0〜1>] [--known <話者の声紋の JSON>]
//
// 音声（形式は問わない。中で 16kHz モノラルに変換する）を FluidAudio にかけ、
// 「いつ・誰が話したか」と話者ごとの声紋（埋め込みベクトル）を JSON に書く。
//
// FluidAudio からは「話している区間」と「区間ごとの声紋（WeSpeaker）」だけを使い、
// 話者へのまとめ（クラスタリング）はここで行う。FluidAudio の VBx によるまとめは、
// 声紋がはっきり分かれていても全員を 1 人にしてしまうことがあったため（話者の数を指定しても同じ）。
//
// 結果を stdout ではなくファイルに書くのは、ライブラリのログと混ざらないようにするため。
// 進み具合は stderr に「progress <済んだ数> <全体>」の形で出す。
// 初回はモデル（約 30MB）を Hugging Face からダウンロードし、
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

// MARK: - 引数

var positional: [String] = []
/// 平均のコサイン類似度がこれ以上のまとまりどうしは同じ人とみなす。
/// 実際の収録では、同じ人で 0.8〜0.98、別の人で 0.1〜0.45 ほどだった。
var mergeSimilarity: Float = 0.55
/// 収録中に聞き分け直すとき、すでに分かっている話者（名前 → 声紋）。
/// 聞き分けを毎回やり直すと、結果が少し変わっただけで別々だった人が 1 人に混ざってしまう。
/// そこで、まずこの声紋に近い区間をその人に割り当て、残りだけを新しい話者として分ける。
var knownSpeakers: [String: [Float]] = [:]
var rest = CommandLine.arguments.dropFirst()
while let argument = rest.popFirst() {
    if argument == "--similarity", let value = rest.popFirst().flatMap(Float.init) {
        mergeSimilarity = value
    } else if argument == "--known", let path = rest.popFirst() {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let decoded = try? JSONDecoder().decode([String: [Float]].self, from: data) {
            knownSpeakers = decoded
        }
    } else {
        positional.append(argument)
    }
}
guard positional.count == 2 else {
    fail("usage: shotter-diarize <audio> <output.json> [--similarity <0-1>] [--known <speakers.json>]")
}
let inputURL = URL(fileURLWithPath: positional[0])
let outputURL = URL(fileURLWithPath: positional[1])

// MARK: - クラスタリング

func normalized(_ vector: [Float]) -> [Float] {
    let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
    return length > 0 ? vector.map { $0 / length } : vector
}

func dot(_ a: [Float], _ b: [Float]) -> Float {
    var sum: Float = 0
    for index in 0..<min(a.count, b.count) { sum += a[index] * b[index] }
    return sum
}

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

// MARK: - 実行

do {
    FileHandle.standardError.write(Data("status preparing\n".utf8))
    var config = OfflineDiarizerConfig.default
    config.exposeChunkEmbeddings = true
    let manager = OfflineDiarizerManager(config: config)
    try await manager.prepareModels()

    FileHandle.standardError.write(Data("status analyzing\n".utf8))
    let result = try await manager.process(inputURL) { done, total in
        FileHandle.standardError.write(Data("progress \(done) \(total)\n".utf8))
    }

    var observations = (result.chunkEmbeddings ?? []).compactMap { chunk -> Observation? in
        guard chunk.endTimeSeconds > chunk.startTimeSeconds,
              !chunk.embedding256.contains(where: { $0.isNaN || $0.isInfinite })
        else { return nil }
        return Observation(start: chunk.startTimeSeconds, end: chunk.endTimeSeconds, embedding: normalized(chunk.embedding256))
    }

    let output: Output
    if observations.isEmpty {
        // 区間ごとの声紋が取れなかったときは、FluidAudio の結果をそのまま使う。
        output = Output(
            segments: result.segments.map {
                .init(speaker: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds))
            },
            speakers: result.speakerDatabase ?? [:]
        )
    } else {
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
        // 2. 残りは、これまでどおりまとめて、新しい話者（N1, N2…）にする。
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
        output = Output(segments: segments, speakers: speakers)
    }
    try JSONEncoder().encode(output).write(to: outputURL, options: .atomic)
} catch {
    fail(error.localizedDescription)
}
