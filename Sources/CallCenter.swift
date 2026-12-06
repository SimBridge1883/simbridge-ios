import Foundation
import CallKit
import AVFoundation

final class CallCenter: NSObject, CXProviderDelegate {
    static let shared = CallCenter()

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
    // iOS 26 SDK removed ringtoneName — default ringtone plays on the ringer volume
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

    func pageAnswer(snapshot: String) {
        guard state == .incoming, !answerSeen else { return }
        answerSeen = true
        requestAnswer()
    }

    func pageDecline(snapshot: String) {
        if state == .incoming || state == .connected { endNative() }
    }

    func pageDisarmAfter(phase: String) {
        switch state {
        case .incoming:
            if answerSeen {
                if phase == "active" { markConnected() }
            } else if phase != "ringing" {
                endNative()
            }
        case .connected:
            if phase != "active" && phase != "ringing" { endNative() }
        default: break
        }
    }

    // MARK: - Native-driven transitions

    func markConnectedPublic() { markConnected() }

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

    private static func field(_ json: String, _ key: String) -> String {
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
        onAnswer?()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        action.fulfill()
        let wasIncoming = (state == .incoming)
        state = .ended
        uuid = nil
        if wasIncoming { onDecline?() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { if self.state == .ended { self.state = .none } }
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) { }
    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) { }
}
