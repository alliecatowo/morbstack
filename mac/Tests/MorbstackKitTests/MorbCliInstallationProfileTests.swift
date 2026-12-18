// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").
//
// Issue #48: PATH setup must never replace a login profile it could not read.
// Every test uses a disposable profile under a fresh temporary directory and calls
// the profile-level seams directly, so the real `~/.zprofile`/`~/.bash_profile` is
// never read or written.

import Darwin
import Foundation
import XCTest

@testable import MorbstackKit

final class MorbCliInstallationProfileTests: XCTestCase {

    private var root: URL!
    private var profile: URL!
    /// `PATH` points only at the empty scratch directory, so no host `docker` is found
    /// and `.preservesExistingDocker` cannot mask the profile result.  No test calls
    /// `plan`/`install`/`loginProfile`, so the real home profile is never reached.
    private var environment: [String: String] = [:]

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("morbstack-profile-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        profile = root.appendingPathComponent(".zprofile", isDirectory: false)
        environment = ["PATH": root.path, "SHELL": "/bin/zsh"]
    }

    override func tearDownWithError() throws {
        if let root {
            // Restore any permissions a test removed so cleanup cannot fail.
            if let items = FileManager.default.enumerator(atPath: root.path) {
                for case let item as String in items {
                    _ = chmod(root.appendingPathComponent(item).path, 0o700)
                }
            }
            try? FileManager.default.removeItem(at: root)
        }
    }

    // MARK: - Helpers

    private func registration(makeDefault: Bool = false) -> MorbCliInstallation.PathRegistration {
        MorbCliInstallation.profileRegistration(
            profile: profile, environment: environment, makeDefault: makeDefault)
    }

    private func mode(of url: URL) throws -> Int16 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).int16Value
    }

    private func setMode(_ mode: Int16, of url: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: mode)], ofItemAtPath: url.path)
    }

    private func createFIFO(at url: URL) throws {
        let outcome: (status: Int32, error: Int32) = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return (-1, EINVAL) }
            let status = Darwin.mkfifo(path, 0o600)
            return (status, status == 0 ? 0 : errno)
        }
        XCTAssertEqual(
            outcome.status, 0,
            "mkfifo(\(url.path)) failed: \(String(cString: strerror(outcome.error)))")
    }

    private func fileType(at url: URL) throws -> mode_t {
        var info = stat()
        let outcome: (status: Int32, error: Int32) = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return (-1, EINVAL) }
            let status = Darwin.lstat(path, &info)
            return (status, status == 0 ? 0 : errno)
        }
        XCTAssertEqual(
            outcome.status, 0,
            "lstat(\(url.path)) failed: \(String(cString: strerror(outcome.error)))")
        return info.st_mode & mode_t(S_IFMT)
    }

    // MARK: - Missing profile (unchanged behavior)

    func testMissingProfileIsCreatedWithOnlyTheBlockAndIsIdempotent() throws {
        XCTAssertEqual(registration(), .addToProfile(profile.path))
        try MorbCliInstallation.installPathRegistration(registration())
        XCTAssertEqual(try Data(contentsOf: profile), Data(MorbCliInstallation.profileBlock.utf8))

        // A second review sees the managed block and makes no further change.
        let afterFirst = try Data(contentsOf: profile)
        XCTAssertEqual(registration(), .profileAlreadyManaged(profile.path))
        try MorbCliInstallation.installPathRegistration(registration())
        XCTAssertEqual(try Data(contentsOf: profile), afterFirst)
    }

    // MARK: - Readable profile: bytes, mode, symlinks

    func testExistingProfileKeepsOriginalBytesAndPermissions() throws {
        let original = Data("# person's settings\nexport EDITOR=vim".utf8)  // no trailing newline
        try original.write(to: profile)
        try setMode(0o600, of: profile)

        XCTAssertEqual(registration(), .addToProfile(profile.path))
        try MorbCliInstallation.installPathRegistration(registration())

        let updated = try Data(contentsOf: profile)
        XCTAssertEqual(updated, original + Data(("\n" + MorbCliInstallation.profileBlock).utf8))
        XCTAssertEqual(try mode(of: profile), 0o600)

        // Idempotent: the plan is now "already managed" and nothing else is written.
        XCTAssertEqual(registration(), .profileAlreadyManaged(profile.path))
        try MorbCliInstallation.installPathRegistration(registration())
        XCTAssertEqual(try Data(contentsOf: profile), updated)
        XCTAssertEqual(try mode(of: profile), 0o600)

        // Leaves no temporary files behind.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.contains("morbstack-") }
        XCTAssertEqual(leftovers, [])
    }

    func testSymlinkedProfileStaysASymlinkAndTargetIsUpdated() throws {
        let dotfiles = root.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let target = dotfiles.appendingPathComponent("zprofile", isDirectory: false)
        let original = Data("alias ll='ls -l'\n".utf8)
        try original.write(to: target)
        try setMode(0o640, of: target)
        try FileManager.default.createSymbolicLink(at: profile, withDestinationURL: target)

        try MorbCliInstallation.installPathRegistration(registration())

        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: profile.path), target.path)
        XCTAssertEqual(try Data(contentsOf: target), original + Data(MorbCliInstallation.profileBlock.utf8))
        XCTAssertEqual(try mode(of: target), 0o640)
        XCTAssertEqual(registration(), .profileAlreadyManaged(profile.path))
    }

    func testEmptyExistingProfileKeepsModeAndGetsOnlyTheBlock() throws {
        try Data().write(to: profile)
        try setMode(0o600, of: profile)
        XCTAssertEqual(registration(), .addToProfile(profile.path))
        try MorbCliInstallation.installPathRegistration(registration())
        XCTAssertEqual(try Data(contentsOf: profile), Data(MorbCliInstallation.profileBlock.utf8))
        XCTAssertEqual(try mode(of: profile), 0o600)
    }

    func testRelativeSymlinkedProfileStaysASymlink() throws {
        let dotfiles = root.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let target = dotfiles.appendingPathComponent("zprofile", isDirectory: false)
        let original = Data("setopt autocd\n".utf8)
        try original.write(to: target)
        try FileManager.default.createSymbolicLink(atPath: profile.path, withDestinationPath: "dotfiles/zprofile")

        try MorbCliInstallation.installPathRegistration(registration())

        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: profile.path), "dotfiles/zprofile")
        XCTAssertEqual(try Data(contentsOf: target), original + Data(MorbCliInstallation.profileBlock.utf8))
    }

    // MARK: - Unreadable / undecodable profile: refuse, preserve, explain

    func testUndecodableProfileIsRefusedAndPreserved() throws {
        let original = Data([0x65, 0x78, 0x70, 0xFF, 0xFE, 0x00, 0xC3, 0x0A])
        try original.write(to: profile)
        try setMode(0o600, of: profile)

        XCTAssertEqual(registration(), .unreadableProfile(profile.path))
        XCTAssertEqual(registration(makeDefault: true), .unreadableProfile(profile.path))
        XCTAssertThrowsError(
            try MorbCliInstallation.installPathRegistration(.addToProfile(profile.path)))

        XCTAssertEqual(try Data(contentsOf: profile), original)
        XCTAssertEqual(try mode(of: profile), 0o600)
    }

    func testUnreadableProfileIsRefusedAndPreserved() throws {
        let original = Data("export SECRET_PROMPT=1\n".utf8)
        try original.write(to: profile)
        try setMode(0o000, of: profile)
        if FileManager.default.isReadableFile(atPath: profile.path) {
            throw XCTSkip("running with privileges that bypass file modes (e.g. root)")
        }

        XCTAssertEqual(registration(), .unreadableProfile(profile.path))
        // A stale `.addToProfile` plan (profile became unreadable after review) must
        // also be refused rather than overwriting the file.
        XCTAssertThrowsError(
            try MorbCliInstallation.installPathRegistration(.addToProfile(profile.path))
        ) { error in
            XCTAssertTrue("\(error)".contains("refusing"), "\(error)")
            // The refusal carries the same actionable guidance as the plan.
            XCTAssertTrue("\(error)".contains(".morbstack/bin"), "\(error)")
        }

        XCTAssertEqual(try mode(of: profile), 0o000)
        try setMode(0o600, of: profile)
        XCTAssertEqual(try Data(contentsOf: profile), original)
    }

    func testDanglingSymlinkProfileIsRefusedAndLinkKept() throws {
        let missingTarget = root.appendingPathComponent("dotfiles/absent", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: profile, withDestinationURL: missingTarget)

        XCTAssertEqual(registration(), .unreadableProfile(profile.path))
        XCTAssertThrowsError(
            try MorbCliInstallation.installPathRegistration(.addToProfile(profile.path)))
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: profile.path), missingTarget.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingTarget.path))
    }

    func testDirectoryAtProfilePathIsRefused() throws {
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        XCTAssertEqual(registration(), .unreadableProfile(profile.path))
        XCTAssertThrowsError(
            try MorbCliInstallation.installPathRegistration(.addToProfile(profile.path)))
    }

    func testFIFOProfileIsRefusedWithoutBlockingAndPreserved() throws {
        try createFIFO(at: profile)

        XCTAssertEqual(MorbCliInstallation.readProfile(at: profile), .unreadable)
        XCTAssertEqual(registration(), .unreadableProfile(profile.path))
        XCTAssertEqual(registration(makeDefault: true), .unreadableProfile(profile.path))
        XCTAssertThrowsError(
            try MorbCliInstallation.installPathRegistration(.addToProfile(profile.path)))
        XCTAssertEqual(try fileType(at: profile), mode_t(S_IFIFO))
    }

    func testSymlinkToFIFOProfileIsRefusedWithoutBlockingAndPreserved() throws {
        let dotfiles = root.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let fifo = dotfiles.appendingPathComponent("zprofile.fifo", isDirectory: false)
        try createFIFO(at: fifo)
        try FileManager.default.createSymbolicLink(at: profile, withDestinationURL: fifo)

        XCTAssertEqual(MorbCliInstallation.readProfile(at: profile), .unreadable)
        XCTAssertEqual(registration(), .unreadableProfile(profile.path))
        XCTAssertEqual(registration(makeDefault: true), .unreadableProfile(profile.path))
        XCTAssertThrowsError(
            try MorbCliInstallation.installPathRegistration(.addToProfile(profile.path)))
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: profile.path), fifo.path)
        XCTAssertEqual(try fileType(at: fifo), mode_t(S_IFIFO))

        let relativeLink = root.appendingPathComponent(".bash_profile", isDirectory: false)
        try FileManager.default.createSymbolicLink(
            atPath: relativeLink.path, withDestinationPath: "dotfiles/zprofile.fifo")
        XCTAssertEqual(MorbCliInstallation.readProfile(at: relativeLink), .unreadable)
        XCTAssertEqual(
            MorbCliInstallation.profileRegistration(
                profile: relativeLink, environment: environment, makeDefault: false),
            .unreadableProfile(relativeLink.path))
        XCTAssertThrowsError(
            try MorbCliInstallation.installPathRegistration(.addToProfile(relativeLink.path)))
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: relativeLink.path),
            "dotfiles/zprofile.fifo")
        XCTAssertEqual(try fileType(at: fifo), mode_t(S_IFIFO))
    }

    func testNonENOENTPathErrorsAreUnreadableRatherThanMissing() throws {
        // ENOTDIR: a regular file used as a parent directory component.
        let blocker = root.appendingPathComponent("not-a-directory", isDirectory: false)
        try Data("plain file\n".utf8).write(to: blocker)
        let nestedUnderFile = blocker.appendingPathComponent(".zprofile", isDirectory: false)
        XCTAssertEqual(MorbCliInstallation.readProfile(at: nestedUnderFile), .unreadable)
        XCTAssertEqual(
            MorbCliInstallation.profileRegistration(
                profile: nestedUnderFile, environment: environment, makeDefault: false),
            .unreadableProfile(nestedUnderFile.path))

        // ELOOP: a symbolic link cycle.
        let loopA = root.appendingPathComponent("loop-a", isDirectory: false)
        let loopB = root.appendingPathComponent("loop-b", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: loopA, withDestinationURL: loopB)
        try FileManager.default.createSymbolicLink(at: loopB, withDestinationURL: loopA)
        XCTAssertEqual(MorbCliInstallation.readProfile(at: loopA), .unreadable)
        XCTAssertEqual(
            MorbCliInstallation.profileRegistration(
                profile: loopA, environment: environment, makeDefault: false),
            .unreadableProfile(loopA.path))
    }

    func testUnsearchableParentDirectoryIsUnreadableRatherThanMissing() throws {
        let blockedDir = root.appendingPathComponent("unsearchable", isDirectory: true)
        try FileManager.default.createDirectory(at: blockedDir, withIntermediateDirectories: true)
        let nestedProfile = blockedDir.appendingPathComponent(".zprofile", isDirectory: false)
        let original = Data("export KEEP_ME=1\n".utf8)
        try original.write(to: nestedProfile)
        try setMode(0o000, of: blockedDir)
        defer { _ = chmod(blockedDir.path, 0o700) }
        if FileManager.default.isReadableFile(atPath: nestedProfile.path) {
            throw XCTSkip("running with privileges that bypass directory modes (e.g. root)")
        }

        XCTAssertEqual(MorbCliInstallation.readProfile(at: nestedProfile), .unreadable)
        XCTAssertEqual(
            MorbCliInstallation.profileRegistration(
                profile: nestedProfile, environment: environment, makeDefault: false),
            .unreadableProfile(nestedProfile.path))
        XCTAssertThrowsError(
            try MorbCliInstallation.installPathRegistration(.addToProfile(nestedProfile.path)))

        _ = chmod(blockedDir.path, 0o700)
        XCTAssertEqual(try Data(contentsOf: nestedProfile), original)
    }

    func testUnreadableRegistrationIsStableAndCarriesActionableGuidance() throws {
        try Data([0xFF, 0xFF]).write(to: profile)
        // Deterministic payload: repeated reviews compare equal, so `install`'s
        // reviewed-plan check cannot fail spuriously.
        XCTAssertEqual(registration(), registration())

        let guidance = try XCTUnwrap(registration().guidance)
        XCTAssertTrue(guidance.contains(profile.path))
        XCTAssertTrue(guidance.contains("UTF-8"))
        XCTAssertTrue(guidance.contains(".morbstack/bin"))
        XCTAssertNil(MorbCliInstallation.PathRegistration.addToProfile(profile.path).guidance)
    }

    func testExistingDockerPrecedenceIsUnchangedForUnreadableProfile() throws {
        let otherBin = root.appendingPathComponent("other-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: otherBin, withIntermediateDirectories: true)
        let fakeDocker = otherBin.appendingPathComponent("docker", isDirectory: false)
        try Data("#!/bin/sh\n".utf8).write(to: fakeDocker)
        try setMode(0o755, of: fakeDocker)
        environment["PATH"] = otherBin.path
        try Data([0xFF]).write(to: profile)

        // No edit is planned without --make-default, so the result is as before.
        // (Compared by suffix: path standardization may differ in a /private prefix.)
        guard case .preservesExistingDocker(let existing) = registration() else {
            return XCTFail("expected the existing docker to keep precedence, got \(registration())")
        }
        XCTAssertTrue(existing.hasSuffix("other-bin/docker"), existing)
        // With --make-default an edit would be planned, so it is refused instead.
        XCTAssertEqual(registration(makeDefault: true), .unreadableProfile(profile.path))
    }

    // MARK: - Read classification

    func testReadProfileDistinguishesMissingFromUnreadable() throws {
        XCTAssertEqual(MorbCliInstallation.readProfile(at: profile), .missing)
        try Data().write(to: profile)
        XCTAssertEqual(MorbCliInstallation.readProfile(at: profile), .text("", Data()))
        try Data([0xC3]).write(to: profile)
        XCTAssertEqual(MorbCliInstallation.readProfile(at: profile), .unreadable)
    }
}
