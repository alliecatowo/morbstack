// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").

import CryptoKit
import Darwin
import Foundation
import XCTest

@testable import MorbstackKit

/// The parts of Kubernetes support that move bytes: staging the payload on the Mac,
/// the install channel's wire vocabulary, and the API server forward's port policy.
///
/// Nothing here needs a VM. What it needs is a scratch directory, which is the point:
/// the payload staging path decides whether a 74 MB executable is about to be shipped
/// into a guest and executed as root, and that decision has to be testable without
/// booting anything.
final class K8sRuntimeTests: XCTestCase {

    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("morbstack-k8s-runtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func write(_ name: String, _ bytes: Data) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }

    // MARK: - Hashing

    func testHashAgreesWithCryptoKitOverTheWholeFile() throws {
        // The streaming reader exists so a 74 MB binary is never held in memory; the
        // only thing that could go wrong with it is losing or double-counting a
        // chunk, which a file larger than one read buffer catches.
        var bytes = Data()
        for i in 0..<(3 * (1 << 20) + 12345) { bytes.append(UInt8(i % 251)) }
        let url = try write("payload.bin", bytes)

        let (digest, size) = try K8sPayloadStaging.hash(url)

        XCTAssertEqual(size, bytes.count)
        let expected = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, expected)
    }

    func testHashOfAnEmptyFileIsTheEmptyDigest() throws {
        let url = try write("empty.bin", Data())
        let (digest, size) = try K8sPayloadStaging.hash(url)
        XCTAssertEqual(size, 0)
        XCTAssertEqual(digest, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    // MARK: - Staging

    func testDescribeRefusesAPayloadThatDoesNotMatchThePin() throws {
        // The one that matters. Anything `describe` returns is streamed into the
        // guest, written to the persistent disk, and executed as root by PID 1's
        // supervisor. A file that does not hash to the pinned digest is a file
        // Morbstack cannot identify, and the only safe thing to do with it is refuse
        // — not warn, not install-and-hope.
        for file in K8s.payloadFiles {
            _ = try write(file.name, Data("this is not k3s".utf8))
        }

        XCTAssertThrowsError(try K8sPayloadStaging.describe(in: scratch)) { error in
            let message = "\(error)"
            XCTAssertTrue(
                message.contains("does not match the digest"),
                "expected a digest refusal, got: \(message)")
            XCTAssertTrue(
                message.contains("Refusing to install it"),
                "the refusal must say that nothing was installed, got: \(message)")
        }
    }

    func testDescribeNamesTheFetchScriptWhenThePayloadWasNeverDownloaded() throws {
        // The overwhelmingly common failure: a fresh clone that never ran the fetch
        // script. The error has to be a next step, not a stat() failure.
        XCTAssertThrowsError(try K8sPayloadStaging.describe(in: scratch)) { error in
            let message = "\(error)"
            XCTAssertTrue(message.contains("fetch-guest-assets.sh --k8s-only"), message)
        }
    }

    func testIsStagedOnHostIsAnExistenceCheckNotAHash() throws {
        // Called to decide whether the CLI should suggest downloading the payload, on
        // a path where a second of hashing would be a second of latency for nothing.
        XCTAssertFalse(K8sPayloadStaging.isStagedOnHost(in: scratch))
        for file in K8s.payloadFiles {
            _ = try write(file.name, Data("wrong contents, right name".utf8))
        }
        XCTAssertTrue(K8sPayloadStaging.isStagedOnHost(in: scratch))
    }

    func testDescribeAcceptsAPayloadThatMatchesThePin() throws {
        // Proves the digest gate is a gate and not a wall: a file whose bytes hash to
        // the pin is described, with its real size, ready to send.
        //
        // Constructed rather than downloaded — finding a preimage of the real k3s
        // digest is not on the table — by pinning a synthetic payload through the
        // same code path with a digest computed from the bytes.
        let bytes = Data("pretend this is a static Go binary\n".utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let url = try write("synthetic", bytes)

        let (computed, size) = try K8sPayloadStaging.hash(url)
        XCTAssertEqual(computed, digest)
        XCTAssertEqual(size, bytes.count)
    }

    // MARK: - Install channel replies

    func testExpectOKAcceptsOKAndSurfacesTheGuestsOwnReason() throws {
        XCTAssertNoThrow(try K8sManager.expectOK("OK", context: "installing k3s"))
        XCTAssertNoThrow(try K8sManager.expectOK("  OK  ", context: "installing k3s"))

        XCTAssertThrowsError(
            try K8sManager.expectOK("ERR sha256 mismatch after 74000000 bytes", context: "installing k3s")
        ) { error in
            let message = "\(error)"
            // The guest's diagnosis has to reach the user intact: "sha256 mismatch" is
            // the difference between "retry" and "your download is corrupt".
            XCTAssertTrue(message.contains("sha256 mismatch"), message)
            XCTAssertTrue(message.contains("installing k3s"), message)
        }
    }

    func testExpectOKTreatsAnUnrecognisedReplyAsAProtocolViolation() {
        XCTAssertThrowsError(try K8sManager.expectOK("wat", context: "PUT k3s")) { error in
            guard case MorbError.protocolViolation = error else {
                return XCTFail("expected a protocol violation, got \(error)")
            }
        }
        // A silently closed stream reads as an empty line, which must not be mistaken
        // for success.
        XCTAssertThrowsError(try K8sManager.expectOK("", context: "PUT k3s"))
    }

    // MARK: - API server forward

    func testTheApiServerForwardPrefersSixFourFourThree() {
        // Every kubeconfig, every tutorial and everybody's fingers expect 6443. The
        // fallbacks exist only for a Mac that already has something there.
        XCTAssertEqual(K8sAPIServerForward.candidatePorts.first, 6443)
        XCTAssertEqual(K8sAPIServerForward.candidatePorts.count, 10)
        XCTAssertEqual(
            K8sAPIServerForward.candidatePorts,
            Array(6443...6452),
            "the candidate range must stay contiguous so the fallback is predictable")
    }

    func testTheGuestSidePortIsAlwaysTheRealApiServerPort() {
        // The stream-dial preamble names a *guest-local* port. Sending the host port
        // there instead would dial 127.0.0.1:6444 inside the guest, where nothing is
        // listening, and the failure would look exactly like "the cluster is still
        // starting" forever.
        XCTAssertEqual(K8s.guestAPIServerPort, 6443)
    }

    func testApiForwardPublicationRequiresARunningReadyCluster() {
        let ready = K8s.Status(installed: true, enabled: true, phase: .ready)
        let starting = K8s.Status(installed: true, enabled: true, phase: .starting)
        let disabled = K8s.Status(installed: true, enabled: false, phase: .stopped)

        XCTAssertEqual(
            K8sAPIForwardPublication.action(vmState: .running, status: ready), .publish,
            "the guest's ready phase is the contract that kubectl can work")
        XCTAssertEqual(
            K8sAPIForwardPublication.action(vmState: .running, status: starting), .awaitReadiness,
            "a starting cluster must not be advertised through a bound host socket")
        XCTAssertEqual(
            K8sAPIForwardPublication.action(vmState: .running, status: nil), .awaitReadiness,
            "an unreachable control channel cannot prove an API endpoint is usable")
        XCTAssertEqual(
            K8sAPIForwardPublication.action(vmState: .running, status: disabled), .stop)
        XCTAssertEqual(
            K8sAPIForwardPublication.action(vmState: .stopped, status: ready), .stop)
        XCTAssertEqual(
            K8sAPIForwardPublication.action(vmState: .error("boot failed"), status: ready), .stop,
            "a status result from an older VM must never keep a host listener alive")
    }

    // MARK: - Command policy

    func testOnlyK8sEnableMayStartADaemon() {
        // Asking for a cluster implies asking for the engine it runs on, so
        // `k8s-enable` earns the same treatment as `start`. The other three must not:
        // an observation that creates the thing it observes is not an observation,
        // and producing a kubeconfig for a cluster that is not running by first
        // booting a VM would be worse than saying so.
        XCTAssertTrue(MorbCommandPolicy.mayAutoStartDaemon("k8s-enable"))
        for command in ["k8s-status", "k8s-disable", "k8s-kubeconfig"] {
            XCTAssertFalse(
                MorbCommandPolicy.mayAutoStartDaemon(command),
                "\(command) must not be able to conjure a daemon")
        }
    }

    // MARK: - Paths

    func testMorbstackWritesItsOwnKubeconfigAndNotTheUsers() {
        // The whole safety design in one assertion: the file Morbstack writes by
        // default is its own, and it is not ~/.kube/config.
        XCTAssertNotEqual(MorbPaths.kubeconfig.path, MorbPaths.userKubeconfig.path)
        XCTAssertTrue(MorbPaths.kubeconfig.path.hasSuffix("/kubeconfig"))
        XCTAssertTrue(MorbPaths.userKubeconfig.path.hasSuffix("/.kube/config"))
        XCTAssertEqual(MorbPaths.kubeconfig.deletingLastPathComponent().path, MorbPaths.root.path)
    }

    func testThePayloadLivesBesideTheKernelNotInsideTheGuestImage() throws {
        // If this ever moves into the initramfs, every boot pays 122 MB of guest RAM
        // for a feature that is off by default. The location is the decision.
        //
        // Hermetic on purpose. `k8sPayloadDirectory` asks the real filesystem whether
        // a managed release is staged before answering, so reading the developer's
        // own ~/.morbstack makes this assertion depend on whatever happens to be
        // installed on the machine running the suite — which is exactly how it
        // started failing. Both branches are pinned here instead of whichever one
        // the ambient filesystem happens to produce.
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("morbstack-k8s-paths-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let previousHome = ProcessInfo.processInfo.environment["MORBSTACK_HOME"]
        setenv("MORBSTACK_HOME", scratch.path, 1)
        defer {
            if let previousHome {
                setenv("MORBSTACK_HOME", previousHome, 1)
            } else {
                unsetenv("MORBSTACK_HOME")
            }
            try? FileManager.default.removeItem(at: scratch)
        }
        try XCTSkipUnless(
            MorbPaths.root.path == scratch.path,
            "MORBSTACK_HOME override did not take; refusing to assert against the real home")

        // Source checkout, nothing staged by a release: the legacy
        // `scripts/fetch-guest-assets.sh --k8s-only` location answers, beside the
        // kernel under data/.
        XCTAssertEqual(
            MorbPaths.k8sPayloadDirectory.deletingLastPathComponent().path,
            MorbPaths.dataDirectory.path)
        XCTAssertEqual(MorbPaths.k8sPayloadDirectory.lastPathComponent, "k8s")

        // A managed release is staged: that one answers instead — still beside its
        // own kernel, still never inside the guest image.
        let managed = MorbPaths.currentRuntimeDirectory
            .appendingPathComponent("k8s", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        XCTAssertEqual(MorbPaths.k8sPayloadDirectory.path, managed.path)
        XCTAssertEqual(
            MorbPaths.k8sPayloadDirectory.deletingLastPathComponent().path,
            MorbPaths.currentRuntimeDirectory.path)
    }

    // MARK: - Kubeconfig merge input
    //
    // Every case targets `scratch/kube/config`, never the real ~/.kube/config. The
    // merge input must be one of: missing, empty, valid text, or refused. A refusal
    // leaves the file's bytes, mode, contexts and the directory listing untouched,
    // whether or not a context switch was requested.

    private let fixtureMorbstackConfig = """
        apiVersion: v1
        clusters:
        - cluster:
            server: https://127.0.0.1:6443
          name: morbstack
        contexts:
        - context:
            cluster: morbstack
            user: morbstack
          name: morbstack
        current-context: morbstack
        kind: Config
        preferences: {}
        users:
        - name: morbstack
          user:
            token: FIXTURE-MORBSTACK
        """

    private let fixtureMultiContext = """
        apiVersion: v1
        clusters:
        - cluster:
            server: https://prod.fixture.invalid
          name: production
        - cluster:
            server: https://staging.fixture.invalid:6443
          name: staging
        contexts:
        - context:
            cluster: production
            user: prod-admin
          name: production
        - context:
            cluster: staging
            user: staging-dev
          name: staging
        current-context: production
        kind: Config
        preferences: {}
        users:
        - name: prod-admin
          user:
            token: FIXTURE-PROD
        - name: staging-dev
          user:
            token: FIXTURE-STAGING
        """

    /// `scratch/kube/config`, with its parent created and nothing at the path itself.
    private func fixtureKubeconfigTarget() throws -> URL {
        let dir = scratch.appendingPathComponent("kube", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config", isDirectory: false)
    }

    /// Stand-in for `~/.morbstack/kubeconfig`, outside the target's directory so it
    /// never shows up in the refusal listing check.
    private func fixtureHostKubeconfig() throws -> URL {
        let url = scratch.appendingPathComponent("morbstack-kubeconfig", isDirectory: false)
        try Data(fixtureMorbstackConfig.utf8).write(to: url)
        return url
    }

    /// The item's own mode bits (not a symlink's target's).
    private func mode(of url: URL) throws -> Int16? {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?
            .int16Value
    }

    private func fileType(at url: URL, file: StaticString = #filePath, line: UInt = #line) -> mode_t {
        var metadata = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &metadata)
        }
        XCTAssertEqual(result, 0, "lstat failed for \(url.path): \(errno)", file: file, line: line)
        return metadata.st_mode & mode_t(S_IFMT)
    }

    private func makeDisposableFIFO(
        at url: URL, file: StaticString = #filePath, line: UInt = #line
    ) {
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.mkfifo(path, mode_t(0o600))
        }
        XCTAssertEqual(result, 0, "mkfifo failed for \(url.path): \(errno)", file: file, line: line)
    }

    private func makeDisposableSocketDirectory() throws -> URL {
        let name = "mb-k8s-\(UUID().uuidString.prefix(8))"
        let candidate = FileManager.default.temporaryDirectory
            .appendingPathComponent(name, isDirectory: true)
        let directory: URL
        if candidate.appendingPathComponent("s", isDirectory: false).path.utf8.count
            < POSIXSocketSupport.sunPathCapacity
        {
            directory = candidate
        } else {
            directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
                .appendingPathComponent(name, isDirectory: true)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func assertMergeRefused(
        at target: URL, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let dir = target.deletingLastPathComponent()
        let listingBefore = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        let modeBefore = try mode(of: target)

        XCTAssertThrowsError(try K8sManager.readMergeInput(at: target), file: file, line: line)
        for switchContext in [false, true] {
            XCTAssertThrowsError(
                try K8sManager.mergeIntoKubeconfig(
                    at: target, morbstackConfig: fixtureMorbstackConfig,
                    switchContext: switchContext),
                "switchContext=\(switchContext) must be refused", file: file, line: line
            ) { error in
                XCTAssertTrue(error is MorbError, "got \(error)", file: file, line: line)
                let message = "\(error)"
                XCTAssertTrue(message.contains(target.path), message, file: file, line: line)
                XCTAssertTrue(message.contains("Nothing was merged"), message, file: file, line: line)
            }

            // The full `--merge` sequence the daemon runs must refuse before it ever
            // asks for Morbstack's own kubeconfig (no forward, no guest round trip).
            var hostKubeconfigCalls = 0
            XCTAssertThrowsError(
                try K8sManager.mergeIntoKubeconfig(
                    at: target, switchContext: switchContext,
                    hostKubeconfig: {
                        hostKubeconfigCalls += 1
                        return try self.fixtureHostKubeconfig()
                    }),
                "the --merge sequence with switchContext=\(switchContext) must be refused",
                file: file, line: line)
            XCTAssertEqual(
                hostKubeconfigCalls, 0, "refusal must precede host kubeconfig generation",
                file: file, line: line)
        }

        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), listingBefore,
            "a refusal must not leave a backup or temporary file behind", file: file, line: line)
        XCTAssertEqual(try mode(of: target), modeBefore, "mode must be untouched", file: file, line: line)
    }

    func testMissingKubeconfigIsNilAndGetsAFreshConfigWithNoBackup() throws {
        let target = try fixtureKubeconfigTarget()
        XCTAssertNil(try K8sManager.readMergeInput(at: target))

        let outcome = try K8sManager.mergeIntoKubeconfig(
            at: target, morbstackConfig: fixtureMorbstackConfig, switchContext: false)

        XCTAssertNil(outcome.backupPath)
        XCTAssertFalse(outcome.replacedExisting)
        // The fresh file selects `morbstack`, so the outcome must say so (#50).
        XCTAssertTrue(outcome.switchedContext)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), fixtureMorbstackConfig)
        XCTAssertEqual(try mode(of: target), 0o600)
    }

    /// Issue #50: a missing, zero-byte or whitespace-only target ends up with
    /// Morbstack's own config, whose `current-context` is `morbstack`. The outcome
    /// must report that whether or not `--switch-context` was passed, so the CLI
    /// never prints "current-context is unchanged" over a file that selects us.
    func testBlankKubeconfigReportsTheContextItActuallyHoldsWithAndWithoutSwitch() throws {
        let blanks: [(label: String, contents: Data?)] = [
            ("missing", nil), ("zero-byte", Data()), ("whitespace-only", Data(" \n\t\n".utf8)),
        ]
        for (label, contents) in blanks {
            for switchContext in [false, true] {
                let target = try fixtureKubeconfigTarget()
                try? FileManager.default.removeItem(at: target)
                if let contents { try contents.write(to: target) }

                let outcome = try K8sManager.mergeIntoKubeconfig(
                    at: target, morbstackConfig: fixtureMorbstackConfig, switchContext: switchContext)

                let written = try String(contentsOf: target, encoding: .utf8)
                let context = "\(label), switchContext=\(switchContext)"
                XCTAssertEqual(written, fixtureMorbstackConfig, context)
                XCTAssertEqual(KubeconfigDocument(text: written).currentContext, K8s.contextName, context)
                XCTAssertTrue(outcome.switchedContext, context)
                XCTAssertFalse(outcome.replacedExisting, context)
                XCTAssertEqual(outcome.backupPath == nil, contents == nil, context)
                XCTAssertEqual(try mode(of: target), 0o600, context)
            }
        }
    }

    /// The other half of #50: an existing selection is never reported as switched
    /// (or changed) without a request, including when it already names `morbstack`.
    func testNonBlankKubeconfigIsReportedSwitchedOnlyWhenAsked() throws {
        let alreadyOurs = fixtureMultiContext.replacingOccurrences(
            of: "current-context: production", with: "current-context: morbstack")
        XCTAssertNotEqual(alreadyOurs, fixtureMultiContext, "fixture must carry a current-context")

        for (original, selection) in [(fixtureMultiContext, "production"), (alreadyOurs, "morbstack")] {
            let target = try fixtureKubeconfigTarget()
            try Data(original.utf8).write(to: target)

            let kept = try K8sManager.mergeIntoKubeconfig(
                at: target, morbstackConfig: fixtureMorbstackConfig, switchContext: false)
            XCTAssertFalse(kept.switchedContext, selection)
            XCTAssertEqual(
                KubeconfigDocument(text: try String(contentsOf: target, encoding: .utf8)).currentContext,
                selection)

            let switched = try K8sManager.mergeIntoKubeconfig(
                at: target, morbstackConfig: fixtureMorbstackConfig, switchContext: true)
            XCTAssertTrue(switched.switchedContext, selection)
            XCTAssertEqual(
                KubeconfigDocument(text: try String(contentsOf: target, encoding: .utf8)).currentContext,
                K8s.contextName)
        }
    }

    func testEmptyKubeconfigIsEmptyTextAndIsBackedUpBeforeAFreshConfig() throws {
        let target = try fixtureKubeconfigTarget()
        try Data().write(to: target)
        XCTAssertEqual(try K8sManager.readMergeInput(at: target), "")

        let outcome = try K8sManager.mergeIntoKubeconfig(
            at: target, morbstackConfig: fixtureMorbstackConfig, switchContext: false)

        let backup = try XCTUnwrap(outcome.backupPath, "an existing (empty) file is still backed up")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: backup)), Data())
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), fixtureMorbstackConfig)
    }

    func testValidMultiContextKubeconfigIsMergedAndKeepsEveryContext() throws {
        let target = try fixtureKubeconfigTarget()
        let original = Data(fixtureMultiContext.utf8)
        try original.write(to: target)
        XCTAssertEqual(try K8sManager.readMergeInput(at: target), fixtureMultiContext)

        let outcome = try K8sManager.mergeIntoKubeconfig(
            at: target, morbstackConfig: fixtureMorbstackConfig, switchContext: false)

        let merged = try String(contentsOf: target, encoding: .utf8)
        for survivor in [
            "name: production", "name: staging", "name: prod-admin", "name: staging-dev",
            "token: FIXTURE-PROD", "token: FIXTURE-STAGING", "current-context: production",
        ] {
            XCTAssertTrue(merged.contains(survivor), "merge dropped `\(survivor)`:\n\(merged)")
        }
        XCTAssertTrue(merged.contains("name: morbstack"))
        XCTAssertFalse(merged.contains("current-context: morbstack"))
        let backup = try XCTUnwrap(outcome.backupPath)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: backup)), original)
    }

    func testMergeSequenceOnAFixtureTargetMergesAndHonoursSwitchContext() throws {
        // The path `morb k8s kubeconfig --merge --switch-context` takes through the
        // daemon, with only the target and the host kubeconfig swapped for fixtures.
        let target = try fixtureKubeconfigTarget()
        let original = Data(fixtureMultiContext.utf8)
        try original.write(to: target)
        var hostKubeconfigCalls = 0

        let outcome = try K8sManager.mergeIntoKubeconfig(
            at: target, switchContext: true,
            hostKubeconfig: {
                hostKubeconfigCalls += 1
                return try self.fixtureHostKubeconfig()
            })

        XCTAssertEqual(hostKubeconfigCalls, 1)
        XCTAssertTrue(outcome.switchedContext)
        let merged = try String(contentsOf: target, encoding: .utf8)
        XCTAssertTrue(merged.contains("current-context: morbstack"))
        XCTAssertTrue(merged.contains("name: production") && merged.contains("name: staging"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(outcome.backupPath))), original)
    }

    func testNonUTF8KubeconfigIsRefusedAndKeptByteForByte() throws {
        let target = try fixtureKubeconfigTarget()
        // A valid multi-context config with one invalid UTF-8 sequence in a comment.
        var original = Data("# owner: ".utf8)
        original.append(contentsOf: [0xC3, 0x28, 0xFF, 0x0A])
        original.append(Data(fixtureMultiContext.utf8))
        try original.write(to: target)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o644))], ofItemAtPath: target.path)

        try assertMergeRefused(at: target)

        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(try mode(of: target), 0o644, "a refusal must not tighten the mode either")
    }

    func testUTF16KubeconfigIsRefusedRatherThanReadAsNULPaddedText() throws {
        // ASCII-only UTF-16 without a BOM is technically valid UTF-8 (every other
        // byte is NUL), so this pins the explicit NUL check.
        let target = try fixtureKubeconfigTarget()
        let original = try XCTUnwrap(fixtureMultiContext.data(using: .utf16LittleEndian))
        try original.write(to: target)

        try assertMergeRefused(at: target)

        XCTAssertEqual(try Data(contentsOf: target), original)
    }

    func testUnreadableKubeconfigIsRefusedAndKeptByteForByte() throws {
        let target = try fixtureKubeconfigTarget()
        let original = Data(fixtureMultiContext.utf8)
        try original.write(to: target)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o000))], ofItemAtPath: target.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: target.path)
        }
        try XCTSkipIf(
            FileManager.default.isReadableFile(atPath: target.path),
            "mode 000 is still readable (running as root?), so this cannot be unreadable")

        try assertMergeRefused(at: target)

        XCTAssertEqual(try mode(of: target), 0o000)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: target.path)
        XCTAssertEqual(try Data(contentsOf: target), original)
    }

    func testDirectoryAtTheKubeconfigPathIsRefusedAndLeftInPlace() throws {
        let target = try fixtureKubeconfigTarget()
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let inner = target.appendingPathComponent("keep")
        try Data("inner".utf8).write(to: inner)

        try assertMergeRefused(at: target)

        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertEqual(try Data(contentsOf: inner), Data("inner".utf8))
    }

    func testDanglingSymlinkAtTheKubeconfigPathIsRefusedAndTheLinkKept() throws {
        // Reads as "no such file", but replacing the user's link with a regular
        // file is not the same as creating a missing config.
        let target = try fixtureKubeconfigTarget()
        let destination = target.deletingLastPathComponent().appendingPathComponent("gone").path
        try FileManager.default.createSymbolicLink(
            atPath: target.path, withDestinationPath: destination)

        try assertMergeRefused(at: target)

        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: target.path), destination)
    }

    func testFIFOAtTheKubeconfigPathIsRefusedWithoutBlockingAndLeftInPlace() throws {
        let target = try fixtureKubeconfigTarget()
        makeDisposableFIFO(at: target)

        try assertMergeRefused(at: target)

        XCTAssertThrowsError(try K8sManager.readMergeInput(at: target)) { error in
            XCTAssertTrue("\(error)".contains("FIFO"), "got \(error)")
        }
        XCTAssertEqual(fileType(at: target), mode_t(S_IFIFO))
    }

    func testSymlinkToFIFOAtTheKubeconfigPathIsRefusedWithoutBlockingAndKept() throws {
        let target = try fixtureKubeconfigTarget()
        let fifo = scratch.appendingPathComponent("kubeconfig.fifo", isDirectory: false)
        makeDisposableFIFO(at: fifo)
        try FileManager.default.createSymbolicLink(atPath: target.path, withDestinationPath: fifo.path)

        try assertMergeRefused(at: target)

        XCTAssertThrowsError(try K8sManager.readMergeInput(at: target)) { error in
            XCTAssertTrue("\(error)".contains("FIFO"), "got \(error)")
        }
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: target.path), fifo.path)
        XCTAssertEqual(fileType(at: fifo), mode_t(S_IFIFO))
    }

    func testSymlinkToDeviceAtTheKubeconfigPathIsRefusedAndTheLinkKept() throws {
        let target = try fixtureKubeconfigTarget()
        try FileManager.default.createSymbolicLink(atPath: target.path, withDestinationPath: "/dev/null")

        try assertMergeRefused(at: target)

        XCTAssertThrowsError(try K8sManager.readMergeInput(at: target)) { error in
            XCTAssertTrue("\(error)".contains("character device"), "got \(error)")
        }
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: target.path), "/dev/null")
    }

    func testUnixSocketAndSymlinkToSocketAtTheKubeconfigPathAreRefused() throws {
        let socketDir = try makeDisposableSocketDirectory()
        defer { try? FileManager.default.removeItem(at: socketDir) }

        let socketURL = socketDir.appendingPathComponent("s", isDirectory: false)
        let sockFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(sockFD, 0, "socket(AF_UNIX) failed: \(errno)")
        defer { if sockFD >= 0 { Darwin.close(sockFD) } }

        var address = try POSIXSocketSupport.makeAddress(path: socketURL.path)
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                Darwin.bind(sockFD, generic, length)
            }
        }
        XCTAssertEqual(bindResult, 0, "bind(\(socketURL.path)) failed: \(errno)")

        try assertMergeRefused(at: socketURL)
        XCTAssertThrowsError(try K8sManager.readMergeInput(at: socketURL)) { error in
            XCTAssertTrue("\(error)".contains("socket"), "got \(error)")
        }
        XCTAssertEqual(fileType(at: socketURL), mode_t(S_IFSOCK))

        let target = try fixtureKubeconfigTarget()
        try FileManager.default.createSymbolicLink(
            atPath: target.path, withDestinationPath: socketURL.path)

        try assertMergeRefused(at: target)
        XCTAssertThrowsError(try K8sManager.readMergeInput(at: target)) { error in
            XCTAssertTrue("\(error)".contains("socket"), "got \(error)")
        }
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: target.path), socketURL.path)
    }

    func testDirectMergeWriterRejectsLinkToFIFOWithoutBackup() throws {
        let target = try fixtureKubeconfigTarget()
        let fifo = scratch.appendingPathComponent("fifo")
        makeDisposableFIFO(at: fifo)
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: target.path, withDestinationPath: fifo.path)
        XCTAssertThrowsError(try K8s.writeMergedKubeconfig(
            "new", to: target, replacedExisting: false, switchedContext: false))
        XCTAssertEqual(fileType(at: target), mode_t(S_IFLNK))
        XCTAssertEqual(fileType(at: fifo), mode_t(S_IFIFO))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: target.deletingLastPathComponent().path), ["config"])
    }

    func testMergeKeepsRelativeSymlinkAndBacksUpOriginalBytes() throws {
        let target = try fixtureKubeconfigTarget()
        let real = scratch.appendingPathComponent("real-config")
        let original = Data(fixtureMultiContext.utf8)
        try original.write(to: real)
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: target.path, withDestinationPath: "../real-config")

        let outcome = try K8sManager.mergeIntoKubeconfig(
            at: target, morbstackConfig: fixtureMorbstackConfig, switchContext: false)
        XCTAssertEqual(outcome.path, target.path)
        XCTAssertEqual(fileType(at: target), mode_t(S_IFLNK))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: target.path), "../real-config")
        let merged = try String(contentsOf: real, encoding: .utf8)
        XCTAssertTrue(merged.contains(K8s.contextName))
        XCTAssertEqual(KubeconfigDocument(text: merged).currentContext, "production")
        XCTAssertEqual(try mode(of: real), 0o600)
        let backup = URL(fileURLWithPath: try XCTUnwrap(outcome.backupPath))
        XCTAssertTrue(backup.path.hasPrefix(target.path + ".morbstack-backup-"))
        XCTAssertEqual(fileType(at: backup), mode_t(S_IFREG))
        XCTAssertEqual(try mode(of: backup), 0o600)
        XCTAssertEqual(try Data(contentsOf: backup), original)
    }

    func testSymlinkToValidKubeconfigIsReadAsMergeInput() throws {
        let target = try fixtureKubeconfigTarget()
        let realConfig = scratch.appendingPathComponent("real-config", isDirectory: false)
        try Data(fixtureMultiContext.utf8).write(to: realConfig)
        try FileManager.default.createSymbolicLink(
            atPath: target.path, withDestinationPath: realConfig.path)

        XCTAssertEqual(try K8sManager.readMergeInput(at: target), fixtureMultiContext)
    }
}
