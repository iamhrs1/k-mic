import SwiftUI

@main
struct PhoneMicApp: App {
    @StateObject private var model = Model()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Group {
                if model.pairing == nil { PairView() } else { MainView() }
            }
            .environmentObject(model)
            .preferredColorScheme(.dark)
            .onChange(of: phase, initial: true) { if phase == .active { model.becameActive() } }
        }
    }
}

/// Opens this app's page in the iPhone's settings.
@MainActor
func openSettings() {
    if let page = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(page) }
}

extension Color {
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    static let quiet = Color(uiColor: .tertiarySystemGroupedBackground)
}
