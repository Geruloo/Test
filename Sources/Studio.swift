import AVFoundation
import Photos
import SwiftUI
import UIKit

/// Камера + звук телефона + запись.
final class Studio: NSObject, ObservableObject, @unchecked Sendable {
    @Published var cameraDenied = false
    @Published var soundOn = false
    @Published var level: Float = 0
    @Published var recording = false
    @Published var saving = false
    @Published var seconds = 0
    @Published var note: String?
    @Published var torch = false
    @Published var hasTorch = false
    @Published var zoom: CGFloat = 1
    @Published var front = false

    @AppStorage("height") var height = 1080
    @AppStorage("fps") var fps = 30
    @AppStorage("delay") var delay = 0.0

    let session = AVCaptureSession()
    let preview = AVCaptureVideoPreviewLayer()

    private let setup = DispatchQueue(label: "camera.setup")
    private let media = DispatchQueue(label: "media", qos: .userInitiated)
    private let output = AVCaptureVideoDataOutput()
    private lazy var phone = PhoneAudio(queue: media)

    private var device: AVCaptureDevice?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var multiplier: CGFloat = 1
    private var startWhenReady = false
    private var asked = false
    private var timer: Timer?

    // Только на очереди media
    private var writer: Writer?
    private var recent: [CMSampleBuffer] = []
    private var shift = CMTime.zero
    private var meterTime = CMTime.zero

    override init() {
        super.init()
        preview.session = session
        preview.videoGravity = .resizeAspect
        // Не трогаем чужую музыку: звуковую сессию приложение не занимает.
        session.automaticallyConfiguresApplicationAudioSession = false
        phone.onBuffer = { [weak self] in self?.gotAudio($0) }
        phone.onState = { [weak self] on, text in self?.soundChanged(on, text) }
        NotificationCenter.default.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            self?.resume()
        }
        NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] _ in
            self?.resume()
        }
    }

    // MARK: Запуск

    @MainActor
    func open() async {
        let ok = await AVCaptureDevice.requestAccess(for: .video)
        cameraDenied = !ok
        guard ok else { return }
        configure()
        if !asked {
            asked = true
            phone.ask()
        }
    }

    func resume() {
        setup.async { [self] in
            if device != nil, !session.isRunning { session.startRunning() }
        }
    }

    @MainActor
    func background() {
        if recording { stop() }
        setup.async { [self] in session.stopRunning() }
    }

    @MainActor
    func configure() {
        let wantFront = front, wantHeight = Int32(height), wantFps = Double(fps)
        setup.async { [self] in
            let kinds: [AVCaptureDevice.DeviceType] = wantFront
                ? [.builtInTrueDepthCamera, .builtInWideAngleCamera]
                : [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
            let found = AVCaptureDevice.DiscoverySession(deviceTypes: kinds, mediaType: .video, position: wantFront ? .front : .back).devices
            guard let camera = kinds.compactMap({ kind in found.first { $0.deviceType == kind } }).first,
                  let input = try? AVCaptureDeviceInput(device: camera) else {
                say("Камера не включилась")
                return
            }
            session.beginConfiguration()
            session.inputs.forEach(session.removeInput)
            session.sessionPreset = .inputPriority
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                say("Камера занята")
                return
            }
            session.addInput(input)
            if session.outputs.isEmpty, session.canAddOutput(output) {
                output.alwaysDiscardsLateVideoFrames = false
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                output.setSampleBufferDelegate(self, queue: media)
                session.addOutput(output)
            }

            // Ищем формат нужного размера; если 4K или 60 кадров камера не умеет, берём ближайший ниже.
            func pick(_ h: Int32, _ f: Double) -> AVCaptureDevice.Format? {
                camera.formats.first { format in
                    let d = format.formatDescription.dimensions
                    return d.height == h && d.width == h * 16 / 9
                        && format.formatDescription.mediaSubType.rawValue == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                        && format.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= f }
                }
            }
            let options: [(Int32, Double)] = [(wantHeight, wantFps), (wantHeight, 30), (1080, wantFps), (1080, 30), (720, 30)]
            for (h, f) in options {
                guard let format = pick(h, f), (try? camera.lockForConfiguration()) != nil else { continue }
                camera.activeFormat = format
                camera.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(f))
                camera.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(f))
                camera.unlockForConfiguration()
                break
            }
            if let connection = output.connection(with: .video) {
                if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .standard }
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
            session.commitConfiguration()

            // На тройной камере фактор 1 — это сверхширокая, поэтому ставим обычный «1×».
            let m = camera.displayVideoZoomFactorMultiplier
            if (try? camera.lockForConfiguration()) != nil {
                camera.videoZoomFactor = min(max(1 / m, camera.minAvailableVideoZoomFactor), camera.maxAvailableVideoZoomFactor)
                camera.unlockForConfiguration()
            }
            device = camera
            if !session.isRunning { session.startRunning() }
            let light = camera.hasTorch
            DispatchQueue.main.async { [self] in
                multiplier = m
                zoom = 1
                torch = false
                hasTorch = light
                let turn = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: preview)
                rotation = turn
                if let c = preview.connection, c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
            }
        }
    }

    // MARK: Управление камерой

    @MainActor func flip() { front.toggle(); configure() }

    @MainActor func toggleTorch() {
        guard let device, device.hasTorch, (try? device.lockForConfiguration()) != nil else { return }
        device.torchMode = torch ? .off : .on
        device.unlockForConfiguration()
        torch.toggle()
    }

    @MainActor func setZoom(_ shown: CGFloat) {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        let low = device.minAvailableVideoZoomFactor, high = min(device.maxAvailableVideoZoomFactor, 10 / multiplier)
        let factor = min(max(shown / multiplier, low), high)
        device.videoZoomFactor = factor
        device.unlockForConfiguration()
        zoom = factor * multiplier
    }

    // MARK: Звук телефона

    @MainActor func connectSound() { phone.ask() }

    private func soundChanged(_ on: Bool, _ text: String?) {
        soundOn = on
        if !on { level = 0 }
        if let text { note = text }
        if on, startWhenReady {
            startWhenReady = false
            Task { @MainActor in self.start() }
        } else if !on {
            startWhenReady = false
            if recording { Task { @MainActor in self.stop() } }
        }
    }

    private func gotAudio(_ buffer: CMSampleBuffer) {
        meter(buffer)
        guard let moved = moved(buffer, by: shift) else { return }
        // Держим последние 0,7 с, чтобы начало ролика не было немым.
        recent.append(moved)
        let edge = moved.presentationTimeStamp - CMTime(seconds: 0.7, preferredTimescale: 48_000)
        recent.removeAll { $0.presentationTimeStamp < edge }
        writer?.addAudio(moved)
    }

    private func moved(_ buffer: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        if offset == .zero { return buffer }
        guard var timing = try? buffer.sampleTimingInfos() else { return nil }
        for i in timing.indices {
            timing[i].presentationTimeStamp = timing[i].presentationTimeStamp + offset
            timing[i].decodeTimeStamp = .invalid
        }
        return try? CMSampleBuffer(copying: buffer, withNewTiming: timing)
    }

    private func meter(_ buffer: CMSampleBuffer) {
        let time = buffer.presentationTimeStamp
        guard (time - meterTime).seconds > 0.08 || time < meterTime else { return }
        meterTime = time
        var peak: Float = 0
        try? buffer.withAudioBufferList { list, _ in
            for part in list {
                guard let data = part.mData else { continue }
                let samples = data.assumingMemoryBound(to: Float32.self)
                let count = Int(part.mDataByteSize) / MemoryLayout<Float32>.size
                for i in stride(from: 0, to: count, by: 4) { peak = max(peak, abs(samples[i])) }
            }
        }
        let value = min(peak, 1)
        DispatchQueue.main.async { self.level = value }
    }

    // MARK: Запись

    @MainActor
    func shutter() {
        if recording { stop(); return }
        guard !saving else { return }
        if soundOn { start() } else {
            startWhenReady = true
            phone.ask()
        }
    }

    @MainActor
    private func start() {
        guard let device, session.isRunning, !recording, !saving else { return }
        let size = device.activeFormat.formatDescription.dimensions
        let rate = Int((1 / device.activeVideoMinFrameDuration.seconds).rounded())
        let angle = rotation?.videoRotationAngleForHorizonLevelCapture ?? 90
        let wait = CMTime(seconds: delay / 1000, preferredTimescale: 48_000)
        recording = true
        seconds = 0
        note = nil
        UIApplication.shared.isIdleTimerDisabled = true
        media.async { [self] in
            // Запас звука сдвигаем на ту же поправку, что и новые буферы.
            let change = wait - shift
            shift = wait
            recent = recent.compactMap { moved($0, by: change) }
            do { writer = try Writer(size: size, fps: rate, angle: angle, preroll: recent) }
            catch {
                say("Запись не началась: \(error.localizedDescription)")
                DispatchQueue.main.async { self.reset() }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.seconds += 1 }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    @MainActor
    private func reset() {
        recording = false
        timer?.invalidate()
        timer = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    @MainActor
    func stop() {
        guard recording else { return }
        reset()
        saving = true
        let task = UIApplication.shared.beginBackgroundTask()
        media.async { [self] in writer?.close() }
        media.asyncAfter(deadline: .now() + 0.5) { [self] in
            let done = writer
            writer = nil
            guard let done else {
                DispatchQueue.main.async { self.saving = false; UIApplication.shared.endBackgroundTask(task) }
                return
            }
            done.finish { result in
                Task { @MainActor in
                    await self.save(result)
                    UIApplication.shared.endBackgroundTask(task)
                }
            }
        }
    }

    @MainActor
    private func save(_ result: Result<URL, Error>) async {
        defer { saving = false }
        do {
            let url = try result.get()
            guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else {
                note = "Нет доступа к Фото. Разрешите его в Настройках"
                return
            }
            try await PHPhotoLibrary.shared().performChanges {
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = true
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: options)
            }
            note = "Сохранено в Фото"
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            note = "Не сохранилось: \(error.localizedDescription)"
        }
    }

    private func say(_ text: String) { DispatchQueue.main.async { self.note = text } }
}

extension Studio: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let writer else { return }
        // Приводим время камеры к тем же часам, по которым идёт звук.
        let host = CMClockGetHostTimeClock()
        let clock = session.synchronizationClock ?? host
        let time = buffer.presentationTimeStamp
        let offset = CMSyncConvertTime(time, from: clock, to: host) - time
        if let frame = moved(buffer, by: abs(offset.seconds) < 0.0005 ? .zero : offset) { writer.addVideo(frame) }
        if writer.failed {
            let reason = writer.error?.localizedDescription ?? ""
            self.writer = nil
            say("Запись прервалась. \(reason)")
            DispatchQueue.main.async { self.reset() }
        }
    }
}
