import Foundation
#if canImport(Translation) && compiler(>=6.2)
import Translation
#endif

/// 英語の発言に日本語訳をつける（Issue #33）。Apple の翻訳（端末の中で訳す）を使う。
enum TranscriptTranslator {

    static let source = Locale.Language(identifier: "en")
    static let target = Locale.Language(identifier: "ja")

    /// 訳がつけられないときの理由（macOS 26 より前）。
    static var unavailableReason: String? {
        #if canImport(Translation) && compiler(>=6.2)
        if #available(macOS 26, *) { return nil }
        #endif
        return "日本語訳は macOS 26 以降で使えます。"
    }

    /// 訳をつける区切り（英語で、まだ訳がないもの）の位置。
    static func pendingIndices(in transcript: Transcript) -> [Int] {
        transcript.segments.indices.filter {
            transcript.segments[$0].translation == nil && transcript.segments[$0].isEnglish
        }
    }

    #if canImport(Translation) && compiler(>=6.2)
    /// 翻訳用の言語データが入っていて、画面なしで訳せるか（macOS 26 以降）。
    @available(macOS 26, *)
    static func isInstalled() async -> Bool {
        await LanguageAvailability().status(from: source, to: target) == .installed
    }

    /// まだ訳のない英語の区切りに訳をつける。訳した数を返す。
    @available(macOS 26, *)
    static func translate(
        _ transcript: inout Transcript,
        using session: TranslationSession,
        progress: ((Double) -> Void)? = nil
    ) async throws -> Int {
        let pending = pendingIndices(in: transcript)
        guard !pending.isEmpty else { return 0 }
        var done = 0
        // まとめて渡すと速いが、進み具合を出すため 40 件ずつに分ける。
        for start in stride(from: 0, to: pending.count, by: 40) {
            try Task.checkCancellation()
            let chunk = Array(pending[start..<min(start + 40, pending.count)])
            let requests = chunk.map {
                TranslationSession.Request(sourceText: transcript.segments[$0].text, clientIdentifier: String($0))
            }
            for response in try await session.translations(from: requests) {
                guard let id = response.clientIdentifier, let index = Int(id), transcript.segments.indices.contains(index) else { continue }
                let text = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    transcript.segments[index].translation = text
                    done += 1
                }
            }
            progress?(Double(min(start + 40, pending.count)) / Double(pending.count))
        }
        return done
    }

    /// 言語データが入っていれば、画面なしで訳をつける（文字起こしの直後に使う）。
    /// 入っていなければ何もせず false を返す（文字起こしの画面の「英語に訳をつける」から入れてもらう）。
    @available(macOS 26, *)
    static func translateIfInstalled(_ transcript: inout Transcript, progress: ((Double) -> Void)? = nil) async throws -> Bool {
        guard await isInstalled() else { return false }
        let session = TranslationSession(installedSource: source, target: target)
        _ = try await translate(&transcript, using: session, progress: progress)
        return true
    }
    #endif
}
