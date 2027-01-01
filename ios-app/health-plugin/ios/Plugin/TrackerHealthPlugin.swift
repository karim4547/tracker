import Foundation
import Capacitor
import HealthKit

// Reads daily totals from Apple Health for Karim's Tracker.
// JS: Capacitor.nativePromise("TrackerHealth", "read", { days: 7 })
@objc(TrackerHealthPlugin)
public class TrackerHealthPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "TrackerHealthPlugin"
    public let jsName = "TrackerHealth"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "available", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "request", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "read", returnType: CAPPluginReturnPromise)
    ]

    private let store = HKHealthStore()
    private let lock = NSLock()

    // key, identifier, unit
    private var sums: [(String, HKQuantityTypeIdentifier, HKUnit)] {
        return [
            ("steps", .stepCount, .count()),
            ("active", .activeEnergyBurned, .kilocalorie()),
            ("basal", .basalEnergyBurned, .kilocalorie()),
            ("exmin", .appleExerciseTime, .minute()),
            ("dist", .distanceWalkingRunning, .meterUnit(with: .kilo)),
            ("flights", .flightsClimbed, .count())
        ]
    }
    private var avgs: [(String, HKQuantityTypeIdentifier, HKUnit)] {
        let bpm = HKUnit.count().unitDivided(by: .minute())
        return [
            ("rhr", .restingHeartRate, bpm),
            ("hrv", .heartRateVariabilitySDNN, .secondUnit(with: .milli)),
            ("resp", .respiratoryRate, bpm),
            ("whr", .walkingHeartRateAverage, bpm),
            ("spo2", .oxygenSaturation, .percent())
        ]
    }
    private var latest: [(String, HKQuantityTypeIdentifier, HKUnit)] {
        let vo2 = HKUnit(from: "ml/kg*min")
        return [
            ("weight", .bodyMass, .gramUnit(with: .kilo)),
            ("vo2", .vo2Max, vo2)
        ]
    }

    private func readTypes() -> Set<HKObjectType> {
        var s = Set<HKObjectType>()
        for (_, id, _) in sums + avgs + latest {
            if let t = HKObjectType.quantityType(forIdentifier: id) { s.insert(t) }
        }
        if let hr = HKObjectType.quantityType(forIdentifier: .heartRate) { s.insert(hr) }
        if let sl = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) { s.insert(sl) }
        s.insert(HKObjectType.workoutType())
        return s
    }

    @objc func available(_ call: CAPPluginCall) {
        call.resolve(["available": HKHealthStore.isHealthDataAvailable()])
    }

    @objc func request(_ call: CAPPluginCall) {
        guard HKHealthStore.isHealthDataAvailable() else { call.resolve(["ok": false]); return }
        store.requestAuthorization(toShare: nil, read: readTypes()) { ok, err in
            if let err = err { call.reject(err.localizedDescription); return }
            call.resolve(["ok": ok])
        }
    }

    private static let dayFmt: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    @objc func read(_ call: CAPPluginCall) {
        guard HKHealthStore.isHealthDataAvailable() else { call.reject("Health data is not available"); return }
        let days = max(1, min(call.getInt("days") ?? 7, 60))
        let cal = Calendar.current
        let now = Date()
        let todayStart = cal.startOfDay(for: now)
        let start = cal.date(byAdding: .day, value: -(days - 1), to: todayStart)!
        let interval = DateComponents(day: 1)
        let pred = HKQuery.predicateForSamples(withStart: start, end: now, options: .strictStartDate)

        var out: [String: [String: Any]] = [:]
        func put(_ date: Date, _ key: String, _ val: Double) {
            let d = TrackerHealthPlugin.dayFmt.string(from: date)
            lock.lock(); var e = out[d] ?? [:]; e[key] = val; out[d] = e; lock.unlock()
        }
        let group = DispatchGroup()

        func collection(_ id: HKQuantityTypeIdentifier, _ opts: HKStatisticsOptions,
                        _ handle: @escaping (HKStatistics) -> Void) {
            guard let type = HKObjectType.quantityType(forIdentifier: id) else { return }
            group.enter()
            let q = HKStatisticsCollectionQuery(quantityType: type, quantitySamplePredicate: pred,
                                                options: opts, anchorDate: todayStart, intervalComponents: interval)
            q.initialResultsHandler = { _, results, _ in
                results?.enumerateStatistics(from: start, to: now) { st, _ in handle(st) }
                group.leave()
            }
            store.execute(q)
        }

        for (key, id, unit) in sums {
            collection(id, .cumulativeSum) { st in
                if let v = st.sumQuantity()?.doubleValue(for: unit) { put(st.startDate, key, v) }
            }
        }
        for (key, id, unit) in avgs {
            collection(id, .discreteAverage) { st in
                if let v = st.averageQuantity()?.doubleValue(for: unit) { put(st.startDate, key, v) }
            }
        }
        for (key, id, unit) in latest {
            collection(id, .mostRecent) { st in
                if let v = st.mostRecentQuantity()?.doubleValue(for: unit) { put(st.startDate, key, v) }
            }
        }
        let bpm = HKUnit.count().unitDivided(by: .minute())
        collection(.heartRate, [.discreteAverage, .discreteMin, .discreteMax]) { st in
            if let v = st.averageQuantity()?.doubleValue(for: bpm) { put(st.startDate, "hr", v) }
            if let v = st.minimumQuantity()?.doubleValue(for: bpm) { put(st.startDate, "hrMin", v) }
            if let v = st.maximumQuantity()?.doubleValue(for: bpm) { put(st.startDate, "hrMax", v) }
        }

        // Sleep: counted on the day you wake up. Uses one source per night (the one with the most sleep),
        // so iPhone + Watch don't double count.
        if let sleepType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) {
            group.enter()
            let sStart = cal.date(byAdding: .hour, value: -12, to: start)!
            let sPred = HKQuery.predicateForSamples(withStart: sStart, end: now, options: [])
            let q = HKSampleQuery(sampleType: sleepType, predicate: sPred, limit: HKObjectQueryNoLimit,
                                  sortDescriptors: nil) { _, samples, _ in
                // day -> source -> stage minutes
                var nights: [String: [String: [String: Double]]] = [:]
                for case let s as HKCategorySample in samples ?? [] {
                    if s.endDate < start { continue }
                    let day = TrackerHealthPlugin.dayFmt.string(from: s.endDate)
                    let src = s.sourceRevision.source.bundleIdentifier
                    let mins = s.endDate.timeIntervalSince(s.startDate) / 60
                    let stage: String
                    switch s.value {
                    case 1: stage = "un"
                    case 2: stage = "awake"
                    case 3: stage = "core"
                    case 4: stage = "deep"
                    case 5: stage = "rem"
                    default: continue // in bed
                    }
                    nights[day, default: [:]][src, default: [:]][stage, default: 0] += mins
                }
                for (day, bySrc) in nights {
                    func asleep(_ m: [String: Double]) -> Double {
                        return (m["un"] ?? 0) + (m["core"] ?? 0) + (m["deep"] ?? 0) + (m["rem"] ?? 0)
                    }
                    guard let best = bySrc.values.max(by: { asleep($0) < asleep($1) }), asleep(best) > 0 else { continue }
                    guard let date = TrackerHealthPlugin.dayFmt.date(from: day) else { continue }
                    put(date, "sleepMin", asleep(best))
                    for k in ["deep", "core", "rem", "awake"] { if let v = best[k] { put(date, k, v) } }
                }
                group.leave()
            }
            store.execute(q)
        }

        group.notify(queue: .main) {
            let list: [[String: Any]] = out.keys.sorted().map { d in
                var e = out[d] ?? [:]; e["date"] = d; return e
            }
            call.resolve(["days": list])
        }
    }
}
