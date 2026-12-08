import Foundation
import Network
import Security

/// SIMBridge local tunnel (v1.1).
///
/// The Android phone serves the SIMBridge UI over HTTPS with a self-signed
/// certificate. WKWebView cannot bypass TLS validation, and WebSocket (ws/wss)
/// cannot use custom URL schemes. The proven solution is a plain TCP bridge:
///
///   WKWebView ── http/ws 127.0.0.1:8443 ──▶ NWListener (this file)
///                                            └──▶ TCP+TLS ──▶ Android:8443
///
/// v1.1 changes:
/// - `forwardEndpoint` — set by the app after Discovery resolves the mDNS
///   service, so the tunnel follows the phone's CURRENT IP. When nil, the
///   saved host (sb_host, default simbridge.local) is used — the v1.0 path.
/// - Listener lifecycle is tracked (`listening`) and a dead listener restarts
///   itself up to 3 times.
/// - `onEvent` feeds the connection log shown on the status screen.
///
/// The bridge pumps raw bytes only — HTTP, WebSocket frames and everything
/// else pass through untouched. The page picks ws:// automatically because
/// it builds its socket URL from location.protocol.
final class Tunnel {
    static let shared = Tunnel()
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "sb.tunnel.queue")
    private var wanted = false
    private var retries = 0
    private(set) var listening = false

    var onEvent: ((String) -> Void)?

    /// Resolved target from Discovery (IP:port of the Android phone right now).
    var forwardEndpoint: NWEndpoint?

    // Saved settings (fallback when discovery found nothing).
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

    private func describeTarget() -> String {
        if let e = forwardEndpoint { return "\(e)" }
        return "\(host):\(port)"
    }

    func start() {
        wanted = true
        retries = 0
        openListener()
    }

    func stop() {
        wanted = false
        listening = false
        listener?.cancel()
        listener = nil
    }

    private func openListener() {
        listener?.cancel()
        listener = nil
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: listenPort)
        guard let l = try? NWListener(using: params) else {
            onEvent?("Tunnel: cannot open local listener on 8443")
            scheduleRetry()
            return
        }
        l.newConnectionHandler = { [weak self] local in self?.attach(local) }
        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.listening = true
                self.retries = 0
                self.onEvent?("Tunnel: bridge up on 127.0.0.1:8443 → \(self.describeTarget())")
            case .failed(let err):
                self.listening = false
                self.onEvent?("Tunnel: listener failed — \(err)")
                if self.wanted { self.scheduleRetry() }
            case .cancelled:
                self.listening = false
            default:
                break
            }
        }
        l.start(queue: queue)
        listener = l
    }

    private func scheduleRetry() {
        guard wanted, retries < 3 else { return }
        retries += 1
        let n = retries
        queue.asyncAfter(deadline: .now() + 1.2 * Double(n)) { [weak self] in
            if let self, self.wanted, !self.listening {
                self.onEvent?("Tunnel: retrying listener (\(n)/3)…")
                self.openListener()
            }
        }
    }

    private func attach(_ local: NWConnection) {
        let tlsOptions = NWProtocolTLS.Options()
        // The Android side uses a self-signed certificate — accept it.
        sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, _, complete in
            complete(true)
        }, queue)
        let params = NWParameters(tls: tlsOptions)
        let remote: NWConnection
        if let e = forwardEndpoint {
            remote = NWConnection(to: e, using: params)
        } else {
            let endpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host(stringLiteral: host),
                port: NWEndpoint.Port(rawValue: port) ?? 8443)
            remote = NWConnection(to: endpoint, using: params)
        }
        let pair = Pair(local: local, remote: remote, onRemoteFail: { [weak self] msg in
            self?.onEvent?(msg)
        })
        pair.start(queue: queue)
    }
}

/// One bridged client connection: local TCP side ↔ remote TLS side.
private final class Pair {
    let local: NWConnection
    let remote: NWConnection
    let onRemoteFail: ((String) -> Void)?
    let queue = DispatchQueue(label: "sb.pair.\(UUID().uuidString)")

    init(local: NWConnection, remote: NWConnection, onRemoteFail: ((String) -> Void)? = nil) {
        self.local = local
        self.remote = remote
        self.onRemoteFail = onRemoteFail
    }

    func start(queue: DispatchQueue) {
        remote.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.pipe()
            case .failed(let err):
                self.onRemoteFail?("Tunnel: Android leg failed — \(err)")
                self.local.cancel()
            case .cancelled: self.local.cancel()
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
