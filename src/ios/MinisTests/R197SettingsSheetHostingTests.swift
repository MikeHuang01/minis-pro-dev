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

    func testSettingsStalePathRecoveryRequiresAnIdleVisibleSource() {
        let root = UIViewController()
        let nav = UINavigationController(rootViewController: root)
        let host = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        host.rootViewController = nav
        window = host
        host.makeKeyAndVisible()
        let source = SettingsTapSource()
        let marker = UIView()
        root.view.addSubview(marker)
        source.marker = marker
        host.layoutIfNeeded()
        XCTAssertEqual(source.repair(for: [], current: [.skills], destination: .skills,
                                     elapsed: 1, hasPendingRoute: false), .rebind)
        XCTAssertEqual(source.repair(for: [], current: [.skills], destination: .contextManagement,
                                     elapsed: 1, hasPendingRoute: false), .replace)
        XCTAssertEqual(source.repair(for: [], current: [.skills], destination: .tools,
                                     elapsed: 0.1, hasPendingRoute: false), .ignore)
        XCTAssertEqual(source.repair(for: [], current: [.skills], destination: .tools,
                                     elapsed: 1, hasPendingRoute: true), .ignore)

        let skills = UIViewController()
        nav.pushViewController(skills, animated: false)
        host.layoutIfNeeded()
        XCTAssertEqual(source.repair(for: [], current: [.skills], destination: .tools,
                                     elapsed: 1, hasPendingRoute: false), .ignore)
        let skillMarker = UIView()
        skills.view.addSubview(skillMarker)
        let skillSource = SettingsTapSource()
        skillSource.marker = skillMarker
        skillSource.route = .skills
        XCTAssertEqual(skillSource.repair(for: [.skills], current: [.skills, .skillDetail(id: "a")],
                                          destination: .skillDetail(id: "b"), elapsed: 1, hasPendingRoute: false), .replace)
        skillMarker.removeFromSuperview()
        XCTAssertEqual(skillSource.repair(for: [.skills], current: [.skills, .skillDetail(id: "a")],
                                          destination: .skillDetail(id: "b"), elapsed: 1, hasPendingRoute: false), .ignore)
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
