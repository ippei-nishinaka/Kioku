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
            .appendingPathComponent("Shotter-Transcription-\(UUID().uuidString)", isDirectory: true)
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
        var speakers: [Transcript.Speaker] = []
        var segments: [Transcript.Segment] = []
        var speakerSpans: [Transcript.SpeakerSpan]?

        // 相手側。話者分離の結果と時間がいちばん重なる話者にする。
        if let diarization, !diarization.segments.isEmpty {
            // 最初に話した順に「話者 1, 2, …」と番号をつける。
            var order: [String] = []
            for segment in diarization.segments.sorted(by: { $0.start < $1.start }) where !order.contains(segment.speaker) {
                order.append(segment.speaker)
            }
            let keyFor = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, "speaker-\($0 + 1)") })
            speakerSpans = diarization.segments
                .sorted { $0.start < $1.start }
                .map { .init(speakerKey: keyFor[$0.speaker]!, start: $0.start, end: $0.end) }

            // エンジンは話者が替わっても間が短いと 1 区切りにするので、単語ごとに話者を決めて区切り直す。
            for phrase in remote {
                let fallback = dominantSpeaker(start: phrase.start, end: phrase.end, in: diarization.segments) ?? order[0]
                guard !phrase.tokens.isEmpty else {
                    segments.append(.init(start: phrase.start, end: phrase.end, speakerKey: keyFor[fallback]!, text: phrase.text))
                    continue
                }
                var runs: [(speaker: String, tokens: [RecognizedToken])] = []
                for token in phrase.tokens {
                    let speaker = dominantSpeaker(start: token.start, end: token.end, in: diarization.segments) ?? runs.last?.speaker ?? fallback
                    if runs.last?.speaker == speaker {
                        runs[runs.count - 1].tokens.append(token)
                    } else {
                        runs.append((speaker, [token]))
                    }
                }
                // 1〜2 語だけ別の話者になったもの（相づちの誤判定が多い）は、前の話者に含める。
                runs = alignToPunctuation(mergeShortRuns(runs))
                for run in runs {
                    if let segment = makeSegment(run.tokens, speakerKey: keyFor[run.speaker]!) { segments.append(segment) }
                }
            }

            let used = Set(segments.map(\.speakerKey))
            var matched: Set<UUID> = []
            for (index, id) in order.enumerated() {
                let key = keyFor[id]!
                guard used.contains(key) else { continue }
                var speaker = Transcript.Speaker(
                    key: key,
                    name: "話者 \(index + 1)",
                    isMe: false,
                    embedding: diarization.speakers[id],
                    voiceprintID: nil
                )
                // 登録済みの声紋と一致すれば、その名前にする（同じ声紋を 2 人に使わない）。
                if let embedding = speaker.embedding,
                   let (voiceprint, _) = VoiceprintStore.shared.bestMatch(for: embedding, excluding: matched) {
                    speaker.name = voiceprint.name
                    speaker.voiceprintID = voiceprint.id
                    matched.insert(voiceprint.id)
                }
                speakers.append(speaker)
            }
        } else if !remote.isEmpty {
            let key = "remote"
            speakers.append(.init(key: key, name: hasMicrophoneTrack && !remoteIsMixed ? "相手" : "話者", isMe: false))
            segments += remote.map { .init(start: $0.start, end: $0.end, speakerKey: key, text: $0.text) }
        }

        // 自分（マイク）。スピーカーの音をマイクが拾っただけの部分（相手の発言と同じ時刻・ほぼ同じ言葉）は捨てる。
        let ownSegments = microphone.flatMap { removingEcho(from: $0, remote: remote) }
        if !ownSegments.isEmpty {
            speakers.insert(.init(key: "me", name: Preferences.ownSpeakerName, isMe: true), at: 0)
            segments += ownSegments
        }

        segments.sort { $0.start < $1.start }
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

    /// マイクの発言から、相手の声をマイクが拾っただけの部分を取り除き、残りを区切りにする。
    /// 単語の時刻があれば、相手の発言と同じ時刻の単語の並びが相手の文とよく似ているときだけ取り除く
    /// （同時に話していた自分の声は残す）。
    private static func removingEcho(from phrase: RecognizedPhrase, remote: [RecognizedPhrase]) -> [Transcript.Segment] {
        guard !phrase.tokens.isEmpty else {
            let isEcho = remote.contains { other in
                overlap(phrase.start, phrase.end, other.start, other.end) > 0.5 * (phrase.end - phrase.start)
                    && similarity(phrase.text, other.text) >= 0.6
            }
            return isEcho ? [] : [.init(start: phrase.start, end: phrase.end, speakerKey: "me", text: phrase.text)]
        }

        var dropped = Set<Int>()
        for other in remote {
            // 区切りの範囲は後ろの無音まで含むことがあるので、単語の時刻があればそちらで範囲を決める。
            let otherStart = other.tokens.first?.start ?? other.start
            let otherEnd = other.tokens.last?.end ?? other.end
            guard overlap(phrase.start, phrase.end, otherStart, otherEnd) > 0 else { continue }
            let candidates = phrase.tokens.indices.filter { index in
                let middle = (phrase.tokens[index].start + phrase.tokens[index].end) / 2
                return middle >= otherStart - 0.3 && middle <= otherEnd + 0.3
            }
            guard !candidates.isEmpty else { continue }
            let heard = candidates.map { phrase.tokens[$0].text }.joined()
            if similarity(heard, other.text) >= 0.5 {
                dropped.formUnion(candidates)
            }
        }

        // 取り除いた部分と、1 秒以上の間で区切る。
        var groups: [[RecognizedToken]] = []
        var current: [RecognizedToken] = []
        for (index, token) in phrase.tokens.enumerated() {
            if dropped.contains(index) {
                if !current.isEmpty { groups.append(current); current = [] }
                continue
            }
            if let last = current.last, token.start - last.end >= 1.0 {
                groups.append(current)
                current = []
            }
            current.append(token)
        }
        if !current.isEmpty { groups.append(current) }
        return groups.compactMap { makeSegment($0, speakerKey: "me") }
    }

    private static func makeSegment(_ tokens: [RecognizedToken], speakerKey: String) -> Transcript.Segment? {
        let text = tokens.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        // 句読点だけ・空白だけのものは捨てる。
        guard let first = tokens.first, let last = tokens.last,
              text.contains(where: { $0.isLetter || $0.isNumber })
        else { return nil }
        return .init(start: first.start, end: last.end, speakerKey: speakerKey, text: text)
    }

    /// 前後を同じ話者に挟まれた、短い（2 語以下・1 秒未満）別の話者の並びを、前の話者に含める。
    private static func mergeShortRuns(_ runs: [(speaker: String, tokens: [RecognizedToken])]) -> [(speaker: String, tokens: [RecognizedToken])] {
        var result: [(speaker: String, tokens: [RecognizedToken])] = []
        for (index, run) in runs.enumerated() {
            let length = (run.tokens.last?.end ?? 0) - (run.tokens.first?.start ?? 0)
            let isShort = run.tokens.count <= 2 && length < 1.0
            let next = index + 1 < runs.count ? runs[index + 1].speaker : nil
            if isShort, let previous = result.last, previous.speaker == next {
                result[result.count - 1].tokens += run.tokens
            } else if let previous = result.last, previous.speaker == run.speaker {
                result[result.count - 1].tokens += run.tokens
            } else {
                result.append(run)
            }
        }
        return result
    }

    /// 話者の切り替わりを、近くの句読点（3 語以内）の直後へずらす。
    /// 話者分離の境目は 0.3 秒ほどずれるので、そのままだと「確 / 認します」のように語の途中で切れる。
    private static func alignToPunctuation(_ runs: [(speaker: String, tokens: [RecognizedToken])]) -> [(speaker: String, tokens: [RecognizedToken])] {
        let marks: Set<Character> = ["。", "！", "？", "!", "?", ".", "、", ","]
        func endsSentence(_ token: RecognizedToken) -> Bool {
            guard let last = token.text.trimmingCharacters(in: .whitespaces).last else { return false }
            return marks.contains(last)
        }

        var runs = runs
        for index in runs.indices.dropLast() {
            var previous = runs[index].tokens
            var next = runs[index + 1].tokens
            guard let last = previous.last, !endsSentence(last) else { continue }

            if let k = previous.indices.reversed().prefix(4).dropFirst().first(where: { endsSentence(previous[$0]) }) {
                // 前の話者の終わりのほうに句読点がある → そのあとを次の話者へ。
                next.insert(contentsOf: previous[(k + 1)...], at: 0)
                previous.removeSubrange((k + 1)...)
            } else if let j = next.indices.prefix(3).first(where: { endsSentence(next[$0]) }), j < next.count - 1 {
                // 次の話者の始めのほうに句読点がある → そこまでを前の話者へ。
                previous.append(contentsOf: next[...j])
                next.removeSubrange(...j)
            } else {
                continue
            }
            runs[index].tokens = previous
            runs[index + 1].tokens = next
        }
        return runs.filter { !$0.tokens.isEmpty }
    }

    /// その時間といちばん長く重なる話者。重ならなければ、2 秒以内でいちばん近い話者。
    private static func dominantSpeaker(start: Double, end: Double, in segments: [DiarizationOutput.Segment]) -> String? {
        var totals: [String: Double] = [:]
        for segment in segments {
            let shared = overlap(start, end, segment.start, segment.end)
            if shared > 0 { totals[segment.speaker, default: 0] += shared }
        }
        if let best = totals.max(by: { $0.value < $1.value }) { return best.key }

        func distance(_ segment: DiarizationOutput.Segment) -> Double {
            if segment.end < start { return start - segment.end }
            if segment.start > end { return segment.start - end }
            return 0
        }
        guard let nearest = segments.min(by: { distance($0) < distance($1) }), distance(nearest) <= 2 else { return nil }
        return nearest.speaker
    }

    static func overlap(_ a0: Double, _ a1: Double, _ b0: Double, _ b1: Double) -> Double {
        max(0, min(a1, b1) - max(a0, b0))
    }

    /// 2 つの文の似ている度合い（0〜1）。文字の 2-gram の Dice 係数。日本語でも使える。
    static func similarity(_ a: String, _ b: String) -> Double {
        func bigrams(_ text: String) -> [String: Int] {
            let characters = Array(text.filter { !$0.isWhitespace && !$0.isPunctuation }.lowercased())
            guard characters.count >= 2 else { return characters.isEmpty ? [:] : [String(characters): 1] }
            var counts: [String: Int] = [:]
            for index in 0..<(characters.count - 1) {
                counts[String(characters[index...index + 1]), default: 0] += 1
            }
            return counts
        }
        let x = bigrams(a)
        let y = bigrams(b)
        let total = x.values.reduce(0, +) + y.values.reduce(0, +)
        guard total > 0 else { return 0 }
        let shared = x.reduce(0) { $0 + min($1.value, y[$1.key] ?? 0) }
        return Double(2 * shared) / Double(total)
    }
}
