import Foundation
import AVFoundation

/// NativeLink (v3.0 — "no web app" law): the ONE transport, fully native.
///
///   Bridge ──▶ NativeLink ──▶ URLSessionWebSocketTask ──▶ Tunnel(127.0.0.1:8443) ──▶ TLS ──▶ Android
///
/// Control JSON = WS text frames (app-level {t:"ping"} every 15 s + {t:"sync"}
/// every 45 s — identical to the old WebKit page, so the hub sees no change).
/// Call audio = WS binary frames, PCM16 16 kHz mono both ways, captured/played
/// by a real AVAudioEngine (mic tap → downsample → send; receive → schedule).
///
/// Why native now: the old hidden-WebKit leg needed a visible WebView (iOS
/// throttled an invisible one — VISIBILITY LAW) and therefore a window/root
/// view. The BLE beacon wake relaunches the app HEADLESS (no scene, no window)
/// — the native socket has no such requirement, so the beacon wake actually
/// works. The hub's eviction only fires on a FAILED ping send, and our 15 s
/// app-level ping keeps the link alive (same cadence the WebKit page used).
final class NativeLink: NSObject {
    static let shared = NativeLink()
    private let log = ConnectionLog.shared

    // MARK: control leg state
    private var session: URLSession?
    private var ws: URLSessionWebSocketTask?
    private var wantControl = false
    private var connected = false
    private var pendingJSON: [String] = []          // flushed on open (page-load law)
    private var pingTimer: Timer?
    private var syncTimer: Timer?
    private var reconnectTimer: Timer?
    private var receiveActive = false

    // MARK: audio state
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var engineReady = false
    private var callKitActive = false               // CallKit already activated the session
    private var wantUp = false                       // call audio wanted (call active)
    private var muted = false
    private var speaker = false { didSet { playGain = speaker ? 2.5 : 0.9 } }
    private var playGain: Float = 0.9

    private let PCM16 = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)

    private override init() { super.init() }

    // MARK: - lifecycle (called from Bridge / AppDelegate)

    /// Create (once) + connect the control socket. Idempotent; safe from any path.
    func ensureControl() {
        DispatchQueue.main.async { [weak self] in self?._ensure() }
    }

    /// Back-compat alias — priming IS ensuring now.
    func prime() { ensureControl() }

    private func _ensure() {
        wantControl = true
        reconnectTimer?.invalidate(); reconnectTimer = nil
        if ws != nil { return }                       // already up or connecting
        let t = Bridge.shared.token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { log.add("WS: no token — not connecting"); return }
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 10
        let s = URLSession(configuration: cfg)
        session = s
        var comps = URLComponents(string: "ws://127.0.0.1:8443/ws")!
        comps.queryItems = [URLQueryItem(name: "t", value: t)]
        let task = s.webSocketTask(with: comps.url!)
        ws = task
        receiveActive = true
        task.resume()
        // Open detection: the first successful protocol PONG means the socket is
        // live (the hub answers pongs). Then flush queued commands + bootstrap.
        task.sendPing { [weak self] error in
            guard let self else { return }
            DispatchQueue.main.async {
                if error == nil {
                    self.connected = true
                    self.log.add("WS: native leg open (control + audio)")
                    self.startTimers()
                    let boot = [["t": "sync"], ["t": "contacts.list"], ["t": "call.check"]]
                    for o in boot {
                        if let d = try? JSONSerialization.data(withJSONObject: o),
                           let str = String(data: d, encoding: .utf8) {
                            self.pendingJSON.append(str)
                        }
                    }
                    self.flushPending()
                    Bridge.shared.transportUp()
                } else {
                    self.connected = false
                    self.log.add("WS: native connect failed — retrying in 1.5 s")
                    self.scheduleReconnect()
                }
            }
        }
        receiveLoop()
    }

    /// Full teardown (Forget phone / pipeline restart).
    func shutdown() {
        wantControl = false
        stopAudio()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pingTimer?.invalidate(); self.pingTimer = nil
            self.syncTimer?.invalidate(); self.syncTimer = nil
            self.reconnectTimer?.invalidate(); self.reconnectTimer = nil
            self.pendingJSON.removeAll()
            self.receiveActive = false
            self.ws?.cancel(with: .goingAway, reason: nil)
            self.ws = nil
            self.session?.invalidateAndCancel()
            self.session = nil
            self.connected = false
        }
        log.add("WS: native leg shut down")
    }

    private func scheduleReconnect() {
        guard wantControl else { return }
        reconnectTimer?.invalidate()
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            guard let self, self.wantControl else { return }
            self.ws = nil
            self.receiveActive = false
            self._ensure()
        }
    }

    private func startTimers() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.sendJSON(["t": "ping"])          // app-level proof-of-life (hub replies pong)
        }
        syncTimer?.invalidate()
        syncTimer = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in
            self?.sendJSON(["t": "sync"])
        }
    }

    // MARK: - native → hub

    /// Queue-then-send: commands issued before the socket opens are flushed in
    /// order on open (nothing lost during the ~0.2 s connect).
    func sendJSON(_ obj: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else {
            log.add("WS: invalid JSON dropped")
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.connected { self._sendText(text) }
            else { self.pendingJSON.append(text) }
        }
    }

    private func _sendText(_ text: String) {
        ws?.send(.string(text)) { [weak self] err in
            if let err {
                DispatchQueue.main.async {
                    self?.log.add("WS: send failed (\(err.localizedDescription)) — dropping leg")
                    self?.transportDied()
                }
            }
        }
    }

    private func flushPending() {
        guard connected else { return }
        let q = pendingJSON
        pendingJSON.removeAll()
        for t in q { _sendText(t) }
    }

    // MARK: - hub → native

    private func receiveLoop() {
        guard receiveActive else { return }
        ws?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let msg):
                switch msg {
                case .string(let text):
                    DispatchQueue.main.async { Bridge.shared.ingest(text) }
                case .data(let data):
                    self.play(data)
                @unknown default:
                    break
                }
                self.receiveLoop()
            case .failure(let err):
                DispatchQueue.main.async {
                    if self.wantControl {
                        self.log.add("WS: native leg closed (\(err.localizedDescription)) — reconnecting")
                    }
                    self.transportDied()
                }
            }
        }
    }

    private func transportDied() {
        guard connected || ws != nil else { return }
        connected = false
        pingTimer?.invalidate(); pingTimer = nil
        syncTimer?.invalidate(); syncTimer = nil
        receiveActive = false
        ws = nil
        stopAudio()
        Bridge.shared.transportDown()
        scheduleReconnect()
    }

    // MARK: - call-audio controls (1:1 with the old WebKit contract)

    func start() {
        wantUp = true
        sendJSON(["t": "audio.start"])
        startAudio()
    }

    func stop() {
        wantUp = false
        sendJSON(["t": "audio.stop"])
        stopAudio()
    }

    func setMuted(_ m: Bool) {
        muted = m
    }

    func setSpeaker(_ on: Bool) {
        speaker = on
        let session = AVAudioSession.sharedInstance()
        try? session.overrideOutputAudioPort(on ? .speaker : .none)
    }

    // MARK: - AVAudioEngine plumbing

    /// Audio-only stop (pipeline restarts keep the control leg).
    func stopAudio() {
        wantUp = false
        callKitActive = false
        DispatchQueue.main.async { [weak self] in self?._stopAudio() }
    }

    /// CallKit just activated the audio session (provider(_:didActivate:)).
    /// FIELD LAW (log 00:25:39): do NOT setCategory/setActive here — the
    /// system already activated it and a second activation throws
    /// 'Session activation failed' (the mic died in the field). Just start
    /// the graph on the live session.
    func callKitAudioActivated() {
        callKitActive = true
        wantUp = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // If the user tapped 🎙 BEFORE answering (graph already running on
            // a non-CallKit session config), CallKit's activation just
            // reconfigured the session UNDER our engine — restart the graph
            // so the tap formats are live on the final session.
            if self.engineReady { self._stopAudio() }
            self._startAudio()
        }
    }

    /// CallKit deactivated the session (call ended) — tear the graph down.
    func callKitAudioDeactivated() {
        callKitActive = false
        _stopAudio()
    }

    private func startAudio() {
        DispatchQueue.main.async { [weak self] in self?._startAudio() }
    }

    private func _startAudio() {
        guard !engineReady, let PCM16 else { return }
        do {
            let s = AVAudioSession.sharedInstance()
            if callKitActive {
                log.add("AUDIO: CallKit session live — starting the graph directly")
            } else if s.category == .playAndRecord {
                // Session already configured+activated (CallKit did it in the
                // background, or an earlier start) — DO NOT touch setActive.
                log.add("AUDIO: session already playAndRecord — graph only")
            } else {
                try s.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
                do { try s.setActive(true) } catch {
                    // Maybe CallKit activated it in the same instant — the
                    // session may still be usable; try the graph anyway.
                    log.add("AUDIO: setActive failed (\(error.localizedDescription)) — trying the graph anyway")
                }
            }
            engine.reset()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: PCM16)
            let inFmt = engine.inputNode.outputFormat(forBus: 0)
            log.add("AUDIO: input \(inFmt.sampleRate) Hz → tap 16 kHz Int16")
            engine.inputNode.installTap(onBus: 0, bufferSize: 960, format: PCM16) { [weak self] buf, _ in
                self?.uplink(buf)
            }
            engine.prepare()
            try engine.start()
            player.play()
            engineReady = true
            log.add("AUDIO: native mic capture live + playback armed")
        } catch {
            engineReady = false
            log.add("AUDIO: engine start failed: \(error.localizedDescription)")
            if wantUp {
                // One delayed retry — CallKit activation may land just after us.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self, !self.engineReady, self.wantUp else { return }
                    self.log.add("AUDIO: retrying the audio graph…")
                    self._startAudio()
                }
            }
        }
    }

    private func _stopAudio() {
        guard engineReady else { return }
        engineReady = false
        player.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        log.add("AUDIO: native engine stopped")
    }

    private func uplink(_ buf: AVAudioPCMBuffer) {
        guard engineReady, !muted, buf.frameLength > 0 else { return }
        let bytes = Int(buf.frameLength) * 2
        guard let ch = buf.int16ChannelData?[0] else { return }
        let data = Data(bytes: ch, count: bytes)
        ws?.send(.data(data)) { _ in }   // fire-and-forget like the page did
    }

    /// Downlink: PCM16 16k → DC-block + speaker gain (2.5/0.9, page parity) → schedule.
    private func play(_ data: Data) {
        guard engineReady, let PCM16 else { return }
        let n = data.count / 2
        guard n > 0,
              let out = AVAudioPCMBuffer(pcmFormat: PCM16, frameCapacity: AVAudioFrameCount(n)),
              let dst = out.int16ChannelData?[0] else { return }
        out.frameLength = AVAudioFrameCount(n)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
            var dcx: Float = 0
            for i in 0..<n {
                let x = Float(src[i]) / 32768.0
                dcx = dcx + 0.002 * (x - dcx)
                var y = (x - dcx) * playGain
                y = y > 1 ? 1 : (y < -1 ? -1 : y)
                dst[i] = Int16(y < 0 ? y * 32768 : y * 32767)
            }
        }
        player.scheduleBuffer(out)
    }
}
