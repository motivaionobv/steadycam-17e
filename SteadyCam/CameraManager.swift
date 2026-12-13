import AVFoundation
import Photos
import UIKit

/// Controla la cámara trasera: formato, estabilización, audio y grabación.
final class CameraManager: NSObject, ObservableObject {
    let session = AVCaptureSession()

    @Published var isRecording = false
    @Published var elapsed: TimeInterval = 0
    @Published var message: String?
    @Published var permissionDenied = false
    @Published var appliedStabilization = ""
    @Published var showingOriginal = false
    @Published var processingProgress: Double?
    @Published var isFront = false
    /// Pantalla partida en directo: mitad izquierda sin estabilizar, derecha estabilizada.
    @Published var splitActive = false
    /// Aviso fijo mientras la cámara está interrumpida o ha fallado.
    @Published var cameraNotice: String?
    @Published var microphoneDenied = false
    /// Con el modo acción, no hay luz suficiente para una exposición tan corta.
    @Published var tooDarkForAction = false

    /// Marca de enfoque en el visor.
    struct FocusMark: Equatable {
        let id = UUID()
        var point: CGPoint
        var locked: Bool
    }
    @Published var focusMark: FocusMark?
    @Published var zoom: CGFloat = 1
    @Published var maxZoom: CGFloat = 1

    private let sessionQueue = DispatchQueue(label: "steadycam.session")
    private let movieOutput = AVCaptureMovieFileOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var config: CaptureConfig?
    private var latestConfig: CaptureConfig?
    private var started = false
    private var isStartingRecording = false

    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private weak var splitLayer: AVCaptureVideoPreviewLayer?
    private var splitConnection: AVCaptureConnection?
    private var wantsSplit = false
    private var videoDevice: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?

    private var pendingPost: ProcessOptions?
    private var pendingKeepOriginal = false
    private var processingTask: Task<Void, Never>?

    private var timer: Timer?
    private var startDate: Date?
    private var observers: [NSObjectProtocol] = []
    /// Reinicios seguidos tras un fallo (solo en sessionQueue), para no insistir sin fin.
    private var restartAttempts = 0

    /// Zoom pedido e identificador del último enfoque (solo en sessionQueue).
    private var wantedZoom: CGFloat = 1
    private var focusRequest = UUID()
    private var lightTimer: Timer?

    private let motionRecorder = MotionRecorder()
    private var recordingStart: Double = 0
    /// Si se cambia el zoom al grabar, el giroscopio ya no equivale a los mismos píxeles.
    private var zoomedWhileRecording = false

    override init() {
        super.init()
        session.automaticallyConfiguresApplicationAudioSession = false
        // Si no, la sesión puede volver a poner P3/HDR y anular el sRGB elegido.
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        observeSession()
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: - Interrupciones y fallos

    private func observeSession() {
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ object: Any?, _ action: @escaping (Notification) -> Void) {
            observers.append(center.addObserver(forName: name, object: object, queue: .main, using: action))
        }
        on(AVCaptureSession.wasInterruptedNotification, session) { [weak self] note in
            let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
            self?.cameraNotice = Self.interruptionText(raw.flatMap { AVCaptureSession.InterruptionReason(rawValue: $0) })
        }
        on(AVCaptureSession.interruptionEndedNotification, session) { [weak self] _ in
            self?.cameraNotice = nil
            self?.restartIfNeeded(afterError: false)
        }
        on(AVCaptureSession.runtimeErrorNotification, session) { [weak self] _ in
            self?.cameraNotice = "La cámara se ha parado. Reiniciando…"
            self?.restartIfNeeded(afterError: true)
        }
        on(UIApplication.didBecomeActiveNotification, nil) { [weak self] _ in
            self?.restartIfNeeded(afterError: false)
        }
        on(AVCaptureDevice.subjectAreaDidChangeNotification, nil) { [weak self] _ in
            guard let self else { return }
            self.sessionQueue.async {
                guard let device = self.videoInput?.device, device.isSubjectAreaChangeMonitoringEnabled,
                      device.exposureMode != .locked else { return }
                self.resetFocus(device)
            }
        }
        // Al conectar o quitar un micrófono se vuelve a elegir la entrada de audio.
        on(AVAudioSession.routeChangeNotification, nil) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
                  reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
            self.sessionQueue.async {
                guard !self.movieOutput.isRecording, self.audioInput != nil, let config = self.config else { return }
                self.selectMicrophone(config)
            }
        }
    }

    private static func interruptionText(_ reason: AVCaptureSession.InterruptionReason?) -> String? {
        switch reason {
        case .videoDeviceNotAvailableInBackground: return nil   // solo es que la app no está en pantalla
        case .audioDeviceInUseByAnotherClient: return "Cámara en pausa: otra app o una llamada usa el micrófono"
        case .videoDeviceInUseByAnotherClient: return "Cámara en pausa: otra app la está usando"
        case .videoDeviceNotAvailableDueToSystemPressure: return "Cámara en pausa: el iPhone está demasiado caliente"
        default: return "Cámara en pausa"
        }
    }

    private func restartIfNeeded(afterError: Bool) {
        sessionQueue.async {
            guard self.config != nil else { return }   // aún sin configurar
            if afterError { self.restartAttempts += 1 } else { self.restartAttempts = 0 }
            guard !self.session.isRunning else {
                if afterError { DispatchQueue.main.async { self.cameraNotice = nil } }
                return
            }
            if self.restartAttempts <= 3 { self.session.startRunning() }
            let running = self.session.isRunning
            DispatchQueue.main.async {
                if running {
                    self.cameraNotice = nil
                } else if afterError {
                    self.cameraNotice = "La cámara no responde. Cierra la app y vuelve a abrirla"
                }
            }
        }
    }

    // MARK: - Arranque y configuración

    func start(with config: CaptureConfig) {
        guard !started else { return }
        started = true
        latestConfig = config
        TempFiles.clearAll()
        let pending = RecordingStore.pending()
        if !pending.isEmpty { Task { @MainActor in await self.recover(pending) } }
        Task {
            let camOK = await AVCaptureDevice.requestAccess(for: .video)
            let micOK = await AVCaptureDevice.requestAccess(for: .audio)
            guard camOK else {
                await MainActor.run { self.permissionDenied = true }
                return
            }
            let current = await MainActor.run {
                self.microphoneDenied = !micOK
                return self.latestConfig ?? config
            }
            sessionQueue.async {
                self.configure(current, audioAllowed: micOK)
                if !self.session.isRunning { self.session.startRunning() }
            }
        }
    }

    /// Aplica ajustes nuevos (calidad, estabilización, audio). No se usa mientras se graba.
    func apply(_ config: CaptureConfig) {
        latestConfig = config
        guard started, !movieOutput.isRecording else { return }
        sessionQueue.async {
            // Aún sin configurar: start() usará latestConfig.
            guard let current = self.config, current != config else { return }
            self.configure(config, audioAllowed: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        }
    }

    private func configure(_ c: CaptureConfig, audioAllowed: Bool) {
        config = c
        session.beginConfiguration()
        session.sessionPreset = .inputPriority

        let position: AVCaptureDevice.Position = c.front ? .front : .back
        if videoInput?.device.position != position {
            if let old = videoInput {
                if let split = splitConnection {
                    session.removeConnection(split)
                    splitConnection = nil
                }
                session.removeInput(old)
                videoInput = nil
            }
            if let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
               let input = try? AVCaptureDeviceInput(device: device),
               session.canAddInput(input) {
                session.addInput(input)
                videoInput = input
                wantedZoom = 1
                DispatchQueue.main.async {
                    self.isFront = position == .front
                    self.videoDevice = device
                    self.rotationObservation = nil
                    self.rotationCoordinator = nil
                    self.setupRotationIfPossible()
                }
            }
        }

        if audioAllowed {
            configureAudioSession(c)
            if audioInput == nil,
               let mic = AVCaptureDevice.default(for: .audio),
               let input = try? AVCaptureDeviceInput(device: mic),
               session.canAddInput(input) {
                session.addInput(input)
                audioInput = input
            }
            if let audioInput { applyWindReduction(c, to: audioInput) }
        }

        if !session.outputs.contains(movieOutput), session.canAddOutput(movieOutput) {
            session.addOutput(movieOutput)
        }

        if let device = videoInput?.device {
            applyFormat(c, to: device)
            applyZoom(wantedZoom, to: device)
            resetFocus(device)
        }

        if let conn = movieOutput.connection(with: .video),
           movieOutput.availableVideoCodecTypes.contains(.hevc) {
            movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: conn)
        }

        applyStabilization(c)
        if wantsSplit { connectSplit() }
        session.commitConfiguration()
        DispatchQueue.main.async {
            self.updatePreviewStabilization()
            self.watchLight(c.action)
        }
    }

    /// Elige el formato con la resolución y fps pedidos (8 bits en SDR, 10 en HDR) y la mejor estabilización.
    private func applyFormat(_ c: CaptureConfig, to device: AVCaptureDevice) {
        let matching = device.formats.filter { f in
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let fpsOK = f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(c.quality.fps) }
            return dims.width == c.quality.width && fpsOK
        }
        let hdrFormats = !c.hdr ? [] : matching.filter { f in
            CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                && f.supportedColorSpaces.contains(.HLG_BT2020)
        }
        let useHDR = !hdrFormats.isEmpty
        if c.hdr && !useHDR {
            DispatchQueue.main.async { self.message = "HDR no disponible en \(c.quality.label): se graba en SDR" }
        }
        let candidates = useHDR ? hdrFormats : matching.filter { f in
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            let eightBit = sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            return eightBit
        }
        let fps = c.night ? min(30, c.quality.fps) : c.quality.fps
        let fallback = device.formats.filter { f in
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return dims.width == 1920 && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 30 }
        }
        func score(_ f: AVCaptureDevice.Format) -> Int {
            var s = 0
            if f.isVideoStabilizationModeSupported(.cinematicExtendedEnhanced) { s += 8 }
            if f.isVideoStabilizationModeSupported(.cinematicExtended) { s += 4 }
            if f.isVideoStabilizationModeSupported(.cinematic) { s += 2 }
            if !f.isVideoBinned { s += 1 }
            return s
        }
        guard let format = candidates.max(by: { score($0) < score($1) })
                ?? fallback.max(by: { score($0) < score($1) }) else {
            DispatchQueue.main.async { self.message = "Esta cámara no admite \(c.quality.label)" }
            return
        }
        if candidates.isEmpty {
            DispatchQueue.main.async { self.message = "Esta cámara no admite \(c.quality.label): se usa HD" }
        }
        let maxFps = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30
        let finalFps = min(Double(fps), maxFps)
        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            let frame = CMTime(value: 1, timescale: CMTimeScale(finalFps))
            device.activeVideoMinFrameDuration = frame
            device.activeVideoMaxFrameDuration = frame
            if useHDR {
                device.automaticallyAdjustsVideoHDREnabled = true
            } else if format.isVideoHDRSupported {
                device.automaticallyAdjustsVideoHDREnabled = false
                device.isVideoHDREnabled = false
            }
            if useHDR {
                device.activeColorSpace = .HLG_BT2020
            } else if format.supportedColorSpaces.contains(.sRGB) {
                device.activeColorSpace = .sRGB
            }
            if device.isLowLightBoostSupported {
                device.automaticallyEnablesLowLightBoostWhenAvailable = c.night
            }
            // Modo acción: como mucho 1/240 s por fotograma, para que el movimiento no salga borroso.
            let short = CMTime(value: 1, timescale: 240)
            if c.action, short >= format.minExposureDuration, short <= format.maxExposureDuration {
                device.activeMaxExposureDuration = short
            } else {
                device.activeMaxExposureDuration = .invalid   // el valor normal del formato
            }
            device.unlockForConfiguration()
        } catch {
            DispatchQueue.main.async { self.message = "No se pudo configurar la cámara" }
        }
    }

    private func applyStabilization(_ c: CaptureConfig) {
        guard let conn = movieOutput.connection(with: .video),
              conn.isVideoStabilizationSupported,
              let format = videoInput?.device.activeFormat else {
            // Sin estabilización de Apple (cámara frontal): solo queda la de software al guardar.
            DispatchQueue.main.async { self.appliedStabilization = c.front ? "Software" : "" }
            return
        }
        let wanted: [AVCaptureVideoStabilizationMode] = c.strength == .extreme
            ? [.cinematicExtendedEnhanced, .cinematicExtended, .cinematic, .standard]
            : [.cinematic, .standard]
        let mode = wanted.first { format.isVideoStabilizationModeSupported($0) } ?? .auto
        conn.preferredVideoStabilizationMode = mode
        let front = c.front
        let name: String
        switch mode {
        case .cinematicExtendedEnhanced: name = "Extrema+"
        case .cinematicExtended: name = "Extrema"
        case .cinematic: name = "Cine"
        case .standard: name = "Estándar"
        default: name = "Auto"
        }
        DispatchQueue.main.async { self.appliedStabilization = front ? "\(name) + software" : name }
    }

    // MARK: - Audio

    private func configureAudioSession(_ c: CaptureConfig) {
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.playAndRecord, mode: .videoRecording,
                              options: [.allowBluetoothHFP, .mixWithOthers, .defaultToSpeaker])
            try s.setActive(true)
        } catch {
            print("Audio: \(error)")
        }
        selectMicrophone(c)
    }

    /// Micrófono externo si hay uno conectado; si no, el del iPhone en estéreo o mono.
    private func selectMicrophone(_ c: CaptureConfig) {
        let s = AVAudioSession.sharedInstance()
        do {
            let externalTypes: [AVAudioSession.Port] = [.usbAudio, .bluetoothHFP, .headsetMic, .lineIn]
            if c.externalMic,
               let ext = s.availableInputs?.first(where: { externalTypes.contains($0.portType) }) {
                if s.preferredInput?.uid != ext.uid { try s.setPreferredInput(ext) }
                return
            }
            guard let builtIn = s.availableInputs?.first(where: { $0.portType == .builtInMic }) else { return }
            if s.preferredInput?.uid != builtIn.uid { try s.setPreferredInput(builtIn) }
            guard let source = builtIn.dataSources?.first(where: { $0.supportedPolarPatterns?.contains(.stereo) == true }) else { return }
            if c.stereo {
                if source.preferredPolarPattern != .stereo { try source.setPreferredPolarPattern(.stereo) }
                if builtIn.preferredDataSource?.dataSourceID != source.dataSourceID { try builtIn.setPreferredDataSource(source) }
            } else if source.preferredPolarPattern == .stereo {
                // Al quitar el estéreo hay que deshacerlo, o seguiría grabando en estéreo.
                try source.setPreferredPolarPattern(nil)
                try builtIn.setPreferredDataSource(nil)
            }
        } catch {
            print("Audio: \(error)")
        }
    }

    private func applyWindReduction(_ c: CaptureConfig, to input: AVCaptureDeviceInput) {
        if #available(iOS 26.0, *) {
            if input.isWindNoiseRemovalSupported {
                input.isWindNoiseRemovalEnabled = c.windReduction
            }
        }
    }

    private func setStereoOrientation(for angle: CGFloat) {
        guard config?.stereo == true else { return }
        let orientation: AVAudioSession.StereoOrientation
        switch Int(angle) {
        case 0: orientation = .landscapeRight
        case 180: orientation = .landscapeLeft
        case 270: orientation = .portraitUpsideDown
        default: orientation = .portrait
        }
        try? AVAudioSession.sharedInstance().setPreferredInputOrientation(orientation)
    }

    // MARK: - Zoom, enfoque y exposición

    func setZoom(_ value: CGFloat, smooth: Bool = false) {
        if isRecording || isStartingRecording { zoomedWhileRecording = true }
        sessionQueue.async {
            guard let device = self.videoInput?.device else { return }
            self.applyZoom(value, to: device, smooth: smooth)
        }
    }

    private func applyZoom(_ value: CGFloat, to device: AVCaptureDevice, smooth: Bool = false) {
        let top = min(6, device.maxAvailableVideoZoomFactor)
        let z = max(max(1, device.minAvailableVideoZoomFactor), min(top, value))
        wantedZoom = z
        guard (try? device.lockForConfiguration()) != nil else { return }
        if smooth {
            device.ramp(toVideoZoomFactor: z, withRate: 6)
        } else {
            if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
            device.videoZoomFactor = z
        }
        device.unlockForConfiguration()
        DispatchQueue.main.async {
            self.zoom = z
            self.maxZoom = top
        }
    }

    /// Enfoca y mide la luz en el punto tocado. Con `lock`, los deja fijos hasta el siguiente toque.
    func focus(atLayerPoint point: CGPoint, lock: Bool) {
        guard let layer = previewLayer else { return }
        let p = layer.captureDevicePointConverted(fromLayerPoint: point)
        // Fuera de la imagen (bandas negras) no se hace nada.
        guard (0...1).contains(p.x), (0...1).contains(p.y) else { return }
        let mark = FocusMark(point: point, locked: lock)
        focusMark = mark
        sessionQueue.async {
            guard let device = self.videoInput?.device else { return }
            self.focusRequest = mark.id
            self.configureFocus(device, at: p, continuous: false)
            guard lock else { return }
            // Se deja un momento para que enfoque y mida la luz, y entonces se fija.
            self.sessionQueue.asyncAfter(deadline: .now() + 0.8) {
                guard self.focusRequest == mark.id, self.videoInput?.device === device,
                      (try? device.lockForConfiguration()) != nil else { return }
                if device.isFocusModeSupported(.locked) { device.focusMode = .locked }
                if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                device.isSubjectAreaChangeMonitoringEnabled = false
                device.unlockForConfiguration()
            }
        }
        if !lock {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                if self.focusMark?.id == mark.id { self.focusMark = nil }
            }
        }
    }

    /// Vuelve al enfoque y la exposición automáticos.
    private func resetFocus(_ device: AVCaptureDevice) {
        focusRequest = UUID()
        configureFocus(device, at: CGPoint(x: 0.5, y: 0.5), continuous: true)
        DispatchQueue.main.async { self.focusMark = nil }
    }

    private func configureFocus(_ device: AVCaptureDevice, at p: CGPoint, continuous: Bool) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = p }
        let focusMode: AVCaptureDevice.FocusMode = continuous ? .continuousAutoFocus : .autoFocus
        if device.isFocusModeSupported(focusMode) { device.focusMode = focusMode }
        if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = p }
        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        // Si la escena cambia mucho tras un toque, se vuelve al automático (al bloquear, no).
        device.isSubjectAreaChangeMonitoringEnabled = !continuous
        device.unlockForConfiguration()
    }

    /// Avisa si con el modo acción la imagen sale demasiado oscura.
    private func watchLight(_ on: Bool) {
        lightTimer?.invalidate()
        lightTimer = nil
        tooDarkForAction = false
        guard on else { return }
        lightTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, let device = self.videoDevice, device.exposureMode != .locked else { return }
            let dark = device.exposureTargetOffset < (self.tooDarkForAction ? -0.6 : -1)
            if dark != self.tooDarkForAction { self.tooDarkForAction = dark }
        }
    }

    // MARK: - Vista previa

    func attach(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        setupRotationIfPossible()
    }

    private func setupRotationIfPossible() {
        guard rotationCoordinator == nil, let layer = previewLayer, let device = videoDevice else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        rotationCoordinator = coordinator
        layer.connection?.videoRotationAngle = coordinator.videoRotationAngleForHorizonLevelPreview
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self, weak layer] coord, _ in
            DispatchQueue.main.async {
                let angle = coord.videoRotationAngleForHorizonLevelPreview
                layer?.connection?.videoRotationAngle = angle
                if let split = self?.splitLayer?.connection, split.isVideoRotationAngleSupported(angle) {
                    split.videoRotationAngle = angle
                }
            }
        }
        updatePreviewStabilization()
    }

    // MARK: - Pantalla partida

    func attachSplit(_ layer: AVCaptureVideoPreviewLayer) {
        splitLayer = layer
    }

    /// Activa o quita la pantalla partida. Si el iPhone no la admite, avisa y no hace nada.
    func setSplit(_ on: Bool) {
        sessionQueue.async {
            self.wantsSplit = on
            self.session.beginConfiguration()
            if on {
                self.connectSplit()
            } else if let split = self.splitConnection {
                self.session.removeConnection(split)
                self.splitConnection = nil
            }
            self.session.commitConfiguration()
            let active = self.splitConnection != nil
            if on && !active { self.wantsSplit = false }
            DispatchQueue.main.async {
                self.splitActive = active
                if on && !active {
                    self.message = "Tu iPhone no permite pantalla partida: mantén pulsado para ver el original"
                }
                if active, let angle = self.previewLayer?.connection?.videoRotationAngle,
                   let conn = self.splitLayer?.connection, conn.isVideoRotationAngleSupported(angle) {
                    conn.videoRotationAngle = angle
                }
            }
        }
    }

    /// Conecta la segunda vista previa (sin estabilizar). Llamar dentro de begin/commitConfiguration.
    private func connectSplit() {
        guard splitConnection == nil, let layer = splitLayer,
              let port = videoInput?.ports.first(where: { $0.mediaType == .video }) else { return }
        let conn = AVCaptureConnection(inputPort: port, videoPreviewLayer: layer)
        guard session.canAddConnection(conn) else { return }
        session.addConnection(conn)
        if conn.isVideoStabilizationSupported { conn.preferredVideoStabilizationMode = .off }
        splitConnection = conn
    }

    /// Antes/después: muestra el visor sin estabilizar mientras se mantiene pulsado.
    func setShowingOriginal(_ original: Bool) {
        showingOriginal = original
        updatePreviewStabilization()
    }

    private func updatePreviewStabilization() {
        guard let conn = previewLayer?.connection, conn.isVideoStabilizationSupported else { return }
        conn.preferredVideoStabilizationMode = showingOriginal ? .off : .previewOptimized
    }

    // MARK: - Grabación

    func toggleRecording(post: ProcessOptions?, keepOriginal: Bool) {
        guard processingProgress == nil, !isStartingRecording else { return }
        if movieOutput.isRecording {
            sessionQueue.async { self.movieOutput.stopRecording() }
            return
        }
        isStartingRecording = true
        pendingPost = post
        pendingKeepOriginal = keepOriginal
        zoomedWhileRecording = false
        recordingStart = ProcessInfo.processInfo.systemUptime
        if post?.movesFrame == true { motionRecorder.start() }
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
        sessionQueue.async {
            guard self.session.isRunning, !self.movieOutput.isRecording,
                  self.movieOutput.connection(with: .video) != nil else {
                DispatchQueue.main.async {
                    self.isStartingRecording = false
                    _ = self.motionRecorder.stop(recordingStart: 0)
                    self.message = "La cámara aún no está lista"
                }
                return
            }
            if let conn = self.movieOutput.connection(with: .video), conn.isVideoRotationAngleSupported(angle) {
                conn.videoRotationAngle = angle
            }
            // Por si se conectó un micrófono sin que iOS avisara.
            if self.audioInput != nil, let config = self.config { self.selectMicrophone(config) }
            self.setStereoOrientation(for: angle)
            self.movieOutput.startRecording(to: RecordingStore.newURL(), recordingDelegate: self)
        }
    }

    private func startTimer() {
        startDate = Date()
        elapsed = 0
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, let start = self.startDate else { return }
            self.elapsed = Date().timeIntervalSince(start)
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        startDate = nil
    }
}

extension CameraManager: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        let now = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.async {
            self.recordingStart = now
            self.isStartingRecording = false
            self.isRecording = true
            self.startTimer()
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        var finished = true
        if let error = error as NSError? {
            finished = (error.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool) ?? false
        }
        Task { @MainActor in
            self.isStartingRecording = false
            self.isRecording = false
            self.stopTimer()
            let post = self.pendingPost
            let keep = self.pendingKeepOriginal
            let measured = self.motionRecorder.stop(recordingStart: self.recordingStart)
            let gyro = self.zoomedWhileRecording ? [] : measured
            var usable = finished
            if !usable { usable = await Self.isPlayable(outputFileURL) }
            guard usable else {
                self.message = "La grabación falló"
                try? FileManager.default.removeItem(at: outputFileURL)
                return
            }
            self.processingTask = Task { @MainActor in
                await self.saveRecording(outputFileURL, post: post, keep: keep, gyro: gyro)
            }
        }
    }

    private static func isPlayable(_ url: URL) async -> Bool {
        (try? await AVURLAsset(url: url).load(.isPlayable)) ?? false
    }

    /// Guarda en Fotos las grabaciones que quedaron pendientes (la app se cerró o faltaba el permiso).
    @MainActor
    private func recover(_ urls: [URL]) async {
        var saved = 0
        for url in urls {
            guard await Self.isPlayable(url) else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            do {
                try await PhotoSaver.saveVideo(url)
                try? FileManager.default.removeItem(at: url)
                saved += 1
            } catch {
                message = error.localizedDescription
                return
            }
        }
        if saved > 0 {
            message = saved == 1 ? "Se recuperó una grabación pendiente" : "Se recuperaron \(saved) grabaciones pendientes"
        }
    }

    /// La grabación solo se borra cuando ya hay una copia en Fotos. Si no, se recupera al volver a abrir la app.
    @MainActor
    private func saveRecording(_ outputFileURL: URL, post: ProcessOptions?, keep: Bool, gyro: [GyroSample]) async {
        var isSafe = false
        defer {
            processingTask = nil
            if isSafe { try? FileManager.default.removeItem(at: outputFileURL) }
        }

        guard let post else {
            do {
                try await PhotoSaver.saveVideo(outputFileURL)
                isSafe = true
                message = "Vídeo guardado en Fotos"
            } catch {
                message = Self.keptMessage(error)
            }
            return
        }

        processingProgress = 0
        let work = BackgroundWork(title: "Mejorando vídeo") { [weak self] in
            self?.processingTask?.cancel()
        }
        let result: URL
        do {
            result = try await VideoProcessor.process(input: outputFileURL, options: post, gyro: gyro) { value in
                Task { @MainActor in
                    // Un aviso que llega tarde no debe volver a mostrar la pantalla de progreso.
                    guard self.processingProgress != nil else { return }
                    self.processingProgress = value
                    work.update(value)
                }
            }
        } catch {
            // Si falla o se cancela la mejora, se guarda al menos el original.
            processingProgress = nil
            do {
                try await PhotoSaver.saveVideo(outputFileURL)
                isSafe = true
                message = "No se pudo mejorar; se guardó el original"
            } catch {
                message = Self.keptMessage(error)
            }
            work.finish(success: false)
            return
        }
        processingProgress = nil
        defer { try? FileManager.default.removeItem(at: result) }

        do {
            if keep {
                try await PhotoSaver.saveVideo(outputFileURL)
                isSafe = true
            }
            try await PhotoSaver.saveVideo(result)
            isSafe = true
            message = "Vídeo guardado en Fotos"
            work.finish(success: true)
        } catch {
            // Que no se pierda la grabación: se intenta guardar el original.
            if !isSafe, !(error is PhotoSaver.Denied) {
                isSafe = (try? await PhotoSaver.saveVideo(outputFileURL)) != nil
            }
            message = isSafe ? "No se pudo guardar la mejora; tienes el original en Fotos" : Self.keptMessage(error)
            work.finish(success: false)
        }
    }

    private static func keptMessage(_ error: Error) -> String {
        "\(error.localizedDescription). El vídeo sigue a salvo: se guardará cuando cierres la app y la vuelvas a abrir."
    }
}

enum PhotoSaver {
    struct Denied: LocalizedError {
        var errorDescription: String? { "Permite a SteadyCam añadir vídeos en Ajustes > Privacidad > Fotos" }
    }

    static func saveVideo(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw Denied() }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .video, fileURL: url, options: nil)
        }
    }
}
