import AVFoundation
import Speech

/// 文字起こしの 1 区切り（話者はまだ決まっていない）。
struct RecognizedPhrase {
    var start: Double
    var end: Double
    var text: String
    /// 単語（に近い単位）ごとの時刻。並べると text になる。
    /// エンジンは間の短い発言をまとめて 1 区切りにするので、話者の切り替わりはこの単位で見る。
    var tokens: [RecognizedToken] = []
}

struct RecognizedToken {
    var start: Double
    var end: Double
    var text: String
}

enum TranscriptionError: LocalizedError {
    case noAudio
    case audioReadFailed(String)
    case unsupportedLanguage(String)
    case notAuthorized
    case recognizerUnavailable
    case diarizerFailed(String)

    var errorDescription: String? {
        switch self {
        case .noAudio:
            return "この動画には音声が入っていません。"
        case .audioReadFailed(let detail):
            return "動画から音声を取り出せませんでした。\(detail)"
        case .unsupportedLanguage(let language):
            return "この Mac では \(language) の文字起こしが使えません。"
        case .notAuthorized:
            return "音声認識が許可されていません。システム設定 > プライバシーとセキュリティ > 音声認識 で Shotter を許可してください。"
        case .recognizerUnavailable:
            return "音声認識が今は使えません。しばらくしてからもう一度お試しください。"
        case .diarizerFailed(let detail):
            return "話者分離に失敗しました。\(detail)"
        }
    }
}

/// Mac の中だけで文字起こしするエンジン。
/// macOS 26 以降は SpeechAnalyzer（長い音声向けの新しいモデル）、それより前は SFSpeechRecognizer を使う。
enum SpeechEngine {

    static var name: String {
        #if compiler(>=6.2)
        if #available(macOS 26, *) { return "Apple SpeechAnalyzer" }
        #endif
        return "Apple SFSpeechRecognizer"
    }

    /// - Parameters:
    ///   - vocabulary: 出てきそうな語（画面から拾った固有名詞など）。認識の候補が近いとき、この語のほうへ寄せる。
    ///   - progress: 0〜1。
    static func transcribe(
        _ url: URL,
        duration: Double,
        language: TranscriptionLanguage,
        vocabulary: [String] = [],
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [RecognizedPhrase] {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            return try await ModernSpeechEngine.transcribe(url, duration: duration, locale: language.locale, vocabulary: vocabulary, progress: progress)
        }
        #endif
        return try await LegacySpeechEngine.transcribe(url, duration: duration, locale: language.locale, vocabulary: vocabulary, progress: progress)
    }
}

// MARK: - macOS 26 以降

// SpeechAnalyzer は macOS 26 の SDK（Swift 6.2 以降に同梱）にしかないので、古い SDK ではビルドから外す。
#if compiler(>=6.2)
@available(macOS 26, *)
private enum ModernSpeechEngine {

    static func transcribe(
        _ url: URL,
        duration: Double,
        locale: Locale,
        vocabulary: [String],
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [RecognizedPhrase] {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw TranscriptionError.unsupportedLanguage(locale.identifier)
        }
        let transcriber = SpeechTranscriber(
            locale: supported,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )
        // 言語のモデルが入っていなければ入れる（初回だけ。システムが管理するので Shotter の容量にはならない）。
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }

        let file = try AVAudioFile(forReading: url)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        // 試した限り、SpeechTranscriber は語のヒントを渡しても結果が変わらない（DictationTranscriber は反映する）。
        // 将来効くようになったときのために渡しておき、聞き違いは VocabularyCorrector で直す。
        if !vocabulary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = vocabulary
            try await analyzer.setContext(context)
        }

        let collector = Task { () throws -> [RecognizedPhrase] in
            var phrases: [RecognizedPhrase] = []
            for try await result in transcriber.results {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                let start = result.range.start.seconds
                let end = CMTimeRangeGetEnd(result.range).seconds
                if duration > 0 { progress(min(1, end / duration)) }
                guard !text.isEmpty, start.isFinite, end.isFinite else { continue }
                phrases.append(RecognizedPhrase(start: start, end: end, text: text, tokens: tokens(of: result.text)))
            }
            return phrases
        }

        do {
            if let last = try await analyzer.analyzeSequence(from: file) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            collector.cancel()
            throw error
        }
        return try await collector.value
    }

    /// 結果の文字列を、時刻のついた単位に分ける。時刻のない部分（句読点など）は前の単位につなげる。
    private static func tokens(of text: AttributedString) -> [RecognizedToken] {
        var tokens: [RecognizedToken] = []
        for run in text.runs {
            let piece = String(text[run.range].characters)
            if let range = run[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self],
               range.start.seconds.isFinite, CMTimeRangeGetEnd(range).seconds.isFinite {
                tokens.append(RecognizedToken(start: range.start.seconds, end: CMTimeRangeGetEnd(range).seconds, text: piece))
            } else if !tokens.isEmpty {
                tokens[tokens.count - 1].text += piece
            }
        }
        return tokens
    }
}

#endif

// MARK: - macOS 13〜15

/// SFSpeechRecognizer は長い音声をまとめて渡すと途中で止まることがあるので、50 秒ずつに分けて渡す。
private enum LegacySpeechEngine {

    private static let chunkLength: Double = 50

    static func transcribe(
        _ url: URL,
        duration: Double,
        locale: Locale,
        vocabulary: [String],
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [RecognizedPhrase] {
        guard await requestAuthorization() else { throw TranscriptionError.notAuthorized }
        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            throw TranscriptionError.unsupportedLanguage(locale.identifier)
        }
        guard recognizer.isAvailable else { throw TranscriptionError.recognizerUnavailable }

        let directory = url.deletingLastPathComponent()
        var phrases: [RecognizedPhrase] = []
        var offset: Double = 0
        var index = 0
        while offset < duration {
            try Task.checkCancellation()
            let end = min(duration, offset + chunkLength)
            let chunkURL = directory.appendingPathComponent("chunk-\(index).wav")
            try AudioTrackExtractor.slice(url, from: offset, to: end, into: chunkURL)
            defer { try? FileManager.default.removeItem(at: chunkURL) }

            let chunkPhrases = try await recognize(chunkURL, with: recognizer, vocabulary: vocabulary)
            phrases += chunkPhrases.map {
                RecognizedPhrase(start: $0.start + offset, end: $0.end + offset, text: $0.text)
            }
            progress(min(1, end / max(duration, 1)))
            offset = end
            index += 1
        }
        return phrases
    }

    private static func requestAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private static func recognize(_ url: URL, with recognizer: SFSpeechRecognizer, vocabulary: [String]) async throws -> [RecognizedPhrase] {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.contextualStrings = vocabulary
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.taskHint = .dictation
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            recognizer.recognitionTask(with: request) { result, error in
                guard !resumed else { return }
                if let result, result.isFinal {
                    resumed = true
                    continuation.resume(returning: group(result.bestTranscription.segments))
                } else if let error {
                    resumed = true
                    // 無音の区切りでは「音声が見つからない」エラーになる。空として扱う。
                    let nsError = error as NSError
                    if nsError.domain == "kAFAssistantErrorDomain", [1110, 203].contains(nsError.code) {
                        continuation.resume(returning: [])
                    } else {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    /// 単語ごとの結果を、間が空いたところで区切ってひと続きの発言にする。
    private static func group(_ segments: [SFTranscriptionSegment]) -> [RecognizedPhrase] {
        var phrases: [RecognizedPhrase] = []
        for segment in segments {
            let start = segment.timestamp
            let end = segment.timestamp + segment.duration
            let needsSpace = segment.substring.first?.isASCII == true && phrases.last?.text.last?.isASCII == true
            let token = RecognizedToken(start: start, end: end, text: (needsSpace ? " " : "") + segment.substring)
            if var last = phrases.last, start - last.end < 0.8, end - last.start < 20 {
                last.text += token.text
                last.end = end
                last.tokens.append(token)
                phrases[phrases.count - 1] = last
            } else {
                phrases.append(RecognizedPhrase(start: start, end: end, text: segment.substring, tokens: [RecognizedToken(start: start, end: end, text: segment.substring)]))
            }
        }
        return phrases
    }
}
