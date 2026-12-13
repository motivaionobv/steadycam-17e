import CoreGraphics
import Foundation

/// Mide cuánto se ha movido la imagen entre dos miniaturas en gris.
enum MotionEstimator {
    /// Cuánto se reduce la miniatura fina para la primera búsqueda, rápida y aproximada.
    static let coarseFactor = 4

    /// Busca el desplazamiento (dx, dy) con el que el contenido de `a` aparece en `b`,
    /// mirando solo las columnas x0..<x1.
    static func blockMatch(_ a: [UInt8], _ b: [UInt8], w: Int, h: Int, x0: Int, x1: Int) -> (Int, Int) {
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
    static func shrink(_ a: [UInt8], w: Int, h: Int) -> [UInt8] {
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
    static func refine(_ a: [UInt8], _ b: [UInt8], w: Int, h: Int, x0: Int, x1: Int,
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
}
