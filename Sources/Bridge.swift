import Foundation
import Combine

/// SIMBridge DIRECT client (v2.0) — the app itself is the WebSocket client now.
///
///   SwiftUI ──▶ Bridge (URLSessionWebSocketTask)
///                  └── ws://127.0.0.1:8443/ws?t=TOKEN ──▶ Tunnel ──▶ Android
///
/// The Tunnel (field-proven endpoint-identity dialing) stays exactly as it was;
/// the only change is WHO consumes it: the full-screen web page is gone, this
/// native client + the hidden AudioEngine page (phase-1 hybrid audio) share it.
/// Both open their own leg — the Android hub supports N clients (Hub.sockets).
final class Bridge: ObservableObject {
    static let shared = Bridge()

    // MARK: published store (what the UI renders)
    @Published var linked = false            // WS actually open + bootstrap seen
    @Published var status = DeviceStatus()
    @Published var threads: [SBThread] = []
    @Published var recents: [CallRecord] = []
    @Published var contacts: [SBContact] = []
    @Published var call: CallPhase = .idle
    @Published var callMuted = false
    @Published var callSpeaker = false
    @Published var otp: OTPInfo?
    @Published var toast: String?
    @Published var hdLive = false
    @Published var callSeconds = 0
    @Published var viewedAddress: String = ""

    // MARK: transport state
    private var ws: URLSessionWebSocketTask?
    private var session: URLSession?
    private var heartbeatTimer: Timer?
    private var refreshTimer: Timer?
    private var tickTimer: Timer?
    private var wanted = false
    private var retries = 0
    private var sawBootstrap = false
    private var lastRing: String?
    let log = ConnectionLog.shared

    private init() {
        // Call timer — counts the active-call seconds for the native call card.
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if case .active(let n, let nm, let t) = self.call {
                self.call = .active(number: n, name: nm, t: t + 1)
            }
        }
    }

    var token: String {
        (UserDefaults.standard.string(forKey: "sb_token") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - lifecycle

    func start() {
        guard !wanted else { return }
        wanted = true
        sawBootstrap = false
        retries = 0
        connect()
    }

    func stop() {
        wanted = false
        heartbeatTimer?.invalidate(); heartbeatTimer = nil
        refreshTimer?.invalidate(); refreshTimer = nil
        ws?.cancel(with: .goingAway, reason: nil); ws = nil
        session?.invalidateAndCancel(); session = nil
        DispatchQueue.main.async { self.linked = false }
    }

    private func connect() {
        guard wanted else { return }
        let t = token
        guard !t.isEmpty,
              let url = URL(string: "ws://127.0.0.1:8443/ws?t=\(t)")
        else {
            log.add("WS: token missing or not URL-safe — rescan the QR")
            DispatchQueue.main.async { self.linked = false }
            return
        }
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 300
        let s = URLSession(configuration: cfg)
        session = s
        let task = s.webSocketTask(with: url)
        ws = task
        log.add("WS: dialing the Android phone (direct native client)…")
        task.resume()
        receiveLoop(task)
        announce()
    }

    /// No open-callback exists on URLSessionWebSocketTask — announce a few
    /// times instead (send() before the handshake is a harmless no-op error).
    /// FIELD LAW: probes must never tear the socket down; the churn killed
    /// call.ring events on the device. The ONLY reconnect trigger is the
    /// receiveLoop error (a real death always surfaces there).
    private var announceCount = 0
    private func announce() {
        announceCount = 0
        announceStep()
    }

    private func announceStep() {
        guard wanted else { return }
        announceCount += 1
        log.add("WS: announcing to the hub (attempt \(announceCount))")
        send(["t": "sync"])
        send(["t": "contacts.list"])
        send(["t": "call.check"])
        retries = 0
        startHeartbeat()
        if announceCount < 3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.announceStep()
            }
        }
    }

    /// JSON heartbeat every 15 s — EXACTLY what the field-proven web page sent
    /// ({t:'ping'}). Re-sync every 45 s keeps the battery/data/hotspot chips
    /// fresh. Both ride the same socket the page survived hours on.
    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            guard let self, self.linked else { return }
            self.send(["t": "ping"])
        }
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 45.0, repeats: true) { [weak self] _ in
            guard let self, self.linked else { return }
            self.send(["t": "sync"])
        }
    }

    private func scheduleReconnect(_ why: String) {
        guard wanted else { return }
        heartbeatTimer?.invalidate(); heartbeatTimer = nil
        refreshTimer?.invalidate(); refreshTimer = nil
        ws?.cancel(with: .goingAway, reason: nil); ws = nil
        retries += 1
        let delay = min(8.0, pow(2.0, Double(min(retries, 3))))   // 2/4/8 s — brief flaps
        log.add("WS: retry \(retries) in \(Int(delay)) s — \(why)")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.connect()
        }
    }

    // MARK: - receive

    private func receiveLoop(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self, weak task] result in
            guard let self, self.wanted else { return }
            switch result {
            case .success(let msg):
                switch msg {
                case .string(let text): self.handle(text)
                case .data(let data): break   // audio frames belong to AudioEngine
                @unknown default: break
                }
                if let tsk = task, self.ws === tsk { self.receiveLoop(tsk) }
            case .failure(let err):
                self.scheduleReconnect(err.localizedDescription)
            }
        }
    }

    // MARK: - send

    func send(_ obj: [String: Any]) {
        guard let ws else { return }
        guard JSONSerialization.isValidJSONObject(obj),
              let payload = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: payload, encoding: .utf8) else {
            log.add("WS: invalid JSON dropped"); return
        }
        // HUB LAW: BridgeServer parses TEXT frames only — binary frames are the
        // audio path. JSON must go out as .string or the hub silently drops it.
        ws.send(.string(text)) { [weak self] err in
            if let err { self?.log.add("WS: send failed — \(err.localizedDescription)") }
        }
    }

    // MARK: - command helpers (protocol 1:1 with BridgeServer.handleCommand)

    func dial(_ number: String)        { send(["t": "dial", "number": number]) }
    func sendSMS(_ to: String, _ body: String) { send(["t": "sms.send", "to": to, "body": body]) }
    func answer() {
        AudioEngine.shared.start()
        send(["t": "call.answer"])
    }
    func endCall()                     { send(["t": "call.end"]) }
    func setMute(_ on: Bool)           { callMuted = on; AudioEngine.shared.setMuted(on); send(["t": "call.mute", "on": on]) }
    func setSpeaker(_ on: Bool)        { callSpeaker = on; AudioEngine.shared.setSpeaker(on); send(["t": "call.speaker", "on": on]) }
    func sendDTMF(_ digit: String)     { send(["t": "call.dtmf", "digit": digit]) }
    func ringDevice()                  { send(["t": "dev.ring"]) }
    func buzzDevice()                  { send(["t": "dev.vibrate"]) }
    func addContact(name: String, num: String) { send(["t": "contacts.add", "name": name, "number": num]) }
    func testPush()                    { send(["t": "push.test"]) }
    func testCallPush()                { send(["t": "push.testcall"]) }
    func setViewing(_ address: String) {
        viewedAddress = address
        send(["t": "view", "address": address])
    }

    // MARK: - inbound parsing

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let d = try? JSONSerialization.jsonObject(with: data),
              let d = d as? [String: Any] else { return }
        let t = jstr(d, "t")
        DispatchQueue.main.async { [weak self] in self?.apply(t, d) }
    }

    private func apply(_ t: String, _ d: [String: Any]) {
        switch t {
        case "bootstrap":
            sawBootstrap = true
            linked = true
            if let st = d["status"] as? [String: Any] { status = DeviceStatus.from(st) }
            var out: [SBThread] = []
            if let arr = d["threads"] as? [[String: Any]] {
                for th in arr {
                    let addr = jstr(th, "address")
                    guard !addr.isEmpty else { continue }
                    var msgs: [SBMessage] = []
                    if let marr = th["messages"] as? [[String: Any]] {
                        for (i, m) in marr.enumerated() {
                            msgs.append(SBMessage(id: "\(addr)-\(m["date"] as? Double ?? Double(i))-\(i)",
                                                  dir: jstr(m, "dir"),
                                                  body: jstr(m, "body"),
                                                  date: m["date"] as? Double ?? 0))
                        }
                    }
                    out.append(SBThread(address: addr, name: jstr(th, "name"),
                                        date: th["date"] as? Double ?? 0, messages: msgs))
                }
            }
            // DEDUP LAW (field: "+۹۸ و ۰۹ جدا میان"): the Android address book
            // stores the same number as +98… and 09… — merge by last-9 digits.
            var merged: [SBThread] = []
            var keyIdx: [String: Int] = [:]
            for th in out.sorted(by: { $0.date > $1.date }) {
                let k = normalized(th.address)
                if let i = keyIdx[k] {
                    var m = merged[i]
                    m.messages.append(contentsOf: th.messages)
                    m.unread += th.unread
                    m.date = max(m.date, th.date)
                    m.messages.sort { $0.date < $1.date }
                    merged[i] = m
                } else {
                    keyIdx[k] = merged.count
                    merged.append(th)
                }
            }
            threads = merged
            var rc: [CallRecord] = []
            if let arr = d["recents"] as? [[String: Any]] {
                for r in arr {
                    rc.append(CallRecord(id: "\(jstr(r, "number"))-\(r["date"] as? Double ?? 0)-\(rc.count)",
                                         dir: jstr(r, "dir"), number: jstr(r, "number"),
                                         missed: r["missed"] as? Bool ?? false,
                                         dur: jstr(r, "dur"),
                                         date: r["date"] as? Double ?? 0))
                }
            }
            recents = rc.sorted { $0.date > $1.date }
            adoptCallFromHub()
        case "contacts":
            var out: [SBContact] = []
            if let list = d["list"] as? [[String: Any]] {
                for c in list {
                    let name = jstr(c, "name"); let num = jstr(c, "num")
                    guard !num.isEmpty else { continue }
                    out.append(SBContact(id: num + "-" + name, name: name, num: num, label: jstr(c, "label")))
                }
            }
            contacts = out
        case "sms.in":
            let from = jstr(d, "from")
            let body = jstr(d, "body")
            let date = d["date"] as? Double ?? (Date().timeIntervalSince1970 * 1000)
            if let i = threads.firstIndex(where: { normalized($0.address) == normalized(from) }) {
                let id = "\(from)-\(date)-\(threads[i].messages.count)"
                threads[i].messages.append(SBMessage(id: id, dir: "in", body: body, date: date))
                threads[i].date = date
                if viewedAddress != from { threads[i].unread += 1 }
                threads.sort { $0.date > $1.date }
            } else {
                let th = SBThread(address: from, name: "", date: date,
                                  messages: [SBMessage(id: "\(from)-\(date)-0", dir: "in", body: body, date: date)])
                threads.insert(th, at: 0)
            }
            if let otpCode = d["otp"] as? String, !otpCode.isEmpty {
                otp = OTPInfo(code: otpCode, from: from)
                log.add("OTP: \(otpCode) from \(from) — card shown")
            }
        case "sms.sent":
            toast = (d["ok"] as? Bool ?? false) ? "Message sent" : "Send failed"
        case "call.ring":
            let n = jstr(d, "number")
            lastRing = n
            call = .ringing(number: n, name: resolveName(n))
            CallCenter.shared.bridgeRing(number: n, name: resolveName(n))
            AudioEngine.shared.prime()
        case "call.state":
            let st = jstr(d, "state")
            let n = jstr(d, "number")
            switch st {
            case "ringing":
                lastRing = n.isEmpty ? lastRing : n
                let num = n.isEmpty ? (lastRing ?? "") : n
                call = .ringing(number: num, name: resolveName(num))
                CallCenter.shared.bridgeRing(number: num, name: resolveName(num))
                AudioEngine.shared.prime()
            case "offhook":
                let num = n.isEmpty ? (lastRing ?? "") : n
                call = .active(number: num, name: resolveName(num), t: 0)
                CallCenter.shared.bridgeConnected()
                AudioEngine.shared.start()
            case "idle":
                call = .idle
                callSeconds = 0
                CallCenter.shared.bridgeEnded()
                AudioEngine.shared.stop()
            default: break
            }
        case "call.restore":
            let n = jstr(d, "number")
            lastRing = n
            call = .active(number: n, name: resolveName(n), t: 0)
            CallCenter.shared.bridgeConnected()
            AudioEngine.shared.start()
        case "call.check":
            // reply to our call.check — same shape as call.state
            apply("call.state", d)
        case "hd.state":
            hdLive = d["on"] as? Bool ?? false
        case "dtmf.ack":
            toast = (d["ok"] as? Bool ?? false) ? "Tone sent" : "Tone failed"
        case "dev.ring.ack":
            toast = (d["ok"] as? Bool ?? false) ? "Android is ringing 🔔" : "Ring failed"
        case "dev.vibrate.ack":
            toast = (d["ok"] as? Bool ?? false) ? "Android buzzed 📳" : "Buzz failed"
        case "contacts.added":
            toast = (d["ok"] as? Bool ?? false) ? "Contact saved" : "Contact add failed"
        case "log":
            log.add("HUB: \(jstr(d, "msg"))")
        case "pong":
            linked = linked || sawBootstrap
        default: break
        }
    }

    // MARK: - helpers

    func resolveName(_ num: String) -> String? {
        guard !num.isEmpty else { return nil }
        if let c = contacts.first(where: { normalized($0.num) == normalized(num) }) {
            return c.name.isEmpty ? nil : c.name
        }
        if let th = threads.first(where: { normalized($0.address) == normalized(num) }), !th.name.isEmpty { return th.name }
        return nil
    }

    /// The hub replays call.ring / call.restore right after bootstrap when a
    /// call is live — nothing to do here; those frames handle it.
    private func adoptCallFromHub() { }

    func normalized(_ num: String) -> String {
        String(num.filter { $0.isNumber }.suffix(9))
    }
}
