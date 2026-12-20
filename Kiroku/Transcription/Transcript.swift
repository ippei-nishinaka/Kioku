import Foundation

/// 文字起こしの言語。
enum TranscriptionLanguage: String, CaseIterable, Identifiable {
    /// 日本語の会議に英語がまじる（Issue #34）。日本語と英語のモデルを同時に動かし、英語の部分を差し込む。
    case japaneseAndEnglish = "ja-JP+en-US"
    case japanese = "ja-JP"
    case english = "en-US"

    static let `default` = TranscriptionLanguage.japaneseAndEnglish

    var id: String { rawValue }
    /// 主に聞き取る言語。
    var locale: Locale {
        switch self {
        case .japaneseAndEnglish, .japanese: return Locale(identifier: "ja-JP")
        case .english:                       return Locale(identifier: "en-US")
        }
    }
    /// 主の言語と並べて聞き取る言語（自信をもって聞き取れた部分だけ差し込む）。
    var secondaryLocale: Locale? {
        self == .japaneseAndEnglish ? Locale(identifier: "en-US") : nil
    }

    var title: String {
        switch self {
        case .japaneseAndEnglish: return "日本語と英語（自動で聞き分け）"
        case .japanese:           return "日本語のみ"
        case .english:            return "英語のみ"
        }
    }
}

/// 収録を終えたら自動で文字起こしするか。
enum AutoTranscription: String, CaseIterable, Identifiable {
    case never
    /// 会議の検出から始めた収録だけ（既定）。
    case meetings
    case always

    var id: String { rawValue }

    var title: String {
        switch self {
        case .never:    return "しない（エディタから手動で）"
        case .meetings: return "会議の収録だけ"
        case .always:   return "音声の入った収録すべて"
        }
    }
}

/// 動画 1 本分の文字起こし。動画の横に `<名前>.transcript.json` として置く。
struct Transcript: Codable, Equatable {

    /// 話者。`key` は文字起こしの中での識別子で、名前を変えても変わらない。
    struct Speaker: Codable, Equatable, Identifiable {
        let key: String
        var name: String
        /// マイクの声（自分）か。
        var isMe: Bool
        /// 話者分離で得た声紋。名前をつけたとき、声紋の登録に使う。
        var embedding: [Float]?
        /// 登録済みの声紋と一致した（または名前をつけて登録した）ときの、その声紋の ID。
        var voiceprintID: UUID?

        var id: String { key }
    }

    struct Segment: Codable, Equatable, Identifiable {
        var id = UUID()
        var start: Double
        var end: Double
        var speakerKey: String
        var text: String
        /// 英語の発言の日本語訳（Issue #33。訳していなければ nil）。
        var translation: String? = nil

        /// 英語の発言か（日本語の文字を含まず、英字の語が 2 つ以上ある）。訳をつける対象。
        var isEnglish: Bool { Transcript.isEnglish(text) }
    }

    /// 英語の文か。日本語の文字（かな・漢字）を 1 つでも含むものは日本語として扱う。
    static func isEnglish(_ text: String) -> Bool {
        var words = 0
        var inWord = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xFF66...0xFF9F:
                return false
            default:
                let isLetter = scalar.isASCII && scalar.properties.isAlphabetic
                if isLetter && !inWord { words += 1 }
                inWord = isLetter || (inWord && scalar == "'")
            }
        }
        return words >= 2
    }

    /// 話者分離が聞き分けた、ある話者の声の時間（相手側のトラック）。
    /// 文字起こしの区切りは単語単位で話者を決めるので、短い相づちなどが前の話者に含まれることがある。
    /// 声紋のサンプルを切り出すときは、こちらも見て他の人の声が混ざらない時間を選ぶ。
    struct SpeakerSpan: Codable, Equatable {
        var speakerKey: String
        var start: Double
        var end: Double
    }

    /// 文字起こしからまとめた重要事項とやること（TODO）。
    struct Summary: Codable, Equatable {
        var keyPoints: [String]
        var todos: [String]
        var createdAt: Date = Date()

        var isEmpty: Bool { keyPoints.isEmpty && todos.isEmpty }
    }

    var speakers: [Speaker]
    var segments: [Segment]
    var language: String
    /// 使ったエンジンの説明（例: 「Apple SpeechAnalyzer + FluidAudio」）。
    var engine: String
    var createdAt: Date
    /// 話者分離ができなかったときなどの補足。画面に出す。
    var notes: [String] = []
    /// 話者分離の結果そのもの（話者分離をしたときだけ。この仕組みより前の文字起こしには無い）。
    var speakerSpans: [SpeakerSpan]? = nil
    /// 重要事項と TODO のサマリー（Apple Intelligence で作ったときだけ）。
    var summary: Summary? = nil
    /// 動画に映った文字から拾い、文字起こしのヒントにした語（Issue #29。拾わなかったときは nil）。
    var vocabulary: [String]? = nil

    func speaker(for key: String) -> Speaker? {
        speakers.first { $0.key == key }
    }

    func speakerName(for key: String) -> String {
        speaker(for: key)?.name ?? "話者"
    }

    // MARK: - 書き出し

    enum ExportFormat: String, CaseIterable, Identifiable {
        case text
        case markdown
        case srt

        var id: String { rawValue }

        var title: String {
            switch self {
            case .text:     return "テキスト（.txt）"
            case .markdown: return "Markdown（.md）"
            case .srt:      return "字幕（.srt）"
            }
        }

        var fileExtension: String {
            switch self {
            case .text:     return "txt"
            case .markdown: return "md"
            case .srt:      return "srt"
            }
        }
    }

    func exported(as format: ExportFormat, title: String) -> String {
        switch format {
        case .text:
            var sections: [String] = []
            if let summary, !summary.isEmpty {
                var lines = ["■ 重要事項"]
                lines += (summary.keyPoints.isEmpty ? ["なし"] : summary.keyPoints).map { "・\($0)" }
                lines += ["", "■ TODO"]
                lines += (summary.todos.isEmpty ? ["なし"] : summary.todos).map { "・\($0)" }
                sections.append(lines.joined(separator: "\n"))
            }
            let body = groupedTurns().map { turn in
                "[\(Self.clock(turn.start))] \(speakerName(for: turn.speakerKey)): \(turn.text)"
                    + (turn.translation.map { "\n　（訳）\($0)" } ?? "")
            }.joined(separator: "\n")
            if !body.isEmpty || sections.isEmpty {
                sections.append(body)
            }
            return sections.joined(separator: "\n\n")

        case .markdown:
            var lines = ["# \(title)", ""]
            let names = speakers.map(\.name)
            if !names.isEmpty {
                lines.append("参加者: " + names.joined(separator: "、"))
                lines.append("")
            }
            if let summary, !summary.isEmpty {
                lines.append("## 重要事項")
                lines.append("")
                lines += (summary.keyPoints.isEmpty ? ["なし"] : summary.keyPoints).map { "- \($0)" }
                lines.append("")
                lines.append("## TODO")
                lines.append("")
                lines += summary.todos.isEmpty ? ["- なし"] : summary.todos.map { "- [ ] \($0)" }
                lines.append("")
                lines.append("## 発言")
                lines.append("")
            }
            for turn in groupedTurns() {
                lines.append("**\(speakerName(for: turn.speakerKey))** \(Self.clock(turn.start))  ")
                lines.append(turn.text + (turn.translation != nil ? "  " : ""))
                if let translation = turn.translation {
                    lines.append("（訳）\(translation)")
                }
                lines.append("")
            }
            return lines.joined(separator: "\n")

        case .srt:
            return segments.enumerated().map { index, segment in
                "\(index + 1)\n\(Self.srtTime(segment.start)) --> \(Self.srtTime(segment.end))\n"
                    + "\(speakerName(for: segment.speakerKey)): \(segment.text)\n"
                    + (segment.translation.map { "\($0)\n" } ?? "")
            }.joined(separator: "\n")
        }
    }

    /// ひと続きの発言（同じ人の続けての区切りをまとめたもの）。
    struct Turn: Identifiable {
        /// 先頭の区切りの id。
        let id: UUID
        let start: Double
        var end: Double
        let speakerKey: String
        var text: String
        /// まとめた区切りの id。話者の付け替えに使う。
        var segmentIDs: [UUID]
        /// 英語の発言の日本語訳。
        var translation: String? = nil
    }

    /// 同じ人が続けて話している区切りを 1 つにまとめる（読みやすさのため。字幕では使わない）。
    /// - Parameter mergingGap: 同じ人の区切りどうしの間が、この秒数より短ければ 1 つにまとめる。nil ならまとめず 1 つずつ返す（収録中に一文ごとに出すとき）。
    func groupedTurns(mergingGap: Double? = 2.0) -> [Turn] {
        var turns: [Turn] = []
        for segment in segments {
            // 話者分離が 1 人を 2 人に分けてしまい、同じ名前をつけ直した場合もまとめる。
            if let mergingGap, var last = turns.last,
               speakerName(for: last.speakerKey) == speakerName(for: segment.speakerKey),
               segment.start - last.end < mergingGap,
               // 日英併記を読みやすくするため、英語と日本語の区切りはまとめない。
               Transcript.isEnglish(last.text) == segment.isEnglish {
                last.end = max(last.end, segment.end)
                last.text += Self.joiner(between: last.text, and: segment.text) + segment.text
                last.segmentIDs.append(segment.id)
                if let translation = segment.translation {
                    last.translation = (last.translation.map { $0 + " " } ?? "") + translation
                }
                turns[turns.count - 1] = last
            } else {
                turns.append(Turn(
                    id: segment.id, start: segment.start, end: segment.end,
                    speakerKey: segment.speakerKey, text: segment.text, segmentIDs: [segment.id],
                    translation: segment.translation
                ))
            }
        }
        return turns
    }

    /// 英語なら空白でつなぎ、日本語ならそのままつなぐ。
    private static func joiner(between previous: String, and next: String) -> String {
        guard let last = previous.unicodeScalars.last, let first = next.unicodeScalars.first else { return "" }
        let isLatin: (Unicode.Scalar) -> Bool = { $0.isASCII && ($0.properties.isAlphabetic || CharacterSet.punctuationCharacters.contains($0)) }
        return isLatin(last) && isLatin(first) ? " " : ""
    }

    static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%02d:%02d", minutes, secs)
    }

    private static func srtTime(_ seconds: Double) -> String {
        let millis = Int((seconds * 1000).rounded())
        return String(
            format: "%02d:%02d:%02d,%03d",
            millis / 3_600_000, (millis / 60_000) % 60, (millis / 1000) % 60, millis % 1000
        )
    }
}
