import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Vision
import UIKit

/// Qué mejoras aplicar a un vídeo ya grabado.
struct ProcessOptions {
    var stabilize = true                 // estabilización por software (desplazamiento + giro)
    var strength: StabilizationStrength = .normal
    var followFace = false               // selfie: mantiene la cara centrada y estable
    var denoise = false                  // modo noche: menos grano y sombras más claras
    var blurBackground = false           // modo cine: desenfoca el fondo detrás de la persona
    var trim: CMTimeRange?

    var needsAnalysis: Bool { stabilize || followFace }
}

/// Procesa vídeos: estabiliza, sigue la cara, reduce ruido y desenfoca el fondo.
enum VideoProcessor {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    private struct Params {
        let seconds: Double    // tiempo a cada lado para suavizar (igual a 30 que a 60 fps)
        let zoom: CGFloat      // ampliación para tener margen de recorte
        let maxAngle: CGFloat  // giro máximo que se corrige (radianes)
    }

    private static func params(_ o: ProcessOptions) -> Params {
        o.strength == .normal
            ? Params(seconds: 0.5, zoom: 1.12, maxAngle: 0.035)
            : Params(seconds: 1.5, zoom: 1.28, maxAngle: 0.07)
    }

    /// Siguiendo la cara hace falta más margen para poder centrarla.
    private static let faceParams = Params(seconds: 0.5, zoom: 1.30, maxAngle: 0.05)

    /// Corrección de un fotograma: desplazamiento en píxeles y giro en radianes.
    struct Correction {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var angle: CGFloat = 0
    }

    static func process(input: URL,
                        options: ProcessOptions,
                        progress: @escaping (Double) -> Void) async throws -> URL {
        let asset = AVURLAsset(url: input)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw Failure(errorDescription: "El archivo no tiene vídeo")
        }
        let (naturalSize, transform) = try await track.load(.naturalSize, .preferredTransform)
        let duration = try await asset.load(.duration)
        // Vídeos HDR del carrete (la cámara del iPhone graba en HDR): se mantienen en HDR.
        let isHDR = (try? await track.load(.mediaCharacteristics))?.contains(.containsHDRVideo) ?? false

        let rotated = CGRect(origin: .zero, size: naturalSize).applying(transform)
        let size = CGSize(width: abs(rotated.width), height: abs(rotated.height))

        // --- Paso 1: analizar movimiento o cara ---
        var times: [Double] = [0]
        var corrections: [Correction] = [Correction()]
        var zoom: CGFloat = 1
        let analysisShare = options.needsAnalysis ? 0.5 : 0.0

        if options.needsAnalysis {
            let analysis = try analyze(asset: asset, track: track, transform: transform, size: size,
                                       options: options,
                                       total: (options.trim?.duration ?? duration).seconds,
                                       start: (options.trim?.start ?? .zero).seconds) { progress($0 * analysisShare) }
            if analysis.times.count > 1 {
                times = analysis.times
                if options.followFace, let faces = analysis.faces, faces.contains(where: { $0 != nil }) {
                    corrections = followFace(analysis, faces: faces, size: size)
                    zoom = faceParams.zoom
                } else {
                    // Sin ninguna cara en el vídeo, se estabiliza de forma normal.
                    let p = params(options)
                    corrections = smooth(analysis, params: p, size: size)
                    zoom = p.zoom
                }
            }
        }

        // --- Paso 2: renderizar ---
        let segmenter = options.blurBackground ? PersonSegmenter() : nil
        let denoise = options.denoise
        let finalZoom = zoom
        let finalTimes = times
        let finalCorrections = corrections

        let composition = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            let src = request.sourceImage
            let ext = src.extent
            var img = src

            if denoise {
                img = img.applyingFilter("CINoiseReduction", parameters: [
                    "inputNoiseLevel": 0.035, "inputSharpness": 0.45
                ])
                img = img.applyingFilter("CIHighlightShadowAdjust", parameters: [
                    "inputShadowAmount": 0.35, "inputHighlightAmount": 1.0
                ]).cropped(to: ext)
            }

            if let segmenter, let mask = segmenter.mask(for: src) {
                img = blurBackground(img, mask: mask, extent: ext)
            }

            if finalZoom > 1 {
                let c = finalCorrections[nearestIndex(finalTimes, request.compositionTime.seconds)]
                let cx = ext.midX, cy = ext.midY
                let tr = CGAffineTransform(translationX: c.x, y: c.y)
                    .concatenating(CGAffineTransform(translationX: -cx, y: -cy))
                    .concatenating(CGAffineTransform(rotationAngle: c.angle))
                    .concatenating(CGAffineTransform(scaleX: finalZoom, y: finalZoom))
                    .concatenating(CGAffineTransform(translationX: cx, y: cy))
                img = img.clampedToExtent().transformed(by: tr)
            }
            request.finish(with: img.cropped(to: ext), context: nil)
        }
        if isHDR {
            composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_2020
            composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_2100_HLG
            composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_2020
        } else {
            composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        }

        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("SteadyCam-\(UUID().uuidString)")
            .appendingPathExtension("mov")

        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHEVCHighestQuality) else {
            throw Failure(errorDescription: "No se puede exportar este vídeo")
        }
        exporter.videoComposition = composition
        if let trim = options.trim { exporter.timeRange = trim }

        let poll = Task {
            for await state in exporter.states(updateInterval: 0.2) {
                if case .exporting(let p) = state {
                    progress(analysisShare + p.fractionCompleted * (1 - analysisShare))
                }
            }
        }
        defer { poll.cancel() }

        do {
            try await exporter.export(to: output, as: .mov)
        } catch {
            try? FileManager.default.removeItem(at: output)
            if Task.isCancelled { throw CancellationError() }
            throw Failure(errorDescription: "La exportación falló: \(error.localizedDescription)")
        }
        progress(1)
        return output
    }

    // MARK: - Desenfoque de fondo

    private static func blurBackground(_ img: CIImage, mask: CIImage, extent: CGRect) -> CIImage {
        let sx = extent.width / mask.extent.width
        let sy = extent.height / mask.extent.height
        let scaledMask = mask
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 3 * Double(max(1, extent.width / 1080)))
            .cropped(to: extent)
        // El fondo se desenfoca a 1/4 de resolución y se vuelve a ampliar: mismo aspecto, mucho más rápido.
        let down: CGFloat = 0.25
        let sigma = 16 * Double(max(1, extent.width / 1080)) * Double(down)
        let blurred = img.clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: down, y: down))
            .applyingGaussianBlur(sigma: sigma)
            .transformed(by: CGAffineTransform(scaleX: 1 / down, y: 1 / down))
            .cropped(to: extent)
        let blend = CIFilter.blendWithMask()
        blend.inputImage = img
        blend.backgroundImage = blurred
        blend.maskImage = scaledMask
        return blend.outputImage?.cropped(to: extent) ?? img
    }

    /// Separa a la persona del fondo, con suavizado entre fotogramas.
    /// Para ir más rápido, analiza una copia pequeña y reutiliza la máscara en fotogramas alternos.
    final class PersonSegmenter {
        private let lock = NSLock()
        private var counter = 0
        private var lastMask: CIImage?
        /// 1 = hay una persona; 0 = nadie. Cambia poco a poco para que el desenfoque no aparezca de golpe.
        private var presence: CGFloat?
        private let analysisWidth: CGFloat = 720
        private let handler = VNSequenceRequestHandler()
        private let request: VNGeneratePersonSegmentationRequest = {
            let r = VNGeneratePersonSegmentationRequest()
            r.qualityLevel = .balanced
            r.outputPixelFormat = kCVPixelFormatType_OneComponent8
            return r
        }()

        /// Máscara de la persona, o nil si no hay nadie (entonces no se desenfoca nada).
        func mask(for image: CIImage) -> CIImage? {
            lock.lock(); defer { lock.unlock() }
            counter += 1
            if counter % 2 == 0, presence != nil { return lastMask }
            let scale = min(1, analysisWidth / max(1, image.extent.width))
            let small = image
                .transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            do {
                try handler.perform([request], on: small)
                guard let buffer = request.results?.first?.pixelBuffer else { return lastMask }
                let target: CGFloat = Self.coverage(buffer) > 0.005 ? 1 : 0
                let current = presence.map { $0 + max(-0.15, min(0.15, target - $0)) } ?? target
                presence = current
                guard current > 0.001 else {
                    lastMask = nil
                    return nil
                }
                var mask = CIImage(cvPixelBuffer: buffer)
                if current < 0.999 {
                    // Sube la máscara hacia el blanco: cuanto menos "presencia", menos desenfoque.
                    let lift = 1 - current
                    mask = mask.applyingFilter("CIColorMatrix", parameters: [
                        "inputBiasVector": CIVector(x: lift, y: lift, z: lift, w: 0)
                    ]).applyingFilter("CIColorClamp")
                }
                lastMask = mask
                return mask
            } catch {
                return lastMask
            }
        }

        /// Parte de la imagen (0…1) que ocupa la persona.
        private static func coverage(_ buffer: CVPixelBuffer) -> Double {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            var hits = 0, total = 0
            var y = 0
            while y < h {
                var x = 0
                while x < w {
                    if base[y * stride + x] > 127 { hits += 1 }
                    total += 1
                    x += 4
                }
                y += 4
            }
            return total > 0 ? Double(hits) / Double(total) : 0
        }
    }

    // MARK: - Análisis

    private struct Analysis {
        var times: [Double] = []
        var path: [CGPoint] = []      // posición acumulada del contenido (píxeles, ejes de Core Image)
        var angles: [CGFloat] = []    // giro acumulado del contenido (radianes)
        var faces: [CGPoint?]?        // centro de la cara en cada fotograma
    }

    /// Cuánto se reduce la miniatura fina para la primera búsqueda, rápida y aproximada.
    private static let coarseFactor = 4

    private static func analyze(asset: AVAsset, track: AVAssetTrack, transform: CGAffineTransform,
                                size: CGSize, options: ProcessOptions, total: Double, start: Double,
                                progress: (Double) -> Void) throws -> Analysis {
        let reader = try AVAssetReader(asset: asset)
        if let trim = options.trim { reader.timeRange = trim }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ])
        out.alwaysCopiesSampleData = false
        guard reader.canAdd(out) else { throw Failure(errorDescription: "No se puede leer el vídeo") }
        reader.add(out)
        guard reader.startReading() else { throw Failure(errorDescription: "No se puede leer el vídeo") }

        let ctx = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
        let f = coarseFactor
        let w = size.width >= size.height ? 640 : 480
        let h = max(192, Int((CGFloat(w) * size.height / size.width).rounded()) / f * f)
        let cw = w / f, ch = h / f
        let rowSign: CGFloat = bitmapIsTopDown(ctx) ? -1 : 1
        let pxX = size.width / CGFloat(w)
        let pxY = size.height / CGFloat(h)
        let coarseRegion = cw / 3
        let regionWidth = coarseRegion * f
        // Distancia entre los centros de las regiones izquierda y derecha, en píxeles reales.
        let leftCenter = CGFloat(regionWidth) / 2
        let rightCenter = CGFloat(w) - CGFloat(regionWidth) / 2
        let lever = (rightCenter - leftCenter) * pxX

        let faceWidth: CGFloat = 360
        let faceScale = faceWidth / size.width

        var a = Analysis()
        if options.followFace { a.faces = [] }
        var prev: [UInt8]?
        var prevCoarse: [UInt8] = []
        var cum = CGPoint.zero
        var cumAngle: CGFloat = 0
        var buffer = [UInt8](repeating: 0, count: w * h)
        var frame = 0
        var lastFace: CGPoint?

        while reader.status == .reading {
            try Task.checkCancellation()
            let done: Bool = autoreleasepool {
                guard let sample = out.copyNextSampleBuffer() else { return true }
                guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return false }
                let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds

                // preferredTransform usa ejes de UIKit (y hacia abajo); Core Image tiene y hacia arriba.
                // Se invierte el eje y antes y después para que el giro salga en el sentido correcto.
                let flip = CGAffineTransform(scaleX: 1, y: -1)
                var img = CIImage(cvPixelBuffer: pixels)
                    .transformed(by: flip).transformed(by: transform).transformed(by: flip)
                img = img.transformed(by: CGAffineTransform(translationX: -img.extent.origin.x, y: -img.extent.origin.y))

                if options.followFace {
                    // Cara: se busca cada 3 fotogramas y se repite la última posición entre medias.
                    if frame % 3 == 0 {
                        let small = img.transformed(by: CGAffineTransform(scaleX: faceScale, y: faceScale))
                        if let cg = ctx.createCGImage(small, from: small.extent) {
                            let req = VNDetectFaceRectanglesRequest()
                            try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
                            if let face = req.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width }) {
                                let bb = face.boundingBox
                                lastFace = CGPoint(x: bb.midX * size.width, y: bb.midY * size.height)
                            }
                        }
                    }
                    a.faces?.append(lastFace)
                }

                let thumb = img.transformed(by: CGAffineTransform(scaleX: CGFloat(w) / size.width,
                                                                  y: CGFloat(h) / size.height),
                                            highQualityDownsample: true)
                buffer.withUnsafeMutableBytes { raw in
                    ctx.render(thumb, toBitmap: raw.baseAddress!, rowBytes: w,
                               bounds: CGRect(x: 0, y: 0, width: w, height: h),
                               format: .L8, colorSpace: nil)
                }
                let coarse = shrink(buffer, w: w, h: h)
                if let prev {
                    let l0 = blockMatch(prevCoarse, coarse, w: cw, h: ch, x0: 0, x1: coarseRegion)
                    let r0 = blockMatch(prevCoarse, coarse, w: cw, h: ch, x0: cw - coarseRegion, x1: cw)
                    let left = refine(prev, buffer, w: w, h: h, x0: 0, x1: regionWidth, guess: l0)
                    let right = refine(prev, buffer, w: w, h: h, x0: w - regionWidth, x1: w, guess: r0)
                    let yLeft = left.y * pxY * rowSign
                    let yRight = right.y * pxY * rowSign
                    cum.x += (left.x + right.x) / 2 * pxX
                    cum.y += (yLeft + yRight) / 2
                    cumAngle += max(-0.05, min(0.05, atan2(yRight - yLeft, lever)))
                }
                prev = buffer
                prevCoarse = coarse
                a.path.append(cum)
                a.angles.append(cumAngle)

                a.times.append(t)
                frame += 1
                if total > 0 { progress(min(1, max(0, (t - start) / total))) }
                return false
            }
            if done { break }
        }
        if reader.status == .failed {
            throw Failure(errorDescription: reader.error?.localizedDescription ?? "Error al leer el vídeo")
        }
        return a
    }

    /// Comprueba si la fila 0 del mapa de bits es la parte de arriba de la imagen.
    private static func bitmapIsTopDown(_ ctx: CIContext) -> Bool {
        let top = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 1, width: 1, height: 1))
        let image = top.composited(over: CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 2)))
        var px = [UInt8](repeating: 0, count: 2)
        px.withUnsafeMutableBytes { raw in
            ctx.render(image, toBitmap: raw.baseAddress!, rowBytes: 1,
                       bounds: CGRect(x: 0, y: 0, width: 1, height: 2), format: .L8, colorSpace: nil)
        }
        return px[0] > px[1]
    }

    /// Busca el desplazamiento (dx, dy) con el que el contenido de `a` aparece en `b`,
    /// mirando solo las columnas x0..<x1.
    private static func blockMatch(_ a: [UInt8], _ b: [UInt8], w: Int, h: Int, x0: Int, x1: Int) -> (Int, Int) {
        let range = 12
        let margin = range + 2
        let xs = max(x0, margin), xe = min(x1, w - margin)
        guard xe - xs > 8, h > 2 * margin + 8 else { return (0, 0) }
        var best = (0, 0)
        var bestCost = Int.max
        a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in
                for dy in -range...range {
                    for dx in -range...range {
                        var cost = 0
                        var y = margin
                        while y < h - margin {
                            let rowA = y * w
                            let rowB = (y + dy) * w + dx
                            var x = xs
                            while x < xe {
                                let d = Int(pa[rowA + x]) - Int(pb[rowB + x])
                                cost += d < 0 ? -d : d
                                x += 2
                            }
                            if cost > bestCost { break }
                            y += 2
                        }
                        if cost < bestCost || (cost == bestCost && abs(dx) + abs(dy) < abs(best.0) + abs(best.1)) {
                            bestCost = cost
                            best = (dx, dy)
                        }
                    }
                }
            }
        }
        return best
    }

    /// Reduce la miniatura `coarseFactor` veces haciendo la media de cada bloque.
    private static func shrink(_ a: [UInt8], w: Int, h: Int) -> [UInt8] {
        let f = coarseFactor
        let cw = w / f, ch = h / f
        var out = [UInt8](repeating: 0, count: cw * ch)
        a.withUnsafeBufferPointer { pa in
            for y in 0..<ch {
                for x in 0..<cw {
                    var sum = 0
                    for j in 0..<f {
                        let row = (y * f + j) * w + x * f
                        for i in 0..<f { sum += Int(pa[row + i]) }
                    }
                    out[y * cw + x] = UInt8(sum / (f * f))
                }
            }
        }
        return out
    }

    /// Afina el desplazamiento de `blockMatch` sobre la miniatura fina, hasta fracciones de píxel.
    /// Sin esta precisión, en 4K el temblor suave no se ve y la corrección va a saltos.
    private static func refine(_ a: [UInt8], _ b: [UInt8], w: Int, h: Int, x0: Int, x1: Int,
                               guess: (Int, Int)) -> CGPoint {
        let gx = guess.0 * coarseFactor, gy = guess.1 * coarseFactor
        let reach = 5
        let mx = abs(gx) + reach + 2, my = abs(gy) + reach + 2
        let xs = max(x0, mx), xe = min(x1, w - mx)
        let ys = my, ye = h - my
        guard xe - xs > 16, ye - ys > 16 else { return CGPoint(x: gx, y: gy) }

        return a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in
                // 1) Mejor píxel entero alrededor de la estimación.
                var best = (gx, gy)
                var bestCost = Int.max
                for dy in (gy - reach)...(gy + reach) {
                    for dx in (gx - reach)...(gx + reach) {
                        var cost = 0
                        var y = ys
                        while y < ye {
                            let rowA = y * w
                            let rowB = (y + dy) * w + dx
                            var x = xs
                            while x < xe {
                                let d = Int(pa[rowA + x]) - Int(pb[rowB + x])
                                cost += d < 0 ? -d : d
                                x += 4
                            }
                            if cost >= bestCost { break }
                            y += 4
                        }
                        if cost < bestCost {
                            bestCost = cost
                            best = (dx, dy)
                        }
                    }
                }

                // 2) Fracción de píxel por mínimos cuadrados (Lucas-Kanade).
                let (dx, dy) = best
                var xx = 0.0, yy = 0.0, xy = 0.0, xd = 0.0, yd = 0.0
                var count = 0
                var y = ys
                while y < ye {
                    let rowA = y * w
                    let rowB = (y + dy) * w + dx
                    var x = xs
                    while x < xe {
                        let i = rowA + x, j = rowB + x
                        let d = Int(pa[i]) - Int(pb[j])
                        // Diferencias muy grandes: algo se mueve dentro de la escena, no la cámara.
                        if abs(d) <= 40 {
                            let sumX = Int(pa[i + 1]) - Int(pa[i - 1]) + Int(pb[j + 1]) - Int(pb[j - 1])
                            let sumY = Int(pa[i + w]) - Int(pa[i - w]) + Int(pb[j + w]) - Int(pb[j - w])
                            let ix = Double(sumX) / 4, iy = Double(sumY) / 4
                            xx += ix * ix
                            yy += iy * iy
                            xy += ix * iy
                            xd += ix * Double(d)
                            yd += iy * Double(d)
                            count += 1
                        }
                        x += 2
                    }
                    y += 2
                }
                let trace = xx + yy
                let det = xx * yy - xy * xy
                // Zona lisa, sin detalle suficiente: se queda con el píxel entero.
                guard count > 0, trace >= Double(count) * 0.5, det > 0.001 * trace * trace else {
                    return CGPoint(x: dx, y: dy)
                }
                let ux = (yy * xd - xy * yd) / det
                let uy = (xx * yd - xy * xd) / det
                return CGPoint(x: Double(dx) + max(-1, min(1, ux)), y: Double(dy) + max(-1, min(1, uy)))
            }
        }
    }

    // MARK: - Suavizado

    /// Pasa un tiempo a número de fotogramas según los fps reales del vídeo.
    private static func frames(_ seconds: Double, times: [Double]) -> Int {
        guard times.count > 1, let first = times.first, let last = times.last, last > first else { return 1 }
        return max(1, Int((seconds * Double(times.count - 1) / (last - first)).rounded()))
    }

    private static func movingAverage(_ v: [CGFloat], radius: Int) -> [CGFloat] {
        let n = v.count
        var sum = [CGFloat](repeating: 0, count: n + 1)
        for i in 0..<n { sum[i + 1] = sum[i] + v[i] }
        return (0..<n).map { i in
            let lo = max(0, i - radius), hi = min(n - 1, i + radius)
            return (sum[hi + 1] - sum[lo]) / CGFloat(hi - lo + 1)
        }
    }

    private static func smooth(_ a: Analysis, params p: Params, size: CGSize) -> [Correction] {
        let xs = a.path.map(\.x), ys = a.path.map(\.y)
        let radius = frames(p.seconds, times: a.times)
        let sx = movingAverage(xs, radius: radius)
        let sy = movingAverage(ys, radius: radius)
        let sa = movingAverage(a.angles, radius: radius)
        let maxX = size.width * (1 - 1 / p.zoom) / 2 * 0.85
        let maxY = size.height * (1 - 1 / p.zoom) / 2 * 0.85
        return (0..<a.path.count).map { i in
            Correction(x: clamp(sx[i] - xs[i], maxX),
                       y: clamp(sy[i] - ys[i], maxY),
                       angle: clamp(sa[i] - a.angles[i], p.maxAngle))
        }
    }

    /// Selfie: quita el temblor de la cámara y lleva la cara, poco a poco, al centro del encuadre.
    private static func followFace(_ a: Analysis, faces: [CGPoint?], size: CGSize) -> [Correction] {
        let p = faceParams
        let n = faces.count
        guard let first = faces.compactMap({ $0 }).first else { return [Correction](repeating: Correction(), count: n) }
        let radius = frames(p.seconds, times: a.times)
        let xs = a.path.map(\.x), ys = a.path.map(\.y)
        let sx = movingAverage(xs, radius: radius)
        let sy = movingAverage(ys, radius: radius)
        let sa = movingAverage(a.angles, radius: radius)

        // Dónde queda la cara una vez quitado el temblor.
        var steady = [CGPoint](repeating: first, count: n)
        var last = first
        for i in 0..<n {
            if let f = faces[i] { last = f }
            steady[i] = CGPoint(x: last.x + sx[i] - xs[i], y: last.y + sy[i] - ys[i])
        }
        let faceX = movingAverage(steady.map(\.x), radius: radius)
        let faceY = movingAverage(steady.map(\.y), radius: radius)

        let maxX = size.width * (1 - 1 / p.zoom) / 2 * 0.85
        let maxY = size.height * (1 - 1 / p.zoom) / 2 * 0.85
        // La cara se coloca un poco por encima del centro, como en un retrato.
        let target = CGPoint(x: size.width / 2, y: size.height * 0.56)
        return (0..<n).map { i in
            // El centrado deja sitio para que la corrección del temblor no llegue al borde.
            let centerX = clamp(target.x - faceX[i], maxX * 0.75)
            let centerY = clamp(target.y - faceY[i], maxY * 0.75)
            return Correction(x: clamp(centerX + sx[i] - xs[i], maxX),
                              y: clamp(centerY + sy[i] - ys[i], maxY),
                              angle: clamp(sa[i] - a.angles[i], p.maxAngle))
        }
    }

    private static func clamp(_ v: CGFloat, _ limit: CGFloat) -> CGFloat {
        min(limit, max(-limit, v))
    }

    private static func nearestIndex(_ times: [Double], _ t: Double) -> Int {
        var lo = 0, hi = times.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if times[mid] < t { lo = mid + 1 } else { hi = mid }
        }
        if lo > 0, abs(times[lo - 1] - t) < abs(times[lo] - t) { return lo - 1 }
        return lo
    }
}
