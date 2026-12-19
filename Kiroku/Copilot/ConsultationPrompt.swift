import Foundation

/// 会議の内容について LLM（Copilot）に相談するときの、送る文章の組み立て。
enum ConsultationPrompt {

    static let defaultPreamble = "以下は会議の記録です。これまでの経緯を踏まえて、最後の質問に答えてください。回答は結論から、要点だけを箇条書き 5 つ以内で、簡潔にしてください。"

    /// 「直近だけ」にしたときに入れる発言の文字数の目安。
    static let recentCharacterBudget = 4_000

    /// 長いと Copilot が受け付けないことがあるので、この文字数を超えたら注意を出す。
    static let longPromptCharacterCount = 8_000

    /// - Parameters:
    ///   - preamble: 先頭に付ける指示（`Preferences.consultationPreamble`。空のときの既定はそちらで補う）。
    ///   - title: 会議の名前と日時（例: 「会議の記録（2026/12/18 10:00）」）。
    ///   - recentOnly: 発言を、後ろから `recentCharacterBudget` 文字ぶんだけにする。
    static func build(
        transcript: Transcript,
        title: String,
        question: String,
        preamble: String,
        recentOnly: Bool
    ) -> String {
        var sections: [String] = []

        sections.append(preamble)

        var header = ["【会議】\(title)"]
        let names = transcript.speakers.map(\.name)
        if !names.isEmpty {
            header.append("【参加者】" + names.joined(separator: "、"))
        }
        sections.append(header.joined(separator: "\n"))

        if let summary = transcript.summary, !summary.isEmpty {
            var lines = ["【サマリー】"]
            if !summary.keyPoints.isEmpty {
                lines.append("重要事項")
                lines += summary.keyPoints.map { "・\($0)" }
            }
            if !summary.todos.isEmpty {
                lines.append("TODO")
                lines += summary.todos.map { "・\($0)" }
            }
            sections.append(lines.joined(separator: "\n"))
        }

        var lines = transcript.groupedTurns().map { turn in
            "[\(Transcript.clock(turn.start))] \(transcript.speakerName(for: turn.speakerKey)): \(turn.text)"
        }
        var heading = "【発言】"
        if recentOnly {
            let (kept, dropped) = tail(of: lines, within: recentCharacterBudget)
            lines = kept
            if dropped > 0 { heading += "（前の \(dropped) 件は省きました）" }
        }
        sections.append(([heading] + lines).joined(separator: "\n"))

        let trimmedQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        sections.append("【質問】\n" + (trimmedQuestion.isEmpty ? "（ここに質問を書く）" : trimmedQuestion))

        return sections.joined(separator: "\n\n")
    }

    /// 後ろの行から、合計が `budget` 文字に収まるところまでを残す。最後の 1 行は長くても残す。
    private static func tail(of lines: [String], within budget: Int) -> (kept: [String], dropped: Int) {
        var total = 0
        var start = lines.count
        for index in lines.indices.reversed() {
            total += lines[index].count + 1
            if total > budget, start < lines.count { break }
            start = index
        }
        return (Array(lines[start...]), start)
    }
}
