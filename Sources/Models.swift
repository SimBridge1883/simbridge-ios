import Foundation

// MARK: - Wire models (1:1 with BridgeServer bootstrapJson / broadcasts, 3.87)

struct DeviceStatus: Equatable {
    var device: String = ""
    var ip: String = ""
    var sim: String = ""
    var battery: Int = -1
    var charging: Bool = false
    var signal: Int = -1
    var ramUsed: Int = 0
    var ramTotal: Int = 0
    var storUsed: Int = 0
    var storTotal: Int = 0
    var pushStatus: String = ""
    var pushSubs: Int = 0
    var engineLive: Bool = false
    var mobileData: Bool = false
    var hotspotOn: Bool = false
    var simCount: Int = 1
    var token: String = ""
}

struct SBMessage: Identifiable, Equatable {
    let id: String
    var dir: String      // "in" | "out"
    var body: String
    var date: Double
    static func == (a: SBMessage, b: SBMessage) -> Bool { a.id == b.id }
}

struct SBThread: Identifiable, Equatable {
    let address: String
    var name: String
    var date: Double
    var messages: [SBMessage]
    var unread: Int = 0
    var id: String { address }
}

struct CallRecord: Identifiable, Equatable {
    let id: String
    var dir: String        // "in" | "out"
    var number: String
    var missed: Bool
    var dur: String
    var date: Double
}

struct SBContact: Identifiable, Equatable {
    let id: String
    var name: String
    var num: String
    var label: String = ""
}

struct OTPInfo: Identifiable, Equatable {
    let id: UUID
    var code: String
    var from: String
    var at: Date
    init(code: String, from: String) {
        self.id = UUID()
        self.code = code
        self.from = from
        self.at = Date()
    }
}

/// Live call machine — mirrors Hub.callState ("idle" | "ringing" | "offhook").
enum CallPhase: Equatable {
    case idle
    case dialing(number: String, name: String?)
    case ringing(number: String, name: String?)
    case active(number: String, name: String?, t: Int)

    var isLive: Bool { self != .idle }
    var isDialing: Bool {
        if case .dialing = self { return true }
        return false
    }
    /// Boolean predicates — used instead of `if case` pattern conditions inside
    /// SwiftUI ViewBuilders (pattern conditions in builders are fragile).
    var isRinging: Bool {
        if case .ringing = self { return true }
        return false
    }
    var isOnActiveCall: Bool {
        if case .active = self { return true }
        return false
    }
}

// MARK: - JSON helpers

extension DeviceStatus {
    static func from(_ d: [String: Any]) -> DeviceStatus {
        var s = DeviceStatus()
        s.device = d["device"] as? String ?? ""
        s.ip = d["ip"] as? String ?? ""
        s.sim = d["sim"] as? String ?? ""
        s.battery = d["battery"] as? Int ?? -1
        s.charging = d["charging"] as? Bool ?? false
        s.signal = d["signal"] as? Int ?? -1
        s.ramUsed = d["ram_used"] as? Int ?? 0
        s.ramTotal = d["ram_total"] as? Int ?? 0
        s.storUsed = d["stor_used"] as? Int ?? 0
        s.storTotal = d["stor_total"] as? Int ?? 0
        s.pushStatus = d["push_status"] as? String ?? ""
        s.pushSubs = d["push_subs"] as? Int ?? 0
        s.engineLive = d["engine_live"] as? Bool ?? false
        s.mobileData = d["mobile_data"] as? Bool ?? false
        s.hotspotOn = d["hotspot_on"] as? Bool ?? false
        s.simCount = d["sim_count"] as? Int ?? 1
        s.token = d["token"] as? String ?? ""
        return s
    }
}

/// tiny non-throwing string extractor for {t, ...} frames that carry extra
/// fields we read as strings regardless of their JSON type.
func jstr(_ d: [String: Any], _ key: String) -> String {
    if let s = d[key] as? String { return s }
    if let n = d[key] as? NSNumber { return n.stringValue }
    return ""
}
