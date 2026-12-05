import Foundation

/// The drill-down behind an Overview tile: the values over a chosen range, a rolling 7-reading average, your own normal
/// range, a baseline (or plan) line, a goal line and the period's stats. One shape for every tile, so one screen draws
/// them all; the HRV detail was the first of these.
public struct MetricDetail: Sendable {
    public typealias Point = HealthMath.TrendPoint
    public var id: String
    public var title: String, unit: String, decimals: Int
    /// Daily totals (steps, sleep, energy balance) read better as bars; measurements (heart rate, weight) as a line.
    public var isBars: Bool
    public var points: [Point]                       // oldest first
    public var rolling: [Point]                      // trailing average of up to 7 readings, from the 3rd on
    public var baseline: Double?, baselineLabel: String
    public var goal: Double?, goalLabel: String?
    public var normalLow: Double?, normalHigh: Double?   // lines only: period mean ± 0.75 SD, from 5 readings
    public var latest: Double?, min: Double?, max: Double?, average: Double?, median: Double?
    /// Lines only: the least-squares straight line through the period (its two end points) and how far it moves per week.
    public var trend: [Point] = []
    public var perWeek: Double?
    /// The range picker's choices, in days: what the phone actually holds for this metric.
    public var ranges: [Int]

    /// `partial` is the date of a value still being filled in (today's steps); it is drawn but left out of the average,
    /// the lowest value and the normal range.
    init(id: String, title: String, unit: String, decimals: Int, isBars: Bool, points: [Point], baseline: Double?,
         baselineLabel: String, goal: Double? = nil, goalLabel: String? = nil, partial: Date? = nil, ranges: [Int]) {
        self.id = id; self.title = title; self.unit = unit; self.decimals = decimals; self.isBars = isBars
        self.points = points; self.baseline = baseline; self.baselineLabel = baselineLabel
        self.goal = goal; self.goalLabel = goalLabel; self.ranges = ranges
        let vals = points.map(\.value)
        rolling = points.indices.filter { $0 >= 2 }.map { i in
            let w = vals[Swift.max(0, i - 6)...i]
            return Point(date: points[i].date, value: w.reduce(0, +) / Double(w.count))
        }
        let done = points.filter { $0.date != partial }.map(\.value)
        let mean = done.isEmpty ? nil : done.reduce(0, +) / Double(done.count)
        if let mean, !isBars, done.count >= 5 {
            let sd = (done.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(done.count - 1)).squareRoot()
            normalLow = mean - 0.75 * sd; normalHigh = mean + 0.75 * sd
        }
        median = Self.median(done)
        if !isBars, let fit = Self.fit(points.filter { $0.date != partial }) {
            trend = [Point(date: fit.first.date, value: fit.first.value), Point(date: fit.last.date, value: fit.last.value)]
            perWeek = fit.perDay * 7
        }
        latest = vals.last; min = done.min(); max = vals.max(); average = mean      // today's steps can only grow, so its max stands
    }
}

extension MetricDetail {
    static func median(_ v: [Double]) -> Double? {
        guard !v.isEmpty else { return nil }
        let s = v.sorted(), h = s.count / 2
        return s.count % 2 == 1 ? s[h] : (s[h - 1] + s[h]) / 2
    }

    /// Least-squares line over time (days), needing 3 readings spread over at least 2 days.
    static func fit(_ pts: [Point]) -> (first: Point, last: Point, perDay: Double)? {
        guard pts.count >= 3, let f = pts.first, let l = pts.last, l.date.timeIntervalSince(f.date) >= 2 * 86_400 else { return nil }
        let x = pts.map { $0.date.timeIntervalSince(f.date) / 86_400 }, y = pts.map(\.value)
        let mx = x.reduce(0, +) / Double(x.count), my = y.reduce(0, +) / Double(y.count)
        var n = 0.0, d = 0.0
        for i in x.indices { n += (x[i] - mx) * (y[i] - my); d += (x[i] - mx) * (x[i] - mx) }
        guard d > 0 else { return nil }
        let b = n / d, a = my - b * mx
        return (Point(date: f.date, value: a), Point(date: l.date, value: a + b * x[x.count - 1]), b)
    }
}

extension HealthMath {
    /// The tiles that open a detail; VO₂ max is left out because the phone holds only its latest value.
    public func hasDetail(_ id: String) -> Bool { id.hasPrefix(Gait.prefix) || ["rhr", "hrv", "sleep", "steps7", "workouts", "balance-today", "balance-week"].contains(id) }

    /// The detail behind an `indices()` tile, by its id; nil for a tile without one or with no data.
    public func detail(_ id: String, days: Int) -> MetricDetail? {
        let ranges = [7, 14, 30]
        func daily(_ m: Metric, _ title: String, base: Double?, _ label: String) -> MetricDetail {
            let t = trend(m, days: days)
            let partial = m.isBars ? t.points.last.flatMap { HealthMapping.dayKey($0.date, calendar: calendar) == todayKey ? $0.date : nil } : nil
            return MetricDetail(id: id, title: title, unit: m.unit, decimals: m.decimals, isBars: m.isBars, points: t.points,
                                baseline: base, baselineLabel: label, goal: t.goal, goalLabel: t.goalLabel, partial: partial, ranges: ranges)
        }
        if id.hasPrefix(Gait.prefix) { return gaitDetail(id, days: days) }
        let d: MetricDetail
        switch id {
        case "rhr": d = daily(.restingHR, "Resting heart rate", base: avg(last7 { $0.restingHR }), "7-day average")
        case "hrv": d = daily(.hrv, "Heart rate variability", base: avg(last7 { $0.hrv }), "7-day baseline")
        case "sleep": d = daily(.sleep, "Sleep", base: avg(last7 { $0.sleepH }), "7-day average")
        case "steps7": d = daily(.steps, "Steps", base: avg(last7 { $0.steps }), "7-day average")
        case "workouts":
            // Apple's exercise minutes cover the whole month; the phone keeps only a week of individual workouts
            d = daily(.exercise, "Exercise minutes", base: avg(last7 { $0.exerciseMin }), "7-day average")
        case "balance-today", "balance-week": d = balanceDetail(days: days, ranges: ranges)
        default: return nil
        }
        return d.points.isEmpty ? nil : d
    }

    /// Calories eaten minus burned, per day that has both; the dashed line is the deficit or surplus the Mac's plan aims for.
    func balanceDetail(days: Int, ranges: [Int]) -> MetricDetail {
        let since = calendar.startOfDay(for: now).addingTimeInterval(-Double(days - 1) * 86_400)
        var pts: [MetricDetail.Point] = [], partial: Date?
        for d in h.days {
            guard let date = Self.date(d.day, calendar), date >= since, let out = burn(d), let eaten = intake(day: d.day) else { continue }
            pts.append(.init(date: date, value: eaten - out))
            if d.day == todayKey { partial = date }
        }
        return MetricDetail(id: "balance", title: "Energy balance", unit: "kcal", decimals: 0, isBars: true, points: pts,
                            baseline: plannedAdjust, baselineLabel: "Plan", partial: partial, ranges: ranges)
    }
}

extension DashboardMath {
    /// The detail behind a body-composition KPI tile (weight, BMI, body fat…), from the scale readings the Mac sent.
    public func detail(_ key: String, days: Int) -> MetricDetail? {
        guard let spec = Self.kpiSpec.first(where: { $0.key == key }), let a = latest else { return nil }
        let since = calendar.startOfDay(for: now).addingTimeInterval(-Double(days - 1) * Self.day)
        let pts = s.readings.filter { $0.date >= since }.compactMap { r in Self.value(r, key).map { MetricDetail.Point(date: r.date, value: $0) } }
        guard !pts.isEmpty else { return nil }
        // the same comparison as the tile: the readings in the 7 days before the latest one
        let prior = s.readings.dropLast().filter { $0.ts >= a.ts - 7 * Self.day }.compactMap { Self.value($0, key) }
        let goal = key == "weight" ? targetWeight : key == "fat_pct" ? targetFat : nil
        let isDefault = key == "weight" ? weightTargetIsDefault : fatTargetIsDefault
        return MetricDetail(id: key, title: spec.label, unit: spec.unit, decimals: spec.dp, isBars: false, points: pts,
                            baseline: prior.isEmpty ? nil : prior.reduce(0, +) / Double(prior.count), baselineLabel: "7-day average",
                            goal: goal, goalLabel: goal.map { "\(isDefault ? "optimal" : "target") \(Fmt.trim($0))" }, ranges: [7, 14, 30, 60])
    }
}
