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
    // BUILD-30 MEDIA: device-to-device file/photo transfer over the LAN bridge
    // (NOT SMS — plain files across the WS link, $0, no cloud).
    @Published var media: [SBMedia] = []
    // NOTIF-TAP NAVIGATION: a tapped SMS banner must land INSIDE that chat.
    // pendingChatAddress is consumed by MessagesView (push + clear);
    // pendingTab switches the Files tab for file banners.
    @Published var pendingChatAddress: String = ""
    @Published var pendingTab: Int?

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
            content.userInfo = ["address": from]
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

    // MARK: - BUILD-30 media transfer (iPhone ⇄ Android, LAN, $0)
    // Wire: file.begin {id,name,mime,size} → file.chunk {id,i,b64} → file.end|file.abort {id}.
    // Voice-first: the chunk pump slows to 4 chunk/s while a call is live.

    static let mediaCap = 50 * 1024 * 1024

    private var fileRx: [String: (name: String, mime: String, size: Int, data: Data)] = [:]

    private func entry(_ id: String) -> SBMedia? { media.first(where: { $0.id == id }) }

    private func mediaIn(_ d: [String: Any]) {
        let id = jstr(d, "id")
        let name = (jstr(d, "name") as NSString).lastPathComponent
        let mime = jstr(d, "mime")
        let size = d["size"] as? Int ?? 0
        guard !id.isEmpty, !name.isEmpty, size <= Bridge.mediaCap else {
            log.add("MEDIA: rejected incoming \(name.isEmpty ? id : name) (cap or bad header)")
            send(["t": "file.abort", "id": id])
            return
        }
        fileRx[id] = (name, mime, size, Data())
        DispatchQueue.main.async {
            let m = SBMedia(id: id, name: name, mime: mime, size: size, outgoing: false)
            m.progress = 0
            self.media.insert(m, at: 0)
        }
        log.add("MEDIA: incoming \(name) (\(size / 1024) KB)")
    }

    private func mediaChunk(_ d: [String: Any]) {
        let id = jstr(d, "id")
        guard var s = fileRx[id], let b64 = d["b64"] as? String,
              let raw = Data(base64Encoded: b64), s.data.count + raw.count <= Bridge.mediaCap else {
            if fileRx[id] == nil { log.add("MEDIA: chunk for unknown id — ignored") }
            return
        }
        s.data.append(raw)
        fileRx[id] = s
        let p = s.size > 0 ? Double(s.data.count) / Double(s.size) : 0
        DispatchQueue.main.async {
            self.entry(id)?.progress = min(0.99, p)
        }
    }

    private func mediaEnd(_ d: [String: Any]) {
        let id = jstr(d, "id")
        guard let s = fileRx.removeValue(forKey: id) else { return }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SIMBridge", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970 * 1000) % 10000000
        let safe = "\(stamp)-\(s.name)"
        let url = dir.appendingPathComponent(safe)
        try? s.data.write(to: url)
        DispatchQueue.main.async {
            if let m = self.entry(id) {
                m.localPath = url.path
                m.progress = 1
            }
            self.toast = "Received \(s.name)"
        }
        log.add("MEDIA: saved \(safe) (\(s.data.count / 1024) KB)")
        // Beacon-wake path: app may be headless — banner it.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if UIApplication.shared.applicationState != .active {
                let content = UNMutableNotificationContent()
                content.title = "File received"
                content.body = s.name
                content.sound = .default
                content.userInfo = ["tab": "files"]
                let req = UNNotificationRequest(identifier: "file-\(id)", content: content, trigger: nil)
                UNUserNotificationCenter.current().add(req)
            }
        }
    }

    private func mediaAbort(_ d: [String: Any]) {
        let id = jstr(d, "id")
        fileRx.removeValue(forKey: id)
        DispatchQueue.main.async {
            if let m = self.entry(id) { m.failed = true }
        }
        log.add("MEDIA: transfer aborted (\(id))")
    }

    /// User tapped a local notification banner (AppDelegate → here).
    func handleNotifTap(_ info: [AnyHashable: Any]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let addr = info["address"] as? String, !addr.isEmpty {
                self.pendingChatAddress = addr
                self.log.add("NOTIF: opening chat \(addr)")
            } else if (info["tab"] as? String) == "files" {
                self.pendingTab = 4
            }
        }
    }

    // MARK: sending

    /// PhotosPicker item (bytes already loaded). Preview thumbnails ride along.
    func sendMediaData(_ data: Data, name: String, mime: String, localPath: String?, preview: Data?) {
        guard data.count > 0, data.count <= Bridge.mediaCap else { toast = "File too large (max 50 MB)"; return }
        guard linked else { toast = "Not connected"; return }
        let id = UUID().uuidString
        DispatchQueue.main.async {
            let m = SBMedia(id: id, name: name, mime: mime, size: data.count, outgoing: true)
            m.localPath = localPath
            m.preview = preview
            m.progress = 0
            self.media.insert(m, at: 0)
        }
        send(["t": "file.begin", "id": id, "name": name, "mime": mime, "size": data.count])
        log.add("MEDIA: sending \(name) (\(data.count / 1024) KB)")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.pumpFile(id: id, data: data)
        }
    }

    /// Any file from the Files picker (security-scoped URL).
    func sendFileURL(_ url: URL) {
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { toast = "Cannot read file"; return }
        let mime = mimeFor(url.lastPathComponent)
        sendMediaData(data, name: url.lastPathComponent, mime: mime,
                      localPath: url.path, preview: mime.hasPrefix("image/") ? data : nil)
    }

    private func pumpFile(id: String, data: Data) {
        let chunkSize = 192 * 1024
        var offset = 0
        var i = 0
        var lastTick = Date()
        while offset < data.count {
            if !linked { break }   // transport died — abort below
            let end = min(offset + chunkSize, data.count)
            let sub = data.subdata(in: offset..<end)
            send(["t": "file.chunk", "id": id, "i": i, "b64": sub.base64EncodedString()])
            offset = end
            i += 1
            // VOICE-FIRST LAW: while a call is live, throttle hard so file
            // chunks never compete with the 20 ms audio frames.
            let busy = call.isOnActiveCall
            Thread.sleep(forTimeInterval: busy ? 0.25 : 0.02)
            if Date().timeIntervalSince(lastTick) > 0.3 {
                lastTick = Date()
                let p = Double(offset) / Double(max(1, data.count))
                DispatchQueue.main.async { self.entry(id)?.progress = min(0.99, p) }
            }
        }
        let done = offset >= data.count && linked
        if done {
            send(["t": "file.end", "id": id])
            log.add("MEDIA: sent \(i) chunks ✓")
        } else {
            send(["t": "file.abort", "id": id])
            log.add("MEDIA: send aborted (transport)")
        }
        DispatchQueue.main.async {
            if let m = self.entry(id) {
                m.progress = done ? 1 : 0
                m.failed = !done
            }
        }
    }

    private func mimeFor(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic", "heif": return "image/heic"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "wav": return "audio/wav"
        case "pdf": return "application/pdf"
        case "txt": return "text/plain"
        case "zip": return "application/zip"
        case "doc", "docx": return "application/msword"
        case "xls", "xlsx": return "application/vnd.ms-excel"
        default: return "application/octet-stream"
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
    // BUTTONS LAW (field build 34: in-call mute/speaker felt dead). Both act
    // ONLY on the iPhone now: mute stops the uplink frames (the engine already
    // mutes the Poco mic — muteMic law), speaker switches the iPhone output.
    // The old Android sends were harmful: call.speaker opened the POCO's
    // speakerphone (acoustic echo in the room), call.mute's
    // setMicrophoneMute is a no-op on MIUI and only confused the feedback.
    func setMute(_ on: Bool)           { callMuted = on; NativeLink.shared.setMuted(on) }
    func setSpeaker(_ on: Bool)        { callSpeaker = on; NativeLink.shared.setSpeaker(on) }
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
        case "file.begin":
            mediaIn(d)
        case "file.chunk":
            mediaChunk(d)
        case "file.end":
            mediaEnd(d)
        case "file.abort":
            mediaAbort(d)
        case "sms.sent":
            toast = (d["ok"] as? Bool ?? false) ? "Message sent" : "Send failed"
        case "call.ring":
            let n = jstr(d, "number")
            lastRing = n.isEmpty ? lastRing : n
            if ownDial {
                // DIAL-ECHO LAW part 2 (field: iPhone card raised while dialing
                // OUT). MIUI reports CALL_STATE_RINGING for outgoing dials too,
                // and the Android RING FALLBACK then broadcasts a `call.ring`
                // (different type than `call.state ringing`!) — never raise a
                // CallKit call while our own dial is in flight.
                log.add("CALL: own-dial call.ring — CallKit ring suppressed")
            } else {
                call = .ringing(number: n, name: resolveName(n))
                CallCenter.shared.bridgeRing(number: n, name: resolveName(n))
            }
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
            if ownDial {
                // OUTGOING-ECHO LAW (field build 32: the mid-call reconnect
                // restore raised the CallKit banner with "Unknown" during OUR
                // dial). Our call: no card, keep the dialed number on screen.
                let dn: String
                if case .dialing(let d2, _) = call { dn = d2 } else { dn = lastRing ?? n }
                call = .active(number: dn, name: resolveName(dn), t: 0)
                CallCenter.shared.bridgeConnected(number: dn, name: resolveName(dn), selfDialed: true)
                NativeLink.shared.start()
            } else {
                lastRing = n
                call = .active(number: n, name: resolveName(n), t: 0)
                CallCenter.shared.bridgeConnected(number: n, name: resolveName(n))
                NativeLink.shared.start()
            }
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

// MARK: - BUILD-30 media entry (device-to-device transfer list row)
final class SBMedia: Identifiable, ObservableObject {
    // ObservableObject (CI error law): TransferRow observes instances directly
    // via @ObservedObject — progress/failed/localPath publish per-row updates.

    let id: String
    var name: String
    var mime: String
    var size: Int
    var ts: Date
    var outgoing: Bool
    @Published var localPath: String?
    var preview: Data?
    @Published var progress: Double = 1.0
    @Published var failed = false

    var isImage: Bool {
        if mime.hasPrefix("image/") { return true }
        return ["jpg", "jpeg", "png", "gif", "webp", "heic", "bmp"]
            .contains((name as NSString).pathExtension.lowercased())
    }
    var isVideo: Bool { mime.hasPrefix("video/") }

    init(id: String, name: String, mime: String, size: Int, outgoing: Bool) {
        self.id = id
        self.name = name
        self.mime = mime
        self.size = size
        self.ts = Date()
        self.outgoing = outgoing
    }
}
