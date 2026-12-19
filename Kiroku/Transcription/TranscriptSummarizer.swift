import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

enum TranscriptSummaryError: LocalizedError {
    case unavailable(String)
    case emptyTranscript
    case generationFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason):
            return reason
        case .emptyTranscript:
            return "発言がないため、サマリーを作成できません。"
        case .generationFailed(let detail):
            return "サマリーを作成できませんでした。\(detail)"
        }
    }
}

/// Mac の中だけで（Apple Intelligence / FoundationModels）文字起こしから重要事項と TODO をまとめる。
///
/// オンデバイスモデルのコンテキスト上限（4,096 トークン）を超えないよう、長い文字起こしは
/// 区切って要約してから最後に 1 つにまとめる。
enum TranscriptSummarizer {

    static let engineName = "Apple Intelligence"

    /// 使えない理由。使えるときは nil。
    static var unavailableReason: String? {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            return ModernTranscriptSummarizer.unavailableReason
        }
        #endif
        return "サマリーの作成には macOS 26 以降（Apple Intelligence 対応の Mac）が必要です。"
    }

    static var isAvailable: Bool {
        unavailableReason == nil
    }

    /// 文字起こしから重要事項と TODO のサマリーを作る。
    /// - Parameter progress: 0〜1。
    static func summarize(
        _ transcript: Transcript,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> Transcript.Summary {
        guard !transcript.segments.isEmpty else {
            throw TranscriptSummaryError.emptyTranscript
        }
        if let reason = unavailableReason {
            throw TranscriptSummaryError.unavailable(reason)
        }
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            return try await ModernTranscriptSummarizer.summarize(transcript, progress: progress)
        }
        #endif
        throw TranscriptSummaryError.unavailable("サマリーの作成には macOS 26 以降が必要です。")
    }
}

// MARK: - macOS 26 以降

#if canImport(FoundationModels)
@available(macOS 26, *)
private enum ModernTranscriptSummarizer {

    /// 1 回にモデルへ渡す文字数の上限。日本語でも 4,096 トークンに余裕をもって収まる長さにする。
    private static let maxChunkCharacters = 1_900

    static var unavailableReason: String? {
        switch SystemLanguageModel.default.availability {
        case .available:
            return nil
        case .unavailable(.deviceNotEligible):
            return "この Mac は Apple Intelligence に対応していません。"
        case .unavailable(.appleIntelligenceNotEnabled):
            return "システム設定で Apple Intelligence がオフになっています。"
        case .unavailable(.modelNotReady):
            return "Apple Intelligence のモデルを準備中です。しばらくしてからお試しください。"
        case .unavailable:
            return "Apple Intelligence が今は使えません。"
        @unknown default:
            return "Apple Intelligence が今は使えません。"
        }
    }

    static func summarize(
        _ transcript: Transcript,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Transcript.Summary {
        let isEnglish = transcript.language.lowercased().hasPrefix("en")
        let speakers = transcript.speakers.map(\.name)
        let ownName = transcript.speakers.first(where: \.isMe)?.name
        let lines = transcript.groupedTurns().map { turn in
            "[\(Transcript.clock(turn.start))] \(transcript.speakerName(for: turn.speakerKey)): \(turn.text)"
        }
        let chunks = makeChunks(from: lines, maxCharacters: maxChunkCharacters)
        guard !chunks.isEmpty else {
            throw TranscriptSummaryError.emptyTranscript
        }

        let schema = try makeSchema(isEnglish: isEnglish)

        if chunks.count == 1 {
            try Task.checkCancellation()
            progress(0.1)
            let pair = try await summarizeChunk(chunks[0], speakers: speakers, ownName: ownName, isEnglish: isEnglish, schema: schema)
            progress(1.0)
            return Transcript.Summary(keyPoints: pair.keyPoints, todos: pair.todos, createdAt: Date())
        }

        // 長い会議は区間ごとに抜き出してから、最後に重複をまとめて整える。
        var allKeyPoints: [String] = []
        var allTodos: [String] = []
        let totalSteps = Double(chunks.count + 1)

        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            progress(Double(index) / totalSteps)
            let pair = try await summarizeChunk(chunk, speakers: speakers, ownName: ownName, isEnglish: isEnglish, schema: schema)
            allKeyPoints += pair.keyPoints
            allTodos += pair.todos
        }

        try Task.checkCancellation()
        progress(Double(chunks.count) / totalSteps)
        let merged = try await reduce(
            keyPoints: deduplicated(allKeyPoints),
            todos: deduplicated(allTodos),
            speakers: speakers,
            ownName: ownName,
            isEnglish: isEnglish,
            schema: schema
        )
        progress(1.0)
        return Transcript.Summary(keyPoints: merged.keyPoints, todos: merged.todos, createdAt: Date())
    }

    // MARK: スキーマとプロンプト

    /// `@Generable` マクロは Command Line Tools のみの環境でマクロプラグインが見つからないことがあるため、
    /// `DynamicGenerationSchema` で同じ構造化出力を組み立てる。
    private static func makeSchema(isEnglish: Bool) throws -> GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "MeetingSummary",
            description: isEnglish
                ? "Key points and action items extracted from a transcript"
                : "文字起こしから要約した重要事項とTODO",
            properties: [
                DynamicGenerationSchema.Property(
                    name: "keyPoints",
                    description: isEnglish
                        ? "Decisions, shared facts, and main takeaways (concise single-sentence items, excluding future tasks)"
                        : "決まったこと・共有された現状・議論の要点の要約（1項目1文で短く）",
                    schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self))
                ),
                DynamicGenerationSchema.Property(
                    name: "todos",
                    description: isEnglish
                        ? "Concrete follow-up action items ('Owner: task'). Empty array if none"
                        : "これから誰かが行う具体的な作業・宿題（「担当者：やること」の短い形）。無ければ空配列",
                    schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self))
                ),
            ]
        )
        return try GenerationSchema(root: root, dependencies: [])
    }

    private static func extractionInstructions(isEnglish: Bool) -> String {
        if isEnglish {
            return """
            You summarize meeting transcripts accurately based ONLY on what was actually said.
            - Summarize concisely in one short sentence per item instead of copying utterances verbatim.
            - keyPoints: Decisions, current status, and important takeaways (up to 7 items).
            - todos: Concrete action items or follow-up tasks someone committed to do after the meeting, formatted as "Speaker: task (with deadline if mentioned)". Replace first-person ("I will...") with that speaker's name. Return an empty array [] if there are no action items.
            - Never invent or assume facts not present in the transcript.
            """
        }
        return """
        あなたは議事録の要約係です。文字起こしに書かれている内容だけから「重要事項（keyPoints）」と「TODO（todos）」を日本語で簡潔に要約してください。
        - 発言をそのまま丸写しせず、1項目につき短い1文に要約する。
        - keyPoints: 決まったこと、現状の共有、大事な結論や要点（最大7件）。
        - todos: 会議後に誰かが行う具体的な作業や宿題を「担当者：内容（期限があれば期限も）」の形で書く（「私が〜します」などの一人称は、その発言者の名前に置き換える）。宿題や作業の約束が無ければ空配列 [] にする。
        - 話されていないことは推測・創作しない。
        """
    }

    private static func reductionInstructions(isEnglish: Bool) -> String {
        if isEnglish {
            return """
            Merge the partial notes from sections of a single meeting into one clean summary.
            - Deduplicate overlapping points and keep the most important items (up to 7 keyPoints).
            - Keep all distinct action items in todos ("Owner: task"), deduplicating repeats. Return [] if none.
            - Do not add anything not present in the notes.
            """
        }
        return """
        長い会議を区間ごとに要約したメモを、1つのサマリーにまとめてください。
        - 重複や似た内容はまとめ、大事な重要事項（keyPoints）を最大7件に絞る。
        - TODO（todos）は重複を除いて残す（「担当者：内容」の形）。無ければ空配列 [] にする。
        - メモに書かれていないことは付け足さない。
        """
    }

    // MARK: 実行

    private static func summarizeChunk(
        _ chunk: String,
        speakers: [String],
        ownName: String?,
        isEnglish: Bool,
        schema: GenerationSchema
    ) async throws -> (keyPoints: [String], todos: [String]) {
        let header: String
        if speakers.isEmpty {
            header = ""
        } else if isEnglish {
            header = "Participants: " + speakers.joined(separator: ", ") + "\n\n"
        } else {
            header = "参加者: " + speakers.joined(separator: "、") + "\n\n"
        }
        let label = isEnglish ? "Transcript:\n" : "文字起こし:\n"
        let prompt = header + label + chunk

        do {
            return try await generate(
                prompt: prompt,
                instructions: extractionInstructions(isEnglish: isEnglish),
                ownName: ownName,
                isEnglish: isEnglish,
                schema: schema
            )
        } catch LanguageModelSession.GenerationError.exceededContextWindowSize where chunk.count > 300 {
            // トークン密度が高くて上限を超えたときは、半分に分けてやり直す。
            let (firstHalf, secondHalf) = splitInHalf(chunk)
            let a = try await summarizeChunk(firstHalf, speakers: speakers, ownName: ownName, isEnglish: isEnglish, schema: schema)
            let b = try await summarizeChunk(secondHalf, speakers: speakers, ownName: ownName, isEnglish: isEnglish, schema: schema)
            return (deduplicated(a.keyPoints + b.keyPoints), deduplicated(a.todos + b.todos))
        } catch let error as LanguageModelSession.GenerationError {
            throw TranscriptSummaryError.generationFailed(error.localizedDescription)
        }
    }

    private static func reduce(
        keyPoints: [String],
        todos: [String],
        speakers: [String],
        ownName: String?,
        isEnglish: Bool,
        schema: GenerationSchema
    ) async throws -> (keyPoints: [String], todos: [String]) {
        guard !keyPoints.isEmpty || !todos.isEmpty else { return ([], []) }

        let notes = formatNotes(keyPoints: keyPoints, todos: todos, isEnglish: isEnglish)
        if notes.count > maxChunkCharacters, keyPoints.count + todos.count > 4 {
            // 区間がとても多いときは、半分ずつ先に圧縮してから最後にまとめる。
            let midKP = keyPoints.count / 2
            let midTD = todos.count / 2
            let first = try await reduce(
                keyPoints: Array(keyPoints[..<midKP]),
                todos: Array(todos[..<midTD]),
                speakers: speakers,
                ownName: ownName,
                isEnglish: isEnglish,
                schema: schema
            )
            let second = try await reduce(
                keyPoints: Array(keyPoints[midKP...]),
                todos: Array(todos[midTD...]),
                speakers: speakers,
                ownName: ownName,
                isEnglish: isEnglish,
                schema: schema
            )
            return try await reduce(
                keyPoints: deduplicated(first.keyPoints + second.keyPoints),
                todos: deduplicated(first.todos + second.todos),
                speakers: speakers,
                ownName: ownName,
                isEnglish: isEnglish,
                schema: schema
            )
        }

        do {
            return try await generate(
                prompt: notes,
                instructions: reductionInstructions(isEnglish: isEnglish),
                ownName: ownName,
                isEnglish: isEnglish,
                schema: schema
            )
        } catch LanguageModelSession.GenerationError.exceededContextWindowSize {
            return (Array(keyPoints.prefix(7)), todos)
        } catch let error as LanguageModelSession.GenerationError {
            throw TranscriptSummaryError.generationFailed(error.localizedDescription)
        }
    }

    private static func formatNotes(keyPoints: [String], todos: [String], isEnglish: Bool) -> String {
        var lines: [String] = []
        lines.append(isEnglish ? "Key Points:" : "重要事項のメモ:")
        lines += keyPoints.map { "- \($0)" }
        lines.append("")
        lines.append("TODO:")
        lines += todos.isEmpty ? [isEnglish ? "(none)" : "（なし）"] : todos.map { "- \($0)" }
        return lines.joined(separator: "\n")
    }

    private static func generate(
        prompt: String,
        instructions: String,
        ownName: String?,
        isEnglish: Bool,
        schema: GenerationSchema
    ) async throws -> (keyPoints: [String], todos: [String]) {
        let session = LanguageModelSession(instructions: instructions)
        let options = GenerationOptions(temperature: 0.1)
        let response = try await session.respond(to: prompt, schema: schema, options: options)
        let rawKeyPoints = (try? response.content.value([String].self, forProperty: "keyPoints")) ?? []
        let rawTodos = (try? response.content.value([String].self, forProperty: "todos")) ?? []
        return (
            cleanItems(rawKeyPoints, ownName: ownName, isEnglish: isEnglish),
            cleanItems(rawTodos, ownName: ownName, isEnglish: isEnglish)
        )
    }

    // MARK: 分割と整形

    /// 発言の行を `maxCharacters` 以内の塊に分ける。1 つの発言が長すぎるときも文の切れ目で分ける。
    private static func makeChunks(from lines: [String], maxCharacters: Int) -> [String] {
        var pieces: [String] = []
        for line in lines {
            if line.count <= maxCharacters {
                pieces.append(line)
            } else {
                pieces += splitLongLine(line, maxCharacters: maxCharacters)
            }
        }

        var chunks: [String] = []
        var current = ""
        for piece in pieces {
            if current.isEmpty {
                current = piece
            } else if current.count + 1 + piece.count <= maxCharacters {
                current += "\n" + piece
            } else {
                chunks.append(current)
                current = piece
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private static func splitLongLine(_ line: String, maxCharacters: Int) -> [String] {
        let delimiters: Set<Character> = ["。", "！", "？", ".", "!", "?", "、", ",", " "]
        var result: [String] = []
        var remaining = line[...]
        while remaining.count > maxCharacters {
            let limit = remaining.index(remaining.startIndex, offsetBy: maxCharacters)
            let window = remaining[..<limit]
            let cut: String.Index
            if let lastDelimiter = window.lastIndex(where: { delimiters.contains($0) }),
               remaining.distance(from: remaining.startIndex, to: lastDelimiter) >= maxCharacters / 3 {
                cut = remaining.index(after: lastDelimiter)
            } else {
                cut = limit
            }
            let part = String(remaining[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !part.isEmpty { result.append(part) }
            remaining = remaining[cut...]
        }
        let tail = String(remaining).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { result.append(tail) }
        return result
    }

    private static func splitInHalf(_ text: String) -> (String, String) {
        let midOffset = text.count / 2
        let midIndex = text.index(text.startIndex, offsetBy: midOffset)
        if let newline = text[..<midIndex].lastIndex(of: "\n"), newline > text.startIndex {
            return (String(text[..<newline]), String(text[text.index(after: newline)...]))
        }
        if let newline = text[midIndex...].firstIndex(of: "\n"), text.index(after: newline) < text.endIndex {
            return (String(text[..<newline]), String(text[text.index(after: newline)...]))
        }
        return (String(text[..<midIndex]), String(text[midIndex...]))
    }

    /// 先頭の箇条書き記号や末尾のゴミ、「なし」だけの要素を取り除き、重複を消す。
    private static func cleanItems(_ items: [String], ownName: String?, isEnglish: Bool) -> [String] {
        let emptyPlaceholders: Set<String> = [
            "なし", "特になし", "ありません", "特にありません", "該当なし",
            "todoなし", "todoはありません", "宿題なし", "重要事項なし",
            "none", "n/a", "nothing", "no todos", "no action items", "nil", "null", "[]",
        ]

        var cleaned: [String] = []
        for raw in items {
            var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // 先頭に箇条書きの記号やチェックボックスが付いていたら外す。
            let prefixes = ["- [ ] ", "- [x] ", "-[ ] ", "• ", "・", "- ", "* ", "□ ", "■ "]
            var strippedPrefix = true
            while strippedPrefix {
                strippedPrefix = false
                for prefix in prefixes where text.hasPrefix(prefix) {
                    text.removeFirst(prefix.count)
                    text = text.trimmingCharacters(in: .whitespaces)
                    strippedPrefix = true
                }
            }
            // モデルの出力に閉じ括弧のゴミが混ざることがあるので落とす。
            while let bad = ["」],", "\"],", "],", "\"}"].first(where: { text.hasSuffix($0) }) {
                text.removeLast(bad.count)
                text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !isEnglish, text.hasPrefix("私が：") || text.hasPrefix("私：") {
                if let colon = text.firstIndex(of: "：") {
                    let body = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    text = body.isEmpty ? "" : (ownName.map { "\($0)：\(body)" } ?? body)
                }
            }
            guard !text.isEmpty else { continue }

            let normalized = text
                .trimmingCharacters(in: CharacterSet(charactersIn: "。.・（）()\"'「」 "))
                .lowercased()
            guard !normalized.isEmpty, !emptyPlaceholders.contains(normalized) else { continue }
            cleaned.append(text)
        }
        return deduplicated(cleaned)
    }

    private static func deduplicated(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { item in
            let key = item.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "。. "))
            return seen.insert(key).inserted
        }
    }
}
#endif
