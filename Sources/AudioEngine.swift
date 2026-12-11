import Foundation
import WebKit
import UIKit
import AVFoundation

/// ControlBridge + AudioEngine (v2.1) — ONE hidden WKWebView owns ONE WebKit
/// WebSocket that carries BOTH the control JSON and the call audio.
///
/// FIELD LAW (Dec 11 device log): URLSessionWebSocketTask does not answer the
/// hub's protocol-level PINGs → the hub evicts the native socket every ~30 s
/// and every call.ring/dial event inside a drop window is lost (no CallKit
/// notification, no ring, dial spam). The WebKit socket answered the same
/// pings for HOURS in the v1.x field app — so it is the transport again,
/// with Bridge.swift as the pure state machine on top of it.
final class AudioEngine: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    static let shared = AudioEngine()

    private var webView: WKWebView?
    private var pageReady = false
    private var pendingJSON: [[String: Any]] = []   // flushed once the page is up
    let log = ConnectionLog.shared

    // MARK: - lifecycle

    /// Create (once) + connect the control socket. Idempotent; safe to call
    /// from pipeline-ready and from answer paths.
    func ensureControl() {
        DispatchQueue.main.async { [weak self] in self?._ensure() }
    }

    /// Back-compat alias — priming IS ensuring now.
    func prime() { ensureControl() }

    private func _ensure() {
        if webView != nil {
            runJS("if (window.sb) sb.ensure();")
            return
        }
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        let prefs = WKWebpagePreferences()
        prefs.allowsContentJavaScript = true
        cfg.defaultWebpagePreferences = prefs
        cfg.websiteDataStore = .nonPersistent()
        cfg.userContentController.add(self, name: "sbAudioReady")
        cfg.userContentController.add(self, name: "sbJson")

        guard let htmlURL = Bundle.main.url(forResource: "AudioEngine", withExtension: "html") else {
            log.add("AUDIO: AudioEngine.html missing from the bundle!")
            return
        }
        // VISIBILITY LAW (field Dec 11: the 1×1 alpha-0.01 WebView died every
        // ~30 s — iOS throttles a WebView it considers invisible, it stopped
        // answering the hub's pings, the hub evicted it and every call.ring in
        // a drop window was LOST). The page must be FULL-SCREEN and count as
        // visible — but UNDER the native UI so the user never sees it. An
        // occluded-but-hierarchically-visible WebView stays alive (same class
        // of view the v1.x app kept alive for hours).
        guard let root = AppDelegate.shared?.window?.rootViewController?.view else {
            log.add("AUDIO: no root view yet — control bridge deferred")
            return
        }
        let wv = WKWebView(frame: root.bounds, configuration: cfg)
        wv.navigationDelegate = self
        wv.scrollView.isScrollEnabled = false
        wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // interaction ENABLED — WebKit treats an interaction-disabled WebView as a
        // candidate for suspension; the SwiftUI layer above intercepts every touch
        // anyway, so nothing on the hidden page is ever tapped by accident.
        wv.isUserInteractionEnabled = true
        root.insertSubview(wv, at: 0)   // bottom of the stack — behind ALL native UI
        webView = wv
        wv.loadFileURL(htmlURL, allowingReadAccessTo: htmlURL.deletingLastPathComponent())
        log.add("AUDIO: control bridge loading (hidden WebView)")
    }

    /// Full teardown (Forget phone / pipeline restart).
    func shutdown() {
        runJS("if (window.sb) sb.hardStop();")
        pendingJSON.removeAll()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageReady = true
        runJS("if (window.sb) sb.setToken('\(Bridge.shared.token)'); if (window.sb) sb.ensure();")
        log.add("AUDIO: control bridge loaded")
        if !pendingJSON.isEmpty {
            let batch = pendingJSON
            pendingJSON.removeAll()
            for obj in batch { _sendJSON(obj) }
        }
    }

    // MARK: - native → page

    /// Queue-then-send: commands issued before the page finished loading are
    /// flushed in order at didFinish (nothing is lost during the ~0.3 s boot).
    func sendJSON(_ obj: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.pageReady { self._sendJSON(obj) }
            else { self.pendingJSON.append(obj) }
        }
    }

    private func _sendJSON(_ obj: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8),
              let lit = String(data: try! JSONSerialization.data(withJSONObject: [text]), encoding: .utf8)
        else { log.add("AUDIO: invalid JSON dropped"); return }
        // lit is a JS array literal ["<json text>"] — safe string injection.
        runJS("if (window.sb) sb.sendJson(\(lit)[0]);")
    }

    // MARK: - call-audio controls (unchanged phase-1 hybrid contract)

    func start() {
        _ensure()
        runJS("if (window.sb) sb.setToken('\(Bridge.shared.token)'); if (window.sb) sb.start();")
    }

    func stop() {
        runJS("if (window.sb) sb.stop();")
    }

    func setMuted(_ muted: Bool) {
        runJS("if (window.sb) sb.setMuted(\(muted ? "true" : "false"));")
    }

    func setSpeaker(_ on: Bool) {
        runJS("if (window.sb) sb.setSpeaker(\(on ? "true" : "false"));")
        let session = AVAudioSession.sharedInstance()
        try? session.overrideOutputAudioPort(on ? .speaker : .none)
    }

    // MARK: - page → native

    private func runJS(_ js: String) {
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = (message.body as? String) ?? ""
        switch message.name {
        case "sbJson":
            Bridge.shared.ingest(body)                 // hub JSON → state machine
        case "sbAudioReady":
            switch body {
            case "ws-open":
                log.add("WS: WebKit leg open (control + audio)")
                Bridge.shared.transportUp()
            case "ws-closed":
                log.add("WS: WebKit leg closed — reconnecting in the page")
                Bridge.shared.transportDown()
            case "capture":
                log.add("AUDIO: mic capture live")
            default:
                break
            }
        default:
            break
        }
    }

    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor initiatedByFrame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.grant)
    }
}
