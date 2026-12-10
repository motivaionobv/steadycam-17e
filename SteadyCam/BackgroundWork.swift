import BackgroundTasks
import UIKit

/// Mantiene vivo el procesado de un vídeo aunque salgas de la app.
///
/// En iOS 26 pide una "tarea continuada": el sistema muestra el progreso fuera de la app
/// y deja terminar el trabajo. Si no está disponible, usa el tiempo extra normal de iOS (unos segundos).
@MainActor
final class BackgroundWork {
    private var legacyID: UIBackgroundTaskIdentifier = .invalid
    private var continued: AnyObject?
    private var fraction: Double = 0
    private var finished = false
    private let onExpire: @MainActor () -> Void

    /// `onExpire` se llama si iOS (o el usuario desde el aviso del sistema) cancela el trabajo.
    init(title: String, onExpire: @escaping @MainActor () -> Void) {
        self.onExpire = onExpire
        legacyID = UIApplication.shared.beginBackgroundTask(withName: "SteadyCam") { [weak self] in
            Task { @MainActor in self?.endLegacy() }
        }
        if #available(iOS 26.0, *) { startContinued(title: title) }
    }

    func update(_ value: Double) {
        fraction = max(0, min(1, value))
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = Int64(fraction * 100)
            task.updateTitle(task.title, subtitle: "\(Int(fraction * 100)) %")
        }
    }

    func finish(success: Bool) {
        guard !finished else { return }
        finished = true
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = 100
            task.setTaskCompleted(success: success)
        }
        continued = nil
        endLegacy()
    }

    private func endLegacy() {
        guard legacyID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(legacyID)
        legacyID = .invalid
    }

    // MARK: - iOS 26

    /// Prefijo permitido en Info.plist (BGTaskSchedulerPermittedIdentifiers), sin el ".*".
    private static var allowedPrefix: String? {
        guard let ids = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String],
              let pattern = ids.first(where: { $0.hasSuffix(".*") }) else { return nil }
        return String(pattern.dropLast(2))
    }

    @available(iOS 26.0, *)
    private func startContinued(title: String) {
        guard let prefix = Self.allowedPrefix else { return }
        let identifier = "\(prefix).\(UUID().uuidString)"
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { [weak self] task in
            Task { @MainActor in
                guard let self, let task = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.attach(task)
            }
        }
        guard registered else { return }

        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: "Empezando…")
        request.strategy = .fail
        // Para seguir usando la GPU (filtros de imagen) en segundo plano, si el iPhone lo permite.
        if BGTaskScheduler.supportedResources.contains(.gpu) {
            request.requiredResources = .gpu
        }
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Sin tarea continuada: queda el tiempo extra normal.
        }
    }

    @available(iOS 26.0, *)
    private func attach(_ task: BGContinuedProcessingTask) {
        if finished {
            task.setTaskCompleted(success: true)
            return
        }
        continued = task
        task.progress.totalUnitCount = 100
        task.progress.completedUnitCount = Int64(fraction * 100)
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                guard let self, !self.finished else { return }
                self.onExpire()
            }
        }
    }
}
