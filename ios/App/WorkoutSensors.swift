import AirHUDCore
import Combine
import CoreLocation
import CoreMotion
import Foundation
import HealthKit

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
    private var generation = UUID()
    private var lastStepCount = 0

    override init() {
        super.init()
        location.delegate = self
        location.activityType = .fitness
        location.desiredAccuracy = kCLLocationAccuracyBest
        location.distanceFilter = 3
        location.pausesLocationUpdatesAutomatically = false
    }
    func start(gps: Bool, phoneSteps: Bool, from start: Date) {
        stop()
        active = true; useGPS = gps; lastStepCount = 0
        if gps {
            switch location.authorizationStatus {
            case .notDetermined: gpsStatus = "Allow location to measure distance"; location.requestWhenInUseAuthorization()
            case .authorizedAlways, .authorizedWhenInUse: startLocation()
            default: gpsStatus = "Location access denied · enable in Settings"
            }
        }
        guard phoneSteps else { return }
        guard CMPedometer.isStepCountingAvailable() else { stepsStatus = "Phone steps unavailable"; return }
        let token = generation
        stepsStatus = "Waiting for iPhone motion"
        pedometer.startUpdates(from: start) { [weak self] data, error in
            DispatchQueue.main.async {
                guard let self, self.active, self.generation == token else { return }
                if error != nil {
                    self.stepsStatus = "Allow Motion & Fitness for Air HUD Dev in iPhone Settings"
                    return
                }
                guard let data else { return }
                let count = data.numberOfSteps.intValue
                guard count >= self.lastStepCount else { return }
                let delta = count - self.lastStepCount
                self.lastStepCount = count
                self.stepsStatus = "Live iPhone steps"
                self.onSteps?(delta, data.endDate)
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

final class FitbitHealthReader {
    enum DataSet { case steps, workouts }

    private let store = HKHealthStore()
    private let steps = HKQuantityType(.stepCount)
    private let sourceID = "com.fitbit.FitbitMobile"
    private var observations: [HKSampleType: HKObserverQuery] = [:]

    var available: Bool { HKHealthStore.isHealthDataAvailable() }

    private func sampleType(for data: DataSet) -> HKSampleType {
        data == .steps ? steps : .workoutType()
    }

    func authorize(_ data: DataSet) async throws {
        try await store.requestAuthorization(toShare: [], read: [sampleType(for: data)])
    }

    func observeChanges(to data: DataSet, _ onChange: @escaping @Sendable () -> Void) {
        let type = sampleType(for: data)
        guard available, observations[type] == nil else { return }
        let query = HKObserverQuery(sampleType: type, predicate: nil) { _, complete, error in
            if error == nil { onChange() }
            complete()
        }
        observations[type] = query
        store.execute(query)
    }

    deinit {
        for query in observations.values { store.stop(query) }
    }

    func workouts() async throws -> [WorkoutLog] {
        let query = HKSampleQueryDescriptor(predicates: [.workout()], sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)])
        return try await query.result(for: store).compactMap { workout in
            guard workout.sourceRevision.source.bundleIdentifier.caseInsensitiveCompare(sourceID) == .orderedSame else { return nil }
            let start = workout.startDate
            let end = workout.endDate
            let workoutType = workout.workoutActivityType.rawValue
            let syncID = workout.metadata?[HKMetadataKeySyncIdentifier] as? String
            let key = syncID.flatMap { $0.isEmpty ? nil : "sync:\($0)" }
                ?? "interval:\(workoutType):\(start.timeIntervalSinceReferenceDate):\(end.timeIntervalSinceReferenceDate)"
            let distance = workout.totalDistance?.doubleValue(for: .meter()) ?? 0
            return WorkoutLog(id: workout.uuid, title: Self.title(for: workout), start: start, end: end,
                              activeSeconds: workout.duration, distanceMeters: distance > 0 && distance.isFinite ? distance : nil,
                              googleHealthKey: key)
        }
    }

    private static func title(for workout: HKWorkout) -> String {
        let indoor = workout.metadata?[HKMetadataKeyIndoorWorkout] as? Bool == true
        switch workout.workoutActivityType {
        case .running: return indoor ? "Treadmill run" : "Run"
        case .walking: return indoor ? "Treadmill walk" : "Walk"
        case .cycling: return indoor ? "Indoor cycling" : "Cycling"
        case .traditionalStrengthTraining, .functionalStrengthTraining: return "Strength training"
        case .highIntensityIntervalTraining: return "Interval training"
        case .crossTraining, .mixedCardio: return "Cross training"
        case .coreTraining: return "Core training"
        case .elliptical: return "Elliptical"
        case .rowing: return "Rowing"
        case .stairClimbing, .stairs: return "Stairs"
        case .hiking: return "Hike"
        case .swimming: return "Swim"
        case .yoga: return "Yoga"
        case .pilates: return "Pilates"
        case .dance: return "Dance"
        default: return "Workout"
        }
    }

    func samples(from start: Date, through end: Date) async throws -> [WorkoutStepSample] {
        let window = HKQuery.predicateForSamples(withStart: start, end: end)
        let query = HKSampleQueryDescriptor(predicates: [.quantitySample(type: steps, predicate: window)],
                                            sortDescriptors: [])
        return try await query.result(for: store).compactMap { sample in
            guard sample.sourceRevision.source.bundleIdentifier.caseInsensitiveCompare(sourceID) == .orderedSame,
                  sample.metadata?[HKMetadataKeyWasUserEntered] as? Bool != true else { return nil }
            return WorkoutStepSample(start: sample.startDate, end: sample.endDate,
                                     count: sample.quantity.doubleValue(for: .count()))
        }
    }

    func todayTotal(in day: DateInterval) async throws -> Int? {
        let window = HKQuery.predicateForSamples(withStart: day.start, end: day.end, options: .strictStartDate)
        let query = HKStatisticsQueryDescriptor(predicate: .quantitySample(type: steps, predicate: window),
                                                options: [.cumulativeSum, .separateBySource])
        let statistics = try await query.result(for: store)
        guard let statistics,
              let source = statistics.sources?.first(where: {
                  $0.bundleIdentifier.caseInsensitiveCompare(sourceID) == .orderedSame
              }),
              let count = statistics.sumQuantity(for: source)?.doubleValue(for: .count()) else { return nil }
        return Int(exactly: count.rounded())
    }
}
