import Foundation
import Network
import Security

/// SIMBridge auto-discovery (v1.1 — twinimy-style "no IP ever typed").
///
/// The Android SIMBridge app answers mDNS queries on the hotspot / Wi-Fi:
///   simbridge._https._tcp.local  SRV/TXT → port 8443, host simbridge.local
/// (see the Android side MDns.kt — a hand-built responder answering
/// _services._dns-sd._udp.local meta-queries and _https/_http PTR records).
///
/// This class browses _https._tcp with NWBrowser, picks the "simbridge"
/// instance, resolves it with a throwaway TLS probe (self-signed accepted)
/// and reports the concrete IP:port back to the app, which hands it to the
/// Tunnel. If nothing is found before the timeout, the app falls back to the
/// saved host (simbridge.local or a manual IP) — exactly the behaviour that
/// already worked in v1.0.
///
/// NOTE: iOS 14+ requires NSBonjourServices in Info.plist for browsing to
/// return anything — "_https._tcp" and "_http._tcp" are declared in
/// project.yml.
final class Discovery {
    static let shared = Discovery()
    private var browser: NWBrowser?
    private var probe: NWConnection?
    private var timeoutItem: DispatchWorkItem?
    private let queue = DispatchQueue(label: "sb.discovery.queue")
    private var resolved = false

    var onEvent: ((String) -> Void)?
    var onResolved: ((String, UInt16) -> Void)?   // host (IP string), port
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
        timeoutItem?.cancel()
        timeoutItem = nil
    }

    private func resolve(_ endpoint: NWEndpoint) {
        guard !resolved else { return }
        let tls = NWProtocolTLS.Options()
        // The Android side uses a self-signed certificate — accept it (same as Tunnel).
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
                var hostStr = ""
                var portNum: UInt16 = 8443
                if let path = p.currentPath, case let .hostPort(h, pt) = path.remoteEndpoint {
                    var hs = "\(h)"
                    // NWEndpoint prints a scoped address ("10.0.0.5%en0"). The
                    // scope suffix must be stripped — Host(stringLiteral:) would
                    // treat the whole string as a DNS NAME and the tunnel's
                    // remote leg would never connect.
                    if let idx = hs.firstIndex(of: "%") { hs = String(hs[..<idx]) }
                    hostStr = hs
                    portNum = pt.rawValue
                }
                p.cancel()
                self.probe = nil
                if hostStr.isEmpty {
                    hostStr = "simbridge.local"
                }
                self.onEvent?("mDNS: resolved \(hostStr):\(portNum)")
                self.onResolved?(hostStr, portNum)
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
    /// POSIX "Operation not permitted" (raw 1). Surfaced to the UI so the
    /// checklist card appears.
    private func suspect(_ err: Error) {
        let s = "\(err)"
        if s.contains("POSIXErrorCode") && (s.contains("raw: 1") || s.contains("Operation not permitted")) {
            onPermissionSuspect?()
        }
    }
}
