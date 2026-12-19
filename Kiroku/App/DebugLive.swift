#if DEBUG
import AppKit
import AVFoundation

extension DebugSupport {

    /// `--debug-live <動画>` で、動画の音声を収録中と同じ速さで収録中の文字起こしに流し、
    /// 話者の聞き分けが反映された発言を 20 秒ごとと最後に stderr に出して終了する。
    @MainActor
    static func runLiveTranscriptionAndQuit() {
        guard let index = CommandLine.arguments.firstIndex(of: "--debug-live"),
              CommandLine.arguments.indices.contains(index + 1)
        else { NSApp.terminate(nil); return }
        let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])

        Task { @MainActor in
            defer { NSApp.terminate(nil) }
            let asset = AVURLAsset(url: url)
            guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty,
                  let reader = try? AVAssetReader(asset: asset)
            else { log("音声トラックがありません"); return }

            // 1 本目は Mac の音、2 本目はマイク（収録のときと同じ並び）。
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: true,
            ]
            let outputs = tracks.prefix(2).map { AVAssetReaderTrackOutput(track: $0, outputSettings: settings) }
            outputs.forEach { reader.add($0) }
            guard reader.startReading(),
                  let feed = LiveTranscriber.shared.begin(recordsSystemAudio: true, recordsMicrophone: outputs.count > 1)
            else { log("収録中の文字起こしを始められません"); return }

            let started = Date()
            var lastDump = 0.0
            var buffers: [(CMSampleBuffer, RecordingAudioTrack)] = []
            for (index, output) in outputs.enumerated() {
                while let buffer = output.copyNextSampleBuffer() {
                    buffers.append((buffer, index == 0 ? .system : .microphone))
                }
            }
            buffers.sort { CMSampleBufferGetPresentationTimeStamp($0.0).seconds < CMSampleBufferGetPresentationTimeStamp($1.0).seconds }
            for (buffer, track) in buffers {
                let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                let wait = time - Date().timeIntervalSince(started)
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                feed(buffer, track)
                if time - lastDump >= 20 {
                    lastDump = time
                    dump(label: String(format: "%.0f 秒", time))
                }
            }
            // 最後の聞き分けが反映されるまで待つ。
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            dump(label: "最後")
            LiveTranscriber.shared.end()
        }
    }

    @MainActor
    private static func dump(label: String) {
        let transcript = LiveTranscriber.shared.transcript
        if let failure = LiveTranscriber.shared.failure { log("失敗: \(failure)") }
        if let note = LiveTranscriber.shared.separationNote { log("聞き分け: \(note)") }
        log("==== \(label)  話者: " + transcript.speakers.map { "\($0.key)=\($0.name)" }.joined(separator: ", "))
        for segment in transcript.segments {
            let name = transcript.speakers.first { $0.key == segment.speakerKey }?.name ?? segment.speakerKey
            log(String(format: "[%05.1f] ", segment.start) + "\(name): \(segment.text)")
        }
    }
}
#endif
