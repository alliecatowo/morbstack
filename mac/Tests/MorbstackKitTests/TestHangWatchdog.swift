// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").

import Dispatch
import Foundation

/// Bounds one test's wall-clock time and, if the budget runs out, names the test that
/// is actually stuck before failing the run.
///
/// Why this exists: CI reported three silent 15–45 minute stalls "in"
/// `DockerBindMountPreflightTests.testHostDaemonSocketDiscoveryLinkMountIsRewrittenThroughSymlinkResolution`,
/// a pure in-memory test with no I/O. When `swift test`'s output is piped, the last
/// line the log shows is not proof of the test that is running. The watchdog runs on
/// its own queue, so a blocked main thread cannot stop it. It flushes stdout first,
/// so any buffered XCTest progress lines appear, then prints the stuck test's name and
/// fixture state to stderr, then traps. A hang becomes a bounded, attributable failure
/// instead of a job timeout. The watchdog never passes, skips or relaxes anything.
///
/// The test creates it in `setUp` and must `disarm()` it at the very end of
/// `tearDown`, so a hang during teardown is also covered.
final class TestHangWatchdog: @unchecked Sendable {

    typealias Expiry = @Sendable (String) -> Void

    /// Flush, report, trap. Trapping (not `XCTFail`) is deliberate: the hung test's
    /// thread cannot be unwound from here, and a fast crash beats a 45-minute timeout.
    static let failLoudly: Expiry = { message in
        fflush(stdout)
        FileHandle.standardError.write(Data(("\n" + message + "\n").utf8))
        fflush(stderr)
        fatalError(message)
    }

    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var fired = false

    /// - Parameters:
    ///   - testName: Usually `XCTestCase.name`.
    ///   - budget: Wall-clock seconds the whole test (setUp through tearDown) may take.
    ///   - diagnostics: Extra fixture state to print on expiry. Runs on the watchdog
    ///     queue while the test thread may be wedged, so it must not block.
    ///   - onExpiry: Injected only by the watchdog's own tests.
    init(
        testName: String,
        budget: TimeInterval,
        diagnostics: @escaping @Sendable () -> String = { "" },
        onExpiry: @escaping Expiry = TestHangWatchdog.failLoudly
    ) {
        let started = ProcessInfo.processInfo.systemUptime
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "test.hang.watchdog"))
        source.schedule(deadline: .now() + budget)
        source.setEventHandler { [weak self] in
            guard let self, self.claimExpiry() else { return }
            let elapsed = String(format: "%.1f", ProcessInfo.processInfo.systemUptime - started)
            var message = "TestHangWatchdog: \(testName) exceeded its \(budget)s budget (elapsed \(elapsed)s); "
                + "this test, not the last line flushed to the log, is the one that hung."
            let extra = diagnostics()
            if !extra.isEmpty { message += " Fixture state: \(extra)" }
            onExpiry(message)
        }
        timer = source
        source.resume()
    }

    /// Stops the watchdog. Idempotent; safe to call from any thread.
    func disarm() {
        lock.lock()
        let source = timer
        timer = nil
        lock.unlock()
        source?.cancel()
    }

    deinit {
        timer?.cancel()
    }

    /// `true` exactly once, and never after `disarm()`.
    private func claimExpiry() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard timer != nil, !fired else { return false }
        fired = true
        return true
    }
}
