//
//  PowerFlowPortal.swift
//  Stats
//

import Cocoa
import Darwin
import Kit
import IOKit.ps
import IOKit.pwr_mgt

// MARK: - model

internal struct PowerFlowModel {
    var hasBattery: Bool = false
    var level: Double = 0            // 0...1
    var isCharging: Bool = false
    var externalConnected: Bool = false
    var isCharged: Bool = false
    var optimizedCharging: Bool = false
    var batteryWatts: Double = 0     // signed: >0 flows into the battery
    var acRatedWatts: Int = 0
    var timeToEmpty: Int = 0         // minutes
    var timeToFull: Int = 0          // minutes
    var health: Int? = nil

    var systemTotal: Double? = nil   // PSTR
    var dcIn: Double? = nil          // PDTR
    var adapterIn: Double? = nil     // live charger DC input (PowerTelemetryData.SystemPowerIn)
    var adapterLoss: Double? = nil   // charger conversion loss (PowerTelemetryData.AdapterEfficiencyLoss)
    var cpu: Double? = nil
    var gpu: Double? = nil
    var display: Double? = nil       // PBLR (backlight)

    // derived, all in watts and non-negative
    var charge: Double { max(self.batteryWatts, 0) }
    var discharge: Double { max(-self.batteryWatts, 0) }
    var system: Double {
        if let v = self.systemTotal, v > 0.1 { return v }
        // PSTR unavailable: reconstruct from what the battery/adapter deliver
        let adapter = max(self.adapterInput ?? 0, 0)
        return max(adapter - self.charge, 0) + self.discharge
    }
    var others: Double {
        max(self.system - (self.cpu ?? 0) - (self.gpu ?? 0) - (self.display ?? 0), 0)
    }
    // what the charger delivers right now: macOS 27 power telemetry first,
    // then the PDTR SMC rail (dead on some Apple Silicon machines)
    var adapterInput: Double? {
        if let v = self.adapterIn, v > 0.1 { return v }
        if let dc = self.dcIn, dc > 0.1 { return dc }
        return nil
    }
    // what the charger draws from the wall: DC input plus its own conversion loss
    var wallInput: Double? {
        guard let v = self.adapterIn, v > 0.1 else { return nil }
        return v + max(self.adapterLoss ?? 0, 0)
    }
}

// MARK: - lid sleep prevention

internal enum LidSleepError: Error, Equatable {
    case authorizationRequired
    case commandFailed(Int32)
    case assertionFailed(IOReturn)
    case watchdogFailed
    case verificationFailed
    case sleepNowFailed(Int32)
    case externalPowerRequired
    case externallyControlled
}

internal protocol LidSleepBackend: AnyObject {
    func externalPowerIsConnected() -> Bool
    func isLidClosed() -> Bool
    func hasExternalDisplay() -> Bool
    /// Tri-state kernel read: true (SleepDisabled=1), false (SleepDisabled=0), nil (unreadable).
    func readSystemSleepDisabled() -> Bool?
    /// Starts the single-writer lease daemon (with cross-session lock & READY handshake).
    func startWriterDaemon() -> Result<Void, LidSleepError>
    /// Asks the single-writer daemon to enable SleepDisabled=1, verify read-back, and arm its lease.
    func daemonEnable(hasExternalDisplay: Bool) -> Result<Void, LidSleepError>
    /// Asks the single-writer daemon to adopt an existing Stats-owned SleepDisabled=1 session.
    func daemonAdopt(hasExternalDisplay: Bool) -> Result<Void, LidSleepError>
    /// Renews the lease and updates external display state.
    func daemonHeartbeat(hasExternalDisplay: Bool) -> Result<Void, LidSleepError>
    /// Asks the single-writer daemon to restore SleepDisabled=0, verify read-back, and
    /// (only when triggerSleepIfLidClosed is true AND power is explicitly Battery Power,
    /// lid is closed, and no external display is attached) trigger pmset sleepnow once.
    func daemonDisable(triggerSleepIfLidClosed: Bool, hasExternalDisplay: Bool) -> Result<Void, LidSleepError>
    /// Triggers immediate clamshell sleep once (used by post-undock grace window after SleepDisabled=0 is confirmed).
    func triggerClamshellSleepNow() -> Result<Void, LidSleepError>
    /// Requests clean exit of the single-writer daemon. Succeeds only when disarmed.
    func stopWriterDaemonGracefully()
    func isWriterDaemonRunning() -> Bool
    func createPreventSystemSleepAssertion(reason: String) -> Result<IOPMAssertionID, LidSleepError>
    func releaseAssertion(_ assertionID: IOPMAssertionID) -> IOReturn
}

internal struct LidSleepWatchdogConfig {
    var sudoPath: String = "/usr/bin/sudo"
    var pmsetPath: String = "/usr/bin/pmset"
    var ioregPath: String = "/usr/sbin/ioreg"
    var lockDirPath: String? = nil
    var launchViaLaunchctl: Bool = true
    var checkIntervalCentiseconds: Int = 200
    var leaseSeconds: Double = 15
    var retryIntervalSeconds: Double = 1
    var maxRetryIntervalSeconds: Double = 10
    var commandTimeoutSeconds: Double = 3
    var probeTimeoutSeconds: Double = 2
    var sleepTimeoutSeconds: Double = 5
    var lockWaitSeconds: Double = 1.5
    var readyTimeoutSeconds: Double = 3
}

/// Thread-safe line reader for synchronous request/response IPC over a pipe.
/// Owns the underlying FileHandle for the lifetime of the reader thread to avoid close-vs-read races.
private final class PipeLineReader {
    private let fileHandle: FileHandle
    private let fd: Int32
    private let condition = NSCondition()
    private var lines: [String] = []
    private var closed = false
    private var started = false

    init(fileHandle: FileHandle) {
        self.fileHandle = fileHandle
        self.fd = fileHandle.fileDescriptor
    }

    func start() {
        self.condition.lock()
        guard !self.started else {
            self.condition.unlock()
            return
        }
        self.started = true
        self.condition.unlock()

        DispatchQueue.global(qos: .userInitiated).async {
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = Darwin.read(self.fd, &chunk, chunk.count)
                if n > 0 {
                    buffer.append(contentsOf: chunk[0..<n])
                    while let nlIndex = buffer.firstIndex(of: 0x0A) {
                        let lineData = buffer[..<nlIndex]
                        buffer.removeSubrange(...nlIndex)
                        let line = String(data: lineData, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        self.condition.lock()
                        self.lines.append(line)
                        self.condition.broadcast()
                        self.condition.unlock()
                    }
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    if !buffer.isEmpty {
                        let line = String(data: buffer, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        buffer.removeAll()
                        self.condition.lock()
                        self.lines.append(line)
                        self.condition.unlock()
                    }
                    self.condition.lock()
                    self.closed = true
                    self.condition.broadcast()
                    self.condition.unlock()
                    try? self.fileHandle.close()
                    break
                }
            }
        }
    }

    func readLine(timeout: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        self.condition.lock()
        defer { self.condition.unlock() }
        while self.lines.isEmpty && !self.closed {
            if !self.condition.wait(until: deadline) {
                return nil
            }
        }
        if !self.lines.isEmpty {
            return self.lines.removeFirst()
        }
        return nil
    }
}

/// Real macOS backend for true clamshell sleep prevention.
///
/// All writes to `pmset -a disablesleep 1/0` and `pmset sleepnow` are serialized
/// through a single-writer lease daemon protected by a cross-session lock.
/// External commands inside the daemon run with bounded timeouts and forced
/// termination/reaping so a hung command can never block recovery or leave an
/// out-of-order write behind. Once armed, the daemon never gives up on restoring
/// `SleepDisabled = 0`, using bounded exponential backoff until kernel read-back
/// explicitly confirms `No`/`0`.
internal final class SystemLidSleepBackend: LidSleepBackend {
    private let config: LidSleepWatchdogConfig
    private let ipcLock = NSLock()
    private var daemonProcess: Process?
    private var daemonPID: pid_t?
    private var daemonJobLabel: String?
    private var daemonStdin: FileHandle?
    private var daemonReader: PipeLineReader?
    private var nextSeq: UInt64 = 1

    init(config: LidSleepWatchdogConfig = LidSleepWatchdogConfig()) {
        self.config = config
    }

    internal var daemonProcessIdentifier: pid_t? {
        self.ipcLock.lock()
        defer { self.ipcLock.unlock() }
        if let pid = self.daemonPID, kill(pid, 0) == 0 {
            return pid
        }
        if let process = self.daemonProcess, process.isRunning {
            return process.processIdentifier
        }
        return nil
    }

    internal static func isACPower(providingType: String?, sourceDescriptions: [[String: Any]]) -> Bool {
        if let providingType {
            return providingType == (kIOPSACPowerValue as String)
        }
        for description in sourceDescriptions {
            if let state = description[kIOPSPowerSourceStateKey] as? String,
               state == (kIOPSACPowerValue as String) {
                return true
            }
        }
        return false
    }

    static func hasInternalBattery() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return false
        }
        return sources.contains { source in
            let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any]
            return description?[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
        }
    }

    func externalPowerIsConnected() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return false
        }
        let providingType = IOPSGetProvidingPowerSourceType(snapshot)?.takeRetainedValue() as? String
        let sources = (IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef]) ?? []
        var descriptions: [[String: Any]] = []
        descriptions.reserveCapacity(sources.count)
        for source in sources {
            if let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] {
                descriptions.append(description)
            }
        }
        return Self.isACPower(providingType: providingType, sourceDescriptions: descriptions)
    }

    func isLidClosed() -> Bool {
        self.readRootDomainBool(key: "AppleClamshellState") ?? false
    }

    /// Thread-safe CoreGraphics display check (safe to call from background workQueue).
    func hasExternalDisplay() -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return false
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else {
            return false
        }
        return displays.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
    }

    func readSystemSleepDisabled() -> Bool? {
        self.readRootDomainBool(key: "SleepDisabled")
    }

    func triggerClamshellSleepNow() -> Result<Void, LidSleepError> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: self.config.pmsetPath)
        process.arguments = ["sleepnow"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }

        do {
            try process.run()
        } catch {
            Kit.error("Failed to trigger delayed clamshell sleep: \(error)")
            return .failure(.sleepNowFailed(-1))
        }

        if done.wait(timeout: .now() + self.config.sleepTimeoutSeconds) == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 1)
            return .failure(.sleepNowFailed(-1))
        }

        if process.terminationStatus == 0 {
            return .success(())
        }
        return .failure(.sleepNowFailed(process.terminationStatus))
    }

    func createPreventSystemSleepAssertion(reason: String) -> Result<IOPMAssertionID, LidSleepError> {
        var newAssertionID: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &newAssertionID
        )
        guard result == kIOReturnSuccess else {
            return .failure(.assertionFailed(result))
        }
        return .success(newAssertionID)
    }

    func releaseAssertion(_ assertionID: IOPMAssertionID) -> IOReturn {
        IOPMAssertionRelease(assertionID)
    }

    private func isDaemonAliveLocked() -> Bool {
        if let process = self.daemonProcess {
            return process.isRunning && self.daemonStdin != nil && self.daemonReader != nil
        }
        if let pid = self.daemonPID {
            return kill(pid, 0) == 0 && self.daemonStdin != nil && self.daemonReader != nil
        }
        return false
    }

    func isWriterDaemonRunning() -> Bool {
        self.ipcLock.lock()
        defer { self.ipcLock.unlock() }
        return self.isDaemonAliveLocked()
    }

    func startWriterDaemon() -> Result<Void, LidSleepError> {
        self.ipcLock.lock()
        defer { self.ipcLock.unlock() }

        if self.isDaemonAliveLocked() {
            return .success(())
        }
        self.clearDeadDaemonHandlesLocked()

        if self.config.launchViaLaunchctl {
            return self.startWriterDaemonViaLaunchctlLocked()
        }
        return self.startWriterDaemonDirectLocked()
    }

    private func buildDaemonEnvironment(extra: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["STATS_SUDO_BIN"] = self.config.sudoPath
        env["STATS_PMSET_BIN"] = self.config.pmsetPath
        env["STATS_IOREG_BIN"] = self.config.ioregPath
        if let lockDirPath = self.config.lockDirPath {
            env["STATS_WATCHDOG_LOCK_DIR"] = lockDirPath
        }
        env["STATS_WATCHDOG_CHECK_CS"] = String(max(1, self.config.checkIntervalCentiseconds))
        env["STATS_WATCHDOG_LEASE_SECONDS"] = String(self.config.leaseSeconds)
        env["STATS_WATCHDOG_RETRY_INTERVAL"] = String(self.config.retryIntervalSeconds)
        env["STATS_WATCHDOG_MAX_RETRY_INTERVAL"] = String(max(self.config.retryIntervalSeconds, self.config.maxRetryIntervalSeconds))
        env["STATS_WATCHDOG_CMD_TIMEOUT"] = String(self.config.commandTimeoutSeconds)
        env["STATS_WATCHDOG_PROBE_TIMEOUT"] = String(self.config.probeTimeoutSeconds)
        env["STATS_WATCHDOG_SLEEP_TIMEOUT"] = String(self.config.sleepTimeoutSeconds)
        env["STATS_WATCHDOG_LOCK_WAIT"] = String(self.config.lockWaitSeconds)
        env["STATS_PARENT_PID"] = String(getpid())
        for (k, v) in extra {
            env[k] = v
        }
        return env
    }

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    /// Launches the single-writer daemon in an independent launchd job via `launchctl submit`
    /// so macOS RunningBoard / launchd does NOT cascade-SIGKILL it if Stats crashes or is `kill -9`'d.
    private func startWriterDaemonViaLaunchctlLocked() -> Result<Void, LidSleepError> {
        Self.pruneExitedGuardJobs()

        let ipcDir = URL(fileURLWithPath: "/tmp/stats-lid-sleep-ipc.\(UUID().uuidString)")
        let cmdFifo = ipcDir.appendingPathComponent("cmd.fifo").path
        let rspFifo = ipcDir.appendingPathComponent("rsp.fifo").path
        let scriptPath = ipcDir.appendingPathComponent("daemon.zsh").path
        let plistPath = ipcDir.appendingPathComponent("job.plist").path
        let jobLabel = "eu.exelban.Stats.lidSleepGuard.\(getpid()).\(UUID().uuidString.prefix(8))"
        let domainTarget = "gui/\(getuid())"

        do {
            try FileManager.default.createDirectory(at: ipcDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            Kit.error("Failed to create lid-sleep IPC directory: \(error)")
            return .failure(.watchdogFailed)
        }

        guard mkfifo(cmdFifo, 0o600) == 0, mkfifo(rspFifo, 0o600) == 0 else {
            try? FileManager.default.removeItem(at: ipcDir)
            Kit.error("Failed to create lid-sleep IPC FIFOs: errno=\(errno)")
            return .failure(.watchdogFailed)
        }

        let envMap = self.buildDaemonEnvironment(extra: [
            "STATS_IPC_DIR": ipcDir.path,
            "STATS_CMD_FIFO": cmdFifo,
            "STATS_RSP_FIFO": rspFifo
        ])
        let exportedKeys = [
            "STATS_SUDO_BIN",
            "STATS_PMSET_BIN",
            "STATS_IOREG_BIN",
            "STATS_WATCHDOG_LOCK_DIR",
            "STATS_WATCHDOG_CHECK_CS",
            "STATS_WATCHDOG_LEASE_SECONDS",
            "STATS_WATCHDOG_RETRY_INTERVAL",
            "STATS_WATCHDOG_MAX_RETRY_INTERVAL",
            "STATS_WATCHDOG_CMD_TIMEOUT",
            "STATS_WATCHDOG_PROBE_TIMEOUT",
            "STATS_WATCHDOG_SLEEP_TIMEOUT",
            "STATS_WATCHDOG_LOCK_WAIT",
            "STATS_PARENT_PID",
            "STATS_IPC_DIR",
            "STATS_CMD_FIFO",
            "STATS_RSP_FIFO"
        ]
        var scriptLines: [String] = ["#!/bin/zsh -f"]
        for key in exportedKeys {
            if let val = envMap[key] {
                scriptLines.append("export \(key)=\(Self.shellSingleQuote(val))")
            }
        }
        scriptLines.append(Self.watchdogScript)
        let fullScript = scriptLines.joined(separator: "\n") + "\n"

        do {
            try fullScript.write(toFile: scriptPath, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptPath)

            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
              <key>Label</key>
              <string>\(jobLabel)</string>
              <key>ProgramArguments</key>
              <array>
                <string>/bin/zsh</string>
                <string>-f</string>
                <string>\(scriptPath)</string>
              </array>
              <key>RunAtLoad</key>
              <true/>
              <key>KeepAlive</key>
              <false/>
              <key>AbandonProcessGroup</key>
              <true/>
            </dict>
            </plist>
            """
            try plist.write(toFile: plistPath, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plistPath)
        } catch {
            try? FileManager.default.removeItem(at: ipcDir)
            Kit.error("Failed to write lid-sleep daemon script/plist: \(error)")
            return .failure(.watchdogFailed)
        }

        // Start opening rsp.fifo (O_RDONLY) asynchronously before bootstrapping the launchd job.
        let rspOpenSem = DispatchSemaphore(value: 0)
        var rspFd: Int32 = -1
        DispatchQueue.global(qos: .userInitiated).async {
            rspFd = Darwin.open(rspFifo, O_RDONLY)
            rspOpenSem.signal()
        }

        let submit = Process()
        submit.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        submit.arguments = ["bootstrap", domainTarget, plistPath]
        submit.standardInput = FileHandle.nullDevice
        submit.standardOutput = FileHandle.nullDevice
        submit.standardError = FileHandle.nullDevice
        let submitDone = DispatchSemaphore(value: 0)
        submit.terminationHandler = { _ in submitDone.signal() }

        do {
            try submit.run()
        } catch {
            let wake = Darwin.open(rspFifo, O_WRONLY | O_NONBLOCK)
            if wake >= 0 { Darwin.close(wake) }
            _ = rspOpenSem.wait(timeout: .now() + 0.5)
            if rspFd >= 0 { Darwin.close(rspFd) }
            try? FileManager.default.removeItem(at: ipcDir)
            Kit.error("Failed to launchctl submit lid-sleep daemon: \(error)")
            return .failure(.watchdogFailed)
        }

        if submitDone.wait(timeout: .now() + 3) == .timedOut || submit.terminationStatus != 0 {
            if submit.isRunning { submit.terminate() }
            let wake = Darwin.open(rspFifo, O_WRONLY | O_NONBLOCK)
            if wake >= 0 { Darwin.close(wake) }
            _ = rspOpenSem.wait(timeout: .now() + 0.5)
            if rspFd >= 0 { Darwin.close(rspFd) }
            Self.removeLaunchdJob(jobLabel)
            try? FileManager.default.removeItem(at: ipcDir)
            Kit.error("launchctl submit failed for lid-sleep daemon (status=\(submit.terminationStatus))")
            return .failure(.watchdogFailed)
        }

        if rspOpenSem.wait(timeout: .now() + self.config.readyTimeoutSeconds) == .timedOut || rspFd < 0 {
            let wake = Darwin.open(rspFifo, O_WRONLY | O_NONBLOCK)
            if wake >= 0 { Darwin.close(wake) }
            _ = rspOpenSem.wait(timeout: .now() + 0.5)
            if rspFd >= 0 { Darwin.close(rspFd) }
            Self.removeLaunchdJob(jobLabel)
            try? FileManager.default.removeItem(at: ipcDir)
            Kit.error("Timed out opening rsp.fifo for launchd lid-sleep daemon")
            return .failure(.watchdogFailed)
        }

        let reader = PipeLineReader(fileHandle: FileHandle(fileDescriptor: rspFd, closeOnDealloc: true))
        reader.start()

        // Step 1: Wait for daemon to acquire cross-session mutex and reply LOCK_OK.
        let lockLine = reader.readLine(timeout: self.config.readyTimeoutSeconds + self.config.lockWaitSeconds)
        guard lockLine == "LOCK_OK" else {
            Self.removeLaunchdJob(jobLabel)
            Kit.error("launchd lid-sleep daemon did not acquire lock (reply='\(lockLine ?? "nil")')")
            return .failure(.watchdogFailed)
        }

        // Step 2: Pair cmd.fifo (O_WRONLY) with daemon's `exec 3<"$CMD_FIFO"`.
        let cmdOpenSem = DispatchSemaphore(value: 0)
        var cmdFd: Int32 = -1
        DispatchQueue.global(qos: .userInitiated).async {
            cmdFd = Darwin.open(cmdFifo, O_WRONLY)
            cmdOpenSem.signal()
        }

        if cmdOpenSem.wait(timeout: .now() + self.config.readyTimeoutSeconds) == .timedOut || cmdFd < 0 {
            let wake = Darwin.open(cmdFifo, O_RDONLY | O_NONBLOCK)
            if wake >= 0 { Darwin.close(wake) }
            _ = cmdOpenSem.wait(timeout: .now() + 0.5)
            if cmdFd >= 0 { Darwin.close(cmdFd) }
            Self.removeLaunchdJob(jobLabel)
            Kit.error("Timed out opening cmd.fifo for launchd lid-sleep daemon")
            return .failure(.watchdogFailed)
        }

        _ = fcntl(cmdFd, F_SETNOSIGPIPE, 1)
        let cmdHandle = FileHandle(fileDescriptor: cmdFd, closeOnDealloc: true)

        // Step 3: Receive READY <pid>.
        let readyLine = reader.readLine(timeout: self.config.readyTimeoutSeconds)
        guard let readyLine, readyLine.hasPrefix("READY "),
              let parsedPID = pid_t(readyLine.dropFirst("READY ".count)),
              kill(parsedPID, 0) == 0 else {
            try? cmdHandle.write(contentsOf: Data("STOP\n".utf8))
            try? cmdHandle.close()
            Self.removeLaunchdJob(jobLabel)
            Kit.error("launchd lid-sleep daemon failed READY handshake (reply='\(readyLine ?? "nil")')")
            return .failure(.watchdogFailed)
        }

        self.daemonProcess = nil
        self.daemonPID = parsedPID
        self.daemonJobLabel = jobLabel
        self.daemonStdin = cmdHandle
        self.daemonReader = reader
        return .success(())
    }

    private func startWriterDaemonDirectLocked() -> Result<Void, LidSleepError> {
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-c", Self.watchdogScript]
        process.environment = self.buildDaemonEnvironment()
        process.standardInput = stdinPipe.fileHandleForReading
        process.standardOutput = stdoutPipe.fileHandleForWriting
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            try? stdinPipe.fileHandleForReading.close()
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()
            Kit.error("Failed to launch lid-sleep writer daemon: \(error)")
            return .failure(.watchdogFailed)
        }

        // Close child-side ends in parent so EOF behaves deterministically.
        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()

        // Avoid SIGPIPE crashing Stats if the daemon exits before a write.
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        let reader = PipeLineReader(fileHandle: stdoutPipe.fileHandleForReading)
        reader.start()

        let handshakeTimeout = self.config.readyTimeoutSeconds + self.config.lockWaitSeconds
        let lockLine = reader.readLine(timeout: handshakeTimeout)
        let readyLine: String?
        if lockLine == "LOCK_OK" {
            readyLine = reader.readLine(timeout: self.config.readyTimeoutSeconds)
        } else {
            readyLine = lockLine
        }
        guard let readyLine, readyLine.hasPrefix("READY"), process.isRunning else {
            try? stdinPipe.fileHandleForWriting.write(contentsOf: Data("STOP\n".utf8))
            try? stdinPipe.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
            }
            Kit.error("Lid-sleep writer daemon failed READY handshake (reply='\(readyLine ?? "nil")', running=\(process.isRunning))")
            return .failure(.watchdogFailed)
        }

        self.daemonProcess = process
        self.daemonPID = process.processIdentifier
        self.daemonJobLabel = nil
        self.daemonStdin = stdinPipe.fileHandleForWriting
        self.daemonReader = reader
        return .success(())
    }

    private static func removeLaunchdJob(_ label: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["bootout", "gui/\(getuid())/\(label)"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    /// Removes only already-exited (`-` PID) historical guard jobs from `launchctl list`.
    private static func pruneExitedGuardJobs() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["list"]
        let outPipe = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            return
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            let cols = line.split(separator: "\t")
            if cols.count >= 3, cols[0] == "-", cols[2].hasPrefix("eu.exelban.Stats.lidSleepGuard.") {
                Self.removeLaunchdJob(String(cols[2]))
            }
        }
    }

    func daemonEnable(hasExternalDisplay: Bool) -> Result<Void, LidSleepError> {
        let timeout = self.config.commandTimeoutSeconds * 2 + self.config.probeTimeoutSeconds * 5 + self.config.sleepTimeoutSeconds + 2
        return self.sendCommand("ENABLE \(hasExternalDisplay ? 1 : 0)", timeout: timeout)
    }

    func daemonAdopt(hasExternalDisplay: Bool) -> Result<Void, LidSleepError> {
        let timeout = self.config.probeTimeoutSeconds * 3 + 2
        return self.sendCommand("ADOPT \(hasExternalDisplay ? 1 : 0)", timeout: timeout)
    }

    func daemonHeartbeat(hasExternalDisplay: Bool) -> Result<Void, LidSleepError> {
        // Cover worst-case battery transition path inside BEAT (probes + restore + sleepnow).
        let timeout = self.config.commandTimeoutSeconds + self.config.probeTimeoutSeconds * 5 + self.config.sleepTimeoutSeconds + 2
        return self.sendCommand("BEAT \(hasExternalDisplay ? 1 : 0)", timeout: timeout)
    }

    func daemonDisable(triggerSleepIfLidClosed: Bool, hasExternalDisplay: Bool) -> Result<Void, LidSleepError> {
        let timeout = self.config.commandTimeoutSeconds + self.config.probeTimeoutSeconds * 5 + self.config.sleepTimeoutSeconds + 2
        return self.sendCommand("DISABLE \(triggerSleepIfLidClosed ? 1 : 0) \(hasExternalDisplay ? 1 : 0)", timeout: timeout)
    }

    func stopWriterDaemonGracefully() {
        self.ipcLock.lock()
        guard self.isDaemonAliveLocked(), let stdin = self.daemonStdin, let reader = self.daemonReader else {
            self.clearDeadDaemonHandlesLocked()
            self.ipcLock.unlock()
            return
        }
        let process = self.daemonProcess
        let pid = self.daemonPID
        let jobLabel = self.daemonJobLabel

        // Send sequenced STOP and wait specifically for the matching RSP <seq> OK STOPPED.
        let seq = self.nextSeq
        self.nextSeq &+= 1
        let expectedPrefix = "RSP \(seq) "
        var stopConfirmed = false
        if (try? stdin.write(contentsOf: Data("REQ \(seq) STOP\n".utf8))) != nil {
            let deadline = Date().addingTimeInterval(2.0)
            while true {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { break }
                guard let line = reader.readLine(timeout: remaining) else { break }
                if line.hasPrefix(expectedPrefix) {
                    let payload = String(line.dropFirst(expectedPrefix.count))
                    stopConfirmed = (payload == "OK STOPPED")
                    break
                }
            }
        }

        if stopConfirmed {
            self.daemonProcess = nil
            self.daemonPID = nil
            self.daemonJobLabel = nil
            self.daemonStdin = nil
            self.daemonReader = nil
            self.ipcLock.unlock()

            try? stdin.close()

            if let process, process.isRunning {
                let done = DispatchSemaphore(value: 0)
                process.terminationHandler = { _ in done.signal() }
                if process.isRunning {
                    _ = done.wait(timeout: .now() + 1)
                }
            } else if let pid {
                let waitUntil = Date().addingTimeInterval(1.0)
                while kill(pid, 0) == 0 && Date() < waitUntil {
                    Thread.sleep(forTimeInterval: 0.02)
                }
            }
            if let jobLabel {
                Self.removeLaunchdJob(jobLabel)
            }
            return
        }

        // Daemon refused STOP (still armed/restoring) or timed out: do NOT send SIGTERM.
        self.clearDeadDaemonHandlesLocked()
        self.ipcLock.unlock()
    }

    private func sendCommand(_ command: String, timeout: TimeInterval) -> Result<Void, LidSleepError> {
        self.ipcLock.lock()
        defer { self.ipcLock.unlock() }

        guard self.isDaemonAliveLocked(), let stdin = self.daemonStdin, let reader = self.daemonReader else {
            self.clearDeadDaemonHandlesLocked()
            return .failure(.watchdogFailed)
        }

        let seq = self.nextSeq
        self.nextSeq &+= 1
        do {
            try stdin.write(contentsOf: Data("REQ \(seq) \(command)\n".utf8))
        } catch {
            self.clearDeadDaemonHandlesLocked()
            return .failure(.watchdogFailed)
        }

        let expectedPrefix = "RSP \(seq) "
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                if !self.isDaemonAliveLocked() {
                    self.clearDeadDaemonHandlesLocked()
                }
                return .failure(.watchdogFailed)
            }
            guard let line = reader.readLine(timeout: remaining) else {
                if !self.isDaemonAliveLocked() {
                    self.clearDeadDaemonHandlesLocked()
                }
                return .failure(.watchdogFailed)
            }
            if line.hasPrefix(expectedPrefix) {
                let payload = String(line.dropFirst(expectedPrefix.count))
                return Self.parseDaemonReply(payload)
            }
            // Discard stale response belonging to an earlier sequence number.
        }
    }

    internal static func parseDaemonReply(_ reply: String) -> Result<Void, LidSleepError> {
        if reply.hasPrefix("OK") {
            return .success(())
        }
        let parts = reply.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == "ERR" else {
            return .failure(.watchdogFailed)
        }
        let code = String(parts[1])
        let numericCode: Int32 = parts.count >= 3 ? (Int32(parts[2]) ?? -1) : -1
        switch code {
        case "AUTH", "RESTORE_AUTH":
            return .failure(.authorizationRequired)
        case "NOT_AC":
            return .failure(.externalPowerRequired)
        case "VERIFY", "RESTORE_VERIFY", "KERNEL_RESET":
            return .failure(.verificationFailed)
        case "SLEEPNOW":
            return .failure(.sleepNowFailed(numericCode))
        case "CMD", "RESTORE_CMD":
            return .failure(.commandFailed(numericCode))
        case "RESTORE_PENDING", "DIRTY_ENABLE", "NOT_ARMED", "LOCK_BUSY", "BUSY_ARMED":
            return .failure(.watchdogFailed)
        default:
            return .failure(.watchdogFailed)
        }
    }

    private func clearDeadDaemonHandlesLocked() {
        let alive: Bool
        if let process = self.daemonProcess {
            alive = process.isRunning
        } else if let pid = self.daemonPID {
            alive = (kill(pid, 0) == 0)
        } else {
            alive = false
        }
        if !alive {
            if let jobLabel = self.daemonJobLabel {
                Self.removeLaunchdJob(jobLabel)
                self.daemonJobLabel = nil
            }
            self.daemonProcess = nil
            self.daemonPID = nil
            if let stdin = self.daemonStdin {
                try? stdin.close()
                self.daemonStdin = nil
            }
            self.daemonReader = nil
        }
    }

    private func readRootDomainBool(key: String) -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard let unmanaged = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        let value = unmanaged.takeRetainedValue()
        if let boolValue = value as? Bool { return boolValue }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }

    deinit {
        // If stopWriterDaemonGracefully() was NOT called, only close stdin/cmd.fifo so the
        // daemon immediately observes EOF and runs its autonomous bounded-backoff recovery loop.
        // Do NOT remove the launchd job or terminate the daemon here.
        if let stdin = self.daemonStdin {
            try? stdin.close()
            self.daemonStdin = nil
        }
        self.daemonReader = nil
        self.daemonProcess = nil
        self.daemonPID = nil
        self.daemonJobLabel = nil
    }

    internal static let watchdogScript = #"""
set -u
zmodload zsh/zselect
zmodload zsh/datetime

SUDO_BIN="${STATS_SUDO_BIN:-/usr/bin/sudo}"
PMSET_BIN="${STATS_PMSET_BIN:-/usr/bin/pmset}"
IOREG_BIN="${STATS_IOREG_BIN:-/usr/sbin/ioreg}"
LOCK_DIR="${STATS_WATCHDOG_LOCK_DIR:-/tmp/stats-lid-sleep-writer.$(/usr/bin/id -u).lock}"
IPC_DIR="${STATS_IPC_DIR:-}"
CMD_FIFO="${STATS_CMD_FIFO:-}"
RSP_FIFO="${STATS_RSP_FIFO:-}"
PARENT_PID="${STATS_PARENT_PID:-}"
CHECK_INTERVAL_CS="${STATS_WATCHDOG_CHECK_CS:-200}"
typeset -F LEASE_SECONDS="${STATS_WATCHDOG_LEASE_SECONDS:-15}"
typeset -F RETRY_INTERVAL="${STATS_WATCHDOG_RETRY_INTERVAL:-1}"
typeset -F MAX_RETRY_INTERVAL="${STATS_WATCHDOG_MAX_RETRY_INTERVAL:-10}"
typeset -F CMD_TIMEOUT="${STATS_WATCHDOG_CMD_TIMEOUT:-3}"
typeset -F PROBE_TIMEOUT="${STATS_WATCHDOG_PROBE_TIMEOUT:-2}"
typeset -F SLEEP_TIMEOUT="${STATS_WATCHDOG_SLEEP_TIMEOUT:-5}"
typeset -F LOCK_WAIT="${STATS_WATCHDOG_LOCK_WAIT:-1.5}"

trap '' HUP PIPE

# Open response channel (fd 4) first so parent open(rsp.fifo, O_RDONLY) pairs immediately.
if [[ -n "$RSP_FIFO" ]]; then
  exec 4>"$RSP_FIFO"
else
  exec 4>&1
fi

TMPD="$(/usr/bin/mktemp -d /tmp/stats-lid-sleep-daemon.XXXXXX)"
lock_acquired=0

cleanup() {
  if (( lock_acquired == 1 )); then
    local holder=""
    holder="$(/bin/cat "$LOCK_DIR/pid" 2>/dev/null || true)"
    if [[ "$holder" == "$$" ]]; then
      /bin/rm -rf "$LOCK_DIR" 2>/dev/null || true
    fi
  fi
  /bin/rm -rf "$TMPD" 2>/dev/null || true
  if [[ -n "$IPC_DIR" ]]; then
    /bin/rm -rf "$IPC_DIR" 2>/dev/null || true
  fi
}
trap cleanup EXIT

proc_start_token() {
  local p="$1"
  /bin/ps -o lstart= -p "$p" 2>/dev/null | /usr/bin/tr -s ' ' | /usr/bin/sed 's/^ *//; s/ *$//' || true
}

is_lock_holder_alive() {
  local old_pid="$1"
  [[ -n "$old_pid" ]] || return 1
  /bin/kill -0 "$old_pid" 2>/dev/null || return 1
  local saved_token=""
  saved_token="$(/bin/cat "$LOCK_DIR/token" 2>/dev/null || true)"
  if [[ -n "$saved_token" ]]; then
    local cur_token=""
    cur_token="$(proc_start_token "$old_pid")"
    [[ -n "$cur_token" && "$cur_token" == "$saved_token" ]] || return 1
  fi
  return 0
}

acquire_lock() {
  typeset -F wait_limit=$(( EPOCHREALTIME + LOCK_WAIT ))
  while true; do
    if /bin/mkdir "$LOCK_DIR" 2>/dev/null; then
      print -r -- "$$" > "$LOCK_DIR/pid"
      print -r -- "$(proc_start_token "$$")" > "$LOCK_DIR/token"
      lock_acquired=1
      return 0
    fi
    local old_pid=""
    old_pid="$(/bin/cat "$LOCK_DIR/pid" 2>/dev/null || true)"
    if [[ -n "$old_pid" ]] && ! is_lock_holder_alive "$old_pid"; then
      /bin/rm -rf "$LOCK_DIR" 2>/dev/null || true
      continue
    fi
    if (( EPOCHREALTIME >= wait_limit )); then
      if [[ -z "$old_pid" ]]; then
        /bin/rm -rf "$LOCK_DIR" 2>/dev/null || true
        if /bin/mkdir "$LOCK_DIR" 2>/dev/null; then
          print -r -- "$$" > "$LOCK_DIR/pid"
          print -r -- "$(proc_start_token "$$")" > "$LOCK_DIR/token"
          lock_acquired=1
          return 0
        fi
      fi
      return 1
    fi
    zselect -t 5 || true
  done
}

if ! acquire_lock; then
  print -u 4 -r -- "ERR LOCK_BUSY" || true
  exit 1
fi

PARENT_TOKEN=""
if [[ -n "$PARENT_PID" ]]; then
  PARENT_TOKEN="$(proc_start_token "$PARENT_PID")"
fi

is_parent_alive() {
  [[ -n "$PARENT_PID" ]] || return 0
  /bin/kill -0 "$PARENT_PID" 2>/dev/null || return 1
  if [[ -n "$PARENT_TOKEN" ]]; then
    local cur=""
    cur="$(proc_start_token "$PARENT_PID")"
    [[ -n "$cur" && "$cur" == "$PARENT_TOKEN" ]] || return 1
  fi
  return 0
}

print -u 4 -r -- "LOCK_OK" || true

if [[ -n "$CMD_FIFO" ]]; then
  exec 3<"$CMD_FIFO"
else
  exec 3<&0
fi

armed=0
inflight_write=0
abort_active_write=0
active_child_pid=""
restore_needed=0
parent_eof=0
pending_sleep=0
sleep_triggered=0
ext_display=0
non_ac_streak=0
typeset -F deadline=0
typeset -F backoff=$RETRY_INTERVAL
last_restore_err="RESTORE_VERIFY"
last_sleep_err_rc=0

# Terminates and reaps an entire process group (-pgid) so no orphan descendant
# (e.g. a pmset child under a non-exec fork/wait launcher) can survive and commit
# a late write after restore, STOP, or lock release.
terminate_process_group() {
  local pgid="$1"
  /bin/kill -TERM -"$pgid" 2>/dev/null || true
  /bin/kill -TERM "$pgid" 2>/dev/null || true
  zselect -t 15 || true
  if /bin/kill -0 -"$pgid" 2>/dev/null || /bin/kill -0 "$pgid" 2>/dev/null; then
    /bin/kill -KILL -"$pgid" 2>/dev/null || true
    /bin/kill -KILL "$pgid" 2>/dev/null || true
  fi
  wait "$pgid" 2>/dev/null || true
  typeset -F reap_limit=$(( EPOCHREALTIME + 3.0 ))
  while /bin/kill -0 -"$pgid" 2>/dev/null; do
    /bin/kill -KILL -"$pgid" 2>/dev/null || true
    if (( EPOCHREALTIME >= reap_limit )); then
      break
    fi
    zselect -t 5 || true
  done
}

# Bounded subprocess execution in a dedicated process group (setpgrp(0, 0) + exec):
# guarantees termination (TERM -> KILL) and full process-group reaping before
# returning so no stale child or descendant write can commit out of order later.
# When abort_active_write=1 (set only on SIGTERM/INT during inflight ENABLE write),
# immediately terminates and reaps the full in-flight process group and returns 130.
run_bounded() {
  local timeout_sec="$1"
  local out_file="$2"
  shift 2
  : > "$out_file"
  /usr/bin/perl -e 'setpgrp(0, 0) or die $!; exec @ARGV or die $!' -- "$@" >"$out_file" 2>&1 &
  local pid=$!
  active_child_pid="$pid"
  typeset -F limit=$(( EPOCHREALTIME + timeout_sec ))
  while /bin/kill -0 "$pid" 2>/dev/null || /bin/kill -0 -"$pid" 2>/dev/null; do
    if (( abort_active_write == 1 )); then
      terminate_process_group "$pid"
      active_child_pid=""
      abort_active_write=0
      return 130
    fi
    if (( EPOCHREALTIME >= limit )); then
      terminate_process_group "$pid"
      active_child_pid=""
      return 124
    fi
    zselect -t 5 || true
  done
  wait "$pid"
  local rc=$?
  if /bin/kill -0 -"$pid" 2>/dev/null; then
    terminate_process_group "$pid"
  fi
  active_child_pid=""
  abort_active_write=0
  return $rc
}

# Tri-state power probe: prints "ac", "battery", or "unknown".
probe_power_state() {
  local out_file="$TMPD/batt.out"
  if ! run_bounded "$PROBE_TIMEOUT" "$out_file" "$PMSET_BIN" -g batt; then
    print -r -- "unknown"
    return
  fi
  local first_line=""
  first_line="$(/usr/bin/head -n 1 "$out_file" 2>/dev/null || true)"
  if [[ "$first_line" == *"AC Power"* ]]; then
    print -r -- "ac"
  elif [[ "$first_line" == *"Battery Power"* ]]; then
    print -r -- "battery"
  else
    print -r -- "unknown"
  fi
}

# Tri-state kernel SleepDisabled probe: prints "yes", "no", or "unknown".
probe_sleep_disabled_state() {
  local out_file="$TMPD/ioreg_sd.out"
  if run_bounded "$PROBE_TIMEOUT" "$out_file" "$IOREG_BIN" -r -k SleepDisabled -d 1; then
    local text="$(/bin/cat "$out_file" 2>/dev/null || true)"
    if [[ "$text" == *'"SleepDisabled" = No'* ]]; then
      print -r -- "no"
      return
    fi
    if [[ "$text" == *'"SleepDisabled" = Yes'* ]]; then
      print -r -- "yes"
      return
    fi
  fi
  local pm_file="$TMPD/pmset_g.out"
  if run_bounded "$PROBE_TIMEOUT" "$pm_file" "$PMSET_BIN" -g; then
    local val="$(/usr/bin/awk '/SleepDisabled/{print $2; exit}' "$pm_file" 2>/dev/null || true)"
    if [[ "$val" == "0" ]]; then
      print -r -- "no"
      return
    fi
    if [[ "$val" == "1" ]]; then
      print -r -- "yes"
      return
    fi
  fi
  print -r -- "unknown"
}

is_lid_closed() {
  local out_file="$TMPD/ioreg_lid.out"
  if ! run_bounded "$PROBE_TIMEOUT" "$out_file" "$IOREG_BIN" -r -k AppleClamshellState -d 1; then
    return 1
  fi
  local text="$(/bin/cat "$out_file" 2>/dev/null || true)"
  [[ "$text" == *'"AppleClamshellState" = Yes'* ]]
}

classify_pmset_error() {
  local rc="$1"
  local err_file="$2"
  local lower="$(/usr/bin/tr '[:upper:]' '[:lower:]' < "$err_file" 2>/dev/null || true)"
  if [[ "$lower" == *"password"* || "$lower" == *"not allowed"* || "$lower" == *"sudoers"* || "$lower" == *"terminal is required"* ]]; then
    print -r -- "AUTH"
  else
    print -r -- "CMD $rc"
  fi
}

attempt_single_restore() {
  inflight_write=0
  abort_active_write=0
  local out_file="$TMPD/pmset_off.out"
  run_bounded "$CMD_TIMEOUT" "$out_file" "$SUDO_BIN" -n "$PMSET_BIN" -a disablesleep 0
  local rc=$?
  local sd="$(probe_sleep_disabled_state)"
  if [[ "$sd" == "no" ]]; then
    armed=0
    restore_needed=0
    backoff=$RETRY_INTERVAL
    last_restore_err=""
    if (( pending_sleep == 1 && sleep_triggered == 0 )); then
      local pwr="$(probe_power_state)"
      # Only force immediate sleep when explicitly confirmed on Battery Power + lid closed + no external display.
      if [[ "$pwr" == "battery" ]] && is_lid_closed && (( ext_display == 0 )); then
        sleep_triggered=1
        pending_sleep=0
        last_sleep_err_rc=0
        local sleep_out="$TMPD/sleepnow.out"
        run_bounded "$SLEEP_TIMEOUT" "$sleep_out" "$PMSET_BIN" sleepnow
        local sleep_rc=$?
        if (( sleep_rc != 0 )); then
          last_sleep_err_rc=$sleep_rc
        fi
      else
        pending_sleep=0
      fi
    else
      pending_sleep=0
    fi
    return 0
  fi

  armed=1
  restore_needed=1
  if (( rc != 0 )); then
    local cls="$(classify_pmset_error "$rc" "$out_file")"
    if [[ "$cls" == "AUTH" ]]; then
      last_restore_err="RESTORE_AUTH"
    else
      last_restore_err="RESTORE_$cls"
    fi
  else
    last_restore_err="RESTORE_VERIFY"
  fi
  return 1
}

handle_signal() {
  if (( armed == 0 && restore_needed == 0 && inflight_write == 0 )); then
    exit 0
  fi
  parent_eof=1
  restore_needed=1
  pending_sleep=1
  if (( inflight_write == 1 )); then
    abort_active_write=1
    if [[ -n "$active_child_pid" ]]; then
      /bin/kill -TERM -"$active_child_pid" 2>/dev/null || true
      /bin/kill -TERM "$active_child_pid" 2>/dev/null || true
    fi
  fi
}
trap 'handle_signal' TERM INT

send_reply() {
  local seq="$1"
  shift
  if (( parent_eof == 1 )); then
    return 0
  fi
  if [[ -n "$seq" ]]; then
    print -u 4 -r -- "RSP $seq $*" 2>/dev/null || true
  else
    print -u 4 -r -- "$*" 2>/dev/null || true
  fi
}

handle_line() {
  local raw="$1"
  local seq=""
  local line="$raw"
  if [[ "$raw" == REQ\ * ]]; then
    local without_req="${raw#REQ }"
    seq="${without_req%% *}"
    line="${without_req#* }"
  fi

  case "$line" in
    STOP)
      if (( armed == 0 && restore_needed == 0 && inflight_write == 0 )); then
        trap - TERM INT
        send_reply "$seq" "OK STOPPED"
        exit 0
      fi
      if attempt_single_restore; then
        trap - TERM INT
        send_reply "$seq" "OK STOPPED"
        exit 0
      fi
      send_reply "$seq" "ERR BUSY_ARMED"
      ;;

    ENABLE\ *)
      local req_ext="${line#ENABLE }"
      if (( restore_needed == 1 )); then
        send_reply "$seq" "ERR RESTORE_PENDING"
        return
      fi
      local pwr="$(probe_power_state)"
      if [[ "$pwr" != "ac" ]]; then
        send_reply "$seq" "ERR NOT_AC"
        return
      fi

      # Mark inflight BEFORE spawning write-1 so any SIGTERM during write or verification
      # kills/reaps the child and rolls back under the same writer lock instead of exiting early.
      inflight_write=1
      abort_active_write=0
      local out_file="$TMPD/pmset_on.out"
      run_bounded "$CMD_TIMEOUT" "$out_file" "$SUDO_BIN" -n "$PMSET_BIN" -a disablesleep 1
      local rc=$?

      if (( restore_needed == 1 )); then
        # Interrupted by SIGTERM/INT during write-1: child has already been reaped; restore now.
        inflight_write=0
        pending_sleep=1
        attempt_single_restore || true
        send_reply "$seq" "ERR CMD 130"
        return
      fi

      if (( rc != 0 )); then
        inflight_write=0
        local sd_after_err="$(probe_sleep_disabled_state)"
        if [[ "$sd_after_err" == "no" ]]; then
          armed=0
          local cls="$(classify_pmset_error "$rc" "$out_file")"
          send_reply "$seq" "ERR $cls"
          return
        fi
        pending_sleep=0
        if attempt_single_restore; then
          local cls="$(classify_pmset_error "$rc" "$out_file")"
          send_reply "$seq" "ERR $cls"
        else
          send_reply "$seq" "ERR DIRTY_ENABLE"
        fi
        return
      fi

      local sd="$(probe_sleep_disabled_state)"
      local pwr_after="$(probe_power_state)"
      if (( restore_needed == 1 )); then
        inflight_write=0
        pending_sleep=1
        attempt_single_restore || true
        send_reply "$seq" "ERR CMD 130"
        return
      fi

      if [[ "$sd" != "yes" || "$pwr_after" != "ac" ]]; then
        inflight_write=0
        pending_sleep=0
        if [[ "$pwr_after" == "battery" ]]; then
          pending_sleep=1
        fi
        attempt_single_restore || true
        if [[ "$pwr_after" != "ac" ]]; then
          send_reply "$seq" "ERR NOT_AC"
        else
          send_reply "$seq" "ERR VERIFY"
        fi
        return
      fi

      armed=1
      inflight_write=0
      restore_needed=0
      pending_sleep=0
      sleep_triggered=0
      last_sleep_err_rc=0
      ext_display="$req_ext"
      non_ac_streak=0
      backoff=$RETRY_INTERVAL
      deadline=$(( EPOCHREALTIME + LEASE_SECONDS ))
      send_reply "$seq" "OK ENABLED"
      ;;

    ADOPT\ *)
      local req_ext="${line#ADOPT }"
      if (( restore_needed == 1 )); then
        send_reply "$seq" "ERR RESTORE_PENDING"
        return
      fi
      local pwr="$(probe_power_state)"
      if [[ "$pwr" != "ac" ]]; then
        send_reply "$seq" "ERR NOT_AC"
        return
      fi
      local sd="$(probe_sleep_disabled_state)"
      if [[ "$sd" != "yes" ]]; then
        send_reply "$seq" "ERR VERIFY"
        return
      fi
      armed=1
      inflight_write=0
      restore_needed=0
      pending_sleep=0
      sleep_triggered=0
      last_sleep_err_rc=0
      ext_display="$req_ext"
      non_ac_streak=0
      backoff=$RETRY_INTERVAL
      deadline=$(( EPOCHREALTIME + LEASE_SECONDS ))
      send_reply "$seq" "OK ADOPTED"
      ;;

    BEAT\ *)
      local req_ext="${line#BEAT }"
      ext_display="$req_ext"
      if (( restore_needed == 1 )); then
        send_reply "$seq" "ERR RESTORE_PENDING"
        return
      fi
      if (( armed == 0 )); then
        send_reply "$seq" "ERR NOT_ARMED"
        return
      fi
      local pwr="$(probe_power_state)"
      if [[ "$pwr" == "battery" ]]; then
        pending_sleep=1
        if attempt_single_restore; then
          if (( last_sleep_err_rc != 0 )); then
            send_reply "$seq" "ERR SLEEPNOW $last_sleep_err_rc"
          else
            send_reply "$seq" "ERR NOT_AC"
          fi
        else
          send_reply "$seq" "ERR $last_restore_err"
        fi
        return
      elif [[ "$pwr" != "ac" ]]; then
        non_ac_streak=$(( non_ac_streak + 1 ))
        if (( non_ac_streak >= 2 )); then
          pending_sleep=0
          if attempt_single_restore; then
            send_reply "$seq" "ERR NOT_AC"
          else
            send_reply "$seq" "ERR $last_restore_err"
          fi
          return
        fi
        send_reply "$seq" "ERR VERIFY"
        return
      fi
      non_ac_streak=0
      local sd="$(probe_sleep_disabled_state)"
      if [[ "$sd" == "yes" ]]; then
        deadline=$(( EPOCHREALTIME + LEASE_SECONDS ))
        send_reply "$seq" "OK BEAT"
      elif [[ "$sd" == "no" ]]; then
        armed=0
        send_reply "$seq" "ERR KERNEL_RESET"
      else
        send_reply "$seq" "ERR VERIFY"
      fi
      ;;

    DISABLE\ *)
      local rest="${line#DISABLE }"
      local req_sleep="${rest%% *}"
      local req_ext="${rest#* }"
      ext_display="$req_ext"
      if [[ "$req_sleep" == "1" ]]; then
        pending_sleep=1
      fi
      if attempt_single_restore; then
        if (( last_sleep_err_rc != 0 )); then
          send_reply "$seq" "ERR SLEEPNOW $last_sleep_err_rc"
        else
          send_reply "$seq" "OK DISABLED"
        fi
      else
        send_reply "$seq" "ERR $last_restore_err"
      fi
      ;;
  esac
}

print -u 4 -r -- "READY $$" || true

while true; do
  if (( restore_needed == 1 )); then
    typeset -i wait_cs=$(( backoff * 100 ))
    (( wait_cs < 5 )) && wait_cs=5

    if (( parent_eof == 0 )); then
      if zselect -t "$wait_cs" -r 3; then
        if IFS= read -r -u 3 line; then
          handle_line "$line"
          continue
        else
          parent_eof=1
        fi
      fi
    else
      zselect -t "$wait_cs" || true
    fi

    if attempt_single_restore; then
      if (( parent_eof == 1 )) || ! is_parent_alive; then
        trap - TERM INT
        exit 0
      fi
    else
      typeset -F next_backoff=$(( backoff * 2 ))
      if (( next_backoff > MAX_RETRY_INTERVAL )); then
        backoff=$MAX_RETRY_INTERVAL
      else
        backoff=$next_backoff
      fi
    fi
    continue
  fi

  if (( parent_eof == 1 )) || ! is_parent_alive; then
    parent_eof=1
    if (( armed == 1 || inflight_write == 1 )); then
      restore_needed=1
      pending_sleep=1
      continue
    fi
    trap - TERM INT
    exit 0
  fi

  if zselect -t "$CHECK_INTERVAL_CS" -r 3; then
    if IFS= read -r -u 3 line; then
      handle_line "$line"
    else
      parent_eof=1
      if (( armed == 1 || inflight_write == 1 )); then
        restore_needed=1
        pending_sleep=1
        if attempt_single_restore; then
          trap - TERM INT
          exit 0
        fi
      else
        trap - TERM INT
        exit 0
      fi
    fi
  fi

  if (( armed == 1 && restore_needed == 0 )); then
    if (( EPOCHREALTIME >= deadline )); then
      restore_needed=1
      pending_sleep=1
      attempt_single_restore || true
      continue
    fi

    pwr="$(probe_power_state)"
    if [[ "$pwr" == "battery" ]]; then
      restore_needed=1
      pending_sleep=1
      attempt_single_restore || true
    elif [[ "$pwr" == "ac" ]]; then
      non_ac_streak=0
    else
      non_ac_streak=$(( non_ac_streak + 1 ))
      if (( non_ac_streak >= 2 )); then
        # Unknown power state: restore disablesleep=0 fail-safe, but NEVER force sleepnow.
        restore_needed=1
        pending_sleep=0
        attempt_single_restore || true
      fi
    fi
  fi
done
"""#
}

/// Manages true lid-closed sleep prevention on external power.
///
/// The controller delegates all `pmset` mutations and immediate clamshell sleep
/// triggers to a single-writer lease daemon (`LidSleepBackend`) so writes are
/// strictly serialized across crashes, timeouts, and sessions. It monitors power
/// with both IOPS notifications and a periodic reconciliation/heartbeat timer,
/// resolves any owned/stale/unknown state before preference evaluation, refuses
/// to take over unless kernel `SleepDisabled` is explicitly `false`, and keeps
/// error state + independent retries active until kernel read-back confirms `0`.
internal final class LidSleepController {
    private static let ownershipStoreKey = "LidSleepController_ownsSystemSleepDisable"

    private let backend: LidSleepBackend
    private let autoEnableProvider: () -> Bool
    private let readOwned: () -> Bool
    private let writeOwned: (Bool) -> Void
    private let heartbeatInterval: TimeInterval
    private let retryInterval: TimeInterval
    private let undockGraceInterval: TimeInterval
    private let undockGraceMaxChecks: Int
    private let synchronousExecution: Bool

    private let workQueue = DispatchQueue(label: "eu.exelban.Stats.lidSleep.work", qos: .userInitiated)
    private let workQueueKey = DispatchSpecificKey<UInt8>()
    private let stateLock = NSLock()

    private var assertionID: IOPMAssertionID = 0
    private var activityToken: NSObjectProtocol?
    private var monitorTimer: DispatchSourceTimer?
    private var retryTimer: DispatchSourceTimer?
    private var undockGraceTimer: DispatchSourceTimer?
    private var undockGraceRemaining = 0
    private var source: CFRunLoopSource?
    private var loop: CFRunLoop?
    private var wakeObserver: NSObjectProtocol?
    private var isMonitoring = false
    private var syncCoalesced = false

    // Manual off lasts only for the current AC session. Unplugging clears it
    // so the next plug-in can auto-enable again.
    private var userDisabledThisSession = false
    // Latched when unowned activation hits authorizationRequired so the 4s timer
    // does not spam sudo/auth logs; cleared on user toggle, preference change, or unplug/replug.
    private var authFailureLatched = false
    private var ownsSystemSleepDisable: Bool
    private var pendingSleepIfLidClosed = false

    private var _isEnabled = false
    private var _isPendingRestore = false
    private var _lastError: LidSleepError?

    var isEnabled: Bool {
        self.stateLock.lock()
        defer { self.stateLock.unlock() }
        return self._isEnabled
    }

    var isPendingRestore: Bool {
        self.stateLock.lock()
        defer { self.stateLock.unlock() }
        return self._isPendingRestore
    }

    var lastError: LidSleepError? {
        self.stateLock.lock()
        defer { self.stateLock.unlock() }
        return self._lastError
    }

    var onChange: (() -> Void)?

    init(
        backend: LidSleepBackend = SystemLidSleepBackend(),
        autoEnableProvider: @escaping () -> Bool = {
            Store.shared.bool(key: "CombinedModules_autoLidSleepOnExternalPower", defaultValue: true)
        },
        readOwned: @escaping () -> Bool = {
            Store.shared.bool(key: LidSleepController.ownershipStoreKey, defaultValue: false)
        },
        writeOwned: @escaping (Bool) -> Void = { value in
            Store.shared.set(key: LidSleepController.ownershipStoreKey, value: value)
        },
        heartbeatInterval: TimeInterval = 4,
        retryInterval: TimeInterval = 2,
        undockGraceInterval: TimeInterval = 2,
        undockGraceMaxChecks: Int = 6,
        synchronousExecution: Bool = false
    ) {
        self.backend = backend
        self.autoEnableProvider = autoEnableProvider
        self.readOwned = readOwned
        self.writeOwned = writeOwned
        self.heartbeatInterval = heartbeatInterval
        self.retryInterval = retryInterval
        self.undockGraceInterval = undockGraceInterval
        self.undockGraceMaxChecks = undockGraceMaxChecks
        self.synchronousExecution = synchronousExecution
        self.ownsSystemSleepDisable = readOwned()
        self.workQueue.setSpecific(key: self.workQueueKey, value: 1)
    }

    private var autoEnableOnExternalPower: Bool {
        self.autoEnableProvider()
    }

    private func setEnabledState(_ value: Bool) {
        self.stateLock.lock()
        self._isEnabled = value
        self.stateLock.unlock()
    }

    private func setPendingRestoreState(_ value: Bool) {
        self.stateLock.lock()
        self._isPendingRestore = value
        self.stateLock.unlock()
    }

    private func setLastErrorState(_ value: LidSleepError?) {
        self.stateLock.lock()
        self._lastError = value
        self.stateLock.unlock()
    }

    private func setOwned(_ owned: Bool) {
        self.ownsSystemSleepDisable = owned
        self.writeOwned(owned)
    }

    private func notifyChange() {
        guard let handler = self.onChange else { return }
        if self.synchronousExecution || Thread.isMainThread {
            handler()
        } else {
            DispatchQueue.main.async {
                handler()
            }
        }
    }

    private func performOnWorkQueue(_ block: @escaping () -> Void) {
        if self.synchronousExecution || DispatchQueue.getSpecific(key: self.workQueueKey) != nil {
            block()
        } else {
            self.workQueue.async(execute: block)
        }
    }

    private func performSyncOnWorkQueue<T>(_ block: () -> T) -> T {
        if self.synchronousExecution || DispatchQueue.getSpecific(key: self.workQueueKey) != nil {
            return block()
        }
        return self.workQueue.sync(execute: block)
    }

    /// Waits for all queued async work to complete (useful in async tests).
    internal func flushWorkQueue() {
        if DispatchQueue.getSpecific(key: self.workQueueKey) != nil { return }
        self.workQueue.sync {}
    }

    func startMonitoring() {
        let alreadyMonitoring = self.performSyncOnWorkQueue { () -> Bool in
            if self.isMonitoring { return true }
            self.isMonitoring = true
            self.startMonitorTimerLocked()
            return false
        }
        if alreadyMonitoring {
            self.syncWithPowerState()
            return
        }

        let installObservers = { [weak self] in
            guard let self else { return }
            let context = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
            if let created = IOPSNotificationCreateRunLoopSource({ context in
                guard let context else { return }
                let controller = Unmanaged<LidSleepController>.fromOpaque(context).takeUnretainedValue()
                controller.syncWithPowerState()
            }, context) {
                let source = created.takeRetainedValue()
                self.source = source
                self.loop = CFRunLoopGetMain()
                CFRunLoopAddSource(self.loop, source, .commonModes)
            }

            self.wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.syncWithPowerState()
            }
        }

        if Thread.isMainThread {
            installObservers()
        } else {
            DispatchQueue.main.async(execute: installObservers)
        }

        self.syncWithPowerState()
    }

    func stopMonitoring() {
        self.performSyncOnWorkQueue {
            self.monitorTimer?.cancel()
            self.monitorTimer = nil
            self.isMonitoring = false
        }

        let removeObservers = { [weak self] in
            guard let self else { return }
            if let observer = self.wakeObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(observer)
                self.wakeObserver = nil
            }
            if let runLoop = self.loop, let source = self.source {
                CFRunLoopRemoveSource(runLoop, source, .commonModes)
            }
            self.source = nil
            self.loop = nil
        }

        if Thread.isMainThread {
            removeObservers()
        } else {
            DispatchQueue.main.sync(execute: removeObservers)
        }
    }

    /// Re-evaluate sleep prevention from adapter state, kernel truth, ownership,
    /// daemon liveness, and user preference. Runs on the serial background queue so
    /// IPC never blocks the main UI thread.
    func syncWithPowerState() {
        if self.synchronousExecution || DispatchQueue.getSpecific(key: self.workQueueKey) != nil {
            self.syncWithPowerStateLocked()
            return
        }
        self.stateLock.lock()
        if self.syncCoalesced {
            self.stateLock.unlock()
            return
        }
        self.syncCoalesced = true
        self.stateLock.unlock()

        self.workQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.syncCoalesced = false
            self.stateLock.unlock()
            self.syncWithPowerStateLocked()
        }
    }

    private func syncWithPowerStateLocked() {
        let onPower = self.backend.externalPowerIsConnected()
        if !onPower {
            let shouldSleepOnRestore = self.isEnabled || self.pendingSleepIfLidClosed
            self.userDisabledThisSession = false
            self.authFailureLatched = false
            if self.ownsSystemSleepDisable || self.isPendingRestore || self.isEnabled || self.assertionID != 0 || self.backend.isWriterDaemonRunning() {
                self.deactivateLocked(triggerSleepIfLidClosed: shouldSleepOnRestore)
            } else {
                // Do not touch externally managed SleepDisabled state.
                if let err = self.lastError,
                   err == .externalPowerRequired || err == .externallyControlled || err == .verificationFailed || err == .authorizationRequired {
                    self.setLastErrorState(nil)
                }
                self.setEnabledState(false)
                self.endActivityIfHeld()
            }
            self.notifyChange()
            return
        }

        // Back on AC power: cancel any post-undock delayed sleep window.
        self.stopUndockGraceTimerLocked()

        // Priority 1: complete any pending restore before doing anything else.
        if self.isPendingRestore {
            self.deactivateLocked(triggerSleepIfLidClosed: false)
            self.notifyChange()
            return
        }

        // Priority 2: reconcile any owned state (including prior-crash residue or active session)
        // BEFORE evaluating auto-enable preference so an owned SleepDisabled=1 can never be
        // silently orphaned without a live guard daemon.
        if self.ownsSystemSleepDisable {
            let kernelDisabled = self.backend.readSystemSleepDisabled()
            switch kernelDisabled {
            case .some(false):
                self.releaseAssertionIfHeld()
                self.endActivityIfHeld()
                self.backend.stopWriterDaemonGracefully()
                self.setOwned(false)
                self.setEnabledState(false)
                self.stopRetryTimerLocked()
                if self.autoEnableOnExternalPower && !self.userDisabledThisSession && !self.authFailureLatched {
                    _ = self.activateLocked()
                }
                self.notifyChange()
                return

            case .some(true):
                if self.isEnabled {
                    if self.renewOrAdoptActiveSessionLocked() {
                        self.ensureAssertion()
                        self.beginActivityIfNeeded()
                        self.setLastErrorState(nil)
                    } else {
                        self.deactivateLocked(triggerSleepIfLidClosed: false)
                        if self.lastError == nil {
                            self.setLastErrorState(.watchdogFailed)
                        }
                    }
                    self.notifyChange()
                    return
                } else {
                    if self.autoEnableOnExternalPower && !self.userDisabledThisSession && !self.authFailureLatched {
                        if self.renewOrAdoptActiveSessionLocked() {
                            self.ensureAssertion()
                            self.beginActivityIfNeeded()
                            self.setEnabledState(true)
                            self.setLastErrorState(nil)
                        } else {
                            self.deactivateLocked(triggerSleepIfLidClosed: false)
                            if self.lastError == nil {
                                self.setLastErrorState(.watchdogFailed)
                            }
                        }
                    } else {
                        self.deactivateLocked(triggerSleepIfLidClosed: false)
                    }
                    self.notifyChange()
                    return
                }

            case .none:
                // Kernel state unreadable while we own it: never drop management silently.
                if self.isEnabled, self.renewOrAdoptActiveSessionLocked() {
                    self.setLastErrorState(nil)
                } else {
                    self.deactivateLocked(triggerSleepIfLidClosed: false)
                    if self.lastError == nil {
                        self.setLastErrorState(.verificationFailed)
                    }
                }
                self.notifyChange()
                return
            }
        }

        // Priority 3: not currently owned — clean any stray handles/assertions and evaluate auto-enable.
        self.releaseAssertionIfHeld()
        self.endActivityIfHeld()
        if self.backend.isWriterDaemonRunning() {
            self.backend.stopWriterDaemonGracefully()
        }
        self.setEnabledState(false)

        if self.autoEnableOnExternalPower && !self.userDisabledThisSession && !self.authFailureLatched {
            _ = self.activateLocked()
        }
        self.notifyChange()
    }

    func applyPreferenceChange() {
        self.performOnWorkQueue { [weak self] in
            guard let self else { return }
            self.authFailureLatched = false
            if self.autoEnableOnExternalPower {
                self.userDisabledThisSession = false
            }
            self.syncWithPowerStateLocked()
        }
    }

    /// Moon-button toggle for the current power session.
    func userToggle() {
        self.performOnWorkQueue { [weak self] in
            guard let self else { return }
            self.authFailureLatched = false
            if self.isEnabled || self.isPendingRestore || self.ownsSystemSleepDisable {
                self.userDisabledThisSession = true
                self.deactivateLocked(triggerSleepIfLidClosed: false)
            } else {
                guard self.backend.externalPowerIsConnected() else {
                    self.setLastErrorState(.externalPowerRequired)
                    self.notifyChange()
                    return
                }
                self.userDisabledThisSession = false
                _ = self.activateLocked()
            }
            self.notifyChange()
        }
    }

    @discardableResult
    func enable() -> Bool {
        self.performSyncOnWorkQueue {
            self.authFailureLatched = false
            guard self.backend.externalPowerIsConnected() else {
                self.setLastErrorState(.externalPowerRequired)
                self.notifyChange()
                return false
            }
            self.userDisabledThisSession = false
            let result = self.activateLocked()
            self.notifyChange()
            return result
        }
    }

    func disable() {
        self.performSyncOnWorkQueue {
            self.stopUndockGraceTimerLocked()
            self.deactivateLocked(triggerSleepIfLidClosed: false)
            self.notifyChange()
        }
    }

    func externalPowerIsConnected() -> Bool {
        self.backend.externalPowerIsConnected()
    }

    @discardableResult
    private func activateLocked() -> Bool {
        guard self.backend.externalPowerIsConnected() else {
            self.setLastErrorState(.externalPowerRequired)
            return false
        }

        let currentKernelState = self.backend.readSystemSleepDisabled()

        // Non-owned activation REQUIRES explicit confirmation that kernel SleepDisabled == false.
        if !self.ownsSystemSleepDisable {
            switch currentKernelState {
            case .some(false):
                break
            case .some(true):
                self.setEnabledState(false)
                self.setLastErrorState(.externallyControlled)
                return false
            case .none:
                self.setEnabledState(false)
                self.setLastErrorState(.verificationFailed)
                return false
            }
        } else if currentKernelState == .some(true) {
            if self.renewOrAdoptActiveSessionLocked() {
                self.ensureAssertion()
                self.beginActivityIfNeeded()
                self.setEnabledState(true)
                self.setPendingRestoreState(false)
                self.pendingSleepIfLidClosed = false
                self.stopRetryTimerLocked()
                self.setLastErrorState(nil)
                return true
            }
            self.deactivateLocked(triggerSleepIfLidClosed: false)
            if self.lastError == nil {
                self.setLastErrorState(.watchdogFailed)
            }
            return false
        }

        // Step 1: Start and handshake with the single-writer daemon BEFORE any write.
        if case .failure(let err) = self.backend.startWriterDaemon() {
            if self.ownsSystemSleepDisable {
                self.deactivateLocked(triggerSleepIfLidClosed: false)
                if self.lastError == nil {
                    self.setLastErrorState(err)
                }
            } else {
                self.setEnabledState(false)
                self.setLastErrorState(err)
            }
            error("Refusing to enable lid sleep prevention because writer daemon failed to start: \(err)")
            return false
        }

        guard self.backend.externalPowerIsConnected(), self.backend.isWriterDaemonRunning() else {
            self.backend.stopWriterDaemonGracefully()
            self.setEnabledState(false)
            self.setLastErrorState(self.backend.externalPowerIsConnected() ? .watchdogFailed : .externalPowerRequired)
            return false
        }

        // Step 2: Persist ownership before requesting the daemon to write disablesleep 1.
        self.setOwned(true)

        let ext = self.backend.hasExternalDisplay()
        switch self.backend.daemonEnable(hasExternalDisplay: ext) {
        case .success:
            break
        case .failure(let err):
            let postFailureKernel = self.backend.readSystemSleepDisabled()
            if postFailureKernel == .some(false) {
                self.releaseAssertionIfHeld()
                self.endActivityIfHeld()
                self.backend.stopWriterDaemonGracefully()
                self.setOwned(false)
                self.setEnabledState(false)
                self.setPendingRestoreState(false)
                self.setLastErrorState(err)
                if err == .authorizationRequired {
                    self.authFailureLatched = true
                }
            } else {
                self.setLastErrorState(err)
                self.deactivateLocked(triggerSleepIfLidClosed: !self.backend.externalPowerIsConnected())
                if self.lastError == nil {
                    self.setLastErrorState(err)
                }
            }
            error("Failed to enable lid sleep prevention via writer daemon: \(err)")
            return false
        }

        // Step 3: Verify kernel read-back, AC power, and daemon liveness.
        let verifiedKernel = self.backend.readSystemSleepDisabled() == .some(true)
        let stillOnPower = self.backend.externalPowerIsConnected()
        let daemonAlive = self.backend.isWriterDaemonRunning()

        guard verifiedKernel && stillOnPower && daemonAlive else {
            let reason: LidSleepError
            if !stillOnPower {
                reason = .externalPowerRequired
            } else if !verifiedKernel {
                reason = .verificationFailed
            } else {
                reason = .watchdogFailed
            }
            self.deactivateLocked(triggerSleepIfLidClosed: !stillOnPower)
            if self.lastError == nil {
                self.setLastErrorState(reason)
            }
            return false
        }

        self.ensureAssertion()
        self.beginActivityIfNeeded()
        self.setEnabledState(true)
        self.setPendingRestoreState(false)
        self.pendingSleepIfLidClosed = false
        self.authFailureLatched = false
        self.stopRetryTimerLocked()
        self.setLastErrorState(nil)
        return true
    }

    private func renewOrAdoptActiveSessionLocked() -> Bool {
        let ext = self.backend.hasExternalDisplay()
        if self.backend.isWriterDaemonRunning() {
            if case .success = self.backend.daemonHeartbeat(hasExternalDisplay: ext) {
                return true
            }
            if self.backend.isWriterDaemonRunning(),
               case .success = self.backend.daemonAdopt(hasExternalDisplay: ext) {
                return true
            }
        }
        guard case .success = self.backend.startWriterDaemon() else {
            return false
        }
        if case .success = self.backend.daemonAdopt(hasExternalDisplay: ext) {
            return true
        }
        return false
    }

    private func deactivateLocked(triggerSleepIfLidClosed: Bool) {
        self.releaseAssertionIfHeld()
        self.endActivityIfHeld()

        guard self.ownsSystemSleepDisable else {
            if self.backend.isWriterDaemonRunning() {
                self.backend.stopWriterDaemonGracefully()
            }
            self.setEnabledState(false)
            self.setPendingRestoreState(false)
            self.pendingSleepIfLidClosed = false
            self.stopRetryTimerLocked()
            return
        }

        if triggerSleepIfLidClosed {
            self.pendingSleepIfLidClosed = true
        }

        let extAtRestore = self.backend.hasExternalDisplay()

        // Fast-check: if the daemon already restored and exited (e.g. autonomous battery restore),
        // confirm kernel read-back is explicitly false before clearing ownership.
        if !self.backend.isWriterDaemonRunning(), self.backend.readSystemSleepDisabled() == .some(false) {
            let shouldWatchUndock = self.pendingSleepIfLidClosed && extAtRestore && !self.backend.externalPowerIsConnected() && self.backend.isLidClosed()
            self.setOwned(false)
            self.setEnabledState(false)
            self.setPendingRestoreState(false)
            self.pendingSleepIfLidClosed = false
            self.stopRetryTimerLocked()
            self.setLastErrorState(nil)
            if shouldWatchUndock {
                self.startUndockGraceTimerLocked()
            }
            return
        }

        var disableResult: Result<Void, LidSleepError>
        if !self.backend.isWriterDaemonRunning() {
            switch self.backend.startWriterDaemon() {
            case .success:
                disableResult = self.backend.daemonDisable(
                    triggerSleepIfLidClosed: self.pendingSleepIfLidClosed,
                    hasExternalDisplay: extAtRestore
                )
            case .failure(let startErr):
                disableResult = .failure(startErr)
            }
        } else {
            disableResult = self.backend.daemonDisable(
                triggerSleepIfLidClosed: self.pendingSleepIfLidClosed,
                hasExternalDisplay: extAtRestore
            )
        }

        if case .failure(let err) = disableResult {
            error("Failed to restore normal sleep via writer daemon: \(err)")
        }

        // Read back kernel truth. Require explicit confirmation that SleepDisabled == false.
        let kernelDisabled = self.backend.readSystemSleepDisabled()
        guard kernelDisabled == .some(false) else {
            let failureError: LidSleepError
            if case .failure(let err) = disableResult {
                failureError = err
            } else {
                failureError = .verificationFailed
            }
            self.setEnabledState(kernelDisabled == .some(true))
            self.setPendingRestoreState(true)
            self.setLastErrorState(failureError)
            self.startRetryTimerLocked()
            return
        }

        // Kernel confirmed SleepDisabled == 0. Safe to stop daemon and clear ownership.
        let shouldWatchUndock = self.pendingSleepIfLidClosed && extAtRestore && !self.backend.externalPowerIsConnected() && self.backend.isLidClosed()
        self.backend.stopWriterDaemonGracefully()
        self.setOwned(false)
        self.setEnabledState(false)
        self.setPendingRestoreState(false)
        self.pendingSleepIfLidClosed = false
        self.stopRetryTimerLocked()

        if case .failure(let err) = disableResult, case .sleepNowFailed = err {
            self.setLastErrorState(err)
        } else {
            self.setLastErrorState(nil)
        }

        // If unplugged while lid closed and an external display was still reported (e.g. dock
        // unplug where power drops slightly before display teardown), re-check briefly so the
        // Mac still enters sleep once the display detaches.
        if shouldWatchUndock {
            self.startUndockGraceTimerLocked()
        }
    }

    private func startMonitorTimerLocked() {
        self.monitorTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: self.workQueue)
        let intervalMs = max(10, Int(self.heartbeatInterval * 1000))
        timer.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(min(200, intervalMs / 4))
        )
        timer.setEventHandler { [weak self] in
            self?.syncWithPowerStateLocked()
        }
        timer.resume()
        self.monitorTimer = timer
    }

    private func startRetryTimerLocked() {
        guard self.retryTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: self.workQueue)
        let intervalMs = max(10, Int(self.retryInterval * 1000))
        timer.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(min(100, intervalMs / 4))
        )
        timer.setEventHandler { [weak self] in
            guard let self, self.isPendingRestore else {
                self?.stopRetryTimerLocked()
                return
            }
            self.deactivateLocked(triggerSleepIfLidClosed: self.pendingSleepIfLidClosed)
            self.notifyChange()
        }
        timer.resume()
        self.retryTimer = timer
    }

    private func stopRetryTimerLocked() {
        self.retryTimer?.cancel()
        self.retryTimer = nil
    }

    private func startUndockGraceTimerLocked() {
        self.stopUndockGraceTimerLocked()
        guard self.undockGraceMaxChecks > 0 else { return }
        self.undockGraceRemaining = self.undockGraceMaxChecks
        let timer = DispatchSource.makeTimerSource(queue: self.workQueue)
        let intervalMs = max(10, Int(self.undockGraceInterval * 1000))
        timer.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(min(100, intervalMs / 4))
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.backend.externalPowerIsConnected() || !self.backend.isLidClosed() || self.ownsSystemSleepDisable {
                self.stopUndockGraceTimerLocked()
                return
            }
            if !self.backend.hasExternalDisplay() {
                self.stopUndockGraceTimerLocked()
                if case .failure(let err) = self.backend.triggerClamshellSleepNow() {
                    self.setLastErrorState(err)
                    self.notifyChange()
                }
                return
            }
            self.undockGraceRemaining -= 1
            if self.undockGraceRemaining <= 0 {
                self.stopUndockGraceTimerLocked()
            }
        }
        timer.resume()
        self.undockGraceTimer = timer
    }

    private func stopUndockGraceTimerLocked() {
        self.undockGraceTimer?.cancel()
        self.undockGraceTimer = nil
        self.undockGraceRemaining = 0
    }

    private func beginActivityIfNeeded() {
        guard self.activityToken == nil else { return }
        // Prevent App Nap & timer coalescing from delaying the 4s heartbeat past the 15s daemon lease.
        self.activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "Maintain lid-sleep guard daemon heartbeat while on external power"
        )
    }

    private func endActivityIfHeld() {
        guard let token = self.activityToken else { return }
        ProcessInfo.processInfo.endActivity(token)
        self.activityToken = nil
    }

    private func ensureAssertion() {
        guard self.assertionID == 0 else { return }
        switch self.backend.createPreventSystemSleepAssertion(reason: localizedString("Prevent sleep when lid is closed")) {
        case .success(let id):
            self.assertionID = id
        case .failure(let err):
            error("Failed to create companion idle-sleep assertion: \(err)")
        }
    }

    private func releaseAssertionIfHeld() {
        guard self.assertionID != 0 else { return }
        let result = self.backend.releaseAssertion(self.assertionID)
        if result != kIOReturnSuccess {
            error("Failed to release lid sleep-prevention assertion: IOReturn \(result)")
        }
        self.assertionID = 0
    }

    deinit {
        self.monitorTimer?.cancel()
        self.monitorTimer = nil
        self.retryTimer?.cancel()
        self.retryTimer = nil
        self.undockGraceTimer?.cancel()
        self.undockGraceTimer = nil
        if let observer = self.wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            self.wakeObserver = nil
        }
        if let runLoop = self.loop, let source = self.source {
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            self.source = nil
            self.loop = nil
        }
        self.deactivateLocked(triggerSleepIfLidClosed: false)
    }
}

// MARK: - compact portal (status bar)

internal class PowerFlowPortal: NSStackView {
    private let headerHeight: CGFloat = 22
    private let barHeight: CGFloat = 16
    private let heroHeight: CGFloat = 60

    internal var onResize: (() -> Void)?
    // false when there is neither a battery nor any power sensor data
    internal private(set) var available: Bool = true

    private let titleField = NSTextField(labelWithString: localizedString("System Overview"))
    private let statusChip = PowerChip()
    private let healthField = NSTextField(labelWithString: "")
    private let lidSleepChip = PowerChip()
    private let lidSleepButton = NSButton()
    private let lidSleepController = LidSleepController()
    private let levelBar = BatteryLevelBar()
    private let infoField = NSTextField(labelWithString: "")
    private let totalField = NSTextField(labelWithString: "–")
    private let sourceField = NSTextField(labelWithString: "")
    private let adapterIcon = NSImageView()
    private let adapterField = NSTextField(labelWithString: "")
    private let breakdown = PowerBreakdownView()
    private let heroGrid = NSGridView()

    private var refreshTimer: Timer?
    private var topTicker: Int = 0
    private var topIsRunning: Bool = false
    // Honcho (self-hosted memory system) was retired 2026-09-08: its API,
    // launchd jobs and deriver are gone, so the status pill, the expandable
    // detail strip and the 15s poller were removed from this header.
    private var heightConstraint: NSLayoutConstraint?
    // EMA state for battery watts: raw Amperage×Voltage samples are instantaneous
    // and jittery (2-3x PSTR at times); smooth them to the same time scale as the
    // SMC power rails so the reading roughly conserves energy.
    private var batteryWattsEMA: Double? = nil
    private var adapterInEMA: Double? = nil
    private var topProcessName: String?
    private var topProcessUsage: Double = 0

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Constants.Popup.width, height: 0))

        self.wantsLayer = true
        self.applyCardStyle()

        self.orientation = .vertical
        self.distribution = .fill
        self.alignment = .width
        self.spacing = 10
        self.edgeInsets = NSEdgeInsets(top: 13, left: 16, bottom: 13, right: 16)

        self.titleField.font = Design.labelMediumFont
        self.titleField.textColor = Design.titleColor

        let header = NSStackView()
        header.orientation = .horizontal
        header.distribution = .fill
        header.alignment = .centerY
        header.spacing = 6
        header.heightAnchor.constraint(equalToConstant: self.headerHeight).isActive = true

        // native macOS section-header: small colored bolt icon + 11pt medium title
        let boltIcon = NSImageView()
        boltIcon.image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)
        boltIcon.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        boltIcon.contentTintColor = .systemYellow
        boltIcon.setContentHuggingPriority(.required, for: .horizontal)
        header.addArrangedSubview(boltIcon)
        header.addArrangedSubview(self.titleField)
        header.addArrangedSubview(NSView())
        self.lidSleepChip.isHidden = true
        header.addArrangedSubview(self.lidSleepChip)
        header.addArrangedSubview(self.statusChip)
        self.lidSleepButton.image = NSImage(systemSymbolName: "moon.zzz.fill", accessibilityDescription: localizedString("Prevent sleep when lid is closed"))
        self.lidSleepButton.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        self.lidSleepButton.contentTintColor = Design.secondaryTextColor
        self.lidSleepButton.isBordered = false
        self.lidSleepButton.focusRingType = .none
        self.lidSleepButton.setButtonType(.toggle)
        self.lidSleepButton.target = self
        self.lidSleepButton.action = #selector(self.toggleLidSleep)
        self.lidSleepButton.isEnabled = false
        self.lidSleepButton.widthAnchor.constraint(equalToConstant: 22).isActive = true
        self.lidSleepButton.setAccessibilityLabel(localizedString("Prevent sleep when lid is closed"))
        self.lidSleepButton.toolTip = localizedString("Available on external power only")
        header.addArrangedSubview(self.lidSleepButton)
        header.addArrangedSubview(self.headerButton(symbol: "chart.bar.fill", tooltip: localizedString("Open Activity Monitor"), action: #selector(self.openActivityMonitor)))
        header.addArrangedSubview(self.headerButton(symbol: "gearshape", tooltip: localizedString("Open module"), action: #selector(self.openCombinedSettings)))
        self.addArrangedSubview(header)

        NotificationCenter.default.addObserver(self, selector: #selector(self.handleApplicationWillTerminate), name: NSApplication.willTerminateNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.handleCombinedModuleToggle), name: .toggleOneView, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.handleAutoLidSleepPreferenceChange), name: .autoLidSleepPreference, object: nil)

        self.lidSleepController.onChange = { [weak self] in
            guard let self else { return }
            self.updateLidSleepUI(externalPowerAvailable: self.lidSleepController.externalPowerIsConnected())
        }
        if Store.shared.bool(key: "CombinedModules", defaultValue: false) {
            self.lidSleepController.startMonitoring()
        }

        // Hero body: a large total-power readout, battery state, then a live
        // component breakdown. The unequal visual weights make the card read
        // as a system overview instead of another full-width progress row.
        let summary = NSStackView()
        summary.orientation = .vertical
        summary.alignment = .leading
        summary.spacing = 0
        let summaryLabel = NSTextField(labelWithString: localizedString("System Power"))
        summaryLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        summaryLabel.textColor = Design.secondaryTextColor
        self.totalField.font = NSFont.monospacedDigitSystemFont(ofSize: 25, weight: .semibold)
        self.totalField.textColor = .labelColor
        self.sourceField.font = .systemFont(ofSize: 10.5, weight: .regular)
        self.sourceField.textColor = Design.secondaryTextColor
        // charger input readout: "外接电源 · ⚡25.3 W", monospaced digits so the
        // live wattage doesn't jitter horizontally; green while charging
        self.adapterIcon.image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: localizedString("Charger input power"))
        self.adapterIcon.symbolConfiguration = .init(pointSize: 8, weight: .bold)
        self.adapterIcon.contentTintColor = .systemGreen
        self.adapterField.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        self.adapterField.textColor = .systemGreen
        self.adapterField.setAccessibilityLabel(localizedString("Charger input power"))
        let sourceRow = NSStackView(views: [self.sourceField, self.adapterIcon, self.adapterField])
        sourceRow.orientation = .horizontal
        sourceRow.alignment = .centerY
        sourceRow.spacing = 3
        summary.addArrangedSubview(summaryLabel)
        summary.addArrangedSubview(self.totalField)
        summary.addArrangedSubview(sourceRow)

        let battery = NSStackView()
        battery.orientation = .vertical
        battery.alignment = .width
        battery.spacing = 7
        let batteryLabel = NSTextField(labelWithString: localizedString("Battery"))
        batteryLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        batteryLabel.textColor = Design.secondaryTextColor
        // battery health belongs to the battery column, not the card header
        self.healthField.font = .systemFont(ofSize: 10.5, weight: .regular)
        self.healthField.textColor = Design.mutedTextColor
        self.healthField.alignment = .right
        self.healthField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let batteryHeader = NSStackView(views: [batteryLabel, NSView(), self.healthField])
        batteryHeader.orientation = .horizontal
        batteryHeader.alignment = .firstBaseline
        battery.addArrangedSubview(batteryHeader)
        self.levelBar.heightAnchor.constraint(equalToConstant: self.barHeight).isActive = true
        battery.addArrangedSubview(self.levelBar)
        self.infoField.font = .systemFont(ofSize: 10.5, weight: .regular)
        self.infoField.textColor = Design.secondaryTextColor
        self.infoField.lineBreakMode = .byTruncatingTail
        battery.addArrangedSubview(self.infoField)
        self.heroGrid.addRow(with: [summary, PowerDivider(), battery, PowerDivider(), self.breakdown])
        self.heroGrid.columnSpacing = 14
        self.heroGrid.rowSpacing = 0
        self.heroGrid.row(at: 0).height = self.heroHeight
        self.heroGrid.row(at: 0).yPlacement = .center
        for index in 0..<self.heroGrid.numberOfColumns {
            self.heroGrid.column(at: index).xPlacement = .fill
        }
        self.addArrangedSubview(self.heroGrid)

        let height = self.edgeInsets.top + self.edgeInsets.bottom
            + self.headerHeight + self.heroHeight + self.spacing
        self.heightConstraint = self.heightAnchor.constraint(equalToConstant: height)
        self.heightConstraint?.isActive = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        self.lidSleepController.stopMonitoring()
        self.lidSleepController.disable()
    }

    public override func updateLayer() {
        self.applyCardStyle()
    }

    private func headerButton(symbol: String, tooltip: String, action: Selector) -> NSButton {
        let button = NSButton()
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        button.contentTintColor = Design.secondaryTextColor
        button.isBordered = false
        button.focusRingType = .none
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.widthAnchor.constraint(equalToConstant: 22).isActive = true
        return button
    }

    @objc private func openActivityMonitor() {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") else { return }
        NSWorkspace.shared.open([], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func openCombinedSettings() {
        NotificationCenter.default.post(name: .toggleSettings, object: nil, userInfo: ["module": localizedString("System Overview")])
    }

    @objc private func handleApplicationWillTerminate() {
        self.lidSleepController.stopMonitoring()
        self.lidSleepController.disable()
    }

    @objc private func handleCombinedModuleToggle(_ notification: Notification) {
        guard notification.userInfo?["module"] == nil else { return }
        if Store.shared.bool(key: "CombinedModules", defaultValue: false) {
            self.lidSleepController.startMonitoring()
        } else {
            self.lidSleepController.stopMonitoring()
            self.lidSleepController.disable()
            self.updateLidSleepUI(externalPowerAvailable: false)
        }
    }

    @objc private func handleAutoLidSleepPreferenceChange() {
        self.lidSleepController.applyPreferenceChange()
        self.updateLidSleepUI(externalPowerAvailable: self.lidSleepController.externalPowerIsConnected())
    }

    @objc private func toggleLidSleep() {
        let canToggleOff = self.lidSleepController.isEnabled || self.lidSleepController.isPendingRestore
        guard canToggleOff || self.lidSleepController.externalPowerIsConnected() else { return }
        self.lidSleepController.userToggle()
        self.updateLidSleepUI(externalPowerAvailable: self.lidSleepController.externalPowerIsConnected())
    }

    private func updateLidSleepUI(externalPowerAvailable: Bool) {
        let enabled = self.lidSleepController.isEnabled
        let pendingRestore = self.lidSleepController.isPendingRestore
        self.lidSleepButton.isEnabled = externalPowerAvailable || enabled || pendingRestore
        self.lidSleepButton.state = enabled ? .on : .off
        self.lidSleepButton.contentTintColor = pendingRestore
            ? .systemRed
            : (enabled
                ? .systemGreen
                : (externalPowerAvailable ? Design.secondaryTextColor : NSColor.tertiaryLabelColor))

        if pendingRestore {
            let text = localizedString("Lid sleep restore failed")
            self.lidSleepButton.toolTip = text
            self.lidSleepButton.setAccessibilityLabel(text)
            self.lidSleepChip.set(text: text, symbol: "exclamationmark.triangle.fill", color: .systemRed)
            self.lidSleepChip.isHidden = false
        } else if enabled {
            self.lidSleepButton.toolTip = localizedString("Allow sleep when lid is closed")
            self.lidSleepButton.setAccessibilityLabel(localizedString("Allow sleep when lid is closed"))
            self.lidSleepChip.set(text: localizedString("Lid sleep prevention active"), symbol: "moon.zzz.fill", color: .systemGreen)
            self.lidSleepChip.isHidden = false
        } else if let err = self.lidSleepController.lastError {
            let chipText: String
            let tipText: String
            switch err {
            case .authorizationRequired:
                chipText = localizedString("Lid sleep setup required")
                tipText = localizedString("Lid sleep setup tooltip")
            case .externallyControlled:
                chipText = localizedString("Lid sleep external control")
                tipText = chipText
            case .watchdogFailed:
                chipText = localizedString("Lid sleep watchdog failed")
                tipText = chipText
            case .sleepNowFailed:
                chipText = localizedString("Lid sleep sleepnow failed")
                tipText = chipText
            case .verificationFailed:
                chipText = localizedString("Lid sleep state unknown")
                tipText = chipText
            default:
                chipText = localizedString("Sleep prevention unavailable")
                tipText = chipText
            }
            self.lidSleepButton.toolTip = tipText
            self.lidSleepButton.setAccessibilityLabel(tipText)
            self.lidSleepChip.set(text: chipText, symbol: "exclamationmark.triangle.fill", color: .systemOrange)
            self.lidSleepChip.isHidden = false
        } else {
            self.lidSleepButton.toolTip = externalPowerAvailable
                ? localizedString("Prevent sleep when lid is closed")
                : localizedString("Available on external power only")
            self.lidSleepButton.setAccessibilityLabel(self.lidSleepButton.toolTip ?? "")
            self.lidSleepChip.isHidden = true
        }
    }

    private var widthConstraint: NSLayoutConstraint?

    internal func setWidth(_ width: CGFloat) {
        // frames are advisory under NSStackView layout; pin an explicit
        // constraint like the other cards or the hero collapses to its
        // fitting width
        self.widthConstraint?.isActive = false
        self.widthConstraint = self.widthAnchor.constraint(equalToConstant: width)
        self.widthConstraint?.isActive = true

        // Explicit 20 / 34 / 46 composition. NSGridView owns the widths, so
        // AppKit cannot center the intrinsic content and leave a blank lead-in.
        let gaps = self.heroGrid.columnSpacing * 4
        let dividers: CGFloat = 2
        let content = max(width - self.edgeInsets.left - self.edgeInsets.right - gaps - dividers, 0)
        let summary = content * 0.22
        let battery = content * 0.36
        self.heroGrid.column(at: 0).width = summary
        self.heroGrid.column(at: 1).width = 1
        self.heroGrid.column(at: 2).width = battery
        self.heroGrid.column(at: 3).width = 1
        self.heroGrid.column(at: 4).width = max(content - summary - battery, 0)
    }

    internal func start() {
        if Store.shared.bool(key: "CombinedModules", defaultValue: false) {
            self.lidSleepController.syncWithPowerState()
        }
        self.refresh()
        self.refreshTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        timer.tolerance = 0.5
        self.refreshTimer = timer
    }

    internal func stop() {
        self.refreshTimer?.invalidate()
        self.refreshTimer = nil
    }

    // MARK: - data

    private func sensorsPortal() -> CombinedSensorsPortal? {
        guard let m = modules.first(where: { $0.name == "Sensors" && $0.enabled }) else { return nil }
        return m.portal as? CombinedSensorsPortal
    }

    private func refresh() {
        var model = PowerFlowModel()
        self.readBattery(into: &model)

        // smooth battery watts with an EMA (~10 s time constant at a 2 s tick);
        // reset when the flow direction flips (charge <-> discharge)
        let rawWatts = model.batteryWatts
        if let ema = self.batteryWattsEMA, ema * rawWatts >= 0 {
            self.batteryWattsEMA = 0.3 * rawWatts + 0.7 * ema
        } else {
            self.batteryWattsEMA = rawWatts
        }
        model.batteryWatts = self.batteryWattsEMA ?? rawWatts

        // the telemetry input jumps between PD operating points as load changes;
        // smooth it with the same EMA so the readout doesn't flicker
        if let raw = model.adapterIn {
            if let ema = self.adapterInEMA, ema * raw >= 0 {
                self.adapterInEMA = 0.3 * raw + 0.7 * ema
            } else {
                self.adapterInEMA = raw
            }
            model.adapterIn = self.adapterInEMA
        } else {
            self.adapterInEMA = nil
        }

        if let flow = self.sensorsPortal()?.lastPowerFlow {
            model.systemTotal = flow.systemTotal
            model.dcIn = flow.dcIn
            model.cpu = flow.cpu
            model.gpu = flow.gpu
            model.display = flow.display
            // the IOReport energy-model CPU channel is dead on M5 (macOS 27):
            // fall back to the SMC supply rails when a reading is missing/zero
            if (model.cpu ?? 0) < 0.05, let rail = flow.cpuRail { model.cpu = rail }
            if (model.gpu ?? 0) < 0.05, let rail = flow.gpuRail { model.gpu = rail }
        }

        let wasAvailable = self.available
        self.available = model.hasBattery || model.systemTotal != nil
        if self.available != wasAvailable {
            self.isHidden = !self.available
            self.onResize?()
        }
        self.updateLidSleepUI(externalPowerAvailable: self.lidSleepController.externalPowerIsConnected())
        guard self.available else { return }

        self.updateChips(model)
        self.levelBar.update(model)
        self.levelBar.isHidden = !model.hasBattery
        self.totalField.stringValue = model.system > 0.05 ? self.watts(model.system) : "–"
        self.sourceField.stringValue = model.externalConnected
            ? localizedString("External Power")
            : localizedString("On battery")
        if model.externalConnected, let input = model.adapterInput {
            // show the negotiated PD tier next to the live draw: "⚡13.7 / 40 W"
            self.adapterField.stringValue = model.acRatedWatts > 0
                ? String(format: "%.1f / %d W", input, model.acRatedWatts)
                : self.watts(input)
            self.adapterIcon.isHidden = false
            self.adapterField.isHidden = false
            let tint = model.isCharging ? NSColor.systemGreen : Design.secondaryTextColor
            self.adapterField.textColor = tint
            self.adapterIcon.contentTintColor = tint
            let tip = self.adapterTooltip(model)
            self.sourceField.toolTip = tip
            self.adapterIcon.toolTip = tip
            self.adapterField.toolTip = tip
        } else {
            self.adapterField.stringValue = ""
            self.adapterIcon.isHidden = true
            self.adapterField.isHidden = true
            self.sourceField.toolTip = nil
        }
        self.breakdown.update(model)
        self.updateInfo(model)

        // A full-process CPU sample is the most expensive refresh in this card.
        // Every eighth tick (~16s) is enough for a tooltip and avoids doing it
        // while the user is just glancing at the live power values.
        if self.topTicker % 8 == 0 { self.sampleTopProcesses() }
        self.topTicker += 1
    }

    private func updateInfo(_ model: PowerFlowModel) {
        // The caption belongs to the battery, not the system total above.
        if !model.hasBattery {
            self.infoField.stringValue = "—"
        } else if model.charge > 0.1 {
            self.infoField.stringValue = localizedString("Overview battery charging", self.watts(model.charge))
        } else if model.discharge > 0.1 {
            self.infoField.stringValue = localizedString("Overview battery discharging", self.watts(model.discharge))
        } else {
            self.infoField.stringValue = localizedString(model.isCharged ? "Fully charged" : "Overview battery idle")
        }
        if let name = self.topProcessName, self.topProcessUsage >= 1 {
            self.infoField.toolTip = "\(name) · CPU \(String(format: "%.0f%%", self.topProcessUsage))"
        } else {
            self.infoField.toolTip = nil
        }
    }

    /// Details behind the charger readout: PD rating and the wall-side estimate
    /// (DC input plus the charger's own conversion loss).
    private func adapterTooltip(_ model: PowerFlowModel) -> String? {
        var parts: [String] = []
        if model.acRatedWatts > 0 {
            parts.append(localizedString("Charger rated %0 W", "\(model.acRatedWatts)"))
        }
        if let wall = model.wallInput, let loss = model.adapterLoss {
            parts.append(localizedString("Wall-side input ≈ %0 W (conversion loss %1 W)", String(format: "%.1f", wall), String(format: "%.1f", loss)))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private func readBattery(into model: inout PowerFlowModel) {
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(snapshot).takeRetainedValue() as [CFTypeRef]
        // Desktop Macs report no internal battery (and a UPS is not one), so
        // decide "on external power" from the providing source, not from the
        // battery description loop.
        model.externalConnected = Self.isOnExternalPower(snapshot)
        for ps in sources {
            guard let desc = IOPSGetPowerSourceDescription(snapshot, ps).takeUnretainedValue() as? [String: Any] else { continue }
            if let type = desc[kIOPSTypeKey] as? String, type != kIOPSInternalBatteryType { continue }
            model.hasBattery = true
            model.level = Double(desc[kIOPSCurrentCapacityKey] as? Int ?? 0) / 100
            model.isCharging = desc[kIOPSIsChargingKey] as? Bool ?? false
            model.isCharged = desc[kIOPSIsChargedKey] as? Bool ?? false
            model.optimizedCharging = desc["Optimized Battery Charging Engaged"] as? Int == 1
            model.timeToEmpty = desc[kIOPSTimeToEmptyKey] as? Int ?? 0
            model.timeToFull = desc[kIOPSTimeToFullChargeKey] as? Int ?? 0
        }

        if let details = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] {
            model.acRatedWatts = details[kIOPSPowerAdapterWattsKey] as? Int ?? 0
        }

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if service != 0 {
            defer { IOObjectRelease(service) }
            func intProp(_ key: String) -> Int? {
                guard let raw = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0) else { return nil }
                return raw.takeRetainedValue() as? Int
            }
            if let amperage = intProp("Amperage"), let voltage = intProp("Voltage") {
                model.batteryWatts = Double(amperage) * Double(voltage) / 1_000_000 // mA x mV -> W
            }
            // macOS 27 power telemetry: SystemPowerIn (mW) is the total DC input
            // drawn from the charger — system load plus whatever the battery is
            // taking; AdapterEfficiencyLoss (mW) is the charger's own heat, so
            // wall-side input ≈ SystemPowerIn + loss. PDTR never fills in here.
            if let raw = IORegistryEntryCreateCFProperty(service, "PowerTelemetryData" as CFString, kCFAllocatorDefault, 0),
               let telemetry = raw.takeRetainedValue() as? [String: Any] {
                if let powerIn = telemetry["SystemPowerIn"] as? Int, powerIn > 0 {
                    model.adapterIn = Double(powerIn) / 1_000
                }
                if let loss = telemetry["AdapterEfficiencyLoss"] as? Int, loss > 0 {
                    model.adapterLoss = Double(loss) / 1_000
                }
            }
            // macOS 27 reports "(no estimate)" via IOPS, so the keys above read 0;
            // the battery gas gauge still computes smoothed averages — fall back to them.
            // 65535 (0xFFFF) is the gauge's "invalid" placeholder.
            if model.timeToEmpty <= 0, let t = intProp("AvgTimeToEmpty"), t > 0, t < 65535 {
                model.timeToEmpty = t
            }
            if model.timeToFull <= 0, let t = intProp("AvgTimeToFull"), t > 0, t < 65535 {
                model.timeToFull = t
            }
            // Apple Silicon reports capacities inside BatteryData (in mAh);
            // the top-level MaxCapacity is just a percentage there.
            // Health uses FullChargeCapacity (actual full-charge), not the
            // optimistic NominalChargeCapacity.
            if let raw = IORegistryEntryCreateCFProperty(service, "BatteryData" as CFString, kCFAllocatorDefault, 0),
               let data = raw.takeRetainedValue() as? [String: Any],
               let full = data["FullChargeCapacity"] as? Int,
               let design = data["DesignCapacity"] as? Int, design > 0 {
                model.health = Int((Double(full * 100) / Double(design)).rounded())
            } else if let maxCap = intProp("AppleRawMaxCapacity"),
                      let design = intProp("DesignCapacity"), design > 0, maxCap > 100 {
                model.health = Int((Double(maxCap * 100) / Double(design)).rounded())
            }
        }
    }

    /// True on AC (including desktop Macs without a battery); false on the
    /// internal battery or a UPS running on its battery.
    static func isOnExternalPower(_ snapshot: CFTypeRef? = nil) -> Bool {
        let info = snapshot ?? IOPSCopyPowerSourcesInfo().takeRetainedValue()
        guard let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else {
            return true
        }
        return type == kIOPMACPowerKey
    }

    private func updateChips(_ model: PowerFlowModel) {
        guard model.hasBattery else {
            self.statusChip.isHidden = true
            self.healthField.isHidden = true
            return
        }

        var text: String
        var color: NSColor = .systemGray
        var symbol: String = "powerplug.fill"
        var minutes: Int = 0

        if !model.externalConnected {
            text = localizedString("On battery")
            symbol = "battery.100"
            color = model.level > 0.15 ? .systemGray : .systemRed
            minutes = model.timeToEmpty
        } else if model.isCharging {
            text = localizedString("Charging")
            symbol = "bolt.fill"
            color = .systemGreen
            minutes = model.timeToFull
        } else if model.isCharged || model.level >= 1 {
            text = localizedString("Fully charged")
        } else if model.optimizedCharging {
            text = localizedString("On hold")
        } else {
            text = localizedString("Plugged in")
        }

        if minutes > 0 {
            text += " · " + Double(minutes * 60).printSecondsToHoursMinutesSeconds(short: true)
        }
        self.statusChip.set(text: text, symbol: symbol, color: color)
        self.statusChip.isHidden = false

        if let health = model.health {
            self.healthField.stringValue = "\(localizedString("Health")) \(health)%"
            self.healthField.textColor = health >= 80 ? Design.mutedTextColor : .systemOrange
            self.healthField.isHidden = false
        } else {
            self.healthField.isHidden = true
        }
    }

    // MARK: - top processes

    private func sampleTopProcesses() {
        guard !self.topIsRunning else { return }
        self.topIsRunning = true

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let list = PowerFlowPortal.readTopProcesses(count: 1)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.topIsRunning = false
                if let p = list.first, p.usage >= 1.0 {
                    self.topProcessName = p.name
                    self.topProcessUsage = p.usage
                } else {
                    self.topProcessName = nil
                    self.topProcessUsage = 0
                }
            }
        }
    }

    /// Top processes by CPU%, sampled via libproc (proc_pid_rusage) instead of
    /// forking `top`. Two samples 200 ms apart on this background thread, then
    /// the CPU-time delta is converted to a percentage of one core. This avoids
    /// the 3-8 % CPU spike that `top -l 2` caused every 6 seconds.
    static private func readTopProcesses(count: Int) -> [TopProcess] {
        let pidCount = proc_listallpids(nil, 0)
        guard pidCount > 0 else { return [] }
        // proc_listallpids() takes the buffer size in BYTES (passing the pid
        // count sampled only a quarter of the processes); leave headroom for
        // processes spawned between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(pidCount) + 64)
        let actualCount = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard actualCount > 0 else { return [] }

        let all = Array(pids.prefix(min(Int(actualCount), pids.count)))
        let intervalNs: Double = 200_000_000 // 200 ms
        // ri_user_time / ri_system_time are mach absolute-time ticks, which on
        // Apple Silicon are 125/3 ns each, not nanoseconds.
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let tickNs: Double = timebase.denom == 0 ? 1 : Double(timebase.numer) / Double(timebase.denom)

        func cpuTime(_ pid: pid_t) -> UInt64? {
            var usage = rusage_info_current()
            let result = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: (rusage_info_t?.self), capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0)
                }
            }
            return result == -1 ? nil : usage.ri_user_time + usage.ri_system_time
        }

        var t1: [pid_t: UInt64] = [:]
        for pid in all { if let v = cpuTime(pid) { t1[pid] = v } }

        usleep(200_000) // 200 ms — far cheaper than top's multi-second run

        var deltas: [(pid: pid_t, pct: Double)] = []
        for pid in all {
            guard let a = t1[pid], let b = cpuTime(pid) else { continue }
            let delta = b > a ? Double(b - a) * tickNs : 0
            deltas.append((pid, delta / intervalNs * 100))
        }
        deltas.sort { $0.pct > $1.pct }

        return deltas.prefix(count).map { d in
            var name = "pid \(d.pid)"
            if let app = NSRunningApplication(processIdentifier: d.pid), let n = app.localizedName {
                name = n
            }
            return TopProcess(pid: Int(d.pid), name: name, usage: d.pct)
        }
    }

    private func watts(_ value: Double) -> String {
        String(format: "%.1f W", value)
    }
}

// MARK: - hero details

private final class PowerDivider: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer?.backgroundColor = Design.divider.cgColor
        self.widthAnchor.constraint(equalToConstant: 1).isActive = true
        self.heightAnchor.constraint(equalToConstant: 44).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }
}

private final class PowerBreakdownView: NSStackView {
    private var values: [NSTextField] = []

    init() {
        super.init(frame: .zero)
        self.orientation = .horizontal
        self.alignment = .centerY
        self.distribution = .fillEqually
        self.spacing = 12

        let items: [(String, String, NSColor)] = [
            ("CPU", "cpu", .systemBlue),
            ("GPU", "square.grid.3x3.fill", .systemPurple),
            (localizedString("Display"), "display", .systemTeal),
            (localizedString("Other"), "ellipsis.circle", .systemGray)
        ]
        for item in items {
            let cell = NSStackView()
            cell.orientation = .vertical
            cell.alignment = .leading
            cell.spacing = 2

            let header = NSStackView()
            header.orientation = .horizontal
            header.alignment = .centerY
            header.spacing = 4
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: item.1, accessibilityDescription: item.0)
            icon.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
            icon.contentTintColor = item.2
            let label = NSTextField(labelWithString: item.0)
            label.font = .systemFont(ofSize: 10.5, weight: .medium)
            label.textColor = Design.secondaryTextColor
            header.addArrangedSubview(icon)
            header.addArrangedSubview(label)

            let value = NSTextField(labelWithString: "–")
            value.font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
            value.textColor = .labelColor
            cell.addArrangedSubview(header)
            cell.addArrangedSubview(value)
            self.values.append(value)
            self.addArrangedSubview(cell)
        }
    }

    required init(coder: NSCoder) { fatalError("init(coder:)") }

    func update(_ model: PowerFlowModel) {
        let readings = [model.cpu, model.gpu, model.display, model.others]
        for (index, reading) in readings.enumerated() where index < self.values.count {
            let text: String
            if let value = reading, value > 0.01 {
                text = String(format: "%.1fW", value)
            } else {
                text = "–"
            }
            guard self.values[index].stringValue != text else { continue }
            self.values[index].stringValue = text
        }
    }
}

// MARK: - chip

private class PowerChip: NSStackView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)

        self.orientation = .horizontal
        self.alignment = .centerY
        self.spacing = 4
        self.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        self.wantsLayer = true
        self.layer?.cornerRadius = 8

        self.icon.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        self.label.font = NSFont.systemFont(ofSize: 10, weight: .medium)

        self.addArrangedSubview(self.icon)
        self.addArrangedSubview(self.label)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func set(text: String, symbol: String, color: NSColor) {
        self.icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: text)
        self.icon.contentTintColor = color
        self.label.stringValue = text
        self.label.textColor = color
        self.layer?.backgroundColor = color.withAlphaComponent(0.14).cgColor
    }
}

// MARK: - battery level bar

private class BatteryLevelBar: NSView {
    private var level: Double = 0
    private var charging: Bool = false
    private var limited: Bool = false

    func update(_ model: PowerFlowModel) {
        let level = max(0, min(model.level, 1))
        guard level != self.level || model.isCharging != self.charging || model.optimizedCharging != self.limited else { return }
        self.level = level
        self.charging = model.isCharging
        self.limited = model.optimizedCharging
        self.needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let w = self.bounds.width
        let h = self.bounds.height
        guard w > 20, h > 4 else { return }
        let radius = h / 2

        let track = NSBezierPath(roundedRect: self.bounds, xRadius: radius, yRadius: radius)
        Design.track.setFill()
        track.fill()

        let fillW = max(h, w * CGFloat(self.level))
        let color = self.level.batteryColorV2()
        let fill = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: fillW, height: h), xRadius: radius, yRadius: radius)

        // Native progress indicators use a quiet highlight rather than a neon
        // halo; the glass surface around the bar supplies the optical depth.
        let lighter = color.highlight(withLevel: 0.2) ?? color
        let grad = NSGradient(starting: color, ending: lighter)
        grad?.draw(in: fill, angle: 90)

        // optimized charging keeps the battery around 80%: mark that spot
        if self.limited {
            let x = w * 0.8
            let notch = NSBezierPath(rect: NSRect(x: x - 0.5, y: 1, width: 1.5, height: h - 2))
            NSColor.labelColor.withAlphaComponent(0.35).setFill()
            notch.fill()
        }

        // percent riding on the filled part
        let text = "\(Int((self.level * 100).rounded()))%"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let size = str.size()
        var x = fillW - size.width - 6
        var textColor = NSColor.white
        if x < 5 { // fill too small, draw next to it in the track
            x = fillW + 6
            textColor = Design.secondaryTextColor
        }
        let colored = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 9, weight: .bold),
            .foregroundColor: textColor
        ])
        colored.draw(at: NSPoint(x: x, y: (h - size.height) / 2))
    }
}
