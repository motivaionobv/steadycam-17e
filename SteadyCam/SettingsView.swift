import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: $settings.showGrid) { Label("Cuadrícula", systemImage: "grid") }
                    Toggle(isOn: $settings.showLevel) { Label("Nivel del horizonte", systemImage: "level") }
                    Toggle(isOn: $settings.showCompare) { Label("Botón antes/después", systemImage: "rectangle.split.2x1") }
                    Toggle(isOn: $settings.showStatus) { Label("Tiempo y espacio libre", systemImage: "timer") }
                } header: {
                    Text("Visor")
                }

                Section {
                    Picker(selection: $settings.quality) {
                        ForEach(VideoQuality.allCases) { Text($0.label).tag($0) }
                    } label: {
                        Label("Calidad", systemImage: "film")
                    }
                    Picker(selection: $settings.strength) {
                        ForEach(StabilizationStrength.allCases) { Text($0.label).tag($0) }
                    } label: {
                        Label("Estabilización", systemImage: "gyroscope")
                    }
                    Toggle(isOn: $settings.hdr) { Label("Grabar en HDR", systemImage: "sun.max") }
                } header: {
                    Text("Vídeo")
                } footer: {
                    Text("\(settings.strength.label): \(settings.strength.detail). HDR: mejores cielos y contraluces, aunque en pantallas sin HDR los colores pueden verse distintos.")
                }

                Section {
                    Toggle(isOn: $settings.nightMode) { Label("Modo noche", systemImage: "moon.stars") }
                    Toggle(isOn: $settings.actionMode) { Label("Modo acción", systemImage: "bolt") }
                    Toggle(isOn: $settings.backgroundBlur) { Label("Desenfocar fondo", systemImage: "camera.aperture") }
                    Toggle(isOn: $settings.selfieFollow) { Label("Selfie: seguir mi cara", systemImage: "person.crop.square") }
                    Toggle(isOn: $settings.keepOriginal) { Label("Guardar también el original", systemImage: "doc.on.doc") }
                } header: {
                    Text("Mejoras")
                } footer: {
                    Text("Modo noche: combina varios fotogramas para reducir el grano y aclara las sombras (graba a 30 fps como máximo). Modo acción: fotogramas más nítidos en movimiento; úsalo de día, porque con luz artificial puede oscurecer o parpadear. Desenfocar fondo: separa a la persona del fondo al guardar. Con la cámara frontal el vídeo se estabiliza por software y, si quieres, mantiene tu cara centrada. Salvo el modo acción, estas mejoras se aplican al terminar de grabar y tardan un rato.")
                }

                Section {
                    Toggle(isOn: $settings.stereo) { Label("Sonido estéreo", systemImage: "speaker.wave.2") }
                    Toggle(isOn: $settings.windReduction) { Label("Reducir viento", systemImage: "wind") }
                    Toggle(isOn: $settings.externalMic) { Label("Usar micrófono externo", systemImage: "mic") }
                } header: {
                    Text("Audio")
                } footer: {
                    Text("La reducción de viento necesita iOS 26 o posterior. Si hay un micrófono USB-C o Bluetooth conectado, se usa ese.")
                }

                Section {
                    Toggle(isOn: $settings.haptics) { Label("Vibración", systemImage: "iphone.radiowaves.left.and.right") }
                    Button {
                        settings.hasSeenWelcome = false
                        dismiss()
                    } label: {
                        Label("Ver la bienvenida otra vez", systemImage: "sparkles")
                    }
                } header: {
                    Text("General")
                }

                Section {
                    Text("El iPhone 17e no tiene la estabilización sensor-shift ni el Action Mode del iPhone 17. SteadyCam usa la estabilización más fuerte que admite su cámara y la completa por software: giro y desplazamiento en los vídeos del carrete, modo noche, desenfoque de fondo y selfie estabilizado.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Acerca de")
                }
            }
            .navigationTitle("Ajustes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
        }
    }
}
