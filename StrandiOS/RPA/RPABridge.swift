// R+ fork: one-way link between this NOOP build and the owner's Supabase project.
// 1. After every strap sync (Repository.days changes) and on foreground, the last few days of daily
//    summaries, sleep sessions and workouts are pushed through the whoop_push RPC (token-checked,
//    upserts). Summaries only; beat-by-beat data stays on the phone.
// 2. On foreground, the latest weigh-in (og_latest_weight, the gym app's bodyweight log) updates the
//    profile weight, so calories and strain use the current weight.
// Days before the cutover were collected on the Mac and backfilled from there; the phone never
// overwrites them.
import Combine
import Foundation
import UIKit
import UserNotifications
import WhoopStore

@MainActor
final class RPABridge {
    static let shared = RPABridge()

    private static let cutoverDay = "2026-10-23"
    private static let pushDays = 3

    /// Set by the gym tab; the strap buzz goes through it.
    weak var model: AppModel?
    private var restTask: Task<Void, Never>?

    private weak var repo: Repository?
    private weak var profile: ProfileStore?
    private var bag = Set<AnyCancellable>()
    private var lastPushed: Data?
    private var pushing = false

    func start(repo: Repository, profile: ProfileStore) {
        guard self.repo == nil else { return }
        self.repo = repo
        self.profile = profile
        // This fork wants workout suggestions on: switch NOOP's opt-in detector on once; a later toggle in
        // Settings wins.
        if UserDefaults.standard.object(forKey: PuffinExperiment.autoDetectWorkoutsKey) == nil {
            UserDefaults.standard.set(true, forKey: PuffinExperiment.autoDetectWorkoutsKey)
        }
        repo.$days
            .debounce(for: .seconds(8), scheduler: RunLoop.main)
            .sink { [weak self] _ in Task { await self?.push() } }
            .store(in: &bag)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in Task { await self?.syncWeight(); await self?.push() } }
            .store(in: &bag)
        Task { await syncWeight() }
        // Chinese by default; the owner can still pick another language in Settings. Takes effect next launch.
        if UserDefaults.standard.string(forKey: AppLanguage.storageKey) == nil {
            UserDefaults.standard.set(AppLanguage.chinese.rawValue, forKey: AppLanguage.storageKey)
            AppLanguage.apply(AppLanguage.chinese.rawValue)
        }
    }

    // MARK: rest buzz

    private static let restNoteId = "rpa.rest.end"
    private var restStreaming = false

    /// The gym tab started a rest: buzz the strap when it ends instead of the web app's lock-screen
    /// push. iOS suspends NOOP in the background unless Bluetooth events keep arriving, and between
    /// sets the strap is otherwise quiet, so a sleeping task alone fired only once the app was opened
    /// again. Three parts:
    /// 1. the strap's realtime HR stream is held on for the rest, so its notifications keep the app
    ///    awake and the task wakes on time (released when the rest ends or is cancelled);
    /// 2. a local notification at the same moment gives the sound and the banner on the lock screen,
    ///    and covers the case where the app was suspended anyway;
    /// 3. a task that wakes more than a few seconds late (the app was suspended) does not buzz:
    ///    a buzz on reopening the app is a wrong signal, the notification already said it.
    func rest(seconds: Int) {
        log("RPA rest: received \(seconds) s, strap \(model == nil ? "not linked" : "linked")")
        cancelRest()
        let end = Date().addingTimeInterval(TimeInterval(seconds))
        scheduleRestNotification(at: end)
        if let model, !restStreaming {
            model.startRealtimeHR()
            restStreaming = true
        }
        restTask = Task { [weak self] in
            let delay = end.timeIntervalSinceNow
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard let self, !Task.isCancelled else { return }
            // In front of the screen the web app rings itself: no second sound from the notification.
            if UIApplication.shared.applicationState == .active {
                UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.restNoteId])
            }
            let late = -end.timeIntervalSinceNow
            if late < 5 {
                self.model?.buzz(loops: 3)
                self.log("RPA rest: end, buzz sent (\(String(format: "%.1f", late)) s late)")
            } else {
                self.log("RPA rest: end, buzz skipped (\(Int(late)) s late, app was suspended)")
            }
            self.releaseStream()
        }
    }

    func cancelRest() {
        restTask?.cancel()
        restTask = nil
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.restNoteId])
        releaseStream()
    }

    /// One line in the strap log (Test Centre → strap log), so a missed rest buzz can be traced.
    private func log(_ line: String) {
        model?.live.append(log: AppModel.stamped(line))
    }

    private func releaseStream() {
        guard restStreaming else { return }
        restStreaming = false
        model?.stopRealtimeHR()
    }

    private func scheduleRestNotification(at end: Date) {
        let center = UNUserNotificationCenter.current()
        // Fires half a second after the in-app task, so a foreground app can withdraw it first.
        let interval = max(1, end.timeIntervalSinceNow + 0.5)
        let id = Self.restNoteId
        center.getNotificationSettings { settings in
            let add = {
                let content = UNMutableNotificationContent()
                content.title = "休息结束"
                content.body = "开始下一组"
                content.sound = .default
                content.interruptionLevel = .timeSensitive
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
                center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
            }
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral: add()
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in if granted { add() } }
            default: break
            }
        }
    }

    // MARK: push

    private func push() async {
        guard let repo, !pushing else { return }
        pushing = true
        defer { pushing = false }
        let days = repo.days.filter { $0.day >= Self.cutoverDay }.sorted { $0.day < $1.day }.suffix(Self.pushDays)
        guard let firstDay = days.first?.day else { return }
        let floorTs = Int(Self.dayStart(firstDay)?.timeIntervalSince1970 ?? 0) - 86_400
        let sleeps = repo.sleeps.filter { $0.startTs >= floorTs }
        let workouts = await repo.workoutRows(days: Self.pushDays + 1).filter { $0.startTs >= floorTs }

        let payload: [String: Any] = [
            "source": "phone",
            "daily": days.map(Self.daily),
            "sleep": sleeps.map(Self.sleep),
            "workouts": workouts.map(Self.workout),
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              body != lastPushed else { return }
        let args: [String: Any] = ["p_token": RPASecrets.pushToken, "p": payload]
        if let res = await Self.rpc("whoop_push", args) as? [String: Any], (res["status"] as? Int) == 200 {
            lastPushed = body
        }
    }

    private static func daily(_ d: DailyMetric) -> [String: Any] {
        clean([
            "day": d.day, "total_sleep_min": d.totalSleepMin, "efficiency": d.efficiency, "deep_min": d.deepMin,
            "rem_min": d.remMin, "light_min": d.lightMin, "disturbances": d.disturbances, "resting_hr": d.restingHr,
            "avg_hrv": d.avgHrv, "recovery": d.recovery, "strain": d.strain, "exercise_count": d.exerciseCount,
            "spo2_pct": d.spo2Pct, "skin_temp_dev_c": d.skinTempDevC, "resp_rate_bpm": d.respRateBpm,
            "steps": d.steps, "active_kcal_est": d.activeKcalEst,
        ])
    }

    private static func sleep(_ s: CachedSleepSession) -> [String: Any] {
        let stages = s.stagesJSON.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) }
        return clean([
            "start_ts": s.startTs, "end_ts": s.endTs, "efficiency": s.efficiency, "resting_hr": s.restingHr,
            "avg_hrv": s.avgHrv, "stages": stages,
        ])
    }

    private static func workout(_ w: WorkoutRow) -> [String: Any] {
        let zones = w.zonesJSON.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) }
        // A run recorded in NOOP with the phone's GPS keeps its route in RouteStore, not on the row.
        let route = RouteStore.load(startTs: w.startTs, sport: w.sport)
        return clean([
            "start_ts": w.startTs, "end_ts": w.endTs, "sport": w.sport, "origin": w.source, "duration_s": w.durationS,
            "energy_kcal": w.energyKcal, "avg_hr": w.avgHr, "max_hr": w.maxHr, "strain": w.strain,
            "distance_m": w.distanceM ?? route.map { ($0.distanceM * 10).rounded() / 10 }, "zones": zones, "notes": w.notes,
            "route_polyline": route?.polyline,
        ])
    }

    private static func clean(_ d: [String: Any?]) -> [String: Any] { d.compactMapValues { $0 } }

    private static func dayStart(_ day: String) -> Date? {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: day)
    }

    // MARK: weight

    private func syncWeight() async {
        guard let profile, let res = await Self.rpc("og_latest_weight", [:]) as? [String: Any],
              let kg = (res["w"] as? NSNumber)?.doubleValue, kg > 30, kg < 250 else { return }
        if abs(profile.weightKg - kg) >= 0.05 { profile.weightKg = kg }
    }

    // MARK: transport

    private static func rpc(_ fn: String, _ args: [String: Any]) async -> Any? {
        guard let url = URL(string: RPASecrets.supabaseURL + "/rest/v1/rpc/" + fn),
              let body = try? JSONSerialization.data(withJSONObject: args) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue(RPASecrets.supabaseKey, forHTTPHeaderField: "apikey")
        req.setValue("Bearer " + RPASecrets.supabaseKey, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }
}
