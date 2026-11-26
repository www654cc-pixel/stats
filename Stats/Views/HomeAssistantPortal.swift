//
//  HomeAssistantPortal.swift
//  Stats
//
//  Home Assistant owns device organization and controls. Stats only offers a
//  link to the fixed dashboard in the user's default browser.
//

import Cocoa
import Kit

internal final class HomeAssistantPortal: NSStackView {
    internal static let dashboardURL = URL(string: "https://ha.wangchangyu.top/")!

    private var widthConstraint: NSLayoutConstraint?
    private let openURL: (URL) -> Void

    internal init(openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.openURL = openURL
        super.init(frame: NSRect(x: 0, y: 0, width: 964, height: 210))
        self.wantsLayer = true
        self.applyCardStyle()
        self.orientation = .vertical
        self.distribution = .fill
        self.alignment = .centerX
        self.spacing = 10
        self.edgeInsets = NSEdgeInsets(top: 28, left: 24, bottom: 28, right: 24)

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "house.fill", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 30, weight: .medium)
        icon.contentTintColor = .systemIndigo

        let title = NSTextField(labelWithString: localizedString("Home Assistant"))
        title.font = .systemFont(ofSize: 19, weight: .semibold)
        title.alignment = .center

        let description = NSTextField(wrappingLabelWithString: localizedString("Home Assistant launcher description"))
        description.font = .systemFont(ofSize: 12)
        description.textColor = Design.secondaryTextColor
        description.alignment = .center
        description.maximumNumberOfLines = 2

        let button = NSButton(title: localizedString("Open Home Assistant"), target: self, action: #selector(self.openDashboard))
        button.identifier = NSUserInterfaceItemIdentifier("ha_open_dashboard")
        button.setAccessibilityIdentifier("ha_open_dashboard")
        button.image = NSImage(systemSymbolName: "arrow.up.right", accessibilityDescription: nil)
        button.imagePosition = .imageTrailing
        button.bezelStyle = .rounded
        button.controlSize = .large
        button.font = .systemFont(ofSize: 13, weight: .medium)
        button.keyEquivalent = "\r"

        self.addArrangedSubview(icon)
        self.addArrangedSubview(title)
        self.addArrangedSubview(description)
        self.addArrangedSubview(button)
        description.widthAnchor.constraint(lessThanOrEqualToConstant: 440).isActive = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    internal override func updateLayer() {
        self.applyCardStyle()
    }

    internal func setWidth(_ width: CGFloat) {
        if let widthConstraint {
            widthConstraint.constant = width
        } else {
            self.widthConstraint = self.widthAnchor.constraint(equalToConstant: width)
            self.widthConstraint?.isActive = true
        }
    }

    @objc private func openDashboard() {
        self.openURL(Self.dashboardURL)
    }
}
