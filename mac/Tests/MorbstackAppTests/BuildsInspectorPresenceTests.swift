// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").

import XCTest

@testable import MorbstackAppCore

/// The Builds search glyph is offered only when `BuildsInspectorPresence.isMounted`
/// is true, because the search field is attached to inspector content. Every empty,
/// idle, loading, unavailable, or fixture state must therefore report "not mounted"
/// so the glyph is hidden rather than toggling search with nowhere to show it.
final class BuildsInspectorPresenceTests: XCTestCase {

    private func mounted(
        _ scope: BuildDataScope,
        available: Bool = true,
        cache: Bool = false,
        history: BuildxHistoryLoadState = .idle,
        historyRecords: Bool = false
    ) -> Bool {
        BuildsInspectorPresence.isMounted(
            scope: scope,
            externalBuildOperationsAreAvailable: available,
            hasCacheRecords: cache,
            historyState: history,
            hasHistoryRecords: historyRecords)
    }

    func testEmptyCacheDoesNotMountInspectorOrOfferSearch() {
        XCTAssertFalse(mounted(.cache, cache: false))
        XCTAssertFalse(mounted(.cache, available: false, cache: false))
    }

    func testCacheWithRecordsMountsInspector() {
        XCTAssertTrue(mounted(.cache, cache: true))
        // Fixture data still renders the cache table and its inspector.
        XCTAssertTrue(mounted(.cache, available: false, cache: true))
    }

    func testHistoryWithoutLoadedRecordsDoesNotMountInspector() {
        XCTAssertFalse(mounted(.history, history: .idle))
        XCTAssertFalse(mounted(.history, history: .loading))
        XCTAssertFalse(mounted(.history, history: .unavailable("builder offline")))
        XCTAssertFalse(mounted(.history, history: .loaded, historyRecords: false))
    }

    func testHistoryStaleRecordsDoNotMountWhileNotLoaded() {
        // A refresh puts the state back to `.loading`/`.unavailable` while the
        // previous records may still be in memory; the content shows the empty
        // state, so the glyph must disappear with it.
        XCTAssertFalse(mounted(.history, history: .loading, historyRecords: true))
        XCTAssertFalse(
            mounted(.history, history: .unavailable("failed"), historyRecords: true))
    }

    func testLoadedHistoryWithRecordsMountsInspector() {
        XCTAssertTrue(mounted(.history, history: .loaded, historyRecords: true))
    }

    func testFixtureHistoryIsNeverMounted() {
        XCTAssertFalse(
            mounted(.history, available: false, history: .loaded, historyRecords: true))
    }

    func testScopesAreIndependent() {
        // Cache records don't mount History's inspector, and vice versa.
        XCTAssertFalse(mounted(.history, cache: true, history: .idle))
        XCTAssertFalse(mounted(.cache, cache: false, history: .loaded, historyRecords: true))
    }
}
