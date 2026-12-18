import AppKit
import CoreAudio

/// 検出の対象にする会議サービス。
enum MeetingService: String, CaseIterable, Identifiable {
    case zoom
    case teams
    case meet

    var id: String { rawValue }

    var title: String {
        switch self {
        case .zoom:  return "Zoom"
        case .teams: return "Microsoft Teams"
        case .meet:  return "Google Meet"
        }
    }
}

/// 見つけた会議 1 つ分。収録するウィンドウとして使う。
struct DetectedMeeting: Equatable {
    let service: MeetingService
    let windowID: CGWindowID
    /// ウィンドウ名。同じウィンドウで次の会議に入ったとき（Meet のタブなど）を見分けるのにも使う。
    let windowTitle: String
    /// ウィンドウを持っているアプリの名前（Meet ならブラウザ名）。
    let appName: String

    /// 同じ会議に何度も聞かないための目印。
    var key: String { "\(windowID)|\(windowTitle)" }

    /// ファイル名に使う会議名。ウィンドウ名から取り、会議名が入っていなければサービス名にする。
    /// - Zoom・Teams: 会議のウィンドウ名が会議名（「週次定例」「週次定例 | Microsoft Teams」）
    /// - Meet: ウィンドウ名は「Meet - abc-defg-hij」なので、会議コード
    var meetingName: String {
        Self.meetingName(fromWindowTitle: windowTitle, service: service) ?? service.title
    }

    static func meetingName(fromWindowTitle title: String, service: MeetingService) -> String? {
        var name = title.trimmingCharacters(in: .whitespacesAndNewlines)

        // ブラウザがウィンドウ名の後ろに付けるもの（「 - Google Chrome」「 - 個人」など）や、
        // Teams が付ける「 | Microsoft Teams」を外す。
        for separator in [" | ", " - ", " – ", " — "] {
            let parts = name.components(separatedBy: separator)
            guard parts.count > 1 else { continue }
            switch service {
            case .meet:
                // 「Meet - abc-defg-hij - Google Chrome」→ 会議コードのところ。
                if let code = parts.first(where: { MeetingDetector.containsMeetCode($0) }) {
                    name = code.trimmingCharacters(in: .whitespaces)
                }
            case .teams:
                let kept = parts.filter { part in
                    let trimmed = part.trimmingCharacters(in: .whitespaces)
                    return !trimmed.hasPrefix("Microsoft Teams") && !MeetingDetector.teamsGenericTitles.contains(trimmed)
                }
                if !kept.isEmpty { name = kept.joined(separator: separator) }
            case .zoom:
                break
            }
        }

        switch service {
        case .zoom:
            if MeetingDetector.zoomMeetingTitles.contains(where: { name.hasPrefix($0) }) { return nil }
        case .teams:
            if name.hasPrefix("Microsoft Teams") || MeetingDetector.teamsGenericTitles.contains(name) { return nil }
        case .meet:
            if name.hasPrefix("Meet") {
                name = String(name.dropFirst("Meet".count)).trimmingCharacters(in: CharacterSet(charactersIn: " -–—:"))
            }
        }
        return name.isEmpty ? nil : name
    }
}

/// Zoom・Teams・Meet の会議が始まったことを見つけて「収録しますか？」を出し、
/// 会議から収録を始めた場合は、会議が終わったら「止めますか？」を出す。
///
/// 判定は 3 秒おきに、ウィンドウの一覧（名前は画面収録の権限で読める）と、
/// マイクがどこかで使われているか（CoreAudio）を組み合わせて行う。
/// - Zoom: 「Zoom ミーティング」「Zoom Meeting」などの会議ウィンドウがある
/// - Meet: ブラウザのウィンドウ名が「Meet - abc-defg-hij」の形（今見ているタブが Meet の会議）
/// - Teams: マイクが使われていて、会議らしいウィンドウがある（Teams はウィンドウ名だけでは決めにくいため）
@MainActor
final class MeetingDetector {

    static let shared = MeetingDetector()

    private static let pollInterval: TimeInterval = 3
    /// 一瞬だけ出たウィンドウで聞かないよう、続けて見つかった回数がこれに達したら聞く。
    private static let requiredConsecutiveHits = 2
    /// 収録中、会議が見つからない状態がこの回数続いたら「終わったようです」と聞く。
    private static let requiredConsecutiveMisses = 3

    private var timer: Timer?
    private var pendingKey: String?
    private var consecutiveHits = 0
    /// すでに聞いた会議。同じ会議では二度と聞かない。
    private var promptedKeys: Set<String> = []
    private var consecutiveMisses = 0
    /// 「続ける」を選んだ収録では、終わりの確認をもう出さない。
    private var suppressesEndPromptForCurrentRecording = false

    private init() {}

    /// 設定に合わせて見張りを始める・やめる。起動時と設定の変更時に呼ぶ。
    func applyPreference() {
        if Preferences.detectsMeetings {
            guard timer == nil else { return }
            let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { _ in
                MainActor.assumeIsolated { MeetingDetector.shared.poll() }
            }
            timer.tolerance = 1
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else {
            timer?.invalidate()
            timer = nil
            pendingKey = nil
            consecutiveHits = 0
            MeetingPromptPresenter.dismiss(kind: .start)
        }
    }

    // MARK: - 見張り

    private func poll() {
        // ウィンドウ名が読めないと判定できない（権限がないときは何もしない）。
        guard CGPreflightScreenCaptureAccess() else { return }

        let recorder = RecordingCoordinator.shared
        if let meeting = recorder.meetingContext {
            watchForEnd(of: meeting)
            return
        }
        consecutiveMisses = 0
        suppressesEndPromptForCurrentRecording = false

        // 他の操作の途中・収録中・予約中は聞かない。
        guard recorder.state == .idle, !CaptureCoordinator.shared.isBusy else {
            pendingKey = nil
            consecutiveHits = 0
            return
        }

        let muted = Preferences.mutedMeetingServices
        let meetings = Self.detectMeetings()
        guard let meeting = meetings.first(where: { !muted.contains($0.service) }),
              !promptedKeys.contains(meeting.key)
        else {
            pendingKey = nil
            consecutiveHits = 0
            if MeetingPromptPresenter.isShowing(kind: .start), meetings.isEmpty {
                // 聞いている間に会議を抜けたら、確認も引っ込める。
                MeetingPromptPresenter.dismiss(kind: .start)
            }
            return
        }

        if pendingKey == meeting.key {
            consecutiveHits += 1
        } else {
            pendingKey = meeting.key
            consecutiveHits = 1
        }
        guard consecutiveHits >= Self.requiredConsecutiveHits else { return }

        promptedKeys.insert(meeting.key)
        pendingKey = nil
        consecutiveHits = 0
        askToRecord(meeting)
    }

    private func askToRecord(_ meeting: DetectedMeeting) {
        MeetingPromptPresenter.show(
            kind: .start,
            title: "\(meeting.service.title) の会議を収録しますか？",
            message: "会議のウィンドウを、相手の声（\(meeting.appName) の音）と自分のマイクの声を入れて収録します。"
                + "音や画質を確かめる画面を出してから始めます。",
            symbolName: "video.badge.waveform",
            buttons: [
                .init(title: "収録の準備", isDefault: true) {
                    RecordingCoordinator.shared.startMeetingRecording(meeting)
                },
                .init(title: "今回はしない") {},
                .init(title: "\(meeting.service.title) では聞かない") {
                    var muted = Preferences.mutedMeetingServices
                    muted.insert(meeting.service)
                    Preferences.mutedMeetingServices = muted
                    HUDPresenter.show("\(meeting.service.title) の会議では聞かないようにしました（設定で戻せます）", symbolName: "bell.slash.fill", duration: 2.4)
                },
            ]
        )
    }

    /// 会議から始めた収録で、会議が終わったようなら止めるか聞く。
    /// ウィンドウごと閉じられた場合は、収録のほうが自動で止まる。
    private func watchForEnd(of meeting: DetectedMeeting) {
        guard RecordingCoordinator.shared.isRecording, !suppressesEndPromptForCurrentRecording else { return }

        let stillInMeeting = Self.detectMeetings(requireMicrophone: false).contains { $0.windowID == meeting.windowID }
            || (meeting.service != .meet && Self.windowExists(meeting.windowID, title: meeting.windowTitle))
        if stillInMeeting {
            consecutiveMisses = 0
            MeetingPromptPresenter.dismiss(kind: .end)
            return
        }

        consecutiveMisses += 1
        guard consecutiveMisses == Self.requiredConsecutiveMisses else { return }

        MeetingPromptPresenter.show(
            kind: .end,
            title: "会議が終わったようです",
            message: "\(meeting.service.title) の収録を止めて保存しますか？",
            symbolName: "stop.circle",
            buttons: [
                .init(title: "止めて保存", isDefault: true) {
                    RecordingCoordinator.shared.stop()
                },
                .init(title: "収録を続ける") {
                    MeetingDetector.shared.suppressesEndPromptForCurrentRecording = true
                },
            ]
        )
    }

    // MARK: - 判定

    private static let teamsBundleIDs: Set<String> = ["com.microsoft.teams2", "com.microsoft.teams"]
    private static let zoomBundleID = "us.zoom.xos"
    private static let browserBundleIDs: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary",
        "com.apple.Safari", "com.apple.SafariTechnologyPreview",
        "com.microsoft.edgemac", "company.thebrowser.Browser", "com.brave.Browser",
        "org.mozilla.firefox", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
    ]
    nonisolated static let zoomMeetingTitles = ["Zoom Meeting", "Zoom ミーティング", "Zoom Webinar", "Zoom ウェビナー"]
    private static let zoomNonMeetingTitles: Set<String> = ["設定", "Settings", "チャット", "Chat", "Team Chat", "Zoom Cloud Meetings"]
    /// Teams の会議以外の画面の名前。会議名として使わない。
    nonisolated static let teamsGenericTitles: Set<String> = [
        "チャット", "Chat", "アクティビティ", "Activity", "カレンダー", "Calendar", "チーム", "Teams", "通話", "Calls",
        "会議", "Meeting", "Call",
    ]
    private static let teamsMeetingWords = ["会議", "通話", "Meeting", "Call", "meeting", "call"]

    private struct WindowEntry {
        let windowID: CGWindowID
        let title: String
        let pid: pid_t
        let size: CGSize
    }

    /// 今ある会議（見つけやすい順）。
    /// - Parameter requireMicrophone: Teams の判定にマイクの使用を条件に入れるか。
    ///   収録中は Shotter 自身がマイクを使っているので、終わりの判定では外す。
    static func detectMeetings(requireMicrophone: Bool = true) -> [DetectedMeeting] {
        // 別のデスクトップ（Space）やフルスクリーンの会議も見つけられるよう、画面外のウィンドウも見る。
        guard let entries = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier

        var windowsByPID: [pid_t: [WindowEntry]] = [:]
        for entry in entries {
            guard (entry[kCGWindowLayer as String] as? Int) == 0,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != ownPID,
                  let windowID = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width >= 200, bounds.height >= 150
            else { continue }
            let title = entry[kCGWindowName as String] as? String ?? ""
            windowsByPID[pid, default: []].append(WindowEntry(windowID: windowID, title: title, pid: pid, size: bounds.size))
        }

        var meetings: [DetectedMeeting] = []
        var micInUse: Bool?

        for (pid, windows) in windowsByPID {
            guard let app = NSRunningApplication(processIdentifier: pid),
                  let bundleID = app.bundleIdentifier
            else { continue }
            let appName = app.localizedName ?? bundleID

            if bundleID == zoomBundleID {
                if let window = windows.first(where: { window in zoomMeetingTitles.contains { window.title.hasPrefix($0) } }) {
                    meetings.append(DetectedMeeting(service: .zoom, windowID: window.windowID, windowTitle: window.title, appName: appName))
                } else if requireMicrophone {
                    // 新しい Zoom は、会議のウィンドウ名が会議名（「週次定例」など）になる。
                    // 名前で見分けられないので、マイクが使われていて、ホームなど以外のウィンドウがあるときに会議とみなす。
                    if micInUse == nil { micInUse = isMicrophoneInUse() }
                    guard micInUse == true,
                          let window = windows
                            .filter({ !isZoomNonMeetingWindow($0) })
                            .max(by: { $0.size.width * $0.size.height < $1.size.width * $1.size.height })
                    else { continue }
                    meetings.append(DetectedMeeting(service: .zoom, windowID: window.windowID, windowTitle: window.title, appName: appName))
                }
            } else if teamsBundleIDs.contains(bundleID) {
                if requireMicrophone {
                    if micInUse == nil { micInUse = isMicrophoneInUse() }
                    guard micInUse == true else { continue }
                }
                if let window = teamsMeetingWindow(in: windows, requireMicrophone: requireMicrophone) {
                    meetings.append(DetectedMeeting(service: .teams, windowID: window.windowID, windowTitle: window.title, appName: appName))
                }
            } else if browserBundleIDs.contains(bundleID) || bundleID.hasPrefix("com.google.Chrome.app.") {
                if let window = windows.first(where: isMeetWindow) {
                    meetings.append(DetectedMeeting(service: .meet, windowID: window.windowID, windowTitle: window.title, appName: appName))
                }
            }
        }
        return meetings.sorted { $0.service.rawValue > $1.service.rawValue }
    }

    /// 指定したウィンドウが会議のものなら、ファイル名に使う会議名。会議のものでなければ nil。
    /// マイクの使用は条件にしない（予約した収録では、ウィンドウを選んだ時点ではまだ会議が始まっていないため、
    /// 収録を始めるときや保存するときにも、ウィンドウ名から取り直せるようにする）。
    static func meetingName(forWindow windowID: CGWindowID) -> String? {
        if let detected = detectMeetings().first(where: { $0.windowID == windowID }) {
            return detected.meetingName
        }
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]])?.first,
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        else { return nil }
        let title = info[kCGWindowName as String] as? String ?? ""
        let window = WindowEntry(windowID: windowID, title: title, pid: pid, size: .zero)

        let service: MeetingService
        if bundleID == zoomBundleID {
            guard !isZoomNonMeetingWindow(window) else { return nil }
            service = .zoom
        } else if teamsBundleIDs.contains(bundleID) {
            service = .teams
        } else if browserBundleIDs.contains(bundleID) || bundleID.hasPrefix("com.google.Chrome.app.") {
            guard isMeetWindow(window) else { return nil }
            service = .meet
        } else {
            return nil
        }
        return DetectedMeeting.meetingName(fromWindowTitle: title, service: service)
    }

    private static func isMeetWindow(_ window: WindowEntry) -> Bool {
        window.title.contains("Meet") && containsMeetCode(window.title)
    }

    nonisolated static func containsMeetCode(_ text: String) -> Bool {
        text.range(of: #"\b[a-z]{3}-[a-z]{4}-[a-z]{3}\b"#, options: .regularExpression) != nil
    }

    /// Zoom の会議以外のウィンドウ（ホーム・設定・チャットなど）。
    private static func isZoomNonMeetingWindow(_ window: WindowEntry) -> Bool {
        let title = window.title.trimmingCharacters(in: .whitespaces)
        return title.isEmpty || title == "Zoom" || title.hasPrefix("Zoom Workplace") || zoomNonMeetingTitles.contains(title)
    }

    /// Teams の会議ウィンドウ。会議らしい名前のものを優先し、なければ（新しい Teams は会議を別ウィンドウで開くので）
    /// メインのほかに開いているいちばん新しいウィンドウ。メインしかなければ判定しない。
    private static func teamsMeetingWindow(in windows: [WindowEntry], requireMicrophone: Bool) -> WindowEntry? {
        if let named = windows.first(where: { window in teamsMeetingWords.contains { window.title.contains($0) } }) {
            return named
        }
        // 終わりの判定（マイクを条件にしない）では、名前で見分けられないものは会議中とみなさない。
        guard requireMicrophone, windows.count >= 2 else { return nil }
        return windows.max { $0.windowID < $1.windowID }
    }

    /// 会議名のウィンドウ（Zoom・Teams）は名前だけでは会議中と分からないので、
    /// 会議を見つけたときと同じウィンドウが同じ名前のまま残っていれば、まだ会議中とみなす。
    private static func windowExists(_ windowID: CGWindowID, title: String) -> Bool {
        guard let entries = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let entry = entries.first
        else { return false }
        return (entry[kCGWindowName as String] as? String ?? "") == title
    }

    /// どこかのアプリがマイク（入力のある音声機器）を使っているか。
    static func isMicrophoneInUse() -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else {
            return false
        }
        var deviceIDs = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceIDs) == noErr else {
            return false
        }

        for deviceID in deviceIDs {
            var streamsAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamsSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(deviceID, &streamsAddress, 0, nil, &streamsSize) == noErr,
                  streamsSize > 0
            else { continue }

            var runningAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(deviceID, &runningAddress, 0, nil, &runningSize, &running) == noErr, running != 0 {
                return true
            }
        }
        return false
    }
}
