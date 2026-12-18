#if DEBUG
import AppKit

extension DebugSupport {

    /// ウィンドウの中身を PNG に書き出す。
    @MainActor
    static func writePNG(of window: NSWindow?, to url: URL) {
        guard let view = window?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            log("書き出せません: \(url.lastPathComponent)")
            return
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        log("書き出しました: \(url.lastPathComponent)")
    }

    /// `--debug-transcribe <動画>` で文字起こし・話者分離・サマリー作成を通しで行い、結果を stderr に出して終了する。
    @MainActor
    static func runTranscriptionAndQuit() {
        guard let index = CommandLine.arguments.firstIndex(of: "--debug-transcribe"),
              CommandLine.arguments.indices.contains(index + 1)
        else { NSApp.terminate(nil); return }
        let url = URL(fileURLWithPath: CommandLine.arguments[index + 1]).standardizedFileURL

        Task { @MainActor in
            let started = Date()
            let coordinator = TranscriptionCoordinator.shared
            coordinator.transcribe(url)
            var lastPhase = ""
            while let job = coordinator.job(for: url) {
                if job.phase != lastPhase {
                    log("… \(job.phase)")
                    lastPhase = job.phase
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            if let transcript = HistoryStore.shared.loadTranscript(for: url) {
                log("エンジン: \(transcript.engine)  所要: \(Int(Date().timeIntervalSince(started))) 秒")
                log("話者: " + transcript.speakers.map { "\($0.key)=\($0.name)\($0.voiceprintID != nil ? "(声紋一致)" : "")" }.joined(separator: ", "))
                for note in transcript.notes { log("注意: \(note)") }
                if let vocabulary = transcript.vocabulary {
                    log("画面から拾った語（\(vocabulary.count)）: " + vocabulary.joined(separator: ", "))
                }
                log(transcript.exported(as: .text, title: "test"))
            } else {
                log("文字起こしの結果がありません")
            }
            NSApp.terminate(nil)
        }
    }

    /// `--debug-summarize <動画|--synthetic> [出力先フォルダ]` で、文字起こしからサマリーを作成して出力し、
    /// 出力先フォルダがあれば文字起こしウィンドウの各状態を PNG に書き出して終了する（元の `.transcript.json` は書き換えない）。
    @MainActor
    static func runSummarizeAndQuit() {
        guard let index = CommandLine.arguments.firstIndex(of: "--debug-summarize"),
              CommandLine.arguments.indices.contains(index + 1)
        else { NSApp.terminate(nil); return }

        let target = CommandLine.arguments[index + 1]
        let folder: URL? = CommandLine.arguments.indices.contains(index + 2)
            ? URL(fileURLWithPath: CommandLine.arguments[index + 2])
            : nil

        Task { @MainActor in
            defer { NSApp.terminate(nil) }
            if let folder {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }

            log("要約エンジン: \(TranscriptSummarizer.engineName)  利用可否: \(TranscriptSummarizer.unavailableReason ?? "利用可能")")

            let videoURL: URL
            let transcriptURL: URL
            let originalData: Data?
            var tempDirectory: URL?

            if target == "--synthetic" {
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("Shotter-DebugSummary-\(UUID().uuidString)", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                tempDirectory = dir
                videoURL = dir.appendingPathComponent("261217100000 週次プロダクト定例.mov")
                try? Data().write(to: videoURL)
                transcriptURL = HistoryStore.shared.transcriptURL(for: videoURL)
                originalData = nil

                let synthetic = Transcript(
                    speakers: [
                        .init(key: "me", name: "自分", isMe: true),
                        .init(key: "speaker-1", name: "田中", isMe: false),
                        .init(key: "speaker-2", name: "佐藤", isMe: false),
                    ],
                    segments: [
                        .init(start: 4, end: 16, speakerKey: "me", text: "今週の定例を始めます。来週12月25日のバージョン1.4リリースに向けて、各担当の進捗と残りの課題を確認したいです。"),
                        .init(start: 18, end: 34, speakerKey: "speaker-1", text: "バックエンドのAPI改修は昨日すべてマージしました。ただ、ピーク時の負荷テストがまだなので、水曜日の夕方までに負荷テストを実施してSlackに結果を共有します。"),
                        .init(start: 36, end: 51, speakerKey: "speaker-2", text: "設定画面と文字起こし画面のデザイン調整はあと1件だけ残っています。木曜日の午前中にはプルリクエストを出せる見込みです。"),
                        .init(start: 53, end: 68, speakerKey: "me", text: "ありがとうございます。ではリリース日は予定どおり12月25日で確定します。私の方で今日中にリリースノートの下書きを作って共有します。"),
                        .init(start: 70, end: 82, speakerKey: "speaker-1", text: "あと、ステージング環境の証明書が来月15日に切れるので、年内に更新手順を確認しておきます。"),
                    ],
                    language: "ja-JP",
                    engine: "Apple SpeechAnalyzer + FluidAudio",
                    createdAt: Date(),
                    notes: []
                )
                HistoryStore.shared.saveTranscript(synthetic, for: videoURL)
            } else {
                videoURL = URL(fileURLWithPath: target).standardizedFileURL
                transcriptURL = HistoryStore.shared.transcriptURL(for: videoURL)
                originalData = try? Data(contentsOf: transcriptURL)
            }

            defer {
                if let tempDirectory {
                    try? FileManager.default.removeItem(at: tempDirectory)
                } else if let originalData {
                    try? originalData.write(to: transcriptURL, options: .atomic)
                } else {
                    try? FileManager.default.removeItem(at: transcriptURL)
                }
            }

            guard var transcript = HistoryStore.shared.loadTranscript(for: videoURL) else {
                log("文字起こしが見つかりません: \(transcriptURL.path)")
                return
            }

            if let folder, !CommandLine.arguments.contains("--debug-transcript-summary-collapsed") {
                var withoutSummary = transcript
                withoutSummary.summary = nil
                HistoryStore.shared.saveTranscript(withoutSummary, for: videoURL)
                TranscriptWindowController.show(for: videoURL)
                try? await Task.sleep(nanoseconds: 600_000_000)
                writePNG(of: NSApp.windows.first { $0.title == "文字起こし" }, to: folder.appendingPathComponent("transcript-before-summary.png"))
            }

            let started = Date()
            do {
                let summary = try await TranscriptSummarizer.summarize(transcript)
                log(String(format: "所要: %.2f 秒", Date().timeIntervalSince(started)))
                log("重要事項 (\(summary.keyPoints.count) 件):")
                for item in summary.keyPoints { log("  • \(item)") }
                log("TODO (\(summary.todos.count) 件):")
                for item in summary.todos { log("  □ \(item)") }

                transcript.summary = summary
                log("--- テキスト書き出し ---")
                log(transcript.exported(as: .text, title: "会議の記録"))
                log("--- Markdown 書き出し ---")
                log(transcript.exported(as: .markdown, title: "会議の記録"))

                if let folder {
                    HistoryStore.shared.saveTranscript(transcript, for: videoURL)
                    TranscriptWindowController.reload(for: videoURL)
                    TranscriptWindowController.show(for: videoURL)
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    let pngName = CommandLine.arguments.contains("--debug-transcript-summary-collapsed")
                        ? "transcript-summary-collapsed.png"
                        : "transcript-summary.png"
                    writePNG(of: NSApp.windows.first { $0.title == "文字起こし" }, to: folder.appendingPathComponent(pngName))

                    if !CommandLine.arguments.contains("--debug-transcript-summary-collapsed") {
                        SettingsWindowController.show(pane: .meeting)
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        writePNG(of: NSApp.windows.first { $0.title == "Shotter 設定" }, to: folder.appendingPathComponent("settings-meeting.png"))
                    }
                }
            } catch {
                log("サマリー作成失敗: \(error.localizedDescription)")
            }
        }
    }

    /// `--debug-transcript-ui <動画> <出力先フォルダ>` で、会議の確認パネルと文字起こしのウィンドウを画像に書き出して終了する。
    @MainActor
    static func dumpTranscriptUIAndQuit() {
        guard let index = CommandLine.arguments.firstIndex(of: "--debug-transcript-ui"),
              CommandLine.arguments.indices.contains(index + 2)
        else { NSApp.terminate(nil); return }
        let video = URL(fileURLWithPath: CommandLine.arguments[index + 1]).standardizedFileURL
        let folder = URL(fileURLWithPath: CommandLine.arguments[index + 2])

        func dump(_ window: NSWindow?, to name: String) {
            writePNG(of: window, to: folder.appendingPathComponent(name))
        }

        let meeting = DetectedMeeting(service: .zoom, windowID: 0, windowTitle: "Zoom ミーティング", appName: "zoom.us")
        MeetingPromptPresenter.show(
            kind: .start,
            title: "\(meeting.service.title) の会議を収録しますか？",
            message: "会議のウィンドウを、相手の声（\(meeting.appName) の音）と自分のマイクの声を入れて収録します。終わったら文字起こしもします。",
            symbolName: "video.badge.waveform",
            buttons: [.init(title: "収録する", isDefault: true) {}, .init(title: "今回はしない") {}, .init(title: "Zoom では聞かない") {}]
        )
        TranscriptWindowController.show(for: video)
        VideoEditorWindowController.present(url: video)

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            dump(NSApp.windows.first { $0 is NSPanel && $0.isVisible && $0.level == .statusBar }, to: "prompt.png")
            dump(NSApp.windows.first { $0.title == "文字起こし" }, to: "transcript.png")
            if let editor = NSApp.windows.first(where: { $0.representedURL == video }) {
                editor.setContentSize(editor.contentMinSize)
                try? await Task.sleep(nanoseconds: 300_000_000)
                dump(editor, to: "editor.png")
            }
            NSApp.terminate(nil)
        }
    }

    /// `--debug-history-transcripts <出力先フォルダ>` で、履歴ウィンドウ（文字起こしの印つき）を書き出し、
    /// メニューバーの「文字起こし」に並ぶ動画を出力して終了する。
    @MainActor
    static func dumpHistoryTranscriptsAndQuit() {
        guard let index = CommandLine.arguments.firstIndex(of: "--debug-history-transcripts"),
              CommandLine.arguments.indices.contains(index + 1)
        else { NSApp.terminate(nil); return }
        let folder = URL(fileURLWithPath: CommandLine.arguments[index + 1])
        HistoryStore.shared.reload()
        for video in HistoryStore.shared.transcribedVideos.prefix(10) {
            log("文字起こし済み: \(video.displayName)  \(video.url.lastPathComponent)")
        }
        HistoryWindowController.show()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            writePNG(of: NSApp.windows.first { $0.title == "Shotter の履歴" }, to: folder.appendingPathComponent("history.png"))
            NSApp.terminate(nil)
        }
    }

    /// `--debug-voiceprints <出力先フォルダ>` で、サンプルの無い声紋に履歴からサンプルを付け、
    /// 声紋の一覧のウィンドウを voiceprints.png に書き出して終了する。
    @MainActor
    static func dumpVoiceprintsAndQuit() {
        guard let index = CommandLine.arguments.firstIndex(of: "--debug-voiceprints"),
              CommandLine.arguments.indices.contains(index + 1)
        else { NSApp.terminate(nil); return }
        let folder = URL(fileURLWithPath: CommandLine.arguments[index + 1])
        Task { @MainActor in
            await VoiceprintStore.shared.fillMissingSamples()
            for voiceprint in VoiceprintStore.shared.voiceprints {
                let sample = VoiceprintStore.shared.sampleURL(for: voiceprint.id)
                log("声紋: \(voiceprint.name)  サンプル: \(sample?.lastPathComponent ?? "なし")  \(voiceprint.sampleDuration.map { String(format: "%.1f 秒", $0) } ?? "")")
            }
            VoiceprintsWindowController.show()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            writePNG(of: NSApp.windows.first { $0.title == "声紋" }, to: folder.appendingPathComponent("voiceprints.png"))
            NSApp.terminate(nil)
        }
    }

    /// `--debug-voiceprint-match <動画>` で、文字起こしした話者を仮の名前で声紋に登録し、もう一度文字起こしして
    /// 名前が自動でつくかを出す。終わったら仮の声紋は消す。
    @MainActor
    static func runVoiceprintMatchCheckAndQuit() {
        guard let index = CommandLine.arguments.firstIndex(of: "--debug-voiceprint-match"),
              CommandLine.arguments.indices.contains(index + 1)
        else { NSApp.terminate(nil); return }
        let url = URL(fileURLWithPath: CommandLine.arguments[index + 1]).standardizedFileURL
        Task { @MainActor in
            let coordinator = TranscriptionCoordinator.shared
            @MainActor func transcribe() async -> Transcript? {
                coordinator.transcribe(url)
                while coordinator.job(for: url) != nil { try? await Task.sleep(nanoseconds: 200_000_000) }
                return HistoryStore.shared.loadTranscript(for: url)
            }
            guard let first = await transcribe() else { log("文字起こしできませんでした"); NSApp.terminate(nil); return }
            var registered: [UUID] = []
            for speaker in first.speakers where !speaker.isMe {
                guard let embedding = speaker.embedding else { continue }
                let id = VoiceprintStore.shared.register(name: "テスト-\(speaker.key)", embedding: embedding, existingID: nil)
                await VoiceprintStore.shared.attachSample(to: id, from: url, transcript: first, speakerKey: speaker.key)
                log("登録: テスト-\(speaker.key)  サンプル: \(VoiceprintStore.shared.sampleURL(for: id) != nil)")
                registered.append(id)
            }
            if let second = await transcribe() {
                log("2 回目の話者: " + second.speakers.map { "\($0.key)=\($0.name)" }.joined(separator: ", "))
            }
            for id in registered { VoiceprintStore.shared.remove(id) }
            log("仮の声紋を消しました。残り: \(VoiceprintStore.shared.voiceprints.count)")
            NSApp.terminate(nil)
        }
    }

    /// `--debug-history-rename` で、合成した動画を履歴に入れて名前を変え、対になるファイルも動いたかを出して消す。
    @MainActor
    static func runHistoryRenameCheckAndQuit() {
        Task { @MainActor in
            let store = HistoryStore.shared
            guard let url = await addSyntheticVideoToHistory(date: Date()) else {
                log("合成した動画を作れませんでした"); NSApp.terminate(nil); return
            }
            let transcript = Transcript(speakers: [], segments: [], language: "ja-JP", engine: "test", createdAt: Date(), notes: [])
            store.saveTranscript(transcript, for: url)
            store.reload()
            func files(_ base: URL) -> [String] {
                let prefix = base.deletingPathExtension().lastPathComponent
                return ((try? FileManager.default.contentsOfDirectory(atPath: base.deletingLastPathComponent().path)) ?? [])
                    .filter { $0.hasPrefix(prefix + ".") }.sorted()
            }
            log("前: \(files(url))")
            guard let item = store.items.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) else {
                log("履歴に見つかりません"); NSApp.terminate(nil); return
            }
            do {
                let renamed = try store.rename(item, to: "テスト/会議: 名前変更.mov")
                log("後: \(files(renamed))  前の名前の残り: \(files(url))")
                if let moved = store.items.first(where: { $0.url == renamed }) {
                    log("一覧の名前: \(moved.displayName)  日時: \(moved.dateText)  文字起こし: \(moved.hasTranscript)")
                    do { try store.rename(moved, to: moved.baseName) ; log("同じ名前: そのまま") }
                    let other = store.items.first { $0.url != renamed && $0.kind == .video }
                    if let other {
                        do { try store.rename(moved, to: other.baseName); log("ぶつかる名前なのに変わった") }
                        catch { log("ぶつかる名前: \(error.localizedDescription)") }
                    }
                    store.delete(moved)
                    log("消した後の残り: \(files(renamed))")
                }
            } catch {
                log("失敗: \(error.localizedDescription)")
                store.delete(item)
            }
            NSApp.terminate(nil)
        }
    }

    /// `--debug-meetings` で、今見つかる会議とマイクの使用状況を出して終了する。
    @MainActor
    static func dumpMeetingsAndQuit() {
        log("画面収録の権限: \(CGPreflightScreenCaptureAccess())")
        log("マイク使用中: \(MeetingDetector.isMicrophoneInUse())")
        let meetings = MeetingDetector.detectMeetings()
        log(meetings.isEmpty ? "会議: なし" : meetings.map { "会議: \($0.service.title) / \($0.appName) / \($0.windowTitle) / #\($0.windowID) → 会議名「\($0.meetingName)」" }.joined(separator: "\n"))

        // ウィンドウ名から会議名を取り出す処理の確認（ファイル名に使う）。
        let samples: [(MeetingService, String)] = [
            (.zoom, "NEC Squad Weekly Sync"),
            (.zoom, "Zoom Meeting"),
            (.zoom, "Zoom ミーティング 40 分"),
            (.teams, "Japan CEG Weekly Knowledge Sharing"),
            (.teams, "週次定例 | Microsoft Teams"),
            (.teams, "会議 | 週次定例 | Microsoft Teams"),
            (.teams, "Microsoft Teams"),
            (.meet, "Meet - abc-defg-hij"),
            (.meet, "Meet – abc-defg-hij - Google Chrome"),
            (.meet, "Meet: 1on1 / 田中"),
        ]
        for (service, title) in samples {
            log("名前: \(service.title) 「\(title)」→「\(DetectedMeeting.meetingName(fromWindowTitle: title, service: service) ?? "（なし→\(service.title)）")」")
        }
        NSApp.terminate(nil)
    }
}
#endif
