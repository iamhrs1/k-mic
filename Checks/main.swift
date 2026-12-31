import CryptoKit
import Foundation

// Compares the app's packets with a real exchange recorded from the PC program (example.txt), and tries the sound buffer.
// Runs on GitHub's Mac at every build.

var failed = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "ok    " + what : "FAIL  " + what)
    if !ok { failed += 1 }
}

func hex(_ text: String) -> Data {
    var data = Data(), rest = Substring(text)
    while rest.count >= 2 { data.append(UInt8(rest.prefix(2), radix: 16)!); rest = rest.dropFirst(2) }
    return data
}

var example: [String: String] = [:]
for line in try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8).split(whereSeparator: \.isNewline) {
    let parts = line.split(separator: "=", maxSplits: 1).map { String($0) }
    example[parts[0]] = parts[1]
}
func value(_ name: String) -> Data { hex(example[name]!) }

let invitation = Wire.Invitation(code: example["code"]!)!
check(invitation.host == "127.0.0.1" && Wire.ports.contains(invitation.port) && invitation.secret.count == 16, "the QR code is read")
check(Wire.Invitation(code: "https://example.com") == nil && Wire.Invitation(code: "PHONEMIC1:abc") == nil, "other QR codes are refused")
check(Wire.pairRequest(invitation, random: value("pairRandom"), nonce: value("pairNonce"), phoneName: "Example iPhone") == value("pairPacket"), "the pairing request is what the PC expects")

let pairing = Wire.pairing(from: value("pairedPacket"), invitation, random: value("pairRandom"))!
check(pairing.key == value("key") && pairing.id == value("phoneId") && pairing.pcName == "Example PC", "the PC's answer gives the same key")
var changed = value("pairedPacket")
changed[20] ^= 1
check(Wire.pairing(from: changed, invitation, random: value("pairRandom")) == nil, "a changed answer is refused")

check(Wire.hello(pairing, random: value("helloRandom"), nonce: value("helloNonce"), state: Wire.micModeOn, battery: 82) == value("helloPacket"), "the start request is what the PC expects")
let session = Wire.session(from: value("welcomePacket"), pairing, random: value("helloRandom"))!
let samples = value("samples").withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
let sound = samples.withUnsafeBufferPointer { session.sound(position: 0, age: 12000, pcTime: 0, sincePcTime: 0, state: Wire.micModeOn, battery: 82, samples: $0) }
check(sound == value("soundPacket"), "a packet with sound is what the PC expects")

let receipt = session.receipt(value("receivedPacket"))
check(receipt?.pcTime == UInt32(example["receivedTime"]!) && receipt?.newest == 1 && receipt?.count == 1, "the PC's receipt is understood")
check(session.receipt(value("receivedPacket")) == nil, "the same receipt again is refused")

let status = value("statusPacket")
let content = Wire.open(status.part(16, status.count - 16), session.toPC, Wire.counter(2), status.part(0, 16))!
let again = session.sound(position: content.number(0), age: content.number(8), pcTime: content.number(12), sincePcTime: content.number(16), state: content[20], battery: content[21], samples: UnsafeBufferPointer(start: nil, count: 0))
check(again == status && content.number(0) == UInt64(480), "a packet with only the state is what the PC expects")

// The PC got packets 1 and 3 and asks for the second one.
_ = samples.withUnsafeBufferPointer { session.sound(position: 480, age: 0, pcTime: 0, sincePcTime: 0, state: 0, battery: 255, samples: $0) }
var bentQuestion = value("missingPacket")
bentQuestion[20] ^= 1
check(session.missing(bentQuestion).isEmpty, "a changed question for a lost packet is refused")
check(session.missing(value("missingPacket")) == [status], "a lost packet is sent again, unchanged")
check(session.missing(value("missingPacket")).isEmpty, "the same question again is refused")

check(Wire.name(for: pairing.key) == example["name"]!, "the PC is looked for under the name it announces")

// Pairing with the six digits
let own = try P256.KeyAgreement.PrivateKey(rawRepresentation: value("ownKey"))
let nonces = (0..<20).map { value("codeNonces").part(16 * $0, 16) }
func exchange(_ digits: String) -> CodeExchange { CodeExchange(digits: digits, own: own, nonces: nonces)! }
func piece(_ name: String, _ round: Int) -> Data { value(name).part(61 * round, 61) }
var code = exchange(example["digits"]!)
check(code.open == value("openPacket"), "digits: the first request is what the PC expects")
check(code.opened(value("openedPacket")) == piece("stepPackets", 0) && !code.spent, "digits: the PC's answer leads to the first step")
var matching = true
for round in 0..<20 {
    if round > 0 { matching = matching && code.stepped(piece("steppedPackets", round - 1)) == .ignored }
    matching = matching && code.stepped(piece("steppedPackets", round)) == .next(piece("stepPackets", round + 1))
}
check(matching && code.spent, "digits: all 20 rounds are what the PC expects, repeated answers are ignored")
check(code.stepped(piece("steppedPackets", 20)) == .complete(value("codeSecret")), "digits: both sides have the same secret")

let shown = Int(example["digits"]!)!
let elsewhere = (0..<20).filter { shown ^ (1 << $0) < 1_000_000 }.allSatisfy { bit in
    var other = exchange(String(format: "%06d", shown ^ (1 << bit)))
    _ = other.opened(value("openedPacket"))
    for round in 0...20 {
        let answer = other.stepped(piece("steppedPackets", round))
        if answer == .wrong { return round == bit + 1 }
    }
    return false
}
check(elsewhere, "digits: a PC that doesn't know them is noticed at the first wrong bit")
var between = exchange(example["digits"]!), elsewhereKey = Wire.head(.opened) + P256.KeyAgreement.PrivateKey().publicKey.rawRepresentation
_ = between.opened(elsewhereKey)
check(between.stepped(piece("steppedPackets", 0)) == .ignored, "digits: answers for another attempt are ignored")
elsewhereKey[40] ^= 1
var bent = exchange(example["digits"]!)
check(bent.opened(elsewhereKey) == nil && bent.opened(Wire.head(.opened) + Data(count: 64)) == nil, "digits: points that are not on the curve are refused")
check(["12345", "1234567", "12a456", "+12345", "", "１２３４５６"].allSatisfy { CodeExchange(digits: $0) == nil }, "digits: exactly six")

check(["10.0.0.1", "172.20.10.2", "192.168.1.20", "169.254.3.4"].allSatisfy { Wire.isPrivate($0) }, "addresses of home networks are accepted")
check(["8.8.8.8", "172.32.0.1", "192.169.1.1", "192.168.1", "192.168.1.256", "192.168.1.1.", "pc.example.com", ""].allSatisfy { !Wire.isPrivate($0) }, "others are not")
let outside = Data([8, 8, 8, 8, 0x21, 0x16]) + Data(count: 16)
check(Wire.Invitation(code: "PHONEMIC1:" + outside.base64EncodedString().replacingOccurrences(of: "=", with: "")) == nil, "a QR code can't send the sound elsewhere")

// Looking for the PC
var search = Search(), places: [Search.Place] = [], waits: [Double] = []
for _ in 0..<200 { let next = search.next(usual: 8473); places.append(next.place); waits.append(next.wait) }
check(places[0] == .usual && places.prefix(9).contains(.name), "the usual address first, then the announced name")
check(Wire.ports.allSatisfy { $0 == 8473 || places.contains(.port($0)) } && !places.contains(.port(8473)), "every other port gets its turn")
check(waits.prefix(9).reduce(0, +) < 5 && zip(waits, waits.dropFirst()).allSatisfy { $0 <= $1 } && waits.last! <= 3, "requests get rarer, but never far apart")
check((0..<190).allSatisfy { places[$0..<($0 + 9)].contains(.usual) && places[$0..<($0 + 9)].contains(.name) }, "address and name are never left out for long")

// The buffer between the microphone and the sending thread
let ring = KMRingCreate()
var out = [Int16](repeating: 0, count: 480), position: UInt64 = 0, newestAt: UInt64 = 0, right = true, next = 0, taken = 0
for block in 0..<2000 {
    let count = block % 3 == 0 ? 256 : 240
    let piece = (0..<count).map { Int16(truncatingIfNeeded: next + $0) }
    next += count
    KMRingWrite(ring, piece, Int32(count), 1 << 40)
    while KMRingRead(ring, &out, 480, &position, &newestAt) {
        right = right && position == taken && (0..<480).allSatisfy { out[$0] == Int16(truncatingIfNeeded: taken + $0) }
        taken += 480
    }
}
check(right && next - taken < 480, "sound passes the buffer unchanged")
KMRingWrite(ring, [Int16](repeating: 7, count: 8000), 8000, 1 << 40)
check(KMRingRead(ring, &out, 480, &position, &newestAt) && Int(position) == next + 8000 - 480 && newestAt == 1 << 40, "after a hold-up it goes on with the newest sound")
check(abs(KMHostSeconds(KMHostTicks(0.01)) - 0.01) < 1e-6, "time is converted correctly")
KMRingDestroy(ring)

// The way to the PC: over the network, over the cable, and changing between them
let pc = FakePC(pairing)
var home = pairing
home.host = "127.0.0.1"
home.port = pc.port
let link = Link()
let news = News()
link.cableUsed = { news.add($0 ? "cable" : "network") }
link.moved = { news.add("moved to \($0.host)") }
link.start(home)
var going = true
let talking = Thread {
    let samples = [Int16](repeating: 5, count: 480)
    var position: UInt64 = 0
    while going {
        samples.withUnsafeBufferPointer { link.send(position: position, age: 0, state: 0, battery: 80, samples: $0) }
        position += 480
        Thread.sleep(forTimeInterval: 0.01)         // GitHub's Mac may take several times as long
    }
}
talking.qualityOfService = .userInteractive
talking.start()
check(until { pc.network > 50 }, "link: sound arrives over the network")
pc.plug(answers: false)
check(until { pc.asked > 0 }, "link: the PC is let in over the cable and asked to start")
let steady = pc.network, sentBefore = Int(link.counts.sent)
Thread.sleep(forTimeInterval: 1.5)
let arrived = pc.network - steady, sentNow = Int(link.counts.sent) - sentBefore       // a new start would count from 0 again
check(sentNow > 10 && abs(arrived - sentNow) <= 5 && pc.cable == 0 && news.all.isEmpty, "link: without an answer there the sound stays on the network (sent \(sentNow), arrived \(arrived), cable \(pc.cable), \(news.all))")
pc.answersCable = true
check(until { pc.cable > 50 } && news.all == ["cable"], "link: with an answer it changes to the cable")
let left = pc.network
Thread.sleep(forTimeInterval: 1)
check(pc.network == left && pc.lost == 0, "link: nothing goes over the network any more, no packet of the cable is missing (\(pc.lost))")
check(pc.longest < 0.5, "link: no gap at the change (\(Int(pc.longest * 1000)) ms)")
pc.unplug()
check(until { pc.network > left + 50 } && news.all == ["cable", "network"], "link: unplugged, it goes back to the network")
pc.plug(answers: true)
let earlier = pc.cable
check(until { pc.cable > earlier + 50 }, "link: plugged in again, it uses the cable again")
let networkBefore = pc.network, stuckSince = Date()
pc.stuck = true
check(until { pc.network > networkBefore } && Date().timeIntervalSince(stuckSince) < 1.9, "link: nothing arrives over the cable, so it goes back to the network soon (\(Int(Date().timeIntervalSince(stuckSince) * 1000)) ms)")
let cableBefore = pc.cable
pc.stuck = false
check(until { pc.cable > cableBefore + 50 }, "link: and to the cable as soon as it works again")
pc.goodbye = false
going = false
link.stop { for _ in 0..<3 { link.send(position: 0, age: 0, state: Wire.stopped, battery: 80, samples: UnsafeBufferPointer(start: nil, count: 0)) } }
check(until { pc.goodbye }, "link: Stop is told over the cable")
Thread.sleep(forTimeInterval: 0.5)
pc.plug(answers: true)
Thread.sleep(forTimeInterval: 0.5)
check(!pc.open, "link: the port for the cable is closed after Stop")

print(failed == 0 ? "All checks passed." : "\(failed) checks failed.")
exit(failed == 0 ? 0 : 1)
