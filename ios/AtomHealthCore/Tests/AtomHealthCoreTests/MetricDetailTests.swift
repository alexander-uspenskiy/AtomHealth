import Foundation
import Testing
@testable import AtomHealthCore

@Suite struct MetricDetailTests {
    @Test func hrvDetailHasBaselineBandAndRollingAverage() throws {
        let d = try #require(try HealthSummaryTests.math().detail("hrv", days: 30))
        #expect(d.points.count == 14 && d.rolling.count == 12 && !d.isBars)
        #expect(d.latest == 30 && d.baseline == 50 && d.baselineLabel == "7-day baseline" && d.min == 30 && d.max == 50)
        let lo = try #require(d.normalLow), hi = try #require(d.normalHigh)
        #expect(lo < 50 && hi > 48 && lo < hi)
        #expect(try HealthSummaryTests.math().detail("hrv", days: 7)?.points.count == 7)
    }

    @Test func dailyTotalsAreBarsAndLeaveTodayOutOfTheAverage() throws {
        let d = try #require(try HealthSummaryTests.math().detail("steps7", days: 30))
        #expect(d.isBars && d.normalLow == nil && d.goal == 10_000)
        #expect(d.latest == 9_300 && d.average == 8_600 && d.min == 8_000 && d.max == 9_300)   // 8,000…9,200 before today
        #expect(try HealthSummaryTests.math().detail("workouts", days: 30)?.title == "Exercise minutes")
    }

    @Test func trendAndMedian() {
        #expect(MetricDetail.median([3, 1, 2]) == 2 && MetricDetail.median([1, 2, 3, 10]) == 2.5 && MetricDetail.median([]) == nil)
        let t0 = Date(timeIntervalSince1970: 0)
        let pts = (0..<5).map { MetricDetail.Point(date: t0.addingTimeInterval(Double($0) * 86_400), value: 80 - 0.5 * Double($0)) }
        let f = MetricDetail.fit(pts)
        #expect(abs((f?.perDay ?? 0) + 0.5) < 1e-9 && abs((f?.last.value ?? 0) - 78) < 1e-9)
        #expect(MetricDetail.fit(Array(pts.prefix(2))) == nil)
    }

    @Test func tilesWithoutHistoryHaveNoDetail() throws {
        let m = try HealthSummaryTests.math()
        #expect(!m.hasDetail("vo2") && m.detail("vo2", days: 30) == nil)
        #expect(m.detail("balance-week", days: 30) == nil)                 // no meals logged
    }

    @Test func energyBalanceDetailPlotsEachLoggedDay() throws {
        func meal(_ back: Int, _ kcal: Int) -> String {
            #"{"ts":\#(Fixture.now.timeIntervalSince1970 - Double(back) * 86_400 - 3_000),"type":"lunch","status":"confirmed","kcal":\#(kcal)}"#
        }
        let meals = "[" + [3, 2, 1].map { meal($0, 1_700) }.joined(separator: ",") + "," + meal(0, 1_000) + "]"
        let d = try #require(try HealthSummaryTests.math(meals: meals).detail("balance-today", days: 30))
        #expect(d.isBars && d.points.count == 4 && d.average == -400 && d.latest == -1_100)
    }

    @Test func bodyKpiDetailUsesReadingsAndTarget() throws {
        let m = try Fixture.math()
        let d = try #require(m.detail("weight", days: 30))
        #expect(d.points.count == 10 && d.latest == 85 && d.goal == 71.3 && d.goalLabel == "optimal 71.3")
        #expect(abs(try #require(d.baseline) - 85.8) < 1e-9)                // the 7 readings before the latest
        #expect(m.detail("weight", days: 7)?.points.count == 7)
        #expect(m.detail("bmi", days: 30)?.goal == nil && m.detail("nope", days: 30) == nil)
    }
}
