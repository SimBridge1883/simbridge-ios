import Foundation
import Network
import Security

/// SIMBridge local tunnel (v1.3 — endpoint-identity dialing).
///
///   WKWebView ── http/ws 127.0.0.1:8443 ──▶ NWListener (this file)
///                                            └──▶ TCP+TLS ──▶ Android:8443
///
/// The remote leg dials the endpoint the mDNS probe PROVED reachable:
///   1. scoped hostPort captured from the probe's currentPath (keeps "%en0")
///   2. the bonjour .service endpoint itself
///   3. saved host (simbridge.local / manual IP) — legacy fallback
/// Candidates are tried in order per WebView connection; every step is logged.
/// The outgoing leg is also pinned to the interface the probe used, so an
/// active VPN (LocalDevVPN utun) cannot swallow LAN traffic.
final class Tunnel {
    static let shared = Tunnel()
    private var listener: NWListener?
    private var pairs: [Pair] = []
    private let queue = DispatchQueue(label: "sb.tunnel.queue")
    private var wanted = false
    private var retries = 0
    private(set) var listening = false

    var onEvent: ((String) -> Void)?

    /// Typed endpoint captured from the successful mDNS probe (scoped).
    var forwardEndpoint: NWEndpoint?
    /// The bonjour .service endpoint itself (what the probe dialed).
    var forwardServiceEndpoint: NWEndpoint?
    /// Interface type the probe used (pinned onto the remote leg).
    var forwardInterfaceType: NWInterface.InterfaceType?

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
        if let s = forwardServiceEndpoint { return "\(s)" }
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
        sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, _, complete in
            complete(true)
        }, queue)
        let params = NWParameters(tls: tlsOptions)
        if let t = forwardInterfaceType {
            params.requiredInterfaceType = t
        }

        var candidates: [NWEndpoint] = []
        if let e = forwardEndpoint { candidates.append(e) }
        if let s = forwardServiceEndpoint, !candidates.contains(s) { candidates.append(s) }
        if candidates.isEmpty {
            candidates.append(NWEndpoint.hostPort(
                host: NWEndpoint.Host(stringLiteral: host),
                port: NWEndpoint.Port(rawValue: port) ?? 8443))
        }

        // KEEP the pair alive. NWConnection does NOT retain its owner and the
        // handlers capture self weakly, so a stack-local Pair is deallocated
        // the moment this function returns — the remote leg then dies without
        // ever firing .ready/.failed and the WebView times out (field log
        // Dec 9: "dialing…" then eternal silence). Retain here, drop on finish.
        let pair = Pair(local: local, candidates: candidates, params: params,
                        onEvent: { [weak self] msg in self?.onEvent?(msg) },
                        onDone: { [weak self] p in self?.pairs.removeAll { $0 === p } })
        pairs.append(pair)
        pair.start(queue: queue)
    }
}

/// One bridged client connection: local TCP side ↔ remote TLS side, with
/// sequential dial candidates (scoped endpoint → service endpoint → saved host).
private final class Pair {
    let local: NWConnection
    let params: NWParameters
    var candidates: [NWEndpoint]
    let onRemoteEvent: ((String) -> Void)?
    let onDone: ((Pair) -> Void)?
    let queue = DispatchQueue(label: "sb.pair.\(UUID().uuidString)")
    private var remote: NWConnection?
    private var remoteReady = false

    init(local: NWConnection, candidates: [NWEndpoint], params: NWParameters,
         onEvent: ((String) -> Void)?, onDone: ((Pair) -> Void)?) {
        self.local = local
        self.candidates = candidates
        self.params = params
        self.onRemoteEvent = onEvent
        self.onDone = onDone
    }

    func start(queue: DispatchQueue) {
        local.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .cancelled = state { self.remote?.cancel(); self.finish() }
            if case .failed = state { self.remote?.cancel(); self.finish() }
        }
        local.start(queue: queue)
        dialNext()
    }

    /// Break the handler cycles and let Tunnel drop us.
    private func finish() {
        remote?.stateUpdateHandler = nil
        local.stateUpdateHandler = nil
        onDone?(self)
    }

    private func dialNext() {
        guard !candidates.isEmpty else {
            onRemoteEvent?("Tunnel: Android unreachable on every known endpoint")
            local.cancel()
            return
        }
        let endpoint = candidates.removeFirst()
        onRemoteEvent?("Tunnel: dialing \(endpoint)")
        let r = NWConnection(to: endpoint, using: params)
        remote = r
        remoteReady = false
        r.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.remoteReady = true
                self.onRemoteEvent?("Tunnel: Android leg connected (TLS up)")
                self.pipe()
            case .failed(let err):
                self.onRemoteEvent?("Tunnel: Android leg failed on this target — \(err)")
                self.dialNext()
            case .cancelled:
                if !self.remoteReady {
                    self.onRemoteEvent?("Tunnel: Android leg timed out on this target")
                    self.dialNext()
                }
            case .waiting(let err):
                self.onRemoteEvent?("Tunnel: Android leg waiting (\(err)) — will try next target if it fails")
            default:
                break
            }
        }
        // Per-candidate guard: a silent/unresponsive Android must not hang the
        // page for 60 s. If TLS is not up within 10 s, cancel → the .cancelled
        // branch above advances to the next candidate.
        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak r] in
            guard let self, let r else { return }
            if self.remote === r && !self.remoteReady { r.cancel() }
        }
        r.start(queue: queue)
    }

    private func pipe() {
        guard let r = remote else { return }
        pump(local, into: r)
        pump(r, into: local)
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
