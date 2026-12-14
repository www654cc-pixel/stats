//
//  LidSleepControllerTests.swift
//  Tests
//

import XCTest
import IOKit.ps
import IOKit.pwr_mgt
@testable import Stats

private final class OwnedBox {
    var value: Bool
    init(_ value: Bool) {
        self.value = value
    }
}

private final class FakeLidSleepBackend: LidSleepBackend {
    var externalPower = false
    var internalBattery = true
    var lidClosed = false
    var externalDisplay = false
    var systemSleepDisabled: Bool? = false

    var nextStartResults: [Result<Void, LidSleepError>] = []
    var nextEnableResults: [Result<Void, LidSleepError>] = []
    var nextAdoptResults: [Result<Void, LidSleepError>] = []
    var nextHeartbeatResults: [Result<Void, LidSleepError>] = []
    var nextDisableResults: [Result<Void, LidSleepError>] = []
    var nextTriggerSleepResult: Result<Void, LidSleepError>?
    var enableDelaySeconds: TimeInterval = 0

    var events: [String] = []
    var enableCalls = 0
    var adoptCalls = 0
    var heartbeatCalls = 0
    var disableCalls: [(triggerSleep: Bool, ext: Bool)] = []
    var sleepNowCount = 0
    var delayedSleepNowCount = 0
    var assertionCreateCount = 0
    var assertionReleaseCount = 0
    var daemonStartCount = 0
    var daemonStopCount = 0
    var daemonRunning = false
    private var nextAssertionID: IOPMAssertionID = 100

    func externalPowerIsConnected() -> Bool {
        self.externalPower
    }

    func hasInternalBattery() -> Bool {
        self.internalBattery
    }

    func isLidClosed() -> Bool {
        self.lidClosed
    }

    func hasExternalDisplay() -> Bool {
        self.externalDisplay
    }

    func readSystemSleepDisabled() -> Bool? {
        self.events.append("read")
        return self.systemSleepDisabled
    }

    func startWriterDaemon() -> Result<Void, LidSleepError> {
        self.events.append("daemon.start")
        self.daemonStartCount += 1
        if !self.nextStartResults.isEmpty {
            let forced = self.nextStartResults.removeFirst()
            if case .success = forced {
                self.daemonRunning = true
            }
            return forced
        }
        self.daemonRunning = true
        return .success(())
    }

    func daemonEnable(hasExternalDisplay: Bool) -> Result<Void, LidSleepError> {
        if self.enableDelaySeconds > 0 {
            Thread.sleep(forTimeInterval: self.enableDelaySeconds)
        }
        self.events.append("daemon.enable(\(hasExternalDisplay))")
        self.enableCalls += 1
        guard self.daemonRunning else { return .failure(.watchdogFailed) }
        if !self.nextEnableResults.isEmpty {
            let forced = self.nextEnableResults.removeFirst()
            if case .success = forced {
                self.systemSleepDisabled = true
            }
            return forced
        }
        self.systemSleepDisabled = true
        return .success(())
    }

    func daemonAdopt(hasExternalDisplay: Bool) -> Result<Void, LidSleepError> {
        self.events.append("daemon.adopt(\(hasExternalDisplay))")
        self.adoptCalls += 1
        guard self.daemonRunning else { return .failure(.watchdogFailed) }
        if !self.nextAdoptResults.isEmpty {
            return self.nextAdoptResults.removeFirst()
        }
        guard self.externalPower && self.systemSleepDisabled == .some(true) else {
            return .failure(.verificationFailed)
        }
        return .success(())
    }

    func daemonHeartbeat(hasExternalDisplay: Bool) -> Result<Void, LidSleepError> {
        self.events.append("daemon.beat(\(hasExternalDisplay))")
        self.heartbeatCalls += 1
        guard self.daemonRunning else { return .failure(.watchdogFailed) }
        if !self.nextHeartbeatResults.isEmpty {
            return self.nextHeartbeatResults.removeFirst()
        }
        return .success(())
    }

    func daemonDisable(triggerSleepIfLidClosed: Bool, hasExternalDisplay: Bool) -> Result<Void, LidSleepError> {
        self.events.append("daemon.disable(sleep:\(triggerSleepIfLidClosed),ext:\(hasExternalDisplay))")
        self.disableCalls.append((triggerSleepIfLidClosed, hasExternalDisplay))
        guard self.daemonRunning else { return .failure(.watchdogFailed) }
        if !self.nextDisableResults.isEmpty {
            let forced = self.nextDisableResults.removeFirst()
            switch forced {
            case .success:
                self.systemSleepDisabled = false
                if triggerSleepIfLidClosed && !self.externalPower && self.lidClosed && !hasExternalDisplay {
                    self.sleepNowCount += 1
                }
            case .failure(.sleepNowFailed):
                // disablesleep=0 succeeded, only sleepnow failed
                self.systemSleepDisabled = false
                self.sleepNowCount += 1
            case .failure:
                break
            }
            return forced
        }
        self.systemSleepDisabled = false
        if triggerSleepIfLidClosed && !self.externalPower && self.lidClosed && !hasExternalDisplay {
            self.sleepNowCount += 1
        }
        return .success(())
    }

    func triggerClamshellSleepNow() -> Result<Void, LidSleepError> {
        self.events.append("sleepNow.delayed")
        self.delayedSleepNowCount += 1
        self.sleepNowCount += 1
        if let forced = self.nextTriggerSleepResult {
            self.nextTriggerSleepResult = nil
            return forced
        }
        return .success(())
    }

    func stopWriterDaemonGracefully() {
        self.events.append("daemon.stop")
        self.daemonStopCount += 1
        self.daemonRunning = false
    }

    func isWriterDaemonRunning() -> Bool {
        self.daemonRunning
    }

    func createPreventSystemSleepAssertion(reason: String) -> Result<IOPMAssertionID, LidSleepError> {
        self.assertionCreateCount += 1
        let id = self.nextAssertionID
        self.nextAssertionID += 1
        return .success(id)
    }

    func releaseAssertion(_ assertionID: IOPMAssertionID) -> IOReturn {
        self.assertionReleaseCount += 1
        return kIOReturnSuccess
    }
}

final class LidSleepControllerTests: XCTestCase {
    private func makeController(
        backend: FakeLidSleepBackend,
        autoEnable: @escaping () -> Bool = { true },
        ownedBox: OwnedBox = OwnedBox(false),
        heartbeatInterval: TimeInterval = 60,
        retryInterval: TimeInterval = 0.05,
        undockGraceInterval: TimeInterval = 0.05,
        undockGraceMaxChecks: Int = 6,
        synchronousExecution: Bool = true
    ) -> LidSleepController {
        LidSleepController(
            backend: backend,
            autoEnableProvider: autoEnable,
            readOwned: { ownedBox.value },
            writeOwned: { ownedBox.value = $0 },
            heartbeatInterval: heartbeatInterval,
            retryInterval: retryInterval,
            undockGraceInterval: undockGraceInterval,
            undockGraceMaxChecks: undockGraceMaxChecks,
            synchronousExecution: synchronousExecution
        )
    }

    private func assertSuccess(_ result: Result<Void, LidSleepError>, file: StaticString = #filePath, line: UInt = #line) {
        if case .failure(let err) = result {
            XCTFail("Expected success, got failure: \(err)", file: file, line: line)
        }
    }

    private func assertFailure(_ result: Result<Void, LidSleepError>, expected: LidSleepError, file: StaticString = #filePath, line: UInt = #line) {
        switch result {
        case .success:
            XCTFail("Expected failure(\(expected)), got success", file: file, line: line)
        case .failure(let actual):
            XCTAssertEqual(actual, expected, file: file, line: line)
        }
    }

    // MARK: - Core lifecycle & ordering

    func testAutoEnablesOnExternalPowerAndCleansUpOnUnplugWithLidOpen() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        let owned = OwnedBox(false)
        let controller = self.makeController(backend: backend, ownedBox: owned)

        controller.syncWithPowerState()

        XCTAssertTrue(controller.isEnabled)
        XCTAssertFalse(controller.isPendingRestore)
        XCTAssertNil(controller.lastError)
        XCTAssertTrue(owned.value)
        XCTAssertEqual(backend.enableCalls, 1)
        XCTAssertEqual(backend.systemSleepDisabled, true)
        XCTAssertTrue(backend.daemonRunning)
        XCTAssertEqual(backend.assertionCreateCount, 1)

        // Activation order: read (confirm 0) -> daemon.start -> daemon.enable -> read (confirm 1)
        XCTAssertEqual(backend.events, ["read", "daemon.start", "daemon.enable(false)", "read"])

        backend.events.removeAll()

        // Unplug while lid is open -> daemon.disable -> read (confirm 0) -> daemon.stop, no sleepNow
        backend.externalPower = false
        backend.lidClosed = false
        controller.syncWithPowerState()

        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isPendingRestore)
        XCTAssertFalse(owned.value)
        XCTAssertEqual(backend.systemSleepDisabled, false)
        XCTAssertFalse(backend.daemonRunning)
        XCTAssertEqual(backend.assertionReleaseCount, 1)
        XCTAssertEqual(backend.sleepNowCount, 0)
        XCTAssertEqual(backend.events, ["daemon.disable(sleep:true,ext:false)", "read", "daemon.stop"])
    }

    func testUnpluggingWhileLidClosedWithoutExternalDisplayTriggersSleepNowViaSingleWriter() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        let controller = self.makeController(backend: backend)
        controller.syncWithPowerState()
        XCTAssertTrue(controller.isEnabled)

        backend.lidClosed = true
        backend.externalDisplay = false
        backend.externalPower = false
        controller.syncWithPowerState()

        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isPendingRestore)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(backend.systemSleepDisabled, false)
        XCTAssertFalse(backend.daemonRunning)
        XCTAssertEqual(backend.sleepNowCount, 1)
    }

    func testUnpluggingWhileLidClosedWithExternalDisplayDoesNotForceSleepNow() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        let controller = self.makeController(backend: backend)
        controller.syncWithPowerState()

        backend.lidClosed = true
        backend.externalDisplay = true
        backend.externalPower = false
        controller.syncWithPowerState()

        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(backend.systemSleepDisabled, false)
        XCTAssertEqual(backend.sleepNowCount, 0)
    }

    func testManualDisableLastsOnlyForCurrentACSession() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        let controller = self.makeController(backend: backend)
        controller.syncWithPowerState()
        XCTAssertTrue(controller.isEnabled)

        controller.userToggle()
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(backend.systemSleepDisabled, false)

        controller.syncWithPowerState()
        XCTAssertFalse(controller.isEnabled)

        backend.externalPower = false
        controller.syncWithPowerState()
        backend.externalPower = true
        controller.syncWithPowerState()
        XCTAssertTrue(controller.isEnabled)
        XCTAssertEqual(backend.systemSleepDisabled, true)
    }

    func testHealsWhenKernelResetsSleepDisabledOnWake() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        let controller = self.makeController(backend: backend)
        controller.syncWithPowerState()
        XCTAssertEqual(backend.enableCalls, 1)

        backend.systemSleepDisabled = false
        controller.syncWithPowerState()

        XCTAssertTrue(controller.isEnabled)
        XCTAssertEqual(backend.systemSleepDisabled, true)
        XCTAssertEqual(backend.enableCalls, 2)
    }

    func testDeinitRestoresSleepAndStopsDaemon() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        var controller: LidSleepController? = self.makeController(backend: backend)
        controller?.syncWithPowerState()
        XCTAssertEqual(backend.systemSleepDisabled, true)
        XCTAssertTrue(backend.daemonRunning)

        controller = nil

        XCTAssertEqual(backend.systemSleepDisabled, false)
        XCTAssertFalse(backend.daemonRunning)
        XCTAssertEqual(backend.assertionReleaseCount, 1)
    }

    // MARK: - Restore failure, read-back verification, sleepNow error

    func testRestoreFailureOnUnplugKeepsDaemonAlertsAndRetriesUntilVerified() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        let controller = self.makeController(backend: backend, retryInterval: 0.05)
        controller.syncWithPowerState()
        XCTAssertTrue(controller.isEnabled)

        backend.lidClosed = true
        backend.externalDisplay = false
        backend.externalPower = false
        backend.nextDisableResults = [.failure(.commandFailed(1))]

        controller.syncWithPowerState()

        XCTAssertEqual(backend.systemSleepDisabled, true)
        XCTAssertTrue(backend.daemonRunning)
        XCTAssertTrue(controller.isEnabled)
        XCTAssertTrue(controller.isPendingRestore)
        XCTAssertEqual(controller.lastError, .commandFailed(1))
        XCTAssertEqual(backend.sleepNowCount, 0)

        let exp = expectation(description: "retry succeeds and sleeps once")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            exp.fulfill()
        }
        wait(for: [exp], timeout: 1.0)

        XCTAssertEqual(backend.systemSleepDisabled, false)
        XCTAssertFalse(backend.daemonRunning)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isPendingRestore)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(backend.sleepNowCount, 1)
    }

    func testSleepNowFailureIsSurfacedInLastError() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        let controller = self.makeController(backend: backend)
        controller.syncWithPowerState()

        backend.lidClosed = true
        backend.externalDisplay = false
        backend.externalPower = false
        backend.nextDisableResults = [.failure(.sleepNowFailed(1))]

        controller.syncWithPowerState()

        XCTAssertEqual(backend.systemSleepDisabled, false)
        XCTAssertFalse(backend.daemonRunning)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.lastError, .sleepNowFailed(1))
    }

    // MARK: - Reviewer Finding 3 regressions: owned/unknown/nil handling before preference

    func testOwnedResidueOnACWithAutoEnableOffRestoresInsteadOfOrphaning() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        backend.systemSleepDisabled = true // residue from prior Stats crash
        let owned = OwnedBox(true)
        let controller = self.makeController(backend: backend, autoEnable: { false }, ownedBox: owned)

        // Sync three times: must immediately restore to 0 on first sync instead of showing UI off + no daemon + kernel 1.
        controller.syncWithPowerState()
        controller.syncWithPowerState()
        controller.syncWithPowerState()

        XCTAssertEqual(backend.systemSleepDisabled, false)
        XCTAssertFalse(owned.value)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isPendingRestore)
        XCTAssertNil(controller.lastError)
        XCTAssertFalse(backend.daemonRunning)
    }

    func testOwnedResidueOnACWithAutoEnableOnAndDaemonStartFailureEntersPendingRestoreAlert() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        backend.systemSleepDisabled = true
        let owned = OwnedBox(true)
        let controller = self.makeController(backend: backend, autoEnable: { true }, ownedBox: owned, retryInterval: 60)

        // Both adopt attempt and immediate rollback attempt fail to start daemon -> must NOT silently orphan kernel=1.
        backend.nextStartResults = [.failure(.watchdogFailed), .failure(.watchdogFailed)]
        controller.syncWithPowerState()

        XCTAssertEqual(backend.systemSleepDisabled, true)
        XCTAssertTrue(owned.value)
        XCTAssertTrue(controller.isPendingRestore)
        XCTAssertEqual(controller.lastError, .watchdogFailed)

        // Once daemon can start again, next sync restores 0 and clears alert.
        controller.syncWithPowerState()
        XCTAssertEqual(backend.systemSleepDisabled, false)
        XCTAssertFalse(owned.value)
        XCTAssertFalse(controller.isPendingRestore)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertNil(controller.lastError)
    }

    func testActiveSessionTransientNilReadDoesNotOrphanAndLaterResetReleasesAssertion() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        let owned = OwnedBox(false)
        let controller = self.makeController(backend: backend, autoEnable: { false }, ownedBox: owned)

        XCTAssertTrue(controller.enable())
        XCTAssertTrue(controller.isEnabled)
        XCTAssertEqual(backend.assertionCreateCount, 1)
        XCTAssertEqual(backend.assertionReleaseCount, 0)

        // Transient unreadable kernel state (nil) while daemon heartbeat still succeeds: must stay managed.
        backend.systemSleepDisabled = nil
        controller.syncWithPowerState()
        XCTAssertTrue(controller.isEnabled)
        XCTAssertTrue(owned.value)

        // Kernel read returns true again: still managed.
        backend.systemSleepDisabled = true
        controller.syncWithPowerState()
        XCTAssertTrue(controller.isEnabled)

        // Later kernel resets to false: must release assertion and clean up ownership/daemon.
        backend.systemSleepDisabled = false
        controller.syncWithPowerState()
        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(owned.value)
        XCTAssertEqual(backend.assertionReleaseCount, 1)
    }

    func testUnownedActivationRejectsNilKernelStateWithoutWriting1() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        backend.systemSleepDisabled = nil // unknown whether another app set SleepDisabled=1
        let owned = OwnedBox(false)
        let controller = self.makeController(backend: backend, autoEnable: { true }, ownedBox: owned)

        controller.syncWithPowerState()

        XCTAssertEqual(backend.enableCalls, 0)
        XCTAssertTrue(backend.disableCalls.isEmpty)
        XCTAssertFalse(owned.value)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.lastError, .verificationFailed)
    }

    func testDoesNotClobberExternallyEnabledSleepDisabledOnBatteryOrAC() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = false
        backend.systemSleepDisabled = true // enabled externally
        let owned = OwnedBox(false)
        let controller = self.makeController(backend: backend, autoEnable: { false }, ownedBox: owned)

        controller.syncWithPowerState()
        XCTAssertTrue(backend.disableCalls.isEmpty)
        XCTAssertEqual(backend.systemSleepDisabled, true)

        backend.externalPower = true
        controller.syncWithPowerState()
        XCTAssertEqual(backend.enableCalls, 0)
        XCTAssertTrue(backend.disableCalls.isEmpty)
        XCTAssertEqual(backend.systemSleepDisabled, true)
    }

    func testACPowerParsingRequiresExplicitACPowerValue() {
        XCTAssertFalse(SystemLidSleepBackend.isACPower(providingType: nil, sourceDescriptions: []))
        XCTAssertFalse(SystemLidSleepBackend.isACPower(providingType: nil, sourceDescriptions: [[:]]))
        XCTAssertFalse(SystemLidSleepBackend.isACPower(providingType: "Battery Power", sourceDescriptions: [[kIOPSPowerSourceStateKey: "AC Power"]]))
        XCTAssertFalse(SystemLidSleepBackend.isACPower(providingType: "UPS Power", sourceDescriptions: []))
        XCTAssertFalse(SystemLidSleepBackend.isACPower(providingType: "Off Line", sourceDescriptions: []))
        XCTAssertFalse(SystemLidSleepBackend.isACPower(providingType: "", sourceDescriptions: []))
        XCTAssertTrue(SystemLidSleepBackend.isACPower(providingType: kIOPSACPowerValue, sourceDescriptions: []))
        XCTAssertTrue(SystemLidSleepBackend.isACPower(providingType: nil, sourceDescriptions: [[kIOPSPowerSourceStateKey: kIOPSACPowerValue]]))
        XCTAssertFalse(SystemLidSleepBackend.isACPower(providingType: nil, sourceDescriptions: [[kIOPSPowerSourceStateKey: "Unknown"]]))
    }

    func testUserToggleAndEnableRejectBatteryPower() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = false
        let controller = self.makeController(backend: backend, autoEnable: { false })

        controller.userToggle()
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(backend.enableCalls, 0)
        XCTAssertEqual(controller.lastError, .externalPowerRequired)

        XCTAssertFalse(controller.enable())
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(backend.enableCalls, 0)
    }

    func testClearsOwnedStaleSleepDisabledFromPriorCrashOnBattery() {
        let owned = OwnedBox(true)
        let backend = FakeLidSleepBackend()
        backend.externalPower = false
        backend.lidClosed = true
        backend.systemSleepDisabled = true
        let controller = self.makeController(backend: backend, ownedBox: owned)

        controller.syncWithPowerState()

        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(backend.systemSleepDisabled, false)
        XCTAssertFalse(owned.value)
        XCTAssertEqual(backend.sleepNowCount, 0)
    }

    func testDesktopMacWithoutInternalBatteryDoesNotAutoEnable() {
        let backend = FakeLidSleepBackend()
        backend.internalBattery = false
        backend.externalPower = true
        let controller = self.makeController(backend: backend)

        controller.syncWithPowerState()

        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(backend.enableCalls, 0)
        XCTAssertEqual(backend.systemSleepDisabled, false)
    }

    func testNotifyChangeSkipsDuplicateStateEmissions() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        let controller = self.makeController(backend: backend)
        var notifications = 0
        controller.onChange = { notifications += 1 }

        controller.syncWithPowerState()
        XCTAssertEqual(notifications, 1)

        // Identical AC state stays suppressed by notifyChange(onPower:force: false).
        controller.syncWithPowerState()
        controller.syncWithPowerState()
        XCTAssertEqual(notifications, 1)

        // Power loss changes state and notifies once more.
        backend.externalPower = false
        controller.syncWithPowerState()
        XCTAssertEqual(notifications, 2)
    }

    // MARK: - Real single-writer daemon subprocess integration tests

    private struct FakeCLISandbox {
        let dir: URL
        let lockDir: URL
        let stateFile: URL
        let powerFile: URL
        let lidFile: URL
        let failCountFile: URL
        let sleepNowFailFile: URL
        let pauseEnableFile: URL
        let enableStartedFile: URL
        let hangBattFile: URL
        let logFile: URL
        let config: LidSleepWatchdogConfig

        static func create(
            sleepDisabled: Bool = false,
            power: String = "AC Power",
            lidClosed: Bool = false,
            initialFailures: Int = 0,
            sleepNowFail: Bool = false,
            leaseSeconds: Double = 3.0,
            checkCs: Int = 10,
            retryInterval: Double = 0.05,
            maxRetryInterval: Double = 0.08,
            commandTimeout: Double = 1.0,
            probeTimeout: Double = 0.5,
            launchViaLaunchctl: Bool = false,
            nonExecSudo: Bool = false
        ) throws -> FakeCLISandbox {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stats-daemon-test-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            let lockDir = dir.appendingPathComponent("writer.lock")
            let stateFile = dir.appendingPathComponent("sleep_disabled")
            let powerFile = dir.appendingPathComponent("power")
            let lidFile = dir.appendingPathComponent("lid")
            let failCountFile = dir.appendingPathComponent("fail_count")
            let sleepNowFailFile = dir.appendingPathComponent("sleepnow_fail")
            let pauseEnableFile = dir.appendingPathComponent("pause_enable")
            let enableStartedFile = dir.appendingPathComponent("enable_started")
            let hangBattFile = dir.appendingPathComponent("hang_batt")
            let logFile = dir.appendingPathComponent("calls.log")

            try (sleepDisabled ? "1" : "0").write(to: stateFile, atomically: true, encoding: .utf8)
            try power.write(to: powerFile, atomically: true, encoding: .utf8)
            try (lidClosed ? "Yes" : "No").write(to: lidFile, atomically: true, encoding: .utf8)
            try String(initialFailures).write(to: failCountFile, atomically: true, encoding: .utf8)
            try (sleepNowFail ? "1" : "0").write(to: sleepNowFailFile, atomically: true, encoding: .utf8)
            try "".write(to: logFile, atomically: true, encoding: .utf8)

            let sudoBin = dir.appendingPathComponent("fake-sudo")
            let pmsetBin = dir.appendingPathComponent("fake-pmset")
            let ioregBin = dir.appendingPathComponent("fake-ioreg")

            let sudoScript: String
            if nonExecSudo {
                // Non-exec fork/wait launcher simulating real sudo spawning an independent child process.
                sudoScript = """
                #!/bin/sh
                if [ "$1" = "-n" ]; then shift; fi
                "$@" &
                child=$!
                wait "$child"
                exit $?
                """
            } else {
                sudoScript = """
                #!/bin/sh
                if [ "$1" = "-n" ]; then shift; fi
                exec "$@"
                """
            }

            let pmsetScript = """
            #!/bin/sh
            STATE="\(stateFile.path)"
            POWER="\(powerFile.path)"
            FAILS="\(failCountFile.path)"
            SLEEPFAIL="\(sleepNowFailFile.path)"
            PAUSE_EN="\(pauseEnableFile.path)"
            EN_STARTED="\(enableStartedFile.path)"
            HANG_BATT="\(hangBattFile.path)"
            LOG="\(logFile.path)"

            if [ "$1" = "-g" ] && [ "$2" = "batt" ]; then
              if [ -f "$HANG_BATT" ]; then
                /bin/sleep 30
              fi
              p=$(cat "$POWER")
              echo "Now drawing from '$p'"
              exit 0
            fi
            if [ "$1" = "-g" ]; then
              s=$(cat "$STATE")
              echo " SleepDisabled\t\t$s"
              exit 0
            fi
            if [ "$1" = "-a" ] && [ "$2" = "disablesleep" ]; then
              if [ "$3" = "1" ] && [ -f "$PAUSE_EN" ]; then
                echo "started" > "$EN_STARTED"
                while [ -f "$PAUSE_EN" ]; do
                  /bin/sleep 0.05
                done
              fi
              echo "pmset disablesleep $3" >> "$LOG"
              if [ "$3" = "0" ]; then
                rem=$(cat "$FAILS")
                if [ "$rem" -gt 0 ]; then
                  echo $((rem - 1)) > "$FAILS"
                  echo "simulated failure" >&2
                  exit 1
                fi
              fi
              echo "$3" > "$STATE"
              exit 0
            fi
            if [ "$1" = "sleepnow" ]; then
              echo "pmset sleepnow" >> "$LOG"
              sf=$(cat "$SLEEPFAIL")
              if [ "$sf" = "1" ]; then
                exit 2
              fi
              exit 0
            fi
            exit 0
            """

            let ioregScript = """
            #!/bin/sh
            STATE="\(stateFile.path)"
            LID="\(lidFile.path)"
            s=$(cat "$STATE")
            l=$(cat "$LID")
            if [ "$s" = "1" ]; then
              echo '  "SleepDisabled" = Yes'
            else
              echo '  "SleepDisabled" = No'
            fi
            echo "  \\"AppleClamshellState\\" = $l"
            """

            for (url, body) in [(sudoBin, sudoScript), (pmsetBin, pmsetScript), (ioregBin, ioregScript)] {
                try body.write(to: url, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }

            let config = LidSleepWatchdogConfig(
                sudoPath: sudoBin.path,
                pmsetPath: pmsetBin.path,
                ioregPath: ioregBin.path,
                lockDirPath: lockDir.path,
                launchViaLaunchctl: launchViaLaunchctl,
                checkIntervalCentiseconds: checkCs,
                leaseSeconds: leaseSeconds,
                retryIntervalSeconds: retryInterval,
                maxRetryIntervalSeconds: maxRetryInterval,
                commandTimeoutSeconds: commandTimeout,
                probeTimeoutSeconds: probeTimeout,
                sleepTimeoutSeconds: 1.5,
                lockWaitSeconds: 0.3,
                readyTimeoutSeconds: 2.0
            )
            return FakeCLISandbox(
                dir: dir,
                lockDir: lockDir,
                stateFile: stateFile,
                powerFile: powerFile,
                lidFile: lidFile,
                failCountFile: failCountFile,
                sleepNowFailFile: sleepNowFailFile,
                pauseEnableFile: pauseEnableFile,
                enableStartedFile: enableStartedFile,
                hangBattFile: hangBattFile,
                logFile: logFile,
                config: config
            )
        }

        func readState() -> String {
            (try? String(contentsOf: self.stateFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }

        func readLog() -> [String] {
            let text = (try? String(contentsOf: self.logFile, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").map(String.init)
        }

        func setPower(_ value: String) throws {
            try value.write(to: self.powerFile, atomically: true, encoding: .utf8)
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: self.dir)
        }
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return condition()
    }

    // Blocker 1 regression: paused write-1 + parent crash/EOF MUST serialize cleanly (never [0, 1] leaving 1).
    func testRealDaemonSerializesPausedEnableAndParentEOFNoOutOfOrderWrite() throws {
        let sandbox = try FakeCLISandbox.create(sleepDisabled: false, power: "AC Power", lidClosed: false, commandTimeout: 2.0)
        defer { sandbox.cleanup() }
        try "1".write(to: sandbox.pauseEnableFile, atomically: true, encoding: .utf8)

        var backend: SystemLidSleepBackend? = SystemLidSleepBackend(config: sandbox.config)
        self.assertSuccess(backend!.startWriterDaemon())

        // Trigger ENABLE on background thread so it blocks on the pause latch inside fake-pmset.
        let enableDone = expectation(description: "enable returned")
        DispatchQueue.global(qos: .userInitiated).async { [weak backend] in
            _ = backend?.daemonEnable(hasExternalDisplay: false)
            enableDone.fulfill()
        }

        XCTAssertTrue(self.waitUntil(timeout: 2.0) {
            FileManager.default.fileExists(atPath: sandbox.enableStartedFile.path)
        }, "Expected fake-pmset disablesleep 1 to start")

        // Release latch so write 1 commits, then drop parent (EOF) -> single writer MUST write 0 AFTER 1.
        try FileManager.default.removeItem(at: sandbox.pauseEnableFile)
        wait(for: [enableDone], timeout: 3.0)

        // Simulate abrupt parent crash (deinit closes stdin pipe -> EOF without STOP).
        backend = nil

        XCTAssertTrue(self.waitUntil(timeout: 3.0) {
            sandbox.readState() == "0" && sandbox.readLog() == ["pmset disablesleep 1", "pmset disablesleep 0"]
        }, "Expected strict [1, 0] serialized writes and final state 0; state=\(sandbox.readState()) log=\(sandbox.readLog())")
    }

    // Blocker 1 regression: timed-out write-1 is killed & reaped before restore runs -> never late-commits 1.
    func testRealDaemonReapsTimedOutWrite1BeforeRestore() throws {
        let sandbox = try FakeCLISandbox.create(sleepDisabled: false, power: "AC Power", commandTimeout: 0.3)
        defer { sandbox.cleanup() }
        try "1".write(to: sandbox.pauseEnableFile, atomically: true, encoding: .utf8)

        let backend = SystemLidSleepBackend(config: sandbox.config)
        self.assertSuccess(backend.startWriterDaemon())

        let res = backend.daemonEnable(hasExternalDisplay: false)
        if case .success = res {
            XCTFail("Expected enable to fail on timeout")
        }

        // Release latch AFTER timeout: if child wasn't killed & reaped, it would now write 1!
        try FileManager.default.removeItem(at: sandbox.pauseEnableFile)
        Thread.sleep(forTimeInterval: 0.3)

        XCTAssertEqual(sandbox.readState(), "0")
        XCTAssertFalse(sandbox.readLog().contains("pmset disablesleep 1"))
        backend.stopWriterDaemonGracefully()
    }

    // Blocker 1 regression: cross-session mutex rejects concurrent second writer.
    func testRealDaemonCrossSessionMutexPreventsDualWriters() throws {
        let sandbox = try FakeCLISandbox.create(sleepDisabled: false, power: "AC Power")
        defer { sandbox.cleanup() }

        let first = SystemLidSleepBackend(config: sandbox.config)
        let second = SystemLidSleepBackend(config: sandbox.config)
        defer { first.stopWriterDaemonGracefully() }

        self.assertSuccess(first.startWriterDaemon())
        let secondRes = second.startWriterDaemon()
        self.assertFailure(secondRes, expected: .watchdogFailed)
        XCTAssertFalse(second.isWriterDaemonRunning())
    }

    // Blocker 2 regression: 31 consecutive restore failures must NOT exit 1; recovers on 32nd attempt.
    func testRealDaemonNeverGivesUpAfter30FailuresAndRecoversOn32ndAttempt() throws {
        let sandbox = try FakeCLISandbox.create(
            sleepDisabled: false,
            power: "AC Power",
            lidClosed: false,
            initialFailures: 31,
            leaseSeconds: 0.25,
            checkCs: 5,
            retryInterval: 0.02,
            maxRetryInterval: 0.03
        )
        defer { sandbox.cleanup() }

        let backend = SystemLidSleepBackend(config: sandbox.config)
        self.assertSuccess(backend.startWriterDaemon())
        self.assertSuccess(backend.daemonEnable(hasExternalDisplay: false))
        XCTAssertEqual(sandbox.readState(), "1")

        // Let lease expire (frozen parent) -> daemon retries past 30 failures and succeeds on attempt 32.
        XCTAssertTrue(self.waitUntil(timeout: 8.0) {
            sandbox.readState() == "0"
        }, "Expected daemon to persist past 30 failures and restore on 32nd; state=\(sandbox.readState()) attempts=\(sandbox.readLog().filter { $0 == "pmset disablesleep 0" }.count)")

        let restoreAttempts = sandbox.readLog().filter { $0 == "pmset disablesleep 0" }.count
        XCTAssertEqual(restoreAttempts, 32)
        backend.stopWriterDaemonGracefully()
    }

    // Blocker 2 regression: hung pmset -g batt is bounded-killed so daemon still processes EOF and restores 0.
    func testRealDaemonBoundedPowerProbeStillHandlesEOFWhenBattCommandHangs() throws {
        let sandbox = try FakeCLISandbox.create(
            sleepDisabled: false,
            power: "AC Power",
            leaseSeconds: 5.0,
            checkCs: 10,
            probeTimeout: 0.8
        )
        defer { sandbox.cleanup() }

        var backend: SystemLidSleepBackend? = SystemLidSleepBackend(config: sandbox.config)
        self.assertSuccess(backend!.startWriterDaemon())
        self.assertSuccess(backend!.daemonEnable(hasExternalDisplay: false))
        XCTAssertEqual(sandbox.readState(), "1")

        // Hang pmset -g batt (30s sleep), then crash parent (EOF).
        try "1".write(to: sandbox.hangBattFile, atomically: true, encoding: .utf8)
        backend = nil

        XCTAssertTrue(self.waitUntil(timeout: 5.0) {
            sandbox.readState() == "0"
        }, "Expected bounded probe timeout to unblock EOF restore; state=\(sandbox.readState()) log=\(sandbox.readLog())")
    }

    // Finding 4 regression: unknown power restores disablesleep=0 fail-safe, but NEVER forces sleepnow.
    func testRealDaemonUnknownPowerRestoresDisablesleep0WithoutForcingSleepNow() throws {
        let sandbox = try FakeCLISandbox.create(
            sleepDisabled: false,
            power: "AC Power",
            lidClosed: true,
            leaseSeconds: 5.0,
            checkCs: 10
        )
        defer { sandbox.cleanup() }

        let backend = SystemLidSleepBackend(config: sandbox.config)
        defer { backend.stopWriterDaemonGracefully() }
        self.assertSuccess(backend.startWriterDaemon())
        self.assertSuccess(backend.daemonEnable(hasExternalDisplay: false))
        XCTAssertEqual(sandbox.readState(), "1")

        // Switch power output to unknown source (neither AC Power nor Battery Power).
        try sandbox.setPower("Unknown Source")

        XCTAssertTrue(self.waitUntil(timeout: 3.0) {
            sandbox.readState() == "0"
        }, "Expected fail-safe disablesleep=0 on repeated unknown power; log=\(sandbox.readLog())")
        XCTAssertFalse(sandbox.readLog().contains("pmset sleepnow"), "Unknown power must NEVER trigger sleepnow")
    }

    // Finding 4 regression: explicit Battery Power triggers sleepnow ONCE (deduplicated) and surfaces sleepnow errors.
    func testRealDaemonExplicitBatterySleepNowDeduplicatedAndErrorSurfaced() throws {
        // Part A: deduplication on explicit battery + lid closed
        let sandboxA = try FakeCLISandbox.create(sleepDisabled: false, power: "AC Power", lidClosed: true, leaseSeconds: 5.0, checkCs: 100)
        defer { sandboxA.cleanup() }

        let backendA = SystemLidSleepBackend(config: sandboxA.config)
        self.assertSuccess(backendA.startWriterDaemon())
        self.assertSuccess(backendA.daemonEnable(hasExternalDisplay: false))

        try sandboxA.setPower("Battery Power")
        self.assertSuccess(backendA.daemonDisable(triggerSleepIfLidClosed: true, hasExternalDisplay: false))
        // Second DISABLE call must NOT fire a duplicate sleepnow.
        self.assertSuccess(backendA.daemonDisable(triggerSleepIfLidClosed: true, hasExternalDisplay: false))
        backendA.stopWriterDaemonGracefully()

        XCTAssertEqual(sandboxA.readState(), "0")
        XCTAssertEqual(sandboxA.readLog().filter { $0 == "pmset sleepnow" }.count, 1)

        // Part B: sleepnow failure exit code surfaced through IPC
        let sandboxB = try FakeCLISandbox.create(sleepDisabled: false, power: "AC Power", lidClosed: true, sleepNowFail: true, leaseSeconds: 5.0, checkCs: 100)
        defer { sandboxB.cleanup() }

        let backendB = SystemLidSleepBackend(config: sandboxB.config)
        self.assertSuccess(backendB.startWriterDaemon())
        self.assertSuccess(backendB.daemonEnable(hasExternalDisplay: false))

        try sandboxB.setPower("Battery Power")
        let disableRes = backendB.daemonDisable(triggerSleepIfLidClosed: true, hasExternalDisplay: false)
        self.assertFailure(disableRes, expected: .sleepNowFailed(2))
        XCTAssertEqual(sandboxB.readState(), "0")
        backendB.stopWriterDaemonGracefully()
    }

    // MARK: - Round 2 Reviewer Regressions (H1, H2, M1, M3, PID reuse)

    // H1 regression: SIGTERM arriving during in-flight write-1 MUST NOT exit 0 early and leave state=1 with no lock.
    func testRealDaemonSigtermDuringPausedEnableReapsWrite1AndRestores0() throws {
        let sandbox = try FakeCLISandbox.create(
            sleepDisabled: false,
            power: "AC Power",
            lidClosed: false,
            commandTimeout: 5.0
        )
        defer { sandbox.cleanup() }
        try "1".write(to: sandbox.pauseEnableFile, atomically: true, encoding: .utf8)

        let backend = SystemLidSleepBackend(config: sandbox.config)
        self.assertSuccess(backend.startWriterDaemon())
        guard let daemonPID = backend.daemonProcessIdentifier else {
            return XCTFail("Missing daemon PID")
        }

        let enableDone = expectation(description: "enable finished after SIGTERM")
        DispatchQueue.global(qos: .userInitiated).async {
            _ = backend.daemonEnable(hasExternalDisplay: false)
            enableDone.fulfill()
        }

        XCTAssertTrue(self.waitUntil(timeout: 2.0) {
            FileManager.default.fileExists(atPath: sandbox.enableStartedFile.path)
        }, "Expected fake-pmset disablesleep 1 to be paused in flight")

        // Send SIGTERM directly to the daemon while write-1 is paused in flight.
        XCTAssertEqual(kill(daemonPID, SIGTERM), 0)

        wait(for: [enableDone], timeout: 5.0)

        // Release latch AFTER daemon exits: if write-1 was not reaped, it would commit 1 now!
        XCTAssertTrue(self.waitUntil(timeout: 4.0) {
            kill(daemonPID, 0) != 0 && !FileManager.default.fileExists(atPath: sandbox.lockDir.path)
        }, "Expected daemon to restore and exit cleanly releasing lock")

        try? FileManager.default.removeItem(at: sandbox.pauseEnableFile)
        Thread.sleep(forTimeInterval: 0.25)

        XCTAssertEqual(sandbox.readState(), "0", "Late write-1 must NOT leave SleepDisabled=1 after SIGTERM")
    }

    // H2 regression: undocking while lid closed when external display tears down after power disconnect.
    func testUndockGraceWindowTriggersDelayedSleepWhenExternalDisplayDetachesAfterUnplug() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        backend.externalDisplay = true
        let controller = self.makeController(
            backend: backend,
            undockGraceInterval: 0.04,
            undockGraceMaxChecks: 10
        )
        controller.syncWithPowerState()
        XCTAssertTrue(controller.isEnabled)

        // Unplug dock while lid closed: power drops first, external display still reported briefly.
        backend.lidClosed = true
        backend.externalPower = false
        backend.externalDisplay = true
        controller.syncWithPowerState()

        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(backend.systemSleepDisabled, false)
        XCTAssertEqual(backend.sleepNowCount, 0)

        // 80ms later display teardown completes -> grace window triggers delayed sleepNow once.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
            backend.externalDisplay = false
        }

        XCTAssertTrue(self.waitUntil(timeout: 2.0) {
            backend.delayedSleepNowCount == 1
        }, "Expected post-undock grace window to trigger sleepNow once display detached")
        XCTAssertEqual(backend.sleepNowCount, 1)
    }

    // M1 regression: async workQueue does not block caller thread during slow IPC.
    func testAsyncWorkQueueDoesNotBlockCallerThread() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        backend.enableDelaySeconds = 0.25
        let controller = self.makeController(backend: backend, synchronousExecution: false)

        let start = Date()
        controller.syncWithPowerState()
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, 0.08, "Caller thread should return immediately instead of blocking on IPC")

        controller.flushWorkQueue()
        XCTAssertTrue(controller.isEnabled)
        XCTAssertEqual(backend.enableCalls, 1)
    }

    // M3 regression: authorizationRequired latches so 4s periodic sync does not spam sudo retries.
    func testAuthorizationRequiredLatchesUntilUserActionOrReplug() {
        let backend = FakeLidSleepBackend()
        backend.externalPower = true
        backend.nextEnableResults = [.failure(.authorizationRequired)]
        let controller = self.makeController(backend: backend)

        // First sync hits authorizationRequired and latches.
        controller.syncWithPowerState()
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.lastError, .authorizationRequired)
        XCTAssertEqual(backend.enableCalls, 1)

        // Subsequent periodic syncs MUST NOT keep spawning daemon/sudo.
        controller.syncWithPowerState()
        controller.syncWithPowerState()
        controller.syncWithPowerState()
        XCTAssertEqual(backend.enableCalls, 1)
        XCTAssertEqual(backend.daemonStartCount, 1)
        XCTAssertEqual(controller.lastError, .authorizationRequired)

        // Explicit userToggle clears the latch and succeeds once authorized.
        controller.userToggle()
        XCTAssertTrue(controller.isEnabled)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(backend.enableCalls, 2)
    }

    // Low regression: stale lock with reused PID (different start token) is detected and reclaimed.
    func testRealDaemonClearsStaleLockWhenPIDReusedWithDifferentToken() throws {
        let sandbox = try FakeCLISandbox.create(sleepDisabled: false, power: "AC Power")
        defer { sandbox.cleanup() }

        // Pre-create a stale lock referencing our own live PID but with a mismatched start token.
        try FileManager.default.createDirectory(at: sandbox.lockDir, withIntermediateDirectories: true)
        try String(getpid()).write(to: sandbox.lockDir.appendingPathComponent("pid"), atomically: true, encoding: .utf8)
        try "Thu Jan 1 00:00:00 1970".write(to: sandbox.lockDir.appendingPathComponent("token"), atomically: true, encoding: .utf8)

        let backend = SystemLidSleepBackend(config: sandbox.config)
        defer { backend.stopWriterDaemonGracefully() }
        self.assertSuccess(backend.startWriterDaemon())
        XCTAssertTrue(backend.isWriterDaemonRunning())
    }

    // Real macOS launchctl detached daemon test: verifies FIFO handshake, ENABLE, and EOF restore.
    func testRealLaunchdDetachedDaemonSurvivesEOFAndRestores0() throws {
        let sandbox = try FakeCLISandbox.create(
            sleepDisabled: false,
            power: "AC Power",
            lidClosed: false,
            launchViaLaunchctl: true
        )
        defer { sandbox.cleanup() }

        var backend: SystemLidSleepBackend? = SystemLidSleepBackend(config: sandbox.config)
        self.assertSuccess(backend!.startWriterDaemon())
        XCTAssertTrue(backend!.isWriterDaemonRunning())
        self.assertSuccess(backend!.daemonEnable(hasExternalDisplay: false))
        XCTAssertEqual(sandbox.readState(), "1")

        // Drop backend without STOP -> closes cmd.fifo -> detached launchd daemon observes EOF and restores 0.
        backend = nil

        XCTAssertTrue(self.waitUntil(timeout: 4.0) {
            sandbox.readState() == "0" && !FileManager.default.fileExists(atPath: sandbox.lockDir.path)
        }, "Expected launchd-detached daemon to restore 0 and release lock; state=\(sandbox.readState()) log=\(sandbox.readLog())")
    }

    // Reviewer final H1 counterexample #1: non-exec fork/wait launcher + independent pmset child under SIGTERM.
    func testRealDaemonNonExecLauncherSigtermDuringPausedEnableReapsEntireProcessGroup() throws {
        let sandbox = try FakeCLISandbox.create(
            sleepDisabled: false,
            power: "AC Power",
            lidClosed: false,
            commandTimeout: 5.0,
            nonExecSudo: true
        )
        defer { sandbox.cleanup() }
        try "1".write(to: sandbox.pauseEnableFile, atomically: true, encoding: .utf8)

        let backend = SystemLidSleepBackend(config: sandbox.config)
        self.assertSuccess(backend.startWriterDaemon())
        guard let daemonPID = backend.daemonProcessIdentifier else {
            return XCTFail("Missing daemon PID")
        }

        let enableDone = expectation(description: "non-exec enable finished after SIGTERM")
        DispatchQueue.global(qos: .userInitiated).async {
            _ = backend.daemonEnable(hasExternalDisplay: false)
            enableDone.fulfill()
        }

        XCTAssertTrue(self.waitUntil(timeout: 2.0) {
            FileManager.default.fileExists(atPath: sandbox.enableStartedFile.path)
        }, "Expected independent pmset child under non-exec launcher to start and pause")

        XCTAssertEqual(kill(daemonPID, SIGTERM), 0)
        wait(for: [enableDone], timeout: 5.0)

        XCTAssertTrue(self.waitUntil(timeout: 4.0) {
            kill(daemonPID, 0) != 0 && !FileManager.default.fileExists(atPath: sandbox.lockDir.path)
        }, "Expected daemon to reap entire process group, restore 0, exit, and delete lock")

        // Release latch AFTER daemon exited and lock was removed: orphan pmset MUST be dead (never writes 1).
        try? FileManager.default.removeItem(at: sandbox.pauseEnableFile)
        Thread.sleep(forTimeInterval: 0.35)

        XCTAssertEqual(sandbox.readState(), "0", "Orphan descendant under non-exec launcher must NOT commit late write-1; log=\(sandbox.readLog())")
        XCTAssertFalse(sandbox.readLog().contains("pmset disablesleep 1"))
    }

    // Reviewer final H1 counterexample #2: non-exec fork/wait launcher + independent pmset child under ENABLE timeout.
    func testRealDaemonNonExecLauncherTimeoutDuringPausedEnableReapsEntireProcessGroup() throws {
        let sandbox = try FakeCLISandbox.create(
            sleepDisabled: false,
            power: "AC Power",
            lidClosed: false,
            commandTimeout: 0.35,
            nonExecSudo: true
        )
        defer { sandbox.cleanup() }
        try "1".write(to: sandbox.pauseEnableFile, atomically: true, encoding: .utf8)

        let backend = SystemLidSleepBackend(config: sandbox.config)
        self.assertSuccess(backend.startWriterDaemon())

        let res = backend.daemonEnable(hasExternalDisplay: false)
        if case .success = res {
            XCTFail("Expected non-exec ENABLE to fail on timeout")
        }

        backend.stopWriterDaemonGracefully()
        XCTAssertTrue(self.waitUntil(timeout: 3.0) {
            !FileManager.default.fileExists(atPath: sandbox.lockDir.path)
        }, "Expected daemon to stop cleanly and delete lock")

        // Release latch AFTER daemon exited and lock was removed: orphan pmset MUST be dead (never writes 1).
        try? FileManager.default.removeItem(at: sandbox.pauseEnableFile)
        Thread.sleep(forTimeInterval: 0.35)

        XCTAssertEqual(sandbox.readState(), "0", "Orphan descendant under non-exec launcher must NOT commit late write-1 after timeout; log=\(sandbox.readLog())")
        XCTAssertFalse(sandbox.readLog().contains("pmset disablesleep 1"))
    }
}
