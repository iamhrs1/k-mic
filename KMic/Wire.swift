import CryptoKit
import Foundation

/// What a packet looks like. Described in PROTOCOL.md; the PC side is written separately, so both must follow that.
enum Wire {
    static let version: UInt8 = 1
    static let headBytes = 16
    static let micModeOn: UInt8 = 1, interrupted: UInt8 = 2, stopped: UInt8 = 4
    static let ports: ClosedRange<UInt16> = 8470...8479

    enum Kind: UInt8 { case pair = 1, paired, hello, welcome, sound, received, refused, open, opened, step, stepped, missing }
    enum Refusal: UInt8 { case otherVersion = 1, phoneUnknown, codeInvalid, digitsWrong }

    static func head(_ kind: Kind) -> Data { Data([0x50, 0x4D, version, kind.rawValue]) }

    static func kind(of packet: Data) -> Kind? {
        guard packet.count >= 5, packet.part(0, 3) == head(.pair).part(0, 3) else { return nil }
        return Kind(rawValue: packet.part(3, 1).first!)
    }

    static func random(_ count: Int) -> Data {
        var source = SystemRandomNumberGenerator()      // the secure one
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &source) })
    }

    static func derive(_ secret: Data, _ salt: Data, _ purpose: String, _ count: Int = 32) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt, info: Data(purpose.utf8), outputByteCount: count)
    }

    static func seal(_ content: Data, _ key: SymmetricKey, _ nonce: Data, _ readable: Data) -> Data {
        // Fails only for a nonce of the wrong length, and that is fixed here.
        let box = try! AES.GCM.seal(content, using: key, nonce: AES.GCM.Nonce(data: nonce), authenticating: readable)
        return box.ciphertext + box.tag
    }

    static func open(_ sealed: Data, _ key: SymmetricKey, _ nonce: Data, _ readable: Data) -> Data? {
        guard sealed.count >= 16, let once = try? AES.GCM.Nonce(data: nonce),
              let box = try? AES.GCM.SealedBox(nonce: once, ciphertext: sealed.part(0, sealed.count - 16), tag: sealed.part(sealed.count - 16, 16))
        else { return nil }
        return try? AES.GCM.open(box, using: key, authenticating: readable)
    }

    static func counter(_ number: UInt64) -> Data { Data(count: 4).adding(number) }

    /// The name under which the PC announces itself to this iPhone, made from the pair's key.
    static func name(for key: Data) -> String {
        derive(key, Data(), "find", 8).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
    }
    static let service = "_k-mic._udp"
    /// Under this one a PC announces itself with its own name while it shows a code for pairing.
    static let offer = "_k-mic-pair._udp"

    /// Whether this is an address of a home network. Sound never goes anywhere else.
    static func isPrivate(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        guard parts.count == 4, let a = parts[0], let b = parts[1], parts[2] != nil, parts[3] != nil else { return false }
        return a == 10 || a == 127 || (a == 172 && (16..<32).contains(b)) || (a == 192 && b == 168) || (a == 169 && b == 254)
    }

    // MARK: Pairing

    /// The content of the QR code, or what the six digits led to.
    struct Invitation {
        let host: String, port: UInt16, secret: Data

        init(host: String, port: UInt16, secret: Data) { self.host = host; self.port = port; self.secret = secret }

        init?(code: String) {
            let start = "PHONEMIC1:"
            guard code.hasPrefix(start) else { return nil }
            var text = code.dropFirst(start.count).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            text += String(repeating: "=", count: (4 - text.count % 4) % 4)
            guard let all = Data(base64Encoded: text), all.count == 22 else { return nil }
            host = all.part(0, 4).map { String($0) }.joined(separator: ".")
            port = all.number(4)
            secret = all.part(6, 16)
            guard Wire.isPrivate(host), port > 0 else { return nil }
        }
    }

    /// The PC this iPhone belongs to.
    struct Pairing: Codable, Equatable {
        var id: Data, key: Data, host: String, port: UInt16, pcName: String
    }

    static func pairRequest(_ invitation: Invitation, random: Data, nonce: Data, phoneName: String) -> Data {
        var name = phoneName
        while name.utf8.count > 64 { name.removeLast() }
        let codeId = derive(invitation.secret, Data(), "code id", 8).withUnsafeBytes { Data($0) }
        let front = head(.pair) + codeId + random
        return front + nonce + seal(Data(name.utf8), derive(invitation.secret, Data(), "pair request"), nonce, front)
    }

    static func pairing(from reply: Data, _ invitation: Invitation, random: Data) -> Pairing? {
        guard kind(of: reply) == .paired, reply.count > 16,
              let content = open(reply.part(16, reply.count - 16), derive(invitation.secret, Data(), "pair reply"), reply.part(4, 12), reply.part(0, 4) + random),
              content.count >= 32
        else { return nil }
        let key = derive(invitation.secret, random + content.part(0, 16), "pair key").withUnsafeBytes { Data($0) }
        return Pairing(id: content.part(24, 8), key: key, host: invitation.host, port: invitation.port,
                       pcName: String(decoding: content.part(32, content.count - 32), as: UTF8.self))
    }

    // MARK: Starting

    static func hello(_ pairing: Pairing, random: Data, nonce: Data, state: UInt8, battery: UInt8) -> Data {
        let front = head(.hello) + pairing.id + random
        return front + nonce + seal(Data([state, battery]), derive(pairing.key, Data(), "hello"), nonce, front)
    }

    static func session(from welcome: Data, _ pairing: Pairing, random: Data) -> Session? {
        guard kind(of: welcome) == .welcome, welcome.count == 52,
              let content = open(welcome.part(20, 32), derive(pairing.key, Data(), "welcome"), welcome.part(8, 12), welcome.part(0, 8) + random)
        else { return nil }
        return Session(id: welcome.part(4, 4), key: pairing.key, salt: random + content)
    }

    // MARK: Sound

    struct Receipt { let pcTime: UInt32, newest: UInt64, count: UInt32 }

    /// One start of the microphone. Not safe for use from several threads at once.
    final class Session {
        let id: Data
        let toPC: SymmetricKey, toPhone: SymmetricKey
        private(set) var sent: UInt64 = 0
        private var newestReceived: UInt64 = 0
        /// The latest packets, each at its number modulo the length, in case the PC misses one.
        private var kept = [Data](repeating: Data(), count: 32)

        init(id: Data, key: Data, salt: Data) {
            self.id = id
            toPC = Wire.derive(key, salt, "to pc")
            toPhone = Wire.derive(key, salt, "to phone")
        }

        func sound(position: UInt64, age: UInt32, pcTime: UInt32, sincePcTime: UInt32, state: UInt8, battery: UInt8, samples: UnsafeBufferPointer<Int16>) -> Data {
            sent += 1
            let front = Wire.head(.sound) + id + Data().adding(sent)
            var content = Data(capacity: 22 + 2 * samples.count)
            content = content.adding(position).adding(age).adding(pcTime).adding(sincePcTime).adding(state).adding(battery)
            content.append(contentsOf: UnsafeRawBufferPointer(samples))     // iPhones store numbers the way the protocol wants samples
            let packet = front + Wire.seal(content, toPC, Wire.counter(sent), front)
            kept[Int(sent % 32)] = packet
            return packet
        }

        func receipt(_ packet: Data) -> Receipt? {
            guard Wire.kind(of: packet) == .received, packet.count == Wire.headBytes + 16 + 16, packet.part(4, 4) == id else { return nil }
            let number: UInt64 = packet.number(8)
            guard number > newestReceived,
                  let content = Wire.open(packet.part(16, 32), toPhone, Wire.counter(number), packet.part(0, 16))
            else { return nil }
            newestReceived = number
            return Receipt(pcTime: content.number(0), newest: content.number(4), count: content.number(12))
        }

        /// The packets the PC asks for again, exactly as they were sent. Empty if the question is not genuine.
        func missing(_ packet: Data) -> [Data] {
            guard Wire.kind(of: packet) == .missing, packet.count == Wire.headBytes + 12 + 16, packet.part(4, 4) == id else { return [] }
            let number: UInt64 = packet.number(8)
            guard number > newestReceived,
                  let content = Wire.open(packet.part(16, 28), toPhone, Wire.counter(number), packet.part(0, 16))
            else { return [] }
            newestReceived = number
            let newest: UInt64 = content.number(0), bits: UInt32 = content.number(8)
            return (0..<8).compactMap { back in
                guard bits >> UInt32(back) & 1 != 0, newest <= sent, newest > UInt64(back) + 1 else { return nil }
                let wanted = newest - UInt64(back) - 1
                return sent - wanted < 32 ? kept[Int(wanted % 32)] : nil
            }
        }
    }
}

extension Data {
    /// A copy, so it counts from 0 again.
    func part(_ at: Int, _ count: Int) -> Data { Data(dropFirst(at).prefix(count)) }

    func number<T: FixedWidthInteger & UnsignedInteger>(_ at: Int) -> T { part(at, MemoryLayout<T>.size).reduce(T(0)) { $0 << 8 | T($1) } }

    func adding<T: FixedWidthInteger & UnsignedInteger>(_ value: T) -> Data {
        var all = self
        Swift.withUnsafeBytes(of: value.bigEndian) { all.append(contentsOf: $0) }
        return all
    }
}
