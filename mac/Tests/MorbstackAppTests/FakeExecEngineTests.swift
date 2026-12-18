// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").

import Darwin
import Dispatch
import Foundation
import MorbstackKit
import XCTest

/// Unit tests for `FakeExecEngine`, `FakeExecEngineError`, and the `MorbstackAppTests`
/// copy of `TestHangWatchdog` (issue #51).
final class FakeExecEngineTests: XCTestCase {

    func testAcceptedConnectionCloseIsIdempotentAndDoesNotCloseReusedDescriptor() {
        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else {
            return XCTFail("pipe failed: \(String(cString: strerror(errno)))")
        }
        let writeEnd = pipeFDs[1]
        var replacementFD: Int32 = -1
        defer {
            if replacementFD >= 0 { Darwin.close(replacementFD) }
            Darwin.close(writeEnd)
        }

        let connection = FakeExecEngine.AcceptedConnection(fd: pipeFDs[0])
        XCTAssertFalse(connection.isClosed)
        XCTAssertEqual(connection.tryIsClosed, false)

        connection.close()
        XCTAssertTrue(connection.isClosed)
        XCTAssertEqual(connection.tryIsClosed, true)

        replacementFD = Darwin.dup(writeEnd)
        XCTAssertGreaterThanOrEqual(replacementFD, 0, "dup failed: \(String(cString: strerror(errno)))")

        // A second close() on the same AcceptedConnection must be a no-op even if the OS
        // reassigned the freed descriptor number to another open fd.
        connection.close()
        XCTAssertTrue(connection.isClosed)
        XCTAssertNotEqual(
            Darwin.fcntl(replacementFD, F_GETFD), -1,
            "second close() must not close a reused file descriptor")
    }

    func testStopClosesBothHandedOutAndPendingUntakenConnections() throws {
        let engine = try FakeExecEngine()
        defer { engine.stop() }

        let client1 = try UnixSocketClient.connect(path: engine.socketPath, timeout: 5)
        defer { Darwin.close(client1) }
        let taken = try XCTUnwrap(engine.nextConnection(timeout: 5), "first client connection should be accepted")

        let client2 = try UnixSocketClient.connect(path: engine.socketPath, timeout: 5)
        defer { Darwin.close(client2) }

        let pendingDeadline = Date().addingTimeInterval(2)
        while engine.pendingCount < 1 && Date() < pendingDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(engine.pendingCount, 1)

        let beforeStop = engine.diagnosticSummary()
        XCTAssertTrue(beforeStop.contains("stopped=false"), beforeStop)
        XCTAssertTrue(beforeStop.contains("pendingUntaken=1"), beforeStop)
        XCTAssertTrue(beforeStop.contains("openAccepted=2"), beforeStop)

        engine.stop()
        engine.stop()  // idempotent

        XCTAssertTrue(taken.isClosed)
        XCTAssertEqual(engine.pendingCount, 0)

        let afterStop = engine.diagnosticSummary()
        XCTAssertTrue(afterStop.contains("stopped=true"), afterStop)
        XCTAssertTrue(afterStop.contains("pendingUntaken=0"), afterStop)
        XCTAssertTrue(afterStop.contains("openAccepted=0"), afterStop)

        XCTAssertTrue(waitForClientEOF(client1, timeout: 2), "handed-out connection must observe EOF on stop()")
        XCTAssertTrue(waitForClientEOF(client2, timeout: 2), "pending untaken connection must observe EOF on stop()")

        let start = Date()
        XCTAssertNil(engine.nextConnection(timeout: 5))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "nextConnection() after stop() must return immediately")
    }

    func testStopUnblocksConcurrentNextConnectionWaiter() throws {
        let engine = try FakeExecEngine()
        defer { engine.stop() }

        let done = expectation(description: "nextConnection unblocked on stop")
        let box = OptionalConnectionBox()
        DispatchQueue(label: "test.fake.exec.waiter").async {
            box.set(engine.nextConnection(timeout: 5))
            done.fulfill()
        }

        Thread.sleep(forTimeInterval: 0.05)
        engine.stop()

        wait(for: [done], timeout: 2)
        XCTAssertNil(box.get())
    }

    func testWatchdogExpiryReportsTestNameAndEngineDiagnostics() throws {
        let engine = try FakeExecEngine()
        defer { engine.stop() }

        let expired = expectation(description: "watchdog expired")
        let captured = EngineMessageBox()
        let watchdog = TestHangWatchdog(
            testName: "-[DockerExecPTYSessionTests testSimulatedHang]",
            budget: 0.05,
            diagnostics: { [engine] in engine.diagnosticSummary() },
            onExpiry: { message in
                captured.set(message)
                expired.fulfill()
            })
        defer { watchdog.disarm() }

        wait(for: [expired], timeout: 5)
        let message = captured.get()
        XCTAssertTrue(message.contains("-[DockerExecPTYSessionTests testSimulatedHang]"), message)
        XCTAssertTrue(message.contains("0.05s budget"), message)
        XCTAssertTrue(message.contains("Fixture state: socket="), message)
        XCTAssertTrue(message.contains("stopped=false"), message)
    }

    func testDisarmedWatchdogNeverFires() {
        let expired = expectation(description: "watchdog must not expire")
        expired.isInverted = true
        let watchdog = TestHangWatchdog(
            testName: "-[DockerExecPTYSessionTests testFinished]",
            budget: 0.25,
            onExpiry: { _ in expired.fulfill() })
        watchdog.disarm()
        watchdog.disarm()

        wait(for: [expired], timeout: 0.5)
    }

    func testFakeExecEngineErrorPreservesStageDiagnostics() {
        let missing = FakeExecEngineError.missingConnection("start")
        let readFailed = FakeExecEngineError.requestReadFailed("create")
        XCTAssertTrue(missing.localizedDescription.contains("start"), missing.localizedDescription)
        XCTAssertTrue(readFailed.localizedDescription.contains("create"), readFailed.localizedDescription)
    }

    private func waitForClientEOF(_ fd: Int32, timeout: TimeInterval = 2) -> Bool {
        switch waitForEOF(fd, timeout: timeout) {
        case .eof, .error(ECONNRESET), .error(EPIPE):
            return true
        case .timedOut, .received, .error:
            return false
        }
    }
}

private final class OptionalConnectionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: FakeExecEngine.AcceptedConnection?

    func set(_ connection: FakeExecEngine.AcceptedConnection?) {
        lock.lock()
        value = connection
        lock.unlock()
    }

    func get() -> FakeExecEngine.AcceptedConnection? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class EngineMessageBox: @unchecked Sendable {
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
