import Foundation

/// Carpeta segura para las grabaciones que aún no están en Fotos.
/// A diferencia de la carpeta temporal, iOS no la vacía: si la app se cierra, el vídeo se recupera al abrirla.
enum RecordingStore {
    private static var folder: URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        var url = base.appendingPathComponent("Grabaciones", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }

    static func newURL() -> URL {
        (folder ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mov")
    }

    /// Grabaciones que quedaron sin guardar, de la más antigua a la más nueva.
    static func pending() -> [URL] {
        guard let folder,
              let files = try? FileManager.default.contentsOfDirectory(at: folder,
                                                                       includingPropertiesForKeys: [.creationDateKey]) else { return [] }
        func date(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
        }
        return files.filter { $0.pathExtension == "mov" }.sorted { date($0) < date($1) }
    }
}

enum TempFiles {
    /// Borra lo que quedó de otras veces. Solo al arrancar, cuando nada lo está usando.
    static func clearAll() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files { try? fm.removeItem(at: file) }
    }
}

/// Archivos temporales de una pantalla: se borran solos cuando la pantalla desaparece.
final class FileBag {
    private var urls: Set<URL> = []

    func add(_ url: URL) { urls.insert(url) }

    func remove(_ url: URL) {
        urls.remove(url)
        try? FileManager.default.removeItem(at: url)
    }

    deinit {
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }
}
