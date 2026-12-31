import CryptoKit
import Foundation
import Network

func until(_ seconds: Double = 6, _ done: () -> Bool) -> Bool {
    let end = Date() + seconds
    while !done(), Date() < end { Thread.sleep(forTimeInterval: 0.01) }
    return done()
}

/// What was reported, in order.
final class News {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ text: String) { lock.lock(); list.append(text); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return list }
}

/// The PC, simulated: answers over the network and over the cable. Connects to the app's port as Apple's service does.
final class FakePC {
    private let pairing: Wire.Pairing
    private let queue = DispatchQueue(label: "fake PC"), lock = NSLock()
    private let listener: NWListener
    private var connection: NWConnection?, way: Way?
    private var random = Data(), session: Wire.Session?, answers: UInt64 = 0, count: UInt32 = 0, newest: UInt64 = 0, before = 0.0
    private var values = (network: 0, cable: 0, asked: 0, lost: 0, longest: 0.0, goodbye: false, answersCable: true, open: false, stuck: false)

    private func locked<T>(_ work: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return work() }
    var network: Int { locked { values.network } }
    var cable: Int { locked { values.cable } }
    var asked: Int { locked { values.asked } }
    var lost: Int { locked { values.lost } }
    var longest: Double { locked { values.longest } }
    var open: Bool { locked { values.open } }
    var goodbye: Bool { get { locked { values.goodbye } } set { locked { values.goodbye = newValue } } }
    var answersCable: Bool { get { locked { values.answersCable } } set { locked { values.answersCable = newValue } } }
    /// The cable takes everything, but nothing arrives any more, and nobody says so.
    var stuck: Bool { get { locked { values.stuck } } set { locked { values.stuck = newValue } } }
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init(_ pairing: Wire.Pairing) {
        self.pairing = pairing
        listener = try! NWListener(using: .udp, on: .any)
        listener.newConnectionHandler = { [weak self] new in
            guard let self else { return }
            let way = Way(new)
            way.receive({ self.take($0, way) }, ended: {})
            new.start(queue: self.queue)
        }
        listener.start(queue: queue)
        _ = until { (listener.port?.rawValue ?? 0) != 0 }
    }

    func plug(answers: Bool) {
        answersCable = answers
        queue.sync {
            let new = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Cable.port)!, using: .tcp)
            let way = Way(new, cable: true)
            connection = new
            self.way = way
            locked { values.open = false }
            new.stateUpdateHandler = { [weak self] state in if case .ready = state { self?.locked { self?.values.open = true } } }
            way.receive({ [weak self] in self?.take($0, way) }, ended: {})
            new.start(queue: queue)
        }
    }

    func unplug() { queue.sync { connection?.cancel(); connection = nil; way = nil } }

    private func take(_ packet: Data, _ from: Way) {
        if from.cable, stuck { return }
        switch Wire.kind(of: packet) {
        case .hello:
            if from.cable {
                locked { values.asked += 1 }
                guard answersCable else { return }
            }
            guard packet.part(4, 8) == pairing.id else { return }
            random = packet.part(12, 16)
            let own = Wire.random(16), id = Wire.random(4), nonce = Wire.random(12), front = Wire.head(.welcome) + id
            session = Wire.Session(id: id, key: pairing.key, salt: random + own)
            answers = 0
            count = 0
            newest = 0
            from.send(front + nonce + Wire.seal(own, Wire.derive(pairing.key, Data(), "welcome"), nonce, front + random))
        case .sound:
            guard let session, packet.part(4, 4) == session.id,
                  let content = Wire.open(packet.part(16, packet.count - 16), session.toPC, Wire.counter(packet.number(8)), packet.part(0, 16)) else { return }
            let number: UInt64 = packet.number(8), now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
            locked {
                if content[20] & Wire.stopped != 0 { values.goodbye = true }
                if from.cable { values.cable += 1 } else { values.network += 1 }
                if from.cable, newest != 0, number != newest + 1 { values.lost += 1 }
                if from.cable, newest == 0, before != 0 { values.longest = max(values.longest, now - before) }      // since the last one over the network
            }
            before = now
            newest = number
            count += 1
            if count % 10 == 1 {
                answers += 1
                let front = Wire.head(.received) + session.id + Data().adding(answers)
                let inside = Data().adding(UInt32(1)).adding(number).adding(count)
                from.send(front + Wire.seal(inside, session.toPhone, Wire.counter(answers), front))
            }
        default: break
        }
    }
}
