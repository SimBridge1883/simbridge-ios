import Foundation
import CoreLocation
import UIKit

/// WakeMonitor (option B — the web app is GONE): the Android phone advertises
/// the SIMBridge iBeacon whenever it needs us (incoming SMS / call.ring /
/// beacon.test). iOS region monitoring relaunches this app IN THE BACKGROUND
/// when the beacon APPEARS — even after iOS killed it (no cloud, $0, no web
/// app; this is the same doorbell twinimy uses). On entry we restart the
/// pipeline headless: NativeLink connects, the queued call.ring reaches
/// CallKit, the SMS reaches the Messages tab.
///
/// Requires: Location permission = ALWAYS (user grants once from Settings tab)
/// + UIBackgroundModes "location" (project.yml) + Android BLUETOOTH_ADVERTISE.
/// The beacon UUID MUST match BleWake.UUID16 on the Android side.
final class WakeMonitor: NSObject, CLLocationManagerDelegate {
    static let shared = WakeMonitor()
    static let beaconUUID = "6F3F7B1E-1883-4C0A-9B7D-2E1D5A9C4B10"
    private static let regionID = "simbridge-wake"

    private let lm = CLLocationManager()
    private var monitoring = false
    private let log = ConnectionLog.shared

    private override init() {
        super.init()
        lm.delegate = self
    }

    var enabled: Bool { UserDefaults.standard.bool(forKey: "sb_wake_enabled") }

    var statusText: String {
        let st = lm.authorizationStatus
        let auth = st == .authorizedAlways ? "Always ✓" : (st == .authorizedWhenInUse ? "While-Using (need Always)" : "not granted")
        return "Beacon wake \(enabled ? "ON" : "OFF") · location \(auth)"
    }

    func requestEnable() {
        UserDefaults.standard.set(true, forKey: "sb_wake_enabled")
        log.add("WAKE: requesting Always location")
        lm.requestAlwaysAuthorization()
        startIfAuthorized()
    }

    func disable() {
        UserDefaults.standard.set(false, forKey: "sb_wake_enabled")
        stop()
    }

    func startIfAuthorized() {
        guard enabled else { return }
        guard lm.authorizationStatus == .authorizedAlways else {
            log.add("WAKE: waiting for Always location")
            return
        }
        guard CLLocationManager.isMonitoringAvailable(for: CLBeaconRegion.self) else {
            log.add("WAKE: region monitoring unavailable on this device")
            return
        }
        guard !monitoring else { return }
        let region = CLBeaconRegion(
            clBeaconIdentityConstraint: CLBeaconIdentityConstraint(uuid: UUID(uuidString: Self.beaconUUID)!),
            identifier: Self.regionID)
        region.notifyOnEntry = true
        region.notifyOnExit = true
        region.notifyEntryStateOnDisplay = true
        lm.startMonitoring(for: region)
        monitoring = true
        log.add("WAKE: monitoring SIMBridge beacon — enter wakes the app")
    }

    func stop() {
        guard monitoring else { return }
        monitoring = false
        let region = CLBeaconRegion(
            clBeaconIdentityConstraint: CLBeaconIdentityConstraint(uuid: UUID(uuidString: Self.beaconUUID)!),
            identifier: Self.regionID)
        lm.stopMonitoring(for: region)
        log.add("WAKE: monitoring stopped")
    }

    // MARK: - CLLocationManagerDelegate

    func locationManager(_ manager: CLLocationManager, didChangeAuthorization status: CLAuthorizationStatus) {
        log.add("WAKE: location status → \(status.rawValue)")
        startIfAuthorized()
    }

    func locationManager(_ manager: CLLocationManager, didStartMonitoringFor region: CLRegion) {
        log.add("WAKE: monitoring started (\(region.identifier))")
        lm.requestState(for: region)
    }

    func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        guard region.identifier == Self.regionID else { return }
        log.add("WAKE: ANDROID BEACON SEEN — waking the link")
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let bg = UIApplication.shared.beginBackgroundTask(expirationHandler: nil)
        AppDelegate.shared?.wakePipeline()
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) {
            UIApplication.shared.endBackgroundTask(bg)
        }
    }

    func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        if region.identifier == Self.regionID {
            log.add("WAKE: beacon gone — doorbell re-armed")
        }
    }

    func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) {
        monitoring = false
        log.add("WAKE: monitoring failed: \(error.localizedDescription)")
    }

    func locationManager(_ manager: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion) {
        if region.identifier == Self.regionID, state == .inside, !Bridge.shared.linked {
            // App relaunched while the beacon was already up (cold wake path).
            log.add("WAKE: inside beacon region at boot — waking the link")
            AppDelegate.shared?.wakePipeline()
        }
    }
}
