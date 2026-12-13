import Foundation
import Combine

enum StabilizationStrength: String, CaseIterable, Identifiable {
    case normal, extreme
    var id: String { rawValue }
    var label: String { self == .normal ? "Normal" : "Extrema" }
    var detail: String {
        self == .normal ? "Recorta poco la imagen" : "Tipo Action Mode, recorta más"
    }
}

enum VideoQuality: String, CaseIterable, Identifiable {
    case uhd30, uhd60, hd30, hd60
    var id: String { rawValue }
    var label: String {
        switch self {
        case .uhd30: return "4K · 30"
        case .uhd60: return "4K · 60"
        case .hd30: return "HD · 30"
        case .hd60: return "HD · 60"
        }
    }
    var width: Int32 { (self == .uhd30 || self == .uhd60) ? 3840 : 1920 }
    var fps: Int { (self == .uhd30 || self == .hd30) ? 30 : 60 }
}

/// Ajustes de la app, guardados en el iPhone.
final class AppSettings: ObservableObject {
    private static let d = UserDefaults.standard

    private static func bool(_ key: String, _ def: Bool) -> Bool {
        d.object(forKey: key) as? Bool ?? def
    }

    // Visor
    @Published var showGrid = AppSettings.bool("showGrid", true) { didSet { Self.d.set(showGrid, forKey: "showGrid") } }
    @Published var showLevel = AppSettings.bool("showLevel", true) { didSet { Self.d.set(showLevel, forKey: "showLevel") } }
    @Published var showCompare = AppSettings.bool("showCompare", true) { didSet { Self.d.set(showCompare, forKey: "showCompare") } }
    @Published var showStatus = AppSettings.bool("showStatus", true) { didSet { Self.d.set(showStatus, forKey: "showStatus") } }

    // General
    @Published var haptics = AppSettings.bool("haptics", true) { didSet { Self.d.set(haptics, forKey: "haptics") } }

    // Vídeo
    @Published var strength = StabilizationStrength(rawValue: AppSettings.d.string(forKey: "strength") ?? "") ?? .normal {
        didSet { Self.d.set(strength.rawValue, forKey: "strength") }
    }
    @Published var quality = VideoQuality(rawValue: AppSettings.d.string(forKey: "quality") ?? "") ?? .uhd30 {
        didSet { Self.d.set(quality.rawValue, forKey: "quality") }
    }
    @Published var hdr = AppSettings.bool("hdr", false) { didSet { Self.d.set(hdr, forKey: "hdr") } }

    // Audio
    @Published var stereo = AppSettings.bool("stereo", true) { didSet { Self.d.set(stereo, forKey: "stereo") } }
    @Published var windReduction = AppSettings.bool("windReduction", true) { didSet { Self.d.set(windReduction, forKey: "windReduction") } }
    @Published var externalMic = AppSettings.bool("externalMic", true) { didSet { Self.d.set(externalMic, forKey: "externalMic") } }

    // Mejoras de cámara
    @Published var frontCamera = AppSettings.bool("frontCamera", false) { didSet { Self.d.set(frontCamera, forKey: "frontCamera") } }
    @Published var nightMode = AppSettings.bool("nightMode", false) { didSet {
        Self.d.set(nightMode, forKey: "nightMode")
        if nightMode { actionMode = false }   // piden lo contrario: más luz o menos tiempo de exposición
    } }
    @Published var actionMode = AppSettings.bool("actionMode", false) { didSet {
        Self.d.set(actionMode, forKey: "actionMode")
        if actionMode { nightMode = false }
    } }
    @Published var backgroundBlur = AppSettings.bool("backgroundBlur", false) { didSet { Self.d.set(backgroundBlur, forKey: "backgroundBlur") } }
    @Published var selfieFollow = AppSettings.bool("selfieFollow", true) { didSet { Self.d.set(selfieFollow, forKey: "selfieFollow") } }
    @Published var keepOriginal = AppSettings.bool("keepOriginal", false) { didSet { Self.d.set(keepOriginal, forKey: "keepOriginal") } }
    @Published var hasSeenWelcome = AppSettings.bool("hasSeenWelcome", false) { didSet { Self.d.set(hasSeenWelcome, forKey: "hasSeenWelcome") } }

    var captureConfig: CaptureConfig {
        CaptureConfig(quality: quality, strength: strength, stereo: stereo,
                      windReduction: windReduction, externalMic: externalMic,
                      front: frontCamera, night: nightMode, action: actionMode, hdr: hdr)
    }

    /// Mejoras por software que se aplican al terminar de grabar (nil si no hace falta ninguna).
    var postOptions: ProcessOptions? {
        let follow = frontCamera && selfieFollow
        guard frontCamera || nightMode || backgroundBlur else { return nil }
        var o = ProcessOptions()
        // La cámara frontal del 17e no estabiliza: si no se sigue la cara, se estabiliza por software.
        o.stabilize = frontCamera && !selfieFollow
        o.strength = strength
        o.followFace = follow
        o.denoise = nightMode
        o.blurBackground = backgroundBlur
        return o
    }
}

/// Copia de los ajustes que usa la cámara en su propio hilo.
struct CaptureConfig: Equatable {
    var quality: VideoQuality
    var strength: StabilizationStrength
    var stereo: Bool
    var windReduction: Bool
    var externalMic: Bool
    var front: Bool
    var night: Bool
    var action: Bool
    var hdr: Bool
}
