import AVFoundation
import UIKit

/// Keeps the microphone running for as long as it is wanted: after a call, after Siri, and after iOS restarts its sound system.
final class Microphone {
    /// `blocked` means that iOS refuses to start the microphone while the app is in the background.
    enum State: Equatable { case off, on, interrupted, blocked, failed(String) }

    /// Called on any thread.
    var changed: ((State) -> Void)?

    private let unit = PMMicCreate()
    private let queue = DispatchQueue(label: "microphone", qos: .userInitiated)     // everything below belongs to it
    private var wanted = false, voice = true
    private var state = State.off { didSet { if state != oldValue { changed?(state) } } }
    private var attempt = 0, failures = 0, over = true         // over: iOS has not reported an interruption that still goes on
    private var observers: [NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
                let began = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
                self?.queue.async { if began { self?.interrupted() } else { self?.continueAfter() } }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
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

    /// No sound has come for a while although nothing was reported.
    func revive() { queue.async { if self.state == .on { self.restart() } } }

    private func interrupted() {
        guard wanted else { return }
        attempt += 1
        PMMicStop(unit)
        over = false
        failures = 0
        state = .interrupted
        again()
    }

    private func continueAfter() {
        over = true
        failures = 0
        restart()
    }

    private func restart() {
        guard wanted else { return }
        attempt += 1
        PMMicStop(unit)
        do {
            try open()
            over = true
            failures = 0
            state = .on
        } catch {
            failures += 1
            let code = (error as NSError).code, notInBackground = 0x21726563        // "!rec", AVAudioSession.ErrorCode.cannotStartRecording
            if over, code == notInBackground || (state == .interrupted && failures >= 3) { state = .blocked }
            else if state != .interrupted, state != .blocked { state = .failed("The microphone could not be started (\(code)).") }
            again()
        }
    }

    private func again() {
        let now = attempt
        queue.asyncAfter(deadline: .now() + (failures < 10 ? 3 : 10)) { if self.attempt == now { self.restart() } }
    }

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
