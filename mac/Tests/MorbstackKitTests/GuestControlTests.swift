// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").

import Darwin
import Dispatch
import Foundation
import XCTest

@testable import MorbstackKit

/// Coverage for the guest control channel's failure handling.
///
/// A `socketpair(2)` stands in for the vsock connection: one end is handed to
/// ``GuestControl`` and the test plays the part of `morbinit` on the other.
final class GuestControlTests: XCTestCase {

    private static let hangBudget: TimeInterval = 60
    private var peer: Int32 = -1
    private var peerGroup = DispatchGroup()
    private var watchdog: TestHangWatchdog?

    override func setUp() {
        super.setUp()
        peerGroup = DispatchGroup()
        watchdog = TestHangWatchdog(testName: name, budget: Self.hangBudget)
    }

    override func tearDown() {
        if peer >= 0 {
            Darwin.shutdown(peer, SHUT_RDWR)
            _ = peerGroup.wait(timeout: .now() + 2)
            close(peer)
            peer = -1
        }
        super.tearDown()
        watchdog?.disarm()
        watchdog = nil
    }

    /// Builds a `GuestControl` whose peer end the test keeps.
    private func makeChannel() throws -> GuestControl {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw XCTSkip("socketpair failed: \(String(cString: strerror(errno)))")
        }
        peer = fds[1]
        POSIXSocketSupport.suppressSIGPIPE(peer)
        return GuestControl(fd: fds[0])
    }

    /// Reads and discards whatever the channel wrote, so the peer stays in sync.
    private static func drainOneRequest(from fd: Int32, timeout: TimeInterval = 5) {
        _ = BoundedTestSocketIO.readAvailable(fd, atLeast: 1, timeout: timeout)
    }

    private func runOnPeer(_ body: @escaping @Sendable (Int32) -> Void) {
        let peerFD = peer
        let group = peerGroup
        group.enter()
        DispatchQueue.global().async {
            defer { group.leave() }
            body(peerFD)
        }
    }

    /// A timed-out exchange must poison the channel.
    ///
    /// Without this, a guest that answers a moment too late leaves its reply in the
    /// socket buffer and the *next* call reads it as its own answer — every exchange
    /// from then on is off by one, which is far worse than a clean reconnect.
    func testATimeoutPoisonsTheChannel() throws {
        let control = try makeChannel()
        XCTAssertTrue(control.isUsable)

        XCTAssertThrowsError(try control.ping(timeout: 0.2)) { error in
            XCTAssertTrue("\(error)".contains("timed out") || "\(error)".contains("within"), "\(error)")
        }
        XCTAssertFalse(control.isUsable, "a timed-out channel must not be reused")

        // The late reply is now unreachable rather than mistaken for the next answer.
        Self.drainOneRequest(from: peer, timeout: 5)
        let pong = try MRB0.encode(payload: Data(#"{"type":"pong","uptime_ms":1}"#.utf8))
        _ = BoundedTestSocketIO.writeAll(peer, pong, timeout: 5)

        XCTAssertThrowsError(try control.ping(timeout: 0.2)) { error in
            XCTAssertTrue("\(error)".contains("unusable") || "\(error)".contains("closed"), "\(error)")
        }
    }

    /// A frame with bad magic desynchronises the stream, so it poisons too.
    func testAFramingViolationPoisonsTheChannel() throws {
        let control = try makeChannel()

        runOnPeer { peerFD in
            Self.drainOneRequest(from: peerFD, timeout: 5)
            var garbage = Data("XXXX".utf8)
            garbage.append(contentsOf: [0, 0, 0, 2])
            garbage.append(Data("{}".utf8))
            _ = BoundedTestSocketIO.writeAll(peerFD, garbage, timeout: 5)
        }

        XCTAssertThrowsError(try control.ping(timeout: 2)) { error in
            XCTAssertTrue("\(error)".contains("magic"), "\(error)")
        }
        XCTAssertFalse(control.isUsable)
    }

    /// `info` carries the two booleans the boot probe and `morb status` depend on.
    ///
    /// Both are optional on purpose: a guest too old to send `docker_ready` must
    /// decode as `nil` (treated as ready) rather than as `false` (waited on until the
    /// boot budget expires).
    func testInfoDecodesTheDockerReadinessFields() throws {
        let control = try makeChannel()

        runOnPeer { peerFD in
            Self.drainOneRequest(from: peerFD, timeout: 5)
            let payload = #"""
                {"type":"info","morbinit_version":"0.1.0","kernel":"6.18.15",
                 "docker_ready":true,"docker_data_on_disk":true}
                """#
            if let frame = try? MRB0.encode(payload: Data(payload.utf8)) {
                _ = BoundedTestSocketIO.writeAll(peerFD, frame, timeout: 5)
            }
        }

        let reply = try control.info(timeout: 2)
        XCTAssertEqual(reply.dockerReady, true)
        XCTAssertEqual(reply.dockerDataOnDisk, true)
        XCTAssertEqual(reply.morbinitVersion, "0.1.0")

        let legacy = try JSONDecoder().decode(
            GuestReply.self, from: Data(#"{"type":"info","kernel":"6.1"}"#.utf8))
        XCTAssertNil(legacy.dockerReady, "an absent field must not decode as false")
        XCTAssertNil(legacy.dockerDataOnDisk)
    }

    /// `rosetta` and `binfmt_amd64` decode, and an older guest that sends neither
    /// leaves both `nil` rather than claiming amd64 is unsupported.
    ///
    /// The `nil` case is the one that matters: `nil` means "this guest is too old
    /// to say", while `"none"` means "this guest looked and found nothing". Only
    /// the second is worth telling a user about.
    func testInfoDecodesTheAmd64EmulationFields() throws {
        let rosetta = try JSONDecoder().decode(
            GuestReply.self,
            from: Data(
                #"{"type":"info","rosetta":true,"binfmt_amd64":"rosetta"}"#.utf8))
        XCTAssertEqual(rosetta.rosetta, true)
        XCTAssertEqual(rosetta.binfmtAmd64, "rosetta")

        // The two fields are independent: a qemu fallback is a working amd64
        // setup that must not be reported as a working Rosetta share.
        let qemu = try JSONDecoder().decode(
            GuestReply.self,
            from: Data(#"{"type":"info","rosetta":false,"binfmt_amd64":"qemu"}"#.utf8))
        XCTAssertEqual(qemu.rosetta, false)
        XCTAssertEqual(qemu.binfmtAmd64, "qemu")

        let none = try JSONDecoder().decode(
            GuestReply.self,
            from: Data(#"{"type":"info","rosetta":false,"binfmt_amd64":"none"}"#.utf8))
        XCTAssertEqual(none.binfmtAmd64, "none")

        let legacy = try JSONDecoder().decode(
            GuestReply.self, from: Data(#"{"type":"info","kernel":"6.1"}"#.utf8))
        XCTAssertNil(legacy.rosetta, "an absent field must not decode as false")
        XCTAssertNil(legacy.binfmtAmd64, "an absent field must not decode as \"none\"")
    }

    /// An explicit negative guest capability is different from an older guest that
    /// did not know the field: neither says hot reload works, but the first gives the
    /// bridge diagnostic a precise reason not to create an unconsumed FSEvents watch.
    func testInfoDecodesTheShareEventCapability() throws {
        let current = try JSONDecoder().decode(
            GuestReply.self,
            from: Data(#"{"type":"info","share_event_bridge":"unavailable"}"#.utf8))
        XCTAssertEqual(current.shareEventBridge, "unavailable")

        let legacy = try JSONDecoder().decode(
            GuestReply.self, from: Data(#"{"type":"info","kernel":"6.1"}"#.utf8))
        XCTAssertNil(legacy.shareEventBridge)
    }

    func testInfoDistinguishesTheGuestTmpAliasFromThePrivateTmpShare() throws {
        let current = try JSONDecoder().decode(
            GuestReply.self,
            from: Data(#"{"type":"info","tmp_alias_mounted":true}"#.utf8))
        XCTAssertEqual(current.tmpAliasMounted, true)

        let legacy = try JSONDecoder().decode(
            GuestReply.self,
            from: Data(#"{"type":"info"}"#.utf8))
        XCTAssertNil(legacy.tmpAliasMounted)
    }

    /// Disk expansion is additive: a current guest can advertise the verified
    /// transaction contract, while an older guest remains unknown.
    func testInfoDecodesTheDiskResizeCapability() throws {
        let current = try JSONDecoder().decode(
            GuestReply.self,
            from: Data(#"{"type":"info","disk_resize":"ready"}"#.utf8))
        XCTAssertEqual(current.diskResize, "ready")

        let legacy = try JSONDecoder().decode(
            GuestReply.self, from: Data(#"{"type":"info","kernel":"6.1"}"#.utf8))
        XCTAssertNil(legacy.diskResize)
    }

    func testDiskResizeSuccessReplyUsesTheStrictProofSchema() throws {
        let proof = try GuestControl.decodeDiskResizeReply(Data(#"""
            {"type":"disk_resize","device":"/dev/vda","mount_point":"/var/lib/docker",
             "filesystem":"ext4","device_bytes":137438953472,
             "before_filesystem_bytes":68719476736,"after_filesystem_bytes":137438953472,
             "resized":true,"previously_proved":false}
            """#.utf8))

        XCTAssertEqual(proof.device, "/dev/vda")
        XCTAssertEqual(proof.mountPoint, "/var/lib/docker")
        XCTAssertEqual(proof.deviceBytes, 137_438_953_472)
        XCTAssertTrue(proof.resized)
        XCTAssertFalse(proof.previouslyProved)
    }

    func testDiskResizeErrorReplyIsNotDecodedAsAPartialProof() {
        XCTAssertThrowsError(try GuestControl.decodeDiskResizeReply(
            Data(#"{"type":"error","message":"/var/lib/docker is not mounted"}"#.utf8)
        )) { error in
            XCTAssertTrue("\(error)".contains("guest reported: /var/lib/docker is not mounted"))
            XCTAssertFalse("\(error)".contains("Key 'device'"))
        }
    }

    func testDiskResizeErrorReplyRequiresItsMessage() {
        XCTAssertThrowsError(try GuestControl.decodeDiskResizeReply(
            Data(#"{"type":"error"}"#.utf8)
        )) { error in
            XCTAssertTrue("\(error)".contains("without a message"))
        }
    }

    func testDiskResizeSuccessReplyRejectsMissingProofFields() {
        XCTAssertThrowsError(try GuestControl.decodeDiskResizeReply(
            Data(#"{"type":"disk_resize","device":"/dev/vda"}"#.utf8)
        )) { error in
            XCTAssertTrue("\(error)".contains("malformed disk_resize proof"))
        }
    }

    /// A well-formed exchange leaves the channel usable, and closing is idempotent.
    func testASuccessfulExchangeKeepsTheChannelUsable() throws {
        let control = try makeChannel()

        runOnPeer { peerFD in
            Self.drainOneRequest(from: peerFD, timeout: 5)
            let pong = try? MRB0.encode(payload: Data(#"{"type":"pong","uptime_ms":4321}"#.utf8))
            if let pong { _ = BoundedTestSocketIO.writeAll(peerFD, pong, timeout: 5) }
        }

        XCTAssertEqual(try control.ping(timeout: 2), 4321)
        XCTAssertTrue(control.isUsable)

        control.closeOwnedDescriptor()
        control.closeOwnedDescriptor()  // must not double-close
        XCTAssertFalse(control.isUsable)
        XCTAssertThrowsError(try control.ping(timeout: 0.2))
    }
}
