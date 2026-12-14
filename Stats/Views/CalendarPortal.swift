//
//  CalendarPortal.swift
//  Stats
//
//  Full month calendar for the combined overview popup. Purely local: no
//  EventKit or permissions. A stable 6 x 7 grid always shows every day in the
//  month plus adjacent-month context, with festival markers and month paging.
//
//  Statutory holidays come from ChinaHolidayStore: days off carry a 休 badge
//  (the festival name on the first day of the run), shifted workdays a 班 one.
//

import Cocoa
import Kit

internal class CalendarPortal: NSStackView, NSPopoverDelegate {
    private var widthConstraint: NSLayoutConstraint?
    private var heightConstraint: NSLayoutConstraint?

    private let titleField = NSTextField(labelWithString: "")
    private let todayButton = NSButton()
    private let holidaysButton = NSButton()
    private let weekdayRow = NSStackView()
    private let gridStack = NSStackView()
    private let footerField = NSTextField(labelWithString: "")
    private let nextField = NSTextField(labelWithString: "")

    private var holidayPopover: NSPopover?
    private var holidayController: HolidayListViewController?
    private var remainingHolidays: [ChinaHolidayPeriod]? = nil // nil while the year's schedule loads

    private var cells: [DayCell] = []
    private var monthAnchor: Date = Date() // first day of the visible month
    private var renderedDay: Date? = nil    // last "today" the grid was rendered against
    private var selectedDate: Date? = nil   // day tapped by the user, shown in the footer

    // two text lines per day: the date on top, the holiday badge beneath it
    private let cellHeight: CGFloat = 30
    private let cellSpacing: CGFloat = 2
    private let rows: Int = 6              // stable full-month grid

    private var cal: Calendar { Calendar.current }

    private static let lunarCalendar: Calendar = {
        var c = Calendar(identifier: .chinese)
        c.timeZone = TimeZone.current
        return c
    }()

    // festival names are localization keys; resolved at render time
    private static let gregorianFestivals: [Int: [Int: [String]]] = [
        1: [1: ["New Year's Day"]],
        2: [14: ["Valentine's Day"]],
        3: [8: ["Women's Day"], 12: ["Arbor Day"]],
        4: [1: ["April Fools' Day"]],
        5: [1: ["Labour Day"], 4: ["Youth Day"]],
        6: [1: ["Children's Day"]],
        7: [1: ["CPC Founding Day"]],
        8: [1: ["Army Day"]],
        9: [10: ["Teachers' Day"]],
        10: [1: ["National Day"], 31: ["Halloween"]],
        12: [24: ["Christmas Eve"], 25: ["Christmas Day"]]
    ]

    private static let lunarFestivals: [Int: [Int: [String]]] = [
        1: [1: ["Spring Festival"], 15: ["Lantern Festival"]],
        5: [5: ["Dragon Boat Festival"]],
        7: [7: ["Qixi Festival"], 15: ["Ghost Festival"]],
        8: [15: ["Mid-Autumn Festival"]],
        9: [9: ["Double Ninth Festival"]],
        12: [8: ["Laba Festival"]]
    ]

    // the holiday dataset names its days in Chinese; reuse the festival keys
    private static let holidayNameKeys: [String: String] = [
        "元旦": "New Year's Day",
        "春节": "Spring Festival",
        "清明节": "Qingming Festival",
        "劳动节": "Labour Day",
        "端午节": "Dragon Boat Festival",
        "中秋节": "Mid-Autumn Festival",
        "国庆节": "National Day"
    ]

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Constants.Popup.width, height: 0))

        self.wantsLayer = true
        self.applyCardStyle()

        self.orientation = .vertical
        self.distribution = .fill
        self.alignment = .width
        self.spacing = 8
        self.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)

        // header: ‹ title › today
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        header.heightAnchor.constraint(equalToConstant: 24).isActive = true

        let prev = self.navButton("‹", tooltip: localizedString("Previous month"), action: #selector(self.goPrevWeek))
        let next = self.navButton("›", tooltip: localizedString("Next month"), action: #selector(self.goNextWeek))

        self.titleField.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        self.titleField.textColor = .labelColor
        self.titleField.alignment = .center

        self.todayButton.title = localizedString("Today")
        self.todayButton.bezelStyle = .inline
        self.todayButton.controlSize = .small
        self.todayButton.font = NSFont.systemFont(ofSize: 11)
        self.todayButton.target = self
        self.todayButton.action = #selector(self.goToday)
        self.todayButton.toolTip = localizedString("Back to today")

        self.holidaysButton.title = localizedString("Holiday list")
        self.holidaysButton.bezelStyle = .inline
        self.holidaysButton.controlSize = .small
        self.holidaysButton.font = NSFont.systemFont(ofSize: 11)
        self.holidaysButton.target = self
        self.holidaysButton.action = #selector(self.toggleHolidayList)
        self.holidaysButton.toolTip = localizedString("Holiday list tooltip")

        header.addArrangedSubview(prev)
        header.addArrangedSubview(self.titleField)
        header.addArrangedSubview(next)
        header.addArrangedSubview(NSView())
        header.addArrangedSubview(self.todayButton)
        header.addArrangedSubview(self.holidaysButton)
        self.addArrangedSubview(header)

        // weekday symbols row (respects the locale's first weekday)
        self.weekdayRow.orientation = .horizontal
        self.weekdayRow.distribution = .fillEqually
        self.weekdayRow.spacing = self.cellSpacing
        for i in 0..<7 {
            let idx = (self.cal.firstWeekday - 1 + i) % 7
            let label = NSTextField(labelWithString: self.cal.shortWeekdaySymbols[idx])
            label.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
            label.textColor = Design.mutedTextColor
            label.alignment = .center
            // fillEqually only stretches arranged views whose hugging priority
            // doesn't resist; text fields hug at 250, so lower it explicitly —
            // otherwise the whole row shrinks to its intrinsic width (the
            // pre-existing right-clumped header bug).
            label.setContentHuggingPriority(.defaultLow, for: .horizontal)
            self.weekdayRow.addArrangedSubview(label)
        }
        self.addArrangedSubview(self.weekdayRow)
        // belt and braces: pin the row to the card's content width
        self.weekdayRow.widthAnchor.constraint(equalTo: self.widthAnchor, constant: -(self.edgeInsets.left + self.edgeInsets.right)).isActive = true

        // 6 rows x 7 days always covers a complete Gregorian month.
        self.gridStack.orientation = .vertical
        self.gridStack.distribution = .fillEqually
        self.gridStack.spacing = self.cellSpacing
        for _ in 0..<self.rows {
            let row = NSStackView()
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.spacing = self.cellSpacing
            for _ in 0..<7 {
                let cell = DayCell()
                cell.heightAnchor.constraint(equalToConstant: self.cellHeight).isActive = true
                row.addArrangedSubview(cell)
                self.cells.append(cell)
            }
            self.gridStack.addArrangedSubview(row)
        }
        self.addArrangedSubview(self.gridStack)

        // footer: today's full date + festival on the left, the countdown to
        // the next statutory day off on the right
        self.footerField.font = NSFont.systemFont(ofSize: 10.5)
        self.footerField.textColor = Design.secondaryTextColor
        self.footerField.alignment = .left
        // the countdown keeps its natural width and truncates first; the date
        // on the left absorbs the slack
        self.footerField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        self.footerField.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        self.nextField.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        self.nextField.textColor = Design.holiday
        self.nextField.alignment = .right
        self.nextField.lineBreakMode = .byTruncatingTail
        self.nextField.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        self.nextField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.nextField.isHidden = true

        let footerRow = NSStackView(views: [self.footerField, self.nextField])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8
        self.addArrangedSubview(footerRow)

        // a schedule for a year the user pages into lands asynchronously
        NotificationCenter.default.addObserver(self, selector: #selector(self.holidaysDidChange),
                                               name: ChinaHolidayStore.didChange, object: nil)

        self.goToday()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        // A transient popover keeps its own window; release it here too in case
        // the panel is rebuilt while it is open.
        let popover = self.holidayPopover
        popover?.delegate = nil
        popover?.close()
        self.holidayController = nil
        self.holidayPopover = nil
        (self.window as? PopupWindow)?.locked = false
    }

    public override func updateLayer() {
        self.applyCardStyle()
    }

    internal func setSize(width: CGFloat, height: CGFloat?) {
        self.widthConstraint?.isActive = false
        self.widthConstraint = self.widthAnchor.constraint(equalToConstant: width)
        self.widthConstraint?.isActive = true
        self.heightConstraint?.isActive = false
        self.heightConstraint = height.map { self.heightAnchor.constraint(equalToConstant: $0) }
        self.heightConstraint?.isActive = true
    }

    // Called on appear and by the overview's slow UI tick while visible;
    // re-renders only when the calendar day has rolled over.
    internal func refresh() {
        let now = Date()
        // Re-ask for schedules that are still unknown (e.g. the first fetch
        // failed offline): ensure() is a no-op once known and honours its own
        // cooldown, and a successful load re-renders via holidaysDidChange.
        let visibleYear = self.cal.component(.year, from: self.monthAnchor)
        let aheadYear = self.cal.component(.year, from: self.cal.date(byAdding: .day, value: 45, to: now) ?? now)
        Set([visibleYear, self.cal.component(.year, from: now), aheadYear]).forEach {
            ChinaHolidayStore.shared.ensure(year: $0)
        }
        if self.renderedDay == nil || !self.cal.isDate(now, inSameDayAs: self.renderedDay!) {
            self.renderGrid()
        }
    }

    // MARK: - navigation

    @objc private func goPrevWeek() { self.shiftMonths(-1) }
    @objc private func goNextWeek() { self.shiftMonths(1) }
    @objc private func goToday() {
        self.selectedDate = nil
        self.monthAnchor = self.startOfMonth(Date())
        self.renderGrid()
    }

    private func shiftMonths(_ value: Int) {
        guard let shifted = self.cal.date(byAdding: .month, value: value, to: self.monthAnchor) else { return }
        self.monthAnchor = self.startOfMonth(shifted)
        self.renderGrid()
    }

    private func startOfMonth(_ date: Date) -> Date {
        let components = self.cal.dateComponents([.year, .month], from: date)
        return self.cal.date(from: components) ?? date
    }

    // start of the week containing `date`, aligned to the locale's first weekday
    private func startOfWeek(_ date: Date) -> Date {
        let comps = self.cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        return self.cal.date(from: comps) ?? date
    }

    // MARK: - rendering

    private func renderGrid() {
        let now = Date()
        self.renderedDay = now

        self.monthAnchor = self.startOfMonth(self.monthAnchor)
        let monthFmt = DateFormatter()
        monthFmt.setLocalizedDateFormatFromTemplate("yMMMM")
        self.titleField.stringValue = monthFmt.string(from: self.monthAnchor)

        let currentAnchor = self.startOfMonth(now)
        self.todayButton.isHidden = self.cal.isDate(self.monthAnchor, equalTo: currentAnchor, toGranularity: .month)

        let gridStart = self.startOfWeek(self.monthAnchor)

        var years: Set<Int> = []
        for (i, cell) in self.cells.enumerated() {
            guard let date = self.cal.date(byAdding: .day, value: i, to: gridStart) else { continue }
            years.insert(self.cal.component(.year, from: date))
            let isToday = self.cal.isDate(date, inSameDayAs: now)
            let isSelected = self.selectedDate.map { self.cal.isDate(date, inSameDayAs: $0) } ?? false
            let weekend = self.cal.isDateInWeekend(date)
            let inMonth = self.cal.isDate(date, equalTo: self.monthAnchor, toGranularity: .month)
            let festivals = self.festivals(for: date)
            let holiday = ChinaHolidayStore.shared.holiday(on: date)
            let labels = self.labels(for: date, festivals: festivals, holiday: holiday)
            cell.configure(
                date: date,
                day: self.cal.component(.day, from: date),
                inMonth: inMonth,
                isToday: isToday,
                isSelected: isSelected,
                weekend: weekend,
                // the badge already says the day is special; the dot is for
                // festivals the holiday schedule does not cover
                dot: !festivals.isEmpty && holiday == nil,
                badge: holiday.map { self.badge(for: $0, firstOfRun: self.startsRun(date, holiday: $0)) },
                offDay: holiday?.isOffDay ?? false,
                tooltip: labels.isEmpty ? nil : labels.joined(separator: ", "),
                onSelect: { [weak self] in self?.select($0) }
            )
        }

        // a year outside the bundled schedule is fetched in the background
        years.forEach { ChinaHolidayStore.shared.ensure(year: $0) }

        // footer: the selected day if any, otherwise today (with festivals)
        let fullFmt = DateFormatter()
        fullFmt.setLocalizedDateFormatFromTemplate("MEdEEE")
        var footer: String
        let shown = self.selectedDate ?? now
        if let selected = self.selectedDate, !self.cal.isDate(selected, inSameDayAs: now) {
            footer = fullFmt.string(from: selected)
        } else {
            footer = "\(localizedString("Today")) \(fullFmt.string(from: now))"
        }
        let shownLabels = self.labels(for: shown,
                                      festivals: self.festivals(for: shown),
                                      holiday: ChinaHolidayStore.shared.holiday(on: shown))
        if !shownLabels.isEmpty {
            footer += " · " + shownLabels.joined(separator: ", ")
        }
        self.footerField.stringValue = footer
        self.renderNextDaysOff(now)

        // The list is scoped to the current calendar year, independent of the
        // month being viewed. Queried on every render so a just-loaded schedule
        // or a day rollover reaches an open popover through the existing paths.
        self.remainingHolidays = ChinaHolidayStore.shared.remainingDaysOff(onOrAfter: now)
        if self.holidayPopover?.isShown == true {
            self.holidayController?.update(periods: self.remainingHolidays, now: now)
        }
    }

    // One countdown implementation for the footer and the list: a future run
    // counts down the gap in days; a run that already started counts what is
    // left of it (`days + gap`, where gap is negative or zero).
    fileprivate static func countdownLabel(names: [String], start: Date, days: Int, now: Date) -> (text: String, tooltip: String) {
        let calendar = Calendar.current
        let name = names.first.map { localizedString(CalendarPortal.holidayNameKeys[$0] ?? $0) } ?? ""
        let gap = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: start).day ?? 0
        let text = gap > 0
            ? localizedString("Holiday countdown", name, "\(gap)")
            : localizedString("Holiday remaining", name, "\(days + gap)")

        let fmt = DateFormatter()
        fmt.setLocalizedDateFormatFromTemplate("MMMd")
        return (text, localizedString("Holiday range", fmt.string(from: start), "\(days)"))
    }

    // countdown to the next statutory stretch of days off, relative to `now`
    private func nextDaysOffLabel(_ now: Date) -> (text: String, tooltip: String)? {
        guard let next = ChinaHolidayStore.shared.nextDaysOff(onOrAfter: now),
              !next.names.isEmpty else { return nil }
        return CalendarPortal.countdownLabel(names: next.names, start: next.start, days: next.days, now: now)
    }

    private func renderNextDaysOff(_ now: Date) {
        guard let label = self.nextDaysOffLabel(now) else {
            self.nextField.stringValue = ""
            self.nextField.isHidden = true
            return
        }
        self.nextField.stringValue = label.text
        self.nextField.toolTip = label.tooltip
        self.nextField.isHidden = false
    }

    // MARK: - remaining holidays popover

    @objc private func toggleHolidayList() {
        if self.holidayPopover?.isShown == true {
            self.closeHolidays()
            return
        }
        let controller = HolidayListViewController()
        controller.update(periods: self.remainingHolidays, now: Date())
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        self.holidayController = controller
        self.holidayPopover = popover
        (self.window as? PopupWindow)?.locked = true
        popover.show(relativeTo: self.holidaysButton.bounds, of: self.holidaysButton, preferredEdge: .maxY)
    }

    // Called by the enclosing dashboard when it disappears; the parent popup
    // must not stay locked after the list is gone.
    internal func closeHolidays() {
        guard let popover = self.holidayPopover else { return }
        popover.close()
        self.finishHolidayList()
    }

    func popoverDidClose(_ notification: Notification) {
        self.finishHolidayList()
    }

    private func finishHolidayList() {
        self.holidayController = nil
        self.holidayPopover?.delegate = nil
        self.holidayPopover = nil
        (self.window as? PopupWindow)?.locked = false
    }

    // tap on a day: highlight it and scroll the window so that week is visible
    private func select(_ date: Date) {
        self.selectedDate = date
        if !self.cal.isDate(date, equalTo: self.monthAnchor, toGranularity: .month) {
            self.monthAnchor = self.startOfMonth(date)
        }
        self.renderGrid()
    }

    private func navButton(_ title: String, tooltip: String, action: Selector) -> NSButton {
        let button = NSButton()
        button.title = title
        button.isBordered = false
        button.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        button.contentTintColor = Design.secondaryTextColor
        button.target = self
        button.action = action
        button.toolTip = tooltip
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        return button
    }

    // MARK: - statutory holidays

    @objc private func holidaysDidChange() {
        self.renderGrid()
    }

    // everything a day carries: festival names plus its holiday status
    private func labels(for date: Date, festivals: [String], holiday: ChinaHoliday?) -> [String] {
        var result = festivals
        guard let holiday else { return result }
        let names = holiday.names.map { localizedString(CalendarPortal.holidayNameKeys[$0] ?? $0) }
        result.append(contentsOf: names.filter { !result.contains($0) })
        result.append(localizedString(holiday.isOffDay ? "Public holiday" : "Make-up workday"))
        return result
    }

    // grid badge: the festival name opens a stretch of days off, the remaining
    // days just read 休, and a shifted workday reads 班
    private func badge(for holiday: ChinaHoliday, firstOfRun: Bool) -> String {
        guard holiday.isOffDay else { return localizedString("Work") }
        // "Mid-Autumn Festival" has no room under a 47pt day; only the short
        // CJK names fit, everything else falls back to the generic marker
        if firstOfRun, let first = holiday.names.first {
            let name = localizedString(CalendarPortal.holidayNameKeys[first] ?? first)
            if name.count <= 3 { return name }
        }
        return localizedString("Off")
    }

    private func startsRun(_ date: Date, holiday: ChinaHoliday) -> Bool {
        guard holiday.isOffDay,
              let yesterday = self.cal.date(byAdding: .day, value: -1, to: date),
              let previous = ChinaHolidayStore.shared.holiday(on: yesterday) else { return true }
        return !previous.isOffDay || previous.names != holiday.names
    }

    // MARK: - festivals

    private func festivals(for date: Date) -> [String] {
        var result: [String] = []
        let g = self.cal.dateComponents([.year, .month, .day, .weekday], from: date)
        guard let year = g.year, let month = g.month, let day = g.day else { return result }

        if let names = CalendarPortal.gregorianFestivals[month]?[day] {
            result.append(contentsOf: names)
        }

        // Qingming (solar term): falls on Apr 4 or 5 in 2001-2099
        if month == 4 && (2001...2099).contains(year) {
            let y = year % 100
            let qingming = Int(Double(y) * 0.2422 + 4.81) - Int((y - 1) / 4)
            if day == qingming { result.append("Qingming Festival") }
        }

        // Mother's Day: 2nd Sunday of May; Father's Day: 3rd Sunday of June
        if g.weekday == 1 {
            if month == 5 && (8...14).contains(day) { result.append("Mother's Day") }
            if month == 6 && (15...21).contains(day) { result.append("Father's Day") }
        }

        // Chinese lunar festivals (leap months do not repeat the festival)
        if let lunar = self.lunarComponents(from: date), !lunar.isLeap {
            if let names = CalendarPortal.lunarFestivals[lunar.month]?[lunar.day] {
                result.append(contentsOf: names)
            }
            // Chinese New Year's Eve: the day before lunar 1/1
            if let tomorrow = self.cal.date(byAdding: .day, value: 1, to: date),
               let t = self.lunarComponents(from: tomorrow),
               t.month == 1 && t.day == 1 && !t.isLeap {
                result.append("Chinese New Year's Eve")
            }
        }

        return result.map { localizedString($0) }
    }

    // DateComponents.isLeapMonth needs macOS 14; below it the leap-month
    // filter is skipped, so a festival may also show in a leap month
    private func lunarComponents(from date: Date) -> (month: Int, day: Int, isLeap: Bool)? {
        if #available(macOS 14, *) {
            let c = CalendarPortal.lunarCalendar.dateComponents([.month, .day, .isLeapMonth], from: date)
            guard let m = c.month, let d = c.day else { return nil }
            return (m, d, c.isLeapMonth == true)
        } else {
            let c = CalendarPortal.lunarCalendar.dateComponents([.month, .day], from: date)
            guard let m = c.month, let d = c.day else { return nil }
            return (m, d, false)
        }
    }
}

// MARK: - remaining holidays list

private final class HolidayListViewController: NSViewController {
    private let list = HolidayListView()

    override func loadView() {
        self.view = self.list
    }

    func update(periods: [ChinaHolidayPeriod]?, now: Date) {
        self.list.update(periods: periods, now: now)
        self.preferredContentSize = self.list.frame.size
    }
}

// A fixed, non-scrolling stack: at most seven runs fit without changing the
// dashboard's fitting height.
private final class HolidayListView: NSStackView {
    private let titleField = NSTextField(labelWithString: localizedString("Holiday list title"))
    private let statusField = NSTextField(labelWithString: "")
    private var rows: [HolidayListRow] = []

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 100))
        self.orientation = .vertical
        self.alignment = .width
        self.distribution = .fill
        self.spacing = 6
        self.edgeInsets = NSEdgeInsets(top: 12, left: 13, bottom: 11, right: 13)

        self.titleField.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        self.titleField.textColor = .labelColor
        self.addArrangedSubview(self.titleField)

        for _ in 0..<7 {
            let row = HolidayListRow()
            row.isHidden = true
            self.rows.append(row)
            self.addArrangedSubview(row)
        }

        self.statusField.font = NSFont.systemFont(ofSize: 10.5)
        self.statusField.textColor = Design.secondaryTextColor
        self.statusField.alignment = .center
        self.addArrangedSubview(self.statusField)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not implemented")
    }

    func update(periods: [ChinaHolidayPeriod]?, now: Date) {
        let items = Array((periods ?? []).prefix(7))
        for (i, row) in self.rows.enumerated() {
            guard i < items.count else {
                row.isHidden = true
                continue
            }
            let item = items[i]
            let label = CalendarPortal.countdownLabel(names: item.names, start: item.start, days: item.days, now: now)
            row.update(countdown: label.text, detail: label.tooltip)
            row.isHidden = false
        }

        if periods == nil {
            self.statusField.stringValue = localizedString("Holiday list loading")
            self.statusField.isHidden = false
        } else if items.isEmpty {
            self.statusField.stringValue = localizedString("Holiday list empty")
            self.statusField.isHidden = false
        } else {
            self.statusField.isHidden = true
        }

        // Size from the actual visible arranged subviews: title, 0...7 rows and
        // an optional status line, with `spacing` between every adjacent pair.
        let visibleRows = self.rows.filter { !$0.isHidden }.count
        let statusVisible = !self.statusField.isHidden
        let visibleCount = 1 + visibleRows + (statusVisible ? 1 : 0)
        let contentHeight = CGFloat(18 + visibleRows * 30 + (statusVisible ? 16 : 0))
        let spacingHeight = CGFloat(max(visibleCount - 1, 0)) * self.spacing
        let height = self.edgeInsets.top + contentHeight + spacingHeight + self.edgeInsets.bottom
        self.frame = NSRect(x: 0, y: 0, width: 320, height: height)
    }
}

private final class HolidayListRow: NSStackView {
    private let countdownField = NSTextField(labelWithString: "")
    private let detailField = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        self.orientation = .vertical
        self.alignment = .leading
        self.spacing = 2
        self.heightAnchor.constraint(equalToConstant: 30).isActive = true

        self.countdownField.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        self.countdownField.textColor = Design.holiday
        self.countdownField.lineBreakMode = .byTruncatingTail
        self.countdownField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        self.detailField.font = NSFont.systemFont(ofSize: 9.5)
        self.detailField.textColor = Design.mutedTextColor
        self.detailField.lineBreakMode = .byTruncatingTail
        self.detailField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        self.addArrangedSubview(self.countdownField)
        self.addArrangedSubview(self.detailField)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not implemented")
    }

    func update(countdown: String, detail: String) {
        self.countdownField.stringValue = countdown
        self.detailField.stringValue = detail
        self.toolTip = "\(countdown) · \(detail)"
    }
}

// MARK: - day cell

private class DayCell: NSView {
    // the digit sits on the upper line inside the highlight pill, the badge on
    // the lower one, both measured from the cell's center (negative moves up)
    private let digitLine: CGFloat = -5
    private let badgeLine: CGFloat = 11

    private enum Mark {
        case off   // 放假
        case work  // 补班
    }

    private let highlight = NSView()
    private let label = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")
    private let dot = NSView()

    private var date: Date? = nil
    private var onSelect: ((Date) -> Void)? = nil
    private var inMonth = true
    private var isToday = false
    private var isSelected = false
    private var weekend = false
    private var hasFestival = false
    private var mark: Mark? = nil

    init() {
        super.init(frame: .zero)
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.clear.cgColor

        self.highlight.wantsLayer = true
        self.highlight.layer?.cornerRadius = 8
        self.addSubview(self.highlight)

        self.label.alignment = .center
        self.label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        self.addSubview(self.label)

        self.badge.alignment = .center
        self.badge.font = NSFont.systemFont(ofSize: 9.5, weight: .medium)
        self.badge.isHidden = true
        self.addSubview(self.badge)

        self.dot.wantsLayer = true
        self.dot.layer?.cornerRadius = 2
        self.dot.layer?.backgroundColor = Design.warn.cgColor
        self.dot.isHidden = true
        self.addSubview(self.dot)

        self.highlight.translatesAutoresizingMaskIntoConstraints = false
        self.label.translatesAutoresizingMaskIntoConstraints = false
        self.badge.translatesAutoresizingMaskIntoConstraints = false
        self.dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            self.highlight.centerXAnchor.constraint(equalTo: self.centerXAnchor),
            self.highlight.centerYAnchor.constraint(equalTo: self.centerYAnchor, constant: self.digitLine),
            self.highlight.widthAnchor.constraint(equalToConstant: 30),
            self.highlight.heightAnchor.constraint(equalToConstant: 20),
            self.label.centerXAnchor.constraint(equalTo: self.centerXAnchor),
            self.label.centerYAnchor.constraint(equalTo: self.centerYAnchor, constant: self.digitLine),
            self.badge.centerXAnchor.constraint(equalTo: self.centerXAnchor),
            self.badge.centerYAnchor.constraint(equalTo: self.centerYAnchor, constant: self.badgeLine),
            self.dot.centerXAnchor.constraint(equalTo: self.centerXAnchor),
            self.dot.centerYAnchor.constraint(equalTo: self.centerYAnchor, constant: self.badgeLine),
            self.dot.widthAnchor.constraint(equalToConstant: 4),
            self.dot.heightAnchor.constraint(equalToConstant: 4)
        ])

        let click = NSClickGestureRecognizer(target: self, action: #selector(self.handleClick(_:)))
        self.addGestureRecognizer(click)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not implemented")
    }

    func configure(date: Date, day: Int, inMonth: Bool, isToday: Bool, isSelected: Bool, weekend: Bool, dot: Bool, badge: String?, offDay: Bool, tooltip: String?, onSelect: @escaping (Date) -> Void) {
        self.date = date
        self.onSelect = onSelect
        self.label.stringValue = "\(day)"
        self.inMonth = inMonth
        self.isToday = isToday
        self.isSelected = isSelected
        self.weekend = weekend
        self.hasFestival = inMonth && dot
        self.mark = badge == nil ? nil : (offDay ? .off : .work)
        // a festival name needs more room than the 休/班 marker
        let badgeText = badge ?? ""
        self.badge.stringValue = badgeText
        self.badge.font = NSFont.systemFont(ofSize: badgeText.count > 1 ? 8 : 9.5, weight: .medium)
        self.toolTip = tooltip
        self.applyStyle()
    }

    @objc private func handleClick(_ sender: NSClickGestureRecognizer) {
        guard let date = self.date else { return }
        self.onSelect?(date)
    }

    override func resetCursorRects() {
        self.discardCursorRects()
        self.addCursorRect(self.bounds, cursor: .pointingHand)
    }

    private func applyStyle() {
        self.layer?.borderWidth = 0
        self.layer?.backgroundColor = NSColor.clear.cgColor
        if self.isToday {
            self.highlight.layer?.backgroundColor = Design.accent.cgColor
            self.label.textColor = .white
            self.label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        } else if self.isSelected {
            self.highlight.layer?.backgroundColor = Design.accent.withAlphaComponent(0.18).cgColor
            self.label.textColor = Design.accent
            self.label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        } else {
            self.highlight.layer?.backgroundColor = NSColor.clear.cgColor
            self.label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
            if !self.inMonth {
                self.label.textColor = .tertiaryLabelColor
            } else if self.mark == .off {
                self.label.textColor = Design.holiday
            } else if self.mark == .work {
                // a shifted workday reads as a workday, not as a weekend
                self.label.textColor = .labelColor
            } else if self.hasFestival {
                self.label.textColor = Design.warn
            } else if self.weekend {
                self.label.textColor = Design.mutedTextColor
            } else {
                self.label.textColor = .labelColor
            }
        }
        self.dot.isHidden = !self.hasFestival
        self.dot.layer?.backgroundColor = self.isToday ? NSColor.white.cgColor : Design.warn.cgColor
        self.badge.isHidden = self.mark == nil || !self.inMonth
        self.badge.textColor = self.mark == .off ? Design.holiday : Design.secondaryTextColor
    }

    override func updateLayer() {
        self.applyStyle()
    }
}
