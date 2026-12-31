import Foundation
import Network

/// One way to the PC. Over the network every packet travels by itself; the cable carries a stream, so there each packet has
/// its length in front (2 bytes).
final class Way {
    let connection: NWConnection, cable: Bool
    private let lock = NSLock()
    private var waiting = 0

    init(_ connection: NWConnection, cable: Bool = false) { self.connection = connection; self.cable = cable }

    func send(_ packet: Data) {
        guard cable else { connection.send(content: packet, completion: .idempotent); return }
        // Late sound is no use, so when the cable is stuck, packets are dropped instead of piling up.
        lock.lock()
        let stuck = waiting >= 20
        if !stuck { waiting += 1 }
        lock.unlock()
        if stuck { return }
        connection.send(content: Data().adding(UInt16(packet.count)) + packet, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.waiting -= 1
            self.lock.unlock()
        })
    }

    /// Calls `take` for every packet, and `ended` once when nothing more can come.
    func receive(_ take: @escaping (Data) -> Void, ended: @escaping () -> Void) {
        guard cable else {
            connection.receiveMessage { [weak self] packet, _, _, error in
                guard let self else { return }
                if let packet { take(Data(packet)) }
                if error == nil { self.receive(take, ended: ended) } else { ended() }
            }
            return
        }
        exactly(2, ended) { [weak self] head in
            let length = Int(head.number(0) as UInt16)
            guard let self, (5...4096).contains(length) else { ended(); return }
            self.exactly(length, ended) { [weak self] packet in
                take(packet)
                self?.receive(take, ended: ended)
            }
        }
    }

    private func exactly(_ count: Int, _ ended: @escaping () -> Void, _ then: @escaping (Data) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
            if let data, data.count == count { then(Data(data)) } else { ended() }
        }
    }
}

/// Where the PC comes in over the USB cable: Apple's service on the PC connects to this port of the iPhone. Nothing else can
/// reach it, neither over Wi-Fi nor from the internet, only other apps on this iPhone. They learn nothing, as every packet is encrypted.
final class Cable {
    static let port: UInt16 = 8480

    private let queue: DispatchQueue
    private let arrived: (NWConnection) -> Void
    private var listener: NWListener?
    private var notBefore = 0.0         // after a failure

    init(queue: DispatchQueue, arrived: @escaping (NWConnection) -> Void) { self.queue = queue; self.arrived = arrived }

    /// Call it on the queue, again now and then: it opens the port again when iOS has closed it.
    func open() {
        guard listener == nil, ProcessInfo.processInfo.systemUptime >= notBefore else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true          // a packet doesn't wait for the next one
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: Self.port)!)
        parameters.allowLocalEndpointReuse = true
        guard let new = try? NWListener(using: parameters) else { return }
        new.newConnectionHandler = { [weak self] in self?.arrived($0) }
        new.stateUpdateHandler = { [weak self, weak new] state in
            guard let self, let new, new === self.listener else { return }
            switch state {
            case .failed, .waiting:         // tried again a little later
                self.notBefore = ProcessInfo.processInfo.systemUptime + 3
                new.cancel()
                self.listener = nil
            default: break
            }
        }
        listener = new
        new.start(queue: queue)
    }

    func close() {
        listener?.cancel()
        listener = nil
    }
}
