import Foundation

/// 話者分離の結果。
struct DiarizationOutput: Decodable {
    struct Segment: Decodable {
        let speaker: String
        let start: Double
        let end: Double
    }
    let segments: [Segment]
    /// 話者ごとの声紋（256 次元の埋め込みベクトル）。
    let speakers: [String: [Float]]
}

/// 同梱の補助ツール（Contents/Helpers/shotter-diarize、FluidAudio）を呼んで話者分離する。
///
/// FluidAudio は外部パッケージで macOS 14 以降が必要なため、アプリ本体には組み込まず別のプロセスにしている。
/// 初回だけモデル（約 280MB）を Hugging Face からダウンロードする。音声そのものはどこにも送らない。
enum SpeakerDiarizer {

    static let engineName = "FluidAudio（Sortformer + WeSpeaker）"

    static var helperURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/shotter-diarize")
    }

    /// この Mac で話者分離が使えるか。使えなければその理由。
    static var unavailableReason: String? {
        guard #available(macOS 14, *) else { return "話者分離には macOS 14 以降が必要です" }
        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else {
            return "話者分離の補助ツールが見つかりません（ビルド時に作られていない可能性があります）"
        }
        return nil
    }

    /// - Parameters:
    ///   - knownSpeakers: すでに分かっている話者（名前 → 声紋）。近い区間はその名前で返す。残りは「N1」「N2」…の新しい話者になる。
    ///   - progress: 0〜1。
    static func diarize(
        _ audioURL: URL,
        knownSpeakers: [String: [Float]] = [:],
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> DiarizationOutput {
        if let reason = unavailableReason { throw TranscriptionError.diarizerFailed(reason) }

        let outputURL = audioURL.deletingLastPathComponent().appendingPathComponent("diarization.json")
        let process = Process()
        process.executableURL = helperURL
        process.arguments = [audioURL.path, outputURL.path]
        if !knownSpeakers.isEmpty {
            let knownURL = audioURL.deletingLastPathComponent().appendingPathComponent("known-speakers.json")
            try JSONEncoder().encode(knownSpeakers).write(to: knownURL, options: .atomic)
            process.arguments! += ["--known", knownURL.path]
        }
        let errorPipe = Pipe()
        process.standardError = errorPipe
        process.standardOutput = FileHandle.nullDevice

        // 進み具合（「progress 3 17」）と最後のエラー（「error ...」）を stderr から拾う。
        let lastError = LockedString()
        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: " ")
                if parts.first == "progress", parts.count == 3, let done = Double(parts[1]), let total = Double(parts[2]), total > 0 {
                    progress(done / total)
                } else if parts.first == "error" {
                    lastError.value = String(line.dropFirst("error ".count))
                }
            }
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                process.terminationHandler = { _ in continuation.resume() }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            process.terminate()
        }
        errorPipe.fileHandleForReading.readabilityHandler = nil
        try Task.checkCancellation()

        guard process.terminationStatus == 0 else {
            throw TranscriptionError.diarizerFailed(lastError.value ?? "終了コード \(process.terminationStatus)")
        }
        let data = try Data(contentsOf: outputURL)
        return try JSONDecoder().decode(DiarizationOutput.self, from: data)
    }
}

/// stderr を読むスレッドと待つ側で共有する文字列。
private final class LockedString: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: String?

    var value: String? {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}
