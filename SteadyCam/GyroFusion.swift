import Foundation

/// Giro del iPhone en un instante (rad/s), medido por el giroscopio.
struct GyroSample {
    var time: Double
    var x: Double
    var y: Double
    var z: Double
}

/// Une el movimiento visto en la imagen con el medido por el giroscopio.
///
/// No hace falta saber la orientación del iPhone, la lente ni el instante exacto en que empezó el vídeo:
/// se calcula qué combinación de los tres giros explica mejor lo que se ve. Donde la imagen y el giroscopio
/// coinciden manda la imagen (más fina); donde no, por ejemplo si pasa gente por delante, manda el giroscopio.
enum GyroFusion {
    struct Motion {
        var x: [Double]
        var y: [Double]
        var angle: [Double]
    }

    /// `motion` es el movimiento acumulado en cada fotograma; `gyro` usa la misma escala de tiempo que
    /// `times`, con un desfase de hasta 0,8 s. Devuelve nil si los datos no encajan.
    static func fuse(times: [Double], motion: Motion, gyro: [GyroSample]) -> Motion? {
        let n = times.count - 1
        guard n >= 30, gyro.count >= 50,
              motion.x.count == n + 1, motion.y.count == n + 1, motion.angle.count == n + 1 else { return nil }
        let track = Integral(gyro)
        let seen = [deltas(motion.x), deltas(motion.y), deltas(motion.angle)]

        // Para calibrar bastan unos cientos de fotogramas repartidos por el vídeo.
        let step = max(1, n / 600)
        let picks = Array(stride(from: 0, to: n, by: step))
        let seenPicks = seen.map { v in picks.map { v[$0] } }

        func score(_ offset: Double) -> Double {
            let g = picks.map { track.turn(from: times[$0] + offset, to: times[$0 + 1] + offset) }
            return (fit(g, seenPicks[0]).quality + fit(g, seenPicks[1]).quality) / 2
        }
        var best = (offset: 0.0, quality: Double.infinity)
        func search(_ center: Double, reach: Int, by size: Double) {
            for i in -reach...reach {
                let offset = center + Double(i) * size
                let q = score(offset)
                if q < best.quality { best = (offset, q) }
            }
        }
        search(0, reach: 40, by: 0.02)
        search(best.offset, reach: 5, by: 0.004)
        guard best.quality < 0.5 else { return nil }

        let turns = (0..<n).map { track.turn(from: times[$0] + best.offset, to: times[$0 + 1] + best.offset) }
        let turnPicks = picks.map { turns[$0] }
        var result: [[Double]] = []
        for axis in 0..<3 {
            let model = fit(turnPicks, seenPicks[axis])
            guard model.quality < 0.6 else {
                result.append(accumulate(seen[axis]))
                continue
            }
            var fused = [Double](repeating: 0, count: n)
            for i in 0..<n {
                let predicted = dot(model.weights, turns[i])
                let r = abs(seen[axis][i] - predicted) / (3 * model.spread)
                let trust = 1 / (1 + r * r * r * r)
                fused[i] = trust * seen[axis][i] + (1 - trust) * predicted
            }
            result.append(accumulate(fused))
        }
        return Motion(x: result[0], y: result[1], angle: result[2])
    }

    // MARK: - Cálculo

    private typealias Vec = (Double, Double, Double)

    private static func dot(_ a: Vec, _ b: Vec) -> Double { a.0 * b.0 + a.1 * b.1 + a.2 * b.2 }

    private static func deltas(_ v: [Double]) -> [Double] {
        (1..<v.count).map { v[$0] - v[$0 - 1] }
    }

    private static func accumulate(_ d: [Double]) -> [Double] {
        var out = [0.0]
        out.reserveCapacity(d.count + 1)
        for v in d { out.append(out[out.count - 1] + v) }
        return out
    }

    private static func median(_ v: [Double]) -> Double {
        let s = v.sorted()
        return s.isEmpty ? 0 : s[s.count / 2]
    }

    private struct Fit {
        var weights: Vec
        var spread: Double    // error típico
        var quality: Double   // 0 = encaje perfecto, 1 = no explica nada
    }

    /// Mínimos cuadrados que ignoran los fotogramas que no encajan.
    private static func fit(_ g: [Vec], _ v: [Double]) -> Fit {
        var trace = 0.0
        for a in g { trace += dot(a, a) }
        let ridge = 1e-4 * trace / 3 + 1e-12
        var w = [Double](repeating: 1, count: v.count)
        var m: Vec = (0, 0, 0)
        var residual = v.map { abs($0) }
        var spread = 1e-9
        for _ in 0..<12 {
            var a = ridge, b = 0.0, c = 0.0, d = ridge, e = 0.0, f = ridge
            var p = 0.0, q = 0.0, r = 0.0
            for i in v.indices {
                let k = g[i], wi = w[i]
                a += wi * k.0 * k.0
                b += wi * k.0 * k.1
                c += wi * k.0 * k.2
                d += wi * k.1 * k.1
                e += wi * k.1 * k.2
                f += wi * k.2 * k.2
                p += wi * k.0 * v[i]
                q += wi * k.1 * v[i]
                r += wi * k.2 * v[i]
            }
            let c0 = d * f - e * e
            let c1 = c * e - b * f
            let c2 = b * e - c * d
            let det = a * c0 + b * c1 + c * c2
            guard abs(det) > 1e-300 else { break }
            let c3 = a * f - c * c
            let c4 = b * c - a * e
            let c5 = a * d - b * b
            let m0 = (c0 * p + c1 * q + c2 * r) / det
            let m1 = (c1 * p + c3 * q + c4 * r) / det
            let m2 = (c2 * p + c4 * q + c5 * r) / det
            m = (m0, m1, m2)
            for i in v.indices { residual[i] = abs(v[i] - dot(m, g[i])) }
            spread = 1.4826 * median(residual) + 1e-9
            for i in v.indices {
                let t = residual[i] / (2 * spread)
                w[i] = 1 / (1 + t * t)
            }
        }
        let typical = median(v.map { abs($0) }) + 1e-9
        return Fit(weights: m, spread: spread, quality: median(residual) / typical)
    }

    /// Giro acumulado, para saber cuánto giró el iPhone entre dos instantes.
    private struct Integral {
        private let times: [Double]
        private let sums: [Vec]

        init(_ samples: [GyroSample]) {
            let s = samples.sorted { $0.time < $1.time }
            var total: Vec = (0, 0, 0)
            var out: [Vec] = [total]
            for i in 1..<s.count {
                let half = (s[i].time - s[i - 1].time) / 2
                total.0 += (s[i].x + s[i - 1].x) * half
                total.1 += (s[i].y + s[i - 1].y) * half
                total.2 += (s[i].z + s[i - 1].z) * half
                out.append(total)
            }
            times = s.map { $0.time }
            sums = out
        }

        private func value(at t: Double) -> Vec {
            if t <= times[0] { return sums[0] }
            if t >= times[times.count - 1] { return sums[sums.count - 1] }
            var lo = 0, hi = times.count - 1
            while hi - lo > 1 {
                let mid = (lo + hi) / 2
                if times[mid] <= t { lo = mid } else { hi = mid }
            }
            let span = times[hi] - times[lo]
            let k = span > 0 ? (t - times[lo]) / span : 0
            let a = sums[lo], b = sums[hi]
            return (a.0 + (b.0 - a.0) * k, a.1 + (b.1 - a.1) * k, a.2 + (b.2 - a.2) * k)
        }

        func turn(from t0: Double, to t1: Double) -> Vec {
            let a = value(at: t0), b = value(at: t1)
            return (b.0 - a.0, b.1 - a.1, b.2 - a.2)
        }
    }
}
