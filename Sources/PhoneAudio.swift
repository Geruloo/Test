import AVFoundation
import ScreenCaptureKit

/// Звук, который сейчас играет в телефоне. Берётся у системы через ScreenCaptureKit, микрофон не участвует.
final class PhoneAudio: NSObject, @unchecked Sendable {
    /// Вызывается на `queue`.
    var onBuffer: ((CMSampleBuffer) -> Void)?
    /// Вызывается на главном потоке: true — звук подключён, false — отключён (с причиной, если она есть).
    var onState: ((Bool, String?) -> Void)?

    private let queue: DispatchQueue
    private var stream: SCStream?
    private var observing = false

    init(queue: DispatchQueue) {
        self.queue = queue
        super.init()
    }

    /// Системное окно: человек выбирает «Весь экран» и подтверждает.
    @MainActor
    func ask() {
        let picker = SCContentSharingPicker.shared
        guard picker.isAvailable else {
            onState?(false, "iOS сейчас не разрешает захват звука")
            return
        }
        if !observing {
            picker.add(self)
            observing = true
        }
        picker.isActive = true
        picker.present()
    }

    @MainActor
    func stop() {
        let old = stream
        stream = nil
        Task { try? await old?.stopCapture() }
        onState?(false, nil)
    }

    @MainActor
    private func start(_ filter: SCContentFilter) async {
        if let old = stream {
            stream = nil
            try? await old.stopCapture()
        }
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        // Картинка экрана не нужна, поэтому просим самую маленькую и выбрасываем её.
        config.width = 90
        config.height = 196
        do {
            let new = SCStream(filter: filter, configuration: config, delegate: self)
            try new.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try new.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            stream = new
            try await new.startCapture()
            onState?(true, nil)
        } catch {
            stream = nil
            onState?(false, "Звук не подключился: \(error.localizedDescription)")
        }
    }
}

extension PhoneAudio: SCContentSharingPickerObserver {
    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        nonisolated(unsafe) let picked = filter
        Task { @MainActor in await self.start(picked) }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in self.onState?(self.stream != nil, nil) }
    }

    func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        let text = error.localizedDescription
        Task { @MainActor in self.onState?(false, "Окно выбора не открылось: \(text)") }
    }
}

extension PhoneAudio: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid, sampleBuffer.numSamples > 0 else { return }
        onBuffer?(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let id = ObjectIdentifier(stream)
        Task { @MainActor in
            guard let current = self.stream, ObjectIdentifier(current) == id else { return }
            self.stream = nil
            self.onState?(false, "Захват звука остановлен")
        }
    }
}
