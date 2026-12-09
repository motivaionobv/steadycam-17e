import SwiftUI
import AVFoundation

struct RootView: View {
    @EnvironmentObject var settings: AppSettings
    @StateObject private var camera = CameraManager()
    @State private var showSettings = false
    @State private var showLibrary = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            CameraPreview(camera: camera)
                .ignoresSafeArea()

            if settings.showGrid { GridOverlay().allowsHitTesting(false) }
            if settings.showLevel { LevelIndicator().allowsHitTesting(false) }

            VStack(spacing: 0) {
                topBar
                HStack {
                    Spacer()
                    sideButtons
                }
                .padding(.trailing, 16)
                .padding(.top, 14)
                Spacer()
                if let message = camera.message {
                    Text(message)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 12)
                        .transition(.opacity)
                        .task(id: message) {
                            try? await Task.sleep(nanoseconds: 2_500_000_000)
                            withAnimation { camera.message = nil }
                        }
                }
                bottomBar
            }

            if let p = camera.processingProgress {
                ProcessingOverlay(progress: p)
            }

            if camera.permissionDenied {
                PermissionView()
            }
        }
        .sheet(isPresented: Binding(get: { !settings.hasSeenWelcome },
                                    set: { if !$0 { settings.hasSeenWelcome = true } })) {
            WelcomeView { settings.hasSeenWelcome = true }
        }
        .onAppear { camera.start(with: settings.captureConfig) }
        .onChange(of: settings.captureConfig) { _, newValue in camera.apply(newValue) }
        .sheet(isPresented: $showSettings) { SettingsView().environmentObject(settings) }
        .sheet(isPresented: $showLibrary) { LibraryView().environmentObject(settings) }
    }

    // MARK: Barra superior

    private var topBar: some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(VideoQuality.allCases) { q in
                    Button {
                        settings.quality = q
                        Haptics.tap(settings.haptics, style: .light)
                    } label: {
                        if q == settings.quality { Label(q.label, systemImage: "checkmark") } else { Text(q.label) }
                    }
                }
            } label: {
                Chip(text: settings.quality.label, icon: "film")
            }
            .disabled(camera.isRecording)

            Button {
                settings.strength = settings.strength == .normal ? .extreme : .normal
                Haptics.tap(settings.haptics, style: .light)
            } label: {
                Chip(text: settings.strength.label,
                     icon: settings.strength == .extreme ? "figure.run" : "hand.raised",
                     highlighted: settings.strength == .extreme)
            }
            .disabled(camera.isRecording)

            Spacer()

            if settings.showStatus {
                StatusView(isRecording: camera.isRecording, elapsed: camera.elapsed)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    // MARK: Botones laterales

    private var sideButtons: some View {
        VStack(spacing: 12) {
            SideToggle(icon: "arrow.triangle.2.circlepath.camera", label: "Cámara",
                       isOn: settings.frontCamera) {
                settings.frontCamera.toggle()
                Haptics.tap(settings.haptics, style: .light)
                camera.message = settings.frontCamera
                    ? (settings.selfieFollow ? "Selfie: sigue tu cara y estabiliza" : "Selfie estabilizado")
                    : "Cámara trasera"
            }
            SideToggle(icon: "moon.stars.fill", label: "Noche", isOn: settings.nightMode) {
                settings.nightMode.toggle()
                Haptics.tap(settings.haptics, style: .light)
                camera.message = settings.nightMode ? "Modo noche: menos grano (máx. 30 fps)" : "Modo noche desactivado"
            }
            SideToggle(icon: "camera.aperture", label: "Fondo", isOn: settings.backgroundBlur) {
                settings.backgroundBlur.toggle()
                Haptics.tap(settings.haptics, style: .light)
                camera.message = settings.backgroundBlur ? "Fondo desenfocado al guardar" : "Desenfoque desactivado"
            }
        }
        .disabled(camera.isRecording || camera.processingProgress != nil)
    }

    // MARK: Barra inferior

    private var bottomBar: some View {
        VStack(spacing: 14) {
            HStack {
                if !camera.appliedStabilization.isEmpty {
                    Text("Estabilización: \(camera.appliedStabilization)")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if settings.showCompare {
                    Text(camera.showingOriginal ? "ORIGINAL" : "Mantén para ver original")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(camera.showingOriginal ? Theme.accent : .white)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                        .onLongPressGesture(minimumDuration: 60, pressing: { pressing in
                            camera.setShowingOriginal(pressing)
                            if pressing { Haptics.tap(settings.haptics, style: .soft) }
                        }, perform: {})
                }
            }
            .padding(.horizontal, 20)

            HStack {
                CircleButton(icon: "wand.and.stars") {
                    Haptics.tap(settings.haptics, style: .light)
                    showLibrary = true
                }
                .disabled(camera.isRecording)

                Spacer()

                RecordButton(isRecording: camera.isRecording) {
                    Haptics.tap(settings.haptics, style: .heavy)
                    camera.toggleRecording(post: settings.postOptions, keepOriginal: settings.keepOriginal)
                }

                Spacer()

                CircleButton(icon: "gearshape") {
                    Haptics.tap(settings.haptics, style: .light)
                    showSettings = true
                }
                .disabled(camera.isRecording)
            }
            .padding(.horizontal, 36)
        }
        .padding(.top, 14)
        .padding(.bottom, 24)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
    }
}

// MARK: - Componentes

struct SideToggle: View {
    let icon: String
    let label: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(isOn ? .black : .white)
                    .frame(width: 44, height: 44)
                    .background(isOn ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.ultraThinMaterial), in: Circle())
                Text(label).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
            }
        }
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "activado" : "desactivado")
    }
}

struct ProcessingOverlay: View {
    let progress: Double

    var body: some View {
        VStack(spacing: 14) {
            ProgressView(value: progress)
                .tint(Theme.accent)
                .frame(width: 200)
            Text("Mejorando vídeo… \(Int(progress * 100)) %")
                .font(.headline)
            Text("No cierres la app").font(.footnote).foregroundStyle(.secondary)
        }
        .padding(28)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
    }
}

struct Chip: View {
    let text: String
    let icon: String
    var highlighted = false

    var body: some View {
        Label(text, systemImage: icon)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(highlighted ? .black : .white)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(highlighted ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.ultraThinMaterial), in: Capsule())
    }
}

struct CircleButton: View {
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
                .background(.ultraThinMaterial, in: Circle())
        }
    }
}

struct RecordButton: View {
    let isRecording: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(.white, lineWidth: 5).frame(width: 78, height: 78)
                RoundedRectangle(cornerRadius: isRecording ? 8 : 32)
                    .fill(Theme.record)
                    .frame(width: isRecording ? 32 : 64, height: isRecording ? 32 : 64)
                    .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isRecording)
            }
        }
        .accessibilityLabel(isRecording ? "Detener grabación" : "Grabar")
    }
}

struct StatusView: View {
    let isRecording: Bool
    let elapsed: TimeInterval
    @State private var freeSpace = ""

    var body: some View {
        HStack(spacing: 8) {
            if isRecording {
                Circle().fill(Theme.record).frame(width: 8, height: 8)
                Text(Self.format(elapsed)).monospacedDigit()
            } else {
                Image(systemName: "internaldrive")
                Text(freeSpace)
            }
        }
        .font(.footnote.weight(.semibold))
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(isRecording ? AnyShapeStyle(Color.black.opacity(0.6)) : AnyShapeStyle(.ultraThinMaterial), in: Capsule())
        .task {
            while !Task.isCancelled {
                freeSpace = Self.freeSpaceText()
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
    }

    static func format(_ t: TimeInterval) -> String {
        let s = Int(t)
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
            : String(format: "%02d:%02d", s / 60, s % 60)
    }

    static func freeSpaceText() -> String {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage else { return "—" }
        return String(format: "%.1f GB libres", Double(bytes) / 1_000_000_000)
    }
}

struct PermissionView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill").font(.largeTitle).foregroundStyle(Theme.accent)
            Text("SteadyCam necesita la cámara").font(.headline)
            Text("Actívala en Ajustes > SteadyCam 17e > Cámara.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Abrir Ajustes") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }
}

// MARK: - Vista previa de la cámara

final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

struct CameraPreview: UIViewRepresentable {
    let camera: CameraManager

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.backgroundColor = .black
        view.previewLayer.session = camera.session
        view.previewLayer.videoGravity = .resizeAspect
        camera.attach(view.previewLayer)
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {}
}
