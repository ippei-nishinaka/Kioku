import Foundation

/// 文字起こしの中の、画面から拾った語（ScreenVocabulary）の聞き違いを、読みの近さで直す（Issue #29）。
///
/// macOS 26 の SpeechTranscriber は `contextualStrings` を受け取っても結果が変わらない（DictationTranscriber は
/// 反映するが、会話の音声だと大半を落とすので使えない）。そこで文字起こしのあとに、読み（ローマ字）が
/// 画面の語とほぼ同じなのに字が違うところを、画面の語に置き換える。
///
///     ローストーフ（rosutofu） → ローストビーフ（rosutobifu）
///     木更ぎ企画（kisaragikikaku） → 如月企画（kisaragikikaku）
///
/// 読みは CFStringTokenizer で単語に分けて得る。単語の切れ目にそろえて置き換えるので、語の途中では切らない。
/// 英字の語は読みを比べられないので対象にしない。
enum VocabularyCorrector {

    struct Entry {
        let word: String
        let reading: [UInt8]
    }

    /// 置き換えに使う語。読みが短い語や 2 文字の漢字語は、ありふれた語を書き換えてしまいやすいので使わない。
    static func entries(for vocabulary: [String]) -> [Entry] {
        vocabulary.compactMap { word in
            guard !word.contains(where: { $0.isASCII && $0.isLetter }) else { return nil }
            let isShortKanji = word.count <= 2 && word.allSatisfy { !isKana($0) }
            guard !isShortKanji else { return nil }
            let reading = tokens(of: word).flatMap(\.reading)
            guard reading.count >= 6 else { return nil }
            return Entry(word: word, reading: reading)
        }
    }

    /// - Returns: 直した文と、直した数。
    static func correct(_ text: String, using entries: [Entry]) -> (text: String, count: Int) {
        guard !entries.isEmpty else { return (text, 0) }
        let tokens = tokens(of: text)
        guard !tokens.isEmpty else { return (text, 0) }

        struct Match {
            let first: Int
            let last: Int
            let entry: Entry
            let distance: Int
            let lengthGap: Int
        }
        var matches: [Match] = []
        for first in tokens.indices where !tokens[first].isParticle {
            var reading: [UInt8] = []
            for last in first..<min(tokens.count, first + 5) {
                if last > first, tokens[last].range.location != NSMaxRange(tokens[last - 1].range) { break }
                guard !tokens[last].reading.isEmpty else { break }
                reading += tokens[last].reading
                guard !tokens[last].isParticle else { continue }

                for entry in entries {
                    let gap = abs(reading.count - entry.reading.count)
                    guard gap <= 3, reading.first == entry.reading.first else { continue }
                    let allowed = max(1, entry.reading.count / 4)
                    guard let distance = editDistance(reading, entry.reading, limit: allowed) else { continue }
                    matches.append(Match(first: first, last: last, entry: entry, distance: distance, lengthGap: gap))
                }
            }
        }

        // 近いものから、重ならないように選ぶ。
        let nsText = text as NSString
        var taken = IndexSet()
        var chosen: [(range: NSRange, word: String)] = []
        for match in matches.sorted(by: {
            ($0.distance, $0.lengthGap, -$0.entry.reading.count) < ($1.distance, $1.lengthGap, -$1.entry.reading.count)
        }) {
            let span = IndexSet(integersIn: match.first...match.last)
            guard taken.intersection(span).isEmpty else { continue }
            let start = tokens[match.first].range.location
            let range = NSRange(location: start, length: NSMaxRange(tokens[match.last].range) - start)
            let surface = nsText.substring(with: range)
            // すでに画面の語のとおり（またはそれを含む）なら触らない。
            guard !surface.contains(match.entry.word), !match.entry.word.contains(surface) else { continue }
            // 濁点・半濁点だけの違いは、OCR の読み違い（ピ と ビ）のことが多いので、聞き取ったほうを残す。
            guard withoutVoicingMarks(surface) != withoutVoicingMarks(match.entry.word) else { continue }
            taken.formUnion(span)
            chosen.append((range, match.entry.word))
        }

        let result = NSMutableString(string: text)
        for item in chosen.sorted(by: { $0.range.location > $1.range.location }) {
            result.replaceCharacters(in: item.range, with: item.word)
        }
        return (result as String, chosen.count)
    }

    // MARK: - 単語と読み

    private struct Token {
        let range: NSRange
        /// 小文字のローマ字（a〜z）だけ。長音は表さない（ロースト → rosuto）。
        let reading: [UInt8]
        /// ひらがなだけの語（助詞・送りがななど）。置き換える範囲の端にはしない。
        let isParticle: Bool
    }

    private static func tokens(of text: String) -> [Token] {
        let string = text as CFString
        let length = CFStringGetLength(string)
        guard length > 0,
              let tokenizer = CFStringTokenizerCreate(nil, string, CFRange(location: 0, length: length),
                                                      kCFStringTokenizerUnitWordBoundary, Locale(identifier: "ja") as CFLocale)
        else { return [] }

        var result: [Token] = []
        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let nsRange = NSRange(location: range.location, length: range.length)
            let surface = (text as NSString).substring(with: nsRange)
            let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String ?? ""
            let reading = latin.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                .unicodeScalars.filter { $0.value >= 0x61 && $0.value <= 0x7A }
                .map { UInt8($0.value) }
            let isParticle = !surface.isEmpty && surface.unicodeScalars.allSatisfy { (0x3041...0x309F).contains($0.value) }
            result.append(Token(range: nsRange, reading: reading, isParticle: isParticle))
        }
        return result
    }

    private static func withoutVoicingMarks(_ text: String) -> String {
        String(String.UnicodeScalarView(text.decomposedStringWithCanonicalMapping.unicodeScalars.filter {
            $0.value != 0x3099 && $0.value != 0x309A
        }))
    }

    private static func isKana(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { (0x3041...0x30FF).contains($0.value) }
    }

    /// レーベンシュタイン距離。`limit` を超えると分かったら nil。
    private static func editDistance(_ a: [UInt8], _ b: [UInt8], limit: Int) -> Int? {
        if abs(a.count - b.count) > limit { return nil }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...max(1, a.count) where !a.isEmpty {
            current[0] = i
            var rowMinimum = current[0]
            for j in 1...max(1, b.count) where !b.isEmpty {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
                rowMinimum = min(rowMinimum, current[j])
            }
            if rowMinimum > limit { return nil }
            swap(&previous, &current)
        }
        let distance = previous[b.count]
        return distance <= limit ? distance : nil
    }
}
