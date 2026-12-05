import AtomHealthCore
import Charts
import SwiftUI

/// The Apple Health side of the Overview: the trend chart, today's rings and the key-indicator tiles.
enum HealthPalette {
    static let gait = Color(hex: 0x14B8A6)
    static let steps = Color(hex: 0x5AA9F5), active = Color(hex: 0xF2375A), exercise = Color(hex: 0x22B573)
    static func color(_ m: HealthMath.Metric) -> Color {
        switch m {
        case .weight: Theme.accent
        case .fat: Color(hex: 0xF5A623)
        case .steps: steps
        case .active: active
        case .exercise: exercise
        case .sleep: Color(hex: 0x7C3AED)
        case .restingHR: Color(hex: 0xE5484D)
        case .hrv: Color(hex: 0x0EA5A4)
        }
    }
}

// MARK: - trend chart

/// One chart with a metric picker (weight, body fat, steps, energy, exercise, sleep, resting heart rate, HRV) and a range.
struct TrendCard: View {
    let m: HealthMath
    @State private var metric: HealthMath.Metric = .weight
    @State private var days = 14

    var body: some View {
        let avail = m.availableMetrics()
        let cur = avail.contains(metric) ? metric : (avail.first ?? .weight)
        let t = m.trend(cur, days: days)
        let color = HealthPalette.color(cur)
        Card {
            VStack(alignment: .leading, spacing: 12) {
                chips(avail, selected: cur)
                header(t, color: color)
                if t.points.isEmpty {
                    Text("No \(cur.title.lowercased()) data in this period.").font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 150)
                } else {
                    chart(t, color: color).frame(height: 170)
                    stats(t)
                }
                Picker("Range", selection: $days) {
                    Text("7 days").tag(7); Text("14 days").tag(14); Text("30 days").tag(30)
                }
                .pickerStyle(.segmented)
            }
        }
    }

    private func stats(_ t: HealthMath.Trend) -> some View {
        let k = t.metric
        func fmt(_ v: Double?) -> String { v.map { k.decimals == 0 ? Fmt.thousands($0) : Fmt.num($0, k.decimals) } ?? "—" }
        func cell(_ title: String, _ v: String) -> some View {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption2).foregroundStyle(.secondary)
                Text(v).font(.footnote.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                cell("Average", fmt(t.average)); cell("Median", fmt(t.median)); cell("Lowest", fmt(t.low)); cell("Highest", fmt(t.high))
            }
            if let w = t.perWeek {
                HStack(spacing: 6) {
                    Circle().fill(Theme.zone("z5")).frame(width: 7, height: 7)
                    Text("Trend \(Fmt.signed(w, k.decimals + 1)) \(k.unit)/week").font(.caption.weight(.semibold))
                }
            } else if k.isBars, t.average != nil {
                HStack(spacing: 6) {
                    Circle().fill(Theme.zone("z5")).frame(width: 7, height: 7)
                    Text("Dashed line: average per day").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func chips(_ avail: [HealthMath.Metric], selected: HealthMath.Metric) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(avail) { k in
                    Button { metric = k } label: {
                        Text(k.title).font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .foregroundStyle(k == selected ? Color.white : Color.primary)
                            .background(k == selected ? HealthPalette.color(k) : Color.primary.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(k == selected ? .isSelected : [])
                }
            }
        }
    }

    private func header(_ t: HealthMath.Trend, color: Color) -> some View {
        let k = t.metric
        let big = k.isBars ? t.average : t.latest
        return HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(big.map { k.decimals == 0 ? Fmt.thousands($0) : Fmt.num($0, k.decimals) } ?? "—")
                        .font(.system(size: 34, weight: .bold, design: .rounded)).monospacedDigit()
                    Text(k.isBars ? "\(k.unit)\(k.unit.isEmpty ? "" : " ")avg per day" : k.unit).font(.subheadline).foregroundStyle(.secondary)
                }
                if let c = t.change {
                    Text("\(Fmt.signed(c, k.decimals)) \(k.unit) over \(days) days").font(.caption.weight(.semibold))
                        .foregroundStyle(changeColor(k, c))
                } else if let g = t.goalLabel {
                    Text(g).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
    }

    /// Weight and body fat are good going down; heart rate too; the rest are good going up.
    private func changeColor(_ k: HealthMath.Metric, _ c: Double) -> Color {
        guard abs(c) > 0.0001 else { return .secondary }
        let downIsGood = k == .weight || k == .fat || k == .restingHR
        return (c < 0) == downIsGood ? Theme.good : Theme.zone("z4")
    }

    @ChartContentBuilder private func marks(_ t: HealthMath.Trend, color: Color) -> some ChartContent {
        ForEach(t.points) { p in
            if t.metric.isBars {
                BarMark(x: .value("Day", p.date, unit: .day), y: .value(t.metric.title, p.value))
                    .foregroundStyle(color.gradient).cornerRadius(3)
            } else {
                LineMark(x: .value("Day", p.date), y: .value(t.metric.title, p.value))
                    .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round)).interpolationMethod(.monotone)
                if t.points.count <= 20 {
                    PointMark(x: .value("Day", p.date), y: .value(t.metric.title, p.value)).foregroundStyle(color).symbolSize(26)
                }
            }
        }
        if t.trendLine.count == 2 {
            ForEach(t.trendLine) { p in
                LineMark(x: .value("Day", p.date), y: .value("Trend", p.value), series: .value("S", "trend"))
                    .foregroundStyle(Theme.zone("z5")).lineStyle(StrokeStyle(lineWidth: 2, dash: [8, 4]))
            }
        } else if t.metric.isBars, let a = t.average {
            RuleMark(y: .value("Average", a)).lineStyle(StrokeStyle(lineWidth: 1.5, dash: [8, 4])).foregroundStyle(Theme.zone("z5"))
        }
        if let g = t.goal {
            RuleMark(y: .value("Goal", g)).lineStyle(StrokeStyle(lineWidth: 1.2, dash: [5, 4])).foregroundStyle(Color.secondary)
                .annotation(position: .top, alignment: .trailing, spacing: 2) {
                    if let l = t.goalLabel { Text(l).font(.caption2).foregroundStyle(.secondary) }
                }
        }
    }

    private func chart(_ t: HealthMath.Trend, color: Color) -> some View {
        let values = t.points.map(\.value) + (t.goal.map { [$0] } ?? [])
        let lo = values.min() ?? 0, hi = values.max() ?? 1
        let pad = Swift.max((hi - lo) * 0.12, t.metric == .weight ? 0.5 : 1)
        return Chart { marks(t, color: color) }
            .chartYScale(domain: (t.metric.isBars ? 0 : lo - pad) ... (hi + pad))
            .chartXAxis { AxisMarks(values: .automatic(desiredCount: 5)) { _ in AxisGridLine(); AxisValueLabel(format: .dateTime.day().month(.abbreviated)) } }
            .chartYAxis { AxisMarks(position: .trailing) { _ in AxisGridLine(); AxisValueLabel() } }
    }
}

// MARK: - rings

/// Today's steps, active energy and exercise against their goals.
struct RingsCard: View {
    let m: HealthMath
    var body: some View {
        Card(title: "Today", subtitle: "From Apple Health · goals: 10,000 steps, 500 kcal active, 30 min exercise") {
            HStack(alignment: .top, spacing: 8) {
                ForEach(m.rings()) { r in RingView(r: r) }
            }
        }
    }
}

private struct RingView: View {
    let r: HealthMath.Ring
    private var color: Color { r.id == "steps" ? HealthPalette.steps : r.id == "active" ? HealthPalette.active : HealthPalette.exercise }

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle().stroke(color.opacity(0.18), lineWidth: 11)
                Circle().trim(from: 0, to: Swift.min(r.progress, 1)).stroke(color, style: StrokeStyle(lineWidth: 11, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                if r.progress > 1 {                                    // goal beaten: a second lap in a lighter shade
                    Circle().trim(from: 0, to: Swift.min(r.progress - 1, 1)).stroke(color.opacity(0.55), style: StrokeStyle(lineWidth: 11, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                Text("\(Int((r.progress * 100).rounded()))%").font(.subheadline.weight(.bold)).monospacedDigit()
            }
            .frame(width: 84, height: 84)
            Text(r.title).font(.caption).foregroundStyle(.secondary)
            Text("\(Fmt.thousands(r.value))\(r.unit.isEmpty ? "" : " \(r.unit)")").font(.footnote.weight(.semibold)).monospacedDigit()
            Text("of \(Fmt.thousands(r.goal))").font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(r.title) \(Int(r.value.rounded())) of \(Int(r.goal)), \(Int((r.progress * 100).rounded())) percent")
    }
}

// MARK: - key indicators

struct IndexGrid: View {
    let items: [HealthMath.Index]
    let m: HealthMath
    @State private var open: HealthMath.Index?
    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            ForEach(items) { i in
                if m.hasDetail(i.id) {
                    Button { open = i } label: { IndexTile(i: i, tappable: true) }.buttonStyle(.plain)
                        .accessibilityHint("Opens the detailed chart")
                } else { IndexTile(i: i) }
            }
        }
        .sheet(item: $open) { i in
            MetricDetailView(color: Self.color(i.id), status: (i.word.prefix(1).uppercased() + i.word.dropFirst(), Theme.state(i.state)),
                             info: .health(i.id)) { m.detail(i.id, days: $0) }
        }
    }

    static func color(_ id: String) -> Color {
        switch id {
        case "rhr": HealthPalette.color(.restingHR)
        case "hrv": HealthPalette.color(.hrv)
        case "sleep": HealthPalette.color(.sleep)
        case "steps7": HealthPalette.steps
        case "workouts": HealthPalette.exercise
        default: id.hasPrefix(Gait.prefix) ? HealthPalette.gait : HealthPalette.active
        }
    }
}

private struct IndexTile: View {
    let i: HealthMath.Index
    var tappable = false
    var body: some View {
        let c = Theme.state(i.state)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(i.title).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                if tappable { Spacer(minLength: 0); Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary) }
            }
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(i.value).font(.title2.weight(.bold)).monospacedDigit().minimumScaleFactor(0.7).lineLimit(1)
                Text(i.unit).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(i.word).font(.caption.weight(.semibold)).foregroundStyle(c)
            Text(i.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 0)
            if i.spark.count >= 2 { Sparkline(values: i.spark, color: c) }
        }
        .padding(12).frame(maxWidth: .infinity, minHeight: 128, alignment: .topLeading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(alignment: .leading) { Capsule().fill(c).frame(width: 3).padding(.vertical, 14) }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - walking quality

/// Walking and running quality from iPhone and Apple Watch, with a rehab start date so every tile compares with where you began.
struct WalkingCard: View {
    let model: AppModel
    let items: [HealthMath.Index]
    let m: HealthMath
    var body: some View {
        Card(title: "Walking quality", subtitle: "From your iPhone and Apple Watch · tap a tile for the trend") {
            Toggle("Rehabilitation started", isOn: Binding(get: { model.rehabStart != nil },
                                                           set: { model.rehabStart = $0 ? Calendar.current.date(byAdding: .day, value: -14, to: Date()) : nil }))
            if let start = model.rehabStart {
                DatePicker("Start date", selection: Binding(get: { start }, set: { model.rehabStart = $0 }),
                           in: ...Date(), displayedComponents: .date)
            }
            if items.isEmpty {
                Text("No walking data yet. Walking metrics appear after a few days of carrying your iPhone or wearing the Watch, and need Health access for walking asymmetry, step length and speed.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                IndexGrid(items: items, m: m)
                Text("Falling asymmetry and double support, and rising step length, speed and steadiness mean your walking is improving. Apple reports asymmetry as one overall figure, not which leg is weaker. These are estimates, not a clinical gait test: share the trend with your physiotherapist.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - no data

struct HealthEmptyCard: View {
    let busy: Bool
    let refresh: () -> Void
    var body: some View {
        Card(title: "Apple Health", subtitle: "Steps, sleep, heart rate and workouts appear here") {
            Text("No Health data yet. If you have not allowed access, open Settings › Health › Data Access & Devices › AtomHealth and turn on everything. Health data is also unreadable while the phone is locked.")
                .font(.footnote).foregroundStyle(.secondary)
            Button(busy ? "Reading…" : "Read Health now", action: refresh).buttonStyle(.bordered).disabled(busy)
        }
    }
}
