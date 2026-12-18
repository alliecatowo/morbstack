// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").

import Darwin
import Foundation
import XCTest

/// Bounded, `EINTR`-safe POSIX socket I/O helpers shared by `MorbstackKitTests`.
///
/// Using `poll(2)` + `MSG_DONTWAIT` guarantees a stalled or misbehaving test peer
/// fails with clear diagnostics instead of wedging the test runner forever (issue #51).
enum BoundedTestSocketIO {

    /// Polls `fd` for `events` until `deadline`, retrying on `EINTR`.
    static func pollSocket(_ fd: Int32, events: Int16, deadline: Date) -> (result: Int32, revents: Int16) {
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

    /// Writes all of `data` to `fd` within `timeout`, returning `false` on timeout or error.
    @discardableResult
    static func writeAll(_ fd: Int32, _ data: Data, timeout: TimeInterval = 5) -> Bool {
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

    /// Reads whatever arrives on `fd` within `timeout`, stopping once at least `atLeast`
    /// bytes have accumulated, EOF is reached, or `timeout` elapses.
    static func readAvailable(_ fd: Int32, atLeast: Int, timeout: TimeInterval = 5) -> Data {
        guard fd >= 0 else { return Data() }
        var out = Data()
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while out.count < atLeast, Date() < deadline {
            let polled = pollSocket(fd, events: Int16(POLLIN), deadline: deadline)
            guard polled.result > 0 else { break }
            if (polled.revents & Int16(POLLNVAL)) != 0 { break }
            let count: Int = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let n = Darwin.recv(fd, base, raw.count, MSG_DONTWAIT)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            if count < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { continue }
                break
            }
            if count == 0 { break }
            out.append(contentsOf: buffer[0..<count])
        }
        return out
    }

    /// Reads from `fd` up to `limit` bytes or peer EOF within `timeout`.
    static func readAllUntilEOF(_ fd: Int32, limit: Int, timeout: TimeInterval = 5) -> (data: Data, reachedEOF: Bool) {
        guard fd >= 0, limit > 0 else { return (Data(), false) }
        var out = Data()
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while out.count < limit, Date() < deadline {
            let polled = pollSocket(fd, events: Int16(POLLIN), deadline: deadline)
            guard polled.result > 0 else { return (out, false) }
            if (polled.revents & Int16(POLLNVAL)) != 0 { return (out, false) }
            let want = min(buffer.count, limit - out.count)
            let count: Int = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let n = Darwin.recv(fd, base, want, MSG_DONTWAIT)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            if count < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { continue }
                return (out, false)
            }
            if count == 0 { return (out, true) }
            out.append(contentsOf: buffer[0..<count])
        }
        return (out, false)
    }

    /// Reads once from `fd` within `timeout` expecting EOF (`0`). Records `XCTFail` and
    /// returns `-1` if the wait times out or fails at the socket layer.
    static func readEOF(
        _ fd: Int32, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line
    ) -> Int {
        guard fd >= 0 else {
            XCTFail("invalid descriptor for EOF read", file: file, line: line)
            return -1
        }
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 16)
        while true {
            let polled = pollSocket(fd, events: Int16(POLLIN), deadline: deadline)
            if polled.result == 0 {
                XCTFail("timed out waiting for EOF after \(timeout)s", file: file, line: line)
                return -1
            }
            if polled.result < 0 {
                XCTFail("poll failed waiting for EOF: \(String(cString: strerror(errno)))", file: file, line: line)
                return -1
            }
            if (polled.revents & Int16(POLLNVAL)) != 0 {
                XCTFail("invalid descriptor while waiting for EOF", file: file, line: line)
                return -1
            }
            let count: Int = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let n = Darwin.recv(fd, base, raw.count, MSG_DONTWAIT)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            if count < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { continue }
                XCTFail("recv failed waiting for EOF: \(String(cString: strerror(errno)))", file: file, line: line)
                return -1
            }
            return count
        }
    }
}
