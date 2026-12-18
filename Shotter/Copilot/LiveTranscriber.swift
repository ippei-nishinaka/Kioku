import AVFoundation
import CoreMedia
import Speech

/// 収録中の音声をその場で文字起こしして、「ここまでの発言」を `Transcript` の形でためる。
///
/// 自分の声（マイク）と相手の声（システム音声）を別々の SpeechAnalyzer に流し、「自分／相手」を付ける。
/// 相手の声がスピーカーからマイクに回り込んだ分は、収録後の文字起こしと同じ似ている度合いで落とす。
/// 相手が複数人のときは、相手の音声をためて、約 20〜30 秒ごとに直近の約 10 分を話者分離にかけ直し、
/// 聞き分けた結果を発言に反映する（最初の結果が出るまでは「相手」ひとまとめ）。
/// SpeechAnalyzer は macOS 26 以降なので、それより前では何もしない。
@MainActor
final class LiveTranscriber: ObservableObject {

    static let shared = LiveTranscriber()

    static var isSupported: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26, *) { return true }
        #endif
        return false
    }

    /// ここまでの発言（話し終えていない最新の部分も含む）。
    @Published private(set) var transcript = LiveTranscriber.emptyTranscript()
    /// 収録中で、文字起こしが動いているか。
    @Published private(set) var isActive = false
    /// 動かせなかった理由（言語モデルが入れられない、など）。
    @Published private(set) var failure: String?
    /// 収録を始めた時刻。
    private(set) var startDate: Date?

    private var finals: [(isMe: Bool, phrase: RecognizedPhrase)] = []
    private var volatileMe: RecognizedPhrase?
    private var volatileOther: RecognizedPhrase?
    private var pipeline: AnyObject?
    /// 画面でつけた話者の名前。
    private var speakerNames: [String: String] = [:]
    /// 登録済みの声紋と一致して、自動でついた名前。
    private var autoNames: [String: String] = [:]
    private var voiceprintIDs: [String: UUID] = [:]
    private var spans: [LiveSpan] = []
    private var spanEmbeddings: [String: [Float]] = [:]
    private var nextSpeakerIndex = 1
    private var archive: LiveAudioArchive?
    private var separationLoop: Task<Void, Never>?
    /// 話者の聞き分けが動かせなかったときの理由。
    @Published private(set) var separationNote: String?

    private init() {}

    private static func emptyTranscript() -> Transcript {
        Transcript(
            speakers: [
                .init(key: "me", name: Preferences.ownSpeakerName, isMe: true),
                .init(key: "other", name: "相手", isMe: false),
            ],
            segments: [], language: Preferences.transcriptionLanguage.rawValue,
            engine: "Apple SpeechAnalyzer（収録中）", createdAt: Date()
        )
    }

    // MARK: - 収録との接続

    /// 収録の開始前に呼ぶ。返したハンドラへ、収録で受け取った音声をそのまま渡す。
    /// 使えない（設定で切っている・macOS 26 より前・音声を録らない）ときは nil。
    func begin(recordsSystemAudio: Bool, recordsMicrophone: Bool) -> (@Sendable (CMSampleBuffer, RecordingAudioTrack) -> Void)? {
        end()
        guard Preferences.liveTranscription, recordsSystemAudio || recordsMicrophone else { return nil }
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            finals = []
            volatileMe = nil
            volatileOther = nil
            speakerNames = [:]
            autoNames = [:]
            voiceprintIDs = [:]
            spans = []
            spanEmbeddings = [:]
            nextSpeakerIndex = 1
            separationNote = nil
            failure = nil
            startDate = Date()
            transcript = Self.emptyTranscript()

            let archive = LiveAudioArchive()
            let pipeline = LivePipeline(locale: Preferences.transcriptionLanguage.locale, archive: archive) { [weak self] isMe, phrase, isFinal in
                Task { @MainActor in self?.receive(isMe: isMe, phrase: phrase, isFinal: isFinal) }
            } onFailure: { [weak self] message in
                Task { @MainActor in self?.failure = message }
            }
            self.pipeline = pipeline
            self.archive = archive
            isActive = true
            pipeline.prepare()
            startSeparationLoop()
            return { sampleBuffer, track in pipeline.feed(sampleBuffer, track: track) }
        }
        #endif
        return nil
    }

    /// 収録の終わりに呼ぶ。ためた発言は、次に収録を始めるまで残す。
    func end() {
        #if compiler(>=6.2)
        if #available(macOS 26, *), let pipeline = pipeline as? LivePipeline {
            pipeline.finish()
        }
        #endif
        pipeline = nil
        separationLoop?.cancel()
        separationLoop = nil
        archive?.discard()
        archive = nil
        isActive = false
    }

    // MARK: - 話者の聞き分け

    private func startSeparationLoop() {
        guard Preferences.separatesSpeakers, let archive else { return }
        if let reason = SpeakerDiarizer.unavailableReason {
            separationNote = reason
            return
        }
        separationLoop = Task { [weak self] in
            var lastDuration = 0.0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard !Task.isCancelled, let self else { return }
                // 前の解析が終わってから、音声が 8 秒以上増えていたら、次の解析をする。
                let duration = archive.duration
                guard duration - lastDuration >= 8 else { continue }
                lastDuration = duration
                await self.separateOnce(archive)
            }
        }
    }

    private func separateOnce(_ archive: LiveAudioArchive) async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Shotter-LiveSeparation-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        guard let snapshot = archive.snapshotWAV(lastSeconds: 600, into: directory) else { return }
        do {
            let output = try await SpeakerDiarizer.diarize(snapshot.url, knownSpeakers: spanEmbeddings) { _ in }
            guard isActive else { return }
            applySeparation(output, offset: snapshot.offset)
            separationNote = nil
        } catch is CancellationError {
            return
        } catch {
            separationNote = "話者の聞き分けができませんでした。\(error.localizedDescription)"
        }
    }

    private func applySeparation(_ output: DiarizationOutput, offset: Double) {
        let merged = LiveSpeakerSeparation.merge(previous: spans, output: output, offset: offset, nextIndex: &nextSpeakerIndex)
        spans = merged.spans
        for (label, key) in merged.keyForLabel {
            guard let embedding = output.speakers[label] else { continue }
            // すでに分かっている話者は、これまでの声紋と今回のものを混ぜて、少しずつ安定させる。
            if let old = spanEmbeddings[key], old.count == embedding.count {
                spanEmbeddings[key] = VoiceprintStore.normalized(zip(old, embedding).map(+))
            } else {
                spanEmbeddings[key] = embedding
            }
        }
        // 登録済みの声紋と一致すれば、その名前にする（同じ声紋を 2 人に使わない）。
        var matched = Set(voiceprintIDs.values)
        for (key, embedding) in spanEmbeddings where autoNames[key] == nil && speakerNames[key] == nil {
            if let (voiceprint, _) = VoiceprintStore.shared.bestMatch(for: embedding, excluding: matched) {
                autoNames[key] = voiceprint.name
                voiceprintIDs[key] = voiceprint.id
                matched.insert(voiceprint.id)
            }
        }
        rebuild()
    }

    /// 認識結果を、。！？!? や「. 」の区切りで一文ごとに分ける。時間は文字数の割合で割り振る。
    static func sentences(of phrase: RecognizedPhrase) -> [RecognizedPhrase] {
        let characters = Array(phrase.text)
        var pieces: [String] = []
        var current = ""
        for (index, character) in characters.enumerated() {
            current.append(character)
            let isTerminator = "。！？!?".contains(character)
                || (character == "." && (index + 1 == characters.count || characters[index + 1] == " "))
            if isTerminator {
                pieces.append(current)
                current = ""
            }
        }
        if !current.isEmpty { pieces.append(current) }

        let trimmed = pieces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard trimmed.count > 1 else { return [phrase] }

        let total = Double(trimmed.reduce(0) { $0 + $1.count })
        var offset = 0.0
        return trimmed.map { text in
            let start = phrase.start + (phrase.end - phrase.start) * offset / total
            offset += Double(text.count)
            let end = phrase.start + (phrase.end - phrase.start) * offset / total
            return RecognizedPhrase(start: start, end: end, text: text)
        }
    }

    /// 話者の名前を変える。ここまでの発言と、これからの発言に反映される。
    /// - Parameter registersVoiceprint: 声紋を覚えて、次の会議から自動でこの名前にする。
    func rename(_ key: String, to name: String, registersVoiceprint: Bool = false) {
        speakerNames[key] = name
        if registersVoiceprint, let embedding = spanEmbeddings[key] {
            voiceprintIDs[key] = VoiceprintStore.shared.register(name: name, embedding: embedding, existingID: voiceprintIDs[key])
        }
        rebuild()
    }

    private func receive(isMe: Bool, phrase: RecognizedPhrase, isFinal: Bool) {
        if isFinal {
            finals.append((isMe, phrase))
            if isMe { volatileMe = nil } else { volatileOther = nil }
        } else if isMe {
            volatileMe = phrase
        } else {
            volatileOther = phrase
        }
        rebuild()
    }

    private func rebuild() {
        var mine = finals.filter(\.isMe).map(\.phrase)
        var others = finals.filter { !$0.isMe }.map(\.phrase)
        if let volatileMe { mine.append(volatileMe) }
        if let volatileOther { others.append(volatileOther) }

        // 相手の声がマイクに回り込んだ分は、同じ時間に似た内容がある自分の発言として落とす。
        mine = mine.filter { phrase in
            !others.contains { other in
                TranscriptionCoordinator.overlap(phrase.start, phrase.end, other.start, other.end) > 0.5 * (phrase.end - phrase.start)
                    && TranscriptionCoordinator.similarity(phrase.text, other.text) >= 0.6
            }
        }

        // 一文ごとに行を分ける。話している途中の文は、最後の行として伸びていく。
        // 相手の文は、話者分離の結果があれば時間のいちばん重なる話者に、なければ「相手」にする。
        let otherSentences = others.flatMap { Self.sentences(of: $0) }.map { sentence in
            (LiveSpeakerSeparation.speaker(start: sentence.start, end: sentence.end, in: spans) ?? "other", sentence)
        }
        var next = transcript
        next.segments = (mine.flatMap { Self.sentences(of: $0) }.map { ("me", $0) } + otherSentences)
            .sorted { $0.1.start < $1.1.start }
            .map { Transcript.Segment(start: $0.1.start, end: $0.1.end, speakerKey: $0.0, text: $0.1.text) }

        var speakers: [Transcript.Speaker] = [.init(key: "me", name: Preferences.ownSpeakerName, isMe: true)]
        let used = Set(otherSentences.map(\.0))
        if used.contains("other") || used.isEmpty {
            speakers.append(.init(key: "other", name: speakerNames["other"] ?? "相手", isMe: false))
        }
        for key in used.filter({ $0 != "other" }).sorted(by: { LiveSpeakerSeparation.number(of: $0) < LiveSpeakerSeparation.number(of: $1) }) {
            speakers.append(.init(
                key: key,
                name: speakerNames[key] ?? autoNames[key] ?? "話者 \(LiveSpeakerSeparation.number(of: key))",
                isMe: false,
                embedding: spanEmbeddings[key],
                voiceprintID: voiceprintIDs[key]
            ))
        }
        next.speakers = speakers
        transcript = next
    }
}

// MARK: - 音声の処理（macOS 26 以降）

#if compiler(>=6.2)

/// 収録の開始時刻を決める（自分と相手の音声で、同じ時間軸にそろえるため）。
@available(macOS 26, *)
private final class LiveOrigin: @unchecked Sendable {
    private let lock = NSLock()
    private var origin: CMTime?

    func offset(of time: CMTime) -> CMTime {
        lock.lock(); defer { lock.unlock() }
        if origin == nil { origin = time }
        return CMTimeSubtract(time, origin!)
    }
}

@available(macOS 26, *)
final class LivePipeline: @unchecked Sendable {

    typealias PhraseHandler = @Sendable (_ isMe: Bool, _ phrase: RecognizedPhrase, _ isFinal: Bool) -> Void

    private let me: LiveSource
    private let other: LiveSource

    private let onFailure: @Sendable (String) -> Void
    private var tasks: [Task<Void, Never>] = []

    init(locale: Locale, archive: LiveAudioArchive, onPhrase: @escaping PhraseHandler, onFailure: @escaping @Sendable (String) -> Void) {
        let origin = LiveOrigin()
        me = LiveSource(locale: locale, origin: origin) { onPhrase(true, $0, $1) }
        other = LiveSource(locale: locale, origin: origin, archive: archive) { onPhrase(false, $0, $1) }
        self.onFailure = onFailure
    }

    /// 言語のモデルの用意と、解析の開始。用意ができるまでに届いた音声はためておく。
    func prepare() {
        for source in [me, other] {
            tasks.append(Task { [onFailure] in
                do {
                    try await source.prepare()
                } catch {
                    onFailure("収録中の文字起こしを始められませんでした。\(error.localizedDescription)")
                }
            })
        }
    }

    func feed(_ sampleBuffer: CMSampleBuffer, track: RecordingAudioTrack) {
        switch track {
        case .microphone: me.feed(sampleBuffer)
        case .system:     other.feed(sampleBuffer)
        }
    }

    func finish() {
        Task {
            await me.finish()
            await other.finish()
        }
        tasks.forEach { $0.cancel() }
    }
}

/// 1 つの音声（自分、または相手）の SpeechAnalyzer。
@available(macOS 26, *)
private final class LiveSource: @unchecked Sendable {

    private let locale: Locale
    private let archive: LiveAudioArchive?
    private let origin: LiveOrigin
    private let onPhrase: @Sendable (RecognizedPhrase, Bool) -> Void

    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let input: AsyncStream<AnalyzerInput>
    private let continuation: AsyncStream<AnalyzerInput>.Continuation

    /// 以下は lock で守る（音声は収録のキューから、準備は別のタスクから触る）。
    private let lock = NSLock()
    private var targetFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var pending: [(AVAudioPCMBuffer, CMTime)] = []
    private var lastEnd: Double = 0
    private var results: Task<Void, Never>?

    /// 準備ができるまでためておく音声の上限（これを超えた分は捨てる）。
    private static let pendingLimit = 8_000

    init(locale: Locale, origin: LiveOrigin, archive: LiveAudioArchive? = nil, onPhrase: @escaping @Sendable (RecognizedPhrase, Bool) -> Void) {
        self.archive = archive
        self.locale = locale
        self.origin = origin
        self.onPhrase = onPhrase
        transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            // 途中の結果をすぐ出し（volatile）、精度より速さを優先する（fast）。表示の遅れを減らすため。
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
        analyzer = SpeechAnalyzer(modules: [transcriber])
        (input, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
    }

    func prepare() async throws {
        guard await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil else {
            throw TranscriptionError.unsupportedLanguage(locale.identifier)
        }
        // 言語のモデルが入っていなければ入れる（初回だけ）。
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw TranscriptionError.recognizerUnavailable
        }

        let transcriber = transcriber
        let onPhrase = onPhrase
        results = Task {
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    let start = result.range.start.seconds
                    let end = CMTimeRangeGetEnd(result.range).seconds
                    guard !text.isEmpty, start.isFinite, end.isFinite else { continue }
                    onPhrase(RecognizedPhrase(start: start, end: end, text: text), result.isFinal)
                }
            } catch {}
        }

        try await analyzer.start(inputSequence: input)

        activate(format)
    }

    /// 準備の間にたまった音声を、順番を崩さないよう lock を持ったまま流してから、以降の音声を直接流す。
    private func activate(_ format: AVAudioFormat) {
        lock.lock(); defer { lock.unlock() }
        targetFormat = format
        let queued = pending
        pending = []
        for (buffer, time) in queued { send(buffer, at: time, format: format) }
    }

    func feed(_ sampleBuffer: CMSampleBuffer) {
        guard let buffer = Self.pcmBuffer(from: sampleBuffer) else { return }
        let time = origin.offset(of: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))

        lock.lock(); defer { lock.unlock() }
        guard let format = targetFormat else {
            if pending.count < Self.pendingLimit { pending.append((buffer, time)) }
            return
        }
        send(buffer, at: time, format: format)
    }

    func finish() async {
        continuation.finish()
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        await results?.value
    }

    /// lock を持った状態で呼ぶ。
    private func send(_ buffer: AVAudioPCMBuffer, at time: CMTime, format: AVAudioFormat) {
        guard let converted = convert(buffer, to: format) else { return }
        let seconds = time.seconds
        archive?.append(converted, atSeconds: seconds)
        // 音が途切れて届かなかった時間があっても、解析の時間軸がずれないよう開始時刻を渡す。
        // 時刻が戻ってしまうとき（重なり）は、前の続きとして渡す。
        if seconds.isFinite, seconds >= lastEnd - 0.05 {
            continuation.yield(AnalyzerInput(buffer: converted, bufferStartTime: time))
            lastEnd = seconds + Double(converted.frameLength) / converted.format.sampleRate
        } else {
            continuation.yield(AnalyzerInput(buffer: converted))
            lastEnd += Double(converted.frameLength) / converted.format.sampleRate
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
        }
        guard let converter else { return nil }

        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1_024
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }

        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        return status == .error || output.frameLength == 0 ? nil : output
    }

    private static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList
        )
        return status == noErr ? buffer : nil
    }
}

#endif
