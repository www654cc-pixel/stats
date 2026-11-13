//
//  StockPortal.swift
//  Stats
//
//  A small, local-cost portfolio card for the combined overview. Quotes are
//  fetched only while the popup is visible: one batched request every 10s,
//  with overlap prevention and no work on the overview's 1s UI timer.
//

import Cocoa
import Kit

internal struct StockHolding: Equatable {
    let symbol: String
    let cost: Double?
}

private struct StockQuote: Equatable {
    let symbol: String
    let name: String
    let code: String
    let priceText: String
    let price: Double
    let previousClose: Double?
    let open: Double?
    let high: Double?
    let low: Double?
    let change: Double?
    let dailyChangePercent: Double?
    let marketTime: String
}

internal class StockPortal: NSStackView, NSPopoverDelegate {
    static let configurationKey = "CombinedStocks_watchlist"
    static let configurationDidChange = Notification.Name("CombinedStocksConfigurationDidChange")
    private static let indexSymbols = ["sh000001", "sz399001", "sz399006"]

    private var widthConstraint: NSLayoutConstraint?
    private var heightConstraint: NSLayoutConstraint?
    private let updatedField = NSTextField(labelWithString: "—")
    private let emptyField = NSTextField(wrappingLabelWithString: localizedString("Stocks empty"))
    private var rows: [StockHoldingRow] = []
    private var indexCells: [StockIndexCell] = []

    private var holdings: [StockHolding] = []
    private var quotes: [String: StockQuote] = [:]
    private var refreshTimer: Timer?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var active = false
    private var inFlight = false
    private var generation: UInt = 0
    private var stale = false
    // symbols the last successful batch actually returned; a symbol missing
    // from a partial answer keeps its old price but is drawn as stale
    private var freshSymbols: Set<String> = []
    private var detailPopover: NSPopover?
    private var detailController: StockDetailViewController?

    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    init() {
        super.init(frame: .zero)
        self.wantsLayer = true
        self.applyCardStyle()
        self.orientation = .vertical
        self.alignment = .width
        self.distribution = .fill
        self.spacing = 3
        self.edgeInsets = NSEdgeInsets(top: 11, left: 13, bottom: 11, right: 13)

        self.addArrangedSubview(self.buildHeader())
        self.addArrangedSubview(self.buildIndexStrip())
        for _ in 0..<5 {
            let row = StockHoldingRow()
            row.isHidden = true
            self.rows.append(row)
            self.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: self.widthAnchor, constant: -26).isActive = true
        }

        self.emptyField.font = .systemFont(ofSize: 11, weight: .regular)
        self.emptyField.textColor = Design.secondaryTextColor
        self.emptyField.alignment = .center
        self.emptyField.maximumNumberOfLines = 3
        self.addArrangedSubview(self.emptyField)
        self.emptyField.widthAnchor.constraint(equalTo: self.widthAnchor, constant: -26).isActive = true

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .vertical)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        self.addArrangedSubview(spacer)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(self.configurationDidChange),
            name: Self.configurationDidChange,
            object: nil
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        self.detailController?.stop()
        self.task?.cancel()
        self.session?.invalidateAndCancel()
    }

    public override func updateLayer() {
        self.applyCardStyle()
    }

    private static func indexName(_ symbol: String) -> String {
        switch symbol {
        case "sh000001": return localizedString("Stocks index Shanghai")
        case "sz399001": return localizedString("Stocks index Shenzhen")
        default: return localizedString("Stocks index ChiNext")
        }
    }

    private func buildIndexStrip() -> NSView {
        let strip = NSStackView()
        strip.orientation = .horizontal
        strip.alignment = .centerY
        strip.distribution = .fillEqually
        strip.spacing = 5
        strip.heightAnchor.constraint(equalToConstant: 42).isActive = true
        for symbol in Self.indexSymbols {
            let cell = StockIndexCell(name: Self.indexName(symbol))
            cell.onSelect = { [weak self, weak cell] in
                guard let self, let cell else { return }
                self.openDetail(symbol: symbol, anchor: cell)
            }
            self.indexCells.append(cell)
            strip.addArrangedSubview(cell)
        }
        return strip
    }

    private func buildHeader() -> NSView {
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 5
        header.heightAnchor.constraint(equalToConstant: 20).isActive = true

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "chart.line.uptrend.xyaxis", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        icon.contentTintColor = .systemRed

        let title = NSTextField(labelWithString: localizedString("Stocks portfolio"))
        title.font = .systemFont(ofSize: 11, weight: .semibold)
        title.textColor = Design.secondaryTextColor
        title.setContentCompressionResistancePriority(.required, for: .horizontal)

        self.updatedField.font = .monospacedDigitSystemFont(ofSize: 9, weight: .regular)
        self.updatedField.textColor = Design.mutedTextColor
        self.updatedField.alignment = .right

        let settings = NSButton()
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: localizedString("Open module"))
        settings.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        settings.contentTintColor = Design.secondaryTextColor
        settings.isBordered = false
        settings.focusRingType = .none
        settings.target = self
        settings.action = #selector(self.openCombinedSettings)
        settings.widthAnchor.constraint(equalToConstant: 20).isActive = true
        settings.toolTip = localizedString("Stocks configure")

        for view in [icon, title, NSView(), self.updatedField, settings] {
            header.addArrangedSubview(view)
        }
        return header
    }

    internal func setSize(width: CGFloat, height: CGFloat) {
        self.widthConstraint?.isActive = false
        self.heightConstraint?.isActive = false
        self.widthConstraint = self.widthAnchor.constraint(equalToConstant: width)
        self.heightConstraint = self.heightAnchor.constraint(equalToConstant: height)
        self.widthConstraint?.isActive = true
        self.heightConstraint?.isActive = true
    }

    internal func start() {
        guard !self.active else { return }
        self.active = true
        self.reloadConfiguration()
        self.updateRefreshTimer()
        self.refresh()
    }

    internal func stop() {
        self.closeDetail()
        self.active = false
        self.generation &+= 1
        self.refreshTimer?.invalidate()
        self.refreshTimer = nil
        self.task?.cancel()
        self.task = nil
        self.inFlight = false
        self.session?.invalidateAndCancel()
        self.session = nil
    }

    @objc private func configurationDidChange() {
        self.reloadConfiguration()
        guard self.active else { return }
        self.updateRefreshTimer()
        self.refresh()
    }

    private func reloadConfiguration() {
        let text = Store.shared.string(key: Self.configurationKey, defaultValue: "")
        let updated = Self.parseConfiguration(text)
        guard updated != self.holdings else {
            self.render()
            return
        }

        self.generation &+= 1
        self.task?.cancel()
        self.task = nil
        self.inFlight = false
        self.holdings = updated
        self.stale = false
        self.render()
    }

    private func updateRefreshTimer() {
        self.refreshTimer?.invalidate()
        self.refreshTimer = nil
        guard self.active else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        timer.tolerance = 2
        self.refreshTimer = timer
    }

    private func render() {
        for (index, cell) in self.indexCells.enumerated() {
            let symbol = Self.indexSymbols[index]
            cell.set(quote: self.quotes[symbol], stale: self.stale || !self.freshSymbols.contains(symbol))
        }
        for (index, row) in self.rows.enumerated() {
            guard index < self.holdings.count else {
                row.isHidden = true
                row.onSelect = nil
                continue
            }
            let holding = self.holdings[index]
            row.isHidden = false
            row.set(holding: holding, quote: self.quotes[holding.symbol], stale: self.stale || !self.freshSymbols.contains(holding.symbol))
            row.onSelect = { [weak self, weak row] in
                guard let self, let row else { return }
                self.openDetail(symbol: holding.symbol, anchor: row)
            }
        }
        self.emptyField.isHidden = !self.holdings.isEmpty
    }

    private func refresh() {
        guard self.active, !self.inFlight else { return }
        let symbols = Self.indexSymbols + self.holdings.map { $0.symbol }
        guard let url = URL(string: "https://qt.gtimg.cn/q=" + symbols.joined(separator: ",")) else { return }

        if self.session == nil {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 8
            configuration.timeoutIntervalForResource = 10
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.waitsForConnectivity = false
            configuration.httpMaximumConnectionsPerHost = 1
            self.session = URLSession(configuration: configuration)
        }
        guard let session = self.session else { return }

        self.inFlight = true
        let requestGeneration = self.generation
        self.task = session.dataTask(with: url) { [weak self] data, response, error in
            guard let self else { return }
            var result: [String: StockQuote] = [:]
            var succeeded = false
            if error == nil,
               (response as? HTTPURLResponse)?.statusCode == 200,
               let data,
               let parsed = Self.parseQuotes(data: data) {
                result = parsed
                succeeded = !parsed.isEmpty
            }

            DispatchQueue.main.async {
                guard self.active, requestGeneration == self.generation else { return }
                self.inFlight = false
                self.task = nil
                if succeeded {
                    self.quotes.merge(result) { _, new in new }
                    self.freshSymbols = Set(result.keys)
                    self.stale = false
                    self.updatedField.stringValue = self.timeFormatter.string(from: Date())
                    self.updatedField.textColor = Design.mutedTextColor
                    self.updatedField.toolTip = localizedString("Stocks source")
                    if let symbol = self.detailController?.symbol, let quote = self.quotes[symbol] {
                        self.detailController?.updateQuote(quote)
                    }
                } else {
                    // Keep the last good prices visible, but make their age clear.
                    self.stale = true
                    self.updatedField.stringValue = localizedString("Stocks refresh failed")
                    self.updatedField.textColor = .systemOrange
                    self.updatedField.toolTip = error?.localizedDescription ?? localizedString("Stocks refresh failed")
                }
                self.render()
            }
        }
        self.task?.resume()
    }

    private func openDetail(symbol: String, anchor: NSView) {
        self.closeDetail()
        let controller = StockDetailViewController(symbol: symbol, quote: self.quotes[symbol])
        controller.onClose = { [weak self] in self?.closeDetail() }
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        self.detailController = controller
        self.detailPopover = popover
        (self.window as? PopupWindow)?.locked = true
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minX)
    }

    private func closeDetail() {
        self.detailPopover?.close()
        self.finishDetail()
    }

    private func finishDetail() {
        self.detailController?.stop()
        self.detailController = nil
        self.detailPopover = nil
        (self.window as? PopupWindow)?.locked = false
    }

    public func popoverDidClose(_ notification: Notification) {
        self.finishDetail()
    }

    private static func parseConfiguration(_ text: String) -> [StockHolding] {
        var result: [StockHolding] = []
        var seen: Set<String> = []
        let items = text.components(separatedBy: CharacterSet(charactersIn: ",;\n"))
        for raw in items {
            let item = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !item.isEmpty else { continue }
            let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let symbol = self.normalizedSymbol(String(parts[0])), !seen.contains(symbol) else { continue }
            var cost: Double? = nil
            if parts.count == 2 {
                let rawCost = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if let value = Double(rawCost), value > 0 { cost = value }
            }
            seen.insert(symbol)
            result.append(StockHolding(symbol: symbol, cost: cost))
            if result.count == 5 { break }
        }
        return result
    }

    private static func normalizedSymbol(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.range(of: "^(sh|sz|hk|us)[A-Za-z0-9]{1,10}$", options: [.regularExpression, .caseInsensitive]) != nil else {
            return nil
        }
        let prefix = value.prefix(2).lowercased()
        let suffix = value.dropFirst(2)
        return prefix == "us" ? prefix + suffix.uppercased() : prefix + suffix.lowercased()
    }

    private static let gb18030 = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
    )

    private static func parseQuotes(data: Data) -> [String: StockQuote]? {
        guard let text = String(data: data, encoding: self.gb18030) ?? String(data: data, encoding: .utf8) else {
            return nil
        }
        var result: [String: StockQuote] = [:]
        for record in text.split(separator: ";") {
            guard let variable = record.range(of: "v_"),
                  let equals = record[variable.upperBound...].firstIndex(of: "="),
                  let openQuote = record.firstIndex(of: "\""),
                  let closeQuote = record.lastIndex(of: "\""),
                  closeQuote > openQuote else { continue }
            let symbol = String(record[variable.upperBound..<equals])
            let payload = record[record.index(after: openQuote)..<closeQuote]
            let fields = payload.split(separator: "~", omittingEmptySubsequences: false)
            guard fields.count > 30,
                  let price = Double(fields[3]), price > 0 else { continue }
            func number(_ index: Int) -> Double? {
                guard fields.count > index else { return nil }
                return Double(fields[index])
            }
            let previousClose = number(4).flatMap { $0 > 0 ? $0 : nil }
            // Tencent field 32 is the daily percentage change. Fall back to
            // the previous close (field 4) if a market omits that field.
            let dailyChangePercent: Double?
            if let value = number(32) {
                dailyChangePercent = value
            } else if let previousClose {
                dailyChangePercent = (price - previousClose) / previousClose * 100
            } else {
                dailyChangePercent = nil
            }
            result[symbol] = StockQuote(
                symbol: symbol,
                name: String(fields[1]),
                code: String(fields[2]),
                priceText: String(fields[3]),
                price: price,
                previousClose: previousClose,
                open: number(5),
                high: number(33),
                low: number(34),
                change: number(31),
                dailyChangePercent: dailyChangePercent,
                marketTime: String(fields[30])
            )
        }
        return result
    }

    @objc private func openCombinedSettings() {
        NotificationCenter.default.post(name: .toggleSettings, object: nil, userInfo: [
            "module": localizedString("System Overview")
        ])
    }
}

private class StockIndexCell: NSStackView {
    var onSelect: (() -> Void)?
    private let priceField = NSTextField(labelWithString: "—")
    private let changeField = NSTextField(labelWithString: "—")

    init(name: String) {
        super.init(frame: .zero)
        self.orientation = .vertical
        self.alignment = .centerX
        self.distribution = .fill
        self.spacing = 0
        let nameField = NSTextField(labelWithString: name)
        nameField.font = .systemFont(ofSize: 8.5, weight: .medium)
        nameField.textColor = Design.secondaryTextColor
        self.priceField.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        self.changeField.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        self.addArrangedSubview(nameField)
        self.addArrangedSubview(self.priceField)
        self.addArrangedSubview(self.changeField)
        self.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(self.select)))
        self.toolTip = localizedString("Stocks open intraday")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func select() { self.onSelect?() }

    func set(quote: StockQuote?, stale: Bool) {
        self.priceField.stringValue = quote?.priceText ?? "—"
        if let change = quote?.dailyChangePercent {
            self.changeField.stringValue = String(format: "%+.2f%%", change)
            self.changeField.textColor = StockHoldingRow.changeColor(change)
        } else {
            self.changeField.stringValue = "—"
            self.changeField.textColor = Design.mutedTextColor
        }
        self.alphaValue = stale ? 0.55 : 1
        if let quote {
            self.toolTip = "\(quote.name) (\(quote.symbol))\n\(localizedString("Stocks market time")): \(quote.marketTime)\n\(localizedString("Stocks open intraday"))"
        }
    }

    override func resetCursorRects() {
        self.addCursorRect(self.bounds, cursor: .pointingHand)
    }
}

private class StockHoldingRow: NSStackView {
    var onSelect: (() -> Void)?
    private let nameField = NSTextField(labelWithString: "")
    private let codeField = NSTextField(labelWithString: "")
    private let priceField = NSTextField(labelWithString: "—")
    private let costField = NSTextField(labelWithString: "")
    private let dailyField = NSTextField(labelWithString: "")
    private let profitField = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        self.orientation = .vertical
        self.alignment = .width
        self.distribution = .fill
        self.spacing = 1
        self.edgeInsets = NSEdgeInsets(top: 3, left: 0, bottom: 3, right: 0)
        self.heightAnchor.constraint(equalToConstant: 39).isActive = true

        self.nameField.font = .systemFont(ofSize: 11.5, weight: .medium)
        self.nameField.textColor = .labelColor
        self.nameField.lineBreakMode = .byTruncatingTail
        self.nameField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        self.codeField.font = .systemFont(ofSize: 8.5, weight: .regular)
        self.codeField.textColor = Design.mutedTextColor
        self.codeField.setContentCompressionResistancePriority(.required, for: .horizontal)

        self.priceField.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        self.priceField.textColor = .labelColor
        self.priceField.alignment = .right
        self.priceField.widthAnchor.constraint(equalToConstant: 76).isActive = true
        self.priceField.setContentCompressionResistancePriority(.required, for: .horizontal)

        let top = NSStackView(views: [self.nameField, self.codeField, NSView(), self.priceField])
        top.orientation = .horizontal
        top.alignment = .firstBaseline
        top.spacing = 5

        self.costField.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        self.costField.textColor = Design.secondaryTextColor
        self.costField.lineBreakMode = .byTruncatingTail
        self.costField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        self.dailyField.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        self.dailyField.alignment = .right
        self.dailyField.widthAnchor.constraint(equalToConstant: 78).isActive = true
        self.dailyField.setContentCompressionResistancePriority(.required, for: .horizontal)

        self.profitField.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        self.profitField.alignment = .right
        self.profitField.widthAnchor.constraint(equalToConstant: 82).isActive = true
        self.profitField.setContentCompressionResistancePriority(.required, for: .horizontal)

        let bottom = NSStackView(views: [self.costField, NSView(), self.dailyField, self.profitField])
        bottom.orientation = .horizontal
        bottom.alignment = .firstBaseline
        bottom.spacing = 5

        self.addArrangedSubview(top)
        self.addArrangedSubview(bottom)
        self.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(self.select)))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func select() { self.onSelect?() }

    fileprivate static func changeColor(_ value: Double) -> NSColor {
        value > 0 ? .systemRed : (value < 0 ? .systemGreen : Design.secondaryTextColor)
    }

    override func resetCursorRects() {
        self.addCursorRect(self.bounds, cursor: .pointingHand)
    }

    func set(holding: StockHolding, quote: StockQuote?, stale: Bool) {
        self.nameField.stringValue = quote?.name ?? holding.symbol
        self.codeField.stringValue = quote?.code ?? ""
        self.priceField.stringValue = quote?.priceText ?? "—"
        self.priceField.alphaValue = stale ? 0.45 : 1

        if let cost = holding.cost {
            // Broker cost prices commonly have three decimals. Keep that
            // precision visible, while retaining at least two digits.
            var costText = String(format: "%.3f", cost)
            if costText.hasSuffix("0") { costText.removeLast() }
            self.costField.stringValue = localizedString("Stocks cost", costText)
        } else {
            self.costField.stringValue = localizedString("Stocks no cost")
        }

        if let change = quote?.dailyChangePercent {
            self.dailyField.stringValue = localizedString("Stocks daily", String(format: "%+.2f%%", change))
            self.dailyField.textColor = Self.changeColor(change)
        } else {
            self.dailyField.stringValue = "—"
            self.dailyField.textColor = Design.mutedTextColor
        }
        self.dailyField.alphaValue = stale ? 0.55 : 1

        if let quote, let cost = holding.cost, cost > 0 {
            let profit = (quote.price - cost) / cost * 100
            self.profitField.stringValue = localizedString("Stocks profit", String(format: "%+.2f%%", profit))
            self.profitField.textColor = Self.changeColor(profit)
        } else {
            self.profitField.stringValue = "—"
            self.profitField.textColor = Design.mutedTextColor
        }
        self.profitField.alphaValue = stale ? 0.55 : 1

        if let quote {
            self.toolTip = "\(quote.name) (\(quote.symbol))\n\(localizedString("Stocks market time")): \(quote.marketTime)\n\(localizedString("Stocks open intraday"))"
        } else {
            self.toolTip = holding.symbol
        }
    }
}

// MARK: - on-demand intraday detail

private struct StockMinutePoint {
    let time: String
    let price: Double
    let cumulativeVolume: Double
    let cumulativeAmount: Double
}

private struct StockMinuteSnapshot {
    let date: String
    let previousClose: Double?
    let points: [StockMinutePoint]
}

private final class StockDetailViewController: NSViewController {
    let symbol: String
    var onClose: (() -> Void)?
    private let content = StockDetailContentView()
    private var quote: StockQuote?
    private var refreshTimer: Timer?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var active = false

    init(symbol: String, quote: StockQuote?) {
        self.symbol = symbol
        self.quote = quote
        super.init(nibName: nil, bundle: nil)
        let isIndex = ["sh000001", "sz399001", "sz399006"].contains(symbol)
        self.content.showsAverage = !isIndex && (symbol.hasPrefix("sh") || symbol.hasPrefix("sz"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        self.view = self.content
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.content.onClose = { [weak self] in self?.onClose?() }
        if let quote { self.content.updateQuote(quote) }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        self.start()
    }

    override func viewWillDisappear() {
        self.stop()
        super.viewWillDisappear()
    }

    deinit {
        self.task?.cancel()
        self.session?.invalidateAndCancel()
    }

    func updateQuote(_ quote: StockQuote) {
        self.quote = quote
        self.content.updateQuote(quote)
    }

    private func start() {
        guard !self.active else { return }
        self.active = true
        self.refresh()
        let timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        timer.tolerance = 5
        self.refreshTimer = timer
    }

    func stop() {
        self.active = false
        self.refreshTimer?.invalidate()
        self.refreshTimer = nil
        self.task?.cancel()
        self.task = nil
        self.session?.invalidateAndCancel()
        self.session = nil
    }

    private func refresh() {
        guard self.active, self.task == nil,
              let url = URL(string: "https://web.ifzq.gtimg.cn/appstock/app/minute/query?code=\(self.symbol)") else { return }
        if self.session == nil {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 8
            configuration.timeoutIntervalForResource = 10
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.waitsForConnectivity = false
            self.session = URLSession(configuration: configuration)
        }
        guard let session = self.session else { return }
        self.task = session.dataTask(with: url) { [weak self] data, response, error in
            guard let self else { return }
            let snapshot = try? Self.parse(data: data, response: response, symbol: self.symbol)
            DispatchQueue.main.async {
                guard self.active else { return }
                self.task = nil
                if let snapshot, !snapshot.points.isEmpty {
                    self.content.update(snapshot: snapshot, quote: self.quote)
                } else {
                    self.content.showError(error?.localizedDescription)
                }
            }
        }
        self.task?.resume()
    }

    private static func parse(data: Data?, response: URLResponse?, symbol: String) throws -> StockMinuteSnapshot? {
        guard let data, (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let all = root["data"] as? [String: Any],
              let payload = all[symbol] as? [String: Any],
              let day = payload["data"] as? [String: Any],
              let records = day["data"] as? [String] else { return nil }
        let points = records.compactMap { record -> StockMinutePoint? in
            let fields = record.split(separator: " ")
            guard fields.count >= 4, let price = Double(fields[1]),
                  let volume = Double(fields[2]), let amount = Double(fields[3]) else { return nil }
            return StockMinutePoint(time: String(fields[0]), price: price,
                                    cumulativeVolume: volume, cumulativeAmount: amount)
        }
        var previousClose: Double?
        if let qt = payload["qt"] as? [String: Any],
           let quote = qt[symbol] as? [Any], quote.count > 4,
           let value = (quote[4] as? String).flatMap(Double.init), value > 0 {
            previousClose = value
        }
        return StockMinuteSnapshot(date: day["date"] as? String ?? "",
                                   previousClose: previousClose, points: points)
    }
}

private final class StockDetailContentView: NSStackView {
    var onClose: (() -> Void)?
    private let nameField = NSTextField(labelWithString: "—")
    private let codeField = NSTextField(labelWithString: "")
    private let priceField = NSTextField(labelWithString: "—")
    private let changeField = NSTextField(labelWithString: "")
    private let statusField = NSTextField(labelWithString: localizedString("Stocks intraday loading"))
    private let chart = StockIntradayChartView()
    private var metricValues: [String: NSTextField] = [:]
    private var quote: StockQuote?
    var showsAverage = false {
        didSet { self.chart.showsAverage = self.showsAverage }
    }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 450, height: 326))
        self.orientation = .vertical
        self.alignment = .width
        self.distribution = .fill
        self.spacing = 8
        self.edgeInsets = NSEdgeInsets(top: 13, left: 15, bottom: 12, right: 15)

        self.nameField.font = .systemFont(ofSize: 14, weight: .semibold)
        self.codeField.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        self.codeField.textColor = Design.mutedTextColor
        let close = NSButton()
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: localizedString("Close"))
        close.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        close.contentTintColor = Design.secondaryTextColor
        close.isBordered = false
        close.focusRingType = .none
        close.target = self
        close.action = #selector(self.closeDetail)
        close.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let title = NSStackView(views: [self.nameField, self.codeField, NSView(), close])
        title.orientation = .horizontal
        title.alignment = .centerY
        title.spacing = 7
        self.addArrangedSubview(title)

        self.priceField.font = .monospacedDigitSystemFont(ofSize: 24, weight: .semibold)
        self.changeField.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        let summary = NSStackView(views: [self.priceField, self.changeField, NSView()])
        summary.orientation = .horizontal
        summary.alignment = .firstBaseline
        summary.spacing = 10
        self.addArrangedSubview(summary)

        let metrics = NSStackView()
        metrics.orientation = .horizontal
        metrics.distribution = .fillEqually
        metrics.spacing = 12
        for (key, titleKey) in [("open", "Stocks open"), ("previous", "Stocks previous close"),
                                ("high", "Stocks high"), ("low", "Stocks low")] {
            let caption = NSTextField(labelWithString: localizedString(titleKey))
            caption.font = .systemFont(ofSize: 9, weight: .regular)
            caption.textColor = Design.mutedTextColor
            let value = NSTextField(labelWithString: "—")
            value.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            let cell = NSStackView(views: [caption, value])
            cell.orientation = .vertical
            cell.alignment = .leading
            cell.spacing = 2
            metrics.addArrangedSubview(cell)
            self.metricValues[key] = value
        }
        self.addArrangedSubview(metrics)

        self.chart.heightAnchor.constraint(equalToConstant: 190).isActive = true
        self.addArrangedSubview(self.chart)
        self.statusField.font = .systemFont(ofSize: 9, weight: .regular)
        self.statusField.textColor = Design.mutedTextColor
        self.addArrangedSubview(self.statusField)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func closeDetail() { self.onClose?() }

    func updateQuote(_ quote: StockQuote) {
        self.quote = quote
        self.nameField.stringValue = quote.name
        self.codeField.stringValue = quote.symbol
        self.priceField.stringValue = quote.priceText
        let percent = quote.dailyChangePercent.map { String(format: "%+.2f%%", $0) } ?? "—"
        let change = quote.change.map { String(format: "%+.2f", $0) }
        self.changeField.stringValue = [change, percent].compactMap { $0 }.joined(separator: "  ")
        let color = StockHoldingRow.changeColor(quote.dailyChangePercent ?? 0)
        self.priceField.textColor = color
        self.changeField.textColor = color
        for (key, value) in [("open", quote.open), ("previous", quote.previousClose),
                             ("high", quote.high), ("low", quote.low)] {
            self.metricValues[key]?.stringValue = value.map { String(format: "%.2f", $0) } ?? "—"
        }
        self.chart.previousClose = quote.previousClose
        self.chart.needsDisplay = true
    }

    func update(snapshot: StockMinuteSnapshot, quote: StockQuote?) {
        self.chart.points = snapshot.points
        self.chart.previousClose = quote?.previousClose ?? snapshot.previousClose
        self.chart.needsDisplay = true
        self.statusField.textColor = Design.mutedTextColor
        self.statusField.stringValue = localizedString("Stocks intraday updated", snapshot.date)
    }

    func showError(_ message: String?) {
        self.statusField.textColor = .systemOrange
        self.statusField.stringValue = localizedString("Stocks refresh failed")
        self.statusField.toolTip = message
    }
}

private final class StockIntradayChartView: NSView {
    var points: [StockMinutePoint] = []
    var previousClose: Double?
    var showsAverage = false

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard self.points.count > 1, self.bounds.width > 80, self.bounds.height > 80 else { return }
        let chart = NSRect(x: 7, y: 52, width: self.bounds.width - 14, height: self.bounds.height - 60)
        let volumeRect = NSRect(x: 7, y: 19, width: self.bounds.width - 14, height: 25)
        let values = self.points.map { $0.price } + (self.previousClose.map { [$0] } ?? [])
        guard let rawMin = values.min(), let rawMax = values.max() else { return }
        let padding = max((rawMax - rawMin) * 0.08, rawMax * 0.0005, 0.01)
        let low = rawMin - padding
        let high = rawMax + padding
        guard high > low else { return }
        func point(at index: Int, price: Double) -> NSPoint {
            let x = chart.minX + CGFloat(index) / CGFloat(self.points.count - 1) * chart.width
            let y = chart.minY + CGFloat((price - low) / (high - low)) * chart.height
            return NSPoint(x: x, y: y)
        }

        if let previousClose = self.previousClose, previousClose > 0 {
            let baseline = NSBezierPath()
            let y = point(at: 0, price: previousClose).y
            baseline.move(to: NSPoint(x: chart.minX, y: y))
            baseline.line(to: NSPoint(x: chart.maxX, y: y))
            baseline.lineWidth = 0.8
            baseline.setLineDash([4, 4], count: 2, phase: 0)
            Design.mutedTextColor.withAlphaComponent(0.65).setStroke()
            baseline.stroke()
        }

        let latest = self.points.last?.price ?? 0
        let color = StockHoldingRow.changeColor(latest - (self.previousClose ?? latest))
        let line = NSBezierPath()
        for (index, item) in self.points.enumerated() {
            let p = point(at: index, price: item.price)
            if index == 0 { line.move(to: p) } else { line.line(to: p) }
        }
        line.lineWidth = 1.5
        line.lineJoinStyle = .round
        color.setStroke()
        line.stroke()

        // The API supplies cumulative volume. Differences produce minute bars
        // without another request; invalid resets are simply clamped to zero.
        var volumes: [Double] = []
        var previous: Double = 0
        var maximum: Double = 0
        for item in self.points {
            let volume = max(item.cumulativeVolume - previous, 0)
            previous = max(item.cumulativeVolume, previous)
            volumes.append(volume)
            maximum = max(maximum, volume)
        }
        if maximum > 0 {
            let width = max(volumeRect.width / CGFloat(volumes.count) - 0.5, 0.7)
            color.withAlphaComponent(0.28).setFill()
            for (index, volume) in volumes.enumerated() {
                let x = volumeRect.minX + CGFloat(index) / CGFloat(max(volumes.count - 1, 1)) * volumeRect.width
                let height = CGFloat(volume / maximum) * volumeRect.height
                NSBezierPath(rect: NSRect(x: x, y: volumeRect.minY, width: width, height: height)).fill()
            }
        }

        // Average price is derived from cumulative amount / (volume × 100).
        // It is meaningful for the A-share stocks supported by this card, not
        // for indices whose volume units are different.
        if self.showsAverage, let last = self.points.last, last.cumulativeVolume > 0 {
            let average = NSBezierPath()
            var started = false
            for (index, item) in self.points.enumerated() where item.cumulativeVolume > 0 {
                let price = item.cumulativeAmount / (item.cumulativeVolume * 100)
                guard price >= low, price <= high else { continue }
                let p = point(at: index, price: price)
                if started { average.line(to: p) } else { average.move(to: p); started = true }
            }
            if started {
                average.lineWidth = 0.8
                NSColor.systemOrange.withAlphaComponent(0.8).setStroke()
                average.stroke()
            }
        }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .regular),
            .foregroundColor: Design.mutedTextColor
        ]
        let labels = [self.points.first?.time, self.points[self.points.count / 2].time, self.points.last?.time]
        for (index, value) in labels.enumerated() {
            guard let value else { continue }
            let text = NSString(string: "\(value.prefix(2)):\(value.suffix(2))")
            let size = text.size(withAttributes: attributes)
            let x = index == 0 ? 7 : (index == 2 ? self.bounds.width - size.width - 7 : (self.bounds.width - size.width) / 2)
            text.draw(at: NSPoint(x: x, y: 2), withAttributes: attributes)
        }
    }
}
