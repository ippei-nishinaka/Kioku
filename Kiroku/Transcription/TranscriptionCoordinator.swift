import AppKit

/// 動画の文字起こしと話者分離、サマリーの作成を、1 本ずつ順番に裏で行う。
///
/// 1. 音声トラックを 16kHz モノラルの WAV に書き出す（Mac の音とマイクは別のトラック）
/// 2. 映像に映った文字を読み、固有名詞などを聞き取りのヒントとして集める（ScreenVocabulary）
/// 3. それぞれを文字起こしする（SpeechEngine）。あとで画面の語の聞き違いを読みの近さで直す（VocabularyCorrector）
/// 4. Mac の音（会議の相手）を話者分離し（SpeakerDiarizer）、登録済みの声紋と照らして名前をつける
/// 5. マイクの発言は「自分」にする。スピーカーの音をマイクが拾った分（同じ時刻・ほぼ同じ文）は捨てる
/// 6. 重要事項と TODO のサマリーを作る（TranscriptSummarizer / Apple Intelligence）
/// 7. 動画の横に `.transcript.json` として保存する
@MainActor
final class TranscriptionCoordinator: ObservableObject {

    static let shared = TranscriptionCoordinator()

    struct Job: Equatable {
        var phase: String
        /// 0〜1。分からないときは nil。
        var progress: Double?
    }

    /// 処理中・順番待ちの動画。
    @Published private(set) var jobs: [URL: Job] = [:]

    /// サマリーだけを作成・再作成している動画。
    @Published private(set) var summarizing: Set<URL> = []

    private var queue: [(url: URL, automatic: Bool)] = []
    private var current: (url: URL, task: Task<Void, Never>)?
    private var summaryTasks: [URL: Task<Void, Never>] = [:]

    private init() {}

    func job(for url: URL) -> Job? {
        jobs[url.standardizedFileURL]
    }

    func isSummarizing(_ url: URL) -> Bool {
        summarizing.contains(url.standardizedFileURL)
    }

    /// 既存の文字起こしからサマリーだけを作る（または作り直す）。
    func summarize(_ url: URL) {
        let key = url.standardizedFileURL
        guard jobs[key] == nil, summaryTasks[key] == nil,
              let snapshot = HistoryStore.shared.loadTranscript(for: key),
              !snapshot.segments.isEmpty
        else { return }

        summarizing.insert(key)
        summaryTasks[key] = Task { [weak self] in
            guard let self else { return }
            defer {
                self.summaryTasks[key] = nil
                self.summarizing.remove(key)
                TranscriptWindowController.reload(for: key)
            }
            do {
                let summary = try await TranscriptSummarizer.summarize(snapshot)
                // 作っている間に話者の名前などが変わっていても消さないよう、最新の文字起こしに載せて保存する。
                if var latest = HistoryStore.shared.loadTranscript(for: key) {
                    latest.summary = summary
                    HistoryStore.shared.saveTranscript(latest, for: key)
                }
            } catch is CancellationError {
                return
            } catch {
                AlertPresenter.showError(error, title: "サマリーを作成できませんでした")
            }
        }
    }

    func cancelSummary(_ url: URL) {
        let key = url.standardizedFileURL
        summaryTasks[key]?.cancel()
        summaryTasks[key] = nil
        summarizing.remove(key)
    }

    /// 収録を終えたあとに呼ぶ（文字起こしすると決めた収録だけ）。音声のない収録は飛ばす。
    func transcribeAfterRecording(_ url: URL) {
        if let info = HistoryStore.shared.recordingInfo(for: url), !info.hasSystemAudio, !info.hasMicrophone {
            return
        }
        enqueue(url, automatic: true)
    }

    /// エディタや文字起こしのウィンドウから呼ぶ。
    func transcribe(_ url: URL) {
        enqueue(url, automatic: false)
    }

    func cancel(_ url: URL) {
        let key = url.standardizedFileURL
        queue.removeAll { $0.url == key }
        if current?.url == key {
            current?.task.cancel()
        }
        jobs[key] = nil
    }

    private func enqueue(_ url: URL, automatic: Bool) {
        let key = url.standardizedFileURL
        guard jobs[key] == nil else { return }
        cancelSummary(key)
        jobs[key] = Job(phase: "順番待ち", progress: nil)
        queue.append((key, automatic))
        runNextIfIdle()
    }

    private func runNextIfIdle() {
        guard current == nil, !queue.isEmpty else { return }
        let next = queue.removeFirst()
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let transcript = try await self.run(next.url)
                HistoryStore.shared.saveTranscript(transcript, for: next.url)
                // 終わったことは、履歴の印とメニューバーの「文字起こし」で分かる（お知らせは出さない）。
                self.finish(next.url)
            } catch is CancellationError {
                self.finish(next.url)
            } catch {
                self.finish(next.url)
                if next.automatic {
                    MeetingPromptPresenter.show(
                        kind: .notice,
                        title: "文字起こしできませんでした",
                        message: error.localizedDescription,
                        symbolName: "exclamationmark.triangle",
                        buttons: [.init(title: "閉じる") {}]
                    )
                } else {
                    AlertPresenter.showError(error, title: "文字起こしできませんでした")
                }
            }
        }
        current = (next.url, task)
    }

    private func finish(_ url: URL) {
        jobs[url] = nil
        current = nil
        TranscriptWindowController.reload(for: url)
        runNextIfIdle()
    }

    private func update(_ url: URL, phase: String, progress: Double?) {
        guard jobs[url] != nil else { return }
        jobs[url] = Job(phase: phase, progress: progress)
    }

    // MARK: - 処理の中身

    private func run(_ url: URL) async throws -> Transcript {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Kiroku-Transcription-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        update(url, phase: "音声を取り出しています", progress: nil)
        let tracks = try await AudioTrackExtractor.extract(
            from: url,
            info: HistoryStore.shared.recordingInfo(for: url),
            into: directory
        )
        let audible = tracks.filter { !$0.isSilent }
        guard !audible.isEmpty else { throw TranscriptionError.noAudio }

        // 画面に映った固有名詞・用語を集め、聞き取りのヒントにする（全体の 0〜10%）。
        var notes: [String] = []
        var vocabulary: [String]?
        if Preferences.usesScreenVocabulary {
            update(url, phase: "画面の文字を読み取っています", progress: 0)
            do {
                vocabulary = try await ScreenVocabulary.collect(from: url) { [weak self] fraction in
                    Task { @MainActor in
                        self?.update(url, phase: "画面の文字を読み取っています", progress: fraction * 0.10)
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                notes.append("画面の文字を読み取れなかったため、聞き取りのヒントなしで文字起こししました。\(error.localizedDescription)")
            }
        }

        // 文字起こし（全体の 10〜75%）。
        let language = Preferences.transcriptionLanguage
        var phrasesByRole: [AudioTrackRole: [RecognizedPhrase]] = [:]
        for (index, track) in audible.enumerated() {
            try Task.checkCancellation()
            let label = track.role == .microphone ? "自分の声" : (track.role == .system ? "相手の声" : "音声")
            let base = Double(index) / Double(audible.count)
            let span = 1 / Double(audible.count)
            update(url, phase: "\(label)を文字起こししています", progress: 0.10 + base * 0.65)
            phrasesByRole[track.role] = try await SpeechEngine.transcribe(
                track.url,
                duration: track.duration,
                language: language,
                vocabulary: vocabulary ?? []
            ) { [weak self] fraction in
                Task { @MainActor in
                    self?.update(url, phase: "\(label)を文字起こししています", progress: 0.10 + (base + fraction * span) * 0.65)
                }
            }
        }

        // 相手側（自分のマイク以外）を話者分離する。
        var diarization: DiarizationOutput?
        let remoteTrack = audible.first { $0.role != .microphone }
        if let remoteTrack, Preferences.separatesSpeakers {
            if let reason = SpeakerDiarizer.unavailableReason {
                notes.append(reason)
            } else {
                update(url, phase: "話者を聞き分けています", progress: 0.75)
                do {
                    diarization = try await SpeakerDiarizer.diarize(remoteTrack.url) { [weak self] fraction in
                        Task { @MainActor in
                            self?.update(url, phase: "話者を聞き分けています", progress: 0.75 + fraction * 0.15)
                        }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    notes.append(error.localizedDescription)
                }
            }
        }

        let engine = SpeechEngine.name + (diarization != nil ? " + \(SpeakerDiarizer.engineName)" : "")
        var transcript = Self.assemble(
            microphone: phrasesByRole[.microphone] ?? [],
            remote: phrasesByRole[.system] ?? phrasesByRole[.mixed] ?? [],
            remoteIsMixed: remoteTrack?.role == .mixed,
            hasMicrophoneTrack: tracks.contains { $0.role == .microphone },
            diarization: diarization,
            language: language,
            engine: engine,
            notes: notes
        )
        transcript.vocabulary = vocabulary
        // 画面の語の聞き違いを、読みの近さで直す（SpeechTranscriber は語のヒントを反映しないため）。
        if let vocabulary {
            let entries = VocabularyCorrector.entries(for: vocabulary)
            for index in transcript.segments.indices {
                transcript.segments[index].text = VocabularyCorrector.correct(transcript.segments[index].text, using: entries).text
            }
        }

        // 英語の発言に日本語訳をつける（Issue #33）。翻訳の言語データが入っていなければ、
        // 文字起こしの画面の「英語に訳をつける」から入れてもらう（ダウンロードの確認は画面がないと出せない）。
        #if canImport(Translation) && compiler(>=6.2)
        if #available(macOS 26, *), Preferences.translatesEnglish, !TranscriptTranslator.pendingIndices(in: transcript).isEmpty {
            try Task.checkCancellation()
            update(url, phase: "英語の発言を訳しています", progress: 0.88)
            do {
                _ = try await TranscriptTranslator.translateIfInstalled(&transcript)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                transcript.notes.append("英語の発言を訳せませんでした。\(error.localizedDescription)")
            }
        }
        #endif

        if Preferences.summarizesTranscript, !transcript.segments.isEmpty, TranscriptSummarizer.isAvailable {
            try Task.checkCancellation()
            update(url, phase: "サマリーを作っています", progress: 0.90)
            do {
                transcript.summary = try await TranscriptSummarizer.summarize(transcript) { [weak self] fraction in
                    Task { @MainActor in
                        self?.update(url, phase: "サマリーを作っています", progress: 0.90 + fraction * 0.10)
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                transcript.notes.append(error.localizedDescription)
            }
        }

        return transcript
    }

    // MARK: - 組み立て

    static func assemble(
        microphone: [RecognizedPhrase],
        remote: [RecognizedPhrase],
        remoteIsMixed: Bool,
        hasMicrophoneTrack: Bool,
        diarization: DiarizationOutput?,
        language: TranscriptionLanguage,
        engine: String,
        notes: [String]
    ) -> Transcript {
        // 相手側の話者分離の結果。最初に話した順に「話者 1, 2, …」と番号をつける。
        var speakerSpans: [Transcript.SpeakerSpan]?
        var labelForKey: [String: String] = [:]
        if let diarization, !diarization.segments.isEmpty {
            let sorted = diarization.segments.sorted { $0.start < $1.start }
            var keyFor: [String: String] = [:]
            for segment in sorted where keyFor[segment.speaker] == nil {
                keyFor[segment.speaker] = "speaker-\(keyFor.count + 1)"
            }
            labelForKey = Dictionary(uniqueKeysWithValues: keyFor.map { ($1, $0) })
            speakerSpans = sorted.map { .init(speakerKey: keyFor[$0.speaker]!, start: $0.start, end: $0.end) }
        }

        let segments = TranscriptAssembler.segments(microphone: microphone, remote: remote, spans: speakerSpans ?? [])
        let used = Set(segments.map(\.speakerKey))

        var speakers: [Transcript.Speaker] = []
        if used.contains(TranscriptAssembler.ownKey) {
            speakers.append(.init(key: TranscriptAssembler.ownKey, name: Preferences.ownSpeakerName, isMe: true))
        }
        if used.contains(TranscriptAssembler.remoteKey) {
            speakers.append(.init(
                key: TranscriptAssembler.remoteKey,
                name: hasMicrophoneTrack && !remoteIsMixed ? "相手" : "話者",
                isMe: false
            ))
        }
        var matched: Set<UUID> = []
        for number in 1...max(labelForKey.count, 1) {
            let key = "speaker-\(number)"
            guard used.contains(key), let label = labelForKey[key] else { continue }
            var speaker = Transcript.Speaker(key: key, name: "話者 \(number)", isMe: false, embedding: diarization?.speakers[label], voiceprintID: nil)
            // 登録済みの声紋と一致すれば、その名前にする（同じ声紋を 2 人に使わない）。
            if let embedding = speaker.embedding,
               let (voiceprint, _) = VoiceprintStore.shared.bestMatch(for: embedding, excluding: matched) {
                speaker.name = voiceprint.name
                speaker.voiceprintID = voiceprint.id
                matched.insert(voiceprint.id)
            }
            speakers.append(speaker)
        }

        return Transcript(
            speakers: speakers,
            segments: segments,
            language: language.rawValue,
            engine: engine,
            createdAt: Date(),
            notes: notes,
            speakerSpans: speakerSpans
        )
    }
}
