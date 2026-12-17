import AVFoundation

/// Склеивает кадры камеры и звук телефона в один файл. Все методы вызываются на одной очереди.
final class Writer {
    let url: URL
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput
    private var started = false
    private(set) var first = CMTime.invalid
    private var lastVideo = CMTime.invalid
    private var lastAudio = CMTime.invalid
    private var pending: [CMSampleBuffer]
    private var closing = false

    init(size: CMVideoDimensions, fps: Int, angle: CGFloat, preroll: [CMSampleBuffer]) throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("video-\(UUID().uuidString).mov")
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let pixels = Double(size.width) * Double(size.height)
        let bits = Int(pixels * 30 * 0.2 * (fps > 30 ? 1.5 : 1))
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bits,
                AVVideoExpectedSourceFrameRateKey: fps
            ]
        ])
        video.expectsMediaDataInRealTime = true
        video.transform = CGAffineTransform(rotationAngle: angle * .pi / 180)
        audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 256_000
        ])
        audio.expectsMediaDataInRealTime = true
        writer.add(video)
        writer.add(audio)
        pending = preroll
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    var failed: Bool { writer.status == .failed }
    var error: Error? { writer.error }

    func addVideo(_ buffer: CMSampleBuffer) {
        guard !closing, writer.status == .writing else { return }
        let time = buffer.presentationTimeStamp
        if !started {
            started = true
            first = time
            writer.startSession(atSourceTime: time)
            let early = pending
            pending = []
            early.forEach(addAudio)
        }
        if lastVideo.isValid, time <= lastVideo { return }
        if video.isReadyForMoreMediaData, video.append(buffer) { lastVideo = time }
    }

    func addAudio(_ buffer: CMSampleBuffer) {
        guard writer.status == .writing else { return }
        guard started else { pending.append(buffer); return }
        let time = buffer.presentationTimeStamp
        guard time + buffer.duration > first else { return }
        if closing, lastVideo.isValid, time > lastVideo { return }
        if lastAudio.isValid, time <= lastAudio { return }
        if audio.isReadyForMoreMediaData, audio.append(buffer) { lastAudio = time }
    }

    /// Кадры больше не принимаем, но звук, который ещё в пути, успеваем дописать.
    func close() { closing = true }

    func finish(_ done: @escaping (Result<URL, Error>) -> Void) {
        guard started, lastVideo.isValid, writer.status == .writing else {
            let reason = writer.error ?? CocoaError(.fileWriteUnknown)
            writer.cancelWriting()
            done(.failure(reason))
            return
        }
        writer.endSession(atSourceTime: lastVideo)
        video.markAsFinished()
        audio.markAsFinished()
        writer.finishWriting { [self] in
            if writer.status == .completed { done(.success(url)) }
            else { done(.failure(writer.error ?? CocoaError(.fileWriteUnknown))) }
        }
    }
}
