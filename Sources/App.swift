import UIKit
import WebKit
import AVFoundation

/// SIMBridge native iOS shell (v1).
///
/// - Full-screen WKWebView loading the SAME SIMBridge UI that runs on the
///   Android phone, reached through the local TCP tunnel (Tunnel.swift) so
///   the self-signed HTTPS certificate is never a problem.
/// - Background audio keepalive: a silent looping player keeps the process
///   (and therefore the WebSocket to the Android phone) alive for hours,
///   which is how the iPhone hears about incoming calls without APNs.
/// - CallKit bridge (CallCenter.swift): the injected script reports the
///   page's ring/answer/decline/disarm events, and CallKit shows the real
///   native call card with a loud ringtone and native Answer/Decline.
@main final class AppDelegate: UIResponder, UIApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    var window: UIWindow?
    static weak var shared: AppDelegate?

    private var webView: WKWebView?
    private var keepalivePlayer: AVAudioPlayer?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        AppDelegate.shared = self

        CallCenter.shared.onAnswer = { [weak self] in
            self?.runJS("if (typeof doAnswer === 'function') { doAnswer(); }")
        }
        CallCenter.shared.onDecline = { [weak self] in
            self?.runJS("if (typeof decline === 'function') { decline(); }")
        }

        let w = UIWindow(frame: UIScreen.main.bounds)
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        let prefs = WKWebpagePreferences()
        prefs.allowsContentJavaScript = true
        cfg.defaultWebpagePreferences = prefs
        cfg.websiteDataStore = .default()
        cfg.userContentController.addUserScript(
            WKUserScript(source: Self.injectedJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        cfg.userContentController.add(self, name: "sbRing")
        cfg.userContentController.add(self, name: "sbAnswer")
        cfg.userContentController.add(self, name: "sbDecline")
        cfg.userContentController.add(self, name: "sbDisarmAfter")

        let wv = WKWebView(frame: w.bounds, configuration: cfg)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        wv.backgroundColor = .black
        wv.isOpaque = false

        let root = RootViewController()
        root.view.backgroundColor = .black
        root.view.addSubview(wv)
        w.rootViewController = root
        self.webView = wv
        self.window = w
        w.makeKeyAndVisible()

        startKeepalive()
        if (UserDefaults.standard.string(forKey: "sb_token") ?? "").isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.showSettings(firstRun: true) }
        } else {
            start()
        }
        NotificationCenter.default.addObserver(forName: Notification.Name("sb.settings"), object: nil, queue: .main) { [weak self] _ in
            self?.showSettings(firstRun: false)
        }
        return true
    }

    // MARK: - Loading

    func start() {
        Tunnel.shared.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.reload() }
    }

    func reload() {
        guard let wv = webView else { return }
        let t = (UserDefaults.standard.string(forKey: "sb_token") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let urlString = t.isEmpty ? "http://127.0.0.1:8443/" : "http://127.0.0.1:8443/?t=\(t)"
        if let url = URL(string: urlString) {
            wv.load(URLRequest(url: url))
        }
    }

    // MARK: - Pairing / settings UI

    private func showSettings(firstRun: Bool) {
        guard let root = window?.rootViewController else { return }
        let alert = UIAlertController(
            title: firstRun ? "Welcome to SIMBridge" : "SIMBridge connection",
            message: "Paste the address from the QR code (or just the token).\nExample: https://simbridge.local:8443/?t=ABC123",
            preferredStyle: .alert)
        alert.addTextField { tf in
            tf.placeholder = "https://simbridge.local:8443/?t=…  or token"
            tf.text = UserDefaults.standard.string(forKey: "sb_token")
            tf.autocorrectionType = .no
            tf.autocapitalizationType = .none
        }
        alert.addTextField { tf in
            tf.placeholder = "Host (leave empty for simbridge.local)"
            tf.text = UserDefaults.standard.string(forKey: "sb_host_saved")
            tf.autocorrectionType = .no
            tf.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: "Save & Connect", style: .default) { [weak self] _ in
            let full = (alert.textFields?[0].text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let hostField = (alert.textFields?[1].text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            // Extract the token: ?t=VALUE → VALUE, otherwise the whole string is the token.
            var token = full
            if let r = full.range(of: "[?&]t=([^&\\s]+)", options: .regularExpression) {
                let m = full[r].replacingOccurrences(of: "[?&]t=", with: "", options: .regularExpression)
                token = m
            }
            if token.contains("t=") {
                token = ""
            }
            let defaults = UserDefaults.standard
            if !hostField.isEmpty {
                defaults.set(hostField.lowercased(), forKey: "sb_host")
                defaults.set(hostField.lowercased(), forKey: "sb_host_saved")
            }
            if !token.isEmpty {
                defaults.set(token, forKey: "sb_token")
            }
            CallCenter.shared.endNativeIfAny()
            self?.start()
        })
        if !firstRun {
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        }
        root.present(alert, animated: true)
    }

    // MARK: - Background keepalive (no APNs — audio-mode keeps sockets alive)

    private func startKeepalive() {
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playback, options: [.mixWithOthers])
            try s.setActive(true)
            if let url = Bundle.main.url(forResource: "keepalive", withExtension: "wav"),
               let p = try? AVAudioPlayer(contentsOf: url) {
                p.numberOfLoops = -1
                p.volume = 0.01
                p.prepareToPlay()
                p.play()
                keepalivePlayer = p
            }
        } catch { }
    }

    // MARK: - JS bridge helpers

    private func runJS(_ js: String) {
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    /// Ask the page for its live call phase, then hand it to CallCenter.
    private func withPagePhase(_ cb: @escaping (String) -> Void) {
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(
                "(function(){ try { return (typeof call!=='undefined'&&call)?(call.phase||''):''; } catch(e){ return ''; } })()") { r, _ in
                cb((r as? String) ?? "")
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = (message.body as? String) ?? "{}"
        switch message.name {
        case "sbRing":
            CallCenter.shared.pageRing(snapshot: body)
        case "sbAnswer":
            CallCenter.shared.pageAnswer(snapshot: body)
            // The answer may be in flight for a moment — poll until the page
            // goes active so the native card connects instead of staying incoming.
            pollUntilActive()
        case "sbDecline":
            CallCenter.shared.pageDecline(snapshot: body)
        case "sbDisarmAfter":
            withPagePhase { CallCenter.shared.pageDisarmAfter(phase: $0) }
        default: break
        }
    }

    private func pollUntilActive() {
        var tries = 0
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
            tries += 1
            if tries > 8 { t.invalidate(); return }
            self?.withPagePhase { phase in
                if phase == "active" { CallCenter.shared.markConnectedPublic(); t.invalidate() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    // MARK: - WKNavigationDelegate / WKUIDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { }

    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor initiatedByFrame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        decisionHandler(.grant)
    }

    // MARK: - Injected script

    private static let injectedJS = """
    (function(){
      if (window.__sbNative) return; window.__sbNative = true;
      function snap(){ try { return JSON.stringify({ phase: (typeof call!=='undefined'&&call)?(call.phase||''):'', name: (typeof call!=='undefined'&&call&&call.name)||'', number: (typeof call!=='undefined'&&call&&call.number)||'' }); } catch(e){ return '{}'; } }
      function post(n,p){ try { window.webkit.messageHandlers[n].postMessage(p); } catch(e){} }
      if (typeof window.armRing === 'function') { var oa = window.armRing; window.armRing = function(){ post('sbRing', snap()); return oa.apply(this, arguments); }; }
      if (typeof window.doAnswer === 'function') { var od = window.doAnswer; window.doAnswer = function(){ post('sbAnswer', snap()); return od.apply(this, arguments); }; }
      if (typeof window.decline === 'function') { var oc = window.decline; window.decline = function(){ post('sbDecline', snap()); return oc.apply(this, arguments); }; }
      if (typeof window.disarmRing === 'function') { var ou = window.disarmRing; window.disarmRing = function(){ var r = ou.apply(this, arguments); setTimeout(function(){ post('sbDisarmAfter', snap()); }, 900); return r; }; }
    })();
    """
}

/// Root view controller: shake the phone to open the connection settings.
final class RootViewController: UIViewController {
    override var canBecomeFirstResponder: Bool { true }
    override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        if motion == .motionShake {
            NotificationCenter.default.post(name: Notification.Name("sb.settings"), object: nil)
        }
    }
}
