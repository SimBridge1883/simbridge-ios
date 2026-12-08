import UIKit
import WebKit
import AVFoundation
import Network

// MARK: - Connection log (mini "Delivery Log" — every step with a reason)

final class ConnectionLog {
    static let shared = ConnectionLog()
    private(set) var lines: [String] = []
    private let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func add(_ s: String) {
        lines.append("\(fmt.string(from: Date()))  \(s)")
        if lines.count > 150 { lines.removeFirst(lines.count - 150) }
    }

    var text: String { lines.joined(separator: "\n") }
}

// MARK: - App state machine

enum SBState {
    case welcome
    case discovering
    case connecting
    case loading
    case ready
    case failed(String, Bool)   // reason, localNetworkPermissionSuspect
}

/// SIMBridge native iOS shell (v1.1 — twinimy-style connection model).
///
/// v1.1 changes vs v1.0:
/// - Auto-discovery: NWBrowser looks for the Android phone's mDNS service
///   (simbridge._https._tcp) and connects to whatever IP the phone currently
///   has. No host typing, ever.
/// - QR camera scan for one-time pairing (the Android QR carries
///   https://simbridge.local:8443/?t=…). Manual token entry stays as the
///   second path.
/// - A designed status screen for EVERY state — welcome / discovering /
///   connecting / loading / failed(reason) — so the app can never show a
///   silent black screen again.
/// - Floating ⚙ button (always tappable) + shake, action-sheet menu with
///   connection log / forget phone / scan / manual.
/// - Local Network permission guidance card when iOS blocks the LAN.
///
/// Everything else is v1.0, field-proven:
/// - Full-screen WKWebView loading the SAME SIMBridge UI through the local
///   TCP tunnel (Tunnel.swift).
/// - Background audio keepalive keeps the process alive for hours — how the
///   iPhone hears incoming calls without APNs.
/// - CallKit bridge (CallCenter.swift) shows the real native call card.
@main
final class AppDelegate: UIResponder, UIApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    var window: UIWindow?
    static weak var shared: AppDelegate?

    private var webView: WKWebView?
    private var keepalivePlayer: AVAudioPlayer?
    private let statusView = StatusView()
    private var permSuspect = false
    private var state: SBState = .welcome
    private var reloadRetries = 0

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        AppDelegate.shared = self

        CallCenter.shared.onAnswer = { [weak self] in
            self?.runJS("if (typeof doAnswer === 'function') { doAnswer(); }")
        }
        CallCenter.shared.onDecline = { [weak self] in
            self?.runJS("if (typeof decline === 'function') { decline(); }")
        }

        startKeepalive()

        NotificationCenter.default.addObserver(forName: Notification.Name("sb.settings"), object: nil, queue: .main) { [weak self] _ in
            self?.openMenu()
        }
        // "Always opens connected": if the app comes back to the foreground
        // while the last pipeline failed, try again right away.
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            if case .failed = self.state { self.startPipeline() }
        }

        // Window/UI creation happens in SceneDelegate.scene(_:willConnectTo:)
        // — iOS 27 aborts AppDelegate-only window creation (see crash log:
        // UIApplicationEvaluateRuntimeIssueForNoSceneLifecycleAdoption).
        // Keepalive + observers started above so sockets/audio are ready;
        // the pipeline starts exactly once, from buildUI().
        return true
    }

    /// Scene configuration, supplied programmatically. iOS prefers this over
    /// the Info.plist name lookup: plist stores the class as a plain string
    /// and NSClassFromString("SceneDelegate") returns nil for Swift classes
    /// (their runtime name is mangled) → scene delegate never loads → no
    /// window → black screen. Passing the class directly cannot miss.
    func application(_ application: UIApplication,
                     configurationForConnectingSceneSession connectingSceneSession: UISceneSession,
                     options: UISceneConnectionOptions) -> UISceneConfiguration {
        let cfg = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
        cfg.delegateClass = SceneDelegate.self
        return cfg
    }

    /// Called by SceneDelegate once the first UIWindowScene connects.
    func buildUI(windowScene: UIWindowScene) {
        if window != nil { return }   // idempotent — scene callback can repeat

        let w = UIWindow(windowScene: windowScene)
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        // iOS 26 SDK removed WKWebViewConfiguration.mediaTypesRequiringUserAction —
        // the modern knob lives on WKWebpagePreferences.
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

        statusView.frame = root.view.bounds
        statusView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        statusView.isHidden = true
        root.view.addSubview(statusView)

        let gear = UIButton(type: .system)
        gear.setTitle("⚙", for: .normal)
        gear.tintColor = .white
        gear.titleLabel?.font = .systemFont(ofSize: 16)
        gear.backgroundColor = UIColor(white: 0, alpha: 0.45)
        gear.layer.cornerRadius = 16
        gear.translatesAutoresizingMaskIntoConstraints = false
        gear.addTarget(self, action: #selector(gearTapped), for: .touchUpInside)
        root.view.addSubview(gear)
        NSLayoutConstraint.activate([
            gear.topAnchor.constraint(equalTo: root.view.safeAreaLayoutGuide.topAnchor, constant: 8),
            gear.trailingAnchor.constraint(equalTo: root.view.trailingAnchor, constant: -14),
            gear.widthAnchor.constraint(equalToConstant: 32),
            gear.heightAnchor.constraint(equalToConstant: 32)
        ])

        w.rootViewController = root
        self.webView = wv
        self.window = w
        w.makeKeyAndVisible()

        statusView.onScan = { [weak self] in self?.openScanner() }
        statusView.onManual = { [weak self] in self?.showSettings() }
        statusView.onRetry = { [weak self] in self?.startPipeline() }
        statusView.onForget = { [weak self] in self?.forgetFlow() }

        // Token may have been checked before the window existed — the state
        // machine renders into statusView as soon as it is attached.
        let t = (UserDefaults.standard.string(forKey: "sb_token") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty {
            setState(.welcome)
        } else {
            startPipeline()
        }
    }

    // MARK: - Connection pipeline: discover → connect → load → ready

    func log(_ s: String) {
        print("[SB] \(s)")
        // Discovery/Tunnel callbacks arrive on Network.framework queues —
        // all ConnectionLog + UI work MUST happen on the main thread.
        DispatchQueue.main.async { [weak self] in
            ConnectionLog.shared.add(s)
            self?.statusView.refreshLog()
        }
    }

    private func setState(_ s: SBState) {
        state = s
        if case .ready = s {
            statusView.isHidden = true
        } else {
            statusView.configure(s)
            statusView.isHidden = false
        }
    }

    func startPipeline() {
        CallCenter.shared.endNativeIfAny()
        Discovery.shared.stop()
        Tunnel.shared.stop()
        Tunnel.shared.forwardEndpoint = nil

        let t = (UserDefaults.standard.string(forKey: "sb_token") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty {
            setState(.welcome)
            return
        }

        permSuspect = false
        setState(.discovering)
        log("Searching for the Android phone (mDNS)…")

        let d = Discovery.shared
        d.onEvent = { [weak self] s in self?.log(s) }
        d.onPermissionSuspect = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.permSuspect = true
                self.log("Local Network permission looks blocked")
            }
        }
        d.onResolved = { [weak self] scoped, service, ifType in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard case .discovering = self.state else { return }
                Tunnel.shared.forwardEndpoint = scoped
                Tunnel.shared.forwardServiceEndpoint = service
                Tunnel.shared.forwardInterfaceType = ifType
                // Keep a bare-IP copy as the legacy fallback host.
                var hs = "\(scoped)"
                if let idx = hs.firstIndex(of: "%") { hs = String(hs[..<idx]) }
                if hs.contains(".") {
                    UserDefaults.standard.set(hs, forKey: "sb_host")
                }
                self.phaseConnect()
            }
        }
        d.onTimeout = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard case .discovering = self.state else { return }
                let saved = UserDefaults.standard.string(forKey: "sb_host") ?? "simbridge.local"
                self.log("Auto-discovery found nothing — falling back to \(saved)")
                self.phaseConnect()
            }
        }
        d.start()
    }

    private func phaseConnect() {
        Discovery.shared.stop()
        setState(.connecting)
        Tunnel.shared.onEvent = { [weak self] s in self?.log(s) }
        Tunnel.shared.start()
        var waited = 0.0
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            waited += 0.5
            if Tunnel.shared.listening {
                timer.invalidate()
                self.phaseLoad()
            } else if waited >= 8.0 {
                timer.invalidate()
                self.fail("Could not open the local bridge to the Android phone.", perm: self.permSuspect)
            }
        }
        RunLoop.main.add(t, forMode: .common)
    }

    private func phaseLoad() {
        setState(.loading)
        reloadRetries = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.reload() }
    }

    func reload() {
        guard let wv = webView else { return }
        let t = (UserDefaults.standard.string(forKey: "sb_token") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let urlString = t.isEmpty ? "http://127.0.0.1:8443/" : "http://127.0.0.1:8443/?t=\(t)"
        if let url = URL(string: urlString) {
            wv.load(URLRequest(url: url))
        }
    }

    private func fail(_ reason: String, perm: Bool) {
        if perm { permSuspect = true }
        log("FAILED: \(reason)")
        setState(.failed(reason, permSuspect))
    }

    private func ready() {
        setState(.ready)
        log("Ready — SIMBridge dashboard loaded")
    }

    /// The page is the real SIMBridge UI only when its own top-level
    /// functions exist (armRing etc.). Probes until it appears.
    private func probeReadiness() {
        var tries = 0
        let t = Timer(timeInterval: 2.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            tries += 1
            if tries > 8 {
                timer.invalidate()
                self.fail("The page loaded but the SIMBridge app did not appear. The token is probably wrong — scan the QR again or enter the token.", perm: false)
                return
            }
            self.webView?.evaluateJavaScript("(typeof armRing === 'function')") { r, _ in
                if (r as? Bool) == true {
                    timer.invalidate()
                    self.ready()
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
    }

    // MARK: - Token / host parsing (shared by QR scan + manual entry)

    /// Accepts: full URL with ?t=…, bare token, or any text containing ?t=….
    /// Also extracts a host from a URL when it is NOT simbridge.local (a
    /// manual IP in the QR) so the fallback path can use it.
    static func tokenFromText(_ raw: String) -> (token: String, host: String?)? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        if let r = s.range(of: "[?&]t=([^&\\s]+)", options: .regularExpression) {
            let token = String(s[r]).replacingOccurrences(of: "[?&]t=", with: "", options: .regularExpression)
            if token.isEmpty { return nil }
            var hostOut: String? = nil
            if let hr = s.range(of: "https?://([^/:\\s]+)", options: [.regularExpression, .caseInsensitive]) {
                var h = String(s[hr])
                    .replacingOccurrences(of: "https://", with: "", options: [.regularExpression, .caseInsensitive])
                    .replacingOccurrences(of: "http://", with: "", options: [.regularExpression, .caseInsensitive])
                    .lowercased()
                if h == "simbridge.local" { h = "" }
                if !h.isEmpty { hostOut = h }
            }
            return (token, hostOut)
        }
        let bare = s.allSatisfy { ch in
            (ch.isASCII && (ch.isLetter || ch.isNumber))
        }
        if bare, s.count >= 4 { return (s, nil) }
        return nil
    }

    // MARK: - Pairing / settings UI

    private func handleQR(_ raw: String) {
        if let p = Self.tokenFromText(raw) {
            let d = UserDefaults.standard
            d.set(p.token, forKey: "sb_token")
            if let h = p.host {
                d.set(h, forKey: "sb_host")
                d.set(h, forKey: "sb_host_saved")
            }
            log("QR accepted — token saved")
            startPipeline()
        } else {
            let a = UIAlertController(title: "Not a SIMBridge code",
                                      message: "This QR does not contain a SIMBridge token. Scan the QR shown in the Android app.",
                                      preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "OK", style: .cancel))
            window?.rootViewController?.present(a, animated: true)
        }
    }

    private func showSettings() {
        guard let root = window?.rootViewController else { return }
        let alert = UIAlertController(
            title: "SIMBridge connection",
            message: "Paste the address from the QR code (or just the token).\nExample: https://simbridge.local:8443/?t=ABC123",
            preferredStyle: .alert)
        alert.addTextField { tf in
            tf.placeholder = "https://simbridge.local:8443/?t=…  or token"
            tf.text = UserDefaults.standard.string(forKey: "sb_token")
            tf.autocorrectionType = .no
            tf.autocapitalizationType = .none
        }
        alert.addTextField { tf in
            tf.placeholder = "Host (empty = simbridge.local + auto-discovery)"
            tf.text = UserDefaults.standard.string(forKey: "sb_host_saved")
            tf.autocorrectionType = .no
            tf.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: "Save & Connect", style: .default) { [weak self] _ in
            let full = (alert.textFields?[0].text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let hostField = (alert.textFields?[1].text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let d = UserDefaults.standard
            // Empty host field RESETS to the default (fixes a stuck wrong host).
            if hostField.isEmpty {
                d.removeObject(forKey: "sb_host")
                d.removeObject(forKey: "sb_host_saved")
            } else {
                d.set(hostField.lowercased(), forKey: "sb_host")
                d.set(hostField.lowercased(), forKey: "sb_host_saved")
            }
            if let p = Self.tokenFromText(full) {
                d.set(p.token, forKey: "sb_token")
            }
            self?.log("Settings saved")
            self?.startPipeline()
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        root.present(alert, animated: true)
    }

    // MARK: - ⚙ menu (always available — even over a failed state)

    @objc private func gearTapped() { openMenu() }

    private func openMenu() {
        guard let root = window?.rootViewController else { return }
        let a = UIAlertController(title: "SIMBridge", message: nil, preferredStyle: .actionSheet)
        a.addAction(UIAlertAction(title: "Scan QR code", style: .default) { [weak self] _ in
            self?.openScanner()
        })
        a.addAction(UIAlertAction(title: "Connection settings", style: .default) { [weak self] _ in
            self?.showSettings()
        })
        a.addAction(UIAlertAction(title: "Connection log", style: .default) { [weak self] _ in
            self?.showLog()
        })
        let hasToken = !(UserDefaults.standard.string(forKey: "sb_token") ?? "").isEmpty
        if hasToken {
            a.addAction(UIAlertAction(title: "Forget this phone", style: .destructive) { [weak self] _ in
                self?.forgetFlow()
            })
        }
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        root.present(a, animated: true)
    }

    private func showLog() {
        guard let root = window?.rootViewController else { return }
        let full = ConnectionLog.shared.text
        let a = UIAlertController(title: "Connection log",
                                  message: full.isEmpty ? "No entries yet." : String(full.suffix(900)),
                                  preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Share", style: .default) { _ in
            let av = UIActivityViewController(activityItems: [full], applicationActivities: nil)
            root.present(av, animated: true)
        })
        a.addAction(UIAlertAction(title: "Close", style: .cancel))
        root.present(a, animated: true)
    }

    private func forgetFlow() {
        guard let root = window?.rootViewController else { return }
        let a = UIAlertController(title: "Forget this phone",
                                  message: "The token and connection info are erased. You will scan the QR code again.",
                                  preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Forget", style: .destructive) { [weak self] _ in
            let d = UserDefaults.standard
            d.removeObject(forKey: "sb_token")
            d.removeObject(forKey: "sb_host")
            d.removeObject(forKey: "sb_host_saved")
            Tunnel.shared.stop()
            Tunnel.shared.forwardEndpoint = nil
            Discovery.shared.stop()
            self?.log("Forgotten — waiting for a new QR")
            self?.setState(.welcome)
        })
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        root.present(a, animated: true)
    }

    private func openScanner() {
        guard let root = window?.rootViewController else { return }
        let qr = QRScanner()
        qr.onCode = { [weak self] code in self?.handleQR(code) }
        root.present(qr, animated: true)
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
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] t in
            tries += 1
            if tries > 8 { t.invalidate(); return }
            self?.withPagePhase { phase in
                if phase == "active" { CallCenter.shared.markConnectedPublic(); t.invalidate() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    // MARK: - WKNavigationDelegate / WKUIDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard case .loading = state else { return }
        probeReadiness()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleLoadFailure(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleLoadFailure(error)
    }

    /// -999 (NSURLErrorCancelled) is WKWebView cancelling its own provisional
    /// navigation — treat it as benign with one quiet retry, not a failure.
    private func handleLoadFailure(_ error: Error) {
        guard case .loading = state else { return }
        let ns = error as NSError
        if ns.code == NSURLErrorCancelled {
            if reloadRetries < 2 {
                reloadRetries += 1
                log("Load cancelled — retrying (\(reloadRetries)/2)…")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                    guard let self, case .loading = self.state else { return }
                    self.reload()
                }
            } else {
                fail("The page load kept getting cancelled. The Android bridge looks unhealthy — check the Android app is LIVE and try again.", perm: false)
            }
            return
        }
        fail("Page failed to load: \(error.localizedDescription)", perm: false)
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if case .loading = state,
           let http = navigationResponse.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            fail("The Android phone answered HTTP \(http.statusCode). HTTP 401/403 usually means the token is wrong — scan the QR again.", perm: false)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor initiatedByFrame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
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

/// Root view controller: shake the phone to open the ⚙ menu.
final class RootViewController: UIViewController {
    override var canBecomeFirstResponder: Bool { true }
    override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        if motion == .motionShake {
            NotificationCenter.default.post(name: Notification.Name("sb.settings"), object: nil)
        }
    }
}

/// Scene lifecycle delegate (iOS 13+). iOS 27 aborts apps that create their
/// window purely in application(_:didFinishLaunchingWithOptions:) — the scene
/// must own window creation. AppDelegate builds the UI exactly once, from
/// here, when the first (and only) scene connects.
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    private static var built = false

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene, !Self.built else { return }
        Self.built = true
        AppDelegate.shared?.buildUI(windowScene: ws)
    }
}

// MARK: - Status screen (every state gets a designed screen — never black)

final class StatusView: UIView {
    private let colBlue = UIColor(red: 0.039, green: 0.518, blue: 1.0, alpha: 1)      // #0A84FF
    private let colRed = UIColor(red: 1.0, green: 0.271, blue: 0.227, alpha: 1)       // #FF453A
    private let colCard = UIColor(red: 0.110, green: 0.110, blue: 0.118, alpha: 1)    // #1C1C1E
    private let colGray = UIColor(red: 0.557, green: 0.557, blue: 0.576, alpha: 1)    // #8E8E93
    private let colAmber = UIColor(red: 1.0, green: 0.839, blue: 0.039, alpha: 1)     // #FFD60A

    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let titleLabel = UILabel()
    private let headlineLabel = UILabel()
    private let detailLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let logTitle = UILabel()
    private let logView = UITextView()
    private let checkCard = UIView()
    private let checkText = UILabel()
    private var btnScan: UIButton!
    private var btnManual: UIButton!
    private var btnRetry: UIButton!
    private var btnForget: UIButton!

    var onScan: (() -> Void)?
    var onManual: (() -> Void)?
    var onRetry: (() -> Void)?
    var onForget: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.043, green: 0.059, blue: 0.090, alpha: 1)  // #0B0F17
        buildUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func makeButton(_ text: String, filled: Bool, textColor: UIColor = .white) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(text, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        b.tintColor = textColor
        b.backgroundColor = filled ? colBlue : colCard
        b.layer.cornerRadius = 14
        b.heightAnchor.constraint(equalToConstant: 48).isActive = true
        return b
    }

    private func buildUI() {
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.alwaysBounceVertical = true
        scroll.contentInsetAdjustmentBehavior = .never
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -48)
        ])

        titleLabel.text = "SIMBridge"
        titleLabel.font = .systemFont(ofSize: 34, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center

        headlineLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        headlineLabel.textColor = colBlue
        headlineLabel.textAlignment = .center
        headlineLabel.numberOfLines = 0

        detailLabel.font = .systemFont(ofSize: 14)
        detailLabel.textColor = colGray
        detailLabel.textAlignment = .center
        detailLabel.numberOfLines = 0

        spinner.hidesWhenStopped = true
        spinner.color = .white

        btnScan = makeButton("Scan QR code", filled: true)
        btnScan.addTarget(self, action: #selector(tapScan), for: .touchUpInside)
        btnManual = makeButton("Enter token manually", filled: false)
        btnManual.addTarget(self, action: #selector(tapManual), for: .touchUpInside)
        btnRetry = makeButton("Try again", filled: true)
        btnRetry.addTarget(self, action: #selector(tapRetry), for: .touchUpInside)
        btnForget = makeButton("Forget this phone", filled: false, textColor: colRed)
        btnForget.addTarget(self, action: #selector(tapForget), for: .touchUpInside)

        checkCard.backgroundColor = colCard
        checkCard.layer.cornerRadius = 16
        checkCard.translatesAutoresizingMaskIntoConstraints = false
        checkText.font = .systemFont(ofSize: 12.5)
        checkText.textColor = colAmber
        checkText.numberOfLines = 0
        checkText.translatesAutoresizingMaskIntoConstraints = false
        checkCard.addSubview(checkText)
        NSLayoutConstraint.activate([
            checkText.topAnchor.constraint(equalTo: checkCard.topAnchor, constant: 14),
            checkText.leadingAnchor.constraint(equalTo: checkCard.leadingAnchor, constant: 14),
            checkText.trailingAnchor.constraint(equalTo: checkCard.trailingAnchor, constant: -14),
            checkText.bottomAnchor.constraint(equalTo: checkCard.bottomAnchor, constant: -14)
        ])
        checkText.text = """
        If everything else looks right, check Local Network permission:
        1. Settings › Privacy & Security › Local Network → SIMBridge must be ON.
        2. The iPhone must be on the Android phone's hotspot (or the same Wi-Fi).
        3. On the Android phone, SIMBridge must show LIVE.
        4. Keep LocalDevVPN connected — it does not block SIMBridge.
        5. VPN apps that "Block LAN" must be off.
        """

        logTitle.text = "CONNECTION LOG"
        logTitle.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        logTitle.textColor = colGray

        logView.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        logView.textColor = colGray
        logView.backgroundColor = colCard
        logView.layer.cornerRadius = 12
        logView.isEditable = false
        logView.isScrollEnabled = true
        logView.translatesAutoresizingMaskIntoConstraints = false
        logView.heightAnchor.constraint(equalToConstant: 170).isActive = true

        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(headlineLabel)
        stack.addArrangedSubview(detailLabel)
        stack.addArrangedSubview(spinner)
        stack.addArrangedSubview(btnScan)
        stack.addArrangedSubview(btnManual)
        stack.addArrangedSubview(btnRetry)
        stack.addArrangedSubview(btnForget)
        stack.addArrangedSubview(checkCard)
        stack.addArrangedSubview(logTitle)
        stack.addArrangedSubview(logView)
        setCustomSpacing()
    }

    private func setCustomSpacing() {
        stack.setCustomSpacing(6, after: titleLabel)
        stack.setCustomSpacing(18, after: detailLabel)
        stack.setCustomSpacing(18, after: spinner)
    }

    func refreshLog() {
        logView.text = ConnectionLog.shared.text
        if !logView.text.isEmpty {
            logView.scrollRangeToVisible(NSRange(location: (logView.text as NSString).length - 1, length: 1))
        }
    }

    func configure(_ s: SBState) {
        switch s {
        case .welcome:
            headlineLabel.text = "Welcome to SIMBridge"
            headlineLabel.textColor = colBlue
            detailLabel.text = "Scan the QR code shown in the Android app (or enter the token). You do this once — after that SIMBridge finds your phone and connects by itself, every time."
            spinner.stopAnimating()
            btnScan.isHidden = false
            btnManual.isHidden = false
            btnRetry.isHidden = true
            btnForget.isHidden = true
            checkCard.isHidden = true
            logTitle.isHidden = true
            logView.isHidden = true
        case .discovering:
            headlineLabel.text = "Looking for the Android phone…"
            headlineLabel.textColor = colBlue
            detailLabel.text = "Searching the local network for the SIMBridge service (mDNS)."
            spinner.startAnimating()
            btnScan.isHidden = true
            btnManual.isHidden = true
            btnRetry.isHidden = true
            btnForget.isHidden = true
            checkCard.isHidden = true
            logTitle.isHidden = false
            logView.isHidden = false
        case .connecting:
            headlineLabel.text = "Connecting…"
            headlineLabel.textColor = colBlue
            detailLabel.text = "Opening the secure local bridge to the Android phone."
            spinner.startAnimating()
            btnScan.isHidden = true
            btnManual.isHidden = true
            btnRetry.isHidden = true
            btnForget.isHidden = true
            checkCard.isHidden = true
            logTitle.isHidden = false
            logView.isHidden = false
        case .loading:
            headlineLabel.text = "Loading SIMBridge…"
            headlineLabel.textColor = colBlue
            detailLabel.text = "Downloading the dashboard through the tunnel."
            spinner.startAnimating()
            btnScan.isHidden = true
            btnManual.isHidden = true
            btnRetry.isHidden = true
            btnForget.isHidden = true
            checkCard.isHidden = true
            logTitle.isHidden = false
            logView.isHidden = false
        case .ready:
            break
        case .failed(let reason, let perm):
            headlineLabel.text = "Can't reach the Android phone"
            headlineLabel.textColor = colRed
            detailLabel.text = reason
            spinner.stopAnimating()
            btnRetry.isHidden = false
            btnScan.isHidden = false
            btnManual.isHidden = false
            btnForget.isHidden = false
            checkCard.isHidden = !perm
            logTitle.isHidden = false
            logView.isHidden = false
        }
        refreshLog()
    }

    @objc private func tapScan() { onScan?() }
    @objc private func tapManual() { onManual?() }
    @objc private func tapRetry() { onRetry?() }
    @objc private func tapForget() { onForget?() }
}

// MARK: - QR scanner (one-time pairing, twinimy-style)

final class QRScanner: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private let session = AVCaptureSession()
    private var handled = false
    private var previewLayer: AVCaptureVideoPreviewLayer?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let box = UIView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.layer.borderColor = UIColor.white.withAlphaComponent(0.9).cgColor
        box.layer.borderWidth = 2
        box.layer.cornerRadius = 12
        view.addSubview(box)

        let hint = UILabel()
        hint.text = "Point the camera at the QR code shown in the Android app"
        hint.textColor = .white
        hint.font = .systemFont(ofSize: 14)
        hint.textAlignment = .center
        hint.numberOfLines = 0
        hint.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hint)

        let cancel = UIButton(type: .system)
        cancel.setTitle("Cancel", for: .normal)
        cancel.tintColor = .white
        cancel.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        cancel.translatesAutoresizingMaskIntoConstraints = false
        cancel.addTarget(self, action: #selector(tapCancel), for: .touchUpInside)
        view.addSubview(cancel)

        NSLayoutConstraint.activate([
            box.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            box.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -60),
            box.widthAnchor.constraint(equalToConstant: 250),
            box.heightAnchor.constraint(equalToConstant: 250),
            hint.topAnchor.constraint(equalTo: box.bottomAnchor, constant: 20),
            hint.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 32),
            hint.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -32),
            cancel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            cancel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -20)
        ])

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            setupCamera()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
                DispatchQueue.main.async {
                    if ok { self?.setupCamera() } else { self?.denied() }
                }
            }
        default:
            denied()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    private func setupCamera() {
        guard let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: d) else {
            denied()
            return
        }
        session.beginConfiguration()
        session.addInput(input)
        let out = AVCaptureMetadataOutput()
        if session.canAddOutput(out) {
            session.addOutput(out)
            out.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
            out.metadataObjectTypes = [.qr]
        }
        session.commitConfiguration()
        let p = AVCaptureVideoPreviewLayer(session: session)
        p.videoGravity = .resizeAspectFill
        p.frame = view.bounds
        view.layer.insertSublayer(p, at: 0)
        previewLayer = p
        DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
    }

    private func denied() {
        let a = UIAlertController(title: "Camera unavailable",
                                  message: "Allow the camera for SIMBridge in Settings › SIMBridge, or enter the token manually.",
                                  preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Open Settings", style: .default) { _ in
            if let u = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(u)
            }
        })
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.dismiss(animated: true)
        })
        present(a, animated: true)
    }

    @objc private func tapCancel() {
        session.stopRunning()
        dismiss(animated: true)
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !handled else { return }
        guard let m = metadataObjects.compactMap({ $0 as? AVMetadataMachineReadableCodeObject })
                  .first(where: { $0.type == .qr }),
              let s = m.stringValue, !s.isEmpty else { return }
        handled = true
        session.stopRunning()
        onCode?(s)
        dismiss(animated: true)
    }
}
