import Foundation
import Combine
import AVFoundation
import UserNotifications
import UIKit

/// SIMBridge state machine (v2.1) — pure parser/store over the native control
/// leg (NativeLink.swift). OPTION B (user 2026-12-12): the web app is GONE —
/// URLSessionWebSocketTask over the local Tunnel is the transport again
/// (paired with the 15 s app-level ping so the hub never evicts us; the old
/// 30 s eviction law came from sockets that never pinged), and the BLE beacon
/// (WakeMonitor.swift) wakes a killed app. Bridge only ingests/commands.
///
///   SwiftUI ──▶ Bridge ──▶ NativeLink (native WS) ──▶ Tunnel ──▶ Android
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

    private var sawBootstrap = false
    private var lastRing: String?
    /// 3.95 DIAL-ECHO LAW (field: dialing FROM the iPhone echoed a CallKit
    /// incoming-ring — the GSM ringback of our own dial arrived as call.state
    /// ringing). True from dial() until idle; suppresses the CallKit ring while
    /// our own dial is in flight. A local ringback tone replaces it.
    private var ownDial = false
    /// Local ringback while dialing from this iPhone (Apple-like: audible until
    /// the far side answers). Plays on the keepalive .playback session.
    private var ringback: AVAudioPlayer?

    private func startRingback() {
        guard ringback == nil,
              let url = Bundle.main.url(forResource: "ringtone", withExtension: "wav"),
              let p = try? AVAudioPlayer(contentsOf: url) else { return }
        p.numberOfLoops = -1
        p.volume = 0.45
        p.prepareToPlay()
        p.play()
        ringback = p
        log.add("DIAL: local ringback ON")
    }

    private func stopRingback(_ why: String) {
        if ringback != nil {
            ringback?.stop()
            ringback = nil
            log.add("DIAL: local ringback OFF (\(why))")
        }
    }

    /// SMS banner for the BEACON WAKE path: the app relaunches headless with
    /// nothing on screen — surface the message as a local notification.
    private func notifySMS(from: String, body: String) {
        // MAIN-QUEUE LAW: applicationState / UNUserNotificationCenter run on
        // the main thread only (apply() delivers WS events there today, but
        // keep this safe if a wake-path ever calls it off-main).
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let active = UIApplication.shared.applicationState == .active
            let viewingHere = self.viewedAddress == from || self.normalized(self.viewedAddress) == self.normalized(from)
            if active && viewingHere { return }   // user is reading this very chat
            let content = UNMutableNotificationContent()
            content.title = self.resolveName(from) ?? from
            content.body = body.isEmpty ? "📷 Media message" : body
            content.sound = .default
            let req = UNNotificationRequest(identifier: "sms-\(Int(Date().timeIntervalSince1970 * 1000))",
                                            content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req)
            self.log.add("NOTIF: SMS banner from \(content.title)")
        }
    }

    /// Missed-call banner (ringing → idle without an answer).
    private func notifyMissed(_ number: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let content = UNMutableNotificationContent()
            content.title = "Missed call"
            content.body = self.resolveName(number) ?? (number.isEmpty ? "Unknown" : number)
            content.sound = .default
            let req = UNNotificationRequest(identifier: "missed-\(Int(Date().timeIntervalSince1970 * 1000))",
                                            content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req)
            self.log.add("NOTIF: missed call banner (\(content.body))")
        }
    }
    private var tickTimer: Timer?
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
        sawBootstrap = false
        NativeLink.shared.ensureControl()
    }

    func stop() {
        sawBootstrap = false
        DispatchQueue.main.async {
            self.linked = false
            self.call = .idle
            self.threads = []
            self.recents = []
            self.contacts = []
        }
        NativeLink.shared.shutdown()
    }

    // MARK: - transport up/down (reported by the WebKit page)

    func transportUp() {
        // The page announces itself (sync/contacts/call.check) on open; the
        // bootstrap frame flips `linked`.
    }

    func transportDown() {
        linked = false
    }

    // MARK: - send (out through the WebKit leg)

    func send(_ obj: [String: Any]) {
        NativeLink.shared.sendJSON(obj)
    }

    // MARK: - ingest (hub JSON → state)

    /// Fed from the page's sbJson handler (main thread).
    func ingest(_ text: String) {
        guard let data = text.data(using: .utf8),
              let d = try? JSONSerialization.jsonObject(with: data),
              let d = d as? [String: Any] else { return }
        let t = jstr(d, "t")
        apply(t, d)
    }

    // MARK: - command helpers (protocol 1:1 with BridgeServer.handleCommand)

    func dial(_ number: String) {
        // DIAL-SPAM LAW (field log: 8× "Dialing" in 5 s): one live call at a
        // time, and a dialing phase gives instant UI feedback so the user
        // never taps twice.
        if call.isLive { toast = "Already in a call"; return }
        let num = number.trimmingCharacters(in: .whitespaces)
        guard !num.isEmpty else { return }
        call = .dialing(number: num, name: resolveName(num))
        ownDial = true
        startRingback()
        send(["t": "dial", "number": num])
    }
    func sendSMS(_ to: String, _ body: String) { send(["t": "sms.send", "to": to, "body": body]) }
    func answer() {
        // BUILD-29 RACE LAW: do NOT self-activate here. The user just tapped
        // Answer (card or in-app → CXAnswerCallAction fulfilled) — CallKit is
        // activating the audio session RIGHT NOW, and our own setCategory/
        // setActive racing it is an uncatchable ObjC exception (field: incoming
        // call crashed ~3 s after answer). callKitAudioActivated() (didActivate)
        // starts the graph on the session CallKit hands us — the only
        // activation this path needs. Self-activation stays ONLY for the
        // late-card path (answered on the Android hardware, no CallKit call).
        send(["t": "call.answer"])
    }
    func endCall()                     { send(["t": "call.end"]) }
    func setMute(_ on: Bool)           { callMuted = on; NativeLink.shared.setMuted(on); send(["t": "call.mute", "on": on]) }
    func setSpeaker(_ on: Bool)        { callSpeaker = on; NativeLink.shared.setSpeaker(on); send(["t": "call.speaker", "on": on]) }
    func sendDTMF(_ digit: String)     { send(["t": "call.dtmf", "digit": digit]) }
    func ringDevice()                  { send(["t": "dev.ring"]) }
    func buzzDevice()                  { send(["t": "dev.vibrate"]) }
    func addContact(name: String, num: String) { send(["t": "contacts.add", "name": name, "number": num]) }
    func testPush()                    { send(["t": "push.test"]) }
    func testCallPush()                { send(["t": "push.testcall"]) }
    func testBeacon()                  { send(["t": "beacon.test"]) }
    func setViewing(_ address: String) {
        viewedAddress = address
        send(["t": "view", "address": address])
    }

    // MARK: - inbound parsing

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
                if viewedAddress != from && normalized(viewedAddress) != normalized(from) { threads[i].unread += 1 }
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
            notifySMS(from: from, body: body)
        case "sms.sent":
            toast = (d["ok"] as? Bool ?? false) ? "Message sent" : "Send failed"
        case "call.ring":
            let n = jstr(d, "number")
            lastRing = n
            call = .ringing(number: n, name: resolveName(n))
            CallCenter.shared.bridgeRing(number: n, name: resolveName(n))
            NativeLink.shared.prime()
        case "call.state":
            let st = jstr(d, "state")
            let n = jstr(d, "number")
            switch st {
            case "ringing":
                lastRing = n.isEmpty ? lastRing : n
                let num = n.isEmpty ? (lastRing ?? "") : n
                call = .ringing(number: num, name: resolveName(num))
                if ownDial {
                    // DIAL-ECHO LAW: this is the GSM ringback of OUR OWN dial —
                    // do NOT raise a CallKit incoming call for it; the native
                    // overlay + local ringback tone carry the feedback.
                    log.add("CALL: own-dial ringing — CallKit ring suppressed")
                } else {
                    CallCenter.shared.bridgeRing(number: num, name: resolveName(num))
                }
                NativeLink.shared.prime()
            case "offhook":
                let num = n.isEmpty ? (lastRing ?? "") : n
                stopRingback("answered")
                let wasOwnDial = ownDial
                ownDial = false
                call = .active(number: num, name: resolveName(num), t: 0)
                callSeconds = 0
                CallCenter.shared.bridgeConnected(number: num, name: resolveName(num), selfDialed: wasOwnDial)
                // BUILD-29 RACE LAW: with a real CallKit call (answered on the
                // iPhone card) didActivate owns the graph start — a self-start
                // here would fight CallKit's session activation. Self-activate
                // ONLY for the late-card/restore path (answered on the Android;
                // CallKit never fires and the card never activates a session).
                if !CallCenter.shared.callKitCallLive { NativeLink.shared.start() }
            case "idle":
                // MISSED-CALL LAW: ringing → idle without offhook = missed.
                if case .ringing(let mn, _) = call, !mn.isEmpty { notifyMissed(mn) }
                stopRingback("idle")
                ownDial = false
                if case .dialing = call { toast = "Call failed — no answer" }
                call = .idle
                callSeconds = 0
                CallCenter.shared.bridgeEnded()
                NativeLink.shared.stop()
            default: break
            }
        case "call.restore":
            let n = jstr(d, "number")
            lastRing = n
            call = .active(number: n, name: resolveName(n), t: 0)
            CallCenter.shared.bridgeConnected(number: n, name: resolveName(n))
            NativeLink.shared.start()
        case "hd.state":
            hdLive = d["on"] as? Bool ?? false
        case "dtmf.ack":
            toast = (d["ok"] as? Bool ?? false) ? "Tone sent" : "Tone failed"
        case "dev.ring.ack":
            toast = (d["ok"] as? Bool ?? false) ? "Android is ringing 🔔" : "Ring failed"
        case "dev.vibrate.ack":
            toast = (d["ok"] as? Bool ?? false) ? "Android buzzed 📳" : "Buzz failed"
        case "beacon.test.ack":
            toast = "Wake beacon fired ✅ — check the iPhone wakes"
        case "contacts.added":
            toast = (d["ok"] as? Bool ?? false) ? "Contact saved" : "Contact add failed"
        case "log":
            log.add("HUB: \(jstr(d, "msg"))")
        case "pong":
            break   // heartbeat ack — liveness is the open socket itself
        default: break
        }
    }

    // MARK: - helpers

    func resolveName(_ num: String) -> String? {
        guard !num.isEmpty else { return nil }
        // NAME-MATCH LAW (field IMG_3659/3660: contacts stored as +98…, events as
        // 0…/local formats — 9-digit suffix failed when the store had country
        // codes with different trunk prefixes). Match on the shared TAIL:
        // progressively 4→11 digits, first hit wins; digits-only compare.
        let d = num.filter { $0.isNumber }
        for take in [11, 10, 9, 8, 7, 6, 5, 4] {
            guard d.count >= take else { continue }
            let tail = String(d.suffix(take))
            if let c = contacts.first(where: { $0.num.filter { $0.isNumber }.hasSuffix(tail) }),
               !c.name.isEmpty { return c.name }
        }
        if let th = threads.first(where: { normalized($0.address) == normalized(num) }), !th.name.isEmpty { return th.name }
        return nil
    }

    func normalized(_ num: String) -> String {
        String(num.filter { $0.isNumber }.suffix(10))
    }
}
