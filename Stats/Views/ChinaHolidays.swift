//
//  ChinaHolidays.swift
//  Stats
//
//  China's statutory holiday schedule as published by the State Council: which
//  days are days off and which weekend days are shifted into make-up workdays.
//  A year's schedule only appears the preceding November, so 2024-2027 ship
//  inside the binary and any other year is fetched on demand from the
//  holiday-cn dataset and cached under Application Support.
//
//  `holiday(on:)` is main-thread only (it is called from the calendar's render
//  pass); parsing, disk and network work happen on a private queue and merge
//  back on main, followed by a `didChange` notification.
//

import Cocoa
import Kit

internal struct ChinaHoliday {
    internal let isOffDay: Bool
    internal let names: [String]
}

internal struct ChinaHolidayPeriod: Equatable {
    internal let start: Date
    internal let names: [String]
    internal let days: Int
}

internal final class ChinaHolidayStore {
    internal static let shared = ChinaHolidayStore()
    internal static let didChange = Notification.Name("ChinaHolidaysDidChange")

    // upstream shape of the holiday-cn dataset
    private struct Payload: Decodable {
        struct Day: Decodable {
            let name: String
            let date: String
            let isOffDay: Bool
        }
        let days: [Day]
    }

    // the jsDelivr mirror is the reachable one from mainland networks; raw
    // GitHub is kept as the fallback
    private static let mirrors = [
        "https://cdn.jsdelivr.net/gh/NateScarlet/holiday-cn@master/%d.json",
        "https://raw.githubusercontent.com/NateScarlet/holiday-cn/master/%d.json"
    ]
    private static let fetchCooldown: TimeInterval = 6 * 3600

    // bundled years, one `yyyy-MM-dd|off|name` line per entry, off 1 = 放假,
    // 0 = 补班; names joined with 、 when several festivals share the day
    private static let bundled = """
    2024-01-01|1|元旦
    2024-02-04|0|春节
    2024-02-10|1|春节
    2024-02-11|1|春节
    2024-02-12|1|春节
    2024-02-13|1|春节
    2024-02-14|1|春节
    2024-02-15|1|春节
    2024-02-16|1|春节
    2024-02-17|1|春节
    2024-02-18|0|春节
    2024-04-04|1|清明节
    2024-04-05|1|清明节
    2024-04-06|1|清明节
    2024-04-07|0|清明节
    2024-04-28|0|劳动节
    2024-05-01|1|劳动节
    2024-05-02|1|劳动节
    2024-05-03|1|劳动节
    2024-05-04|1|劳动节
    2024-05-05|1|劳动节
    2024-05-11|0|劳动节
    2024-06-10|1|端午节
    2024-09-14|0|中秋节
    2024-09-15|1|中秋节
    2024-09-16|1|中秋节
    2024-09-17|1|中秋节
    2024-09-29|0|国庆节
    2024-10-01|1|国庆节
    2024-10-02|1|国庆节
    2024-10-03|1|国庆节
    2024-10-04|1|国庆节
    2024-10-05|1|国庆节
    2024-10-06|1|国庆节
    2024-10-07|1|国庆节
    2024-10-12|0|国庆节
    2025-01-01|1|元旦
    2025-01-26|0|春节
    2025-01-28|1|春节
    2025-01-29|1|春节
    2025-01-30|1|春节
    2025-01-31|1|春节
    2025-02-01|1|春节
    2025-02-02|1|春节
    2025-02-03|1|春节
    2025-02-04|1|春节
    2025-02-08|0|春节
    2025-04-04|1|清明节
    2025-04-05|1|清明节
    2025-04-06|1|清明节
    2025-04-27|0|劳动节
    2025-05-01|1|劳动节
    2025-05-02|1|劳动节
    2025-05-03|1|劳动节
    2025-05-04|1|劳动节
    2025-05-05|1|劳动节
    2025-05-31|1|端午节
    2025-06-01|1|端午节
    2025-06-02|1|端午节
    2025-09-28|0|国庆节、中秋节
    2025-10-01|1|国庆节、中秋节
    2025-10-02|1|国庆节、中秋节
    2025-10-03|1|国庆节、中秋节
    2025-10-04|1|国庆节、中秋节
    2025-10-05|1|国庆节、中秋节
    2025-10-06|1|国庆节、中秋节
    2025-10-07|1|国庆节、中秋节
    2025-10-08|1|国庆节、中秋节
    2025-10-11|0|国庆节、中秋节
    2026-01-01|1|元旦
    2026-01-02|1|元旦
    2026-01-03|1|元旦
    2026-01-04|0|元旦
    2026-02-14|0|春节
    2026-02-15|1|春节
    2026-02-16|1|春节
    2026-02-17|1|春节
    2026-02-18|1|春节
    2026-02-19|1|春节
    2026-02-20|1|春节
    2026-02-21|1|春节
    2026-02-22|1|春节
    2026-02-23|1|春节
    2026-02-28|0|春节
    2026-04-04|1|清明节
    2026-04-05|1|清明节
    2026-04-06|1|清明节
    2026-05-01|1|劳动节
    2026-05-02|1|劳动节
    2026-05-03|1|劳动节
    2026-05-04|1|劳动节
    2026-05-05|1|劳动节
    2026-05-09|0|劳动节
    2026-06-19|1|端午节
    2026-06-20|1|端午节
    2026-06-21|1|端午节
    2026-09-20|0|国庆节
    2026-09-25|1|中秋节
    2026-09-26|1|中秋节
    2026-09-27|1|中秋节
    2026-10-01|1|国庆节
    2026-10-02|1|国庆节
    2026-10-03|1|国庆节
    2026-10-04|1|国庆节
    2026-10-05|1|国庆节
    2026-10-06|1|国庆节
    2026-10-07|1|国庆节
    2026-10-10|0|国庆节
    2027-01-01|1|元旦
    2027-01-02|1|元旦
    2027-01-03|1|元旦
    2027-01-31|0|春节
    2027-02-05|1|春节
    2027-02-06|1|春节
    2027-02-07|1|春节
    2027-02-08|1|春节
    2027-02-09|1|春节
    2027-02-10|1|春节
    2027-02-11|1|春节
    2027-02-12|1|春节
    2027-02-13|1|春节
    2027-02-14|0|春节
    2027-04-03|1|清明节
    2027-04-04|1|清明节
    2027-04-05|1|清明节
    2027-05-01|1|劳动节
    2027-05-02|1|劳动节
    2027-05-03|1|劳动节
    2027-05-04|1|劳动节
    2027-05-05|1|劳动节
    2027-05-08|0|劳动节
    2027-06-09|1|端午节
    2027-09-15|1|中秋节
    2027-09-26|0|国庆节
    2027-10-01|1|国庆节
    2027-10-02|1|国庆节
    2027-10-03|1|国庆节
    2027-10-04|1|国庆节
    2027-10-05|1|国庆节
    2027-10-06|1|国庆节
    2027-10-07|1|国庆节
    2027-10-09|0|国庆节
    """

    private let work = DispatchQueue(label: "eu.exelban.Stats.chinaHolidays", qos: .utility)
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 12
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    // main thread only
    private var entries: [String: ChinaHoliday] = [:]
    private var knownYears: Set<Int> = []
    private var loadingYears: Set<Int> = []

    private static let keyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private init() {
        self.merge(ChinaHolidayStore.bundled)
    }

    /// The arrangement covering `date`, if the schedule for its year is known.
    internal func holiday(on date: Date) -> ChinaHoliday? {
        self.entries[ChinaHolidayStore.keyFormatter.string(from: date)]
    }

    /// Called from the calendar's render pass. Cheap once a year is known;
    /// otherwise loads the cached copy and falls back to one network attempt.
    internal func ensure(year: Int) {
        guard !self.knownYears.contains(year), !self.loadingYears.contains(year) else { return }
        self.loadingYears.insert(year)

        self.work.async { [weak self] in
            guard let self else { return }
            if let text = try? String(contentsOf: self.cacheURL(year), encoding: .utf8) {
                let parsed = ChinaHolidayStore.parse(text)
                if !parsed.isEmpty {
                    DispatchQueue.main.async { self.finish(year, parsed: parsed) }
                    return
                }
            }
            guard self.cooldownElapsed(year) else {
                DispatchQueue.main.async { self.loadingYears.remove(year) }
                return
            }
            self.fetch(year, mirror: 0)
        }
    }

    /// Statutory holiday runs left in `date`'s calendar year. A known year with
    /// nothing left returns `[]`; an unknown year starts its load and returns
    /// `nil` so callers can distinguish loading from an empty year.
    internal func remainingDaysOff(onOrAfter date: Date) -> [ChinaHolidayPeriod]? {
        let cal = Calendar.current
        let year = cal.component(.year, from: date)
        guard self.knownYears.contains(year) else {
            self.ensure(year: year)
            return nil
        }

        guard let yearStart = cal.date(from: DateComponents(year: year, month: 1, day: 1)),
              let yearEnd = cal.date(byAdding: .year, value: 1, to: yearStart) else { return [] }
        let today = cal.startOfDay(for: date)

        var periods: [ChinaHolidayPeriod] = []
        var runStart: Date?
        var runNames: [String] = []
        var runDays = 0
        var previousDay: Date?

        func finishRun() {
            guard let start = runStart, runDays > 0,
                  let end = cal.date(byAdding: .day, value: runDays - 1, to: start),
                  end >= today else { return }
            periods.append(ChinaHolidayPeriod(start: start, names: runNames, days: runDays))
            runStart = nil
            runNames = []
            runDays = 0
            previousDay = nil
        }

        var day = cal.startOfDay(for: yearStart)
        while day < yearEnd {
            if let entry = self.entries[ChinaHolidayStore.keyFormatter.string(from: day)], entry.isOffDay {
                let continuous = runStart != nil &&
                    previousDay == cal.date(byAdding: .day, value: -1, to: day) &&
                    entry.names == runNames
                if continuous {
                    runDays += 1
                } else {
                    finishRun()
                    runStart = day
                    runNames = entry.names
                    runDays = 1
                }
                previousDay = day
            } else {
                finishRun()
            }
            guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        finishRun()
        return periods
    }

    /// The next stretch of statutory days off on or after `date`: its first
    /// day, the festivals it belongs to and how long it runs. `nil` while the
    /// schedule covering that window is not known — the fetch for the first
    /// unknown year is kicked off here as well.
    internal func nextDaysOff(onOrAfter date: Date) -> (start: Date, names: [String], days: Int)? {
        let cal = Calendar.current
        var day = cal.startOfDay(for: date)

        for _ in 0..<400 {
            let year = cal.component(.year, from: day)
            guard self.knownYears.contains(year) else {
                self.ensure(year: year)
                return nil
            }
            if let entry = self.entries[ChinaHolidayStore.keyFormatter.string(from: day)], entry.isOffDay {
                var start = day
                while let previous = cal.date(byAdding: .day, value: -1, to: start),
                      let candidate = self.entries[ChinaHolidayStore.keyFormatter.string(from: previous)],
                      candidate.isOffDay, candidate.names == entry.names {
                    start = previous
                }
                var days = 0
                var cursor = start
                while let current = self.entries[ChinaHolidayStore.keyFormatter.string(from: cursor)],
                      current.isOffDay, current.names == entry.names,
                      let next = cal.date(byAdding: .day, value: 1, to: cursor) {
                    days += 1
                    cursor = next
                }
                return (start, entry.names, days)
            }
            guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return nil
    }

    // MARK: - fetching

    private func fetch(_ year: Int, mirror: Int) {
        guard mirror < ChinaHolidayStore.mirrors.count,
              let url = URL(string: String(format: ChinaHolidayStore.mirrors[mirror], year)) else {
            DispatchQueue.main.async { self.loadingYears.remove(year) }
            return
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        Store.shared.set(key: ChinaHolidayStore.stampKey(year), value: Int(Date().timeIntervalSince1970))

        self.session.dataTask(with: request) { [weak self] data, response, _ in
            guard let self else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let parsed = status == 200 ? data.map { ChinaHolidayStore.parse(String(decoding: $0, as: UTF8.self)) } ?? [:] : [:]

            guard !parsed.isEmpty else {
                if status == 200 {
                    // the file exists but the year is not announced yet: keep
                    // no cache so the next cooldown window can pick it up
                    DispatchQueue.main.async { self.loadingYears.remove(year) }
                } else {
                    self.fetch(year, mirror: mirror + 1)
                }
                return
            }

            if let data {
                try? FileManager.default.createDirectory(at: self.cacheURL(year).deletingLastPathComponent(),
                                                         withIntermediateDirectories: true)
                try? data.write(to: self.cacheURL(year))
            }
            DispatchQueue.main.async { self.finish(year, parsed: parsed) }
        }.resume()
    }

    private var cacheURL: (Int) -> URL {
        { year in
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            return dir.appendingPathComponent("Stats/china-holidays/\(year).json")
        }
    }

    private func cooldownElapsed(_ year: Int) -> Bool {
        let last = Store.shared.int(key: ChinaHolidayStore.stampKey(year), defaultValue: 0)
        return Date().timeIntervalSince1970 - TimeInterval(last) > ChinaHolidayStore.fetchCooldown
    }

    private static func stampKey(_ year: Int) -> String {
        "ChinaHolidays_lastFetch_\(year)"
    }

    /// Parsed embedded schedule, independent of cache and network state.
    internal static func bundledEntries() -> [String: ChinaHoliday] {
        Self.parse(bundled)
    }

    // MARK: - parsing

    /// Main thread: merges a freshly loaded year and tells the calendar.
    private func finish(_ year: Int, parsed: [String: ChinaHoliday]) {
        self.loadingYears.remove(year)
        let before = self.entries.count
        self.insert(parsed)
        if self.entries.count != before {
            NotificationCenter.default.post(name: ChinaHolidayStore.didChange, object: nil)
        }
    }

    private func merge(_ text: String) {
        self.insert(ChinaHolidayStore.parse(text))
    }

    private func insert(_ parsed: [String: ChinaHoliday]) {
        for (key, holiday) in parsed {
            self.entries[key] = holiday
            if let year = Int(key.prefix(4)) { self.knownYears.insert(year) }
        }
    }

    /// Accepts both the bundled line format and the upstream JSON.
    private static func parse(_ text: String) -> [String: ChinaHoliday] {
        var result: [String: ChinaHoliday] = [:]

        if text.hasPrefix("{") {
            guard let data = text.data(using: .utf8),
                  let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return result }
            for day in payload.days {
                result[day.date] = ChinaHoliday(isOffDay: day.isOffDay,
                                                names: ChinaHolidayStore.split(day.name))
            }
            return result
        }

        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "|")
            guard parts.count == 3, parts[0].count == 10 else { continue }
            result[String(parts[0])] = ChinaHoliday(isOffDay: parts[1] == "1",
                                                    names: ChinaHolidayStore.split(String(parts[2])))
        }
        return result
    }

    private static func split(_ names: String) -> [String] {
        names.split(separator: "、").map(String.init)
    }
}
