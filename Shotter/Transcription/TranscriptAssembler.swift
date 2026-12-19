import Foundation

/// 認識した発言と話者分離の結果から、文字起こしの発言（`Transcript.Segment`）を組み立てる。
///
/// 収録後の文字起こし（`TranscriptionCoordinator`）と収録中の文字起こし（`LiveTranscriber`）の両方で使う。
/// どちらも同じ手順で、違うのは渡す話者分離の結果だけ（収録後はファイル全体を一度に、収録中は
/// 20 秒ごとに分け直してつないだもの）。
enum TranscriptAssembler {

    /// 自分（マイク）の話者の key。
    static let ownKey = "me"
    /// 話者分離の結果がない（まだ出ていない・使えない）ときに、相手側をまとめる話者の key。
    static let remoteKey = "remote"

    /// 自分と相手の発言を、時刻の順に並んだ発言の区切りにする。
    ///
    /// - 自分の発言からは、相手の声をマイクが拾っただけの部分を取り除く。
    /// - 相手の発言は、単語ごとに `spans` で話者を決めて区切り直す（エンジンは話者が替わっても
    ///   間が短いと 1 区切りにし、日本語では句点もつかないまま長く続くことが多いため）。
    /// - Parameter spans: 相手側の話者分離の結果。空なら、相手の発言はすべて `remoteKey` にする。
    static func segments(
        microphone: [RecognizedPhrase],
        remote: [RecognizedPhrase],
        spans: [Transcript.SpeakerSpan]
    ) -> [Transcript.Segment] {
        let own = microphone.flatMap { removingEcho(from: $0, remote: remote) }
        let others = remote.flatMap { speakerSegments(of: $0, spans: spans) }
        return (own + others).sorted { $0.start < $1.start }
    }

    /// その時間といちばん長く重なる話者。重ならなければ、いちばん近い区間の話者。区間がなければ nil。
    static func speaker(start: Double, end: Double, in spans: [Transcript.SpeakerSpan]) -> String? {
        var totals: [String: Double] = [:]
        for span in spans {
            let shared = overlap(start, end, span.start, span.end)
            if shared > 0 { totals[span.speakerKey, default: 0] += shared }
        }
        if let best = totals.max(by: { $0.value < $1.value }) { return best.key }

        func distance(_ span: Transcript.SpeakerSpan) -> Double {
            if span.end < start { return start - span.end }
            if span.start > end { return span.start - end }
            return 0
        }
        return spans.min { distance($0) < distance($1) }?.speakerKey
    }

    /// 相手の 1 区切りを、単語ごとに話者を決めて区切り直す。
    /// 1〜2 語だけ別の話者になったもの（相づちの誤判定が多い）は前の話者に含め、境目は近くの句読点へ寄せる。
    private static func speakerSegments(of phrase: RecognizedPhrase, spans: [Transcript.SpeakerSpan]) -> [Transcript.Segment] {
        let fallback = speaker(start: phrase.start, end: phrase.end, in: spans) ?? remoteKey
        guard !phrase.tokens.isEmpty else {
            return [.init(start: phrase.start, end: phrase.end, speakerKey: fallback, text: phrase.text)]
        }
        var runs: [(speaker: String, tokens: [RecognizedToken])] = []
        for token in phrase.tokens {
            let speaker = speaker(start: token.start, end: token.end, in: spans) ?? runs.last?.speaker ?? fallback
            if runs.last?.speaker == speaker {
                runs[runs.count - 1].tokens.append(token)
            } else {
                runs.append((speaker, [token]))
            }
        }
        return alignToPunctuation(mergeShortRuns(runs)).compactMap { makeSegment($0.tokens, speakerKey: $0.speaker) }
    }

    /// マイクの発言から、相手の声をマイクが拾っただけの部分を取り除き、残りを区切りにする。
    /// 単語の時刻があれば、相手の発言と同じ時刻の単語の並びが相手の文とよく似ているときだけ取り除く
    /// （同時に話していた自分の声は残す）。
    private static func removingEcho(from phrase: RecognizedPhrase, remote: [RecognizedPhrase]) -> [Transcript.Segment] {
        guard !phrase.tokens.isEmpty else {
            let isEcho = remote.contains { other in
                overlap(phrase.start, phrase.end, other.start, other.end) > 0.5 * (phrase.end - phrase.start)
                    && similarity(phrase.text, other.text) >= 0.6
            }
            return isEcho ? [] : [.init(start: phrase.start, end: phrase.end, speakerKey: ownKey, text: phrase.text)]
        }

        var dropped = Set<Int>()
        for other in remote {
            // 区切りの範囲は後ろの無音まで含むことがあるので、単語の時刻があればそちらで範囲を決める。
            let otherStart = other.tokens.first?.start ?? other.start
            let otherEnd = other.tokens.last?.end ?? other.end
            guard overlap(phrase.start, phrase.end, otherStart, otherEnd) > 0 else { continue }
            let candidates = phrase.tokens.indices.filter { index in
                let middle = (phrase.tokens[index].start + phrase.tokens[index].end) / 2
                return middle >= otherStart - 0.3 && middle <= otherEnd + 0.3
            }
            guard !candidates.isEmpty else { continue }
            let heard = candidates.map { phrase.tokens[$0].text }.joined()
            if similarity(heard, other.text) >= 0.5 {
                dropped.formUnion(candidates)
            }
        }

        // 取り除いた部分と、1 秒以上の間で区切る。
        var groups: [[RecognizedToken]] = []
        var current: [RecognizedToken] = []
        for (index, token) in phrase.tokens.enumerated() {
            if dropped.contains(index) {
                if !current.isEmpty { groups.append(current); current = [] }
                continue
            }
            if let last = current.last, token.start - last.end >= 1.0 {
                groups.append(current)
                current = []
            }
            current.append(token)
        }
        if !current.isEmpty { groups.append(current) }
        return groups.compactMap { makeSegment($0, speakerKey: ownKey) }
    }

    private static func makeSegment(_ tokens: [RecognizedToken], speakerKey: String) -> Transcript.Segment? {
        let text = tokens.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        // 句読点だけ・空白だけのものは捨てる。
        guard let first = tokens.first, let last = tokens.last,
              text.contains(where: { $0.isLetter || $0.isNumber })
        else { return nil }
        return .init(start: first.start, end: last.end, speakerKey: speakerKey, text: text)
    }

    /// 前後を同じ話者に挟まれた、短い（2 語以下・1 秒未満）別の話者の並びを、前の話者に含める。
    private static func mergeShortRuns(_ runs: [(speaker: String, tokens: [RecognizedToken])]) -> [(speaker: String, tokens: [RecognizedToken])] {
        var result: [(speaker: String, tokens: [RecognizedToken])] = []
        for (index, run) in runs.enumerated() {
            let length = (run.tokens.last?.end ?? 0) - (run.tokens.first?.start ?? 0)
            let isShort = run.tokens.count <= 2 && length < 1.0
            let next = index + 1 < runs.count ? runs[index + 1].speaker : nil
            if isShort, let previous = result.last, previous.speaker == next {
                result[result.count - 1].tokens += run.tokens
            } else if let previous = result.last, previous.speaker == run.speaker {
                result[result.count - 1].tokens += run.tokens
            } else {
                result.append(run)
            }
        }
        return result
    }

    /// 話者の切り替わりを、近くの句読点（3 語以内）の直後へずらす。
    /// 話者分離の境目は 0.3 秒ほどずれるので、そのままだと「確 / 認します」のように語の途中で切れる。
    private static func alignToPunctuation(_ runs: [(speaker: String, tokens: [RecognizedToken])]) -> [(speaker: String, tokens: [RecognizedToken])] {
        let marks: Set<Character> = ["。", "！", "？", "!", "?", ".", "、", ","]
        func endsSentence(_ token: RecognizedToken) -> Bool {
            guard let last = token.text.trimmingCharacters(in: .whitespaces).last else { return false }
            return marks.contains(last)
        }

        var runs = runs
        for index in runs.indices.dropLast() {
            var previous = runs[index].tokens
            var next = runs[index + 1].tokens
            guard let last = previous.last, !endsSentence(last) else { continue }

            if let k = previous.indices.reversed().prefix(4).dropFirst().first(where: { endsSentence(previous[$0]) }) {
                // 前の話者の終わりのほうに句読点がある → そのあとを次の話者へ。
                next.insert(contentsOf: previous[(k + 1)...], at: 0)
                previous.removeSubrange((k + 1)...)
            } else if let j = next.indices.prefix(3).first(where: { endsSentence(next[$0]) }), j < next.count - 1 {
                // 次の話者の始めのほうに句読点がある → そこまでを前の話者へ。
                previous.append(contentsOf: next[...j])
                next.removeSubrange(...j)
            } else {
                continue
            }
            runs[index].tokens = previous
            runs[index + 1].tokens = next
        }
        return runs.filter { !$0.tokens.isEmpty }
    }

    private static func overlap(_ a0: Double, _ a1: Double, _ b0: Double, _ b1: Double) -> Double {
        max(0, min(a1, b1) - max(a0, b0))
    }

    /// 2 つの文の似ている度合い（0〜1）。文字の 2-gram の Dice 係数。日本語でも使える。
    private static func similarity(_ a: String, _ b: String) -> Double {
        func bigrams(_ text: String) -> [String: Int] {
            let characters = Array(text.filter { !$0.isWhitespace && !$0.isPunctuation }.lowercased())
            guard characters.count >= 2 else { return characters.isEmpty ? [:] : [String(characters): 1] }
            var counts: [String: Int] = [:]
            for index in 0..<(characters.count - 1) {
                counts[String(characters[index...index + 1]), default: 0] += 1
            }
            return counts
        }
        let x = bigrams(a)
        let y = bigrams(b)
        let total = x.values.reduce(0, +) + y.values.reduce(0, +)
        guard total > 0 else { return 0 }
        let shared = x.reduce(0) { $0 + min($1.value, y[$1.key] ?? 0) }
        return Double(2 * shared) / Double(total)
    }
}
