import Foundation
import Network
import Security

/// SIMBridge local tunnel (v1 native shell).
///
/// The Android phone serves the SIMBridge UI over HTTPS with a self-signed
/// certificate. WKWebView cannot bypass TLS validation, and WebSocket (ws/wss)
/// cannot use custom URL schemes. The proven solution is a plain TCP bridge:
///
///   WKWebView ── http/ws 127.0.0.1:8443 ──▶ NWListener (this file)
///                                            └──▶ TCP+TLS ──▶ simbridge.local:8443
///
/// The bridge pumps raw bytes only — HTTP, WebSocket frames and everything
/// else pass through untouched. The page picks ws:// automatically because
/// it builds its socket URL from location.protocol.
final class Tunnel {
    static let shared = Tunnel()
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "sb.tunnel.queue")

    // Saved settings (set from the in-app pairing screen).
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
        // The Android side uses a self-signed certificate — accept it.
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

/// One bridged client connection: local TCP side ↔ remote TLS side.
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
