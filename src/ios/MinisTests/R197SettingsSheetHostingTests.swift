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

    func testCancelledPromptDoesNotWaitForExistingSheet() async {
        let slots = OffloadPermissionManager.PromptSlotQueue()
        let owner = await slots.acquire()
        XCTAssertTrue(owner)
        let waiting = Task { @MainActor in await slots.acquire() }
        await Task.yield()
        waiting.cancel()
        // This must finish while the previous sheet remains visible.
        let granted = await waiting.value
        XCTAssertFalse(granted)
        slots.release()
        let next = await slots.acquire()
        XCTAssertTrue(next)
        slots.release()
    }

    func testBrowserWaitTimeoutDoesNotReleaseCurrentOperation() async {
        let slot = BrowserTabPool.TabSlot()
        let expired = await slot.wait(nanoseconds: 1)
        XCTAssertFalse(expired)
        XCTAssertEqual(slot.waitingCount, 0)
        let waiting = Task { @MainActor in await slot.wait(nanoseconds: 2_000_000_000) }
        for _ in 0..<100 where slot.waitingCount == 0 { await Task.yield() }
        XCTAssertEqual(slot.waitingCount, 1)
        let cancelled = Task { @MainActor in await slot.wait(nanoseconds: 2_000_000_000) }
        for _ in 0..<100 where slot.waitingCount < 2 { await Task.yield() }
        cancelled.cancel()
        let cancelledGrant = await cancelled.value
        XCTAssertFalse(cancelledGrant)
        XCTAssertEqual(slot.waitingCount, 1)
        XCTAssertTrue(slot.handoff())
        let granted = await waiting.value
        XCTAssertTrue(granted)
        XCTAssertFalse(slot.handoff())
    }

    func testGearDoesNotReopenDuringDismissalEcho() {
        XCTAssertFalse(SettingsSheet.acceptsGearTap(elapsedSinceDismissal: 0.010))
        XCTAssertTrue(SettingsSheet.acceptsGearTap(elapsedSinceDismissal: 0.3))
        XCTAssertTrue(SettingsSheet.acceptsGearTap(elapsedSinceDismissal: .infinity))
    }

    func testLateInteractiveTapOnlyRechecksAfterReleaseWithoutCancellation() {
        func recheck(registered: Bool = false, dragging: Bool = false, cancelled: Bool = false) -> Bool {
            SettingsTapSource.needsLateInteractionCheck(
                registered: registered, initiallyInteractive: true,
                isInteractive: dragging, cancelled: cancelled)
        }
        XCTAssertTrue(recheck())
        XCTAssertFalse(recheck(registered: true))
        XCTAssertFalse(recheck(dragging: true))
        XCTAssertFalse(recheck(cancelled: true))
    }

    func testSettingsStalePathRecoveryRequiresAnIdleVisibleSource() {
        final class RouteBackedPage: UIViewController {
            let route: SettingsDestination?
            init(_ route: SettingsDestination?) { self.route = route; super.init(nibName: nil, bundle: nil) }
            required init?(coder: NSCoder) { fatalError("not used in hosting test") }
        }
        // A hosting container may retain a private wrapper around the SwiftUI
        // page. It is the active ancestor, not the stack array count, that matters.
        let root = RouteBackedPage(nil)
        let nav = UINavigationController(rootViewController: root)
        let host = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        host.rootViewController = nav
        window = host
        host.makeKeyAndVisible()
        let source = SettingsTapSource()
        let marker = UIView(frame: CGRect(x: 40, y: 80, width: 120, height: 44))
        root.view.addSubview(marker)
        source.marker = marker
        source.route = root.route
        host.layoutIfNeeded()
        XCTAssertEqual(source.repair(for: [], current: [.skills], destination: .skills,
                                     elapsed: 1, hasPendingRoute: false), .rebind)
        XCTAssertEqual(source.repair(for: [], current: [.skills], destination: .contextManagement,
                                     elapsed: 1, hasPendingRoute: false), .replace)
        XCTAssertEqual(source.repair(for: [], current: [.skills], destination: .tools,
                                     elapsed: 0.1, hasPendingRoute: false), .ignore)
        XCTAssertEqual(source.repair(for: [], current: [.skills], destination: .tools,
                                     elapsed: 1, hasPendingRoute: true), .ignore)

        let skills = RouteBackedPage(.skills)
        let skillsShell = UIViewController()
        skillsShell.addChild(skills)
        skills.view.frame = skillsShell.view.bounds
        skills.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        skillsShell.view.addSubview(skills.view)
        skills.didMove(toParent: skillsShell)
        nav.pushViewController(skillsShell, animated: false)
        host.layoutIfNeeded()
        XCTAssertEqual(source.repair(for: [], current: [.skills], destination: .tools,
                                     elapsed: 1, hasPendingRoute: false), .ignore)
        let detail = RouteBackedPage(.skillDetail(id: "a"))
        let skillMarker = UIView(frame: marker.frame)
        skills.view.addSubview(skillMarker)
        let skillSource = SettingsTapSource()
        skillSource.marker = skillMarker
        skillSource.route = skills.route
        XCTAssertEqual(skillSource.repair(for: [], current: [.skills], destination: .tools,
                                          elapsed: 1, hasPendingRoute: false), .ignore)
        XCTAssertEqual(skillSource.repair(for: [.skills], current: [.skills, .skillDetail(id: "a")],
                                          destination: .skillDetail(id: "a"), elapsed: 1, hasPendingRoute: false), .rebind)
        nav.pushViewController(detail, animated: false)
        host.layoutIfNeeded()
        XCTAssertEqual(skillSource.repair(for: [.skills], current: [.skills, .skillDetail(id: "a")],
                                          destination: .skillDetail(id: "b"), elapsed: 1, hasPendingRoute: false), .ignore)
        // UIKit popped the detail, but SwiftUI has not yet reconciled its path.
        XCTAssertTrue(nav.popViewController(animated: false) === detail)
        host.layoutIfNeeded()
        XCTAssertTrue(nav.visibleViewController === skillsShell)
        XCTAssertEqual(skillSource.repair(for: [.skills], current: [.skills, .skillDetail(id: "a")],
                                          destination: .skillDetail(id: "b"), elapsed: 1, hasPendingRoute: false), .replace)
        skillMarker.removeFromSuperview()
        XCTAssertEqual(skillSource.repair(for: [.skills], current: [.skills, .skillDetail(id: "a")],
                                          destination: .skillDetail(id: "b"), elapsed: 1, hasPendingRoute: false), .ignore)
    }

    func testHomeUsageOpensAndClosesWithoutASettingsParent() {
        var route: ToolSheet?
        var presented: [ToolSheet] = []
        let selection = Binding<ToolSheet?>(get: { route }, set: { next in
            route = next
            if let next { presented.append(next) }
        })
        let card = HomeUsageCard(activeToolSheet: selection)
        let sheet = StandaloneUsageSheet(activeToolSheet: selection)
        let host = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window = host
        for _ in 0..<2 {
            card.openUsage()
            card.openUsage() // A second tap during presentation must not enqueue a push.
            XCTAssertEqual(route, .usage)
            let controller = UIHostingController(rootView: sheet)
            host.rootViewController = controller
            host.makeKeyAndVisible()
            controller.view.layoutIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            controller.view.layoutIfNeeded()
            XCTAssertGreaterThan(controller.view.bounds.height, 0)
            sheet.close()
            XCTAssertNil(route)
            host.rootViewController = nil
        }
        XCTAssertEqual(presented, [.usage, .usage])
        route = .settings
        card.openUsage()
        sheet.close()
        XCTAssertEqual(route, .settings)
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
