import Foundation
import Network

/// The way to the PC. Finds it, starts a session, sends sound, and starts over whenever the PC stops answering.
final class Link {
    /// `active` means the PC has confirmed new sound within the last second, `connected` that it only answers.
    enum State: Equatable { case off, searching, connected, active, refused(Wire.Refusal), notAllowed }

    /// How long the PC may be away before this gives up, in seconds.
    static let patience = 600.0

    /// Whether it gives up at all. Belongs to the queue below.
    private var givesUp = true
    func setGivesUp(_ new: Bool) { queue.async { self.givesUp = new } }

    /// Called on any thread.
    var changed: ((State) -> Void)?
    /// The PC answered at another address or port than last time.
    var moved: ((Wire.Pairing) -> Void)?
    /// The PC has been away for too long.
    var gaveUp: (() -> Void)?
    /// The sound goes over the USB cable from now on, or no longer.
    var cableUsed: ((Bool) -> Void)?
    /// Something for the log.
    var note: ((String) -> Void)?
    /// What to report about this iPhone when starting.
    var report: () -> (state: UInt8, battery: UInt8) = { (0, 255) }

    private let queue = DispatchQueue(label: "network", qos: .userInteractive)      // everything below belongs to it, except "shared"
    private var pairing: Wire.Pairing?
    private var connection: Way?                    // over the network
    private var place: Search.Place?
    private var cable: Way?, cableRandom = Data(), nextCableHello = 0.0      // see cableArrived
    private var onCable = false { didSet { if onCable != oldValue { cableUsed?(onCable) } } }
    private lazy var door = Cable(queue: queue) { [weak self] in self?.cableArrived($0) }
    private var doorSeen: UInt64 = 0, doorDoubtful = false
    private var timer: DispatchSourceTimer?
    private var random = Data(), nextHello = 0.0, search = Search()
    private var lastReceipt = 0.0, lastSound = 0.0, lastTick = 0.0, away = 0.0
    private var monitor: NWPathMonitor?, path: NWPath?
    private var state = State.off { didSet { if state != oldValue { changed?(state) } } }

    /// What the sending thread needs, behind a lock.
    private let lock = NSLock()
    private var session: Wire.Session?
    private var ready: Way?
    private var pcTime: UInt32 = 0, pcTimeAt = 0.0
    private var soundSent: UInt64 = 0, soundReceived: UInt32 = 0

    private static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    static func parameters() -> NWParameters {
        let parameters = NWParameters.udp
        parameters.serviceClass = .interactiveVoice         // goes first in the Wi-Fi
        parameters.prohibitedInterfaceTypes = [.cellular]
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4      // the PC listens there only
        return parameters
    }

    func start(_ pairing: Wire.Pairing) {
        queue.async {
            self.close()
            self.pairing = pairing
            self.search = Search()
            self.away = 0
            self.lastTick = Self.now()
            self.state = .searching
            self.look()
            self.watchNetwork()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: 0.25, leeway: .milliseconds(50))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    /// `last` runs while the connection still works, to say goodbye.
    func stop(last: @escaping () -> Void) {
        queue.async {
            guard self.timer != nil else { return }
            last()
            self.timer?.cancel()
            self.timer = nil
            self.monitor?.cancel()
            self.monitor = nil
            self.state = .off
            // The goodbye needs a moment to leave the iPhone.
            let old = self.connection, oldCable = self.cable
            self.connection = nil
            self.cable = nil
            self.onCable = false
            self.door.close()
            self.locked { self.session = nil; self.ready = nil }
            self.queue.asyncAfter(deadline: .now() + 0.3) { old?.connection.cancel(); oldCable?.connection.cancel() }
        }
    }

    private func locked<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    private func close() {
        timer?.cancel()
        timer = nil
        monitor?.cancel()
        monitor = nil
        connection?.connection.cancel()
        connection = nil
        cable?.connection.cancel()
        cable = nil
        onCable = false
        door.close()
        locked { session = nil; ready = nil }
    }

    // MARK: The cable

    /// The PC came in over the cable. The connection over Wi-Fi goes on until the PC has answered here, so nothing is lost.
    private func cableArrived(_ new: NWConnection) {
        guard timer != nil, !(onCable && Self.now() - lastReceipt < 2) else { new.cancel(); return }
        cable?.connection.cancel()
        let way = Way(new, cable: true)
        cable = way
        cableRandom = Wire.random(16)
        nextCableHello = 0
        way.receive({ [weak self, weak way] packet in
            guard let self, let way, way === self.cable else { return }
            self.take(packet, way)
        }, ended: { [weak self, weak way] in
            guard let self, let way, way === self.cable else { return }
            self.cableEnded()
        })
        new.start(queue: queue)
        askCable()
    }

    /// Asks the PC to start over the cable, once a second until it answers.
    private func askCable() {
        guard let cable, let pairing, !onCable, Self.now() >= nextCableHello else { return }
        nextCableHello = Self.now() + 1
        let about = report()
        cable.send(Wire.hello(pairing, random: cableRandom, nonce: Wire.random(12), state: about.state, battery: about.battery))
    }

    /// Unplugged, or closed on the PC: back to the network at once.
    private func cableEnded() {
        cable?.connection.cancel()
        cable = nil
        guard onCable else { return }
        state = .searching
        search = Search()
        look()
        tick()
    }

    /// Keeps the door open. After iOS had stopped the app for a while, the old one may be dead without saying so.
    private func watchDoor() {
        let now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)        // goes on while the iPhone sleeps
        if doorSeen != 0, now - doorSeen > 5_000_000_000 { doorDoubtful = true }
        doorSeen = now
        if doorDoubtful, !onCable {
            doorDoubtful = false
            door.close()
        }
        door.open()
    }

    /// Back in the Wi-Fi, or in another one: a good moment to ask at once instead of waiting for the next turn.
    private func watchNetwork() {
        let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.cellular])
        path = nil
        monitor.pathUpdateHandler = { [weak self, weak monitor] new in
            guard let self, let monitor, monitor === self.monitor else { return }
            let changed = self.path != nil && self.path != new, there = new.status == .satisfied
            if there != (self.path.map { $0.status == .satisfied } ?? true) { self.note?(there ? "Local network is back" : "No local network") }
            self.path = new
            guard changed, new.status == .satisfied, self.locked({ self.session == nil }) else { return }
            self.search = Search()
            self.look()
        }
        self.monitor = monitor
        monitor.start(queue: queue)
    }

    /// Begins to look for the PC with a new request.
    private func look() {
        random = Wire.random(16)
        nextHello = 0
        connection?.connection.cancel()
        connection = nil
        place = nil
        onCable = false
        locked { session = nil; ready = nil; pcTime = 0 }
    }

    private func tick() {
        guard let pairing else { return }
        let now = Self.now()
        // Counted in small steps, so time in which iOS had stopped the app doesn't count.
        away += min(now - lastTick, 1)
        lastTick = now
        if givesUp, away >= Self.patience {
            away = 0
            gaveUp?()
            return
        }
        watchDoor()
        askCable()
        if locked({ session != nil }) {
            // Over the cable an answer comes ten times a second. iOS doesn't always say when it is unplugged.
            if now - lastReceipt < (onCable ? 0.8 : 2) { return }
            state = .searching              // the PC went quiet
            search = Search()
            look()
            askCable()
        }
        guard now >= nextHello else { return }
        let next = search.next(usual: pairing.port)
        if connection == nil || next.place != place { open(next.place, pairing) }
        nextHello = now + next.wait
        let about = report()
        connection?.send(Wire.hello(pairing, random: random, nonce: Wire.random(12), state: about.state, battery: about.battery))
    }

    private func open(_ place: Search.Place, _ pairing: Wire.Pairing) {
        connection?.connection.cancel()
        self.place = place
        func at(_ port: UInt16) -> NWEndpoint { .hostPort(host: NWEndpoint.Host(pairing.host), port: NWEndpoint.Port(rawValue: port)!) }
        let target: NWEndpoint = switch place {
            case .usual: at(pairing.port)
            case .port(let other): at(other)
            case .name: .service(name: Wire.name(for: pairing.key), type: Wire.service, domain: "local.", interface: nil)
        }
        let new = NWConnection(to: target, using: Self.parameters())
        let way = Way(new)
        connection = way
        new.stateUpdateHandler = { [weak self, weak new, weak way] now in
            guard let self, let new, let way, way === self.connection else { return }
            switch now {
            case .ready:
                if self.state == .notAllowed { self.state = .searching }
                self.locked { self.ready = way }
            case .waiting, .failed:
                self.locked { self.ready = nil }
                if new.currentPath?.unsatisfiedReason == .localNetworkDenied { self.state = .notAllowed }
                if case .failed = now { self.connection = nil }         // a new one at the next request
            default:
                self.locked { self.ready = nil }
            }
        }
        way.receive({ [weak self, weak way] packet in
            guard let self, let way, way === self.connection else { return }
            self.take(packet, way)
        }, ended: {})
        new.start(queue: queue)
    }

    private func take(_ packet: Data, _ from: Way) {
        guard var pairing else { return }
        switch Wire.kind(of: packet) {
        case .welcome where from.cable:
            guard !onCable, let new = Wire.session(from: packet, pairing, random: cableRandom) else { return }
            cableRandom = Wire.random(16)       // each is good for one session only
            lastReceipt = Self.now()
            locked { session = new; ready = from; pcTime = 0; soundSent = 0; soundReceived = 0 }
            connection?.connection.cancel()
            connection = nil
            place = nil
            onCable = true
        case .welcome:
            guard locked({ session == nil }), let new = Wire.session(from: packet, pairing, random: random) else { return }
            lastReceipt = Self.now()
            locked { session = new; soundSent = 0; soundReceived = 0 }
            // Only the PC itself can have given this answer, so where it came from is worth remembering.
            if case .hostPort(.ipv4(let address), let port)? = connection?.connection.currentPath?.remoteEndpoint {
                pairing.host = address.rawValue.map { String($0) }.joined(separator: ".")
                pairing.port = port.rawValue
            }
            if pairing != self.pairing {
                self.pairing = pairing
                moved?(pairing)
            }
        case .received:
            let now = Self.now()
            let news: Bool? = locked {
                guard let receipt = session?.receipt(packet) else { return nil }
                pcTime = receipt.pcTime
                pcTimeAt = now
                defer { soundReceived = receipt.count }
                return receipt.count != soundReceived
            }
            guard let news else { return }          // not genuine
            lastReceipt = now
            away = 0
            search = Search()
            if news { lastSound = now }
            state = now - lastSound < 1 ? .active : .connected
        case .missing:
            // Lost on the way. Sent again at once, it usually still comes in time.
            for old in locked({ session?.missing(packet) ?? [] }) { from.send(old) }
        case .refused:
            // Anyone could send this, so it is only shown. The search goes on.
            if state != .active, state != .connected, let why = Wire.Refusal(rawValue: packet.part(4, 1).first!) { state = .refused(why) }
        default: break
        }
    }

    // MARK: For the sending thread

    /// Sends sound, or with no samples only the state. While there is no connection it is dropped: late sound is no use.
    func send(position: UInt64, age: UInt32, state: UInt8, battery: UInt8, samples: UnsafeBufferPointer<Int16>) {
        let ready: (packet: Data, way: Way)? = locked {
            guard let session, let way = self.ready else { return nil }
            let since = pcTime == 0 ? 0 : UInt32(clamping: Int64((Self.now() - pcTimeAt) * 1e6))
            if !samples.isEmpty { soundSent += 1 }
            return (session.sound(position: position, age: age, pcTime: pcTime, sincePcTime: since, state: state, battery: battery, samples: samples), way)
        }
        if let ready { ready.way.send(ready.packet) }
    }

    /// Packets with sound since the start of the session, sent and arrived.
    var counts: (sent: UInt64, received: UInt32) { locked { (soundSent, soundReceived) } }
}

/// Goes through the exchange with the six digits. Ends with a secret as if a QR code had been scanned.
final class CodeAttempt {
    /// A PC that was found by its name, or one with an address typed by the user.
    enum Target: Hashable {
        case name(String), address(String)
        var text: String { switch self { case .name(let text), .address(let text): text } }
    }
    enum Failure: Error { case noAnswer, notAllowed, interrupted, wrong, noCode, otherVersion }

    private let queue = DispatchQueue(label: "code")
    private var exchange: CodeExchange
    private var connections: [NWConnection]         // for a typed address one for every port the PC may have
    private var way: NWConnection?                  // the one that was answered
    private var packet: Data, since: Double
    private var done: ((Result<Wire.Invitation, Failure>, _ spent: Bool) -> Void)?

    private static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    /// `spent` tells whether the digits must not be entered again.
    init?(_ digits: String, _ target: Target, done: @escaping (Result<Wire.Invitation, Failure>, _ spent: Bool) -> Void) {
        guard let exchange = CodeExchange(digits: digits) else { return nil }
        self.exchange = exchange
        self.done = done
        packet = exchange.open
        since = Self.now()
        let places: [NWEndpoint] = switch target {
            case .name(let name): [.service(name: name, type: Wire.offer, domain: "local.", interface: nil)]
            case .address(let host): Wire.ports.map { .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: $0)!) }
        }
        connections = places.map { NWConnection(to: $0, using: Link.parameters()) }
        for connection in connections {
            receive(connection)
            connection.start(queue: queue)
        }
        queue.async { self.ask() }
    }

    func cancel() {
        queue.async {
            self.done = nil
            self.connections.forEach { $0.cancel() }
        }
    }

    private func finish(_ result: Result<Wire.Invitation, Failure>) {
        guard let done else { return }
        self.done = nil
        connections.forEach { $0.cancel() }
        done(result, exchange.spent)
    }

    /// Sends the current request until it is answered.
    private func ask() {
        guard done != nil else { return }
        // iOS asks for the local network at the first try, so at first there is time to answer that.
        if Self.now() - since > (way == nil ? 12 : 4) {
            let denied = connections.contains { $0.currentPath?.unsatisfiedReason == .localNetworkDenied }
            finish(.failure(way != nil ? .interrupted : denied ? .notAllowed : .noAnswer))
            return
        }
        send()
        queue.asyncAfter(deadline: .now() + 0.3) { self.ask() }
    }

    private func send() {
        for connection in way.map({ [$0] }) ?? connections { connection.send(content: packet, completion: .idempotent) }
    }

    private func go(on next: Data) {
        packet = next
        since = Self.now()
        send()
    }

    private func receive(_ from: NWConnection) {
        from.receiveMessage { packet, _, _, error in
            if let packet { self.take(Data(packet), from) }
            if error == nil, self.done != nil { self.receive(from) }
        }
    }

    private func take(_ new: Data, _ from: NWConnection) {
        guard done != nil, way == nil || way === from else { return }
        switch Wire.kind(of: new) {
        case .opened where way == nil:
            guard let next = exchange.opened(new) else { return }
            way = from
            for other in connections where other !== from { other.cancel() }
            go(on: next)
        case .stepped:
            switch exchange.stepped(new) {
            case .next(let next): go(on: next)
            case .complete(let secret):
                guard case .hostPort(.ipv4(let address), let port)? = from.currentPath?.remoteEndpoint else { finish(.failure(.interrupted)); return }
                finish(.success(Wire.Invitation(host: address.rawValue.map { String($0) }.joined(separator: "."), port: port.rawValue, secret: secret)))
            case .wrong: finish(.failure(.wrong))
            case .ignored: break
            }
        case .refused:
            // Anyone could send this. At worst a code has to be entered again.
            switch Wire.Refusal(rawValue: new.part(4, 1).first!) {
            case .digitsWrong: finish(.failure(.wrong))
            case .codeInvalid: finish(.failure(.noCode))
            case .otherVersion: finish(.failure(.otherVersion))
            default: break
            }
        default: break
        }
    }
}

/// Pairs with a PC, once. Ends with the PC knowing this iPhone for good.
final class PairingAttempt {
    enum Failure: Error { case noAnswer, notAllowed, refused(Wire.Refusal) }

    private let queue = DispatchQueue(label: "pairing")
    private let invitation: Wire.Invitation, phoneName: String
    private let connection: NWConnection
    private let random = Wire.random(16), helloRandom = Wire.random(16)
    private var pairing: Wire.Pairing?
    private var done: ((Result<Wire.Pairing, Failure>) -> Void)?
    private var tries = 0

    init(_ invitation: Wire.Invitation, phoneName: String, done: @escaping (Result<Wire.Pairing, Failure>) -> Void) {
        self.invitation = invitation
        self.phoneName = phoneName
        self.done = done
        connection = NWConnection(host: NWEndpoint.Host(invitation.host), port: NWEndpoint.Port(rawValue: invitation.port) ?? 8470, using: Link.parameters())
        connection.start(queue: queue)
        receive()
        queue.async { self.ask() }
    }

    private func finish(_ result: Result<Wire.Pairing, Failure>) {
        guard let done else { return }
        self.done = nil
        connection.cancel()
        done(result)
    }

    private func ask() {
        guard done != nil else { return }
        // iOS asks for the local network at the first try, so there is time to answer that.
        let denied = connection.currentPath?.unsatisfiedReason == .localNetworkDenied
        if tries >= 40 { finish(.failure(denied ? .notAllowed : .noAnswer)); return }
        tries += 1
        if let pairing {
            connection.send(content: Wire.hello(pairing, random: helloRandom, nonce: Wire.random(12), state: 0, battery: 255), completion: .idempotent)
        } else {
            connection.send(content: Wire.pairRequest(invitation, random: random, nonce: Wire.random(12), phoneName: phoneName), completion: .idempotent)
        }
        let now = pairing
        queue.asyncAfter(deadline: .now() + 0.5) { if self.pairing == now { self.ask() } }
    }

    private func receive() {
        connection.receiveMessage { packet, _, _, error in
            if let packet { self.take(Data(packet)) }
            if error == nil, self.done != nil { self.receive() }
        }
    }

    private func take(_ packet: Data) {
        switch Wire.kind(of: packet) {
        case .paired where pairing == nil:
            guard let new = Wire.pairing(from: packet, invitation, random: random) else { return }
            pairing = new
            ask()
        case .welcome:
            guard let pairing, Wire.session(from: packet, pairing, random: helloRandom) != nil else { return }
            finish(.success(pairing))
        case .refused:
            if let why = Wire.Refusal(rawValue: packet.part(4, 1).first!) { finish(.failure(.refused(why))) }
        default: break
        }
    }
}
