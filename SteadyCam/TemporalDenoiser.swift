import CoreGraphics
import CoreImage
import CoreVideo
import Foundation

/// Quita grano combinando cada fotograma con los anteriores, ya alineados.
/// El grano cambia en cada fotograma y se cancela; el detalle se repite y se conserva.
/// Donde algo se mueve se usa solo el fotograma actual, para no dejar fantasmas.
final class TemporalDenoiser {
    typealias Shift = (x: CGFloat, y: CGFloat, angle: CGFloat)

    private let lock = NSLock()
    private let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let context: CIContext
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private var previous: (frame: Int, image: CIImage)?

    /// Cuánto pesan los fotogramas anteriores.
    private let memory = 0.7

    init() {
        context = CIContext(options: [.workingColorSpace: space, .workingFormat: CIFormat.RGBAh,
                                      .cacheIntermediates: false])
    }

    /// `motion(a, b)` dice cuánto se movió el contenido entre los fotogramas a y b.
    func process(_ image: CIImage, frame: Int, motion: (Int, Int) -> Shift) -> CIImage {
        lock.lock()
        defer { lock.unlock() }
        let ext = image.extent
        if let previous, previous.frame == frame, previous.image.extent == ext { return previous.image }

        var out = image
        // Si hay un salto en el vídeo, se empieza de cero.
        if let previous, frame > previous.frame, frame - previous.frame <= 3, previous.image.extent == ext {
            out = combine(image, aligned(previous.image, motion(previous.frame, frame)), extent: ext)
        }
        // Hay que dibujarlo ya: si no, cada fotograma arrastraría las operaciones de todos los anteriores.
        guard let rendered = render(out, extent: ext) else {
            previous = nil
            return image
        }
        previous = (frame, rendered)
        return rendered
    }

    private func aligned(_ image: CIImage, _ m: Shift) -> CIImage {
        // Con el iPhone quieto no se toca: así no se pierde nada de nitidez.
        if abs(m.x) < 0.15, abs(m.y) < 0.15, abs(m.angle) < 0.0001 { return image }
        let ext = image.extent
        let t = CGAffineTransform(translationX: -ext.midX, y: -ext.midY)
            .concatenating(CGAffineTransform(rotationAngle: m.angle))
            .concatenating(CGAffineTransform(translationX: ext.midX + m.x, y: ext.midY + m.y))
        return image.clampedToExtent().transformed(by: t).cropped(to: ext)
    }

    private func combine(_ current: CIImage, _ past: CIImage, extent: CGRect) -> CIImage {
        // La diferencia se mira en una copia suavizada, para no confundir el grano con movimiento.
        let sigma = 2 * Double(max(1, min(extent.width, extent.height) / 1080))
        func soft(_ i: CIImage) -> CIImage {
            i.applyingFilter("CILinearToSRGBToneCurve").clampedToExtent()
                .applyingGaussianBlur(sigma: sigma).cropped(to: extent)
        }
        let low: CGFloat = 0.02, high: CGFloat = 0.06
        let gain = 1 / (high - low), bias = -low / (high - low)
        // Blanco donde algo se mueve, negro donde no.
        let moving = soft(current)
            .applyingFilter("CIColorAbsoluteDifference", parameters: ["inputImage2": soft(past)])
            .applyingFilter("CIMaximumComponent")
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 1)
            ])
            .applyingFilter("CIColorClamp")
        let mixed = current.applyingFilter("CIDissolveTransition", parameters: [
            "inputTargetImage": past, "inputTime": memory
        ])
        return current.applyingFilter("CIBlendWithMask", parameters: [
            "inputBackgroundImage": mixed, "inputMaskImage": moving
        ]).cropped(to: extent)
    }

    private func render(_ image: CIImage, extent: CGRect) -> CIImage? {
        if pool == nil || poolSize != extent.size {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf,
                kCVPixelBufferWidthKey as String: Int(extent.width),
                kCVPixelBufferHeightKey as String: Int(extent.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            poolSize = extent.size
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return nil }
        let destination = CIRenderDestination(pixelBuffer: buffer)
        destination.colorSpace = space
        let moved = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        do {
            let task = try context.startTask(toRender: moved, to: destination)
            _ = try task.waitUntilCompleted()
        } catch {
            return nil
        }
        return CIImage(cvPixelBuffer: buffer, options: [.colorSpace: space])
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
    }
}
