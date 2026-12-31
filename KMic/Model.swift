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
    /// What the main screen shows. See Look for the words.
    enum Screen: String {
        case active, connecting, lost, inactive, interrupted
        case silent                         // the microphone runs but gives nothing, or doesn't start
        case microphoneOff, networkOff      // not allowed in the iPhone's settings
        case unknown, version               // refused by the PC
    }

    struct Problem { let title: String, text: String, settings: Bool }

    @Published private(set) var pairing = Model.firstPairing
    @Published private(set) var running = false
    @Published private(set) var microphoneState = Microphone.State.off
    @Published private(set) var linkState = Link.State.off
    @Published private(set) var cable = false              // the sound goes over the USB cable
    @Published private(set) var pairingNow = false
    @Published private(set) var denied = false              // no access to the microphone
    @Published private(set) var settling = false            // just started, so nothing is wrong yet
    @Published private(set) var lostLong = false
    @Published private(set) var sources: [Microphone.Source] = []
    @Published var problem: Problem?
    @Published private(set) var codeNote = Model.firstNote     // about the six digits

    private var codeAttempt: CodeAttempt?, codeDigits = "", spent: Set<String> = [], turn = 0

    // MARK: Settings

    private static func setting(_ name: String) -> Bool { UserDefaults.standard.object(forKey: name) as? Bool ?? true }

    @Published var micMode = Model.setting("micMode") {
        didSet {
            guard micMode != oldValue else { return }
            UserDefaults.standard.set(micMode, forKey: "micMode")
            tellState()
            if running { settle(); microphone.start(voice: micMode, source: source) }
        }
    }
    /// One of the iPhone's microphones, or nil for Automatic.
    @Published var source = UserDefaults.standard.string(forKey: "microphone") {
        didSet {
            guard source != oldValue else { return }
            UserDefaults.standard.set(source, forKey: "microphone")
            if running { settle(); microphone.start(voice: micMode, source: source) }
        }
    }
    @Published var connectOnLaunch = Model.setting("connectOnLaunch") { didSet { UserDefaults.standard.set(connectOnLaunch, forKey: "connectOnLaunch") } }
    @Published var stopWhenAway = Model.setting("stopWhenAway") {
        didSet {
            UserDefaults.standard.set(stopWhenAway, forKey: "stopWhenAway")
            link.setGivesUp(stopWhenAway)
        }
    }
    @Published var alerts = Alerts.on {
        didSet {
            UserDefaults.standard.set(alerts, forKey: "alerts")
            if alerts { Alerts.ask() } else { Alerts.clear() }
        }
    }

    private let microphone = Microphone()
    private let link = Link()
    private let sender: Sender
    private var attempt: PairingAttempt?
    private var timer: Timer?
    private var awake = UIBackgroundTaskIdentifier.invalid
    private var launched = false, stoppedByItself = false
    private var settlingSince = 0.0, lostSince = 0.0, seconds = 0
    private var ending: NSObjectProtocol?

    init() {
        sender = Sender(microphone, link)
        let sender = self.sender
        link.report = { sender.about }
        link.setGivesUp(stopWhenAway)
        microphone.changed = { [weak self] new in Self.onMain { [weak self] in self?.microphoneChanged(new) } }
        microphone.struggling = { [weak self] in Self.onMain { [weak self] in self?.microphoneStruggles() } }
        link.changed = { [weak self] new in Self.onMain { [weak self] in self?.linkChanged(new) } }
        link.cableUsed = { [weak self] new in
            Self.onMain { [weak self] in
                Diary.note(new ? "USB cable in use" : "USB cable no longer in use")
                self?.cable = new
            }
        }
        link.note = { Diary.note($0) }
        link.moved = { [weak self] new in Self.onMain { [weak self] in self?.moved(new) } }
        link.gaveUp = { [weak self] in Self.onMain { [weak self] in self?.gaveUp() } }
        UIDevice.current.isBatteryMonitoringEnabled = true
        ending = NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.closing() }
        }
    }

    /// Unlike tasks, this keeps the order.
    nonisolated private static func onMain(_ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
    }

    private static func now() -> Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Start and Stop

    /// The app is on the screen: opened, or back from another app or a question by iOS.
    func becameActive() {
        denied = AVAudioApplication.shared.recordPermission == .denied
        guard Self.demo == nil else { return }
        findSources()           // before the settings are opened, so the menu is complete from the start
        if connectOnLaunch, !launched || stoppedByItself { start() }
        launched = true
    }

    func start() {
        guard let pairing, !running else { return }
        running = true
        stoppedByItself = false
        lostLong = false
        settle()
        Diary.note("Start")
        Alerts.clear()
        Task {
            guard await AVAudioApplication.requestRecordPermission() else {
                running = false
                denied = true
                return
            }
            guard running else { return }       // stopped while iOS was asking
            if alerts { Alerts.ask() }
            tellState()
            seconds = 0
            look()
            microphone.start(voice: micMode, source: source)
            sender.start()
            link.start(pairing)
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in Task { @MainActor [weak self] in self?.look() } }
            timer.tolerance = 0.3
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    func stop() {
        stoppedByItself = false
        guard running else { return }
        running = false
        settling = false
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
        Alerts.clear()
        rest()
    }

    /// The app is being closed. iOS leaves it a moment to tell the PC, and to say so on the iPhone.
    private func closing() {
        guard running else { return }
        stop()
        Diary.note("App closed")
        let shown = DispatchSemaphore(value: 0)
        Alerts.show(.closed) { shown.signal() }
        _ = shown.wait(timeout: .now() + 1)
        Thread.sleep(forTimeInterval: 0.3)
    }

    private func gaveUp() {
        guard running else { return }
        stop()
        Diary.note("PC away for 10 minutes")
        stoppedByItself = true
        Alerts.show(.stopped)
    }

    // MARK: Staying alive

    private func microphoneChanged(_ new: Microphone.State) {
        microphoneState = new
        tellState()
        guard running else { return }
        if new != .on { Alerts.clear([.closed, .unavailable]) }     // iOS may put the app to sleep now, which is not the same as closing it
        switch new {
        case .interrupted:
            stayAwake()
            Alerts.clear([.blocked])
            Alerts.show(.paused, after: 60)
        case .on:
            settle()
            if sources.isEmpty { findSources() }
            Alerts.clear([.paused, .blocked])
            rest()
        default: break
        }
    }

    /// The interruption is over, but the microphone doesn't start yet. iOS may be about to put the app to sleep again, so the
    /// notification is set up in advance: it comes even then, and is taken back when the microphone runs.
    private func microphoneStruggles() {
        guard running else { return }
        stayAwake()
        Alerts.clear([.paused])
        Alerts.show(.blocked, after: 8)
    }

    private func linkChanged(_ new: Link.State) {
        func reached(_ state: Link.State) -> Bool { state == .active || state == .connected }
        let before = reached(linkState), after = reached(new)
        if before != after { Diary.note(after ? "PC reached" : "PC not reached") }
        linkState = new
        guard running else { return }
        if new == .active { settling = false } else if new == .connected { settle() } else if before { settling = false }
        if after {
            lostLong = false
            Alerts.clear([.unavailable])
        } else if before {
            lostSince = Self.now()
            // Not for a short loss of Wi-Fi. During a call the microphone is the news, not the PC.
            if microphoneState == .on { Alerts.show(.unavailable, after: 5) }
        }
    }

    private func moved(_ new: Wire.Pairing) {
        guard new.id == pairing?.id else { return }         // removed meanwhile
        pairing = new
        Store.save(new)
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

    private func tellState() {
        let silent = microphoneState != .on && microphoneState != .off
        sender.set(state: (micMode ? Wire.micModeOn : 0) | (silent ? Wire.interrupted : 0))
    }

    private func settle() {
        settling = true
        settlingSince = Self.now()
    }

    /// Once a second. Changes what is shown only when something is different, so a locked iPhone draws nothing.
    private func look() {
        guard running else { return }
        let level = UIDevice.current.batteryLevel, now = Self.now()
        sender.set(battery: level < 0 ? 255 : UInt8(min(100, max(0, (level * 100).rounded()))))
        if settling, now - settlingSince > 5 {
            settling = false
            lostSince = now
        }
        if !lostLong, screen == .lost, now - lostSince > 10 { lostLong = true }
        // If iOS or a crash ends the app without a word, this one is no longer put off and appears.
        if microphoneState == .on, seconds % 10 == 0 { Alerts.show(.closed, after: 30) }
        seconds += 1
    }

    // MARK: Pairing

    func scanned(_ code: String) {
        guard let invitation = Wire.Invitation(code: code) else {
            problem = Problem(title: "Code Not Recognized", text: "Scan the code shown by k-mic on your PC.", settings: false)
            return
        }
        stop()
        pair(invitation)
    }

    private func pair(_ invitation: Wire.Invitation) {
        pairingNow = true
        attempt = PairingAttempt(invitation, phoneName: UIDevice.current.name) { [weak self] result in
            Task { @MainActor [weak self] in self?.finished(result) }
        }
    }

    /// Six digits instead of the QR code.
    func entered(_ digits: String, for target: CodeAttempt.Target) {
        guard !pairingNow else { return }
        // Whoever pretended to be the PC may know a part of these digits now.
        if spent.contains(digits) { codeNote = "Code already used. Select New code on your PC."; return }
        stop()
        codeNote = nil
        self.turn += 1
        let turn = self.turn
        codeAttempt = CodeAttempt(digits, target) { [weak self] result, spent in
            Task { @MainActor [weak self] in
                guard let self, self.turn == turn else { return }
                if spent { self.spent.insert(digits) }
                self.exchanged(result)
            }
        }
        codeDigits = digits
        pairingNow = codeAttempt != nil
    }

    /// Back was tapped.
    func cancelCode() {
        codeNote = nil
        guard let codeAttempt else { return }
        turn += 1
        codeAttempt.cancel()
        self.codeAttempt = nil
        spent.insert(codeDigits)
        pairingNow = false
    }

    private func exchanged(_ result: Result<Wire.Invitation, CodeAttempt.Failure>) {
        codeAttempt = nil
        switch result {
        case .success(let invitation): pair(invitation); return
        case .failure(.wrong): codeNote = "Wrong code. Enter the new one."
        case .failure(.noCode): codeNote = "No code available. Wait for a new one on your PC."
        case .failure(.interrupted): codeNote = "Connection interrupted. Enter the new code."
        case .failure(.noAnswer): problem = Self.notFound
        case .failure(.notAllowed): problem = Self.networkOff
        case .failure(.otherVersion): problem = Self.versions
        }
        pairingNow = false
    }

    private static let notFound = Problem(title: "PC Not Found", text: "Connect the iPhone and the PC to the same network, and keep the code open on the PC. A VPN or a guest Wi-Fi can block the connection.", settings: false)
    private static let networkOff = Problem(title: "Local Network Access Off", text: "Allow access in iPhone Settings, then try again.", settings: true)
    private static let versions = Problem(title: "Update Required", text: "The app and the PC program are different versions. Install the matching versions.", settings: false)

    private func finished(_ result: Result<Wire.Pairing, PairingAttempt.Failure>) {
        pairingNow = false
        attempt = nil
        switch result {
        case .success(let new):
            pairing = new
            Store.save(new)
            start()
        case .failure(.noAnswer):
            problem = Self.notFound
        case .failure(.notAllowed):
            problem = Self.networkOff
        case .failure(.refused(.otherVersion)):
            problem = Self.versions
        case .failure(.refused):
            problem = Problem(title: "Code No Longer Valid", text: "Use the new code shown on your PC.", settings: false)
        }
    }

    func remove() {
        stop()
        Store.remove()
        pairing = nil
    }

    // MARK: The iPhone's microphones

    /// Goes back to Automatic if the chosen microphone no longer exists.
    func findSources() {
        guard Self.demo == nil else {
            sources = [("Bottom", "Beside the charging port"), ("Front", "Above the display"), ("Back", "Beside the cameras")].map { .init(id: $0.0, name: $0.0, note: $0.1) }
            return
        }
        microphone.findSources { [weak self] found in
            Self.onMain { [weak self] in
                guard let self else { return }
                if self.sources != found { self.sources = found }
                if let source = self.source, !found.isEmpty, !found.contains(where: { $0.id == source }) { self.source = nil }
            }
        }
    }

    var sourceName: String { sources.first { $0.id == source }?.name ?? source ?? "Automatic" }

    // MARK: For the screens

    var screen: Screen {
        if let demo = Self.demo { return Screen(rawValue: demo) ?? .active }
        guard running else { return denied ? .microphoneOff : .inactive }
        switch microphoneState {
        case .interrupted, .blocked: return .interrupted
        case .failed: return settling ? .connecting : .silent
        case .on, .off: break
        }
        switch linkState {
        case .active: return .active
        case .notAllowed: return settling ? .connecting : .networkOff
        case .refused(.otherVersion): return .version
        case .refused: return .unknown
        case .connected: return settling ? .connecting : .silent
        case .off, .searching: return settling ? .connecting : .lost
        }
    }

    /// Replaces the usual text of a state when there is more to say.
    var detail: String? {
        if screen == .lost, lostLong { return "Open k-mic on your PC. Connect both to the same network, or use the USB cable." }
        if screen == .inactive, stoppedByItself { return "Your PC was unavailable for 10 minutes." }
        return nil
    }

    /// Personal Hotspot always uses these addresses.
    var wayName: String { cable ? "USB" : pairing?.host.hasPrefix("172.20.10.") == true ? "Personal Hotspot" : "Wi-Fi" }

    /// Figures for the log page.
    var details: String? {
        guard running else { return nil }
        let audio = AVAudioSession.sharedInstance(), counts = link.counts
        let mode = switch AVCaptureDevice.activeMicrophoneMode {
            case .standard: "Standard"
            case .wideSpectrum: "Wide Spectrum"
            case .voiceIsolation: "Voice Isolation"
            @unknown default: "Other"
        }
        return [
            "Microphone: \(audio.currentRoute.inputs.first?.portName ?? "none"), \(audio.inputDataSource?.dataSourceName ?? "chosen by iOS")",
            "Mic Mode: \(micMode ? mode : "off")",
            String(format: "Blocks of %.1f ms, hardware %.1f ms", microphone.blockMilliseconds, audio.inputLatency * 1000),
            "Packets sent \(counts.sent), arrived \(counts.received)"
        ].joined(separator: "\n")
    }

    // MARK: Pictures of the screens

    /// In the simulator, `-screen <name>` shows one state with made-up names, for pictures to compare with the design.
    /// Not part of the app for iPhones.
    #if targetEnvironment(simulator)
    static let demo = UserDefaults.standard.string(forKey: "screen")
    static var firstPairing: Wire.Pairing? {
        demo == nil || ["pair", "camera", "choose", "code", "codeWrong"].contains(demo) ? nil : Wire.Pairing(id: Data(), key: Data(), host: "192.0.2.1", port: 8470, pcName: "My Laptop")
    }
    static var firstPages: [MainView.Page] { demo == "settings" ? [.settings] : [] }
    static var cameraForPictures: Bool? { demo == "camera" ? false : firstPairing == nil && demo != nil ? true : nil }
    static var firstTyping: Bool { ["choose", "code", "codeWrong"].contains(demo) }
    static var firstTarget: CodeAttempt.Target? { firstTyping && demo != "choose" ? .name("GAMING-PC") : nil }
    static var firstDigits: String { demo == "code" ? "4829" : "" }
    static var firstNote: String? { demo == "codeWrong" ? "Wrong code. Enter the new one." : nil }
    #else
    static let demo: String? = nil
    static var firstPairing: Wire.Pairing? { Store.load() }
    static var firstPages: [MainView.Page] { [] }
    static var cameraForPictures: Bool? { nil }
    static var firstTyping: Bool { false }
    static var firstTarget: CodeAttempt.Target? { nil }
    static var firstDigits: String { "" }
    static var firstNote: String? { nil }
    #endif
}
