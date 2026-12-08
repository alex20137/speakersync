import Foundation
import Network

/// Newline-delimited JSON over a TCP NWConnection. All callbacks arrive on the main queue.
final class LineConnection<Incoming: Decodable> {
    let connection: NWConnection
    var onMessage: ((Incoming) -> Void)?
    var onStateChange: ((NWConnection.State) -> Void)?
    var peerName: String = "iPhone"
    private var buffer = Data()

    private static var maxBufferBytes: Int { 8 * 1024 * 1024 }

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            self?.onStateChange?(state)
        }
        connection.start(queue: .main)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                if self.buffer.count + data.count > Self.maxBufferBytes {
                    print("SpeakerSync: incoming JSON buffer exceeded \(Self.maxBufferBytes) bytes, closing")
                    self.buffer.removeAll(keepingCapacity: false)
                    self.connection.cancel()
                    return
                }
                self.buffer.append(data)
                self.drain()
            }
            if isComplete || error != nil {
                self.connection.cancel()
                return
            }
            self.receive()
        }
    }

    private func drain() {
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<nl])
            buffer.removeSubrange(buffer.startIndex...nl)
            guard !line.isEmpty else { continue }
            do {
                let msg = try JSONDecoder().decode(Incoming.self, from: line)
                onMessage?(msg)
            } catch {
                print("SpeakerSync: failed to decode message: \(error)")
            }
        }
    }

    func send<Outgoing: Encodable>(_ message: Outgoing) {
        guard var data = try? JSONEncoder().encode(message) else { return }
        data.append(0x0A)
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func cancel() {
        connection.cancel()
    }
}
