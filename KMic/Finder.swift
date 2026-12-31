import Foundation
import Network

/// The PCs in this network that are showing a code for pairing right now.
@MainActor
final class Finder: ObservableObject {
    @Published private(set) var names: [String] = []
    @Published private(set) var notAllowed = false
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        if let demo = Model.demo {
            names = demo == "choose" ? ["GAMING-PC", "OFFICE-PC"] : ["GAMING-PC"]
            return
        }
        let parameters = NWParameters()
        parameters.prohibitedInterfaceTypes = [.cellular]
        let new = NWBrowser(for: .bonjour(type: Wire.offer, domain: "local."), using: parameters)
        new.browseResultsChangedHandler = { [weak self] results, _ in
            let found = Set(results.compactMap { result -> String? in
                if case .service(let name, _, _, _) = result.endpoint { return name }
                return nil
            }).sorted()
            MainActor.assumeIsolated {          // everything here runs on the main queue
                guard let self else { return }
                self.names = found
            }
        }
        new.stateUpdateHandler = { [weak self] state in
            var denied = false
            if case .waiting(.dns(let code)) = state { denied = code == -65570 }        // kDNSServiceErr_PolicyDenied
            MainActor.assumeIsolated {
                guard let self, self.notAllowed != denied else { return }
                self.notAllowed = denied
            }
        }
        new.start(queue: .main)
        browser = new
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }
}
