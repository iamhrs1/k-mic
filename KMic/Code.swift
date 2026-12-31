import CryptoKit
import Foundation

/// Pairing with the six digits instead of the QR code, the phone's part. Both sides first agree on a strong secret; the
/// digits only prove that nobody sits in between. That is checked in 20 rounds, one bit in each, and both sides commit to
/// their bit before the other one shows its own. Described in PROTOCOL.md.
struct CodeExchange {
    static let rounds = 20, nonceBytes = 16, stepBytes = 61, openedBytes = 68

    enum Answer: Equatable {
        case next(Data)         // to be sent
        case complete(Data)     // the secret, as if it had been in a QR code
        case ignored            // late, repeated or not for this
        case wrong              // whoever answers doesn't know the digits
    }

    private let own: P256.KeyAgreement.PrivateKey, number: Int, nonces: [Data]
    private var points = Data(), id = Data(), shared = Data(), proof = Data()
    private var round = -1

    /// Parts of the digits have been shown to the other side. They must not be used a second time.
    private(set) var spent = false

    /// Key and nonces are given only by the checks.
    init?(digits: String, own: P256.KeyAgreement.PrivateKey = .init(), nonces: [Data] = CodeExchange.freshNonces()) {
        guard digits.count == 6, digits.allSatisfy({ ("0"..."9").contains($0) }), let number = Int(digits), nonces.count == Self.rounds else { return nil }
        self.own = own
        self.number = number
        self.nonces = nonces
    }

    static func freshNonces() -> [Data] { (0..<rounds).map { _ in Wire.random(nonceBytes) } }

    var open: Data { Wire.head(.open) + own.publicKey.rawRepresentation }

    /// The PC's answer to `open`. Gives the first step, or nil if it is no proper answer.
    mutating func opened(_ packet: Data) -> Data? {
        guard round < 0, Wire.kind(of: packet) == .opened, packet.count == Self.openedBytes,
              let theirs = try? P256.KeyAgreement.PublicKey(rawRepresentation: packet.part(4, 64)),
              let secret = try? own.sharedSecretFromKeyAgreement(with: theirs)
        else { return nil }
        points = own.publicKey.rawRepresentation + theirs.rawRepresentation
        id = Data(SHA256.hash(data: points)).part(0, 8)
        shared = secret.withUnsafeBytes { Data(SHA256.hash(data: Data($0))) }
        round = 0
        return step()
    }

    /// The PC's answer to a step.
    mutating func stepped(_ packet: Data) -> Answer {
        guard round >= 0, Wire.kind(of: packet) == .stepped, packet.count == Self.stepBytes, packet.part(4, 8) == id,
              packet.part(12, 1).first == UInt8(round) else { return .ignored }
        if round > 0, !Self.isProof(proof, packet.part(13, Self.nonceBytes), fromPhone: false, points, round, number) { return .wrong }
        if round == Self.rounds {
            return .complete(Wire.derive(shared, points, "code secret", 16).withUnsafeBytes { Data($0) })
        }
        proof = packet.part(29, 32)
        round += 1
        spent = true            // the step to come shows the first bit
        return .next(step())
    }

    private func step() -> Data {
        let shown = round == 0 ? Data(count: Self.nonceBytes) : nonces[round - 1]
        let next = round == Self.rounds ? Data(count: 32) : Data(Self.proof(nonces[round], fromPhone: true, points, round + 1, number))
        return Wire.head(.step) + id + Data([UInt8(round)]) + shown + next
    }

    private static func content(_ fromPhone: Bool, _ points: Data, _ round: Int, _ number: Int) -> Data {
        points + Data([fromPhone ? 1 : 2, UInt8(round), UInt8(number >> (round - 1) & 1)])
    }

    private static func proof(_ nonce: Data, fromPhone: Bool, _ points: Data, _ round: Int, _ number: Int) -> HMAC<SHA256>.MAC {
        HMAC<SHA256>.authenticationCode(for: content(fromPhone, points, round, number), using: SymmetricKey(data: nonce))
    }

    private static func isProof(_ proof: Data, _ nonce: Data, fromPhone: Bool, _ points: Data, _ round: Int, _ number: Int) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: content(fromPhone, points, round, number), using: SymmetricKey(data: nonce))
    }
}
