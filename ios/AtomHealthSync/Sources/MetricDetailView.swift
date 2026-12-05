import AtomHealthCore
import Charts
import SwiftUI

/// A tile's drill-down: the values over 7–60 days, a rolling average, your personal normal range, the baseline or plan
/// and the goal, the period's stats and a plain-language explanation. Opened from the indicator and body tiles on the
/// Overview; the HRV detail was the first and the others follow it.
struct MetricDetailView: View {
    let color: Color
    /// The tile's verdict ("at baseline", "Healthy"), shown as a chip under the latest value.
    let status: (word: String, color: Color)?
    let info: MetricInfo
    let detail: (Int) -> MetricDetail?
    @Environment(\.dismiss) private var dismiss
    @State private var days = 30

    var body: some View {
        let d = detail(days)
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 14) {
                    Card {
                        VStack(alignment: .leading, spacing: 12) {
                            header(d)
                            if let d, d.points.count >= 2 {
                                chart(d).frame(height: 230)
                                legend(d)
                            } else {
                                Text("Not enough \(info.noun) in this period yet.").font(.footnote).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, minHeight: 200)
                            }
                            Picker("Range", selection: $days) {
                                ForEach(d?.ranges ?? [7, 14, 30], id: \.self) { Text("\($0) days").tag($0) }
                            }.pickerStyle(.segmented)
                        }
                    }
                    if let d { stats(d) }
                    explanation(d)
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(info.title).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
    }

    private func value(_ v: Double?, _ d: MetricDetail) -> String {
        guard let v else { return "—" }
        if info.signed { return Fmt.signed(v, d.decimals) }
        return d.decimals == 0 ? Fmt.thousands(v) : Fmt.num(v, d.decimals)
    }

    /// Today's steps or energy are a running total, so they are labelled "today" rather than "latest".
    private func when(_ d: MetricDetail?) -> String {
        guard let d, d.isBars, let last = d.points.last, Calendar.current.isDateInToday(last.date) else { return "latest" }
        return "today"
    }

    private func header(_ d: MetricDetail?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(d.map { value($0.latest, $0) } ?? "—").font(.system(size: 34, weight: .bold, design: .rounded)).monospacedDigit()
                Text("\(d?.unit ?? "")\(d?.unit.isEmpty == false ? " · " : "")\(when(d))").font(.subheadline).foregroundStyle(.secondary)
            }
            if let status { Chip(text: status.word, color: status.color) }
        }
    }

    @ChartContentBuilder private func marks(_ d: MetricDetail) -> some ChartContent {
        let first = d.points.first!.date, last = d.points.last!.date
        if let l = d.normalLow, let h = d.normalHigh {
            RectangleMark(xStart: .value("From", first), xEnd: .value("To", last), yStart: .value("Low", l), yEnd: .value("High", h))
                .foregroundStyle(color.opacity(0.12))
        }
        if let b = d.baseline {
            RuleMark(y: .value("Baseline", b)).lineStyle(StrokeStyle(lineWidth: 1.2, dash: [5, 4])).foregroundStyle(Color.secondary)
        }
        if let g = d.goal {
            RuleMark(y: .value("Goal", g)).lineStyle(StrokeStyle(lineWidth: 1.2, dash: [2, 3])).foregroundStyle(Theme.good)
                .annotation(position: .top, alignment: .leading, spacing: 2) {
                    if let l = d.goalLabel { Text(l).font(.caption2).foregroundStyle(Theme.good) }
                }
        }
        ForEach(d.points) { p in
            if d.isBars {
                BarMark(x: .value("Day", p.date, unit: .day), y: .value(d.title, p.value)).foregroundStyle(color.opacity(0.7).gradient).cornerRadius(3)
            } else {
                LineMark(x: .value("Day", p.date), y: .value(d.title, p.value), series: .value("S", "daily"))
                    .foregroundStyle(color.opacity(0.55)).lineStyle(StrokeStyle(lineWidth: 1.5)).interpolationMethod(.monotone)
                PointMark(x: .value("Day", p.date), y: .value(d.title, p.value)).foregroundStyle(color).symbolSize(d.points.count > 40 ? 10 : 28)
            }
        }
        if d.trend.count == 2 {
            ForEach(d.trend) { p in
                LineMark(x: .value("Day", p.date), y: .value(d.title, p.value), series: .value("S", "trend"))
                    .foregroundStyle(Theme.zone("z5")).lineStyle(StrokeStyle(lineWidth: 2, dash: [8, 4]))
            }
        }
        ForEach(d.rolling) { p in
            LineMark(x: .value("Day", p.date), y: .value(d.title, p.value), series: .value("S", "avg"))
                .foregroundStyle(Theme.accent).lineStyle(StrokeStyle(lineWidth: 3, lineCap: .round)).interpolationMethod(.monotone)
        }
    }

    private func chart(_ d: MetricDetail) -> some View {
        let vals = d.points.map(\.value) + d.trend.map(\.value) + [d.normalLow, d.normalHigh, d.baseline, d.goal].compactMap { $0 }
        var lo = vals.min() ?? 0, hi = vals.max() ?? 1
        if d.isBars { lo = Swift.min(lo, 0); hi = Swift.max(hi, 0) }             // bars stand on zero
        let pad = Swift.max((hi - lo) * 0.12, d.decimals > 0 ? 0.5 : 2)
        return Chart { marks(d) }
            .chartYScale(domain: (d.isBars && lo >= 0 ? 0 : lo - pad) ... (hi + pad))
            .chartXAxis { AxisMarks(values: .automatic(desiredCount: 5)) { _ in AxisGridLine(); AxisValueLabel(format: .dateTime.day().month(.abbreviated)) } }
            .chartYAxis { AxisMarks(position: .trailing) { _ in AxisGridLine(); AxisValueLabel() } }
    }

    private func legend(_ d: MetricDetail) -> some View {
        HStack(spacing: 12) {
            key(color, info.pointName)
            if !d.rolling.isEmpty { key(Theme.accent, d.isBars ? "Rolling average" : "7-reading average") }
            if d.trend.count == 2 { key(Theme.zone("z5"), "Trend") }
            if d.normalLow != nil { key(color.opacity(0.3), "Your normal range") }
            if d.baseline != nil { key(.secondary, d.baselineLabel) }
            if d.goal != nil { key(Theme.good, "Goal") }
        }
        .font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
    }

    private func key(_ c: Color, _ t: String) -> some View {
        HStack(spacing: 4) { Circle().fill(c).frame(width: 7, height: 7); Text(t) }
    }

    private func stats(_ d: MetricDetail) -> some View {
        Card(title: "This period") {
            HStack(alignment: .top) {
                stat("Average", d.average, d); stat("Median", d.median, d); stat("Lowest", d.min, d); stat("Highest", d.max, d)
            }
            HStack(alignment: .top) {
                stat(d.baselineLabel.prefix(1).uppercased() + d.baselineLabel.dropFirst(), d.baseline, d)
                if let w = d.perWeek { stat("Trend", w, d, suffix: "/week", signed: true) } else { Spacer().frame(maxWidth: .infinity) }
                Spacer().frame(maxWidth: .infinity); Spacer().frame(maxWidth: .infinity)
            }
        }
    }

    private func stat(_ t: String, _ v: Double?, _ d: MetricDetail, suffix: String = "", signed: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(t).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            Text(v.map { "\(signed ? Fmt.signed($0, d.decimals + 1) : value($0, d))\(d.unit.isEmpty ? "" : " \(d.unit)")\(suffix)" } ?? "—")
                .font(.subheadline.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "How to read the chart" follows what this chart actually shows, so it never mentions a band or goal that is not there.
    private func reading(_ d: MetricDetail?) -> String {
        var out: [String] = []
        if d?.isBars == true {
            out.append("• Bars are daily totals; the thick line is the rolling average of the last 7 days. Today's bar is still filling in, so the average and lowest value leave it out.")
        } else {
            out.append("• Dots are \(info.pointName.lowercased()); the thick line smooths them over 7 readings.")
        }
        if d?.trend.count == 2 { out.append("• The dashed orange line is the straight-line trend through the period; Trend is how much it moves per week. The median is the middle value, less swayed by one odd day than the average.") }
        if d?.normalLow != nil { out.append("• The shaded band is your own normal range (average ± 0.75 standard deviations). Inside it is ordinary day-to-day noise.") }
        if let d, d.baseline != nil { out.append("• The dashed line is \(d.baselineLabel == "Plan" ? "the daily deficit or surplus your plan on the Mac aims for" : "your \(d.baselineLabel), the same one the Overview tile compares against").") }
        if let d, d.goal != nil { out.append("• The green dotted line is your goal.") }
        return out.joined(separator: "\n")
    }

    private func explanation(_ d: MetricDetail?) -> some View {
        Card(title: "What is \(info.what)?") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(info.about, id: \.self) { para($0) }
                Divider()
                Text("How to read the chart").font(.subheadline.weight(.semibold))
                para(reading(d))
                Text("What matters").font(.subheadline.weight(.semibold))
                para(info.matters.map { "• \($0)" }.joined(separator: "\n"))
                Text("Not medical advice. Talk to a doctor about persistent changes or symptoms.").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func para(_ s: String) -> some View {
        Text(s).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// The words around a detail chart: its title, what the metric is and what to look for.
struct MetricInfo {
    var title: String, what: String, noun: String
    var pointName = "Daily"
    var signed = false
    var about: [String], matters: [String]

    static func health(_ id: String) -> MetricInfo {
        if let g = Gait.spec(id) {
            let low = g.better < 0
            return .init(title: g.title, what: g.title.lowercased(), noun: "days with \(g.title.lowercased())",
                about: ["\(g.title) is measured by your iPhone and Apple Watch as you walk or run: \(g.about). The tile shows the average of your last 7 days with data.",
                        "Each dot is one day. The dashed line is the trend, and the baseline is where you were at the start of rehab (set it on the Overview) or, without a start date, the week before."],
                matters: [low ? "Lower is better: a falling line means your movement is getting more even and efficient." : "Higher is better: a rising line means your movement is getting stronger and more confident.",
                          "Judge the trend over weeks, not single days: tired legs, shoes, slopes and where the phone is carried all move a day's number.",
                          "Apple's estimates are for steady walking outdoors or on flat ground, and are not a clinical gait analysis.",
                          "Share the trend with your physiotherapist: the per-week change is what shows whether rehab is working."])
        }
        switch id {
        case "hrv":
            return .init(title: "Heart rate variability", what: "HRV", noun: "HRV readings",
                about: ["Your heartbeat is not a metronome. The time between beats varies by a few milliseconds, and heart rate variability (HRV) measures how much. Apple Health records it as SDNN, the spread of those gaps, in milliseconds.",
                        "Higher usually means your nervous system is relaxed and recovered; lower means it is under load from hard training, stress, illness, alcohol or short sleep."],
                matters: ["Compare with yourself, not other people: HRV differs a lot by age, genetics and device, so 40 ms can be normal for one person and 90 ms for another.",
                          "Trends beat single days. One low reading is common; several days below the band suggest you need rest.",
                          "Below 80% of baseline the app says go easy; at or above 95% you are at baseline.",
                          "Helpers: consistent sleep, easy aerobic exercise, less alcohol, managing stress."])
        case "rhr":
            return .init(title: "Resting heart rate", what: "resting heart rate", noun: "resting heart rate readings",
                about: ["Your heart rate while you are calm and still, which Apple Watch estimates from readings through the day. A fitter heart pumps more per beat, so it needs fewer beats at rest.",
                        "Most adults sit between 60 and 80 bpm; regular endurance training can bring it into the 50s or lower."],
                matters: ["Watch for jumps against your own average: 3–6 bpm above it often means a hard training block, poor sleep, stress, alcohol or an illness starting.",
                          "Up to 3 bpm above your 7-day average counts as steady; more than 6 above is elevated.",
                          "A slow fall over weeks is a sign of improving fitness.",
                          "Caffeine, heat, dehydration and some medicines raise it too."])
        case "sleep":
            return .init(title: "Sleep", what: "sleep time", noun: "nights of sleep",
                about: ["Time asleep each night from Apple Health, with overlapping sources merged so nothing counts twice. A night is credited to the day it ends on.",
                        "Adults do best on 7–9 hours. Short nights raise resting heart rate, lower HRV and make hunger harder to manage."],
                matters: ["Consistency matters as much as length: similar bed and wake times every day.",
                          "Under 7 hours is a bit short; under 6 is too short.",
                          "One short night is recoverable; a run of them shows up in your heart rate and HRV.",
                          "Helpers: a cool dark room, no caffeine after midday, less alcohol, a wind-down before bed."])
        case "steps7":
            return .init(title: "Steps", what: "your step count", noun: "days with steps",
                about: ["Steps counted by your iPhone or Apple Watch each day. They are the simplest measure of everyday movement outside workouts.",
                        "The Overview tile shows the average of the last 7 complete days against a goal of 10,000 a day."],
                matters: ["Around 8,000 a day or more is active; under 5,000 is low.",
                          "Benefits for heart health and longevity rise steeply up to about 7,000–8,000 steps and keep growing more slowly after that.",
                          "Short walks after meals also help blood sugar.",
                          "Your average over a week says more than any single day."])
        case "workouts":
            return .init(title: "Exercise minutes", what: "exercise time", noun: "days with exercise",
                about: ["Apple's exercise minutes: time spent moving at least as hard as a brisk walk, from workouts and everyday activity. The Overview tile counts this week's recorded workouts.",
                        "The goal ring is 30 minutes a day; the WHO advises at least 150 minutes of moderate activity a week."],
                matters: ["150 minutes a week is the goal; 60 minutes is a start worth building on.",
                          "Mix in strength training twice a week, especially while losing weight.",
                          "Spreading activity over most days beats one long session.",
                          "Easy days count: they help recovery and HRV."])
        default:   // energy balance
            return .init(title: "Energy balance", what: "energy balance", noun: "days with both meals and burn",
                signed: true,
                about: ["Calories you ate (meals confirmed on the Mac) minus calories you burned (Apple Health's active plus resting energy) for each day that has both.",
                        "Negative is a deficit and points to weight loss; positive is a surplus. About 7,700 kcal equals a kilogram of body weight."],
                matters: ["Only days with logged meals appear, so skipped meals look like a deficit.",
                          "Your plan's target is the dashed line; within about 250 kcal of it counts as on plan.",
                          "Watch the average over a week rather than single days: burn estimates carry around 10% error.",
                          "A deficit of 300–500 kcal a day is sustainable for most people."])
        }
    }

    static func body(_ key: String, label: String) -> MetricInfo {
        var i = MetricInfo(title: label, what: label.lowercased(), noun: "scale readings", pointName: "Readings",
                           about: [], matters: [])
        switch key {
        case "weight":
            i.about = ["Each dot is a weigh-in from your scale. Weight swings 1–2 kg within a day with water, food and salt, so a single reading says little."]
            i.matters = ["Weigh at the same time, ideally in the morning before eating.", "Judge progress by the 2–3 week trend, not the day-to-day change.",
                         "0.25–0.75 kg a week is a sustainable pace for losing weight."]
        case "bmi":
            i.what = "BMI"
            i.about = ["Body mass index: weight in kilograms divided by height in metres squared. 18.5–25 is the healthy range for most adults."]
            i.matters = ["BMI ignores muscle, so very muscular people can read as overweight; body fat says more.", "It moves exactly with weight, so the trend matches the weight chart."]
        case "fat_pct":
            i.about = ["An estimate, not a measurement: the Deurenberg formula from your BMI, age and sex (1.20 × BMI + 0.23 × age − 10.8 for men − 5.4). The scale's impedance is not used."]
            i.matters = ["Because it comes from BMI, it moves with your weight and cannot show fat lost while muscle is gained.",
                         "Read the trend against your target rather than the exact number.",
                         "Protein and strength training protect muscle while losing weight."]
        case "lean_kg":
            i.about = ["Weight minus fat mass, where fat mass is weight × the estimated body fat %. It is a formula estimate that moves opposite to body fat."]
            i.matters = ["It falls a little as weight falls; a large drop suggests too fast a pace.", "Treat it as a rough guide: it comes from the body fat estimate."]
        case "muscle_kg":
            i.about = ["Lean mass × 0.52 for men or 0.47 for women: a population share of skeletal muscle, not a measurement."]
            i.matters = ["Strength training and enough protein build or keep muscle, though this estimate cannot show it directly.",
                         "It follows lean mass, so read the trend rather than the number."]
        default:   // water_pct
            i.about = ["Estimated as 0.73 × lean mass ÷ weight, because lean tissue is about 73% water. It rises as body fat falls."]
            i.matters = ["Typical ranges: men 50–65%, women 45–60%.", "It is calculated, not measured, so drinking more does not change it."]
        }
        return i
    }
}
