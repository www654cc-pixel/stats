//
//  Kit.swift
//  Tests
//
//  Created by Serhiy Mytrovtsiy on 04/07/2026.
//  Using Swift 6.0.
//  Running on macOS 26.5.
//
//  Copyright © 2026 Serhiy Mytrovtsiy. All rights reserved.
//

import XCTest
import Cocoa
import Kit
@testable import Quota

class KitTests: XCTestCase {
    private func textField(in view: NSView, identifier: String) -> NSTextField? {
        if let field = view as? NSTextField, field.identifier?.rawValue == identifier {
            return field
        }
        for subview in view.subviews {
            if let field = self.textField(in: subview, identifier: identifier) {
                return field
            }
        }
        return nil
    }

    func testOpenCodeKeyReturnsNilWithoutAuthFile() {
        let missingAuthFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString).json")

        XCTAssertNil(QuotaReader.openCodeKey(authFile: missingAuthFile))
    }

    func testOpenCodeSettingsDoesNotOfferPlaintextCredentialOverride() {
        let settings = Settings(.quota)
        settings.load(widgets: [])

        XCTAssertNil(self.textField(in: settings, identifier: "Quota_openCodeApiKey"))
    }

    func testOpenCodeKeyReadsOnlyAuthFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StatsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let authFile = directory.appendingPathComponent("auth.json")
        let json = #"{"opencode-go":{"type":"api","key":"sk-auth-file"}}"#
        try Data(json.utf8).write(to: authFile)

        XCTAssertEqual(QuotaReader.openCodeKey(authFile: authFile), "sk-auth-file")
    }

    func testIsNewestVersion_release() throws {
        XCTAssertFalse(isNewestVersion(currentVersion: "v2.11.0", latestVersion: "v2.11.0"))
        XCTAssertTrue(isNewestVersion(currentVersion: "v2.11.0", latestVersion: "v2.11.1"))
        XCTAssertFalse(isNewestVersion(currentVersion: "v2.11.1", latestVersion: "v2.11.0"))
        XCTAssertTrue(isNewestVersion(currentVersion: "v2.11.0", latestVersion: "v2.12.0"))
        XCTAssertFalse(isNewestVersion(currentVersion: "v2.12.0", latestVersion: "v2.11.5"))
        XCTAssertTrue(isNewestVersion(currentVersion: "v2.11.0", latestVersion: "v3.0.0"))
        XCTAssertFalse(isNewestVersion(currentVersion: "v3.0.0", latestVersion: "v2.99.99"))
    }
    
    func testIsNewestVersion_beta() throws {
        XCTAssertFalse(isNewestVersion(currentVersion: "v2.11.0-beta1", latestVersion: "v2.11.0-beta1"))
        XCTAssertFalse(isNewestVersion(currentVersion: "v2.11.0-beta2", latestVersion: "v2.11.0-beta1"))
        XCTAssertTrue(isNewestVersion(currentVersion: "v2.11.0-beta1", latestVersion: "v2.11.0-beta2"))
        XCTAssertTrue(isNewestVersion(currentVersion: "v2.11.0-beta1", latestVersion: "v2.11.0"))
        XCTAssertFalse(isNewestVersion(currentVersion: "v2.11.0-beta1", latestVersion: "v2.10.9"))
        XCTAssertFalse(isNewestVersion(currentVersion: "v2.11.0", latestVersion: "v2.11.1-beta1"))
        XCTAssertTrue(isNewestVersion(currentVersion: "v2.11.0-beta1", latestVersion: "v2.11.1-beta1"))
    }
    
    func testIsNewestVersion_malformed() throws {
        XCTAssertFalse(isNewestVersion(currentVersion: "v3", latestVersion: "v3.0.0"))
        XCTAssertTrue(isNewestVersion(currentVersion: "v3", latestVersion: "v3.0.1"))
        XCTAssertFalse(isNewestVersion(currentVersion: "v3.0", latestVersion: "v3.0.0"))
        XCTAssertFalse(isNewestVersion(currentVersion: "", latestVersion: ""))
    }
    
    func testUnitsGetReadableSpeed_byte() throws {
        XCTAssertEqual(Units(bytes: 0).getReadableSpeed(base: .byte), "0 KB/s")
        XCTAssertEqual(Units(bytes: 999).getReadableSpeed(base: .byte), "0 KB/s")
        XCTAssertEqual(Units(bytes: 1_000).getReadableSpeed(base: .byte), "1 KB/s")
        XCTAssertEqual(Units(bytes: 500_000).getReadableSpeed(base: .byte), "500 KB/s")
        XCTAssertEqual(Units(bytes: 2_500_000).getReadableSpeed(base: .byte), "2.5 MB/s")
        XCTAssertEqual(Units(bytes: 150_000_000).getReadableSpeed(base: .byte), "150 MB/s")
        XCTAssertEqual(Units(bytes: 2_000_000_000).getReadableSpeed(base: .byte), "2.0 GB/s")
        XCTAssertEqual(Units(bytes: 2_000_000_000_000).getReadableSpeed(base: .byte), "2.0 TB/s")
        XCTAssertEqual(Units(bytes: -5).getReadableSpeed(base: .byte), "0 KB/s")
    }
    
    func testUnitsGetReadableSpeed_bit() throws {
        XCTAssertEqual(Units(bytes: 100).getReadableSpeed(base: .bit), "0 Kb/s")
        XCTAssertEqual(Units(bytes: 50_000).getReadableSpeed(base: .bit), "400 Kb/s")
        XCTAssertEqual(Units(bytes: 500_000).getReadableSpeed(base: .bit), "4.0 Mb/s")
        XCTAssertEqual(Units(bytes: 200_000_000).getReadableSpeed(base: .bit), "1.6 Gb/s")
        XCTAssertEqual(Units(bytes: 200_000_000_000).getReadableSpeed(base: .bit), "1.6 Tb/s")
    }
    
    func testUnitsGetReadableSpeed_fixedUnit() throws {
        XCTAssertEqual(Units(bytes: 500_000).getReadableSpeed(base: .byte, unit: "KB"), "500.00 KB/s")
        XCTAssertEqual(Units(bytes: 500_000).getReadableSpeed(base: .byte, unit: "MB"), "0.50 MB/s")
        XCTAssertEqual(Units(bytes: 500_000).getReadableSpeed(base: .bit, unit: "MB"), "4.00 Mb/s")
        XCTAssertEqual(Units(bytes: 1_250_000_000).getReadableSpeed(base: .byte, unit: "GB"), "1.25 GB/s")
        XCTAssertEqual(Units(bytes: 1_250_000_000_000).getReadableSpeed(base: .byte, unit: "TB"), "1.25 TB/s")
    }
    
    func testUnitsGetReadableSpeed_fixedUnitZero() throws {
        for unit in ["KB", "MB", "GB", "TB"] {
            for base in [DataSizeBase.byte, .bit] {
                XCTAssertEqual(Units(bytes: 0).getReadableSpeed(base: base, unit: unit, omitUnits: true), "0.00")
                XCTAssertEqual(Units(bytes: 1).getReadableSpeed(base: base, unit: unit, omitUnits: true), base == .bit && unit == "KB" ? "0.01" : "0.00")
            }
        }
    }
    
    func testUnitsGetReadableSpeed_fixedUnitPrecision() throws {
        XCTAssertEqual(Units(bytes: 4_900).getReadableSpeed(unit: "MB"), "0.00 MB/s")
        XCTAssertEqual(Units(bytes: 5_100).getReadableSpeed(unit: "MB"), "0.01 MB/s")
        XCTAssertEqual(Units(bytes: 10_000).getReadableSpeed(unit: "MB"), "0.01 MB/s")
        XCTAssertEqual(Units(bytes: 350_000).getReadableSpeed(unit: "MB"), "0.35 MB/s")
        XCTAssertEqual(Units(bytes: 1_260_000).getReadableSpeed(unit: "MB"), "1.26 MB/s")
        XCTAssertEqual(Units(bytes: 9_999_000).getReadableSpeed(unit: "MB"), "10.00 MB/s")
        XCTAssertEqual(Units(bytes: 12_340_000).getReadableSpeed(unit: "MB"), "12.34 MB/s")
        XCTAssertEqual(Units(bytes: 99_999_000).getReadableSpeed(unit: "MB"), "100.00 MB/s")
        XCTAssertEqual(Units(bytes: 123_450_000).getReadableSpeed(unit: "MB"), "123.45 MB/s")
        XCTAssertEqual(Units(bytes: 1_000_000_000).getReadableSpeed(unit: "KB"), "1000000.00 KB/s")
    }

    func testQuotaCountdownText() throws {
        let now = Date(timeIntervalSince1970: 1_720_000_000)

        XCTAssertEqual(QuotaCountdownFormatter.text(until: now.addingTimeInterval(4 * 60 + 59), now: now), "4分")
        XCTAssertEqual(QuotaCountdownFormatter.text(until: now.addingTimeInterval(59), now: now), "不足1分")
        XCTAssertEqual(QuotaCountdownFormatter.text(until: now.addingTimeInterval(2 * 3600), now: now), "2时")
        XCTAssertEqual(QuotaCountdownFormatter.text(until: now.addingTimeInterval(2 * 3600 + 3 * 60), now: now), "2时 3分")
        XCTAssertEqual(QuotaCountdownFormatter.text(until: now.addingTimeInterval(3 * 86_400), now: now), "3天")
        XCTAssertEqual(QuotaCountdownFormatter.text(until: now.addingTimeInterval(3 * 86_400 + 3600), now: now), "3天 1时")
        XCTAssertEqual(QuotaCountdownFormatter.text(until: now, now: now), "即将重置")
        XCTAssertNil(QuotaCountdownFormatter.text(until: nil, now: now))
    }

    func testQuotaCountdownParsesISO8601ResetTime() throws {
        let timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let wholeSecond = try XCTUnwrap(QuotaCountdownFormatter.date(fromISO8601: "2026-07-27T16:30:00Z"))
        let wholeSecondParts = calendar.dateComponents(in: timeZone, from: wholeSecond)
        XCTAssertEqual(wholeSecondParts.year, 2026)
        XCTAssertEqual(wholeSecondParts.month, 7)
        XCTAssertEqual(wholeSecondParts.day, 27)
        XCTAssertEqual(wholeSecondParts.hour, 16)
        XCTAssertEqual(wholeSecondParts.minute, 30)

        XCTAssertNotNil(QuotaCountdownFormatter.date(fromISO8601: "2026-07-27T16:30:00.125Z"))
        XCTAssertNil(QuotaCountdownFormatter.date(fromISO8601: "not-a-date"))
    }

    func testQuotaSnapshotsDecodeWithoutCountdownDeadlines() throws {
        let decoder = JSONDecoder()
        XCTAssertNoThrow(try decoder.decode(KimiQuota.self, from: Data("{}".utf8)))
        XCTAssertNoThrow(try decoder.decode(
            CodexWindow.self,
            from: Data("{\"name\":\"weekly\",\"utilization\":50}".utf8)
        ))
    }

    // OpenCode Go: the reader stores the server-side consumed percent and
    // derives the remaining side for display. Cover the conversion and the
    // "which windows exist" gate the UI relies on.
    func testOpenCodeQuotaRemainingConversion() throws {
        var quota = OpenCodeQuota()
        XCTAssertFalse(quota.hasAnyWindow)
        XCTAssertNil(quota.rollingRemainingPct)

        quota.rollingUsedPercent = 2
        quota.weeklyUsedPercent = 3
        quota.monthlyUsedPercent = 61
        XCTAssertTrue(quota.hasAnyWindow)
        XCTAssertEqual(quota.rollingRemainingPct, 98)
        XCTAssertEqual(quota.weeklyRemainingPct, 97)
        XCTAssertEqual(quota.monthlyRemainingPct, 39)
    }

    func testOpenCodeQuotaRemainingClampsOutOfRangeValues() throws {
        var quota = OpenCodeQuota()
        quota.monthlyUsedPercent = 120   // server drift guard: never display negative remaining
        XCTAssertEqual(quota.monthlyRemainingPct, 0)
        quota.monthlyUsedPercent = -5
        XCTAssertEqual(quota.monthlyRemainingPct, 100)
    }

    func testOpenCodeQuotaDecodesFromAPIPayloadShape() throws {
        // The real endpoint returns usage.{rolling|weekly|monthly}.{percent,resetsAt};
        // the reader maps only those nodes, so the snapshot struct must decode an
        // empty object (unknown fields are dropped during mapping).
        let decoder = JSONDecoder()
        XCTAssertNoThrow(try decoder.decode(OpenCodeQuota.self, from: Data("{}".utf8)))
    }
    // DeepSeek /user/balance: amounts are strings, one entry per currency.
    func testDeepSeekBalanceParsesRealPayload() throws {
        let json = """
        {"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"19.54",\
        "granted_balance":"0.00","topped_up_balance":"19.54"}]}
        """
        let b = try XCTUnwrap(DeepSeekBalance.parse(Data(json.utf8)))
        XCTAssertEqual(b.isAvailable, true)
        XCTAssertEqual(b.currency, "CNY")
        XCTAssertEqual(try XCTUnwrap(b.totalBalance), 19.54, accuracy: 0.0001)
        XCTAssertEqual(b.grantedBalance, 0)
        XCTAssertEqual(try XCTUnwrap(b.toppedUpBalance), 19.54, accuracy: 0.0001)
        XCTAssertTrue(b.hasBalance)
    }

    func testDeepSeekBalancePrefersCNYEntry() throws {
        let json = """
        {"is_available":false,"balance_infos":[{"currency":"USD","total_balance":"1.00"},\
        {"currency":"CNY","total_balance":"0.00"}]}
        """
        let b = try XCTUnwrap(DeepSeekBalance.parse(Data(json.utf8)))
        XCTAssertEqual(b.currency, "CNY")
        XCTAssertEqual(b.totalBalance, 0)
        XCTAssertEqual(b.isAvailable, false)
    }

    func testDeepSeekBalanceRejectsPayloadWithoutBalance() throws {
        XCTAssertNil(DeepSeekBalance.parse(Data("{}".utf8)))
        XCTAssertNil(DeepSeekBalance.parse(Data("{\"balance_infos\":[]}".utf8)))
        XCTAssertNil(DeepSeekBalance.parse(Data("{\"balance_infos\":[{\"currency\":\"CNY\"}]}".utf8)))
        XCTAssertNoThrow(try JSONDecoder().decode(DeepSeekBalance.self, from: Data("{}".utf8)))
    }
    // DeepSeek spend is estimated from balance drops between readings.
    private func shanghaiCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return cal
    }

    private func date(_ s: String) -> Date {
        let f = ISO8601DateFormatter()
        return f.date(from: s)!
    }

    func testDeepSeekLedgerBooksDecreasesAndIgnoresTopUps() throws {
        let cal = self.shanghaiCalendar()
        var ledger = DeepSeekSpendLedger()
        ledger.record(total: 20.00, currency: "CNY", at: self.date("2026-11-03T01:00:00Z"), calendar: cal)
        XCTAssertEqual(ledger.spend(onDayOf: self.date("2026-11-03T01:00:00Z"), calendar: cal), 0)

        ledger.record(total: 19.54, currency: "CNY", at: self.date("2026-11-03T02:00:00Z"), calendar: cal)
        ledger.record(total: 50.00, currency: "CNY", at: self.date("2026-11-03T03:00:00Z"), calendar: cal) // top-up
        ledger.record(total: 49.70, currency: "CNY", at: self.date("2026-11-03T04:00:00Z"), calendar: cal)
        let today = ledger.spend(onDayOf: self.date("2026-11-03T05:00:00Z"), calendar: cal)
        XCTAssertEqual(today, 0.76, accuracy: 0.0001)
    }

    func testDeepSeekLedgerSplitsDaysAndSumsMonth() throws {
        let cal = self.shanghaiCalendar()
        var ledger = DeepSeekSpendLedger()
        ledger.record(total: 10.00, currency: "CNY", at: self.date("2026-10-31T10:00:00Z"), calendar: cal)
        ledger.record(total: 9.00, currency: "CNY", at: self.date("2026-10-31T12:00:00Z"), calendar: cal)  // Oct 31 local
        ledger.record(total: 8.50, currency: "CNY", at: self.date("2026-10-31T17:00:00Z"), calendar: cal)  // Nov 1 01:00 local
        ledger.record(total: 8.00, currency: "CNY", at: self.date("2026-11-03T02:00:00Z"), calendar: cal)
        let now = self.date("2026-11-03T03:00:00Z")
        XCTAssertEqual(ledger.spend(onDayOf: now, calendar: cal), 0.5, accuracy: 0.0001)
        XCTAssertEqual(ledger.spend(inMonthOf: now, calendar: cal), 1.0, accuracy: 0.0001)
        XCTAssertEqual(ledger.spend(inMonthOf: self.date("2026-10-31T12:00:00Z"), calendar: cal), 1.0, accuracy: 0.0001)
    }

    func testDeepSeekLedgerResetsOnCurrencyChangeAndRoundTrips() throws {
        let cal = self.shanghaiCalendar()
        var ledger = DeepSeekSpendLedger()
        ledger.record(total: 10, currency: "CNY", at: self.date("2026-11-03T01:00:00Z"), calendar: cal)
        ledger.record(total: 9, currency: "CNY", at: self.date("2026-11-03T02:00:00Z"), calendar: cal)
        ledger.record(total: 3, currency: "USD", at: self.date("2026-11-03T03:00:00Z"), calendar: cal)
        XCTAssertEqual(ledger.spend(onDayOf: self.date("2026-11-03T03:00:00Z"), calendar: cal), 0)
        XCTAssertEqual(ledger.trackingSince, self.date("2026-11-03T03:00:00Z"))

        let data = try JSONEncoder().encode(ledger)
        let back = try JSONDecoder().decode(DeepSeekSpendLedger.self, from: data)
        XCTAssertEqual(back.lastTotal, 3)
        XCTAssertEqual(back.lastCurrency, "USD")
    }
}
