import AVFoundation
import SwiftUI

/// Sends what the microphone hears, on a thread of its own so nothing on the screen can delay it.
final class Sender {
    private let microphone: Microphone, link: Link
    private let lock = NSLock()
    private var running = 0, state: UInt8 = 0, battery: UInt8 = 255

    init(_ microphone: Microphone, _ link: Link) { self.microphone = microphone; self.link = link }

    private func locked<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    var about: (state: UInt8, battery: UInt8) { locked { (state, battery) } }
    func set(state new: UInt8) { locked { state = new } }
    func set(battery new: UInt8) { locked { battery = new } }

    func start() {
        let turn: Int = locked { running += 1; return running }
        let thread = Thread { [weak self] in self?.run(turn) }
        thread.name = "Sender"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() { locked { running += 1 } }

    private func run(_ turn: Int) {
        let samples = UnsafeMutableBufferPointer<Int16>.allocate(capacity: 480)     // 10 ms
        defer { samples.deallocate() }
        var position: UInt64 = 0, silent = 0
        while locked({ running == turn }) {
            while let piece = microphone.read(samples) {
                let now = about
                link.send(position: piece.position, age: piece.age, state: now.state, battery: now.battery, samples: UnsafeBufferPointer(samples))
                position = piece.position + UInt64(samples.count)
                silent = 0
            }
            if microphone.wait(milliseconds: 200) { continue }
            // Nothing to hear: tell the PC that this iPhone is still here.
            silent += 1
            let now = about
            link.send(position: position, age: 0, state: now.state, battery: now.battery, samples: UnsafeBufferPointer(start: nil, count: 0))
            if silent % 15 == 0 { microphone.revive() }
        }
    }
}

@MainActor
final class Model: ObservableObject {
    @Published private(set) var pairing = Store.load()
    @Published private(set) var running = false
    @Published private(set) var microphoneState = Microphone.State.off
    @Published private(set) var linkState = Link.State.off
    @Published private(set) var pairingNow = false
    @Published private(set) var details = ""
    @Published var message: String?
    @Published var micMode = UserDefaults.standard.object(forKey: "micMode") as? Bool ?? true {
        didSet {
            guard micMode != oldValue else { return }
            UserDefaults.standard.set(micMode, forKey: "micMode")
            tellState()
            if running { microphone.start(voice: micMode) }
        }
    }

    private let microphone = Microphone()
    private let link = Link()
    private let sender: Sender
    private var attempt: PairingAttempt?
    private var timer: Timer?
    private var awake = UIBackgroundTaskIdentifier.invalid
    private var stopNote: String?

    init() {
        sender = Sender(microphone, link)
        let sender = self.sender
        link.report = { sender.about }
        microphone.changed = { [weak self] new in Self.onMain { [weak self] in self?.microphoneChanged(new) } }
        microphone.struggling = { [weak self] in Self.onMain { [weak self] in self?.microphoneStruggles() } }
        link.changed = { [weak self] new in Self.onMain { [weak self] in self?.linkChanged(new) } }
        link.moved = { [weak self] new in Self.onMain { [weak self] in self?.pairing = new; Store.save(new) } }
        link.gaveUp = { [weak self] in Self.onMain { [weak self] in self?.gaveUp() } }
        UIDevice.current.isBatteryMonitoringEnabled = true
    }

    /// Unlike tasks, this keeps the order.
    nonisolated private static func onMain(_ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
    }

    // MARK: Start and Stop

    func start() {
        guard let pairing, !running else { return }
        running = true
        stopNote = nil
        Diary.note("Start")
        Alerts.clear()
        Task {
            guard await AVAudioApplication.requestRecordPermission() else {
                running = false
                message = "k-mic needs access to the microphone. Allow it in Settings > Privacy & Security > Microphone."
                return
            }
            guard running else { return }       // stopped while iOS was asking
            Alerts.ask()
            tellState()
            look()
            microphone.start(voice: micMode)
            sender.start()
            link.start(pairing)
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in Task { @MainActor [weak self] in self?.look() } }
            timer.tolerance = 0.3
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    func stop() {
        guard running else { return }
        running = false
        Diary.note("Stop")
        timer?.invalidate()
        timer = nil
        sender.stop()
        let link = self.link, battery = sender.about.battery
        link.stop {
            // Three times, as a packet can get lost.
            for _ in 0..<3 { link.send(position: 0, age: 0, state: Wire.stopped, battery: battery, samples: UnsafeBufferPointer(start: nil, count: 0)) }
        }
        microphone.stop()
        details = ""
        Alerts.clear()
        rest()
    }

    // MARK: Staying alive

    private func microphoneChanged(_ new: Microphone.State) {
        microphoneState = new
        tellState()
        guard running else { return }
        switch new {
        case .interrupted:
            stayAwake()
            Alerts.show(.paused, after: 60)
        case .on:
            Alerts.clear()
            rest()
        default: break
        }
    }

    /// The interruption is over, but the microphone doesn't start yet. iOS may be about to put the app to sleep again, so the
    /// notification is set up in advance: it comes even then, and is taken back when the microphone runs.
    private func microphoneStruggles() {
        guard running else { return }
        stayAwake()
        Alerts.show(.blocked, after: 8)
    }

    private func linkChanged(_ new: Link.State) {
        func reached(_ state: Link.State) -> Bool { state == .active || state == .connected }
        if reached(new) != reached(linkState) { Diary.note(reached(new) ? "PC reached" : "PC not reached") }
        linkState = new
    }

    /// Without a running microphone iOS soon puts the app to sleep. This gives it about half a minute, each time it is asked for.
    private func stayAwake() {
        let old = awake
        awake = UIApplication.shared.beginBackgroundTask(withName: "Interruption") { [weak self] in
            MainActor.assumeIsolated {
                Diary.note("iOS ends the time in the background")
                self?.rest()
            }
        }
        if old != .invalid { UIApplication.shared.endBackgroundTask(old) }
        let left = UIApplication.shared.backgroundTimeRemaining
        Diary.note(awake == .invalid ? "iOS gives no time in the background" : left < 1000 ? "\(Int(left)) s left in the background"
            : UIApplication.shared.applicationState == .background ? "In the background, no limit yet" : "App is open")
    }

    private func rest() {
        guard awake != .invalid else { return }
        UIApplication.shared.endBackgroundTask(awake)
        awake = .invalid
    }

    private func gaveUp() {
        guard running else { return }
        stop()
        stopNote = "Stopped because the PC could not be reached for 10 minutes."
        Alerts.show(.stopped)
    }

    private func tellState() {
        let silent = microphoneState != .on && microphoneState != .off
        sender.set(state: (micMode ? Wire.micModeOn : 0) | (silent ? Wire.interrupted : 0))
    }

    /// Once a second: the battery for the PC, and the figures while someone is looking.
    private func look() {
        let level = UIDevice.current.batteryLevel
        sender.set(battery: level < 0 ? 255 : UInt8(min(100, max(0, (level * 100).rounded()))))
        guard UIApplication.shared.applicationState == .active, running else { return }
        let audio = AVAudioSession.sharedInstance(), counts = link.counts
        let mode = switch AVCaptureDevice.activeMicrophoneMode {
            case .standard: "Standard"
            case .wideSpectrum: "Wide Spectrum"
            case .voiceIsolation: "Voice Isolation"
            @unknown default: "Other"
        }
        let new = [
            "Microphone: \(audio.currentRoute.inputs.first?.portName ?? "none")",
            "Mic Mode: \(micMode ? mode : "off")",
            String(format: "Blocks of %.1f ms, hardware %.1f ms", microphone.blockMilliseconds, audio.inputLatency * 1000),
            "Packets sent \(counts.sent), arrived \(counts.received)"
        ].joined(separator: "\n")
        if new != details { details = new }
    }

    // MARK: Pairing

    func scanned(_ code: String) {
        guard let invitation = Wire.Invitation(code: code) else {
            message = "This is not a k-mic code. Scan the code shown in k-mic on the PC."
            return
        }
        stop()
        pairingNow = true
        attempt = PairingAttempt(invitation, phoneName: UIDevice.current.name) { [weak self] result in
            Task { @MainActor [weak self] in self?.finished(result) }
        }
    }

    private func finished(_ result: Result<Wire.Pairing, PairingAttempt.Failure>) {
        pairingNow = false
        attempt = nil
        switch result {
        case .success(let new):
            pairing = new
            Store.save(new)
            start()
        case .failure(.noAnswer): message = "The PC did not answer. Make sure both devices are on the same Wi-Fi and the PC still shows the code."
        case .failure(.notAllowed): message = Self.networkMessage
        case .failure(.refused(.otherVersion)): message = Self.versionMessage
        case .failure(.refused): message = "This code has expired or was already used. Scan the new code on the PC."
        }
    }

    static let networkMessage = "k-mic needs access to the local network. Allow it in Settings > Privacy & Security > Local Network."
    static let versionMessage = "The app and the PC program have different versions. Install the matching versions."

    // MARK: For the screen

    var title: String {
        if pairingNow { return "Pairing…" }
        guard running else { return pairing == nil ? "Not Paired" : "Ready" }
        switch microphoneState {
        case .interrupted, .blocked: return "Microphone Interrupted"
        case .failed: return "Microphone Unavailable"
        default: break
        }
        switch linkState {
        case .active: return "Microphone Active"
        case .refused, .notAllowed: return "Not Connected"
        default: return "Connecting…"
        }
    }

    var subtitle: String {
        if pairingNow { return "Contacting the PC." }
        guard let pairing else { return "Scan the code shown in k-mic on the PC." }
        guard running else { return stopNote ?? "Paired with \(pairing.pcName)." }
        switch microphoneState {
        case .interrupted: return "iOS is using the microphone, for example for a call or Siri. k-mic continues afterwards."
        case .blocked: return "iOS does not restart the microphone in the background. k-mic must be open to continue."
        case .failed(let why): return why + " Trying again."
        default: break
        }
        switch linkState {
        case .active: return "Connected to \(pairing.pcName)."
        case .connected: return "Connected to \(pairing.pcName). Waiting for sound from the microphone."
        case .notAllowed: return Self.networkMessage
        case .refused(.otherVersion): return Self.versionMessage
        case .refused: return "\(pairing.pcName) does not recognize this iPhone. Scan a new code on the PC."
        default: return "Looking for \(pairing.pcName). k-mic must be open on the PC."
        }
    }
}
