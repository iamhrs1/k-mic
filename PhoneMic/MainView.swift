import SwiftUI

/// The only screen needed every day: is the microphone working, and a button to start or stop it. Nothing here moves.
struct MainView: View {
    enum Page: Hashable { case settings, log }

    @EnvironmentObject private var model: Model
    @State private var path: [Page] = Model.firstPages
    @State private var scanning = false

    var body: some View {
        let screen = model.screen, look = Look(screen)
        NavigationStack(path: $path) {
            GeometryReader { place in
                ScrollView {
                    VStack(spacing: 0) {
                        Image(systemName: look.symbol)
                            .font(.system(size: 62, weight: .semibold))
                            .foregroundStyle(look.ink)
                            .frame(width: 136, height: 136)
                            .background(look.fill, in: Circle())
                            .accessibilityHidden(true)
                            // Depends on the screen's height only, so the icon stays where it is whatever the text says.
                            .padding(.top, min(140, max(16, place.size.height - 470)))
                        VStack(spacing: 4) {
                            Text(look.title).font(.title.bold()).accessibilityAddTraits(.isHeader)
                            Text(model.detail ?? look.detail).font(.body).foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.center)
                        .padding(.top, 24)
                        .accessibilityElement(children: .combine)
                        Spacer(minLength: 24)
                        VStack(spacing: 0) {
                            Row(name: "PC", value: model.pairing?.pcName ?? "")
                            Divider().padding(.horizontal, 16)
                            Row(name: "Connection", value: look.connection ?? model.wayName)
                        }
                        .background(Color.card, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                        Button { act(look.action) } label: {
                            Text(look.action.rawValue).font(.headline).foregroundStyle(.white).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                        .tint(look.action == .stop ? Color.quiet : Color.blue)
                        .padding(.top, 24)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                    .frame(minHeight: place.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .background(.black)
            .transaction { $0.animation = nil }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: Page.settings) { Image(systemName: "gearshape") }.accessibilityLabel("Settings")
                }
            }
            .navigationDestination(for: Page.self) { page in
                switch page {
                case .settings: SettingsView()
                case .log: LogView()
                }
            }
        }
        .onChange(of: screen) { AccessibilityNotification.Announcement(look.title).post() }
        .onChange(of: model.pairing?.id) { scanning = false }
        .sheet(isPresented: $scanning) {
            NavigationStack {
                PairView().toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { scanning = false } } }
            }
        }
    }

    private func act(_ action: Look.Action) {
        switch action {
        case .start: model.start()
        case .stop: model.stop()
        case .settings: openSettings()
        case .scan: scanning = true
        }
    }
}

/// How each state looks and what it says.
struct Look {
    enum Action: String { case start = "Start", stop = "Stop", settings = "Open Settings", scan = "Scan Code" }

    let symbol: String, fill: Color, ink: Color, title: String, detail: String
    /// Without a text of its own the row shows how the PC is reached.
    let connection: String?
    let action: Action

    init(_ screen: Model.Screen) {
        func set(_ symbol: String, _ fill: Color, _ ink: Color) -> (String, Color, Color) { (symbol, fill, ink) }
        let good = set("mic.fill", .blue, .white), warning = set("exclamationmark", .orange, .black), pause = set("pause.fill", .orange, .black)
        let waiting = set("mic.fill", .card, .secondary), off = set("mic.slash.fill", .card, .secondary)
        let icon: (String, Color, Color)
        switch screen {
        case .active: (icon, title, detail, connection, action) = (good, "Microphone Active", "Your PC is receiving audio.", nil, .stop)
        case .connecting: (icon, title, detail, connection, action) = (waiting, "Connecting…", "No audio is being sent yet.", "Connecting…", .stop)
        case .lost: (icon, title, detail, connection, action) = (warning, "PC Unavailable", "Your PC is not receiving audio.", "Reconnecting…", .stop)
        case .inactive: (icon, title, detail, connection, action) = (off, "Microphone Inactive", "No audio is being sent.", "Not Connected", .start)
        case .interrupted: (icon, title, detail, connection, action) = (pause, "Microphone Interrupted", "In use by a call or the system.", "Paused", .stop)
        case .silent: (icon, title, detail, connection, action) = (warning, "Microphone Unavailable", "The microphone provides no audio. Trying again.", nil, .stop)
        case .microphoneOff: (icon, title, detail, connection, action) = (off, "Microphone Access Off", "Allow access in iPhone Settings.", "Not Connected", .settings)
        case .networkOff: (icon, title, detail, connection, action) = (off, "Local Network Access Off", "Allow access in iPhone Settings.", "Not Connected", .settings)
        case .unknown: (icon, title, detail, connection, action) = (warning, "Pairing Required", "Your PC does not recognize this iPhone.", "Not Connected", .scan)
        case .version: (icon, title, detail, connection, action) = (warning, "Update Required", "The app and the PC program are different versions.", "Not Connected", .stop)
        }
        (symbol, fill, ink) = icon
    }
}

/// A name and its value, below each other if the text is too large for one line.
private struct Row: View {
    let name: String, value: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { Text(name); Spacer(minLength: 16); Text(value).foregroundStyle(.secondary).lineLimit(1) }
            VStack(alignment: .leading) { Text(name); Text(value).foregroundStyle(.secondary) }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 52)
        .accessibilityElement(children: .combine)
    }
}
