import AirHUDCore
import Combine
import CoreLocation
import CoreMotion
import Foundation

final class WorkoutSensors: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var gpsStatus = "GPS off"
    @Published private(set) var stepsStatus = "Phone steps off"
    var onDistance: ((Double, Date) -> Void)?
    var onSteps: ((Int, Date) -> Void)?
    private let location = CLLocationManager()
    private let pedometer = CMPedometer()
    private var tracker = DistanceTracker()
    private var active = false
    private var useGPS = false
    private var lastStepCount = 0
    private var generation = UUID()

    override init() {
        super.init()
        location.delegate = self
        location.activityType = .fitness
        location.desiredAccuracy = kCLLocationAccuracyBest
        location.distanceFilter = 3
        location.pausesLocationUpdatesAutomatically = false
    }
    func start(gps: Bool) {
        stop()
        active = true; useGPS = gps; lastStepCount = 0
        if gps {
            switch location.authorizationStatus {
            case .notDetermined: gpsStatus = "Allow location to measure distance"; location.requestWhenInUseAuthorization()
            case .authorizedAlways, .authorizedWhenInUse: startLocation()
            default: gpsStatus = "Location access denied · enable in Settings"
            }
        }
        guard CMPedometer.isStepCountingAvailable() else { stepsStatus = "Phone steps unavailable"; return }
        let token = generation
        stepsStatus = "Counting phone steps"
        pedometer.startUpdates(from: Date()) { [weak self] data, error in
            DispatchQueue.main.async {
                guard let self, self.active, self.generation == token else { return }
                guard let data, error == nil else { self.stepsStatus = "Motion access unavailable"; return }
                let count = data.numberOfSteps.intValue
                let delta = max(0, count - self.lastStepCount)
                self.lastStepCount = count
                self.onSteps?(delta, Date())
            }
        }
    }
    private func startLocation() {
        guard active, useGPS else { return }
        gpsStatus = "Acquiring GPS"
        location.allowsBackgroundLocationUpdates = true
        location.showsBackgroundLocationIndicator = true
        location.startUpdatingLocation()
    }
    func stop() {
        active = false; generation = UUID(); tracker.reset()
        location.stopUpdatingLocation(); location.allowsBackgroundLocationUpdates = false
        pedometer.stopUpdates(); gpsStatus = "GPS off"; stepsStatus = "Phone steps off"
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard active, useGPS else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse: startLocation()
        case .denied, .restricted: gpsStatus = "Location access denied · enable in Settings"
        default: break
        }
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard active, useGPS else { return }
        let now = Date()
        for point in locations {
            let fix = GPSFix(latitude: point.coordinate.latitude, longitude: point.coordinate.longitude,
                             accuracy: point.horizontalAccuracy, timestamp: point.timestamp)
            let meters = tracker.ingest(fix, now: now)
            gpsStatus = fix.isValid && abs(now.timeIntervalSince(fix.timestamp)) <= 10 ? "GPS active · iPhone" : "Waiting for accurate GPS"
            if meters > 0 { onDistance?(meters, now) }
        }
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        gpsStatus = "GPS unavailable · \(error.localizedDescription)"
    }
}
