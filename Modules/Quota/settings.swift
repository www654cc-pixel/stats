//
//  Settings.swift
//  Quota
//

import Cocoa
import Kit

internal class Settings: NSStackView, Settings_v, NSTextFieldDelegate {
    private let title: String
    private var kimiApiKey: String = ""
    private var enableCodexState: Bool = true
    private var enableOpenCodeState: Bool = true
    private var enableDeepSeekState: Bool = true
    private var deepSeekApiKey: String = ""
    private var updateIntervalValue: Int = 1800

    public var callback: (() -> Void) = {}
    public var callbackWhenUpdateNumberOfProcesses: (() -> Void) = {}
    public var setInterval: ((_ value: Int) -> Void) = {_ in}
    public var setTopInterval: ((_ value: Int) -> Void) = {_ in}

    public init(_ module: ModuleType) {
        self.title = module.stringValue

        self.kimiApiKey = Store.shared.string(key: "\(self.title)_kimiApiKey", defaultValue: "")
        self.enableCodexState = Store.shared.bool(key: "\(self.title)_enableCodex", defaultValue: true)
        self.enableOpenCodeState = Store.shared.bool(key: "\(self.title)_enableOpenCode", defaultValue: true)
        self.enableDeepSeekState = Store.shared.bool(key: "\(self.title)_enableDeepSeek", defaultValue: true)
        self.deepSeekApiKey = Store.shared.string(key: "\(self.title)_deepseekApiKey", defaultValue: "")
        self.updateIntervalValue = Store.shared.int(key: "\(self.title)_updateInterval", defaultValue: 1800)

        super.init(frame: NSRect.zero)

        self.orientation = .vertical
        self.spacing = Constants.Settings.margin
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func load(widgets: [widget_t]) {
        self.subviews.forEach { $0.removeFromSuperview() }

        self.addArrangedSubview(PreferencesSection([
            PreferencesRow("Kimi API Key", component: self.inputField(
                id: "\(self.title)_kimiApiKey",
                value: self.kimiApiKey,
                placeholder: "Kimi API Key"
            )),
            PreferencesRow("DeepSeek API Key", component: self.inputField(
                id: "\(self.title)_deepseekApiKey",
                value: self.deepSeekApiKey,
                placeholder: "留空则自动读取 CC Switch"
            ))
        ]))

        self.addArrangedSubview(PreferencesSection([
            PreferencesRow("启用 Codex 额度", component: switchView(
                action: #selector(self.toggleCodex),
                state: self.enableCodexState
            )),
            PreferencesRow("启用 OpenCode Go 额度", component: switchView(
                action: #selector(self.toggleOpenCode),
                state: self.enableOpenCodeState
            )),
            PreferencesRow("启用 DeepSeek 余额", component: switchView(
                action: #selector(self.toggleDeepSeek),
                state: self.enableDeepSeekState
            )),
            PreferencesRow("刷新间隔", component: selectView(
                action: #selector(self.changeUpdateInterval),
                items: [
                    KeyValue_t(key: "0", value: "关闭（仅打开面板时刷新）"),
                    KeyValue_t(key: "300", value: "5 分钟"),
                    KeyValue_t(key: "600", value: "10 分钟"),
                    KeyValue_t(key: "1800", value: "30 分钟"),
                    KeyValue_t(key: "3600", value: "1 小时")
                ],
                selected: "\(self.updateIntervalValue)"
            ))
        ]))

        self.addArrangedSubview(PreferencesSection([
            PreferencesRow("Codex 凭据来源",
                component: label("自动读取 ~/.codex/auth.json")),
            PreferencesRow("OpenCode Go 凭据来源",
                component: label("自动读取 ~/.local/share/opencode/auth.json（只读）")),
            PreferencesRow("DeepSeek 凭据来源",
                component: label("未填写时读取 ~/.cc-switch/cc-switch.db（只读）"))
        ]))
    }

    // MARK: controls

    private func label(_ text: String) -> NSTextField {
        let f = NSTextField(labelWithString: text)
        f.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        f.textColor = .secondaryLabelColor
        return f
    }

    private func inputField(id: String, value: String, placeholder: String) -> NSView {
        // API keys: mask them so they are not readable over a shoulder or a screen share
        let field: NSTextField = NSSecureTextField()
        field.identifier = NSUserInterfaceItemIdentifier(id)
        field.widthAnchor.constraint(equalToConstant: 280).isActive = true
        field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        field.textColor = .textColor
        field.isEditable = true
        field.isSelectable = true
        field.usesSingleLineMode = true
        field.maximumNumberOfLines = 1
        field.focusRingType = .none
        field.stringValue = value
        field.delegate = self
        field.placeholderString = placeholder
        return field
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let id = field.identifier?.rawValue else { return }
        let value = field.stringValue.trimmingCharacters(in: .whitespaces)
        switch id {
        case "\(self.title)_kimiApiKey":
            self.kimiApiKey = value
        case "\(self.title)_deepseekApiKey":
            self.deepSeekApiKey = value
        default:
            return
        }
        Store.shared.set(key: id, value: value)
        // Debounce: one fetch after typing/pasting settles instead of one
        // request per keystroke with a partial key.
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(self.keyEditingSettled), object: nil)
        self.perform(#selector(self.keyEditingSettled), with: nil, afterDelay: 0.8)
    }

    @objc private func keyEditingSettled() {
        self.callback()
    }

    @objc private func toggleCodex(_ sender: NSSwitch) {
        self.enableCodexState = sender.state == .on
        Store.shared.set(key: "\(self.title)_enableCodex", value: self.enableCodexState)
        self.callback()
    }

    @objc private func toggleOpenCode(_ sender: NSSwitch) {
        self.enableOpenCodeState = sender.state == .on
        Store.shared.set(key: "\(self.title)_enableOpenCode", value: self.enableOpenCodeState)
        self.callback()
    }

    @objc private func toggleDeepSeek(_ sender: NSSwitch) {
        self.enableDeepSeekState = sender.state == .on
        Store.shared.set(key: "\(self.title)_enableDeepSeek", value: self.enableDeepSeekState)
        self.callback()
    }

    @objc private func changeUpdateInterval(_ sender: NSMenuItem) {
        // selectView() puts the key in representedObject and the LOCALIZED text in
        // the title, so parsing the title ("10 分钟") silently discarded every pick.
        guard let key = sender.representedObject as? String, let value = Int(key) else { return }
        self.updateIntervalValue = value
        Store.shared.set(key: "\(self.title)_updateInterval", value: value)
        self.setInterval(value)
    }
}
