import Foundation

/// Where to look for the PC, one request after the other. Usually it is where it was. After a change of address it is found
/// by the name it announces on the local network, and after a change of port by trying the others.
/// The longer the PC is away, the less often this asks.
struct Search {
    enum Place: Equatable { case usual, name, port(UInt16) }

    private(set) var tries = 0

    mutating func next(usual: UInt16) -> (place: Place, wait: Double) {
        let others = Wire.ports.filter { $0 != usual }
        defer { tries += 1 }
        switch tries {
        case 0..<3, 6..<8: return (.usual, 0.5)
        case 3..<6: return (.name, 0.5)
        case 8: return (.port(others[0]), 0.5)
        default:
            let turn = tries - 9, wait = turn < 30 ? 2.0 : 3.0
            switch turn % 4 {
            case 0: return (.usual, wait)
            case 1, 2: return (.name, wait)         // finding a name takes a moment
            default: return (.port(others[(turn / 4 + 1) % others.count]), wait)
            }
        }
    }
}
