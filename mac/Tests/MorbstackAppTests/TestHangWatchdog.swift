// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").

import Dispatch
import Foundation

// A verbatim copy of `MorbstackKitTests/TestHangWatchdog.swift`. SwiftPM test targets
// cannot import one another, and adding a shared test-support target to Package.swift
// is out of scope for this fix. Keep the two copies identical. The Kit copy carries
// the full behavioural tests; `FakeExecEngineTests` covers this copy's expiry path.

/// Bounds one test's wall-clock time and, if the budget runs out, names the test that
/// is actually stuck before failing the run. See the Kit copy for the full rationale.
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
