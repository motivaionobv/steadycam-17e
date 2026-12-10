import SwiftUI
import CoreMotion
import UIKit

/// Cuadrícula de tercios.
struct GridOverlay: View {
    var body: some View {
        GeometryReader { geo in
            Path { p in
                let w = geo.size.width, h = geo.size.height
                for i in 1...2 {
                    let x = w * CGFloat(i) / 3
                    let y = h * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: h))
                    p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: w, y: y))
                }
            }
            .stroke(Color.white.opacity(0.28), lineWidth: 0.7)
        }
        .ignoresSafeArea()
    }
}

/// Lee la inclinación del iPhone respecto al horizonte.
final class MotionLevel: ObservableObject {
    @Published var angle: Double = 0      // giro del iPhone en radianes
    @Published var isFlat = false
    private let manager = CMMotionManager()

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30.0
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let g = motion?.gravity else { return }
            self.isFlat = abs(g.z) > 0.85
            self.angle = atan2(g.x, -g.y)
        }
    }

    func stop() { manager.stopDeviceMotionUpdates() }
}

/// Línea de nivel: se pone cian cuando el iPhone está recto.
struct LevelIndicator: View {
    @StateObject private var motion = MotionLevel()

    private var nearest: Double {
        let quarter = Double.pi / 2
        return (motion.angle / quarter).rounded() * quarter
    }
    private var deviation: Double { motion.angle - nearest }

    var body: some View {
        let level = abs(deviation) < (1.0 * .pi / 180)
        ZStack {
            if !motion.isFlat {
                HStack(spacing: 0) {
                    Rectangle().frame(width: 50, height: 2)
                    Spacer().frame(width: 30)
                    Rectangle().frame(width: 50, height: 2)
                }
                .foregroundStyle(level ? Theme.accent : .white.opacity(0.8))
                .rotationEffect(.radians(-deviation))

                HStack(spacing: 0) {
                    Rectangle().frame(width: 20, height: 2)
                    Spacer().frame(width: 150)
                    Rectangle().frame(width: 20, height: 2)
                }
                .foregroundStyle(level ? Theme.accent : .white.opacity(0.45))
            }
        }
        .rotationEffect(.radians(-nearest))
        .animation(.easeOut(duration: 0.1), value: deviation)
        .onAppear { motion.start() }
        .onDisappear { motion.stop() }
    }
}

/// Giro que deben tener los iconos para verse rectos (como en la cámara del iPhone).
final class DeviceRotation: ObservableObject {
    @Published var degrees: Double = 0
    private var observer: NSObjectProtocol?

    init() {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        observer = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.update()
        }
        update()
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }

    private func update() {
        // Boca arriba, boca abajo o al revés: se deja el giro que había.
        switch UIDevice.current.orientation {
        case .portrait: degrees = 0
        case .landscapeLeft: degrees = 90
        case .landscapeRight: degrees = -90
        default: break
        }
    }
}

extension View {
    /// Gira el contenido para que se lea recto con el iPhone en horizontal.
    func uprightRotation(_ degrees: Double) -> some View {
        rotationEffect(.degrees(degrees))
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: degrees)
    }
}
