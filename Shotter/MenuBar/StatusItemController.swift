import AppKit
import Combine

/// メニューバー(NSStatusBar)に常駐するアイコンとそのメニューを管理する。
///
/// 収録中はメニューの代わりに「● 経過時間」を出し、クリックで収録を止める。
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {

    private let statusItem: NSStatusItem
    private var menu: NSMenu?
    private var cancellables: Set<AnyCancellable> = []

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        configureButton()
        menu = makeMenu()
        statusItem.menu = menu
        observeStatusState()
    }

    // MARK: - Setup

    private func configureButton() {
        guard let button = statusItem.button else { return }

        // アプリアイコンと同じ形（点線の枠＋塗りつぶしのカメラ）。並んだ他のアイコンに
        // 埋もれないよう、細い線の SF Symbol ではなく太い線と塗りで描く。
        // テンプレート画像なのでライト/ダークモードに追従して着色される。
        button.image = AppGlyph.templateImage(pointSize: 17, accessibilityDescription: "Shotter")
        button.imagePosition = .imageOnly
        button.toolTip = "Shotter"
    }

    // MARK: - 収録中・予約中の表示

    /// 収録中だけ出すメニュー。項目は収録の状態に合わせて書き換える。
    private let recordingMenu = NSMenu()
    private let recordingTitleItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let recordingElapsedItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    /// 終了時刻を予約しているときだけ出す。
    private let recordingStopTimeItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private lazy var stopItem = NSMenuItem(title: "停止して保存", action: #selector(stopRecording), keyEquivalent: "")
    private lazy var discardItem = NSMenuItem(title: "保存せずに破棄…", action: #selector(discardRecording), keyEquivalent: "")

    /// 開始時刻を待っている間に出すメニュー。
    private let scheduledMenu = NSMenu()
    private let scheduledTitleItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let scheduledRemainingItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private lazy var startNowItem = NSMenuItem(title: "今すぐ開始", action: #selector(startScheduledNow), keyEquivalent: "")
    private lazy var cancelScheduleItem = NSMenuItem(title: "予約を取り消す…", action: #selector(cancelSchedule), keyEquivalent: "")

    /// 画面への描き込み中に出すメニュー。画面上にツールバーを置かない代わり、メニューバーから状態確認と操作ができる。
    private let overlayActiveMenu = NSMenu()
    private var overlayToolItems: [OverlayTool: NSMenuItem] = [:]
    private lazy var overlayClickThroughItem = NSMenuItem(title: "", action: #selector(toggleOverlayClickThrough), keyEquivalent: "")
    private lazy var overlayClearItem = NSMenuItem(title: "すべて消去（C）", action: #selector(clearOverlay), keyEquivalent: "")
    private lazy var overlaySettingsItem = NSMenuItem(title: "描き込みの設定…", action: #selector(openOverlaySettings), keyEquivalent: "")
    private lazy var overlayStopItem = NSMenuItem(title: "描き込みを終了（Esc）", action: #selector(stopOverlay), keyEquivalent: "")

    private func observeStatusState() {
        for item in [recordingTitleItem, recordingElapsedItem, recordingStopTimeItem, scheduledTitleItem, scheduledRemainingItem] {
            item.isEnabled = false
        }
        stopItem.target = self
        stopItem.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: nil)
        discardItem.target = self
        recordingMenu.autoenablesItems = false
        recordingMenu.items = [recordingTitleItem, recordingElapsedItem, recordingStopTimeItem, .separator(), stopItem, discardItem]

        startNowItem.target = self
        startNowItem.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil)
        cancelScheduleItem.target = self
        scheduledMenu.autoenablesItems = false
        scheduledMenu.items = [scheduledTitleItem, scheduledRemainingItem, .separator(), startNowItem, cancelScheduleItem]

        overlayActiveMenu.autoenablesItems = false
        overlayActiveMenu.delegate = self
        var activeOverlayItems: [NSMenuItem] = []
        for tool in OverlayTool.allCases {
            let item = NSMenuItem(
                title: "\(tool.title)（\(tool.numberKey)）",
                action: #selector(selectOverlayToolFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = tool.rawValue
            item.image = NSImage(systemSymbolName: tool.symbolName, accessibilityDescription: nil)
            overlayToolItems[tool] = item
            activeOverlayItems.append(item)
        }
        for item in [overlayClickThroughItem, overlayClearItem, overlaySettingsItem, overlayStopItem] {
            item.target = self
        }
        activeOverlayItems.append(contentsOf: [
            .separator(),
            overlayClickThroughItem,
            overlayClearItem,
            .separator(),
            overlaySettingsItem,
            overlayStopItem,
        ])
        overlayActiveMenu.items = activeOverlayItems

        // 経過時間・残り時間・予約時刻・描き込み状態など、どれが変わっても描き直す。
        RecordingCoordinator.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateStatusItem() }
            .store(in: &cancellables)

        OverlayCoordinator.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateStatusItem() }
            .store(in: &cancellables)
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let coordinator = RecordingCoordinator.shared
        let appName = coordinator.targetAppName ?? "ウィンドウ"

        switch coordinator.state {
        case .recording, .finishing:
            let isSaving = coordinator.state == .finishing
            statusItem.length = NSStatusItem.variableLength
            statusItem.menu = recordingMenu

            // 収録中であることがひと目で分かるよう、赤い丸と「収録中」を並べる。
            let image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "収録中")
            button.image = image?.withSymbolConfiguration(.init(paletteColors: [.white, .systemRed]))
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            button.title = isSaving ? " 保存中…" : " 収録中 " + VideoDurationBadge.format(coordinator.elapsed)
            button.toolTip = "クリックで停止・破棄のメニューを開きます"

            recordingTitleItem.title = "\(appName) のウィンドウを収録中"
            recordingElapsedItem.title = "経過時間 " + VideoDurationBadge.format(coordinator.elapsed)
            if let stopDate = coordinator.scheduledStop {
                recordingStopTimeItem.title = "\(RecordingSchedule.timeText(stopDate)) に自動で終了します"
                recordingStopTimeItem.isHidden = false
            } else {
                recordingStopTimeItem.isHidden = true
            }
            let shortcut = HotKeyManager.shared.registeredCombos[.screenRecording].map { "（\($0.displayString)）" } ?? ""
            stopItem.title = "停止して保存" + shortcut
            stopItem.isEnabled = !isSaving
            discardItem.isEnabled = !isSaving

        case .scheduled:
            statusItem.length = NSStatusItem.variableLength
            statusItem.menu = scheduledMenu

            let start = coordinator.scheduledStart ?? Date()
            let image = NSImage(systemSymbolName: "timer", accessibilityDescription: "収録の予約")
            button.image = image?.withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            button.title = " \(RecordingSchedule.timeText(start)) 開始"
            button.toolTip = "収録を予約しています。クリックで今すぐ開始・取り消しのメニューを開きます"

            var title = "\(appName) のウィンドウを \(RecordingSchedule.timeText(start)) から収録"
            if let stopDate = coordinator.scheduledStop {
                title += "（\(RecordingSchedule.timeText(stopDate, relativeTo: start)) まで）"
            }
            scheduledTitleItem.title = title
            scheduledRemainingItem.title = "開始まで " + VideoDurationBadge.format(coordinator.remainingUntilStart)

        default:
            let overlay = OverlayCoordinator.shared
            if overlay.isActive {
                statusItem.length = NSStatusItem.variableLength
                statusItem.menu = overlayActiveMenu

                let symbol = overlay.isClickThrough ? "hand.point.up.left.fill" : "pencil.tip.crop.circle.fill"
                let tint: NSColor = overlay.isClickThrough ? .systemOrange : .controlAccentColor
                let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "画面に描き込み中")
                button.image = image?.withSymbolConfiguration(.init(paletteColors: [tint]))
                button.imagePosition = .imageLeading
                button.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .regular)
                button.title = overlay.isClickThrough ? " 一時停止" : " \(overlay.currentTool.title)"
                button.toolTip = "画面への描き込み中（クリックでツール切り替え・再開・終了）"
                refreshOverlayActiveMenu()
                return
            }

            guard statusItem.menu !== menu else { return }
            statusItem.length = NSStatusItem.squareLength
            button.title = ""
            configureButton()
            statusItem.menu = menu
        }
    }

    @objc private func stopRecording() {
        RecordingCoordinator.shared.stop()
    }

    @objc private func startScheduledNow() {
        RecordingCoordinator.shared.startScheduledNow()
    }

    @objc private func cancelSchedule() {
        let alert = NSAlert()
        alert.messageText = "収録の予約を取り消しますか？"
        alert.addButton(withTitle: "取り消す")
        alert.addButton(withTitle: "予約したままにする")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        RecordingCoordinator.shared.cancelSchedule()
    }

    @objc private func discardRecording() {
        let alert = NSAlert()
        alert.messageText = "収録を破棄しますか？"
        alert.informativeText = "ここまで収録した \(VideoDurationBadge.format(RecordingCoordinator.shared.elapsed)) の動画は保存されません。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "破棄する")
        alert.addButton(withTitle: "収録を続ける")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        RecordingCoordinator.shared.discard()
    }

    /// 「文字起こし」のサブメニュー。メニューを開くたびに作り直す。
    private let transcriptsMenu = NSMenu()
    private var overlayMenuItem: NSMenuItem?

    /// ホットキーで呼べる項目。メニューを開くたびに、今のショートカットを書き直す。
    private var hotKeyItems: [(item: NSMenuItem, action: HotKeyAction, detail: String?)] = []

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self

        let capture = NSMenuItem(
            title: "範囲を選択してキャプチャ",
            action: #selector(captureArea),
            keyEquivalent: ""
        )
        capture.target = self
        menu.addItem(capture)
        hotKeyItems.append((capture, .areaCapture, nil))

        let captureWindow = NSMenuItem(
            title: "ウィンドウを選択してキャプチャ",
            action: #selector(captureWindow),
            keyEquivalent: ""
        )
        captureWindow.target = self
        menu.addItem(captureWindow)
        hotKeyItems.append((captureWindow, .windowCapture, "範囲選択の途中でも、Space キーでカーソル下のウィンドウを撮れます"))

        let recognizeText = NSMenuItem(
            title: "文字を読み取ってコピー",
            action: #selector(captureTextRecognition),
            keyEquivalent: ""
        )
        recognizeText.target = self
        menu.addItem(recognizeText)
        hotKeyItems.append((recognizeText, .textRecognition, "選んだ範囲の日本語・英語の文字をテキストにしてコピーします"))

        menu.addItem(.separator())

        let record = NSMenuItem(
            title: "ウィンドウを収録",
            action: #selector(recordWindow),
            keyEquivalent: ""
        )
        record.target = self
        menu.addItem(record)
        hotKeyItems.append((
            record, .screenRecording,
            "選んだウィンドウを動画で収録します。もう一度ショートカットを押すか、メニューバーの「● 収録中」から止められます"
        ))

        let overlay = NSMenuItem(
            title: "画面に描き込む",
            action: #selector(toggleScreenOverlay),
            keyEquivalent: ""
        )
        overlay.target = self
        menu.addItem(overlay)
        overlayMenuItem = overlay
        hotKeyItems.append((
            overlay, .screenOverlay,
            "フリーハンド(1)・四角(2)・直線(3)を画面へ直接描き込みます。Space で一時停止、もう一度ショートカットで再開、Esc で終了"
        ))

        menu.addItem(.separator())

        let history = NSMenuItem(
            title: "履歴…",
            action: #selector(openHistory),
            keyEquivalent: ""
        )
        history.target = self
        history.toolTip = "撮影した画像や収録した動画を後から取り出せます"
        menu.addItem(history)

        let transcripts = NSMenuItem(title: "文字起こし", action: nil, keyEquivalent: "")
        transcripts.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: nil)
        transcripts.submenu = transcriptsMenu
        menu.addItem(transcripts)

        menu.addItem(.separator())

        let permission = NSMenuItem(
            title: "画面収録の権限…",
            action: #selector(openPermissionGuide),
            keyEquivalent: ""
        )
        permission.target = self
        menu.addItem(permission)

        let preferences = NSMenuItem(
            title: "設定…",
            action: #selector(openPreferences),
            keyEquivalent: ","
        )
        preferences.target = self
        menu.addItem(preferences)

        menu.addItem(.separator())

        let relaunch = NSMenuItem(
            title: "Shotter を再起動",
            action: #selector(relaunch),
            keyEquivalent: ""
        )
        relaunch.target = self
        menu.addItem(relaunch)

        let quit = NSMenuItem(
            title: "Shotter を終了",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quit)

        refreshShortcuts()
        return menu
    }

    /// 設定でホットキーを変えたあとも正しく出るよう、開く直前に書き直す。
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === overlayActiveMenu {
            refreshOverlayActiveMenu()
            return
        }
        guard menu === self.menu else { return }
        overlayMenuItem?.title = OverlayCoordinator.shared.isActive
            ? "画面への描き込みを終了"
            : "画面に描き込む"
        refreshShortcuts()
        rebuildTranscriptsMenu()
    }

    private func refreshOverlayActiveMenu() {
        let overlay = OverlayCoordinator.shared
        for (tool, item) in overlayToolItems {
            item.state = (!overlay.isClickThrough && overlay.currentTool == tool) ? .on : .off
        }
        if overlay.isClickThrough {
            overlayClickThroughItem.title = "描き込みを再開（\(overlay.hotKeyDisplayString)）"
            overlayClickThroughItem.image = NSImage(systemSymbolName: "pencil.tip", accessibilityDescription: nil)
            overlayStopItem.title = "描き込みを終了"
        } else {
            overlayClickThroughItem.title = "一時停止して画面を操作（Space）"
            overlayClickThroughItem.image = NSImage(systemSymbolName: "hand.point.up.left", accessibilityDescription: nil)
            overlayStopItem.title = "描き込みを終了（Esc）"
        }
        overlayClearItem.isEnabled = !(overlay.store?.isEmpty ?? true)
    }

    /// 登録できているホットキーを、項目の右側（出せないキーはツールチップ）に出す。
    private func refreshShortcuts() {
        for entry in hotKeyItems {
            let combo = HotKeyManager.shared.registeredCombos[entry.action]
            if let equivalent = combo?.menuKeyEquivalent {
                entry.item.keyEquivalent = equivalent.key
                entry.item.keyEquivalentModifierMask = equivalent.modifiers
            } else {
                entry.item.keyEquivalent = ""
                entry.item.keyEquivalentModifierMask = []
            }
            entry.item.toolTip = [
                combo.map { "ショートカット: \($0.displayString)" },
                entry.detail,
            ].compactMap { $0 }.joined(separator: "\n")
        }
    }

    /// 処理中のものと、文字起こし済みの新しい動画 10 件を並べる。
    private func rebuildTranscriptsMenu() {
        transcriptsMenu.removeAllItems()
        let history = HistoryStore.shared
        history.reload()
        let coordinator = TranscriptionCoordinator.shared

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "M月d日(E) HH:mm"
        func dateText(for url: URL) -> String {
            let date = history.items.first { $0.url.standardizedFileURL == url.standardizedFileURL }?.date
                ?? (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            return date.map(formatter.string(from:)) ?? url.lastPathComponent
        }

        let running = coordinator.jobs.sorted { $0.key.path < $1.key.path }
        for (url, job) in running {
            let percent = job.progress.map { " \(Int($0 * 100))%" } ?? ""
            let item = NSMenuItem(title: "\(dateText(for: url))  \(job.phase)\(percent)", action: #selector(openTranscript(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            item.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
            transcriptsMenu.addItem(item)
        }
        if !running.isEmpty { transcriptsMenu.addItem(.separator()) }

        let done = history.transcribedVideos.filter { coordinator.job(for: $0.url) == nil }.prefix(10)
        if done.isEmpty && running.isEmpty {
            let empty = NSMenuItem(title: "まだありません（動画エディタの「文字起こし」から始められます）", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            transcriptsMenu.addItem(empty)
        }
        for video in done {
            var title = video.displayName
            if let duration = video.duration { title += "（\(VideoDurationBadge.format(duration))）" }
            let item = NSMenuItem(title: title, action: #selector(openTranscript(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = video.url
            transcriptsMenu.addItem(item)
        }

        transcriptsMenu.addItem(.separator())
        let voiceprints = NSMenuItem(title: "声紋を管理…", action: #selector(openVoiceprints), keyEquivalent: "")
        voiceprints.target = self
        voiceprints.image = NSImage(systemSymbolName: "person.wave.2", accessibilityDescription: nil)
        transcriptsMenu.addItem(voiceprints)
    }

    @objc private func openVoiceprints() {
        VoiceprintsWindowController.show()
    }

    @objc private func openTranscript(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        TranscriptWindowController.show(for: url)
    }

    // MARK: - Actions

    @objc private func captureArea() {
        CaptureCoordinator.shared.startAreaCapture()
    }

    @objc private func captureWindow() {
        CaptureCoordinator.shared.startWindowCapture()
    }

    @objc private func captureTextRecognition() {
        CaptureCoordinator.shared.startTextRecognitionCapture()
    }

    @objc private func recordWindow() {
        RecordingCoordinator.shared.start()
    }

    @objc private func toggleScreenOverlay() {
        if OverlayCoordinator.shared.isActive {
            OverlayCoordinator.shared.dismiss()
        } else {
            OverlayCoordinator.shared.activateOrResume()
        }
    }

    @objc private func selectOverlayToolFromMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let tool = OverlayTool(rawValue: raw)
        else { return }
        OverlayCoordinator.shared.selectTool(tool)
    }

    @objc private func toggleOverlayClickThrough() {
        let overlay = OverlayCoordinator.shared
        overlay.setClickThrough(!overlay.isClickThrough)
    }

    @objc private func clearOverlay() {
        OverlayCoordinator.shared.clearAll()
    }

    @objc private func openOverlaySettings() {
        SettingsWindowController.show(pane: .overlay)
    }

    @objc private func stopOverlay() {
        OverlayCoordinator.shared.dismiss()
    }

    @objc private func openPreferences() {
        SettingsWindowController.show()
    }

    @objc private func openHistory() {
        HistoryWindowController.show()
    }

    @objc private func openPermissionGuide() {
        OnboardingWindowController.show()
    }

    /// 新しいプロセスを立ち上げてから自分を終了する。
    @objc private func relaunch() {
        guard AppDelegate.confirmQuitIfScheduled() else { return }

        Task { @MainActor in
            // 収録中なら先に保存を済ませる。新しいプロセスは起動時に書きかけの収録ファイルを
            // 履歴へ移すので、書いている途中で立ち上げるとファイルを横取りされてしまう。
            await RecordingCoordinator.shared.finishBeforeTermination()

            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in }
            NSApp.terminate(nil)
        }
    }
}
