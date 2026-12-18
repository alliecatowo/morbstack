// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").

import Foundation
import XCTest

@testable import MorbstackKit

/// Isolated tests verifying that Morbstack kubeconfig export (standalone and merged)
/// preserves the user's `current-context` and all other contexts/clusters/users using
/// disposable fixtures in temporary directories. Never reads or writes a real
/// `~/.kube/config` or real `~/.morbstack/kubeconfig`.
final class KubeconfigIsolationTests: XCTestCase {

    // MARK: - Fixtures

    private let guestKubeconfig = """
        apiVersion: v1
        clusters:
        - cluster:
            certificate-authority-data: LS0tLS1CRUdJTkNFUlQtLS0t
            server: https://127.0.0.1:6443
          name: default
        contexts:
        - context:
            cluster: default
            user: default
          name: default
        current-context: default
        kind: Config
        preferences: {}
        users:
        - name: default
          user:
            client-certificate-data: LS0tLS1CRUdJTkNMSUVOVC0tLS0t
            client-key-data: LS0tLS1CRUdJTktFWS0tLS0t
        """

    private let multiContextUserKubeconfig = """
        # managed-by: team-infra
        apiVersion: v1
        kind: Config
        preferences:
          colors: true
        clusters:
        - cluster:
            certificate-authority-data: UFJPRENB
            server: https://prod-eu.example.com
          name: prod-eu
        - cluster:
            server: https://staging-us.internal:6443
          name: staging-us
        - cluster:
            certificate-authority-data: RUtTQ0E=
            server: https://eks-dev.example.com
          name: eks-dev
        contexts:
        - context:
            cluster: prod-eu
            namespace: billing
            user: prod-eu-admin
          name: prod-eu
        - context:
            cluster: staging-us
            user: staging-us-dev
          name: staging-us
        - context:
            cluster: eks-dev
            namespace: workloads
            user: eks-dev-user
          name: eks-dev
        current-context: prod-eu
        users:
        - name: prod-eu-admin
          user:
            client-certificate-data: UFJPRENMSUVOVA==
            client-key-data: UFJPREtFWQ==
        - name: staging-us-dev
          user:
            token: STAGING-US-TOKEN
        - name: eks-dev-user
          user:
            exec:
              apiVersion: client.authentication.k8s.io/v1beta1
              command: aws
              args:
              - eks
              - get-token
              - --cluster-name
              - eks-dev
        """

    // MARK: - Helpers

    private func makeScratchDirectory(prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func currentContextLines(in text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { $0.hasPrefix("current-context:") }
    }

    private func sectionLines(named section: String, in text: String) -> [String] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let start = lines.firstIndex(where: { $0.hasPrefix("\(section):") }) else {
            return []
        }
        var result: [String] = []
        for line in lines[(start + 1)...] {
            let isTopLevel = !line.isEmpty && line.first != " " && line.first != "\t" && line.first != "-"
            if isTopLevel {
                break
            }
            result.append(line)
        }
        return result
    }

    private func itemNames(inSection section: String, of text: String) -> [String] {
        var names: [String] = []
        for line in sectionLines(named: section, in: text) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let candidate = trimmed.hasPrefix("- ") ? String(trimmed.dropFirst(2)) : trimmed
            if candidate.hasPrefix("name:") {
                let value = candidate.dropFirst("name:".count).trimmingCharacters(in: .whitespaces)
                names.append(value)
            }
        }
        return names
    }

    private func sectionHeaderIndex(_ section: String, in text: String) -> Int? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return lines.firstIndex(where: { $0.hasPrefix("\(section):") })
    }

    // MARK: - Tests

    func testStandaloneExportWritesIsolatedFileWithoutTouchingUserKubeconfig() throws {
        let scratch = try makeScratchDirectory(prefix: "morbstack-kube-standalone")
        let morbstackHome = scratch.appendingPathComponent("morb-home", isDirectory: true)
        let userKubeDir = scratch.appendingPathComponent("user-kube", isDirectory: true)
        try FileManager.default.createDirectory(at: morbstackHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userKubeDir, withIntermediateDirectories: true)

        let userConfigURL = userKubeDir.appendingPathComponent("config", isDirectory: false)
        try Data(multiContextUserKubeconfig.utf8).write(to: userConfigURL)

        let previousHome = ProcessInfo.processInfo.environment["MORBSTACK_HOME"]
        setenv("MORBSTACK_HOME", morbstackHome.path, 1)
        defer {
            if let previousHome {
                setenv("MORBSTACK_HOME", previousHome, 1)
            } else {
                unsetenv("MORBSTACK_HOME")
            }
            try? FileManager.default.removeItem(at: scratch)
        }

        try XCTSkipUnless(
            MorbPaths.root.path == morbstackHome.path,
            "MORBSTACK_HOME override did not take; refusing to write outside scratch")

        let rewritten = K8s.rewriteKubeconfig(guestKubeconfig, hostPort: 6444)
        let writtenURL = try K8s.writeStandaloneKubeconfig(rewritten)

        XCTAssertEqual(writtenURL.path, morbstackHome.appendingPathComponent("kubeconfig").path)
        XCTAssertNotEqual(writtenURL.path, MorbPaths.userKubeconfig.path)
        XCTAssertNotEqual(writtenURL.path, userConfigURL.path)

        let standalone = try String(contentsOf: writtenURL, encoding: .utf8)
        XCTAssertEqual(standalone, rewritten)

        let mode = try FileManager.default.attributesOfItem(atPath: writtenURL.path)[.posixPermissions]
        XCTAssertEqual((mode as? NSNumber)?.int16Value, 0o600)

        XCTAssertEqual(currentContextLines(in: standalone), ["current-context: morbstack"])
        XCTAssertEqual(itemNames(inSection: "clusters", of: standalone), [K8s.contextName])
        XCTAssertEqual(itemNames(inSection: "contexts", of: standalone), [K8s.contextName])
        XCTAssertEqual(itemNames(inSection: "users", of: standalone), [K8s.contextName])
        XCTAssertTrue(standalone.contains("server: https://127.0.0.1:6444"))

        let untouchedUserConfig = try String(contentsOf: userConfigURL, encoding: .utf8)
        XCTAssertEqual(untouchedUserConfig, multiContextUserKubeconfig)
        XCTAssertEqual(currentContextLines(in: untouchedUserConfig), ["current-context: prod-eu"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: userKubeDir.path), ["config"])
    }

    func testMergedExportToDisposableFixturePreservesCurrentContextAndMultipleOtherContexts() throws {
        let scratch = try makeScratchDirectory(prefix: "morbstack-kube-merge")
        defer { try? FileManager.default.removeItem(at: scratch) }

        let kubeDir = scratch.appendingPathComponent(".kube", isDirectory: true)
        try FileManager.default.createDirectory(at: kubeDir, withIntermediateDirectories: true)
        let targetURL = kubeDir.appendingPathComponent("config", isDirectory: false)
        try Data(multiContextUserKubeconfig.utf8).write(to: targetURL)

        let rewritten = K8s.rewriteKubeconfig(guestKubeconfig, hostPort: 16443)
        let existing = try String(contentsOf: targetURL, encoding: .utf8)
        let (merged, replaced) = K8s.mergeKubeconfig(
            existing: existing, morbstackConfig: rewritten, switchContext: false)
        let outcome = try K8s.writeMergedKubeconfig(
            merged, to: targetURL, replacedExisting: replaced, switchedContext: false,
            now: Date(timeIntervalSince1970: 1_735_000_000))

        XCTAssertEqual(outcome.path, targetURL.path)
        XCTAssertFalse(outcome.replacedExisting)
        XCTAssertFalse(outcome.switchedContext)

        let backupPath = try XCTUnwrap(outcome.backupPath)
        XCTAssertEqual(try String(contentsOfFile: backupPath, encoding: .utf8), multiContextUserKubeconfig)

        let mode = try FileManager.default.attributesOfItem(atPath: targetURL.path)[.posixPermissions]
        XCTAssertEqual((mode as? NSNumber)?.int16Value, 0o600)

        let onDisk = try String(contentsOf: targetURL, encoding: .utf8)
        XCTAssertEqual(currentContextLines(in: onDisk), ["current-context: prod-eu"])
        XCTAssertEqual(
            itemNames(inSection: "clusters", of: onDisk),
            ["prod-eu", "staging-us", "eks-dev", "morbstack"])
        XCTAssertEqual(
            itemNames(inSection: "contexts", of: onDisk),
            ["prod-eu", "staging-us", "eks-dev", "morbstack"])
        XCTAssertEqual(
            itemNames(inSection: "users", of: onDisk),
            ["prod-eu-admin", "staging-us-dev", "eks-dev-user", "morbstack"])

        for preserved in [
            "# managed-by: team-infra",
            "colors: true",
            "namespace: billing",
            "namespace: workloads",
            "command: aws",
            "- --cluster-name",
            "- eks-dev",
            "token: STAGING-US-TOKEN",
            "client-certificate-data: UFJPRENMSUVOVA==",
            "server: https://127.0.0.1:16443",
        ] {
            XCTAssertTrue(onDisk.contains(preserved), "missing expected line `\(preserved)`:\n\(onDisk)")
        }
    }

    func testMergedExportPreservesAbsentCurrentContextWhenSwitchContextIsFalse() throws {
        let scratch = try makeScratchDirectory(prefix: "morbstack-kube-no-current")
        defer { try? FileManager.default.removeItem(at: scratch) }

        let existingFixture = """
            apiVersion: v1
            kind: Config
            clusters:
            - cluster:
                server: https://alpha.example.com
              name: alpha
            - cluster:
                server: https://beta.example.com
              name: beta
            contexts:
            - context:
                cluster: alpha
                user: alpha-user
              name: alpha
            - context:
                cluster: beta
                user: beta-user
              name: beta
            users:
            - name: alpha-user
              user:
                token: ALPHA
            - name: beta-user
              user:
                token: BETA
            """
        let targetURL = scratch.appendingPathComponent("config", isDirectory: false)
        try Data(existingFixture.utf8).write(to: targetURL)

        let rewritten = K8s.rewriteKubeconfig(guestKubeconfig, hostPort: 6443)
        let existing = try String(contentsOf: targetURL, encoding: .utf8)
        let (merged, replaced) = K8s.mergeKubeconfig(
            existing: existing, morbstackConfig: rewritten, switchContext: false)
        _ = try K8s.writeMergedKubeconfig(
            merged, to: targetURL, replacedExisting: replaced, switchedContext: false,
            now: Date(timeIntervalSince1970: 1_735_000_100))

        let onDisk = try String(contentsOf: targetURL, encoding: .utf8)
        XCTAssertTrue(currentContextLines(in: onDisk).isEmpty)
        XCTAssertEqual(itemNames(inSection: "clusters", of: onDisk), ["alpha", "beta", "morbstack"])
        XCTAssertEqual(itemNames(inSection: "contexts", of: onDisk), ["alpha", "beta", "morbstack"])
        XCTAssertEqual(itemNames(inSection: "users", of: onDisk), ["alpha-user", "beta-user", "morbstack"])
    }

    func testMergedExportPreservesEmptyCurrentContextWhenSwitchContextIsFalse() {
        let existingFixture = """
            apiVersion: v1
            kind: Config
            current-context: ""
            clusters:
            - cluster:
                server: https://alpha.example.com
              name: alpha
            - cluster:
                server: https://beta.example.com
              name: beta
            contexts:
            - context:
                cluster: alpha
                user: alpha-user
              name: alpha
            - context:
                cluster: beta
                user: beta-user
              name: beta
            users:
            - name: alpha-user
              user:
                token: ALPHA
            - name: beta-user
              user:
                token: BETA
            """
        let rewritten = K8s.rewriteKubeconfig(guestKubeconfig, hostPort: 6443)
        let (merged, replaced) = K8s.mergeKubeconfig(
            existing: existingFixture, morbstackConfig: rewritten, switchContext: false)

        XCTAssertFalse(replaced)
        XCTAssertEqual(currentContextLines(in: merged), ["current-context: \"\""])
        XCTAssertEqual(itemNames(inSection: "clusters", of: merged), ["alpha", "beta", "morbstack"])
        XCTAssertEqual(itemNames(inSection: "contexts", of: merged), ["alpha", "beta", "morbstack"])
        XCTAssertEqual(itemNames(inSection: "users", of: merged), ["alpha-user", "beta-user", "morbstack"])
    }

    func testMergedExportPreservesUserDefaultAndSimilarContextNames() throws {
        let scratch = try makeScratchDirectory(prefix: "morbstack-kube-similar-names")
        defer { try? FileManager.default.removeItem(at: scratch) }

        let existingFixture = """
            apiVersion: v1
            kind: Config
            current-context: default
            clusters:
            - cluster:
                server: https://user-default.example.com
              name: default
            - cluster:
                server: https://default-eu.example.com
              name: default-eu
            - cluster:
                server: https://morbstack-staging.example.com
              name: morbstack-staging
            - cluster:
                server: https://pre-morbstack.example.com
              name: pre-morbstack
            contexts:
            - context:
                cluster: default
                user: default
              name: default
            - context:
                cluster: default-eu
                user: default-eu
              name: default-eu
            - context:
                cluster: morbstack-staging
                user: morbstack-staging
              name: morbstack-staging
            - context:
                cluster: pre-morbstack
                user: pre-morbstack
              name: pre-morbstack
            users:
            - name: default
              user:
                token: USER-DEFAULT-TOKEN
            - name: default-eu
              user:
                token: DEFAULT-EU-TOKEN
            - name: morbstack-staging
              user:
                token: MORBSTACK-STAGING-TOKEN
            - name: pre-morbstack
              user:
                token: PRE-MORBSTACK-TOKEN
            """
        let targetURL = scratch.appendingPathComponent("config", isDirectory: false)
        try Data(existingFixture.utf8).write(to: targetURL)

        let expectedNames = ["default", "default-eu", "morbstack-staging", "pre-morbstack", "morbstack"]
        let timestamp = Date(timeIntervalSince1970: 1_735_000_200)

        let firstGuest = K8s.rewriteKubeconfig(guestKubeconfig, hostPort: 6445)
        let firstExisting = try String(contentsOf: targetURL, encoding: .utf8)
        let (firstMerged, replacedFirst) = K8s.mergeKubeconfig(
            existing: firstExisting, morbstackConfig: firstGuest, switchContext: false)
        _ = try K8s.writeMergedKubeconfig(
            firstMerged, to: targetURL, replacedExisting: replacedFirst, switchedContext: false,
            now: timestamp)

        XCTAssertFalse(replacedFirst)
        let afterFirst = try String(contentsOf: targetURL, encoding: .utf8)
        XCTAssertEqual(currentContextLines(in: afterFirst), ["current-context: default"])
        XCTAssertEqual(itemNames(inSection: "clusters", of: afterFirst), expectedNames)
        XCTAssertEqual(itemNames(inSection: "contexts", of: afterFirst), expectedNames)
        XCTAssertEqual(itemNames(inSection: "users", of: afterFirst), expectedNames)
        XCTAssertTrue(afterFirst.contains("https://user-default.example.com"))
        XCTAssertTrue(afterFirst.contains("token: USER-DEFAULT-TOKEN"))
        XCTAssertTrue(afterFirst.contains("https://127.0.0.1:6445"))

        let secondGuest = K8s.rewriteKubeconfig(guestKubeconfig, hostPort: 6446)
        let (secondMerged, replacedSecond) = K8s.mergeKubeconfig(
            existing: afterFirst, morbstackConfig: secondGuest, switchContext: false)
        _ = try K8s.writeMergedKubeconfig(
            secondMerged, to: targetURL, replacedExisting: replacedSecond, switchedContext: false,
            now: timestamp.addingTimeInterval(60))

        XCTAssertTrue(replacedSecond)
        let afterSecond = try String(contentsOf: targetURL, encoding: .utf8)
        XCTAssertEqual(currentContextLines(in: afterSecond), ["current-context: default"])
        XCTAssertEqual(itemNames(inSection: "clusters", of: afterSecond), expectedNames)
        XCTAssertEqual(itemNames(inSection: "contexts", of: afterSecond), expectedNames)
        XCTAssertEqual(itemNames(inSection: "users", of: afterSecond), expectedNames)
        XCTAssertTrue(afterSecond.contains("https://127.0.0.1:6446"))
        XCTAssertFalse(afterSecond.contains("https://127.0.0.1:6445"))
        for preserved in [
            "https://user-default.example.com",
            "token: USER-DEFAULT-TOKEN",
            "https://default-eu.example.com",
            "token: DEFAULT-EU-TOKEN",
            "https://morbstack-staging.example.com",
            "token: MORBSTACK-STAGING-TOKEN",
            "https://pre-morbstack.example.com",
            "token: PRE-MORBSTACK-TOKEN",
        ] {
            XCTAssertTrue(afterSecond.contains(preserved), "lost `\(preserved)`:\n\(afterSecond)")
        }
    }

    func testRepeatedMergedExportUpdatesPortAndCredentialsWithoutDisturbingCurrentOrOtherContexts() throws {
        let scratch = try makeScratchDirectory(prefix: "morbstack-kube-repeated")
        defer { try? FileManager.default.removeItem(at: scratch) }

        let initialFixture = multiContextUserKubeconfig.replacingOccurrences(
            of: "current-context: prod-eu", with: "current-context: staging-us")
        let targetURL = scratch.appendingPathComponent("config", isDirectory: false)
        try Data(initialFixture.utf8).write(to: targetURL)

        let t0 = Date(timeIntervalSince1970: 1_735_000_300)
        let firstGuest = K8s.rewriteKubeconfig(guestKubeconfig, hostPort: 6443)
        let (firstMerged, replacedFirst) = K8s.mergeKubeconfig(
            existing: try String(contentsOf: targetURL, encoding: .utf8),
            morbstackConfig: firstGuest,
            switchContext: false)
        let firstOutcome = try K8s.writeMergedKubeconfig(
            firstMerged, to: targetURL, replacedExisting: replacedFirst, switchedContext: false, now: t0)

        let rotatedGuestSource = guestKubeconfig
            .replacingOccurrences(of: "LS0tLS1CRUdJTkNFUlQtLS0t", with: "Uk9UQVRFRENB")
            .replacingOccurrences(of: "LS0tLS1CRUdJTkNMSUVOVC0tLS0t", with: "Uk9UQVRFRENMSUVOVA==")
            .replacingOccurrences(of: "LS0tLS1CRUdJTktFWS0tLS0t", with: "Uk9UQVRFREtFWQ==")
        let secondGuest = K8s.rewriteKubeconfig(rotatedGuestSource, hostPort: 6447)
        let (secondMerged, replacedSecond) = K8s.mergeKubeconfig(
            existing: try String(contentsOf: targetURL, encoding: .utf8),
            morbstackConfig: secondGuest,
            switchContext: false)
        let secondOutcome = try K8s.writeMergedKubeconfig(
            secondMerged, to: targetURL, replacedExisting: replacedSecond, switchedContext: false,
            now: t0.addingTimeInterval(60))

        XCTAssertFalse(firstOutcome.replacedExisting)
        XCTAssertTrue(secondOutcome.replacedExisting)
        XCTAssertFalse(firstOutcome.switchedContext)
        XCTAssertFalse(secondOutcome.switchedContext)

        let backup1 = try XCTUnwrap(firstOutcome.backupPath)
        let backup2 = try XCTUnwrap(secondOutcome.backupPath)
        XCTAssertNotEqual(backup1, backup2)
        XCTAssertEqual(try String(contentsOfFile: backup1, encoding: .utf8), initialFixture)
        XCTAssertEqual(try String(contentsOfFile: backup2, encoding: .utf8), firstMerged)

        let finalOnDisk = try String(contentsOf: targetURL, encoding: .utf8)
        XCTAssertEqual(currentContextLines(in: finalOnDisk), ["current-context: staging-us"])
        XCTAssertEqual(
            itemNames(inSection: "clusters", of: finalOnDisk),
            ["prod-eu", "staging-us", "eks-dev", "morbstack"])
        XCTAssertEqual(
            itemNames(inSection: "contexts", of: finalOnDisk),
            ["prod-eu", "staging-us", "eks-dev", "morbstack"])
        XCTAssertEqual(
            itemNames(inSection: "users", of: finalOnDisk),
            ["prod-eu-admin", "staging-us-dev", "eks-dev-user", "morbstack"])

        XCTAssertTrue(finalOnDisk.contains("server: https://127.0.0.1:6447"))
        XCTAssertTrue(finalOnDisk.contains("Uk9UQVRFRENB"))
        XCTAssertTrue(finalOnDisk.contains("Uk9UQVRFRENMSUVOVA=="))
        XCTAssertTrue(finalOnDisk.contains("Uk9UQVRFREtFWQ=="))

        XCTAssertFalse(finalOnDisk.contains("server: https://127.0.0.1:6443"))
        XCTAssertFalse(finalOnDisk.contains("LS0tLS1CRUdJTkNFUlQtLS0t"))
        XCTAssertFalse(finalOnDisk.contains("LS0tLS1CRUdJTkNMSUVOVC0tLS0t"))
        XCTAssertFalse(finalOnDisk.contains("LS0tLS1CRUdJTktFWS0tLS0t"))

        XCTAssertTrue(finalOnDisk.contains("name: prod-eu"))
        XCTAssertTrue(finalOnDisk.contains("name: staging-us"))
        XCTAssertTrue(finalOnDisk.contains("name: eks-dev"))
    }

    func testExplicitContextSwitchPreservesOtherContextsAndAddsMissingCurrentContext() throws {
        let scratch = try makeScratchDirectory(prefix: "morbstack-kube-switch")
        defer { try? FileManager.default.removeItem(at: scratch) }

        let targetURL = scratch.appendingPathComponent("config", isDirectory: false)
        try Data(multiContextUserKubeconfig.utf8).write(to: targetURL)

        let rewritten = K8s.rewriteKubeconfig(guestKubeconfig, hostPort: 6443)
        let (switchedMerged, replaced) = K8s.mergeKubeconfig(
            existing: try String(contentsOf: targetURL, encoding: .utf8),
            morbstackConfig: rewritten,
            switchContext: true)
        let outcome = try K8s.writeMergedKubeconfig(
            switchedMerged, to: targetURL, replacedExisting: replaced, switchedContext: true,
            now: Date(timeIntervalSince1970: 1_735_000_400))

        let onDisk = try String(contentsOf: targetURL, encoding: .utf8)
        XCTAssertEqual(currentContextLines(in: onDisk), ["current-context: morbstack"])
        XCTAssertEqual(
            itemNames(inSection: "clusters", of: onDisk),
            ["prod-eu", "staging-us", "eks-dev", "morbstack"])
        XCTAssertEqual(
            itemNames(inSection: "contexts", of: onDisk),
            ["prod-eu", "staging-us", "eks-dev", "morbstack"])
        XCTAssertEqual(
            itemNames(inSection: "users", of: onDisk),
            ["prod-eu-admin", "staging-us-dev", "eks-dev-user", "morbstack"])

        let backupPath = try XCTUnwrap(outcome.backupPath)
        let backupText = try String(contentsOfFile: backupPath, encoding: .utf8)
        XCTAssertEqual(currentContextLines(in: backupText), ["current-context: prod-eu"])

        let missingCurrentFixture = """
            apiVersion: v1
            kind: Config
            clusters:
            - cluster:
                server: https://alpha.example.com
              name: alpha
            - cluster:
                server: https://beta.example.com
              name: beta
            contexts:
            - context:
                cluster: alpha
                user: alpha-user
              name: alpha
            - context:
                cluster: beta
                user: beta-user
              name: beta
            users:
            - name: alpha-user
              user:
                token: ALPHA
            - name: beta-user
              user:
                token: BETA
            """
        let (addedCurrent, _) = K8s.mergeKubeconfig(
            existing: missingCurrentFixture, morbstackConfig: rewritten, switchContext: true)
        XCTAssertEqual(currentContextLines(in: addedCurrent), ["current-context: morbstack"])
        XCTAssertEqual(itemNames(inSection: "clusters", of: addedCurrent), ["alpha", "beta", "morbstack"])
        XCTAssertEqual(itemNames(inSection: "contexts", of: addedCurrent), ["alpha", "beta", "morbstack"])
        XCTAssertEqual(itemNames(inSection: "users", of: addedCurrent), ["alpha-user", "beta-user", "morbstack"])
    }

    func testMergedExportPreservesNonStandardSectionOrderAndReplacesPartialMorbstackEntry() throws {
        let nonStandardFixture = """
            apiVersion: v1
            kind: Config
            current-context: ops-cluster
            contexts:
            - context:
                cluster: ops-cluster
                user: ops-user
              name: ops-cluster
            - context:
                cluster: stale-cluster
                user: stale-user
              name: morbstack
            - context:
                cluster: qa-cluster
                user: qa-user
              name: qa-cluster
            users:
            - name: ops-user
              user:
                token: OPS-TOKEN
            - name: qa-user
              user:
                token: QA-TOKEN
            clusters:
            - cluster:
                server: https://ops.example.com
              name: ops-cluster
            - cluster:
                server: https://qa.example.com
              name: qa-cluster
            """
        let rewritten = K8s.rewriteKubeconfig(guestKubeconfig, hostPort: 6448)
        let (merged, replaced) = K8s.mergeKubeconfig(
            existing: nonStandardFixture, morbstackConfig: rewritten, switchContext: false)

        XCTAssertTrue(replaced)
        XCTAssertEqual(currentContextLines(in: merged), ["current-context: ops-cluster"])
        XCTAssertEqual(itemNames(inSection: "contexts", of: merged), ["ops-cluster", "qa-cluster", "morbstack"])
        XCTAssertEqual(itemNames(inSection: "users", of: merged), ["ops-user", "qa-user", "morbstack"])
        XCTAssertEqual(itemNames(inSection: "clusters", of: merged), ["ops-cluster", "qa-cluster", "morbstack"])
        XCTAssertFalse(merged.contains("stale-cluster"))
        XCTAssertFalse(merged.contains("stale-user"))

        let contextsIndex = try XCTUnwrap(sectionHeaderIndex("contexts", in: merged))
        let usersIndex = try XCTUnwrap(sectionHeaderIndex("users", in: merged))
        let clustersIndex = try XCTUnwrap(sectionHeaderIndex("clusters", in: merged))
        XCTAssertLessThan(contextsIndex, usersIndex)
        XCTAssertLessThan(usersIndex, clustersIndex)
    }
}
