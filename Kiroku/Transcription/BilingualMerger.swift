import Foundation

/// 日本語の会議にまじる英語を拾う（Issue #34）。
///
/// 同じ音声を日本語と英語のモデルに同時に聞かせると、
/// - 日本語のモデルは英語の部分を飛ばす（または意味のないカタカナにする）
/// - 英語のモデルは英語の部分だけ高い確信度（0.8〜1.0）で聞き取り、日本語の部分はローマ字のような低い確信度（0.3 以下）になる
/// ので、英語のモデルが続けて自信をもって聞き取れた部分だけを、日本語の結果に差し込む（重なる日本語の結果より自信があるときだけ置き換える）。
enum BilingualMerger {

    /// この確信度より低い語があると、英語の並びはそこで切れる。
    static let tokenThreshold = 0.45
    /// 英語の並びとして採る、確信度の平均の下限。
    static let runThreshold = 0.7
    /// 英語の並びとして採る、英字の語の数の下限（1 語だけの「OK」などは日本語のモデルに任せる）。
    static let minimumWords = 2
    /// 語の間がこれ以上空いたら、別の並びにする。
    static let maximumGap = 1.5
    /// 英語の並びの最初の語は、前の無音まで含んだ長い時刻になることがあるので、この長さまでに縮める。
    static let maximumLeadingWord = 0.6

    /// 英語として差し込んだ区間。
    struct Region: Equatable {
        var start: Double
        var end: Double
    }

    /// - Parameters:
    ///   - primary: 主の言語（日本語）の結果。
    ///   - secondary: 2 つめの言語（英語）の結果。
    /// - Returns: 主の言語の結果に、英語の部分を差し込んで時刻の順に並べたもの。
    static func merge(primary: [RecognizedPhrase], secondary: [RecognizedPhrase]) -> [RecognizedPhrase] {
        let runs = confidentRuns(in: secondary.flatMap(\.tokens))
        guard !runs.isEmpty else { return primary }
        let primaryTokens = primary.flatMap(\.tokens)

        // 重なる日本語の語のほうが自信があれば、英語は差し込まない。
        let accepted = runs.filter { run in
            let region = region(of: run)
            let overlapped = primaryTokens.filter { replaces(region, $0) }
            guard !overlapped.isEmpty else { return true }
            return meanConfidence(run) > meanConfidence(overlapped)
        }
        guard !accepted.isEmpty else { return primary }
        let regions = accepted.map(region(of:))

        var result: [RecognizedPhrase] = []
        for phrase in primary {
            result += split(phrase, around: regions)
        }
        for run in accepted {
            if let phrase = makePhrase(run) { result.append(phrase) }
        }
        return result.sorted { $0.start < $1.start }
    }

    /// 英語のモデルが続けて自信をもって聞き取れた語の並び。
    static func confidentRuns(in tokens: [RecognizedToken]) -> [[RecognizedToken]] {
        var runs: [[RecognizedToken]] = []
        var current: [RecognizedToken] = []

        func close() {
            if words(in: current) >= minimumWords, meanConfidence(current) >= runThreshold {
                runs.append(current)
            }
            current = []
        }

        for token in tokens.sorted(by: { $0.start < $1.start }) {
            let isConfident = (token.confidence ?? 0) >= tokenThreshold
            if !isConfident {
                close()
                continue
            }
            if let last = current.last, token.start - last.end > maximumGap {
                close()
            }
            current.append(token)
        }
        close()
        return runs
    }

    private static func region(of run: [RecognizedToken]) -> Region {
        let first = run.first!
        return Region(start: max(first.start, first.end - maximumLeadingWord), end: run.last!.end)
    }

    /// 英語の区間に置き換えられる日本語の語か。
    /// - 語の終わりが区間の中にあるもの。日本語のモデルは英語を飛ばすとき、そのあとの語の時刻を英語の始めまで
    ///   伸ばすことがあるので、始めではなく終わりで見る。
    /// - 区間のすぐ前後（1 秒以内）の英字だけの語。日本語のモデルが英語を聞き崩したもの（「 reve」「 complete」など）。
    private static func replaces(_ region: Region, _ token: RecognizedToken) -> Bool {
        if token.end > region.start && token.end <= region.end + 0.3 { return true }
        let isLatin = token.text.contains { $0.isLetter } && token.text.allSatisfy { $0.isASCII }
        return isLatin && token.start < region.end + 1.0 && token.end > region.start - 1.0
    }

    /// 日本語の 1 区切りから英語の区間に置き換わる語を除き、英語の区間の前後で区切り直す。
    private static func split(_ phrase: RecognizedPhrase, around regions: [Region]) -> [RecognizedPhrase] {
        guard !phrase.tokens.isEmpty else {
            // 語の時刻がない（古いエンジン）。区切りごと英語の区間に収まるものだけ落とす。
            let covered = regions.contains { phrase.start >= $0.start - 0.15 && phrase.end <= $0.end + 0.15 }
            return covered ? [] : [phrase]
        }
        var groups: [[RecognizedToken]] = []
        var current: [RecognizedToken] = []
        for var token in phrase.tokens {
            if regions.contains(where: { replaces($0, token) }) {
                if !current.isEmpty { groups.append(current); current = [] }
                continue
            }
            // 英語の区間にかかって始まる語は、区間の終わりから始まることにする（時刻の順を崩さないため）。
            if let region = regions.first(where: { token.start < $0.end && token.end > $0.end }) {
                token.start = region.end
            }
            if let last = current.last, regions.contains(where: { last.end <= $0.start + 0.15 && token.start >= $0.end - 0.15 }) {
                groups.append(current)
                current = []
            }
            current.append(token)
        }
        if !current.isEmpty { groups.append(current) }
        return groups.compactMap(makePhrase)
    }

    private static func makePhrase(_ tokens: [RecognizedToken]) -> RecognizedPhrase? {
        guard let first = tokens.first, let last = tokens.last else { return nil }
        let text = tokens.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        var trimmed = tokens
        if let head = trimmed.first {
            trimmed[0].text = String(head.text.drop { $0.isWhitespace })
        }
        return RecognizedPhrase(start: first.start, end: last.end, text: text, tokens: trimmed)
    }

    private static func meanConfidence(_ tokens: [RecognizedToken]) -> Double {
        guard !tokens.isEmpty else { return 0 }
        return tokens.map { $0.confidence ?? 0 }.reduce(0, +) / Double(tokens.count)
    }

    private static func words(in tokens: [RecognizedToken]) -> Int {
        tokens.filter { $0.text.contains { $0.isASCII && $0.isLetter } }.count
    }
}
