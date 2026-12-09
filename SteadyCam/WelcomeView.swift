import SwiftUI

/// Pantalla de bienvenida que se muestra la primera vez.
struct WelcomeView: View {
    let onFinish: () -> Void
    @State private var page = 0

    private struct Page {
        let icon: String
        let title: String
        let text: String
    }

    private let pages: [Page] = [
        Page(icon: "gyroscope",
             title: "Vídeo estable en tu iPhone 17e",
             text: "Tu 17e no tiene la estabilización sensor-shift ni el Action Mode del iPhone 17. SteadyCam usa la estabilización más fuerte de su cámara. Elige Normal o Extrema arriba."),
        Page(icon: "moon.stars.fill",
             title: "Noche, fondo y selfie",
             text: "Con los botones de la derecha activas el modo noche (menos grano), el desenfoque de fondo y la cámara frontal, que se estabiliza y sigue tu cara."),
        Page(icon: "wand.and.stars",
             title: "Mejora vídeos que ya tienes",
             text: "Con la varita eliges vídeos del carrete, los recortas, los estabilizas y comparas el antes y el después. El original nunca se borra."),
        Page(icon: "slider.horizontal.3",
             title: "A tu manera",
             text: "En Ajustes puedes poner o quitar la cuadrícula, el nivel, el botón antes/después y el contador. Mantén pulsado \"ver original\" para comparar en directo.")
    ]

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $page) {
                ForEach(pages.indices, id: \.self) { i in
                    VStack(spacing: 22) {
                        Spacer()
                        Image(systemName: pages[i].icon)
                            .font(.system(size: 64, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 130, height: 130)
                            .background(Theme.accent.opacity(0.12), in: Circle())
                        Text(pages[i].title)
                            .font(.title2.bold())
                            .multilineTextAlignment(.center)
                        Text(pages[i].text)
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Spacer()
                    }
                    .tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .always))

            Button {
                if page < pages.count - 1 {
                    withAnimation { page += 1 }
                } else {
                    onFinish()
                }
            } label: {
                Text(page < pages.count - 1 ? "Siguiente" : "Empezar")
                    .font(.headline)
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: 14))
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
        }
        .background(Color.black.ignoresSafeArea())
        .interactiveDismissDisabled()
    }
}
