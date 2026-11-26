//
//  HomeAssistantLauncherTests.swift
//  Tests
//
//  The injected opener prevents tests from launching a real browser.
//

import XCTest
import Cocoa
import Kit
@testable import Stats

final class HomeAssistantLauncherTests: XCTestCase {
    func testDashboardURLIsFixedWithoutCredentials() {
        let url = HomeAssistantPortal.dashboardURL

        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "ha.wangchangyu.top")
        XCTAssertEqual(url.path, "/")
        XCTAssertNil(url.user)
        XCTAssertNil(url.password)
        XCTAssertNil(url.query)
        XCTAssertNil(url.fragment)
    }

    func testLauncherButtonOpensOnlyFixedURL() throws {
        var openedURLs: [URL] = []
        let portal = HomeAssistantPortal(openURL: { openedURLs.append($0) })
        let button = try XCTUnwrap(self.button(in: portal, identifier: "ha_open_dashboard"))

        button.performClick(nil)

        XCTAssertEqual(openedURLs, [URL(string: "https://ha.wangchangyu.top/")!])
    }

    func testLauncherHasNoDeviceOrSceneControls() {
        let portal = HomeAssistantPortal(openURL: { _ in })
        self.assertNoDeviceOrSceneControls(in: portal)
    }

    func testPageSwitchMountsLauncherWithoutOpeningBrowser() throws {
        var openedURLs: [URL] = []
        let popup = Popup(dashboardOverride: true, openHomeAssistantURL: { openedURLs.append($0) })
        let selector = try XCTUnwrap(self.view(in: popup, identifier: "combined_page_selector") as? NSSegmentedControl)

        selector.selectedSegment = 1
        _ = selector.target?.perform(selector.action, with: selector)

        XCTAssertTrue(openedURLs.isEmpty)
        XCTAssertNotNil(self.view(in: popup, identifier: "ha_open_dashboard"))
        self.assertNoDeviceOrSceneControls(in: popup)
    }

    func testClassicLayoutDoesNotMountLauncherOrSceneControls() {
        let popup = Popup(dashboardOverride: false, openHomeAssistantURL: { _ in
            XCTFail("Classic layout must not open a browser during setup")
        })

        XCTAssertNil(self.view(in: popup, identifier: "ha_open_dashboard"))
        XCTAssertNil(self.view(in: popup, identifier: "combined_page_selector"))
        self.assertNoDeviceOrSceneControls(in: popup)
        XCTAssertEqual(popup.frame.width, 2 * Constants.Popup.width + Design.gap, accuracy: 0.5)
    }

    func testPageSwitchPreservesPopupTopEdge() throws {
        let popup = Popup(dashboardOverride: true, openHomeAssistantURL: { _ in })
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 400, width: 900, height: 700),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        window.contentView = popup
        popup.sizeCallback = { window.setContentSize($0) }
        let initialTop = window.frame.maxY
        let selector = try XCTUnwrap(self.view(in: popup, identifier: "combined_page_selector") as? NSSegmentedControl)

        selector.selectedSegment = 1
        _ = selector.target?.perform(selector.action, with: selector)
        XCTAssertEqual(window.frame.maxY, initialTop, accuracy: 0.5)

        let familySelector = try XCTUnwrap(self.view(in: popup, identifier: "combined_page_selector") as? NSSegmentedControl)
        familySelector.selectedSegment = 0
        _ = familySelector.target?.perform(familySelector.action, with: familySelector)
        XCTAssertEqual(window.frame.maxY, initialTop, accuracy: 0.5)
    }

    func testPreviewOptionsNeverReopenPopupAndExpireAutomatically() {
        let previewArguments = ["Stats", "--debug-open-ha-page"]

        XCTAssertFalse(CombinedDebugOptions.shouldReopenPopup)
        XCTAssertTrue(CombinedDebugOptions.shouldAutoOpenPopup(arguments: previewArguments))
        XCTAssertEqual(CombinedDebugOptions.previewLifetime(arguments: previewArguments), 30)
        XCTAssertTrue(CombinedDebugOptions.shouldSkipSMCUpdate(arguments: previewArguments))
    }

    func testNormalLaunchDoesNotEnablePreviewBehavior() {
        let arguments = ["Stats"]

        XCTAssertFalse(CombinedDebugOptions.shouldAutoOpenPopup(arguments: arguments))
        XCTAssertNil(CombinedDebugOptions.previewLifetime(arguments: arguments))
        XCTAssertFalse(CombinedDebugOptions.skipSMCUpdate(arguments: arguments))
    }

    private func assertNoDeviceOrSceneControls(in view: NSView, file: StaticString = #filePath, line: UInt = #line) {
        let identifiers = self.identifiers(in: view)
        let forbiddenPrefixes = ["ha_hub", "ha_light_", "ha_climate_", "ha_button_"]
        for prefix in forbiddenPrefixes {
            XCTAssertFalse(
                identifiers.contains { $0.hasPrefix(prefix) },
                "Launcher must not contain device or scene controls with prefix \(prefix)",
                file: file,
                line: line
            )
        }
    }

    private func view(in root: NSView, identifier: String) -> NSView? {
        if root.identifier?.rawValue == identifier { return root }
        for subview in root.subviews {
            if let match = self.view(in: subview, identifier: identifier) { return match }
        }
        return nil
    }

    private func button(in view: NSView, identifier: String) -> NSButton? {
        if let button = view as? NSButton, button.identifier?.rawValue == identifier {
            return button
        }
        for subview in view.subviews {
            if let button = self.button(in: subview, identifier: identifier) {
                return button
            }
        }
        return nil
    }

    private func identifiers(in view: NSView) -> [String] {
        let own = view.identifier.map { [$0.rawValue] } ?? []
        return own + view.subviews.flatMap { self.identifiers(in: $0) }
    }
}
