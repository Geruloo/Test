import AVFoundation
import SwiftUI

@main
struct CleanSoundApp: App {
    @StateObject private var studio = Studio()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Screen(studio: studio)
                .task { await studio.open() }
                .onChange(of: phase) { _, now in
                    if now == .active { studio.resume() }
                    if now == .background { studio.background() }
                }
        }
    }
}

struct Preview: UIViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer

    final class Holder: UIView {
        var shown: CALayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shown?.frame = bounds
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> Holder {
        let view = Holder()
        view.backgroundColor = .black
        view.layer.addSublayer(layer)
        view.shown = layer
        return view
    }

    func updateUIView(_ view: Holder, context: Context) {}
}

struct Screen: View {
    @ObservedObject var studio: Studio
    @State private var settings = false
    @State private var zoomStart: CGFloat?

    private let red = Color(red: 0.9, green: 0.15, blue: 0.12)

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Preview(layer: studio.preview)
                    .gesture(MagnifyGesture()
                        .onChanged { g in
                            let base = zoomStart ?? studio.zoom
                            zoomStart = base
                            studio.setZoom(base * g.magnification)
                        }
                        .onEnded { _ in zoomStart = nil })
                VStack {
                    if studio.recording {
                        tag(String(format: "%d:%02d", studio.seconds / 60, studio.seconds % 60), red)
                    }
                    Spacer()
                    if let note = studio.note {
                        tag(note, .black.opacity(0.7))
                            .onTapGesture { studio.note = nil }
                            .task(id: note) {
                                try? await Task.sleep(for: .seconds(5))
                                if !Task.isCancelled { studio.note = nil }
                            }
                    }
                    if studio.zoom != 1 {
                        tag(String(format: "%.1f×", studio.zoom).replacingOccurrences(of: ".", with: ","), .black.opacity(0.6))
                            .onTapGesture { studio.setZoom(1) }
                    }
                }
                .padding(12)
                if studio.cameraDenied { denied }
            }
            panel
        }
        .background(Color.black)
        .ignoresSafeArea(.container, edges: .bottom)
        .statusBarHidden(studio.recording)
        .sheet(isPresented: $settings) { SettingsView(studio: studio) }
    }

    private func tag(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.subheadline.weight(.semibold)).monospacedDigit()
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(color, in: RoundedRectangle(cornerRadius: 8))
    }

    private var denied: some View {
        VStack(spacing: 14) {
            Text("Нет доступа к камере").font(.headline)
            Button("Открыть Настройки") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            .buttonStyle(.borderedProminent)
        }
        .foregroundStyle(.white)
    }

    private var panel: some View {
        VStack(spacing: 16) {
            sound
            HStack {
                HStack(spacing: 10) {
                    key("slider.horizontal.3", "Настройки") { settings = true }.disabled(studio.recording)
                    if studio.hasTorch { key(studio.torch ? "bolt.fill" : "bolt", "Фонарик") { studio.toggleTorch() } }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button { studio.shutter() } label: {
                    ZStack {
                        Circle().strokeBorder(Color.primary, lineWidth: 4).frame(width: 76, height: 76)
                        if studio.saving { ProgressView() } else {
                            RoundedRectangle(cornerRadius: studio.recording ? 7 : 29)
                                .fill(red)
                                .frame(width: studio.recording ? 30 : 58, height: studio.recording ? 30 : 58)
                                .animation(.easeOut(duration: 0.18), value: studio.recording)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(studio.saving)
                .accessibilityLabel(studio.recording ? "Остановить запись" : "Начать запись")
                key("arrow.triangle.2.circlepath", "Сменить камеру") { studio.flip() }
                    .disabled(studio.recording)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 34)
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private var sound: some View {
        HStack(spacing: 12) {
            Image(systemName: studio.soundOn ? "headphones" : "headphones.slash").font(.title3).frame(width: 28)
            VStack(alignment: .leading, spacing: 6) {
                Text(!studio.soundOn ? "Звук телефона не подключён" : studio.level < 0.001 ? "Сейчас ничего не слышно" : "Слышу звук телефона")
                    .font(.subheadline.weight(.semibold))
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.15))
                        Capsule().fill(red).frame(width: g.size.width * CGFloat(studio.level.squareRoot()))
                    }
                }
                .frame(height: 5)
                .accessibilityHidden(true)
            }
            if !studio.soundOn {
                Button("Подключить") { studio.connectSound() }
                    .buttonStyle(.borderedProminent).tint(.primary)
                    .foregroundStyle(Color(uiColor: .systemBackground))
            }
        }
        .frame(minHeight: 44)
    }

    private func key(_ icon: String, _ name: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Image(systemName: icon).font(.title3).frame(width: 48, height: 48)
                .background(Color(uiColor: .tertiarySystemFill), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
    }
}

struct SettingsView: View {
    @ObservedObject var studio: Studio
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Видео") {
                    Picker("Качество", selection: $studio.height) {
                        Text("1080p").tag(1080)
                        Text("4K").tag(2160)
                    }
                    Picker("Кадров в секунду", selection: $studio.fps) {
                        Text("30").tag(30)
                        Text("60").tag(60)
                    }
                }
                Section {
                    Slider(value: $studio.delay, in: 0...400, step: 10)
                    Text("\(Int(studio.delay)) мс").monospacedDigit()
                } header: {
                    Text("Поправка на наушники")
                } footer: {
                    Text("Bluetooth доносит звук с задержкой. Если в ролике движения отстают от музыки, прибавьте: для беспроводных начните со 180 мс, для проводных оставьте 0.")
                }
            }
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Готово") { dismiss() } }
            .onChange(of: studio.height) { _, _ in studio.configure() }
            .onChange(of: studio.fps) { _, _ in studio.configure() }
        }
    }
}
