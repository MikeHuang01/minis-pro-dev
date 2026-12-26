//
//  R197SettingsSheetHostingTests.swift
//  MinisTests
//
//  Hosted SwiftUI layout smoke test for the R19.7 SettingsSheet metadata fix.
//  This exercises a real UIKit host in Simulator; it is not a substitute for
//  validating the original crash on an iOS 16 device/runtime.
//

import XCTest
import SwiftUI
import UIKit
@testable import Minis

@MainActor
final class R197SettingsSheetHostingTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        super.tearDown()
    }

    func testSettingsSheetLoadsAndLaysOutInHostedWindow() {
        let hostWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let hostingController = UIHostingController(
            rootView: SettingsSheet(showTerminal: .constant(false))
        )
        hostWindow.rootViewController = hostingController
        window = hostWindow
        hostWindow.makeKeyAndVisible()

        hostingController.loadViewIfNeeded()
        hostingController.view.frame = hostWindow.bounds
        hostingController.view.setNeedsLayout()
        hostingController.view.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        hostingController.view.setNeedsLayout()
        hostingController.view.layoutIfNeeded()

        XCTAssertTrue(hostingController.isViewLoaded)
        XCTAssertGreaterThan(hostingController.view.bounds.width, 0)
        XCTAssertGreaterThan(hostingController.view.bounds.height, 0)
        XCTAssertGreaterThan(hostWindow.bounds.width, 0)
        XCTAssertGreaterThan(hostWindow.bounds.height, 0)
    }
}
