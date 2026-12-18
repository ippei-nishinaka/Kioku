import AVFoundation

/// 動画の音声トラックの役割。
enum AudioTrackRole: String {
    /// 自分のマイク。話者は自分 1 人と決まっている。
    case microphone
    /// Mac で鳴った音（会議の相手の声）。話者分離の対象。
    case system
    /// どちらか分からない（外から取り込んだ動画など）。話者分離の対象。
    case mixed
}

/// 動画から音声トラックを取り出し、文字起こし・話者分離に使う 16kHz モノラルの WAV にする。
enum AudioTrackExtractor {

    struct ExtractedTrack {
        let role: AudioTrackRole
        let url: URL
        let duration: Double
        /// ほぼ無音（マイクをミュートしていた、など）。文字起こしを飛ばす。
        let isSilent: Bool
    }

    static let sampleRate: Double = 16_000

    /// 収録情報を手がかりに、各トラックの役割を決めて書き出す。
    /// Shotter の収録は、Mac の音 → マイクの順にトラックを作る（RecordingWriter）。
    static func extract(from videoURL: URL, info: RecordingInfo?, into directory: URL) async throws -> [ExtractedTrack] {
        let asset = AVURLAsset(url: videoURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw TranscriptionError.noAudio }

        let roles: [AudioTrackRole]
        switch (info?.hasSystemAudio, info?.hasMicrophone) {
        case (true?, true?) where tracks.count >= 2: roles = [.system, .microphone]
        case (false?, true?):                        roles = [.microphone]
        case (true?, false?):                        roles = [.system]
        default:                                     roles = tracks.count >= 2 ? [.system, .microphone] : [.mixed]
        }

        var result: [ExtractedTrack] = []
        for (track, role) in zip(tracks, roles) {
            let url = directory.appendingPathComponent("\(role.rawValue).wav")
            let (duration, peak) = try await writeWAV(track: track, asset: asset, to: url)
            result.append(ExtractedTrack(role: role, url: url, duration: duration, isSilent: peak < 0.01))
        }
        return result
    }

    /// 1 トラックを 16kHz・モノラル・16bit の WAV に書き出す。
    /// - Returns: 長さ（秒）と、音の大きさの最大値（0〜1）。
    private static func writeWAV(track: AVAssetTrack, asset: AVAsset, to url: URL) async throws -> (Double, Float) {
        try await Task.detached(priority: .utility) {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            output.alwaysCopiesSampleData = false
            reader.add(output)
            guard reader.startReading() else {
                throw TranscriptionError.audioReadFailed(reader.error?.localizedDescription ?? "")
            }

            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            handle.write(header(dataSize: 0))

            var dataSize: UInt32 = 0
            var peak: Int16 = 0
            while let buffer = output.copyNextSampleBuffer() {
                guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
                let length = CMBlockBufferGetDataLength(block)
                var data = Data(count: length)
                data.withUnsafeMutableBytes { raw in
                    _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
                    for sample in raw.bindMemory(to: Int16.self) where sample != .min {
                        peak = max(peak, abs(sample))
                    }
                }
                handle.write(data)
                dataSize += UInt32(length)
            }
            if reader.status == .failed {
                throw TranscriptionError.audioReadFailed(reader.error?.localizedDescription ?? "")
            }

            try handle.seek(toOffset: 0)
            handle.write(header(dataSize: dataSize))
            let duration = Double(dataSize) / 2 / sampleRate
            return (duration, Float(peak) / Float(Int16.max))
        }.value
    }

    /// 16bit モノラル PCM の WAV ヘッダ（44 バイト）。
    static func header(dataSize: UInt32, sampleRate: Double = AudioTrackExtractor.sampleRate) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36) &+ dataSize)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); append(UInt32(16))
        append(UInt16(1))                      // PCM
        append(UInt16(1))                      // モノラル
        append(UInt32(sampleRate))
        append(UInt32(sampleRate) * 2)         // 1 秒あたりのバイト数
        append(UInt16(2))                      // 1 サンプルのバイト数
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(dataSize)
        return data
    }

    /// WAV の一部（start〜end 秒）を別の WAV に切り出す。古い macOS の文字起こしで、長い音声を分けるのに使う。
    static func slice(_ source: URL, from start: Double, to end: Double, into destination: URL) throws {
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let headerSize: UInt64 = 44
        let startByte = UInt64(max(0, start) * sampleRate) * 2
        let byteCount = Int(max(0, end - start) * sampleRate) * 2
        try handle.seek(toOffset: headerSize + startByte)
        let body = handle.readData(ofLength: byteCount)
        var data = header(dataSize: UInt32(body.count))
        data.append(body)
        try data.write(to: destination, options: .atomic)
    }
}
