import SwiftUI
import AVFoundation

struct RootView: View {
    @EnvironmentObject var settings: AppSettings
    @StateObject private var camera = CameraManager()
    @State private var showSettings = false
    @State private var showLibrary = false
    @StateObject private var rotation = DeviceRotation()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            CameraPreview(camera: camera, split: camera.splitActive && !camera.showingOriginal)
                .ignoresSafeArea()

            if camera.splitActive && !camera.showingOriginal {
                SplitOverlay(rotation: rotation.degrees).allowsHitTesting(false)
            }

            if settings.showGrid { GridOverlay().allowsHitTesting(false) }
            if settings.showLevel { LevelIndicator().allowsHitTesting(false) }

            if let mark = camera.focusMark {
                FocusMarkView(locked: mark.locked)
                    .position(mark.point)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .id(mark.id)
            }

            VStack(spacing: 0) {
                topBar
                HStack {
                    Spacer()
                    sideButtons
                }
                .padding(.trailing, 16)
                .padding(.top, 14)
                Spacer()
                if let notice = camera.cameraNotice {
                    NoticeView(text: notice, icon: "exclamationmark.triangle.fill")
                } else if camera.microphoneDenied && !camera.permissionDenied {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    } label: {
                        NoticeView(text: "Sin micrófono: grabarás sin sonido. Toca para activarlo", icon: "mic.slash.fill")
                    }
                    .disabled(camera.isRecording)
                } else if camera.tooDarkForAction {
                    NoticeView(text: "Poca luz para el modo acción: el vídeo saldrá oscuro", icon: "bolt.slash.fill")
                }
                if let message = camera.message {
                    Text(message)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .multilineTextAlignment(.center)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
                        .padding(.horizontal, 24)
                        .padding(.bottom, 12)
                        .transition(.opacity)
                        .task(id: message) {
                            // Los avisos largos se quedan más tiempo en pantalla.
                            try? await Task.sleep(nanoseconds: message.count > 60 ? 7_000_000_000 : 2_500_000_000)
                            guard !Task.isCancelled else { return }
                            withAnimation { camera.message = nil }
                        }
                }
                if camera.maxZoom >= 2 { zoomBar }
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
        .onChange(of: settings.showCompare) { _, on in if !on && camera.splitActive { camera.setSplit(false) } }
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
                    .uprightRotation(rotation.degrees)
            }
            .disabled(camera.isRecording)

            Button {
                settings.strength = settings.strength == .normal ? .extreme : .normal
                Haptics.tap(settings.haptics, style: .light)
            } label: {
                Chip(text: settings.strength.label,
                     icon: settings.strength == .extreme ? "figure.run" : "hand.raised",
                     highlighted: settings.strength == .extreme)
                    .uprightRotation(rotation.degrees)
            }
            .disabled(camera.isRecording)

            Spacer()

            if settings.showStatus {
                StatusView(isRecording: camera.isRecording, elapsed: camera.elapsed)
                    .uprightRotation(rotation.degrees)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    // MARK: Botones laterales

    private var sideButtons: some View {
        VStack(spacing: 12) {
            SideToggle(icon: "arrow.triangle.2.circlepath.camera", label: "Cámara",
                       isOn: settings.frontCamera, rotation: rotation.degrees) {
                settings.frontCamera.toggle()
                Haptics.tap(settings.haptics, style: .light)
                camera.message = settings.frontCamera
                    ? (settings.selfieFollow ? "Selfie: sigue tu cara y estabiliza" : "Selfie estabilizado")
                    : "Cámara trasera"
            }
            SideToggle(icon: "moon.stars.fill", label: "Noche", isOn: settings.nightMode, rotation: rotation.degrees) {
                settings.nightMode.toggle()
                Haptics.tap(settings.haptics, style: .light)
                camera.message = settings.nightMode ? "Modo noche: menos grano (máx. 30 fps)" : "Modo noche desactivado"
            }
            SideToggle(icon: "bolt.fill", label: "Acción", isOn: settings.actionMode, rotation: rotation.degrees) {
                settings.actionMode.toggle()
                Haptics.tap(settings.haptics, style: .light)
                camera.message = settings.actionMode ? "Modo acción: más nítido en movimiento, con buena luz" : "Modo acción desactivado"
            }
            SideToggle(icon: "camera.aperture", label: "Fondo", isOn: settings.backgroundBlur, rotation: rotation.degrees) {
                settings.backgroundBlur.toggle()
                Haptics.tap(settings.haptics, style: .light)
                camera.message = settings.backgroundBlur ? "Fondo desenfocado al guardar" : "Desenfoque desactivado"
            }
        }
        .disabled(camera.isRecording || camera.processingProgress != nil)
    }

    // MARK: Zoom

    private var zoomBar: some View {
        HStack(spacing: 8) {
            ForEach([1, 2, 3].filter { CGFloat($0) <= camera.maxZoom }, id: \.self) { step in
                let value = CGFloat(step)
                // El botón activo muestra el zoom exacto (por ejemplo 2,4×).
                let active = camera.zoom >= value && (camera.zoom < value + 1 || step == 3)
                Button {
                    Haptics.tap(settings.haptics, style: .light)
                    camera.setZoom(value, smooth: true)
                } label: {
                    Text(active ? Self.zoomText(camera.zoom) : "\(step)")
                        .font(.caption.weight(.bold)).monospacedDigit()
                        .foregroundStyle(active ? Theme.accent : .white)
                        .frame(width: active ? 42 : 32, height: 32)
                        .background(.black.opacity(0.5), in: Capsule())
                        .uprightRotation(rotation.degrees)
                }
                .accessibilityLabel("Zoom \(step)")
            }
        }
        .padding(.bottom, 6)
    }

    private static func zoomText(_ z: CGFloat) -> String {
        let rounded = (Double(z) * 10).rounded() / 10
        return rounded.formatted(.number.precision(.fractionLength(0...1))) + "×"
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
                    Button {
                        Haptics.tap(settings.haptics, style: .light)
                        camera.setSplit(!camera.splitActive)
                    } label: {
                        Image(systemName: "rectangle.split.2x1")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(camera.splitActive ? .black : .white)
                            .frame(width: 34, height: 30)
                            .background(camera.splitActive ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.ultraThinMaterial),
                                        in: Capsule())
                            .uprightRotation(rotation.degrees)
                    }
                    .accessibilityLabel("Pantalla partida antes y después")
                    .accessibilityValue(camera.splitActive ? "activada" : "desactivada")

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
                CircleButton(icon: "wand.and.stars", rotation: rotation.degrees) {
                    Haptics.tap(settings.haptics, style: .light)
                    showLibrary = true
                }
                .disabled(camera.isRecording || camera.processingProgress != nil)

                Spacer()

                RecordButton(isRecording: camera.isRecording) {
                    Haptics.tap(settings.haptics, style: .heavy)
                    camera.toggleRecording(post: settings.postOptions, keepOriginal: settings.keepOriginal)
                }

                Spacer()

                CircleButton(icon: "gearshape", rotation: rotation.degrees) {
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

/// Línea central y etiquetas de la pantalla partida.
struct SplitOverlay: View {
    let rotation: Double

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Rectangle()
                    .fill(Color.white.opacity(0.85))
                    .frame(width: 2, height: geo.size.height)
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                tag("Original", color: .white)
                    .position(x: geo.size.width * 0.25, y: geo.size.height * 0.5)
                tag("SteadyCam", color: Theme.accent)
                    .position(x: geo.size.width * 0.75, y: geo.size.height * 0.5)
            }
        }
        .ignoresSafeArea()
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.bold))
            .foregroundStyle(color)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.black.opacity(0.45), in: Capsule())
            .uprightRotation(rotation)
    }
}

/// Recuadro que indica dónde se ha enfocado.
struct FocusMarkView: View {
    let locked: Bool
    @State private var small = false

    var body: some View {
        RoundedRectangle(cornerRadius: 6)
            .stroke(Theme.accent, lineWidth: 1.5)
            .frame(width: 74, height: 74)
            .scaleEffect(small ? 1 : 1.35)
            .overlay(alignment: .top) {
                if locked {
                    Label("Bloqueado", systemImage: "lock.fill")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Theme.accent, in: Capsule())
                        .fixedSize()
                        .offset(y: -30)
                }
            }
            .onAppear { withAnimation(.easeOut(duration: 0.2)) { small = true } }
    }
}

/// Aviso fijo sobre los botones (cámara en pausa, sin micrófono…).
struct NoticeView: View {
    let text: String
    let icon: String

    var body: some View {
        Label(text, systemImage: icon)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 18))
            .padding(.horizontal, 24)
            .padding(.bottom, 12)
    }
}

struct SideToggle: View {
    let icon: String
    let label: String
    let isOn: Bool
    var rotation: Double = 0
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
            .uprightRotation(rotation)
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
    var rotation: Double = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .uprightRotation(rotation)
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

    /// Segunda vista previa (sin estabilizar) que solo se ve en la mitad izquierda.
    let splitLayer = AVCaptureVideoPreviewLayer()
    private let splitMask = CALayer()

    func setupSplit(session: AVCaptureSession) {
        splitLayer.setSessionWithNoConnection(session)
        splitLayer.videoGravity = .resizeAspect
        splitMask.backgroundColor = UIColor.black.cgColor
        splitLayer.mask = splitMask
        splitLayer.isHidden = true
        layer.addSublayer(splitLayer)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        splitLayer.frame = bounds
        splitMask.frame = CGRect(x: 0, y: 0, width: bounds.width / 2, height: bounds.height)
        CATransaction.commit()
    }
}

struct CameraPreview: UIViewRepresentable {
    let camera: CameraManager
    let split: Bool

    func makeCoordinator() -> Coordinator { Coordinator(camera) }

    /// Gestos del visor: tocar enfoca, mantener pulsado bloquea y pellizcar hace zoom.
    @MainActor
    final class Coordinator: NSObject {
        private let camera: CameraManager
        private var startZoom: CGFloat = 1

        init(_ camera: CameraManager) { self.camera = camera }

        @objc func tap(_ g: UITapGestureRecognizer) {
            camera.focus(atLayerPoint: g.location(in: g.view), lock: false)
        }

        @objc func hold(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began else { return }
            camera.focus(atLayerPoint: g.location(in: g.view), lock: true)
        }

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            if g.state == .began { startZoom = camera.zoom }
            if g.state == .began || g.state == .changed { camera.setZoom(startZoom * g.scale) }
        }
    }

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.backgroundColor = .black
        view.previewLayer.session = camera.session
        view.previewLayer.videoGravity = .resizeAspect
        view.setupSplit(session: camera.session)
        let gestures = context.coordinator
        view.addGestureRecognizer(UITapGestureRecognizer(target: gestures, action: #selector(Coordinator.tap(_:))))
        view.addGestureRecognizer(UILongPressGestureRecognizer(target: gestures, action: #selector(Coordinator.hold(_:))))
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: gestures, action: #selector(Coordinator.pinch(_:))))
        camera.attach(view.previewLayer)
        camera.attachSplit(view.splitLayer)
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.splitLayer.isHidden = !split
    }
}
