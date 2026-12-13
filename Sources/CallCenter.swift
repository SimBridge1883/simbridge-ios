import Foundation
import CallKit
import AVFoundation

/// CallKit front-end for SIMBridge (v2.0 — BRIDGE-DRIVEN).
///
/// v1.x mirrored the web page via injected JS hooks. v2.0 has no web page —
/// the native WS client (Bridge) delivers call.ring / call.state and this
/// class turns them into the REAL native call card: lock-screen card, loud
/// ring on ringer volume, native Answer / Decline buttons.
final class CallCenter: NSObject, CXProviderDelegate {
    static let shared = CallCenter()

    // Wired once from AppDelegate.
    var onAnswer: (() -> Void)?
    var onDecline: (() -> Void)?

    private let provider = CXProvider(configuration: CallCenter.makeConfig())
    private let controller = CXCallController()
    private var uuid: UUID?
    private var state: CallState = .none
    private var answerSeen = false
    /// BUILD-29 RACE LAW (field: incoming call crashed ~3 s after answer).
    /// True while a REAL CallKit call is live (answered on the iPhone card or
    /// the in-app button, which fulfils the CXAnswerCallAction). Bridge then
    /// leaves the audio session ENTIRELY to CallKit: our own setCategory/
    /// setActive fired at the same instant as CallKit's activation is a
    /// concurrent-second-activation — an uncatchable ObjC exception. Late-card
    /// calls (answered on the Android hardware) keep this false, so the graph
    /// self-activates exactly like the 3.90-era path.
    private(set) var callKitCallLive = false

    private enum CallState { case none, incoming, connected, ended }

    static func makeConfig() -> CXProviderConfiguration {
        let c = CXProviderConfiguration(localizedName: "SIMBridge")
        // iOS 26 SDK removed ringtoneName — CallKit plays the default ringtone
        // on the RINGER volume (still a real, loud ring).
        c.maximumCallGroups = 1
        c.maximumCallsPerCallGroup = 1
        c.supportsVideo = false
        c.includesCallsInRecents = false
        return c
    }

    override init() {
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    // MARK: - Bridge events (v2.0 source of truth)

    /// Bridge saw call.ring (or a ringing bootstrap replay) — show the native card.
    func bridgeRing(number: String, name: String?) {
        guard state != .connected, state != .incoming else { return }
        answerSeen = false
        uuid = UUID()
        state = .incoming
        let display = name ?? (number.isEmpty ? "SIMBridge call" : number)
        let update = CXCallUpdate()
        update.hasVideo = false
        if let name, !name.isEmpty { update.localizedCallerName = display }
        update.remoteHandle = CXHandle(type: .phoneNumber, value: display)
        guard let u = uuid else { return }
        provider.reportNewIncomingCall(with: u, update: update) { _ in }
    }

    /// Bridge saw offhook — the call is connected.
    /// - Parameters: identity for the LATE-CARD path (ring was lost, the user
    ///   answered on the Android, and call.restore arrived with state == .none).
    ///   `selfDialed` = the dial originated from THIS iPhone (BUILD-28 CRASH
    ///   LAW, field: own-dial crashed mid-call). A self-dialed call has NO
    ///   CallKit call — reporting the LATE-CARD here raised a PHANTOM incoming
    ///   card mid-call; CallKit re-activated the session under the RUNNING
    ///   graph (no rebind) and the app crashed. Self-dialed calls live
    ///   entirely in-app; only ring-answered calls surface in CallKit.
    func bridgeConnected(number: String, name: String?, selfDialed: Bool = false) {
        guard state != .connected else { return }
        if state == .incoming {
            if !answerSeen { answerSeen = true; requestAnswer() }
            markConnected()
            return
        }
        if selfDialed {
            state = .connected
            answerSeen = true
            uuid = nil
            return
        }
        // 3.90 LATE-CARD with real identity (field: the card said "SIMBridge
        // call" / "Unknown" because the synthesized path had no caller info).
        uuid = UUID()
        state = .connected
        answerSeen = true
        let display = name ?? (number.isEmpty ? "SIMBridge call" : number)
        let update = CXCallUpdate()
        update.hasVideo = false
        if let name, !name.isEmpty { update.localizedCallerName = display }
        update.remoteHandle = CXHandle(type: .phoneNumber, value: display)
        guard let u = uuid else { return }
        // NO completion-closure member access here: in ObjC completion closures
        // Swift can resolve weak self to NSObject (field build 6 error law),
        // and CXProvider has no connectedAt-only report variant anyway. The
        // incoming card alone is the surface; endNative() (idle) closes it.
        provider.reportNewIncomingCall(with: u, update: update) { _ in }
    }

    /// Bridge saw idle — the call is over.
    func bridgeEnded() {
        if state == .incoming || state == .connected { endNative() }
        else { state = .none; uuid = nil; callKitCallLive = false }
    }

    /// The user answered from the IN-APP ring buttons (not the system card).
    /// Fulfil the pending CXAnswerCallAction NOW so CallKit — not our code —
    /// performs the one and only session activation (BUILD-29 RACE LAW).
    func answerFromApp() {
        if state == .incoming, !answerSeen {
            answerSeen = true
            callKitCallLive = true
            requestAnswer()
        }
    }

    // MARK: - Native-driven transitions

    /// Called when the user changes the connection settings — tear down any
    /// native call card so it never goes stale across a reconnect.
    func endNativeIfAny() {
        if state == .incoming || state == .connected { endNative() }
        else { state = .none; uuid = nil }
    }

    func endNative() {
        state = .ended
        guard let u = uuid else { return }
        let action = CXEndCallAction(call: u)
        let tx = CXTransaction(action: action)
        controller.request(tx) { _ in }
        provider.reportCall(with: u, endedAt: Date(), reason: .remoteEnded)
        uuid = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { if self.state == .ended { self.state = .none } }
    }

    private func requestAnswer() {
        guard let u = uuid else { return }
        let action = CXAnswerCallAction(call: u)
        let tx = CXTransaction(action: action)
        controller.request(tx) { _ in }
    }

    private func markConnected() {
        guard state == .incoming else { return }
        state = .connected
    }

    // MARK: - CXProviderDelegate

    func providerDidReset(_ provider: CXProvider) {
        state = .none
        uuid = nil
        callKitCallLive = false
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        state = .connected
        action.fulfill()
        callKitCallLive = true
        if !answerSeen { answerSeen = true; onAnswer?() }   // → Bridge.answer()
        else { /* answered via answerFromApp — call.answer already sent */ }
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        action.fulfill()
        let wasIncoming = (state == .incoming)
        state = .ended
        callKitCallLive = false
        uuid = nil
        if wasIncoming { onDecline?() }   // → Bridge.endCall()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { if self.state == .ended { self.state = .none } }
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        // OPTION-B LAW (field log 00:25:39): CallKit has ALREADY activated this
        // session — setCategory/setActive here throws 'Session activation
        // failed' and the mic dies. Hand the LIVE session to the native graph.
        // KEEPALIVE LAW (field 02:30): the background keepalive player sits on
        // a .playback session and fights playAndRecord during calls — pause it.
        AppDelegate.shared?.setKeepalivePaused(true)
        NativeLink.shared.callKitAudioActivated()
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        // Session deactivation happens INSIDE the serialized audio queue after
        // the graph stops (NativeLink.callKitAudioDeactivated) — touching the
        // session here on CallKit's own queue raced the graph (crash law).
        AppDelegate.shared?.setKeepalivePaused(false)
        NativeLink.shared.callKitAudioDeactivated()
    }
}
