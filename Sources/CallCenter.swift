import Foundation
import CallKit
import AVFoundation

/// CallKit front-end for SIMBridge (v1 native shell).
///
/// The web page keeps owning the call logic and the audio (WebAudio +
/// getUserMedia over the WebSocket relay). CallKit only mirrors what the page
/// does so the iPhone gets the REAL native incoming-call experience:
/// full-screen / lock-screen call card, a loud custom ringtone on the ringer
/// volume, native Answer / Decline buttons.
///
/// Events are produced by an injected user script that wraps the page's own
/// global functions (armRing / doAnswer / decline / disarmRing).
final class CallCenter: NSObject, CXProviderDelegate {
    static let shared = CallCenter()

    // Wired by AppDelegate.
    var onAnswer: (() -> Void)?
    var onDecline: (() -> Void)?

    private let provider = CXProvider(configuration: CallCenter.makeConfig())
    private let controller = CXCallController()
    private var uuid: UUID?
    private var state: CallState = .none
    private var answerSeen = false

    private enum CallState { case none, incoming, connected, ended }

    static func makeConfig() -> CXProviderConfiguration {
        let c = CXProviderConfiguration(localizedName: "SIMBridge")
        c.ringtoneName = "ringtone.caf"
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

    // MARK: - Page events

    /// armRing() fired on the page → a call is ringing.
    func pageRing(snapshot: String) {
        guard state != .connected, state != .incoming else { return }
        let name = Self.field(snapshot, "name")
        let number = Self.field(snapshot, "number")
        let display = name.isEmpty ? (number.isEmpty ? "SIMBridge call" : number) : name
        answerSeen = false
        uuid = UUID()
        state = .incoming
        let update = CXCallUpdate()
        update.hasVideo = false
        if !name.isEmpty { update.localizedCallerName = display }
        update.remoteHandle = CXHandle(type: .phoneNumber, value: display)
        guard let u = uuid else { return }
        provider.reportNewIncomingCall(with: u, update: update) { _ in }
    }

    /// doAnswer() fired on the page → the call was answered inside the page
    /// (or natively: the page answers right after the native action too).
    func pageAnswer(snapshot: String) {
        guard state == .incoming, !answerSeen else { return }
        answerSeen = true
        requestAnswer()
    }

    /// decline() fired on the page.
    func pageDecline(snapshot: String) {
        if state == .incoming || state == .connected { endNative() }
    }

    /// Fired ~0.9 s after disarmRing() — the page just closed its ring state.
    /// Decide the native call's fate from the page's live phase (queried via JS).
    func pageDisarmAfter(phase: String) {
        switch state {
        case .incoming:
            if answerSeen {
                // Answer in progress; the phase may lag behind the server confirm.
                if phase == "active" { markConnected() }
                // else: keep waiting, pollConnected() is already running.
            } else if phase != "ringing" {
                // No answer happened: declined from the page, or the 15 s expiry.
                endNative()
            }
        case .connected:
            if phase != "active" && phase != "ringing" { endNative() }
        default: break
        }
    }

    // MARK: - Native-driven transitions

    func markConnectedPublic() {
        markConnected()
    }

    /// Called when the user changes the connection settings — tear down any
    /// native call card so it never goes stale across a reconnect.
    func endNativeIfAny() {
        if state == .incoming || state == .connected { endNative() }
        else { state = .none; uuid = nil }
    }

    func nativeAnswered() {
        answerSeen = true
        if state == .incoming { state = .connected }
    }

    func endNative() {
        state = .ended
        guard let u = uuid else { return }
        let action = CXEndCallAction(callUUID: u)
        let tx = CXTransaction(action: action)
        controller.request(tx) { _ in }
        provider.reportCall(with: u, endedAt: Date(), reason: .remoteEnded)
        uuid = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { if self.state == .ended { self.state = .none } }
    }

    private func requestAnswer() {
        guard let u = uuid else { return }
        let action = CXAnswerCallAction(callUUID: u)
        let tx = CXTransaction(action: action)
        controller.request(tx) { _ in }
    }

    private func markConnected() {
        guard state == .incoming else { return }
        state = .connected
    }

    private static func field(_ json: String, _ key: String) -> String {
        // Tiny extractor for {"phase":"..","name":"..","number":".."} — no JSON dep needed.
        guard let range = json.range(of: "\"\(key)\":\"") else { return "" }
        let tail = json[range.upperBound...]
        if let end = tail.firstIndex(of: "\"") { return String(tail[..<end]) }
        return ""
    }

    // MARK: - CXProviderDelegate

    func providerDidReset(_ provider: CXProvider) {
        state = .none
        uuid = nil
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        state = .connected
        action.fulfill()
        onAnswer?() // tells the page to run doAnswer()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        action.fulfill()
        let wasIncoming = (state == .incoming)
        state = .ended
        uuid = nil
        if wasIncoming { onDecline?() } // tells the page to run decline()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { if self.state == .ended { self.state = .none } }
    }

    func provider(_ provider: CXProvider, didActivateAudioSession session: AVAudioSession) { }
    func provider(_ provider: CXProvider, didDeactivateAudioSession session: AVAudioSession) { }
}
