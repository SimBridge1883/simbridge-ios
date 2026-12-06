import Foundation
import Network
import Security

final class Tunnel {
    static let shared = Tunnel()
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "sb.tunnel.queue")

    var host: String {
        get { UserDefaults.standard.string(forKey: "sb_host") ?? "simbridge.local" }
        set { UserDefaults.standard.set(newValue, forKey: "sb_host") }
    }
    var port: UInt16 {
        let v = UserDefaults.standard.integer(forKey: "sb_port")
        return v <= 0 ? 8443 : UInt16(v)
    }

    private var listenPort: NWEndpoint.Port {
        NWEndpoint.Port(rawValue: port) ?? .any
    }

    func start() {
        stop()
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: listenPort)
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] local in self?.attach(local) }
        l.start(queue: queue)
        listener = l
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func attach(_ local: NWConnection) {
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, _, complete in
            complete(true)
        }, queue)
        let params = NWParameters(tls: tlsOptions)
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(stringLiteral: host), port: listenPort)
        let remote = NWConnection(to: endpoint, using: params)
        let pair = Pair(local: local, remote: remote)
        pair.start(queue: queue)
    }
}

private final class Pair {
    let local: NWConnection
    let remote: NWConnection
    let queue = DispatchQueue(label: "sb.pair.\(UUID().uuidString)")

    init(local: NWConnection, remote: NWConnection) {
        self.local = local
        self.remote = remote
    }

    func start(queue: DispatchQueue) {
        remote.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.pipe()
            case .failed, .cancelled: self.local.cancel()
            default: break
            }
        }
        local.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state { self?.remote.cancel() }
            if case .failed = state { self?.remote.cancel() }
        }
        local.start(queue: queue)
        remote.start(queue: queue)
    }

    private func pipe() {
        pump(local, into: remote)
        pump(remote, into: local)
    }

    private func pump(_ from: NWConnection, into to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, _ in
            guard let self else { return }
            if let data, !data.isEmpty {
                to.send(content: data, completion: .contentProcessed { _ in })
            }
            if isComplete {
                to.cancel()
                from.cancel()
                return
            }
            self.queue.async { self.pump(from, into: to) }
        }
    }
}
