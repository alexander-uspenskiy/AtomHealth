import Foundation

/// Walking and running quality from Apple Health (iPhone and Apple Watch). Apple reports left/right asymmetry only as one
/// overall percentage, so improving walking after a one-sided injury shows as that number falling, double support and
/// step-length recovering and speed rising: the same body, compared with itself over weeks.
public enum Gait {
    public static let prefix = "walk-"

    public struct Spec: Sendable, Identifiable {
        public var key: String
        public var title: String, unit: String, decimals: Int
        /// +1: higher is better, -1: lower is better.
        public var better: Int
        public var running: Bool
        /// Apple's usual bands, where they exist: `ok` is as good as or better than `okEdge`, `warn` as good as `warnEdge`.
        var okEdge: Double?, warnEdge: Double?
        public var about: String
        public var id: String { prefix + key }
    }

    public static let specs: [Spec] = [
        .init(key: "asym", title: "Walking asymmetry", unit: "%", decimals: 1, better: -1, running: false, okEdge: 10, warnEdge: 20,
              about: "how uneven your steps are between the legs"),
        .init(key: "dsupport", title: "Double support", unit: "%", decimals: 1, better: -1, running: false, okEdge: 32, warnEdge: 40,
              about: "time both feet are on the ground"),
        .init(key: "steplen", title: "Step length", unit: "cm", decimals: 0, better: 1, running: false, okEdge: nil, warnEdge: nil,
              about: "distance covered per step"),
        .init(key: "speed", title: "Walking speed", unit: "km/h", decimals: 1, better: 1, running: false, okEdge: nil, warnEdge: nil,
              about: "your usual walking pace"),
        .init(key: "steady", title: "Walking steadiness", unit: "%", decimals: 0, better: 1, running: false, okEdge: 52, warnEdge: 20,
              about: "how stable you are on your feet"),
        .init(key: "rspeed", title: "Running speed", unit: "km/h", decimals: 1, better: 1, running: true, okEdge: nil, warnEdge: nil,
              about: "your running pace"),
        .init(key: "rstride", title: "Running stride", unit: "m", decimals: 2, better: 1, running: true, okEdge: nil, warnEdge: nil,
              about: "distance per running stride"),
        .init(key: "rcontact", title: "Ground contact", unit: "ms", decimals: 0, better: -1, running: true, okEdge: nil, warnEdge: nil,
              about: "time each foot stays on the ground while running"),
        .init(key: "rosc", title: "Vertical oscillation", unit: "cm", decimals: 1, better: -1, running: true, okEdge: nil, warnEdge: nil,
              about: "how much you bounce while running"),
    ]

    public static func spec(_ id: String) -> Spec? { specs.first { $0.id == id } }
}

extension HealthMath {
    /// One day's value of a gait metric.
    func gaitValue(_ spec: Gait.Spec, _ d: HealthSummary.Day) -> Double? { d.gait?[spec.key] }

    /// What the last 7 days with data are compared against: the first days after the rehab start when it is set, otherwise
    /// the week before. Returns the baseline and its label.
    func gaitBaseline(_ spec: Gait.Spec) -> (value: Double, label: String)? {
        let withData = h.days.filter { gaitValue(spec, $0) != nil }
        if let start = rehabStart {
            let key = HealthMapping.dayKey(start, calendar: calendar)
            // a baseline needs to be a different stretch from "now"
            let recent = Set(withData.suffix(7).map(\.day))
            let usable = withData.filter { $0.day >= key }.prefix(7).filter { !recent.contains($0.day) }
            if !usable.isEmpty, let a = avg(usable.compactMap { gaitValue(spec, $0) }) { return (a, "rehab start") }
        }
        let earlier = withData.dropLast(min(7, withData.count)).suffix(7).compactMap { gaitValue(spec, $0) }
        return avg(earlier).map { ($0, "the week before") }
    }

    /// Tiles for every walking or running metric Health has data for. Walking first; running only with Apple Watch data.
    public func gaitIndices() -> [Index] {
        Gait.specs.compactMap { gaitIndex($0) }
    }

    func gaitIndex(_ spec: Gait.Spec) -> Index? {
        let withData = h.days.filter { gaitValue(spec, $0) != nil }
        guard !withData.isEmpty else { return nil }
        let recent = withData.suffix(7).compactMap { gaitValue(spec, $0) }
        guard let cur = avg(recent) else { return nil }
        let base = gaitBaseline(spec)
        var word = "latest", detail = "7-day average"
        if let base {
            let d = cur - base.value
            let rel = base.value == 0 ? 0 : abs(d) / abs(base.value)
            word = rel < 0.03 ? "steady" : (d * Double(spec.better) > 0 ? "improving" : "slipping")
            detail = "\(Fmt.signed(d, spec.decimals)) \(spec.unit) vs \(base.label)"
        }
        var st: DashboardMath.NState = .ok
        if let ok = spec.okEdge, let warn = spec.warnEdge {
            let good = spec.better > 0 ? cur >= ok : cur <= ok
            let fair = spec.better > 0 ? cur >= warn : cur <= warn
            st = good ? .ok : fair ? .warn : .over
        }
        return Index(id: spec.id, title: spec.title, value: Fmt.num(cur, spec.decimals), unit: spec.unit,
                     detail: detail, word: word, state: st, spark: withData.suffix(14).compactMap { gaitValue(spec, $0) })
    }

    func gaitDetail(_ id: String, days: Int) -> MetricDetail? {
        guard let spec = Gait.spec(id) else { return nil }
        let since = calendar.startOfDay(for: now).addingTimeInterval(-Double(days - 1) * 86_400)
        let pts = h.days.compactMap { d -> MetricDetail.Point? in
            guard let date = Self.date(d.day, calendar), date >= since, let v = gaitValue(spec, d) else { return nil }
            return .init(date: date, value: v)
        }
        guard !pts.isEmpty else { return nil }
        let base = gaitBaseline(spec)
        return MetricDetail(id: id, title: spec.title, unit: spec.unit, decimals: spec.decimals, isBars: false, points: pts,
                            baseline: base?.value, baselineLabel: base.map { $0.label == "rehab start" ? "At rehab start" : "Week before" } ?? "Baseline", ranges: [7, 14, 30, 90])
    }
}
