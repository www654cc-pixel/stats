//
//  PowerFlowPortal.swift
//  Stats
//

import Cocoa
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

/// Keeps the current process from allowing ordinary system sleep while lid
/// sleep prevention is active. This is deliberately a process-scoped assertion
/// rather than a persistent `pmset` change, so quitting Stats restores normal
/// sleep. The controller monitors power even when the overview panel is hidden,
/// auto-enables on external power when the preference is on, and stays active
/// after the panel is closed so the user can shut the lid.
private final class LidSleepController {
    private var assertionID: IOPMAssertionID = 0
    private var powerMonitorTimer: Timer?
    private var source: CFRunLoopSource?
    private var loop: CFRunLoop?
    private var wakeObserver: NSObjectProtocol?
    private var isMonitoring = false
    // Manual off lasts only for the current AC session. Unplugging clears it
    // so the next plug-in can auto-enable again.
    private var userDisabledThisSession = false
    private(set) var isEnabled = false
    private(set) var lastError: IOReturn?
    var onChange: (() -> Void)?

    private var autoEnableOnExternalPower: Bool {
        Store.shared.bool(key: "CombinedModules_autoLidSleepOnExternalPower", defaultValue: true)
    }

    func startMonitoring() {
        guard !self.isMonitoring else {
            self.syncWithPowerState()
            return
        }

        let context = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        if let created = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let controller = Unmanaged<LidSleepController>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async {
                guard controller.isMonitoring else { return }
                controller.syncWithPowerState()
            }
        }, context) {
            let source = created.takeRetainedValue()
            self.source = source
            self.loop = CFRunLoopGetMain()
            CFRunLoopAddSource(self.loop, source, .commonModes)
        } else {
            // Fallback: still detect plug-in with the popup closed.
            let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
                self?.syncWithPowerState()
            }
            timer.tolerance = 1
            RunLoop.main.add(timer, forMode: .common)
            self.powerMonitorTimer = timer
        }

        self.wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.syncWithPowerState()
        }

        self.isMonitoring = true
        self.syncWithPowerState()
    }

    func stopMonitoring() {
        self.powerMonitorTimer?.invalidate()
        self.powerMonitorTimer = nil
        if let observer = self.wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            self.wakeObserver = nil
        }
        if let runLoop = self.loop, let source = self.source {
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
        }
        self.source = nil
        self.loop = nil
        self.isMonitoring = false
    }

    /// Re-evaluate the assertion from the current adapter state and preference.
    func syncWithPowerState() {
        let onPower = self.externalPowerIsConnected()
        if !onPower {
            self.userDisabledThisSession = false
            self.releaseAssertion()
            self.onChange?()
            return
        }

        // Auto-enable is about closing a laptop lid; a desktop Mac (no internal
        // battery) is always on AC and would otherwise never idle-sleep again.
        if self.autoEnableOnExternalPower && !self.userDisabledThisSession && Self.hasInternalBattery() {
            _ = self.takeAssertion()
        }
        self.onChange?()
    }

    /// The settings toggle was changed. Turning it on should enable now if
    /// the Mac is already on external power; turning it off only stops future
    /// auto-enabling and leaves a current assertion in place.
    func applyPreferenceChange() {
        if self.autoEnableOnExternalPower {
            self.userDisabledThisSession = false
        }
        self.syncWithPowerState()
    }

    /// Moon-button toggle for the current power session.
    func userToggle() {
        if self.isEnabled {
            self.userDisabledThisSession = true
            self.releaseAssertion()
        } else {
            self.userDisabledThisSession = false
            _ = self.takeAssertion()
        }
    }

    @discardableResult
    func enable() -> Bool {
        self.userDisabledThisSession = false
        return self.takeAssertion()
    }

    func disable() {
        self.releaseAssertion()
    }

    func externalPowerIsConnected() -> Bool {
        PowerFlowPortal.isOnExternalPower()
    }

    static func hasInternalBattery() -> Bool {
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(snapshot).takeRetainedValue() as [CFTypeRef]
        return sources.contains { source in
            let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any]
            return description?[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
        }
    }

    @discardableResult
    private func takeAssertion() -> Bool {
        guard !self.isEnabled else { return true }

        var newAssertionID: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            localizedString("Prevent sleep when lid is closed") as CFString,
            &newAssertionID
        )
        guard result == kIOReturnSuccess else {
            self.lastError = result
            error("Failed to create lid sleep-prevention assertion: IOReturn \(result)")
            return false
        }

        self.assertionID = newAssertionID
        self.isEnabled = true
        self.lastError = nil
        return true
    }

    private func releaseAssertion() {
        guard self.isEnabled else {
            self.lastError = nil
            return
        }

        let result = IOPMAssertionRelease(self.assertionID)
        if result != kIOReturnSuccess {
            error("Failed to release lid sleep-prevention assertion: IOReturn \(result)")
        }
        self.assertionID = 0
        self.isEnabled = false
        self.lastError = nil
    }

    deinit {
        self.stopMonitoring()
        self.releaseAssertion()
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
        guard self.lidSleepButton.isEnabled || self.lidSleepController.externalPowerIsConnected() else { return }
        self.lidSleepController.userToggle()
        self.updateLidSleepUI(externalPowerAvailable: self.lidSleepController.externalPowerIsConnected())
    }

    private func updateLidSleepUI(externalPowerAvailable: Bool) {

        let enabled = self.lidSleepController.isEnabled
        self.lidSleepButton.isEnabled = externalPowerAvailable
        self.lidSleepButton.state = enabled ? .on : .off
        self.lidSleepButton.contentTintColor = enabled
            ? .systemGreen
            : (externalPowerAvailable ? Design.secondaryTextColor : NSColor.tertiaryLabelColor)

        if enabled {
            self.lidSleepButton.toolTip = localizedString("Allow sleep when lid is closed")
            self.lidSleepButton.setAccessibilityLabel(localizedString("Allow sleep when lid is closed"))
            self.lidSleepChip.set(text: localizedString("Lid sleep prevention active"), symbol: "moon.zzz.fill", color: .systemGreen)
            self.lidSleepChip.isHidden = false
        } else if self.lidSleepController.lastError != nil {
            self.lidSleepButton.toolTip = localizedString("Sleep prevention unavailable")
            self.lidSleepButton.setAccessibilityLabel(localizedString("Sleep prevention unavailable"))
            self.lidSleepChip.set(text: localizedString("Sleep prevention unavailable"), symbol: "exclamationmark.triangle.fill", color: .systemOrange)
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
        self.updateLidSleepUI(externalPowerAvailable: model.externalConnected)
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
