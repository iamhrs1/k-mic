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

    private let unit = PMMicCreate()
    private let queue = DispatchQueue(label: "microphone", qos: .userInitiated)     // everything below belongs to it
    private var wanted = false, voice = true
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
                self?.queue.async { self?.continueAfter() }
            },
            // iOS doesn't always say when an interruption is over. Opening the app is a good moment to look.
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { if self?.state != .on { self?.continueAfter() } }
            }
        ]
    }

    func start(voice: Bool) {
        queue.async {
            self.wanted = true
            self.voice = voice
            self.continueAfter()
        }
    }

    func stop() {
        queue.async {
            self.wanted = false
            self.attempt += 1
            PMMicStop(self.unit)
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
        PMMicStop(unit)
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
        PMMicStop(unit)
        do {
            try open()
            if state != .on || failures > 0 { Diary.note("Microphone on" + (failures > 0 ? " after \(failures) failed tries" : "")) }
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
        // Mixing lets sound in other apps go on, and keeps them from taking the microphone away when they play something.
        try session.setCategory(.playAndRecord, mode: voice ? .default : .measurement, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try session.setPreferredSampleRate(48000)
        try session.setPreferredIOBufferDuration(0.005)
        try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
        try session.setActive(true)
        let status = PMMicStart(unit, voice)
        if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    // MARK: For the sending thread

    func wait(milliseconds: Int32) -> Bool { PMMicWait(unit, milliseconds) }

    func read(_ samples: UnsafeMutableBufferPointer<Int16>) -> (position: UInt64, age: UInt32)? {
        var position: UInt64 = 0, age: UInt32 = 0
        return PMMicRead(unit, samples.baseAddress!, Int32(samples.count), &position, &age) ? (position, age) : nil
    }

    /// How much sound the iPhone hands over at a time, in milliseconds.
    var blockMilliseconds: Double { Double(PMMicBlock(unit)) / 48 }
}
