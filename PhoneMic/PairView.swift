import AVFoundation
import SwiftUI

/// Scans the code on the PC, or lets the user enter six digits. Shown until this iPhone has a PC.
struct PairView: View {
    /// For the sheet, which can be closed.
    var cancel: (() -> Void)?
    @EnvironmentObject private var model: Model
    @State private var allowed: Bool? = Model.cameraForPictures
    @State private var typing = Model.firstTyping

    var body: some View {
        NavigationStack {
            scan
                .toolbar(cancel == nil ? .hidden : .visible, for: .navigationBar)
                .toolbar { if let cancel { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) } } }
                .navigationDestination(isPresented: $typing) { CodeView() }
        }
        .alert(model.problem?.title ?? "", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } }), presenting: model.problem) { problem in
            if problem.settings { Button("Open Settings") { openSettings() } }
            Button("OK", role: .cancel) {}
        } message: { Text($0.text) }
    }

    private var scan: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Text("Connect to Your PC").font(.title.bold()).accessibilityAddTraits(.isHeader)
                Text(model.pairingNow ? "Connecting…" : "Scan the code shown on your PC.").foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.top, cancel == nil ? 44 : 8)
            ZStack {
                Color.card
                if allowed == true {
                    Scanner(active: !typing && !model.pairingNow && model.problem == nil) { model.scanned($0) }
                        .accessibilityLabel("Camera view")
                    Image(systemName: "viewfinder")
                        .font(.system(size: 216, weight: .ultraLight))
                        .foregroundStyle(.white)
                        .accessibilityHidden(true)
                } else if allowed == false {
                    VStack(spacing: 4) {
                        Text("Camera Access Off").font(.title3.bold())
                        Text("Allow access in iPhone Settings.").foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .padding(16)
                    .accessibilityElement(children: .combine)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            .padding(.top, 32)
            .padding(.bottom, 24)
            if allowed == false {
                Button { openSettings() } label: { Text("Open Settings").font(.headline).frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .padding(.bottom, 12)
            }
            Button { typing = true } label: { Text("Enter Code Instead").font(.headline).frame(maxWidth: .infinity) }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .tint(.white)
                .disabled(model.pairingNow)
                .padding(.bottom, 8)
        }
        .padding(.horizontal, 16)
        .background(.black)
        .task { if allowed == nil { allowed = await AVCaptureDevice.requestAccess(for: .video) } }
    }
}

/// The camera picture. Reports a QR code once, until it is made active again.
private struct Scanner: UIViewControllerRepresentable {
    let active: Bool
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.found = found
        controller.active = active
    }

    final class Controller: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var found: ((String) -> Void)?
        var active = false
        private let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "camera")
        private lazy var preview = AVCaptureVideoPreviewLayer(session: session)

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            preview.videoGravity = .resizeAspectFill
            view.layer.addSublayer(preview)
            session.automaticallyConfiguresApplicationAudioSession = false      // the microphone is not the camera's business
            guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview.frame = view.bounds
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            let session = self.session
            queue.async { session.startRunning() }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            let session = self.session
            queue.async { session.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard active, let code = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            active = false
            found?(code)
        }
    }
}
