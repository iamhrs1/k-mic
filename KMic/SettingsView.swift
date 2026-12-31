import SwiftUI
import UserNotifications

struct SettingsView: View {
    @EnvironmentObject private var model: Model
    @State private var removing = false
    @State private var alertsRefused = false

    var body: some View {
        List {
            Section {
                microphone
                Toggle("iPhone Mic Mode", isOn: $model.micMode)
            } footer: {
                Text(model.micMode ? "Select the mode in Control Center. Turn off for unprocessed audio with the lowest delay." : "Audio is unprocessed, with the lowest delay.")
            }
            Section {
                Toggle("Connect on Launch", isOn: $model.connectOnLaunch)
                Toggle("Stop When PC Is Unavailable", isOn: $model.stopWhenAway)
            } footer: {
                Text(model.stopWhenAway ? "Stops after 10 minutes to conserve battery." : "Keeps looking for the PC until you stop it.")
            }
            Section {
                Toggle("Disconnection Alerts", isOn: $model.alerts)
                if model.alerts, alertsRefused { Button("Open iPhone Settings") { openSettings() } }
            } footer: {
                Text(model.alerts && alertsRefused ? "Notifications are turned off for k-mic in iPhone Settings." : "Shown when the microphone stops or the PC becomes unavailable.")
            }
            Section {
                LabeledContent("Paired PC", value: model.pairing?.pcName ?? "")
                Button("Remove PC", role: .destructive) { removing = true }
                    .confirmationDialog("Remove this PC?", isPresented: $removing, titleVisibility: .visible) {
                        Button("Remove PC", role: .destructive) { model.remove() }
                    } message: {
                        Text("To connect again, pair this iPhone with a new code from the PC.")
                    }
            }
            Section {
                NavigationLink("Log", value: MainView.Page.log)
            } footer: {
                Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.large)
        .onAppear { model.findSources() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in Task { await checkAlerts() } }
        .task(id: model.alerts) { await checkAlerts() }
    }

    private func checkAlerts() async {
        alertsRefused = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }

    /// Automatic, then the microphones this iPhone reports.
    private var microphone: some View {
        LabeledContent("Microphone") {
            Menu {
                choice("Automatic", "Managed by iPhone", nil)
                ForEach(model.sources) { choice($0.name, $0.note, $0.id) }
            } label: {
                HStack(spacing: 6) {
                    Text(model.sourceName)
                    Image(systemName: "chevron.up.chevron.down").imageScale(.small)
                }
                .foregroundStyle(Color(uiColor: .secondaryLabel))
            }
            .menuOrder(.fixed)
            .id(model.sources.map(\.id))            // a menu that is already on the screen doesn't take up new entries by itself
            .accessibilityLabel("Microphone")
            .accessibilityValue(model.sourceName)
        }
    }

    private func choice(_ name: String, _ note: String?, _ id: String?) -> some View {
        Toggle(isOn: Binding(get: { model.source == id }, set: { _ in model.source = id })) {
            Text(name)
            if let note { Text(note) }
        }
    }
}
