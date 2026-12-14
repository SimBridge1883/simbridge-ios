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
    private var engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var engineReady = false
    private var tapInstalled = false
    private var callKitActive = false               // CallKit already activated the session
    private var wantUp = false                       // call audio wanted (call active)
    /// ALL engine mutations run serialized here — AVAudioEngine + AVAudioSession
    /// are NOT thread-safe and CallKit activates its session on its own queue;
    /// any concurrent touch is an uncatchable ObjC exception (field crash 01:11).
    /// -10868 LAW (field 02:30: engine.start failed CannotDoInCurrentContext ~20×
    /// even with the CallKit session active): AVAudioEngine.start MUST run on the
    /// MAIN thread under CallKit (Apple's own sample starts it inside
    /// didActivate on main) — a background serial queue fails forever. The main
    /// queue IS serial, so the anti-race guarantee is preserved.
    private let audioQ = DispatchQueue.main
    private var upConv: AVAudioConverter?            // mic float(N kHz) → Int16 16 kHz
    private var upConvInFmt: AVAudioFormat?
    private var upBytes = 0                          // mic bytes sent to the Android
    private var downBytes = 0                        // far-side bytes received + played
    private var meterTimer: Timer?
    private var muted = false
    private var speaker = false { didSet { playGain = speaker ? 3.0 : 2.2 } }
    private var playGain: Float = 2.2   // VOLUME LAW (field: far side too quiet —
                                        // raised from page parity 0.9; soft-limited)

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
                    // PAGE-PARITY LAW (field log 02:08: the WebKit page kept the mic
                    // capture alive across reconnects and resumed automatically).
                    // If a call is up, re-arm the graph the moment the leg opens —
                    // the queued far-side audio must never wait for a manual trigger.
                    if self.wantUp && !self.engineReady {
                        self.log.add("AUDIO: leg reopened mid-call — re-arming the graph")
                        self.startAudio()
                    }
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
        // GLITCH LAW (field build 34: "Socket is not connected" churn mid-call;
        // each 1.5 s reconnect gap = an audible downlink hiccup). Reconnect in
        // 0.4 s — the graph keeps running through it (GRAPH-PERSISTENCE LAW).
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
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
                    // CRASH LAW (field .ips build 29): play() ran on the WS
                    // delegate queue, OFF the serialized audio queue — and its
                    // Int16 conversion traps (brk 1) when the limiter's output
                    // exceeds ±1.0 (÷ tanhf(1.1) ≈ ×1.25!). Marshal to audioQ.
                    self.audioQ.async { self.play(data) }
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
        // GRAPH-PERSISTENCE LAW (field 02:08: the graph died with every WS churn
        // and the far side went silent until a manual re-tap). The WebKit page
        // kept its capture alive across reconnects — so does the native leg:
        // the mic tap keeps running (sends fail harmlessly on a nil socket) and
        // the graph is re-armed on the next leg-open. Only stop()/shutdown()
        // stop the audio.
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

    // MARK: - AVAudioEngine plumbing (ALL mutations serialized on audioQ)

    /// Audio-only stop (pipeline restarts keep the control leg).
    func stopAudio() {
        wantUp = false
        callKitActive = false
        audioQ.async { [weak self] in self?._stopLocked() }
    }

    /// CallKit just activated the audio session (provider(_:didActivate:)).
    /// FIELD LAWS (logs 00:25:39 + 01:11:06):
    ///  • NEVER setCategory/setActive here — the system already activated the
    ///    session; a concurrent second activation is an uncatchable exception.
    ///  • If the user tapped 🎙 BEFORE answering, the graph is already running
    ///    on the pre-activation session — restart it on the final one.
    func callKitAudioActivated() {
        callKitActive = true
        wantUp = true
        audioQ.async { [weak self] in
            guard let self else { return }
            // LATENCY LAW v2 (field build 34: answer→voice felt ~3 s; the log
            // showed graph RUNNING twice — a self-start racing didActivate,
            // then didActivate stop+restarting the HEALTHY graph ≈ 2-3 s of
            // silence). The build-27 "adopt" shortcut was reverted on a WRONG
            // crash theory — the .ips proved the crash was the Int16 overflow
            // in play() (fixed) and the phantom late-card (fixed via
            // selfDialed). Adopting a HEALTHY running graph is safe now and
            // removes the double start. If the graph is NOT running (late
            // activation, route change), do the full start/rebind.
            if self.engineReady {
                self.log.add("AUDIO: CallKit activated — healthy graph ADOPTED (no restart)")
                return
            }
            self.log.add("AUDIO: CallKit activated — (re)starting the graph")
            if self.engineReady || self.tapInstalled { self._stopLocked() }
            self._startLocked()
        }
    }

    /// CallKit deactivated the session (call ended) — stop the graph, then
    /// deactivate the session INSIDE the same serialized queue.
    func callKitAudioDeactivated() {
        callKitActive = false
        audioQ.async { [weak self] in
            guard let self else { return }
            self._stopLocked()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func startAudio() {
        audioQ.async { [weak self] in self?._startLocked() }
    }

    /// Start the graph:
    ///  • If CallKit activated the session (user answered on the iPhone card),
    ///    start directly. Otherwise WE activate: setCategory + setActive(true)
    ///    — the -10868 law (field 02:08): with the user answering on the
    ///    ANDROID phone CallKit never activates our session, and an inactive
    ///    session makes engine.start fail CannotDoInCurrentContext forever.
    ///    Safe even when CallKit activates later: every session touch — ours
    ///    and CallKit's — runs serialized on this audio queue.
    ///  • Mic tap in the NATIVE hardware format (nil tap); conversion
    ///    float@hardware-rate → Int16 16k via AVAudioConverter.
    ///  • engine.start() retried 3× (0.4 s apart) + one late retry at 2.5 s.
    private func _startLocked() {
        guard !engineReady, let PCM16 else { return }
        let s = AVAudioSession.sharedInstance()
        if callKitActive {
            log.add("AUDIO: CallKit session live — starting the graph directly")
        } else {
            if s.category != .playAndRecord {
                do { try s.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth]) }
                catch { log.add("AUDIO: setCategory failed: \(error.localizedDescription)") }
            }
            do { try s.setActive(true) } catch {
                log.add("AUDIO: setActive failed (\(error.localizedDescription)) — trying the graph anyway")
            }
        }
        engine.reset()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: PCM16)
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buf, _ in
            self?.uplinkNative(buf)
        }
        tapInstalled = true
        engine.prepare()
        for attempt in 1...3 {
            do {
                try engine.start()
                engineReady = true
                player.play()
                let inFmt = engine.inputNode.outputFormat(forBus: 0)
                log.add("AUDIO: graph RUNNING — mic \(Int(inFmt.sampleRate)) Hz (tap native, conv→16k) · playback armed")
                upBytes = 0; downBytes = 0
                meterTimer?.invalidate()
                meterTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
                    guard let self, self.engineReady else { return }
                    self.log.add("AUDIO meters: ↑mic \(self.upBytes / 1024) KB → WS · ↓WS \(self.downBytes / 1024) KB → spk")
                }
                return
            } catch {
                log.add("AUDIO: engine.start attempt \(attempt)/3 failed: \(error.localizedDescription)")
                if attempt < 3 {
                    let sem = DispatchSemaphore(value: 0)
                    _ = sem.wait(timeout: .now() + 0.4)
                }
            }
        }
        log.add("AUDIO: graph start gave up (session will be retried on the next trigger)")
        // POISONED-AU LAW: a persistent -10868 across retries means the engine's
        // internal audio unit is stuck — rebuild a FRESH engine for the next try.
        engine.stop()
        engine = AVAudioEngine()
        tapInstalled = false
        log.add("AUDIO: engine rebuilt fresh")
        if wantUp {
            // One LATE retry beyond the CallKit activation window.
            audioQ.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self, self.wantUp, !self.engineReady else { return }
                self.log.add("AUDIO: late retry of the audio graph…")
                self._startLocked()
            }
        }
    }

    private func _stopLocked() {
        guard engineReady || tapInstalled else { return }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        player.stop()
        engine.stop()
        engineReady = false
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.upBytes > 0 || self.downBytes > 0 {
                self.log.add("AUDIO meters FINAL: ↑mic \(self.upBytes / 1024) KB · ↓WS \(self.downBytes / 1024) KB")
            }
            self.meterTimer?.invalidate()
            self.meterTimer = nil
        }
        log.add("AUDIO: graph stopped")
    }

    /// Mic tap buffer (native float format, any hardware rate/channels) →
    /// convert → Int16 16k mono → WS binary. Runs on the REALTIME thread.
    private func uplinkNative(_ buf: AVAudioPCMBuffer) {
        guard engineReady, !muted, buf.frameLength > 0,
              let PCM16 else { return }
        if upConv == nil || upConvInFmt != buf.format {
            guard let conv = AVAudioConverter(from: buf.format, to: PCM16) else {
                log.add("AUDIO: cannot build mic converter")
                return
            }
            upConv = conv
            upConvInFmt = buf.format
        }
        let outCap = AVAudioFrameCount((Double(buf.frameLength) * PCM16.sampleRate / buf.format.sampleRate).rounded(.up)) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: PCM16, frameCapacity: outCap),
              out.int16ChannelData != nil else { return }
        var err: NSError?
        var fed = false
        let status = upConv!.convert(to: out, error: &err, withInputFrom: { _, inStatus in
            if fed { inStatus.pointee = .noDataNow; return nil }
            fed = true
            inStatus.pointee = .haveData
            return buf
        })
        if let err {
            log.add("AUDIO: mic convert error: \(err.localizedDescription)")
            return
        }
        guard status == .haveData, out.frameLength > 0,
              let ch = out.int16ChannelData?[0] else { return }
        let bytes = Int(out.frameLength) * 2
        let data = Data(bytes: ch, count: bytes)
        upBytes += bytes
        ws?.send(.data(data)) { _ in }   // fire-and-forget like the page did
    }

    /// Downlink: engine frames (641 B = 1 marker byte 0x01 + 640 B PCM16 16k) or
    /// walkie-relay chunks (raw PCM16) → DC-block + gain → schedule.
    /// MARKER LAW (AdbEngine.kt: "byte0 = 1 (HD marker) + 640 B"): playing a
    /// 641-byte frame as raw Int16 shifts every following sample by one byte —
    /// the far side came through as noise/silence. Strip the markers first.
    private func demark(_ data: Data) -> Data {
        if data.count % 2 == 1 { return data.dropFirst() }              // single odd (marked) frame
        if data.count >= 641, data.count % 641 == 0, data.first == 1 {  // coalesced marked frames
            var ok = true
            var i = 0
            while i < data.count { if data[data.startIndex + i] != 1 { ok = false; break }; i += 641 }
            if ok {
                var out = Data(capacity: data.count - data.count / 641)
                var j = 0
                while j < data.count { out.append(data[(data.startIndex + j + 1)..<(data.startIndex + j + 641)]); j += 641 }
                return out
            }
        }
        return data
    }

    /// Downlink: PCM16 16k → DC-block + speaker gain (2.5/0.9, page parity) → schedule.
    private func play(_ data0: Data) {
        let data = demark(data0)
        guard engineReady, let PCM16 else { return }
        let n = data.count / 2
        guard n > 0,
              let out = AVAudioPCMBuffer(pcmFormat: PCM16, frameCapacity: AVAudioFrameCount(n)),
              let dst = out.int16ChannelData?[0] else { return }
        out.frameLength = AVAudioFrameCount(n)
        downBytes += data.count
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
            var dcx: Float = 0
            for i in 0..<n {
                let x = Float(src[i]) / 32768.0
                dcx = dcx + 0.002 * (x - dcx)
                var y = (x - dcx) * playGain
                // soft limiter — loudness without hard-clip crackle
                y = tanhf(y * 1.1) / tanhf(1.1)
                // CRASH LAW (field .ips build 29, EXC_BREAKPOINT in play()):
                // Int16(Float) TRAPS on overflow — and ÷tanhf(1.1) lets y reach
                // ±1.25, so Int16(y*32768) = ±40k → brk 1 mid-call. Hard-clamp
                // BEFORE the conversion; the limiter still shapes loudness.
                y = max(-0.999, min(0.999, y))
                dst[i] = Int16(y * 32767)
            }
        }
        player.scheduleBuffer(out)
    }
}
