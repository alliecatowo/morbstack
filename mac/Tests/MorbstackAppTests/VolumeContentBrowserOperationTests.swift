// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0.

import XCTest

@testable import MorbstackAppCore

final class VolumeContentBrowserOperationTests: XCTestCase {

    func testBrowserDeniesFixtureAndNonLocalVolumes() {
        XCTAssertFalse(TrackCVolumeInspector.canBrowse(
            driver: "local", isFixture: true, isBusy: false))
        XCTAssertFalse(TrackCVolumeInspector.canBrowse(
            driver: "nfs", isFixture: false, isBusy: false))
        XCTAssertFalse(TrackCVolumeInspector.canBrowse(
            driver: "local", isFixture: false, isBusy: true))
        XCTAssertTrue(TrackCVolumeInspector.canBrowse(
            driver: "local", isFixture: false, isBusy: false))
    }

    func testOnlyCurrentRequestForStillSelectedVolumeCanPublish() {
        var operation = VolumeContentBrowserOperation(volumeName: "project-data")
        let olderRequest = UUID()
        let currentRequest = UUID()
        operation.activeRequestID = currentRequest

        XCTAssertTrue(operation.accepts(
            requestID: currentRequest, selectedVolumeName: "project-data"))
        XCTAssertFalse(operation.accepts(
            requestID: olderRequest, selectedVolumeName: "project-data"))
        XCTAssertFalse(operation.accepts(
            requestID: currentRequest, selectedVolumeName: "another-volume"))
        XCTAssertFalse(operation.accepts(
            requestID: currentRequest, selectedVolumeName: nil))
    }
}
