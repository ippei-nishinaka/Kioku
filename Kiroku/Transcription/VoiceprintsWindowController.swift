import AppKit
import AVFoundation
import SwiftUI

/// 声紋の一覧（声紋マスタ）。サンプルの声を聞きながら、名前の変更・同じ人どうしの統合・削除ができる。
@MainActor
final class VoiceprintsWindowController: NSWindowController, NSWindowDelegate {

    private static var shared: VoiceprintsWindowController?

    static func show() {
        let controller = shared ?? VoiceprintsWindowController()
        shared = controller
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        Task { await VoiceprintStore.shared.fillMissingSamples() }
    }

    private let player = VoiceSamplePlayer()

    private init() {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 520, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "声紋"
        window.isReleasedWhenClosed = false
        window.contentMinSize = CGSize(width: 440, height: 300)
        let hosting = NSHostingView(rootView: VoiceprintsView(player: player))
        // 一覧の高さにウィンドウを合わせない（行が少なくても多くても、ウィンドウの大きさは利用者が決める）。
        hosting.sizingOptions = [.minSize]
        window.contentView = hosting
        window.setContentSize(CGSize(width: 520, height: 520))
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowWillClose(_ notification: Notification) {
        player.stop()
        Self.shared = nil
    }
}

/// サンプルの声を鳴らす。同時に鳴らすのは 1 つだけ。
@MainActor
final class VoiceSamplePlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {

    @Published private(set) var playingID: UUID?
    /// 鳴らしている声の進み具合（0〜1）。
    @Published private(set) var progress: Double = 0

    private var player: AVAudioPlayer?
    private var timer: Timer?

    func toggle(_ id: UUID) {
        if playingID == id {
            stop()
            return
        }
        stop()
        guard let url = VoiceprintStore.shared.sampleURL(for: id),
              let player = try? AVAudioPlayer(contentsOf: url)
        else { return }
        player.delegate = self
        player.play()
        self.player = player
        playingID = id
        progress = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let player = self.player, player.duration > 0 else { return }
                self.progress = player.currentTime / player.duration
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        player?.stop()
        player = nil
        playingID = nil
        progress = 0
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}

private struct VoiceprintsView: View {

    @ObservedObject private var store = VoiceprintStore.shared
    @ObservedObject var player: VoiceSamplePlayer

    @State private var pendingDeletion: Voiceprint?
    @State private var pendingMerge: (source: Voiceprint, target: Voiceprint)?

    var body: some View {
        VStack(spacing: 0) {
            if store.voiceprints.isEmpty {
                emptyState
            } else {
                List {
                    ForEach(sorted) { voiceprint in
                        VoiceprintRow(
                            voiceprint: voiceprint,
                            player: player,
                            similar: similar(to: voiceprint),
                            others: store.voiceprints.filter { $0.id != voiceprint.id },
                            onMerge: { target in pendingMerge = (voiceprint, target) },
                            onDelete: { pendingDeletion = voiceprint }
                        )
                    }
                }
                .listStyle(.inset)
            }
            Divider()
            Text("文字起こしのウィンドウで相手に名前をつけると、その人の声紋とサンプルの声がここに加わり、次の会議から自動でその名前になります。名前を変えると、過去の文字起こしの名前も変わります。声紋とサンプルは Mac の中だけに保存します。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
        .frame(minWidth: 440, minHeight: 300)
        .confirmationDialog(
            "「\(pendingDeletion?.name ?? "")」の声紋を削除しますか？",
            isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
            titleVisibility: .visible
        ) {
            Button("削除", role: .destructive) {
                if let voiceprint = pendingDeletion {
                    if player.playingID == voiceprint.id { player.stop() }
                    store.remove(voiceprint.id)
                }
                pendingDeletion = nil
            }
            Button("キャンセル", role: .cancel) { pendingDeletion = nil }
        } message: {
            Text("サンプルの声も消え、次の会議からはこの人に自動で名前がつかなくなります。過去の文字起こしの名前はそのまま残ります。")
        }
        .confirmationDialog(
            "「\(pendingMerge?.source.name ?? "")」を「\(pendingMerge?.target.name ?? "")」にまとめますか？",
            isPresented: Binding(get: { pendingMerge != nil }, set: { if !$0 { pendingMerge = nil } }),
            titleVisibility: .visible
        ) {
            Button("まとめる") {
                if let merge = pendingMerge {
                    if player.playingID == merge.source.id { player.stop() }
                    store.merge(merge.source.id, into: merge.target.id)
                }
                pendingMerge = nil
            }
            Button("キャンセル", role: .cancel) { pendingMerge = nil }
        } message: {
            Text("同じ人として 1 つの声紋にし、過去の文字起こしの「\(pendingMerge?.source.name ?? "")」も「\(pendingMerge?.target.name ?? "")」になります。")
        }
    }

    private var sorted: [Voiceprint] {
        store.voiceprints.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 同じ人かもしれない、よく似た声紋。
    private func similar(to voiceprint: Voiceprint) -> [(Voiceprint, Float)] {
        store.voiceprints
            .filter { $0.id != voiceprint.id }
            .map { ($0, store.similarity(voiceprint, $0)) }
            .filter { $0.1 >= VoiceprintStore.matchThreshold }
            .sorted { $0.1 > $1.1 }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "person.wave.2")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("まだ声紋がありません")
                .font(.headline)
            Text("会議を文字起こししたあと、話者の名前を変えるときに「声紋を覚えて…」をオンにすると、ここに加わります。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct VoiceprintRow: View {

    let voiceprint: Voiceprint
    @ObservedObject var player: VoiceSamplePlayer
    let similar: [(Voiceprint, Float)]
    let others: [Voiceprint]
    let onMerge: (Voiceprint) -> Void
    let onDelete: () -> Void

    @State private var draftName = ""
    @FocusState private var isEditing: Bool

    private var hasSample: Bool { VoiceprintStore.shared.sampleURL(for: voiceprint.id) != nil }
    private var isPlaying: Bool { player.playingID == voiceprint.id }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            playButton

            VStack(alignment: .leading, spacing: 3) {
                TextField("名前", text: $draftName)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, weight: .semibold))
                    .focused($isEditing)
                    .onSubmit(commit)
                    .onChange(of: isEditing) { editing in
                        if !editing { commit() }
                    }
                Text(details)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                ForEach(similar, id: \.0.id) { other, score in
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("「\(other.name)」と声がよく似ています（\(Int(score * 100))%）")
                        Button("同じ人としてまとめる") { onMerge(other) }
                            .buttonStyle(.link)
                    }
                    .font(.caption)
                }
            }

            Spacer(minLength: 0)

            Menu {
                Button("名前を変更") { isEditing = true }
                if !others.isEmpty {
                    Menu("ほかの声紋にまとめる") {
                        ForEach(others) { other in
                            Button(other.name) { onMerge(other) }
                        }
                    }
                }
                if let path = voiceprint.sampleSourcePath, FileManager.default.fileExists(atPath: path) {
                    Button("サンプルの会議の文字起こしを開く") {
                        TranscriptWindowController.show(for: URL(fileURLWithPath: path))
                    }
                }
                Divider()
                Button("削除…", role: .destructive, action: onDelete)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.vertical, 6)
        .onAppear { draftName = voiceprint.name }
        .onChange(of: voiceprint.name) { draftName = $0 }
    }

    private var playButton: some View {
        Button {
            player.toggle(voiceprint.id)
        } label: {
            ZStack {
                Circle()
                    .fill(hasSample ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.1))
                if isPlaying {
                    Circle()
                        .trim(from: 0, to: player.progress)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .padding(1.5)
                }
                Image(systemName: isPlaying ? "stop.fill" : (hasSample ? "play.fill" : "waveform.slash"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(hasSample ? Color.accentColor : Color.secondary)
                    .offset(x: isPlaying || !hasSample ? 0 : 1)
            }
            .frame(width: 34, height: 34)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!hasSample)
        .help(hasSample ? "サンプルの声を聞く" : "サンプルの声がありません（元の動画が見つかりません）")
    }

    private var details: String {
        var parts: [String] = []
        if let date = voiceprint.sampleDate {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "ja_JP")
            formatter.dateFormat = "M月d日 HH:mm"
            parts.append("\(formatter.string(from: date)) の会議の声")
        }
        if let duration = voiceprint.sampleDuration {
            parts.append(String(format: "%.1f 秒", duration))
        }
        parts.append("\(voiceprint.sampleCount) 回分の声紋")
        return parts.joined(separator: " · ")
    }

    private func commit() {
        let name = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            draftName = voiceprint.name
            return
        }
        guard name != voiceprint.name else { return }
        // 別の声紋と同じ名前にしたら、同じ人としてまとめるか聞く。
        if let same = others.first(where: { $0.name == name }) {
            draftName = voiceprint.name
            onMerge(same)
            return
        }
        VoiceprintStore.shared.rename(voiceprint.id, to: name)
    }
}
