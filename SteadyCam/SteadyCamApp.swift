import SwiftUI

@main
struct SteadyCamApp: App {
    @StateObject private var settings = AppSettings()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(settings)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        }
    }
}

enum Theme {
    static let accent = Color(red: 0.0, green: 0.86, blue: 1.0)
    static let record = Color(red: 1.0, green: 0.23, blue: 0.19)
}

enum Haptics {
    static func tap(_ enabled: Bool, style: UIImpactFeedbackGenerator.FeedbackStyle = .medium) {
        guard enabled else { return }
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred()
    }
}
