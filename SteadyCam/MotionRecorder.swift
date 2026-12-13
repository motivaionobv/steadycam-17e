import CoreMotion
import Foundation

/// Guarda el giro del iPhone mientras se graba, para estabilizar mejor después.
final class MotionRecorder {
    private let manager = CMMotionManager()
    private let queue = OperationQueue()
    private let lock = NSLock()
    private var samples: [GyroSample] = []

    init() { queue.maxConcurrentOperationCount = 1 }

    func start() {
        guard manager.isDeviceMotionAvailable else { return }
        lock.lock()
        samples = []
        lock.unlock()
        manager.deviceMotionUpdateInterval = 1.0 / 100.0
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let r = motion.rotationRate
            self.lock.lock()
            self.samples.append(GyroSample(time: motion.timestamp, x: r.x, y: r.y, z: r.z))
            self.lock.unlock()
        }
    }

    /// Para y devuelve lo medido, con el tiempo contado desde `start`
    /// (segundos desde que se encendió el iPhone, igual que las medidas).
    func stop(recordingStart start: Double) -> [GyroSample] {
        manager.stopDeviceMotionUpdates()
        lock.lock()
        defer { lock.unlock() }
        let out = samples.map { GyroSample(time: $0.time - start, x: $0.x, y: $0.y, z: $0.z) }
        samples = []
        return out
    }
}
