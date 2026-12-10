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

    override init() {
        super.init()
        session.automaticallyConfiguresApplicationAudioSession = false
        // Si no, la sesión puede volver a poner P3/HDR y anular el sRGB elegido.
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
    }

    // MARK: - Arranque y configuración

    func start(with config: CaptureConfig) {
        guard !started else { return }
        started = true
        latestConfig = config
        Task {
            let camOK = await AVCaptureDevice.requestAccess(for: .video)
            let micOK = await AVCaptureDevice.requestAccess(for: .audio)
            guard camOK else {
                await MainActor.run { self.permissionDenied = true }
                return
            }
            let current = await MainActor.run { self.latestConfig ?? config }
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

        if let device = videoInput?.device { applyFormat(c, to: device) }

        if let conn = movieOutput.connection(with: .video),
           movieOutput.availableVideoCodecTypes.contains(.hevc) {
            movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: conn)
        }

        applyStabilization(c)
        if wantsSplit { connectSplit() }
        session.commitConfiguration()
        DispatchQueue.main.async { self.updatePreviewStabilization() }
    }

    /// Elige un formato de 8 bits (SDR) con la resolución y fps pedidos y la mejor estabilización.
    private func applyFormat(_ c: CaptureConfig, to device: AVCaptureDevice) {
        let candidates = device.formats.filter { f in
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            let eightBit = sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            let fpsOK = f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(c.quality.fps) }
            return dims.width == c.quality.width && eightBit && fpsOK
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
            if format.isVideoHDRSupported {
                device.automaticallyAdjustsVideoHDREnabled = false
                device.isVideoHDREnabled = false
            }
            if format.supportedColorSpaces.contains(.sRGB) {
                device.activeColorSpace = .sRGB
            }
            if device.isLowLightBoostSupported {
                device.automaticallyEnablesLowLightBoostWhenAvailable = c.night
            }
            device.unlockForConfiguration()
        } catch {
            DispatchQueue.main.async { self.message = "No se pudo configurar la cámara" }
        }
    }

    private func applyStabilization(_ c: CaptureConfig) {
        guard let conn = movieOutput.connection(with: .video),
              conn.isVideoStabilizationSupported,
              let format = videoInput?.device.activeFormat else { return }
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
            let externalTypes: [AVAudioSession.Port] = [.usbAudio, .bluetoothHFP, .headsetMic, .lineIn]
            if c.externalMic,
               let ext = s.availableInputs?.first(where: { externalTypes.contains($0.portType) }) {
                try s.setPreferredInput(ext)
                return
            }
            guard let builtIn = s.availableInputs?.first(where: { $0.portType == .builtInMic }) else { return }
            try s.setPreferredInput(builtIn)
            if c.stereo,
               let source = builtIn.dataSources?.first(where: { $0.supportedPolarPatterns?.contains(.stereo) == true }) {
                try source.setPreferredPolarPattern(.stereo)
                try builtIn.setPreferredDataSource(source)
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
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
        sessionQueue.async {
            guard self.session.isRunning, !self.movieOutput.isRecording,
                  self.movieOutput.connection(with: .video) != nil else {
                DispatchQueue.main.async {
                    self.isStartingRecording = false
                    self.message = "La cámara aún no está lista"
                }
                return
            }
            if let conn = self.movieOutput.connection(with: .video), conn.isVideoRotationAngleSupported(angle) {
                conn.videoRotationAngle = angle
            }
            self.setStereoOrientation(for: angle)
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("mov")
            self.movieOutput.startRecording(to: url, recordingDelegate: self)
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
        DispatchQueue.main.async {
            self.isStartingRecording = false
            self.isRecording = true
            self.startTimer()
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        DispatchQueue.main.async {
            self.isStartingRecording = false
            self.isRecording = false
            self.stopTimer()
        }
        var ok = true
        if let error = error as NSError? {
            ok = (error.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool) ?? false
        }
        guard ok else {
            DispatchQueue.main.async { self.message = "La grabación falló" }
            try? FileManager.default.removeItem(at: outputFileURL)
            return
        }
        Task { @MainActor in
            self.processingTask = Task { @MainActor in
                await self.saveRecording(outputFileURL)
            }
        }
    }

    @MainActor
    private func saveRecording(_ outputFileURL: URL) async {
        let post = pendingPost
        let keep = pendingKeepOriginal
        defer {
            processingTask = nil
            try? FileManager.default.removeItem(at: outputFileURL)
        }

        guard let post else {
            do {
                try await PhotoSaver.saveVideo(outputFileURL)
                message = "Vídeo guardado en Fotos"
            } catch {
                message = error.localizedDescription
            }
            return
        }

        processingProgress = 0
        let work = BackgroundWork(title: "Mejorando vídeo") { [weak self] in
            self?.processingTask?.cancel()
        }
        let result: URL
        do {
            result = try await VideoProcessor.process(input: outputFileURL, options: post) { value in
                Task { @MainActor in
                    self.processingProgress = value
                    work.update(value)
                }
            }
        } catch {
            // Si falla o se cancela la mejora, se guarda al menos el original.
            processingProgress = nil
            do {
                try await PhotoSaver.saveVideo(outputFileURL)
                message = "No se pudo mejorar; se guardó el original"
            } catch {
                message = error.localizedDescription
            }
            work.finish(success: false)
            return
        }
        processingProgress = nil
        defer { try? FileManager.default.removeItem(at: result) }

        do {
            if keep { try await PhotoSaver.saveVideo(outputFileURL) }
            try await PhotoSaver.saveVideo(result)
            message = "Vídeo guardado en Fotos"
            work.finish(success: true)
        } catch {
            // Que no se pierda la grabación: se intenta guardar el original.
            if !keep, !(error is PhotoSaver.Denied) {
                try? await PhotoSaver.saveVideo(outputFileURL)
            }
            message = error.localizedDescription
            work.finish(success: false)
        }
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
