import AVFoundation
import SwiftUI

@main
struct PhoneMicApp: App {
    @StateObject private var model = Model()

    var body: some Scene {
        WindowGroup { MainView().environmentObject(model).preferredColorScheme(.dark) }
    }
}

struct MainView: View {
    @EnvironmentObject private var model: Model
    @State private var scanning = false
    @State private var reading = false

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            Image(systemName: "mic.fill")
                .font(.system(size: 72))
                .foregroundStyle(model.title == "Microphone Active" ? Color.green : Color.secondary)
                .frame(height: 96)
                .accessibilityHidden(true)
            // A fixed height, so the icon stays where it is whatever the text says.
            VStack(spacing: 8) {
                Text(model.title).font(.title2.bold())
                Text(model.subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 132, maxHeight: 132, alignment: .top)
            .padding(.top, 16)
            .accessibilityElement(children: .combine)

            Text(model.details)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 80, maxHeight: 80, alignment: .top)
            Spacer(minLength: 24)

            VStack(spacing: 12) {
                Toggle("iPhone Mic Mode", isOn: $model.micMode)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 52)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                if model.micMode {
                    Button("Choose Mic Mode") { AVCaptureDevice.showSystemUserInterface(.microphoneModes) }
                        .disabled(!model.running)
                        .frame(minHeight: 44)
                }
                Button { model.running ? model.stop() : model.start() } label: {
                    Text(model.running ? "Stop" : "Start").font(.headline).frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .tint(model.running ? .red : .blue)
                .disabled(model.pairing == nil || model.pairingNow)
                HStack(spacing: 32) {
                    Button(model.pairing == nil ? "Scan Code" : "Scan New Code") { scanning = true }
                        .disabled(model.pairingNow)
                    Button("Log") { reading = true }
                }
                .frame(minHeight: 44)
            }
            .controlSize(.large)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
        .sheet(isPresented: $scanning) {
            ScannerSheet { code in
                scanning = false
                model.scanned(code)
            }
        }
        .sheet(isPresented: $reading) { DiarySheet() }
        .alert("k-mic", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("OK") {}
        } message: { Text(model.message ?? "") }
    }
}
