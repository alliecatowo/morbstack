// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").
//
// Focused regression tests for the sidebar engine-status footer layout insets,
// accessibility identifier, and route/state consistency.

import Foundation
import SwiftUI
import XCTest

@testable import MorbstackAppCore

final class SidebarFooterTests: XCTestCase {

    func testContentInsetsProvideClearanceAboveWindowEdgeAndScrolledRows() {
        let insets = EngineFooterLayout.contentInsets

        XCTAssertGreaterThanOrEqual(insets.bottom, EngineFooterLayout.minimumBottomClearance)
        XCTAssertGreaterThanOrEqual(insets.bottom, insets.top)
        XCTAssertGreaterThan(insets.top, 0)
        XCTAssertGreaterThanOrEqual(insets.leading, 12)
        XCTAssertGreaterThanOrEqual(insets.trailing, 12)
    }

    func testAccessibilityIdentifierFollowsAppSidebarConvention() {
        XCTAssertEqual(EngineFooterLayout.accessibilityIdentifier, "app.sidebar.engineStatus")
    }

    @MainActor
    func testRunningStatusRemainsConsistentAcrossContainersImagesAndDisk() {
        let model = AppModel(launchOptions: .none)
        model.engine = EngineStatus(
            state: "running",
            vmState: "running",
            version: "0.4.2",
            reachable: true)

        for route in [Nav.containers, Nav.images, Nav.disk] {
            model.selection = route
            let footer = EngineFooter(model: model)

            XCTAssertEqual(footer.title, "Engine running")
            XCTAssertEqual(footer.symbol, "checkmark.circle")
            XCTAssertEqual(footer.accessibilityLabel, "Engine running")
            XCTAssertEqual(footer.accessibilityHint, "Engine status")
            XCTAssertTrue(footer.subtitle.contains("VM: running"))
            XCTAssertTrue(footer.subtitle.contains("morbstackd 0.4.2"))
            XCTAssertTrue(footer.tooltip.contains("Control socket: connected"))
        }
    }

    @MainActor
    func testFixtureLaunchUsesProvenanceMetadata() {
        let model = AppModel.forLaunch(LaunchOptions(arguments: ["/app", "--tour-fixtures"]))
        let footer = EngineFooter(model: model)

        XCTAssertEqual(footer.title, "Fixture Data")
        XCTAssertEqual(footer.symbol, "testtube.2")
        XCTAssertEqual(footer.accessibilityLabel, FixtureProvenance.developerTour.accessibilityLabel)
        XCTAssertEqual(footer.accessibilityHint, "Fixture data provenance")
        XCTAssertEqual(footer.subtitle, FixtureProvenance.developerTour.detail)
        XCTAssertEqual(footer.tooltip, FixtureProvenance.developerTour.detail)
    }

    @MainActor
    func testNonRunningStatesExposeMatchingSymbolsAndSocketTooltip() {
        let model = AppModel(launchOptions: .none)

        model.engine = .unknown
        let stoppedFooter = EngineFooter(model: model)
        XCTAssertEqual(stoppedFooter.title, "Engine stopped")
        XCTAssertEqual(stoppedFooter.symbol, "stop.circle")
        XCTAssertTrue(stoppedFooter.tooltip.contains("Control socket: unavailable"))

        model.engine = EngineStatus(state: "suspended", vmState: "suspended", version: nil, reachable: true)
        let suspendedFooter = EngineFooter(model: model)
        XCTAssertEqual(suspendedFooter.title, "Suspended")
        XCTAssertEqual(suspendedFooter.symbol, "pause.circle")
        XCTAssertTrue(suspendedFooter.tooltip.contains("Control socket: connected"))

        model.engine = EngineStatus(state: "starting", vmState: "starting", version: nil, reachable: true)
        let startingFooter = EngineFooter(model: model)
        XCTAssertEqual(startingFooter.title, "Starting…")
        XCTAssertEqual(startingFooter.symbol, "arrow.triangle.2.circlepath.circle")

        model.engine = EngineStatus(state: "error", vmState: "error", version: nil, reachable: true)
        let errorFooter = EngineFooter(model: model)
        XCTAssertEqual(errorFooter.title, "Engine error")
        XCTAssertEqual(errorFooter.symbol, "exclamationmark.triangle")
    }
}
