import AVFoundation
import CoreGraphics
import Vision

/// 動画に映った文字（共有された資料・画面）を OCR で読み、文字起こしのヒントにする語を集める（Issue #29）。
///
/// 音声認識は、固有名詞・製品名・専門用語・略語を聞き違えやすい。会議で話す言葉は画面にも映っていることが多いので、
/// その語を「この会議で出てきそうな語」として音声認識に渡し（SFSpeechRecognizer の `contextualStrings` など）、
/// 文字起こしのあとには、読みがほぼ同じなのに字が違うところを画面の語に直す（VocabularyCorrector）。
///
/// 1. 一定の間隔でフレームを取り出す（長い動画でも最大 `maxSampledFrames` 枚）
/// 2. 前に読んだフレームとほとんど変わらないもの（同じスライドのまま、など）は読まない
/// 3. 読んだ行から、英字の固有名詞・略語、カタカナ語、漢字の複合語を拾う
/// 4. 映っていたフレームの数と語の種類で順位をつけ、上位 `limit` 語を返す
enum ScreenVocabulary {

    /// 音声認識に渡す語の上限。SFSpeechRecognizer は 100 語程度までを勧めている。
    static let limit = 100

    private static let maxSampledFrames = 180
    private static let minimumInterval: Double = 4
    /// 実際に OCR するフレームの上限（変わらないフレームは数えない）。
    private static let maxRecognizedFrames = 90

    /// - Parameter progress: 0〜1。
    /// - Returns: 順位の高い順の語。映像がなければ空。
    static func collect(from url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> [String] {
        let asset = AVURLAsset(url: url)
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty else { return [] }
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { return [] }

        let interval = max(minimumInterval, duration / Double(maxSampledFrames))
        let times = stride(from: min(1, duration / 2), to: duration, by: interval).map { $0 }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        // 小さい文字も読めるよう、縮めすぎない。
        generator.maximumSize = CGSize(width: 2560, height: 2560)
        let tolerance = CMTime(seconds: interval / 2, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        var tally = Tally()
        var lastThumbnail: [UInt8]?
        var recognized = 0
        for (index, seconds) in times.enumerated() {
            try Task.checkCancellation()
            progress(Double(index) / Double(times.count))
            guard recognized < maxRecognizedFrames else { break }

            let image: CGImage
            do {
                image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
            } catch {
                continue
            }
            let thumbnail = thumbnailPixels(of: image)
            if let lastThumbnail, let thumbnail, difference(lastThumbnail, thumbnail) < 3 { continue }
            lastThumbnail = thumbnail
            recognized += 1

            let lines = try await recognizeLines(in: image)
            tally.add(Set(lines.flatMap(candidates(in:))))
        }
        progress(1)
        return tally.ranked(limit: limit)
    }

    // MARK: - 語の候補

    enum Kind {
        /// 英字の略語・大文字の混ざった語・数字を含む語（API、ServiceNow、iOS、GPT-4 など）。聞き違えやすい。
        case latinSpecial
        /// 英字の大文字で始まる語や、それが並んだ名前（Claude Code など）。
        case latinCapitalized
        /// カタカナ語（3 文字以上）。
        case katakana
        /// 漢字の複合語。2 文字はありふれた語が多いので低く見る。
        case kanji(length: Int)

        /// 何枚のフレームに映っていれば使うか。ありふれた 2 文字の漢字語は、1 枚だけなら使わない。
        var minimumFrames: Int {
            if case .kanji(let length) = self, length < 3 { return 2 }
            return 1
        }

        var weight: Double {
            switch self {
            case .latinSpecial:           return 3
            case .katakana:               return 2.5
            case .latinCapitalized:       return 2
            case .kanji(let length):      return length >= 3 ? 2 : 1
            }
        }
    }

    struct Candidate: Hashable {
        let text: String
        let weight: Double
        let minimumFrames: Int

        static func == (a: Candidate, b: Candidate) -> Bool { a.text == b.text }
        func hash(into hasher: inout Hasher) { hasher.combine(text) }
    }

    /// 1 行から語の候補を拾う。
    static func candidates(in line: String) -> [Candidate] {
        var result: [Candidate] = []
        func add(_ text: String, _ kind: Kind) {
            let text = text.trimmingCharacters(in: CharacterSet(charactersIn: "・ー-.'&+ "))
            guard text.count >= 2, text.count <= 30, !stopWords.contains(text.lowercased()) else { return }
            result.append(Candidate(text: text, weight: kind.weight, minimumFrames: kind.minimumFrames))
        }

        // 英字の語。大文字で始まる語が続いていれば、まとめて名前としても拾う（最大 3 語）。
        var run: [String] = []
        func flushRun() {
            if run.count >= 2 { add(run.suffix(3).joined(separator: " "), .latinCapitalized) }
            run = []
        }
        var lastEnd: String.Index?
        for match in line.matches(of: latinWord) {
            let word = String(match.output)
            if let lastEnd, line[lastEnd..<match.range.lowerBound] != " " { flushRun() }
            lastEnd = match.range.upperBound

            if looksRandom(word) {
                flushRun()
            } else if isSpecialLatin(word) {
                add(word, .latinSpecial)
                run.append(word)
            } else if word.first?.isUppercase == true, word.count >= 3 {
                add(word, .latinCapitalized)
                run.append(word)
            } else {
                flushRun()
            }
        }
        flushRun()

        for match in line.matches(of: katakanaRun) where match.output.count >= 3 {
            add(String(match.output), .katakana)
        }
        for match in line.matches(of: kanjiRun) {
            // 数字のあとの漢字（3日前・10回視聴 の「日前」「回視聴」）は単位なので使わない。
            if match.range.lowerBound > line.startIndex,
               line[line.index(before: match.range.lowerBound)].isNumber { continue }
            add(String(match.output), .kanji(length: match.output.count))
        }
        return result
    }

    /// 略語（API）、途中に大文字がある語（ServiceNow・iOS）、英字と数字が混ざった語（GPT-4・Q3）。
    private static func isSpecialLatin(_ word: String) -> Bool {
        let letters = word.filter(\.isLetter)
        guard letters.count >= 1 else { return false }
        let hasDigit = word.contains(where: \.isNumber)
        let uppercase = letters.filter(\.isUppercase).count
        if hasDigit { return letters.count >= 1 && word.count >= 2 }
        if uppercase == letters.count { return letters.count >= 2 && letters.count <= 8 }
        return word.dropFirst().contains(where: \.isUppercase)
    }

    /// 動画の ID やファイル名のような、意味のない文字の並び（TNnJXboMILc）や、
    /// OCR の読み違い（UserulLinK）。大文字のかたまりが 3 つ以上あるか、長くて数字と大文字小文字が混ざるもの。
    private static func looksRandom(_ word: String) -> Bool {
        var segments = 0
        var previousUpper = false
        for character in word where character.isLetter {
            if character.isUppercase && !previousUpper { segments += 1 }
            previousUpper = character.isUppercase
        }
        if segments >= 3 { return true }
        let hasDigit = word.contains(where: \.isNumber)
        let hasLower = word.contains(where: \.isLowercase)
        return word.count >= 8 && hasDigit && hasLower && segments >= 1
    }

    nonisolated(unsafe) private static let latinWord = #/[A-Za-z0-9][A-Za-z0-9]*(?:[.\-+&'][A-Za-z0-9]+)*/#
    nonisolated(unsafe) private static let katakanaRun = #/[ァ-ヺー・]+/#
    nonisolated(unsafe) private static let kanjiRun = #/[一-龯々〆ヶ]{2,8}/#

    /// ありふれた語や、アプリの画面（メニュー・会議アプリのボタン）によく出る語。ヒントにしても意味がない。
    private static let stopWords: Set<String> = [
        // 英語
        "the", "and", "for", "with", "this", "that", "from", "you", "your", "are", "not", "all", "new", "file", "edit",
        "view", "window", "help", "go", "tools", "format", "insert", "share", "chat", "mute", "unmute", "video",
        "record", "recording", "leave", "end", "join", "more", "settings", "search", "home", "ok", "cancel",
        "am", "pm", "mon", "tue", "wed", "thu", "fri", "sat", "sun", "jpg", "png", "pdf", "www", "com", "http", "https",
        // カタカナ
        "ファイル", "ウィンドウ", "ヘルプ", "ツール", "フォーマット", "ミュート", "ビデオ", "チャット", "レコーディング",
        "ホーム", "メニュー", "ボタン", "リアクション", "セキュリティ", "アプリ", "ブラウザ", "タブ", "ページ",
        "キャンセル", "ダウンロード", "アップロード", "コピー", "ペースト", "オン", "オフ",
        // 漢字
        "表示", "編集", "挿入", "書式", "検索", "設定", "共有", "参加者", "退出", "終了", "画面共有", "画面",
        "今日", "明日", "昨日", "午前", "午後", "時間", "日時", "以上", "以下", "場合", "必要", "可能",
    ]

    // MARK: - 集計

    private struct Tally {
        private var frames: [String: Int] = [:]
        private var weights: [String: Double] = [:]
        private var minimumFrames: [String: Int] = [:]
        private var order: [String: Int] = [:]

        mutating func add(_ candidates: Set<Candidate>) {
            for candidate in candidates {
                frames[candidate.text, default: 0] += 1
                weights[candidate.text] = max(weights[candidate.text] ?? 0, candidate.weight)
                minimumFrames[candidate.text] = min(minimumFrames[candidate.text] ?? .max, candidate.minimumFrames)
                if order[candidate.text] == nil { order[candidate.text] = order.count }
            }
        }

        /// 映っていたフレームの数（多く出る語ほど話題の中心）× 語の種類の重み。
        /// フレーム数は対数にして、ずっと映っている画面の端の語ばかりにならないようにする。
        func ranked(limit: Int) -> [String] {
            frames.keys
                .filter { frames[$0]! >= minimumFrames[$0]! }
                .map { text in (text, (1 + log2(Double(frames[text]!))) * weights[text]!) }
                .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : order[$0.0]! < order[$1.0]! }
                .prefix(limit)
                .map(\.0)
        }
    }

    // MARK: - OCR

    /// 確からしい行だけを返す。
    private static func recognizeLines(in image: CGImage) async throws -> [String] {
        try await Task.detached(priority: .utility) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = TextRecognizer.languages
            // ごく小さい文字（ステータスバーの時計など）は読まない。速くもなる。
            request.minimumTextHeight = 0.012
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            return (request.results ?? []).compactMap { observation in
                guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.5 else { return nil }
                return candidate.string
            }
        }.value
    }

    // MARK: - フレームの変化

    private static let thumbnailWidth = 32
    private static let thumbnailHeight = 20

    /// フレームを小さなグレースケールにしたもの。前のフレームと比べて、変わったかを見る。
    private static func thumbnailPixels(of image: CGImage) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: thumbnailWidth * thumbnailHeight)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: thumbnailWidth,
                height: thumbnailHeight,
                bitsPerComponent: 8,
                bytesPerRow: thumbnailWidth,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: thumbnailWidth, height: thumbnailHeight))
            return true
        }
        return drawn ? pixels : nil
    }

    /// 2 つの縮小画像の明るさの差の平均（0〜255）。
    private static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        let total = zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return Double(total) / Double(a.count)
    }
}
