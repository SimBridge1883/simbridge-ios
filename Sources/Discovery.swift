import Foundation
import Network
import Security

/// SIMBridge auto-discovery (v1.3 — endpoint-identity, twinimy-style).
///
/// Browses the Android phone's mDNS service (simbridge._https._tcp), then
/// resolves it with a throwaway TLS probe (self-signed accepted). When the
/// probe reaches .ready we hand the app the EXACT endpoints that just worked:
///
///  - `scoped`     : the hostPort endpoint from the probe's currentPath —
///                   its address keeps the interface scope ("…%en0"), so the
///                   tunnel's remote leg routes on the right interface.
///  - `service`    : the bonjour .service endpoint itself (what the probe
///                   dialed). Kept as a fallback dial target.
///
/// v1.3 rule learned from twinimy + our field logs: NEVER reconstruct the
/// dial target from a string — reuse the endpoint identity that proved
/// reachable. (String reconstruction dropped the scope and/or produced an
/// unscoped IP that followed the routing table into the VPN and died.)
final class Discovery {
    static let shared = Discovery()
    private var browser: NWBrowser?
    private var probe: NWConnection?
    private var probeEndpoint: NWEndpoint?
    private var timeoutItem: DispatchWorkItem?
    private let queue = DispatchQueue(label: "sb.discovery.queue")
    private var resolved = false

    var onEvent: ((String) -> Void)?
    var onResolved: ((NWEndpoint, NWEndpoint, NWInterface.InterfaceType?) -> Void)?
    var onTimeout: (() -> Void)?
    var onPermissionSuspect: (() -> Void)?

    func start() {
        stop()
        resolved = false
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjour(type: "_https._tcp", domain: "local"), using: params)
        browser = b
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            if self.resolved { return }
            for r in results {
                if case let .service(name, _, _, _) = r.endpoint {
                    if name.lowercased().hasPrefix("simbridge") {
                        self.onEvent?("mDNS: found '\(name)' — resolving…")
                        self.resolve(r.endpoint)
                        return
                    }
                }
            }
        }
        b.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .failed(let err) = state {
                self.onEvent?("mDNS: browser failed — \(err)")
                self.suspect(err)
            }
        }
        b.start(queue: queue)

        let t = DispatchWorkItem { [weak self] in
            guard let self, !self.resolved else { return }
            self.onEvent?("mDNS: nothing found in 10 s")
            self.onTimeout?()
        }
        timeoutItem = t
        queue.asyncAfter(deadline: .now() + 10, execute: t)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        probe?.cancel()
        probe = nil
        probeEndpoint = nil
        timeoutItem?.cancel()
        timeoutItem = nil
    }

    private func resolve(_ endpoint: NWEndpoint) {
        guard !resolved else { return }
        probeEndpoint = endpoint
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in
            complete(true)
        }, queue)
        let params = NWParameters(tls: tls)
        let p = NWConnection(to: endpoint, using: params)
        probe = p
        p.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.resolved = true
                var scoped: NWEndpoint?
                var iface: NWInterface.InterfaceType?
                if let path = p.currentPath {
                    if case .hostPort = path.remoteEndpoint {
                        scoped = path.remoteEndpoint
                    }
                    iface = path.availableInterfaces.first?.type
                }
                let service = self.probeEndpoint ?? endpoint
                p.cancel()
                self.probe = nil
                if let s = scoped {
                    self.onEvent?("mDNS: resolved \(s) — endpoint captured")
                    self.onResolved?(s, service, iface)
                } else {
                    self.onEvent?("mDNS: resolved via service endpoint")
                    self.onResolved?(service, service, iface)
                }
            case .failed(let err):
                self.onEvent?("mDNS: resolve failed — \(err)")
                p.cancel()
                self.probe = nil
            default:
                break
            }
        }
        p.start(queue: queue)
    }

    /// Heuristic: iOS denies Local Network permission → sockets fail with
    /// POSIX "Operation not permitted" (raw 1).
    private func suspect(_ err: Error) {
        let s = "\(err)"
        if s.contains("POSIXErrorCode") && (s.contains("raw: 1") || s.contains("Operation not permitted")) {
            onPermissionSuspect?()
        }
    }
}
