//
//  ChinaHolidays.swift
//  Tests
//

import XCTest
@testable import Stats

final class ChinaHolidaysTests: XCTestCase {
    private struct PeriodFixture {
        let start: String
        let end: String
        let names: [String]
        let days: Int
    }

    private func date(_ key: String, hour: Int = 12, minute: Int = 0) -> Date {
        let parts = key.split(separator: "-").map { Int($0)! }
        let components = DateComponents(
            year: parts[0], month: parts[1], day: parts[2], hour: hour, minute: minute
        )
        return Calendar.current.date(from: components)!
    }

    private func dayKey(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    private func dayStart(_ key: String) -> Date {
        Calendar.current.startOfDay(for: self.date(key))
    }

    private func assertEntry(
        _ key: String,
        in entries: [String: ChinaHoliday],
        isOffDay: Bool,
        names: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let entry = entries[key]
        XCTAssertNotNil(entry, "missing \(key)", file: file, line: line)
        XCTAssertEqual(entry?.isOffDay, isOffDay, "wrong off-day flag for \(key)", file: file, line: line)
        XCTAssertEqual(entry?.names, names, "wrong festival names for \(key)", file: file, line: line)
    }

    func testBundled2027ScheduleMatchesStateCouncilNotice() {
        let entries = ChinaHolidayStore.bundledEntries()
        let periods = [
            PeriodFixture(start: "2027-01-01", end: "2027-01-03", names: ["元旦"], days: 3),
            PeriodFixture(start: "2027-02-05", end: "2027-02-13", names: ["春节"], days: 9),
            PeriodFixture(start: "2027-04-03", end: "2027-04-05", names: ["清明节"], days: 3),
            PeriodFixture(start: "2027-05-01", end: "2027-05-05", names: ["劳动节"], days: 5),
            PeriodFixture(start: "2027-06-09", end: "2027-06-09", names: ["端午节"], days: 1),
            PeriodFixture(start: "2027-09-15", end: "2027-09-15", names: ["中秋节"], days: 1),
            PeriodFixture(start: "2027-10-01", end: "2027-10-07", names: ["国庆节"], days: 7)
        ]
        let makeups = [
            "2027-01-31": ["春节"],
            "2027-02-14": ["春节"],
            "2027-05-08": ["劳动节"],
            "2027-09-26": ["国庆节"],
            "2027-10-09": ["国庆节"]
        ]

        var offDays: Set<String> = []
        for period in periods {
            var day = self.date(period.start)
            let end = self.date(period.end)
            var count = 0
            while day <= end {
                let key = self.dayKey(day)
                self.assertEntry(key, in: entries, isOffDay: true, names: period.names)
                XCTAssertTrue(offDays.insert(key).inserted, "duplicate \(key)")
                count += 1
                day = Calendar.current.date(byAdding: .day, value: 1, to: day)!
            }
            XCTAssertEqual(count, period.days, "wrong length for \(period.start)")
        }
        XCTAssertEqual(offDays.count, 29)

        for (key, names) in makeups {
            self.assertEntry(key, in: entries, isOffDay: false, names: names)
        }

        var yearEntries: Set<String> = []
        var workdays: Set<String> = []
        var extraOffDays: Set<String> = []
        var day = self.date("2027-01-01")
        let yearEnd = self.date("2027-12-31")
        while day <= yearEnd {
            let key = self.dayKey(day)
            if let entry = entries[key] {
                XCTAssertTrue(yearEntries.insert(key).inserted, "duplicate entry \(key)")
                if entry.isOffDay {
                    if !offDays.contains(key) { extraOffDays.insert(key) }
                } else {
                    workdays.insert(key)
                }
            }
            day = Calendar.current.date(byAdding: .day, value: 1, to: day)!
        }
        XCTAssertEqual(yearEntries.count, 34)
        XCTAssertEqual(extraOffDays, [])
        XCTAssertEqual(workdays, Set(makeups.keys))
    }

    func testRemainingDaysOffFromJanuary2027ListsSevenPeriods() throws {
        let periods = try XCTUnwrap(
            ChinaHolidayStore.shared.remainingDaysOff(onOrAfter: self.date("2027-01-01"))
        )

        XCTAssertEqual(periods.count, 7)
        XCTAssertEqual(periods.first, ChinaHolidayPeriod(
            start: self.dayStart("2027-01-01"), names: ["元旦"], days: 3
        ))
        XCTAssertEqual(periods.last, ChinaHolidayPeriod(
            start: self.dayStart("2027-10-01"), names: ["国庆节"], days: 7
        ))
    }

    func testRemainingDaysOffIncludesOngoingPeriod() throws {
        let periods = try XCTUnwrap(
            ChinaHolidayStore.shared.remainingDaysOff(onOrAfter: self.date("2027-02-06"))
        )

        XCTAssertEqual(periods.first, ChinaHolidayPeriod(
            start: self.dayStart("2027-02-05"), names: ["春节"], days: 9
        ))
    }

    func testRemainingDaysOffUsesCalendarDayBoundaries() throws {
        let during = try XCTUnwrap(
            ChinaHolidayStore.shared.remainingDaysOff(
                onOrAfter: self.date("2027-10-07", hour: 23, minute: 59)
            )
        )
        XCTAssertEqual(during.last, ChinaHolidayPeriod(
            start: self.dayStart("2027-10-01"), names: ["国庆节"], days: 7
        ))

        let after = try XCTUnwrap(
            ChinaHolidayStore.shared.remainingDaysOff(
                onOrAfter: self.date("2027-10-08", hour: 0, minute: 0)
            )
        )
        XCTAssertEqual(after, [])
    }

    func testRemainingDaysOffExcludesNextYear() throws {
        let periods = try XCTUnwrap(
            ChinaHolidayStore.shared.remainingDaysOff(onOrAfter: self.date("2026-11-23"))
        )
        XCTAssertEqual(periods, [])
    }

    func testRemainingDaysOffTreatsCombinedFestivalNamesAsOnePeriod() throws {
        let periods = try XCTUnwrap(
            ChinaHolidayStore.shared.remainingDaysOff(onOrAfter: self.date("2025-10-01"))
        )

        XCTAssertEqual(periods, [ChinaHolidayPeriod(
            start: self.dayStart("2025-10-01"), names: ["国庆节", "中秋节"], days: 8
        )])
    }

    func testRemainingDaysOffIncludesSingleDayFestivals() throws {
        let periods = try XCTUnwrap(
            ChinaHolidayStore.shared.remainingDaysOff(onOrAfter: self.date("2027-06-01"))
        )

        XCTAssertEqual(periods, [
            ChinaHolidayPeriod(start: self.dayStart("2027-06-09"), names: ["端午节"], days: 1),
            ChinaHolidayPeriod(start: self.dayStart("2027-09-15"), names: ["中秋节"], days: 1),
            ChinaHolidayPeriod(start: self.dayStart("2027-10-01"), names: ["国庆节"], days: 7)
        ])
    }

    func testNextDaysOffFromNovember2026FindsNewYear2027() throws {
        let next = try XCTUnwrap(
            ChinaHolidayStore.shared.nextDaysOff(onOrAfter: self.date("2026-11-23"))
        )

        XCTAssertEqual(next.start, self.dayStart("2027-01-01"))
        XCTAssertEqual(next.names, ["元旦"])
        XCTAssertEqual(next.days, 3)
    }
}
