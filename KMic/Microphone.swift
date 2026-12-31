import AVFoundation
import UIKit

/// Keeps the microphone running for as long as it is wanted: after a call, after Siri, and after iOS restarts its sound system.
final class Microphone {
    /// `blocked` means that iOS refuses to start the microphone while the app is in the background.
    enum State: Equatable { case off, on, interrupted, blocked, failed(String) }

    /// Called on any thread.
    var changed: ((State) -> Void)?
    /// The microphone should be free again but doesn't start at once. Now the app needs time from iOS. Called on any thread.
    var struggling: (() -> Void)?

    private let unit = KMMicCreate()
    private let queue = DispatchQueue(label: "microphone", qos: .userInitiated)     // everything below belongs to it
    private var wanted = false, voice = true, source: String?
    private var port: AVAudioSessionPortDescription?, known: [AVAudioSessionDataSourceDescription] = []     // see learn()
    private var toChoose = true                                 // the choice of microphone still has to be passed on to iOS
    private var state = State.off { didSet { if state != oldValue { changed?(state) } } }
    private var attempt = 0, over = true                        // over: iOS has not reported an interruption that still goes on
    private var onSince = 0.0                                   // when the microphone was last started
    private var hope: Double?, told = false                     // since when the microphone should be free again
    private var failures = 0, lastCode = 0
    private var observers: [NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
                let began = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
                let reason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
                Diary.note(began ? "Interruption began" + (reason.map { ", reason \($0)" } ?? "") : "Interruption ended")
                self?.queue.async { if began { self?.interrupted() } else { self?.interruptionEnded() } }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
                Diary.note("iOS restarted its sound system")
                self?.queue.async { self?.toChoose = true; self?.continueAfter() }
            },
            // iOS doesn't always say when an interruption is over. Opening the app is a good moment to look. It may also still
            // go on, as during a call. Then nothing is expected of the microphone yet, and nobody is told to open the app.
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { guard let self, self.state != .on else { return }
                    if self.over { self.continueAfter() } else { self.restart() } }
            }
        ]
    }

    /// `source` is one of the iPhone's microphones, or nil to leave the choice to iOS.
    func start(voice: Bool, source: String?) {
        queue.async {
            self.wanted = true
            self.voice = voice
            self.source = source
            self.toChoose = true
            self.continueAfter()
        }
    }

    func stop() {
        queue.async {
            self.wanted = false
            self.attempt += 1
            KMMicStop(self.unit)
            self.state = .off
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// No sound has come for a while although nothing was reported. A microphone that has only just started gets time for its first sound.
    func revive() {
        queue.async {
            guard self.state == .on, Self.now() - self.onSince >= 2.5 else { return }
            Diary.note("No sound from the microphone")
            self.continueAfter()
        }
    }

    private func interrupted() {
        guard wanted else { return }
        attempt += 1
        KMMicStop(unit)
        over = false
        hope = nil
        failures = 0
        lastCode = 0
        state = .interrupted
        again()
    }

    /// After a long call the microphone can be running again before iOS reports the end. Then it must be left alone: in the
    /// background iOS lets it start only once. If it turns out to be silent, revive() starts it again.
    private func interruptionEnded() {
        if state == .on { Diary.note("Microphone already on"); over = true } else { continueAfter() }
    }

    private func continueAfter() {
        over = true
        expect()
        restart()
    }

    /// From now on the microphone should be free, so it is worth trying often.
    private func expect() {
        hope = Self.now()
        told = false
        failures = 0
        lastCode = 0
    }

    private func restart() {
        guard wanted else { return }
        attempt += 1
        KMMicStop(unit)
        let choosing = toChoose
        do {
            try open()
            if state != .on || failures > 0 || choosing { Diary.note("Microphone on" + (failures > 0 ? " after \(failures) failed tries" : "") + (source.map { ", \($0) chosen, in use: \(Self.current)" } ?? "")) }
            over = true
            hope = nil
            failures = 0
            onSince = Self.now()
            state = .on
        } catch {
            failures += 1
            let code = (error as NSError).code, notInBackground = 0x21726563        // "!rec", AVAudioSession.ErrorCode.cannotStartRecording
            if code != lastCode { Diary.note("Microphone refused: \(Diary.name(code))" + (over ? "" : ", interruption not over")) }
            lastCode = code
            let hoping = hope.map { Self.now() - $0 }
            if over, let hoping, hoping >= 4, state == .interrupted || code == notInBackground { state = .blocked }
            else if state != .interrupted, state != .blocked { state = .failed("The microphone could not be started (\(Diary.name(code))).") }
            if hoping != nil, !told { told = true; struggling?() }
            again()
        }
    }

    /// Often at first, because iOS may leave only a few seconds, then less and less often.
    private func again() {
        let now = attempt, hoping = hope.map { Self.now() - $0 } ?? 30
        let pause = hoping < 5 ? 0.25 : hoping < 30 ? 1 : hoping < 90 ? 3 : 10
        let due = Self.now() + pause
        queue.asyncAfter(deadline: .now() + pause) {
            guard self.attempt == now else { return }
            // Much too late means that iOS had put the app to sleep. It wakes it when the call is over, but only for a moment.
            let late = Self.now() - due
            if late > 2 {
                Diary.note("Woken after \(Int(late)) s asleep")
                self.expect()
            }
            self.restart()
        }
    }

    /// In seconds. Goes on while the iPhone sleeps.
    private static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

    private func open() throws {
        let session = AVAudioSession.sharedInstance()
        try Self.prepare(session, voice)
        try session.setPreferredSampleRate(48000)
        try session.setPreferredIOBufferDuration(0.005)
        try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
        choose(session)
        try session.setActive(true)
        let status = KMMicStart(unit, voice)
        if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    /// Mixing lets sound in other apps go on, and keeps them from taking the microphone away when they play something.
    private static func prepare(_ session: AVAudioSession, _ voice: Bool) throws {
        try session.setCategory(.playAndRecord, mode: voice ? .default : .measurement, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
    }

    // MARK: The iPhone's microphones

    struct Source: Identifiable, Equatable { let id: String, name: String, note: String? }

    private static func id(_ source: AVAudioSessionDataSourceDescription) -> String { source.orientation?.rawValue ?? source.dataSourceName }

    private static func own(_ session: AVAudioSession) -> AVAudioSessionPortDescription? { session.availableInputs?.first { $0.portType == .builtInMic } }

    /// Remembers the microphones iOS names. If it names none at the moment, the ones from before still count.
    private func learn(_ session: AVAudioSession) {
        guard let port = Self.own(session), let found = port.dataSources, !found.isEmpty else { return }
        self.port = port
        known = found
    }

    /// Passes the choice on to iOS, which then keeps it: once after each change, while the app is open. Later, for example after
    /// a call, nothing may get in the way of starting again. A refusal doesn't matter: then iOS chooses.
    private func choose(_ session: AVAudioSession) {
        learn(session)
        guard toChoose, over else { return }                    // not during a call
        toChoose = false
        guard source != nil || session.preferredInput != nil else { return }
        do {
            if let source, let port, let wanted = known.first(where: { Self.id($0) == source }) {
                try session.setPreferredInput(port)
                try port.setPreferredDataSource(wanted)
            } else {
                try port?.setPreferredDataSource(nil)
                try session.setPreferredInput(nil)
            }
        } catch { Diary.note("Choice of microphone refused: \(Diary.name((error as NSError).code))") }
    }

    private static var current: String { AVAudioSession.sharedInstance().inputDataSource?.dataSourceName ?? "chosen by iOS" }

    /// Asks the iPhone for its microphones. Answers on any thread.
    func findSources(_ found: @escaping ([Source]) -> Void) {
        queue.async {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playAndRecord { try? Self.prepare(session, self.voice) }        // otherwise iOS reports none
            self.learn(session)
            found(self.known.map {
                let note: String? = switch $0.orientation {
                    case .bottom?: "Beside the charging port"
                    case .front?: "Above the display"
                    case .back?: "Beside the cameras"
                    default: nil
                }
                return Source(id: Self.id($0), name: $0.dataSourceName, note: note)
            })
        }
    }

    // MARK: For the sending thread

    func wait(milliseconds: Int32) -> Bool { KMMicWait(unit, milliseconds) }

    func read(_ samples: UnsafeMutableBufferPointer<Int16>) -> (position: UInt64, age: UInt32)? {
        var position: UInt64 = 0, age: UInt32 = 0
        return KMMicRead(unit, samples.baseAddress!, Int32(samples.count), &position, &age) ? (position, age) : nil
    }

    /// How much sound the iPhone hands over at a time, in milliseconds.
    var blockMilliseconds: Double { Double(KMMicBlock(unit)) / 48 }
}
