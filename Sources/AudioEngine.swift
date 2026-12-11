import Foundation
import WebKit
import UIKit
import AVFoundation

/// PHASE-1 HYBRID AUDIO (v2.0, user-decided "hybrid first — safest"):
/// every visible screen is native SwiftUI, but the CALL AUDIO still runs the
/// field-proven web engine — a 1×1 invisible WKWebView loading the BUNDLED
/// AudioEngine.html (no web server involved; it opens its own WS leg through
/// the same Tunnel). Phase 2 replaces this with a pure AVAudioEngine graph.
///
///   Native UI ──▶ Bridge WS (text JSON)          ──▶ Tunnel ──▶ Android
///   AudioEngine (hidden WKWebView) ──▶ its own WS (binary PCM16 @16 kHz) ──▶ Tunnel ──▶ Android
///
/// The engine is dumb on purpose: native commands drive it (prime / start /
/// stop / mute / speaker); it plays far-side frames and uploads mic frames.
final class AudioEngine: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    static let shared = AudioEngine()

    private var webView: WKWebView?
    private var ready = false          // html loaded + engine object exists
    private var active = false         // a call is live
    let log = ConnectionLog.shared

    /// Create + warm the WebView at RING time so accept-to-hear stays short
    /// (same pre-warm law as the web UI's initAudio at ring).
    func prime() {
        DispatchQueue.main.async { [weak self] in self?._prime() }
    }

    private func _prime() {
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

        guard let htmlURL = Bundle.main.url(forResource: "AudioEngine", withExtension: "html") else {
            log.add("AUDIO: AudioEngine.html missing from the bundle!")
            return
        }
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: cfg)
        wv.navigationDelegate = self
        wv.isOpaque = false
        wv.scrollView.isScrollEnabled = false
        wv.backgroundColor = .clear
        // Keep it INSIDE the hierarchy (a detached WebView can be fully
        // suspended by iOS) but invisible and untouchable.
        wv.isUserInteractionEnabled = false
        wv.alpha = 0.01
        if let root = AppDelegate.shared?.window?.rootViewController?.view {
            root.addSubview(wv)
        }
        webView = wv
        wv.loadFileURL(htmlURL, allowingReadAccessTo: htmlURL.deletingLastPathComponent())
        log.add("AUDIO: engine priming (hidden WebView)")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        runJS("if (window.sb) sb.setToken('\(Bridge.shared.token)');")
        ready = true
        log.add("AUDIO: engine loaded")
        if active { start() }
    }

    // MARK: - native commands → JS

    func start() {
        active = true
        _prime()
        runJS("if (window.sb) sb.setToken('\(Bridge.shared.token)'); if (window.sb) sb.start();")
    }

    func stop() {
        active = false
        runJS("if (window.sb) sb.stop();")
    }

    func setMuted(_ muted: Bool) {
        runJS("if (window.sb) sb.setMuted(\(muted ? "true" : "false"));")
    }

    func setSpeaker(_ on: Bool) {
        // Far-side gain boost inside the engine (the web UI's speaker toggle),
        // plus a best-effort output-route override for the WebAudio session.
        runJS("if (window.sb) sb.setSpeaker(\(on ? "true" : "false"));")
        let session = AVAudioSession.sharedInstance()
        try? session.overrideOutputAudioPort(on ? .speaker : .none)
    }

    // MARK: - JS plumbing

    private func runJS(_ js: String) {
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = (message.body as? String) ?? ""
        if message.name == "sbAudioReady" {
            if body.contains("capture") { log.add("AUDIO: mic capture live") }
            else { ready = true; log.add("AUDIO: engine announced ready") }
        }
    }

    /// Mic permission for the hidden engine is granted without a prompt wall —
    /// identical to the v1.4 page flow (the system prompt fires once).
    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor initiatedByFrame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.grant)
    }
}
