import Foundation
import Network

/// Advertises the Mac over Bonjour so the iPhone remote can find it on the local network.
final class RemoteServer {
    private var listener: NWListener?
    private(set) var clients: [LineConnection<ClientMessage>] = []
    var onMessage: ((ClientMessage, LineConnection<ClientMessage>) -> Void)?
    var onClientsChanged: (() -> Void)?
    var onReady: ((LineConnection<ClientMessage>) -> Void)?

    func start() {
        do {
            let params = NWParameters.tcp
            params.includePeerToPeer = true
            let l = try NWListener(using: params)
            l.service = NWListener.Service(name: Host.current().localizedName ?? "Mac", type: ServiceInfo.bonjourType)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state {
                    print("SpeakerSync: listener failed: \(error), retrying")
                    self?.listener?.cancel()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.start() }
                }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            print("SpeakerSync: couldn't start listener: \(error)")
        }
    }

    private func accept(_ c: NWConnection) {
        let lc = LineConnection<ClientMessage>(c)
        lc.onMessage = { [weak self, weak lc] m in
            guard let self, let lc else { return }
            self.onMessage?(m, lc)
        }
        lc.onStateChange = { [weak self, weak lc] state in
            guard let self, let lc else { return }
            switch state {
            case .ready:
                self.onReady?(lc)
            case .failed, .cancelled:
                self.clients.removeAll { $0 === lc }
                self.onClientsChanged?()
            default:
                break
            }
        }
        clients.append(lc)
        lc.start()
        onClientsChanged?()
    }

    func broadcast(_ m: ServerMessage) {
        for c in clients { c.send(m) }
    }
}
