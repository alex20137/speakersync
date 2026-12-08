import Foundation
import Network
import Darwin

/// Advertises the Mac over Bonjour (and fixed port fallback) so the iPhone remote can find it on the local network.
final class RemoteServer {
    static let defaultPort: UInt16 = 52525

    private var listener: NWListener?
    private(set) var clients: [LineConnection<ClientMessage>] = []
    private(set) var listeningPort: UInt16 = 0
    var onMessage: ((ClientMessage, LineConnection<ClientMessage>) -> Void)?
    var onClientsChanged: (() -> Void)?
    var onReady: ((LineConnection<ClientMessage>) -> Void)?
    var onListeningPortChanged: ((UInt16) -> Void)?

    func start() {
        listener?.cancel()
        do {
            let params = NWParameters.tcp
            params.includePeerToPeer = true
            let l: NWListener
            if let port = NWEndpoint.Port(rawValue: Self.defaultPort),
               let bound = try? NWListener(using: params, on: port) {
                l = bound
            } else {
                l = try NWListener(using: params)
            }
            l.service = NWListener.Service(name: Host.current().localizedName ?? "Mac", type: ServiceInfo.bonjourType)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self] state in
                guard let self, self.listener === l else { return }
                switch state {
                case .ready:
                    if let p = l.port?.rawValue {
                        self.listeningPort = p
                        self.onListeningPortChanged?(p)
                    }
                case .failed(let error):
                    print("SpeakerSync: listener failed: \(error), retrying")
                    self.listener?.cancel()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.start() }
                default:
                    break
                }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            print("SpeakerSync: couldn't start listener: \(error)")
        }
    }

    static func localIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            let flags = Int32(interface.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = socklen_t(addr.pointee.sa_len)
            guard getnameinfo(addr, len, &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: hostname)
            let name = String(cString: interface.ifa_name)
            if name == "en0" { return ip }
            if name.hasPrefix("en"), fallback == nil { fallback = ip }
        }
        return fallback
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
