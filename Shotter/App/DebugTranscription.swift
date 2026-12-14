#if DEBUG
import AppKit

extension DebugSupport {

    /// ウィンドウの中身を PNG に書き出す。
    @MainActor
    private static func writePNG(of window: NSWindow?, to url: URL) {
        guard let view = window?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            log("書き出せません: \(url.lastPathComponent)")
            return
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        log("書き出しました: \(url.lastPathComponent)")
    }

    /// `--debug-transcribe <動画>` で文字起こし・話者分離を通しで行い、結果を stderr に出して終了する。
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
                log(transcript.exported(as: .text, title: "test"))
            } else {
                log("文字起こしの結果がありません")
            }
            NSApp.terminate(nil)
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
