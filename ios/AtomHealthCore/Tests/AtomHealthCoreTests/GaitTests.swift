import Foundation
import Testing
@testable import AtomHealthCore

@Suite struct GaitTests {
    static var cal: Calendar { Fixture.utc }
    static func key(_ back: Int) -> String { HealthMapping.dayKey(Fixture.now.addingTimeInterval(-Double(back) * 86_400), calendar: cal) }

    /// 28 days: asymmetry falls from 14 % to 6 % (rehab working), step length grows, speed 4 → 5 km/h.
    static func summary() -> HealthSummary {
        let days = (0..<28).map { i -> HealthSummary.Day in
            let f = Double(i) / 27
            return .init(day: key(27 - i), gait: ["asym": 14 - 8 * f, "steplen": 55 + 10 * f, "speed": 4 + f])
        }
        return HealthSummary(generatedAt: Fixture.t0, days: days)
    }
    static func math(rehab: Date? = nil) -> HealthMath { HealthMath(summary(), now: Fixture.now, calendar: cal, rehabStart: rehab) }

    @Test func gaitOnlyDaysCountAsData() {
        #expect(!HealthSummary(days: [.init(day: "2027-01-01", gait: ["asym": 9])]).isEmpty)
        #expect(HealthSummary.Day(day: "2027-01-01", gait: [:]).gait == nil)
    }

    @Test func oldSummariesWithoutGaitStillDecode() throws {
        let json = #"{"generatedAt":1,"days":[{"day":"2027-01-01","steps":5}],"workouts":[]}"#
        let s = try JSONDecoder().decode(HealthSummary.self, from: Data(json.utf8))
        #expect(s.days[0].gait == nil && s.days[0].steps == 5)
    }

    @Test func fallingAsymmetryIsImproving() throws {
        let tiles = Self.math().gaitIndices()
        let a = try #require(tiles.first { $0.id == "walk-asym" })
        #expect(a.word == "improving" && a.detail.contains("the week before"))
        #expect(a.state == .ok)                                  // about 6.8 % average, under 10
        #expect(tiles.contains { $0.id == "walk-speed" && $0.word == "improving" })
        #expect(!tiles.contains { $0.id == "walk-rspeed" })      // no running data, no tile
    }

    @Test func rehabStartSetsTheBaseline() throws {
        let start = Fixture.now.addingTimeInterval(-27 * 86_400)
        let a = try #require(Self.math(rehab: start).gaitIndices().first { $0.id == "walk-asym" })
        #expect(a.detail.contains("rehab start"))
        let d = try #require(Self.math(rehab: start).detail("walk-asym", days: 90))
        #expect(d.baselineLabel == "At rehab start" && (d.baseline ?? 0) > 12)
        #expect(d.points.count == 28 && (d.perWeek ?? 0) < 0)     // trend is downward, per week
    }

    @Test func tilesOpenDetails() {
        let m = Self.math()
        #expect(m.hasDetail("walk-asym") && m.detail("walk-nothing", days: 30) == nil)
        #expect(m.detail("walk-asym", days: 7)?.points.count == 7)
    }

    @Test func slippingWhenAsymmetryRises() throws {
        var h = Self.summary()
        for i in h.days.indices { h.days[i].gait?["asym"] = 6 + 8 * Double(i) / 27 }
        let a = try #require(HealthMath(h, now: Fixture.now, calendar: Self.cal).gaitIndices().first { $0.id == "walk-asym" })
        #expect(a.word == "slipping")
    }
}

@Suite struct GaitSyncTests {
    @Test func gaitDayEnvelopeCarriesTheDayAndRoundedValues() throws {
        let c = HealthMapping.gaitDayChange(day: "2026-11-13", values: ["asym": 6.54321, "speed": 4.8])
        #expect(c.type == .gaitDay && c.id == "day:2026-11-13" && c.op == .upsert)
        let data = try #require(c.data)
        #expect(data["day"]?.stringValue == "2026-11-13")
        #expect(EnvelopeType.gaitDay.rawValue == "gait_day")
        guard case let .object(v)? = data["values"] else { Issue.record("values missing"); return }
        #expect(v["asym"]?.doubleValue == 6.543 && v["speed"]?.doubleValue == 4.8)
    }
}
