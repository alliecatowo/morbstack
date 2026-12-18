// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.

// Coverage for the interactive `docker exec` transport: the hijacked start
// connection, resize coalescing, the non-TTY demultiplexed shape, and exit reporting.
//
// `DockerExecPTYSession` dials a real unix socket (`UnixSocketClient.connect`, exactly
// like `DockerClient` does), so a fake has to be a real listener rather than a mock
// object substituted for the client. `FakeExecEngine` binds one under `/tmp` — not the
// scratchpad, and not a long descriptive name — because `sun_path` on Darwin has a
// 104-byte ceiling and a temp directory's own path already eats a third of it.

import Darwin
import Dispatch
import Foundation
import MorbstackKit
import XCTest

@testable import MorbstackAppCore

// MARK: - Fake engine

/// Errors thrown by `FakeExecEngine` test helpers when a scripted step fails.
enum FakeExecEngineError: Error, LocalizedError, Equatable {
    case missingConnection(String)
    case requestReadFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingConnection(let stage):
            return "FakeExecEngine: timed out waiting for the \(stage) connection"
        case .requestReadFailed(let stage):
            return "FakeExecEngine: timed out or failed reading the \(stage) request"
        }
    }
}

/// A scripted Docker Engine for exactly the calls an exec session makes: `POST
/// .../exec` (create), `POST /exec/{id}/start` (the hijack), `POST /exec/{id}/resize`,
/// `GET /exec/{id}/json` (inspect), and `GET /containers/{id}/json`. Each is its own
/// connection — `DockerClient`'s one-shot calls always are — so the fake simply hands
/// every accepted connection to the test in the order it arrives and lets the test
/// drive the read/write bytes directly, the same discipline
/// `DockerRequestFramingTests` uses for the proxy's own socket pairs.
///
/// **Descriptor ownership.** Every accepted descriptor is wrapped in one
/// ``AcceptedConnection`` and owned by the engine until ``stop()``. Before this change
/// the fixture handed out bare `Int32`s, and two things could make it hang:
///
/// - Several tests closed the hijacked start fd explicitly and then again from a
///   `defer`. By the second close, the number had usually been reused by the next
///   accepted connection or by a production client socket, so the stale close killed
///   a descriptor something else was using.
/// - `stop()` never closed connections that were accepted but not yet taken by the
///   test, such as a late coalesced resize. `DockerClient`'s blocking `read(2)` has no
///   receive timeout, so the client on the other end waited for an answer forever.
///
/// Now `close()` is idempotent per connection object (never per number), and
/// `stop()` closes every connection the engine has accepted, so no client is left
/// waiting on a peer that will never answer.
final class FakeExecEngine: @unchecked Sendable {

    /// One accepted descriptor, closed exactly once no matter how many owners ask.
    final class AcceptedConnection: @unchecked Sendable {
        /// Valid only while the connection is open. Never use it after `close()`.
        let fd: Int32
        private let lock = NSLock()
        private var closed = false

        init(fd: Int32) { self.fd = fd }

        deinit { close() }

        var isClosed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return closed
        }

        /// Non-blocking closed check for the hang watchdog's diagnostic snapshot.
        var tryIsClosed: Bool? {
            guard lock.try() else { return nil }
            defer { lock.unlock() }
            return closed
        }

        /// Idempotent. A second call is a no-op rather than a `close(2)` on a number
        /// that may already belong to some other socket.
        func close() {
            lock.lock()
            let shouldClose = !closed
            closed = true
            lock.unlock()
            if shouldClose { Darwin.close(fd) }
        }
    }

    let socketPath: String
    private let directory: String
    private let server: UnixSocketServer
    private let lock = NSLock()
    private var pending: [AcceptedConnection] = []
    private var accepted: [AcceptedConnection] = []
    private var stopped = false
    private let semaphore = DispatchSemaphore(value: 0)

    init() throws {
        var template = Array("/tmp/morbexec.XXXXXX".utf8CString)
        let bound = template.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let base = buffer.baseAddress else { return nil }
            guard mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        }
        guard let directory = bound else {
            throw MorbError.io("mkdtemp failed: \(String(cString: strerror(errno)))")
        }
        self.directory = directory
        self.socketPath = directory + "/e.sock"
        self.server = UnixSocketServer(path: socketPath, queue: DispatchQueue(label: "test.fake.exec.engine"))
        server.onConnection = { [weak self] fd in
            guard let self else {
                Darwin.close(fd)
                return
            }
            let connection = AcceptedConnection(fd: fd)
            self.lock.lock()
            let isStopped = self.stopped
            if !isStopped {
                self.pending.append(connection)
                self.accepted.append(connection)
            }
            self.lock.unlock()
            guard !isStopped else {
                // A connection that raced `stop()` must not outlive the engine.
                connection.close()
                return
            }
            self.semaphore.signal()
        }
        do {
            try server.start()
        } catch {
            try? FileManager.default.removeItem(atPath: directory)
            throw error
        }
    }

    deinit {
        stop()
    }

    /// The next accepted connection, in arrival order. `nil` on timeout or stop — used
    /// both to fetch an expected connection and, deliberately, to confirm one never
    /// arrives. The engine keeps ownership: the caller may `close()` it early, and
    /// `stop()` closes it otherwise.
    func nextConnection(timeout: TimeInterval = 5) -> AcceptedConnection? {
        lock.lock()
        let alreadyStopped = stopped
        lock.unlock()
        guard !alreadyStopped else { return nil }

        guard semaphore.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, !pending.isEmpty else { return nil }
        return pending.removeFirst()
    }

    /// Accepted connections no test has taken yet.
    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }

    /// Stops listening, then closes every connection this engine ever accepted, both
    /// handed-out and pending. Idempotent. After it returns, no client of this engine
    /// is blocked on a peer that can still answer, so it gets EOF instead of waiting
    /// forever.
    func stop() {
        lock.lock()
        let shouldSignal = !stopped
        stopped = true
        let owned = accepted
        accepted.removeAll()
        pending.removeAll()
        lock.unlock()
        if shouldSignal { semaphore.signal() }
        for connection in owned { connection.close() }
        server.stop()
        try? FileManager.default.removeItem(atPath: directory)
    }

    /// Non-blocking snapshot for the hang watchdog. It runs off the test thread while
    /// that thread may be wedged, so it uses `try()` and never waits on the lock.
    func diagnosticSummary() -> String {
        guard lock.try() else { return "engine lock held (socket \(socketPath))" }
        let pendingCount = pending.count
        let openCount = accepted.filter { $0.tryIsClosed != true }.count
        let isStopped = stopped
        lock.unlock()
        return "socket=\(socketPath) stopped=\(isStopped) pendingUntaken=\(pendingCount) openAccepted=\(openCount)"
    }
}

// MARK: - Raw HTTP helpers over an accepted fd

/// Polls `fd` for `events` until `deadline`, retrying on `EINTR`.
private func pollSocket(_ fd: Int32, events: Int16, deadline: Date) -> (result: Int32, revents: Int16) {
    while true {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return (0, 0) }
        let timeoutMs = max(1, Int32(min((remaining * 1000).rounded(.up), Double(Int32.max))))
        var poller = pollfd(fd: fd, events: events, revents: 0)
        let result = withUnsafeMutablePointer(to: &poller) { Darwin.poll($0, 1, timeoutMs) }
        if result < 0 && errno == EINTR { continue }
        return (result, poller.revents)
    }
}

/// Writes all of `data` to `fd` using `poll(2)` + `MSG_DONTWAIT`, bounded by `timeout`.
@discardableResult
private func writeAll(_ fd: Int32, _ data: Data, timeout: TimeInterval = 5) -> Bool {
    guard fd >= 0 else { return false }
    var remaining = data
    let deadline = Date().addingTimeInterval(timeout)
    while !remaining.isEmpty {
        let polled = pollSocket(fd, events: Int16(POLLOUT), deadline: deadline)
        guard polled.result > 0 else { return false }
        if (polled.revents & Int16(POLLNVAL)) != 0 { return false }
        if (polled.revents & Int16(POLLERR | POLLHUP)) != 0 && (polled.revents & Int16(POLLOUT)) == 0 {
            return false
        }
        let written: Int = remaining.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            while true {
                let n = Darwin.send(fd, base, raw.count, MSG_DONTWAIT)
                if n < 0 && errno == EINTR { continue }
                return n
            }
        }
        if written < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK { continue }
            return false
        }
        if written == 0 { return false }
        remaining = remaining.dropFirst(written)
    }
    return true
}

/// Reads one HTTP/1.1 request head plus its `Content-Length` body from a raw,
/// already-accepted descriptor. Bounded by `timeout` via `poll(2)` + `MSG_DONTWAIT`
/// rather than the blocking reads the production code uses, because a test that hangs
/// forever on a script it got wrong is a worse failure mode than one that times out
/// with a message.
private func recvRequest(_ fd: Int32, timeout: TimeInterval = 5) -> (head: HTTPRequestHead, body: Data)? {
    guard fd >= 0 else { return nil }
    var buffer = Data()
    var head: HTTPRequestHead?
    var consumed = 0
    let deadline = Date().addingTimeInterval(timeout)
    var chunk = [UInt8](repeating: 0, count: 64 * 1024)

    while true {
        if let parsedHead = head {
            let bodyLength = max(0, parsedHead.headers["content-length"].flatMap(Int.init) ?? 0)
            if buffer.count - consumed >= bodyLength {
                let start = buffer.startIndex + consumed
                let body = buffer.subdata(in: start..<(start + bodyLength))
                return (parsedHead, body)
            }
        }
        let polled = pollSocket(fd, events: Int16(POLLIN), deadline: deadline)
        guard polled.result > 0 else { break }
        if (polled.revents & Int16(POLLNVAL)) != 0 { break }
        let n: Int = chunk.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            while true {
                let count = Darwin.recv(fd, base, raw.count, MSG_DONTWAIT)
                if count < 0 && errno == EINTR { continue }
                return count
            }
        }
        if n < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK { continue }
            break
        }
        guard n > 0 else { break }
        buffer.append(contentsOf: chunk[0..<n])
        if head == nil, let parsed = try? MinimalHTTP.parseRequestHead(buffer) {
            head = parsed.head
            consumed = parsed.consumed
        }
    }
    return nil
}

/// Builds one HTTP/1.1 response. `extraBytes` lets a test append stream output to the
/// exact same `write(2)` as the head, which is the only way to reproduce "the engine's
/// first output arrived in the same read as the hijack confirmation".
private func httpResponse(
    status: Int, reason: String, headers: [String: String] = [:], body: Data = Data(), extraBytes: Data = Data()
) -> Data {
    var text = "HTTP/1.1 \(status) \(reason)\r\n"
    var sawContentLength = false
    for (name, value) in headers {
        text += "\(name): \(value)\r\n"
        if name.lowercased() == "content-length" { sawContentLength = true }
    }
    if !sawContentLength { text += "Content-Length: \(body.count)\r\n" }
    text += "\r\n"
    return Data(text.utf8) + body + extraBytes
}

/// Reads whatever arrives on `fd` within `timeout`, stopping as soon as `atLeast` bytes
/// have accumulated.
private func readAvailable(_ fd: Int32, atLeast: Int = 1, timeout: TimeInterval = 5) -> Data {
    guard fd >= 0 else { return Data() }
    var out = Data()
    let deadline = Date().addingTimeInterval(timeout)
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while out.count < atLeast, Date() < deadline {
        let polled = pollSocket(fd, events: Int16(POLLIN), deadline: deadline)
        guard polled.result > 0 else { break }
        if (polled.revents & Int16(POLLNVAL)) != 0 { break }
        let n: Int = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            while true {
                let count = Darwin.recv(fd, base, raw.count, MSG_DONTWAIT)
                if count < 0 && errno == EINTR { continue }
                return count
            }
        }
        if n < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK { continue }
            break
        }
        if n == 0 { break }
        out.append(contentsOf: buffer[0..<n])
    }
    return out
}

enum EOFWaitResult: Equatable {
    case eof
    case timedOut
    case received(Data)
    case error(Int32)
}

/// Waits up to `timeout` for `fd` to observe EOF, distinguishing an actual close/half-close
/// from a timeout or unexpected bytes.
func waitForEOF(_ fd: Int32, timeout: TimeInterval = 5) -> EOFWaitResult {
    guard fd >= 0 else { return .error(EBADF) }
    let deadline = Date().addingTimeInterval(timeout)
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let polled = pollSocket(fd, events: Int16(POLLIN), deadline: deadline)
        if polled.result == 0 { return .timedOut }
        if polled.result < 0 { return .error(errno) }
        if (polled.revents & Int16(POLLNVAL)) != 0 { return .error(EBADF) }
        let n: Int = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            while true {
                let count = Darwin.recv(fd, base, raw.count, MSG_DONTWAIT)
                if count < 0 && errno == EINTR { continue }
                return count
            }
        }
        if n == 0 { return .eof }
        if n < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK { continue }
            return .error(errno)
        }
        return .received(Data(buffer[0..<n]))
    }
}

/// Parses `h=` and `w=` off a resize request's query string.
private func resizeQuery(_ target: String) -> (h: Int, w: Int)? {
    guard let mark = target.firstIndex(of: "?") else { return nil }
    var h: Int?
    var w: Int?
    for pair in target[target.index(after: mark)...].split(separator: "&") {
        let parts = pair.split(separator: "=", maxSplits: 1)
        guard parts.count == 2 else { continue }
        if parts[0] == "h" { h = Int(parts[1]) }
        if parts[0] == "w" { w = Int(parts[1]) }
    }
    guard let h, let w else { return nil }
    return (h, w)
}

// MARK: - Collected callbacks

/// Everything a test needs to observe from a session's callbacks, behind one lock —
/// the callbacks fire on `callbackQueue` (a background queue in these tests, since
/// `.main` never spins during `XCTestCase`), which is a different thread than the one
/// driving the fake engine.
private final class SessionObserver: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var output = Data()
    private(set) var stderrOutput = Data()
    private(set) var started = false
    private(set) var terminations: [DockerExecPTYSession.TerminationReason] = []

    let startedExpectation = XCTestExpectation(description: "started")
    let terminationExpectation = XCTestExpectation(description: "terminated")

    func attach(to session: DockerExecPTYSession) {
        session.onOutput = { [weak self] data in
            guard let self else { return }
            self.lock.lock()
            self.output.append(data)
            self.lock.unlock()
        }
        session.onStderr = { [weak self] data in
            guard let self else { return }
            self.lock.lock()
            self.stderrOutput.append(data)
            self.lock.unlock()
        }
        session.onStarted = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.started = true
            self.lock.unlock()
            self.startedExpectation.fulfill()
        }
        session.onTermination = { [weak self] reason in
            guard let self else { return }
            self.lock.lock()
            self.terminations.append(reason)
            self.lock.unlock()
            self.terminationExpectation.fulfill()
        }
    }

    func snapshotOutput() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return output
    }

    func snapshotStderr() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return stderrOutput
    }

    func snapshotTerminations() -> [DockerExecPTYSession.TerminationReason] {
        lock.lock()
        defer { lock.unlock() }
        return terminations
    }

    func waitForOutput(atLeast count: Int, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if snapshotOutput().count >= count { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return snapshotOutput().count >= count
    }
}

// MARK: - Tests

final class DockerExecPTYSessionTests: XCTestCase {

    private var engine: FakeExecEngine!
    private var client: DockerClient!
    private var watchdog: TestHangWatchdog?

    /// Every wait in these tests is bounded at 5s or less, and the longest test chains
    /// about ten of them, so a healthy run is far below this budget. Exceeding it
    /// means a real hang, which the watchdog reports by test name with the fake
    /// engine's descriptor state (issue #51).
    private static let hangBudget: TimeInterval = 120

    override func setUpWithError() throws {
        try super.setUpWithError()
        let engine = try FakeExecEngine()
        self.engine = engine
        client = DockerClient(socketPath: engine.socketPath)
        watchdog = TestHangWatchdog(
            testName: name,
            budget: Self.hangBudget,
            diagnostics: { [engine] in engine.diagnosticSummary() })
    }

    override func tearDown() {
        engine?.stop()
        engine = nil
        client = nil
        super.tearDown()
        watchdog?.disarm()
        watchdog = nil
    }

    private func makeSession(tty: Bool, command: [String] = ["/bin/sh"]) -> DockerExecPTYSession {
        DockerExecPTYSession(
            client: client,
            options: .init(containerID: "c1", command: command, tty: tty, initialColumns: 80, initialRows: 24),
            callbackQueue: DispatchQueue(label: "test.exec.callbacks"))
    }

    /// Services the `POST .../containers/{id}/exec` create call, answering the given
    /// exec ID.
    private func serviceCreate(execID: String, timeout: TimeInterval = 5) throws {
        guard let connection = engine.nextConnection(timeout: timeout) else {
            XCTFail("the create request never arrived")
            throw FakeExecEngineError.missingConnection("create")
        }
        defer { connection.close() }
        let fd = connection.fd
        guard let request = recvRequest(fd, timeout: timeout) else {
            XCTFail("could not read the create request")
            throw FakeExecEngineError.requestReadFailed("create")
        }
        XCTAssertEqual(request.head.method, "POST")
        XCTAssertTrue(request.head.target.hasSuffix("/containers/c1/exec"), request.head.target)
        let body = Data(#"{"Id":"\#(execID)"}"#.utf8)
        XCTAssertTrue(writeAll(fd, httpResponse(status: 201, reason: "Created", body: body), timeout: timeout))
    }

    /// Services the hijacked `POST /exec/{id}/start`, asserting the Upgrade headers and
    /// body the CLI itself would send, then answers with `responseHead` (plus any
    /// `extraBytes` written in the very same packet). Returns the live connection for
    /// the test to keep driving. It is safe to `close()` early and again from a
    /// `defer`, and the engine closes it at teardown if the test never does.
    @discardableResult
    private func serviceStart(
        execID: String, tty: Bool, statusLine: (Int, String), headers: [String: String], extraBytes: Data = Data(),
        timeout: TimeInterval = 5
    ) throws -> FakeExecEngine.AcceptedConnection {
        guard let connection = engine.nextConnection(timeout: timeout) else {
            XCTFail("the start request never arrived")
            throw FakeExecEngineError.missingConnection("start")
        }
        let fd = connection.fd
        guard let request = recvRequest(fd, timeout: timeout) else {
            connection.close()
            XCTFail("could not read the start request")
            throw FakeExecEngineError.requestReadFailed("start")
        }
        XCTAssertEqual(request.head.method, "POST")
        XCTAssertTrue(request.head.target.hasSuffix("/exec/\(execID)/start"), request.head.target)
        XCTAssertEqual(request.head.headers["connection"], "Upgrade")
        XCTAssertEqual(request.head.headers["upgrade"], "tcp")
        XCTAssertEqual(String(decoding: request.body, as: UTF8.self), #"{"Detach":false,"Tty":\#(tty)}"#)

        let response = httpResponse(status: statusLine.0, reason: statusLine.1, headers: headers, extraBytes: extraBytes)
        XCTAssertTrue(writeAll(fd, response, timeout: timeout))
        return connection
    }

    /// Services one `/exec/{id}/resize` call, asserting the `h=rows&w=columns` mapping
    /// when `expected` is provided, and answers with a bare `200`.
    @discardableResult
    private func serviceResize(
        execID: String, expected: (columns: Int, rows: Int)? = nil, timeout: TimeInterval = 5
    ) -> (h: Int, w: Int)? {
        guard let connection = engine.nextConnection(timeout: timeout) else { return nil }
        defer { connection.close() }
        let fd = connection.fd
        guard let request = recvRequest(fd, timeout: timeout) else {
            XCTFail("could not read a resize request")
            return nil
        }
        XCTAssertTrue(request.head.target.contains("/exec/\(execID)/resize"), request.head.target)
        let query = resizeQuery(request.head.target)
        XCTAssertNotNil(query, "resize query missing h/w: \(request.head.target)")
        if let expected {
            XCTAssertEqual(query?.h, expected.rows, "h must carry rows")
            XCTAssertEqual(query?.w, expected.columns, "w must carry columns")
        }
        XCTAssertTrue(writeAll(fd, httpResponse(status: 200, reason: "OK"), timeout: timeout))
        return query
    }

    /// Services `GET /exec/{id}/json`, answering the given running/exit-code shape.
    private func serviceInspect(execID: String, running: Bool, exitCode: Int?, timeout: TimeInterval = 5) {
        guard let connection = engine.nextConnection(timeout: timeout) else {
            return XCTFail("the inspect request never arrived")
        }
        defer { connection.close() }
        let fd = connection.fd
        guard let request = recvRequest(fd, timeout: timeout) else {
            return XCTFail("could not read the inspect request")
        }
        XCTAssertTrue(request.head.target.hasSuffix("/exec/\(execID)/json"), request.head.target)
        var fields = [#""Running":\#(running)"#]
        if let exitCode { fields.append(#""ExitCode":\#(exitCode)"#) }
        let body = Data("{\(fields.joined(separator: ","))}".utf8)
        XCTAssertTrue(writeAll(fd, httpResponse(status: 200, reason: "OK", body: body), timeout: timeout))
    }

    /// Services `GET /containers/{id}/json`, answering `State.Running`.
    private func serviceContainerRunning(running: Bool, timeout: TimeInterval = 5) {
        guard let connection = engine.nextConnection(timeout: timeout) else {
            return XCTFail("the container inspect request never arrived")
        }
        defer { connection.close() }
        let fd = connection.fd
        guard let request = recvRequest(fd, timeout: timeout) else {
            return XCTFail("could not read the container inspect request")
        }
        XCTAssertTrue(request.head.target.hasSuffix("/containers/c1/json"), request.head.target)
        let body = Data(#"{"State":{"Running":\#(running)}}"#.utf8)
        XCTAssertTrue(writeAll(fd, httpResponse(status: 200, reason: "OK", body: body), timeout: timeout))
    }

    // MARK: 1. Happy path TTY

    func testHappyPathTTYWithLeftoverBytesEchoAndCleanExit() throws {
        let execID = "exec-tty-1"
        let observer = SessionObserver()
        let session = makeSession(tty: true)
        observer.attach(to: session)

        session.start()
        try serviceCreate(execID: execID)
        let start = try serviceStart(
            execID: execID, tty: true,
            statusLine: (101, "UPGRADED"),
            headers: ["Connection": "Upgrade", "Upgrade": "tcp"],
            extraBytes: Data("hello\r\n".utf8))
        defer { start.close() }
        let startFD = start.fd

        wait(for: [observer.startedExpectation], timeout: 5)
        _ = serviceResize(execID: execID, expected: (columns: 80, rows: 24))

        XCTAssertTrue(observer.waitForOutput(atLeast: 7), "the leftover bytes after the 101 head must reach onOutput")
        XCTAssertEqual(String(decoding: observer.snapshotOutput(), as: UTF8.self), "hello\r\n")

        session.send(Data("echo\n".utf8))
        let echoed = readAvailable(startFD, atLeast: 5)
        XCTAssertEqual(String(decoding: echoed, as: UTF8.self), "echo\n")

        XCTAssertTrue(writeAll(startFD, Data("more\r\n".utf8)))
        XCTAssertTrue(observer.waitForOutput(atLeast: 13))
        XCTAssertEqual(String(decoding: observer.snapshotOutput(), as: UTF8.self), "hello\r\nmore\r\n")

        start.close()
        serviceInspect(execID: execID, running: false, exitCode: 0)

        wait(for: [observer.terminationExpectation], timeout: 5)
        XCTAssertEqual(observer.snapshotTerminations(), [.exited(code: 0)])
    }

    // MARK: 2. 200 + raw-stream content type

    func testTwoHundredWithRawStreamContentTypeConfirmsTheHijack() throws {
        let execID = "exec-tty-2"
        let observer = SessionObserver()
        let session = makeSession(tty: true)
        observer.attach(to: session)

        session.start()
        try serviceCreate(execID: execID)
        let start = try serviceStart(
            execID: execID, tty: true,
            statusLine: (200, "OK"),
            headers: ["Content-Type": "application/vnd.docker.raw-stream"])
        defer { start.close() }
        let startFD = start.fd

        wait(for: [observer.startedExpectation], timeout: 5)
        _ = serviceResize(execID: execID, expected: (columns: 80, rows: 24))

        session.close()
        XCTAssertEqual(waitForEOF(startFD, timeout: 2), .eof, "close() must half-close the socket")
        wait(for: [observer.terminationExpectation], timeout: 5)
        XCTAssertEqual(observer.snapshotTerminations(), [.closedByUser])
    }

    // MARK: 3. Refusal

    func testRefusedStartReportsTheEnginesMessageAndNeverFiresOnStarted() throws {
        let execID = "exec-refused"
        let observer = SessionObserver()
        let session = makeSession(tty: true)
        observer.attach(to: session)
        observer.startedExpectation.isInverted = true

        session.start()
        try serviceCreate(execID: execID)
        let message = "container not running"
        let body = Data(#"{"message":"\#(message)"}"#.utf8)
        guard let startConnection = engine.nextConnection() else { return XCTFail("the start request never arrived") }
        defer { startConnection.close() }
        let fd = startConnection.fd
        guard recvRequest(fd) != nil else { return XCTFail("could not read the start request") }
        XCTAssertTrue(writeAll(fd, httpResponse(status: 409, reason: "Conflict", body: body)))

        wait(for: [observer.terminationExpectation, observer.startedExpectation], timeout: 5)
        guard case .transportFailure(let reported)? = observer.snapshotTerminations().first else {
            return XCTFail("expected a transport failure, got \(observer.snapshotTerminations())")
        }
        XCTAssertTrue(reported.contains(message), reported)
    }

    // MARK: 4. Non-TTY demux

    func testNonTTYDemultiplexesInterleavedAndSplitFrames() throws {
        let execID = "exec-nontty"
        let observer = SessionObserver()
        let session = makeSession(tty: false)
        observer.attach(to: session)

        session.start()
        try serviceCreate(execID: execID)
        let start = try serviceStart(
            execID: execID, tty: false,
            statusLine: (101, "UPGRADED"),
            headers: ["Connection": "Upgrade", "Upgrade": "tcp"])
        defer { start.close() }
        let startFD = start.fd
        wait(for: [observer.startedExpectation], timeout: 5)

        // A stdout frame delivered in two writes (the header and part of the payload
        // in one, the rest of the payload in a second) — the segmentation a real TCP
        // stream can impose at any byte boundary.
        let stdoutPayload = Data("hello".utf8)
        var stdoutHeader = Data([1, 0, 0, 0])
        withUnsafeBytes(of: UInt32(stdoutPayload.count).bigEndian) { stdoutHeader.append(contentsOf: $0) }
        XCTAssertTrue(writeAll(startFD, stdoutHeader + stdoutPayload.prefix(2)))
        XCTAssertTrue(writeAll(startFD, stdoutPayload.dropFirst(2)))

        let stderrPayload = Data("world".utf8)
        var stderrHeader = Data([2, 0, 0, 0])
        withUnsafeBytes(of: UInt32(stderrPayload.count).bigEndian) { stderrHeader.append(contentsOf: $0) }
        XCTAssertTrue(writeAll(startFD, stderrHeader + stderrPayload))

        XCTAssertTrue(observer.waitForOutput(atLeast: 5))
        XCTAssertEqual(String(decoding: observer.snapshotOutput(), as: UTF8.self), "hello")

        let stderrDeadline = Date().addingTimeInterval(5)
        while observer.snapshotStderr().count < 5, Date() < stderrDeadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(String(decoding: observer.snapshotStderr(), as: UTF8.self), "world")

        start.close()
        serviceInspect(execID: execID, running: false, exitCode: 0)
        wait(for: [observer.terminationExpectation], timeout: 5)
        XCTAssertEqual(observer.snapshotTerminations(), [.exited(code: 0)])
    }

    // MARK: 5. closeStdin half-close

    func testCloseStdinHalfClosesWriteButLeavesOutputDraining() throws {
        let execID = "exec-halfclose"
        let observer = SessionObserver()
        let session = makeSession(tty: true)
        observer.attach(to: session)

        session.start()
        try serviceCreate(execID: execID)
        let start = try serviceStart(
            execID: execID, tty: true,
            statusLine: (101, "UPGRADED"),
            headers: ["Connection": "Upgrade", "Upgrade": "tcp"])
        defer { start.close() }
        let startFD = start.fd
        wait(for: [observer.startedExpectation], timeout: 5)
        _ = serviceResize(execID: execID, expected: (columns: 80, rows: 24))

        session.closeStdin()
        XCTAssertEqual(
            waitForEOF(startFD, timeout: 2), .eof,
            "closeStdin() must reach the engine as a write-side EOF")

        // The read side must still be open: output written after the half-close has to
        // reach the terminal, which is the entire point of a piped `exec -i`.
        XCTAssertTrue(writeAll(startFD, Data("final output\n".utf8)))
        XCTAssertTrue(observer.waitForOutput(atLeast: 13))
        XCTAssertEqual(String(decoding: observer.snapshotOutput(), as: UTF8.self), "final output\n")

        start.close()
        serviceInspect(execID: execID, running: false, exitCode: 0)
        wait(for: [observer.terminationExpectation], timeout: 5)
        XCTAssertEqual(observer.snapshotTerminations(), [.exited(code: 0)])
    }

    // MARK: 6. Resize coalescing

    func testRapidResizesCoalesceToTheLastRequestedSize() throws {
        let execID = "exec-resize"
        let observer = SessionObserver()
        let session = makeSession(tty: true)
        observer.attach(to: session)

        session.start()
        try serviceCreate(execID: execID)
        let start = try serviceStart(
            execID: execID, tty: true,
            statusLine: (101, "UPGRADED"),
            headers: ["Connection": "Upgrade", "Upgrade": "tcp"])
        defer { start.close() }
        wait(for: [observer.startedExpectation], timeout: 5)
        _ = serviceResize(execID: execID, expected: (columns: 80, rows: 24))

        // Fired back to back, faster than any one round trip to the "engine" can
        // complete. Whether the in-flight initial resize has settled by the time these
        // run is a genuine race — the coalescer's contract only promises that whatever
        // arrives, the *last* size requested is the last one sent, and that no more
        // than a couple of calls happen in between.
        session.resize(columns: 100, rows: 30)
        session.resize(columns: 110, rows: 32)
        session.resize(columns: 120, rows: 40)

        var seen: [(h: Int, w: Int)] = []
        while let query = serviceResize(execID: execID, timeout: 2) {
            seen.append(query)
            if seen.count >= 4 { break }  // a runaway coalescer would hang the test otherwise
        }

        XCTAssertFalse(seen.isEmpty, "at least one coalesced resize must reach the engine")
        XCTAssertLessThanOrEqual(seen.count, 2, "rapid resizes must coalesce rather than queue")
        for query in seen {
            XCTAssertTrue(
                [(h: 30, w: 100), (h: 32, w: 110), (h: 40, w: 120)].contains {
                    $0.h == query.h && $0.w == query.w
                },
                "unexpected resize dimensions: \(query)")
        }
        XCTAssertEqual(seen.last?.w, 120)
        XCTAssertEqual(seen.last?.h, 40)

        session.close()
        wait(for: [observer.terminationExpectation], timeout: 5)
    }

    // MARK: 7. close() mid-stream fires exactly once

    func testCloseMidStreamFiresTerminationExactlyOnce() throws {
        let execID = "exec-close"
        let observer = SessionObserver()
        observer.terminationExpectation.assertForOverFulfill = true
        let session = makeSession(tty: false)
        observer.attach(to: session)

        session.start()
        try serviceCreate(execID: execID)
        let start = try serviceStart(
            execID: execID, tty: false,
            statusLine: (101, "UPGRADED"),
            headers: ["Connection": "Upgrade", "Upgrade": "tcp"])
        defer { start.close() }
        let startFD = start.fd
        wait(for: [observer.startedExpectation], timeout: 5)

        session.close()
        session.close()  // idempotent: must not fire a second time or crash

        XCTAssertEqual(waitForEOF(startFD, timeout: 2), .eof)
        wait(for: [observer.terminationExpectation], timeout: 5)
        XCTAssertEqual(observer.snapshotTerminations(), [.closedByUser])

        // Give any errant second callback a moment it would need to arrive in, then
        // confirm it never did.
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(observer.snapshotTerminations().count, 1)
    }

    // MARK: 8. containerStopped

    func testMissingExitCodeWithStoppedContainerReportsContainerStopped() throws {
        let execID = "exec-stopped"
        let observer = SessionObserver()
        let session = makeSession(tty: false)
        observer.attach(to: session)

        session.start()
        try serviceCreate(execID: execID)
        let start = try serviceStart(
            execID: execID, tty: false,
            statusLine: (101, "UPGRADED"),
            headers: ["Connection": "Upgrade", "Upgrade": "tcp"])
        defer { start.close() }
        wait(for: [observer.startedExpectation], timeout: 5)

        start.close()
        serviceInspect(execID: execID, running: false, exitCode: nil)
        serviceContainerRunning(running: false)

        wait(for: [observer.terminationExpectation], timeout: 5)
        XCTAssertEqual(observer.snapshotTerminations(), [.containerStopped])
    }
}
