// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").

import Foundation
import XCTest

/// The hang watchdog is test infrastructure for bounding CI stalls. If it silently
/// stopped firing, a hang would go back to being a 45-minute timeout with the wrong
/// test name in the log, so it is tested like production code. The expiry action is
/// injected here; the real one traps.
final class TestHangWatchdogTests: XCTestCase {

    func testExpiryNamesTheStuckTestAndIncludesFixtureDiagnostics() {
        let expired = expectation(description: "watchdog expired")
        let captured = MessageBox()
        let watchdog = TestHangWatchdog(
            testName: "-[Example testThatHangs]",
            budget: 0.05,
            diagnostics: { "pending=2" },
            onExpiry: { message in
                captured.set(message)
                expired.fulfill()
            })
        defer { watchdog.disarm() }

        wait(for: [expired], timeout: 5)
        let message = captured.get()
        XCTAssertTrue(message.contains("-[Example testThatHangs]"), message)
        XCTAssertTrue(message.contains("0.05s budget"), message)
        XCTAssertTrue(message.contains("Fixture state: pending=2"), message)
    }

    func testDisarmedWatchdogNeverFires() {
        let expired = expectation(description: "watchdog must not expire")
        expired.isInverted = true
        let watchdog = TestHangWatchdog(
            testName: "-[Example testThatFinished]",
            budget: 0.25,
            onExpiry: { _ in expired.fulfill() })
        watchdog.disarm()
        watchdog.disarm()  // idempotent

        wait(for: [expired], timeout: 0.5)
    }

    func testExpiryFiresAtMostOnce() {
        let expired = expectation(description: "watchdog expired once")
        expired.assertForOverFulfill = true
        let watchdog = TestHangWatchdog(
            testName: "-[Example testOnce]",
            budget: 0.01,
            onExpiry: { _ in expired.fulfill() })
        defer { watchdog.disarm() }

        wait(for: [expired], timeout: 5)
        Thread.sleep(forTimeInterval: 0.1)
    }
}

private final class MessageBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""

    func set(_ newValue: String) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
