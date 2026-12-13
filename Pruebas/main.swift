import CoreImage
import Foundation

// Pruebas del procesado con movimiento y grano conocidos. Se ejecutan en el Mac de GitHub.

struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func uniform(_ a: Double, _ b: Double) -> Double { Double.random(in: a...b, using: &self) }
    mutating func normal() -> Double {
        let radius = (-2 * log(uniform(1e-12, 1))).squareRoot()
        return radius * cos(2 * Double.pi * uniform(0, 1))
    }
}

typealias Wave = (a: Double, b: Double, phase: Double)

var failures = 0
func check(_ ok: Bool, _ text: String) {
    print(ok ? "OK    \(text)" : "FALLO \(text)")
    if !ok { failures += 1 }
}
func rms(_ a: [Double], _ b: [Double]) -> Double {
    var s = 0.0
    for i in a.indices { s += (a[i] - b[i]) * (a[i] - b[i]) }
    return (s / Double(a.count)).squareRoot()
}
func f4(_ v: Double) -> String { String(format: "%.4f", v) }
func steps(_ v: [Double]) -> [Double] { (1..<v.count).map { v[$0] - v[$0 - 1] } }

// 1) Estimador de movimiento: desplazamientos con fracciones de píxel.
func testEstimator() {
    var rng = Random(state: 1)
    var waves: [Wave] = []
    for _ in 0..<40 { waves.append((rng.uniform(-0.12, 0.12), rng.uniform(-0.12, 0.12), rng.uniform(0, 6.28))) }
    let w = 640, h = 360
    func picture(_ dx: Double, _ dy: Double) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                var v = 0.0
                for k in waves { v += cos(k.a * (Double(x) - dx) + k.b * (Double(y) - dy) + k.phase) }
                let level = 128 + v * 11 + rng.normal() * 2
                out[y * w + x] = UInt8(max(0, min(255, level)))
            }
        }
        return out
    }
    let base = picture(0, 0)
    let small = MotionEstimator.shrink(base, w: w, h: h)
    let region = w / 4 / 3
    let moves: [(Double, Double)] = [(0, 0), (0.4, -0.3), (2.6, 1.2), (-7.35, 4.8), (21.7, -13.1)]
    var worst = 0.0
    for (dx, dy) in moves {
        let next = picture(dx, dy)
        let nextSmall = MotionEstimator.shrink(next, w: w, h: h)
        let guess = MotionEstimator.blockMatch(small, nextSmall, w: w / 4, h: h / 4, x0: 0, x1: region)
        let m = MotionEstimator.refine(base, next, w: w, h: h, x0: 0, x1: region * 4, guess: guess)
        worst = max(worst, abs(Double(m.x) - dx), abs(Double(m.y) - dy))
    }
    check(worst < 0.1, "estimador: error máximo \(f4(worst)) px")
}

// 2) Giroscopio: gente que cruza el 25 % del tiempo y un desfase desconocido.
func testGyro() {
    var rng = Random(state: 2)
    var parts: [[Wave]] = []
    for _ in 0..<3 {
        var axis: [Wave] = []
        for _ in 0..<6 { axis.append((rng.uniform(0.02, 0.12), rng.uniform(2.5, 44), rng.uniform(0, 6.28))) }
        parts.append(axis)
    }
    func rate(_ axis: Int, _ t: Double) -> Double {
        var s = 0.0
        for k in parts[axis] { s += k.a * sin(k.b * t + k.phase) }
        return s
    }
    func turned(_ axis: Int, _ t: Double) -> Double {
        var s = 0.0
        for k in parts[axis] { s -= k.a / k.b * cos(k.b * t + k.phase) }
        return s
    }
    var gyro: [GyroSample] = []
    for i in 0..<1000 {
        let t = -1 + Double(i) * 0.01
        gyro.append(GyroSample(time: t, x: rate(0, t), y: rate(1, t), z: rate(2, t)))
    }
    let times = (0..<240).map { Double($0) / 30 }
    let offset = 0.17
    func path(_ scale: Double, _ axis: Int) -> [Double] {
        times.map { scale * (turned(axis, $0 + offset) - turned(axis, offset)) }
    }
    let real = GyroFusion.Motion(x: path(2600, 1), y: path(-2600, 0), angle: path(1, 2))
    var seen = real
    var driftX = 0.0, driftY = 0.0
    for i in 1..<240 {
        if i % 60 < 15 {
            driftX += 25 + rng.normal() * 8
            driftY += rng.normal() * 8
        }
        seen.x[i] += driftX
        seen.y[i] += driftY
    }
    let before = rms(steps(seen.x), steps(real.x))
    if let fused = GyroFusion.fuse(times: times, motion: seen, gyro: gyro) {
        let after = rms(steps(fused.x), steps(real.x))
        check(after < before / 8, "giroscopio: error \(f4(before)) -> \(f4(after)) px por fotograma")
    } else {
        check(false, "giroscopio: debía aceptar los datos")
    }

    func wander(_ s: Double) -> [Double] {
        var out = [0.0]
        for _ in 1..<240 { out.append(out[out.count - 1] + rng.normal() * s) }
        return out
    }
    let other = GyroFusion.Motion(x: wander(3), y: wander(3), angle: wander(0.001))
    check(GyroFusion.fuse(times: times, motion: other, gyro: gyro) == nil, "giroscopio: descarta datos que no encajan")
}

// 3) Modo noche: menos grano, sin fantasmas detrás de un objeto que se mueve.
func testNight() {
    var rng = Random(state: 3)
    let w = 320, h = 240
    let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    var waves: [Wave] = []
    for _ in 0..<24 { waves.append((rng.uniform(-0.5, 0.5), rng.uniform(-0.5, 0.5), rng.uniform(0, 6.28))) }
    func clean(_ shift: Double, _ box: Int) -> [Float] {
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                var v = 0.0
                for k in waves { v += cos(k.a * (Double(x) - shift) + k.b * Double(y) + k.phase) }
                let inBox = x >= box && x < box + 40 && y >= 90 && y < 150
                out[y * w + x] = Float(inBox ? 0.5 : 0.12 + v * 0.008)
            }
        }
        return out
    }
    func image(_ g: [Float]) -> CIImage {
        var px = [Float](repeating: 1, count: g.count * 4)
        for i in g.indices {
            px[i * 4] = g[i]
            px[i * 4 + 1] = g[i]
            px[i * 4 + 2] = g[i]
        }
        let data = px.withUnsafeBytes { Data($0) }
        return CIImage(bitmapData: data, bytesPerRow: w * 16, size: CGSize(width: w, height: h),
                       format: .RGBAf, colorSpace: space)
    }
    let ctx = CIContext(options: [.workingColorSpace: space])
    func pixels(_ i: CIImage) -> [Float] {
        var px = [Float](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { raw in
            ctx.render(i, toBitmap: raw.baseAddress!, rowBytes: w * 16,
                       bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: space)
        }
        return (0..<(w * h)).map { px[$0 * 4] }
    }
    func error(_ a: [Float], _ b: [Float], _ xs: Range<Int>, _ ys: Range<Int>) -> Double {
        var s = 0.0
        for y in ys {
            for x in xs {
                let d = Double(a[y * w + x] - b[y * w + x])
                s += d * d
            }
        }
        return (s / Double(xs.count * ys.count)).squareRoot()
    }
    let denoiser = TemporalDenoiser()
    var flatIn = 0.0, flatOut = 0.0, boxIn = 0.0, boxOut = 0.0
    for i in 0..<20 {
        let box = 60 + i * 6
        let truth = clean(Double(i) * 1.3, box)
        let noisy = truth.map { $0 + Float(rng.normal() * 0.012) }
        let result = denoiser.process(image(noisy), frame: i) { from, to in (x: CGFloat(to - from) * 1.3, y: 0, angle: 0) }
        let out = pixels(result)
        guard i >= 8 else { continue }
        flatIn += error(noisy, truth, 20..<300, 15..<75) / 12
        flatOut += error(out, truth, 20..<300, 15..<75) / 12
        let near = (box - 25)..<(box + 45)
        boxIn += error(noisy, truth, near, 85..<155) / 12
        boxOut += error(out, truth, near, 85..<155) / 12
    }
    check(flatOut < flatIn * 0.6, "noche: grano \(f4(flatIn)) -> \(f4(flatOut))")
    check(boxOut < boxIn * 1.1, "noche: junto a un objeto en movimiento \(f4(boxIn)) -> \(f4(boxOut))")
}

testEstimator()
testGyro()
testNight()
print(failures == 0 ? "Todas las pruebas pasan" : "\(failures) pruebas fallan")
exit(failures == 0 ? 0 : 1)
