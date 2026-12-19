// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").

import Foundation
import XCTest

@testable import MorbstackAppCore

/// Coverage for the Images / Volumes / Networks list logic: what a search matches, what
/// order a column sorts in, which section a row lands in, and how the pull log collapses.
final class TrackCResourceListTests: XCTestCase {

    // MARK: - Fixtures

    private func image(
        id: String,
        tags: [String],
        size: Int64 = 1_000,
        used: Int = 0,
        ageSeconds: TimeInterval = 0
    ) -> ImageSummary {
        ImageSummary(
            id: id, repoTags: tags, size: size,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000 - ageSeconds),
            containersUsing: used)
    }

    private func volume(_ name: String, size: Int64? = nil, refCount: Int? = 0) -> VolumeSummary {
        VolumeSummary(
            name: name, driver: "local", mountpoint: "/var/lib/docker/volumes/\(name)/_data",
            size: size, refCount: refCount)
    }

    private func container(
        _ name: String,
        image: String,
        state: String = "running",
        status: String = "Up 1 minute",
        composeProject: String? = nil,
        composeService: String? = nil,
        imageID: String? = nil
    ) -> ContainerSummary {
        ContainerSummary(
            id: "container-\(name)", names: [name], displayName: name, image: image,
            state: state, status: status, composeProject: composeProject,
            composeService: composeService, ports: [], createdAt: .distantPast,
            imageID: imageID)
    }

    private func network(_ name: String, driver: String = "bridge", containers: Int = 0) -> NetworkSummary {
        NetworkSummary(id: "net-\(name)", name: name, driver: driver, scope: "local", containers: containers)
    }

    private func inspectedNetwork(
        scope: String = "local",
        isAttachable: Bool? = nil,
        members: [NetworkInspection.Member] = []
    ) -> NetworkInspection {
        NetworkInspection(
            id: "network-id",
            name: "project_default",
            driver: "bridge",
            scope: scope,
            enableIPv6: nil,
            isInternal: nil,
            isAttachable: isAttachable,
            isIngress: nil,
            isConfigOnly: nil,
            configFrom: nil,
            ipamDriver: nil,
            ipamConfigurations: [],
            options: [],
            labels: [],
            members: members)
    }

    private let anonymousName = String(repeating: "0f1e2d3c", count: 8)

    // MARK: - Image search

    func testAnEmptyQueryMatchesEverything() {
        let subject = image(id: "sha256:aa", tags: ["nginx:latest"])
        XCTAssertTrue(TrackCImageList.matches(subject, query: ""))
        XCTAssertTrue(TrackCImageList.matches(subject, query: "   "))
    }

    func testSearchMatchesTagsShortIDsAndFullIDs() {
        let subject = image(id: "sha256:deadbeefcafe0123", tags: ["ghcr.io/acme/api:v2"])

        XCTAssertTrue(TrackCImageList.matches(subject, query: "acme"))
        XCTAssertTrue(TrackCImageList.matches(subject, query: "V2"), "search is case-insensitive")
        XCTAssertTrue(TrackCImageList.matches(subject, query: "deadbeef"))
        XCTAssertTrue(TrackCImageList.matches(subject, query: "sha256:deadbeefcafe0123"))
        XCTAssertFalse(TrackCImageList.matches(subject, query: "postgres"))
    }

    func testSearchMatchesAnyTagNotJustTheFirst() {
        let subject = image(id: "sha256:aa", tags: ["nginx:latest", "nginx:1.25"])
        XCTAssertTrue(TrackCImageList.matches(subject, query: "1.25"))
    }

    // MARK: - Image tag request

    func testTagRequestKeepsRegistryHostPortSeparateFromTheTag() throws {
        let request = try XCTUnwrap(
            ImageTagRequest(
                sourceImageID: "sha256:deadbeef",
                repository: " registry.local:5000/team/api ",
                tag: " build-42 "))

        XCTAssertEqual(request.sourceImageID, "sha256:deadbeef")
        XCTAssertEqual(request.repository, "registry.local:5000/team/api")
        XCTAssertEqual(request.tag, "build-42")
        XCTAssertEqual(request.targetReference, "registry.local:5000/team/api:build-42")
    }

    func testTagRequestRejectsOnlyEmptyFieldsRatherThanInventingReferenceRules() {
        XCTAssertNil(ImageTagRequest(sourceImageID: "", repository: "team/api", tag: "v1"))
        XCTAssertNil(ImageTagRequest(sourceImageID: "sha256:abc", repository: "   ", tag: "v1"))
        XCTAssertNil(ImageTagRequest(sourceImageID: "sha256:abc", repository: "team/api", tag: "  "))
    }

    // MARK: - Selected-image container references

    func testInspectorMatchesOnlyExactCurrentTagsOrTheFullImageID() {
        let subject = image(id: "sha256:deadbeef", tags: ["nginx:latest", "nginx:1.27"], used: 2)
        let usage = TrackCImageInspector.containerUsage(
            for: subject,
            in: [
                container("tagged", image: "nginx:latest"),
                container("by-id", image: "sha256:deadbeef"),
                container("other-tag", image: "nginx:1.26"),
                container("similar-id", image: "sha256:deadbeef00"),
            ])

        XCTAssertEqual(
            usage,
            .complete([container("tagged", image: "nginx:latest"), container("by-id", image: "sha256:deadbeef")]),
            "A partial tag or ID match could incorrectly present another image's container as a dependency.")
    }

    func testInspectorKeepsAnUnreportedContainerCountDistinctFromZero() {
        let subject = image(id: "sha256:deadbeef", tags: ["nginx:latest"], used: -1)

        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: subject, in: nil),
            .unreported(known: []))
        let unavailableCell = TrackCImageInspector.usageCellDisplay(for: subject, in: nil)
        XCTAssertEqual(unavailableCell.text, "—")
        XCTAssertTrue(unavailableCell.isUnavailable)

        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: subject, in: []),
            .none)
        let zeroCell = TrackCImageInspector.usageCellDisplay(for: subject, in: [])
        XCTAssertEqual(zeroCell.text, "0")
        XCTAssertFalse(zeroCell.isUnavailable)
    }

    func testInspectorReportsMissingOrInconsistentContainerInventoryTruthfully() {
        let subject = image(id: "sha256:deadbeef", tags: ["nginx:latest"], used: 2)
        let known = container("web", image: "nginx:latest")

        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: subject, in: [known]),
            .incomplete(known: [known], reported: 2))
        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: subject, in: [
                known,
                container("worker", image: "sha256:deadbeef"),
                container("cron", image: "nginx:latest"),
            ]),
            .inconsistent(
                known: [
                    known,
                    container("worker", image: "sha256:deadbeef"),
                    container("cron", image: "nginx:latest"),
                ],
                reported: 2))
    }

    func testReconcilesZeroOneAndMultipleComposePlusStandaloneContainersWhenImageListOmitsCount() {
        let nginx = image(id: "sha256:nginx-alpine", tags: ["nginx:alpine"], used: -1)
        let unrelated = container("db", image: "postgres:16-alpine", imageID: "sha256:postgres")
        let compose = container(
            "demo-web-1",
            image: "nginx:alpine",
            composeProject: "demo",
            composeService: "web",
            imageID: "sha256:nginx-alpine")
        let standalone = container(
            "solo-nginx",
            image: "docker.io/library/nginx:alpine",
            imageID: "sha256:nginx-alpine")

        let zero = TrackCImageInspector.reconcileUsage(in: [nginx], using: [unrelated])
        XCTAssertEqual(zero[0].containersUsing, 0)
        XCTAssertEqual(TrackCImageInspector.usageCellDisplay(for: zero[0], in: [unrelated]).text, "0")
        XCTAssertEqual(TrackCImageInspector.containerUsage(for: zero[0], in: [unrelated]), .none)

        let one = TrackCImageInspector.reconcileUsage(in: [nginx], using: [standalone, unrelated])
        XCTAssertEqual(one[0].containersUsing, 1)
        XCTAssertEqual(TrackCImageInspector.usageCellDisplay(for: one[0], in: [standalone, unrelated]).text, "1")
        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: one[0], in: [standalone, unrelated]),
            .complete([standalone]))

        let multiple = TrackCImageInspector.reconcileUsage(in: [nginx], using: [compose, standalone, unrelated])
        XCTAssertEqual(multiple[0].containersUsing, 2)
        XCTAssertEqual(
            TrackCImageInspector.usageCellDisplay(for: multiple[0], in: [compose, standalone, unrelated]).text,
            "2")
        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: multiple[0], in: [compose, standalone, unrelated]),
            .complete([compose, standalone]))
    }

    func testReconcilesStoppedContainersAlongsideRunningAndAlone() {
        let nginx = image(id: "sha256:nginx-alpine", tags: ["nginx:alpine"], used: -1)
        let runningCompose = container(
            "demo-web-1",
            image: "nginx:alpine",
            state: "running",
            status: "Up 2 minutes",
            composeProject: "demo",
            composeService: "web",
            imageID: "sha256:nginx-alpine")
        let stoppedStandalone = container(
            "stopped-nginx",
            image: "nginx:alpine",
            state: "exited",
            status: "Exited (0) 1 minute ago",
            imageID: "sha256:nginx-alpine")

        let mixed = TrackCImageInspector.reconcileUsage(
            in: [nginx],
            using: [runningCompose, stoppedStandalone])
        XCTAssertEqual(mixed[0].containersUsing, 2)
        XCTAssertEqual(
            TrackCImageInspector.usageCellDisplay(for: mixed[0], in: [runningCompose, stoppedStandalone]).text,
            "2")
        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: mixed[0], in: [runningCompose, stoppedStandalone]),
            .complete([runningCompose, stoppedStandalone]))

        let stoppedOnly = TrackCImageInspector.reconcileUsage(
            in: [nginx],
            using: [stoppedStandalone])
        XCTAssertEqual(stoppedOnly[0].containersUsing, 1)
        XCTAssertEqual(
            TrackCImageInspector.usageCellDisplay(for: stoppedOnly[0], in: [stoppedStandalone]).text,
            "1")
        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: stoppedOnly[0], in: [stoppedStandalone]),
            .complete([stoppedStandalone]))
    }

    func testDiskScanCountIsUsedOnlyWhenContainerInventoryIsUnavailable() {
        // A `-1` image-list row into which a Disk scan has since merged a count of 2.
        var scanned = image(id: "sha256:nginx-alpine", tags: ["nginx:alpine"], used: 2)
        scanned.reportedContainersUsing = -1

        XCTAssertEqual(TrackCImageInspector.usageCellDisplay(for: scanned, in: nil).text, "2")
        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: scanned, in: nil),
            .incomplete(known: [], reported: 2))
        // A loaded inventory outranks the point-in-time scan.
        XCTAssertEqual(TrackCImageInspector.usageCellDisplay(for: scanned, in: []).text, "0")
        XCTAssertEqual(TrackCImageInspector.reconcileUsage(in: [scanned], using: [])[0].containersUsing, 0)
    }

    func testWireContainerDecodingPreservesImageIDAndMatchesRetaggedImagesByImmutableID() throws {
        let payload = """
        {
          "Id": "container-retagged",
          "Names": ["/old-web"],
          "Image": "nginx:alpine",
          "ImageID": "sha256:old-digest",
          "State": "running",
          "Status": "Up 5 minutes"
        }
        """
        let wire = try JSONDecoder().decode(Wire.Container.self, from: Data(payload.utf8))
        let decoded = ContainerSummary(wire)
        XCTAssertEqual(decoded.image, "nginx:alpine")
        XCTAssertEqual(decoded.imageID, "sha256:old-digest")

        let oldDangling = image(id: "sha256:old-digest", tags: ["<none>:<none>"], used: -1)
        let newTagged = image(id: "sha256:new-digest", tags: ["nginx:alpine"], used: -1)
        let reconciled = TrackCImageInspector.reconcileUsage(
            in: [oldDangling, newTagged],
            using: [decoded])

        XCTAssertEqual(reconciled[0].containersUsing, 1)
        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: reconciled[0], in: [decoded]),
            .complete([decoded]))
        XCTAssertEqual(reconciled[1].containersUsing, 0)
        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: reconciled[1], in: [decoded]),
            .none)
    }

    @MainActor
    func testAppModelReconcilesImageUsageAcrossLifecycleAndRefreshAfterRemoval() async {
        let nginx = image(id: "sha256:nginx-alpine", tags: ["nginx:alpine"], used: -1)
        let compose = container(
            "demo-web-1",
            image: "nginx:alpine",
            state: "running",
            status: "Up 1 minute",
            composeProject: "demo",
            composeService: "web",
            imageID: "sha256:nginx-alpine")
        let standalone = container(
            "solo-nginx",
            image: "nginx:alpine",
            state: "running",
            status: "Up 1 minute",
            imageID: "sha256:nginx-alpine")
        let stoppedStandalone = container(
            "solo-nginx",
            image: "nginx:alpine",
            state: "exited",
            status: "Exited (0) 10 seconds ago",
            imageID: "sha256:nginx-alpine")

        let client = StubImageUsageDockerClient(images: [nginx], containers: [])
        let model = AppModel(
            client: client,
            daemon: ShotDaemonClient(reporting: ShotFixtures.engineRunning))
        model.engine = ShotFixtures.engineRunning

        // 0 containers: reconciled to 0 (not dash).
        await model.refreshAll()
        XCTAssertTrue(model.hasLoadedContainers)
        XCTAssertEqual(model.images.first?.containersUsing, 0)
        XCTAssertEqual(
            TrackCImageInspector.usageCellDisplay(for: model.images[0], in: model.containerInventory).text,
            "0")
        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: model.images[0], in: model.containerInventory),
            .none)

        // 1 standalone container.
        client.setState(images: [nginx], containers: [standalone])
        await model.refreshAll()
        XCTAssertEqual(model.images[0].containersUsing, 1)
        XCTAssertEqual(
            TrackCImageInspector.usageCellDisplay(for: model.images[0], in: model.containerInventory).text,
            "1")
        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: model.images[0], in: model.containerInventory),
            .complete([standalone]))

        // Multiple: 1 Compose + 1 standalone container.
        client.setState(images: [nginx], containers: [compose, standalone])
        await model.refreshAll()
        XCTAssertEqual(model.images[0].containersUsing, 2)
        XCTAssertEqual(
            TrackCImageInspector.usageCellDisplay(for: model.images[0], in: model.containerInventory).text,
            "2")
        let multipleUsage = TrackCImageInspector.containerUsage(
            for: model.images[0],
            in: model.containerInventory)
        if case .complete(let listed) = multipleUsage {
            XCTAssertEqual(Set(listed.map(\.id)), Set([compose.id, standalone.id]))
        } else {
            XCTFail("Expected .complete with both Compose and standalone containers, got \(multipleUsage)")
        }

        // Running + stopped, then stopped only.
        client.setState(images: [nginx], containers: [compose, stoppedStandalone])
        await model.refreshAll()
        XCTAssertEqual(model.images[0].containersUsing, 2)

        client.setState(images: [nginx], containers: [stoppedStandalone])
        await model.refreshAll()
        XCTAssertEqual(model.images[0].containersUsing, 1)
        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: model.images[0], in: model.containerInventory),
            .complete([stoppedStandalone]))

        // Optimistic removal drops count immediately, then refresh after removal settles to 1 and 0.
        client.setState(images: [nginx], containers: [compose, standalone])
        await model.refreshAll()
        XCTAssertEqual(model.images[0].containersUsing, 2)

        client.setState(images: [nginx], containers: [compose])
        await model.containerAction(.remove, id: standalone.id)
        XCTAssertEqual(model.images[0].containersUsing, 1)
        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: model.images[0], in: model.containerInventory),
            .complete([compose]))

        await model.refreshAll()
        XCTAssertEqual(model.images[0].containersUsing, 1)

        client.setState(images: [nginx], containers: [])
        await model.refreshAll()
        XCTAssertEqual(model.images[0].containersUsing, 0)
        XCTAssertEqual(
            TrackCImageInspector.usageCellDisplay(for: model.images[0], in: model.containerInventory).text,
            "0")
        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: model.images[0], in: model.containerInventory),
            .none)

        // When container inventory fails to load and /images/json omits count, show unavailable ("—"), not 0.
        client.setState(
            images: [nginx],
            containers: [],
            containersError: DockerClientError.http(status: 500, message: "containers unavailable"))
        await model.refreshAll()
        XCTAssertFalse(model.hasLoadedContainers)
        XCTAssertEqual(model.images[0].containersUsing, -1)
        let unavailable = TrackCImageInspector.usageCellDisplay(
            for: model.images[0],
            in: model.containerInventory)
        XCTAssertEqual(unavailable.text, "—")
        XCTAssertTrue(unavailable.isUnavailable)
        XCTAssertEqual(
            TrackCImageInspector.containerUsage(for: model.images[0], in: model.containerInventory),
            .unreported(known: []))
    }

    // MARK: - Image sorting

    func testSizeSortsAscendingAndDescending() {
        let images = [
            image(id: "sha256:a", tags: ["a:1"], size: 300),
            image(id: "sha256:b", tags: ["b:1"], size: 100),
            image(id: "sha256:c", tags: ["c:1"], size: 200),
        ]

        XCTAssertEqual(
            TrackCImageList.sorted(images, by: .size, ascending: true).map(\.size), [100, 200, 300])
        XCTAssertEqual(
            TrackCImageList.sorted(images, by: .size, ascending: false).map(\.size), [300, 200, 100])
    }

    func testRepositorySortIsNaturalNotLexicographic() {
        let images = [
            image(id: "sha256:a", tags: ["app10:latest"]),
            image(id: "sha256:b", tags: ["app9:latest"]),
            image(id: "sha256:c", tags: ["app2:latest"]),
        ]

        XCTAssertEqual(
            TrackCImageList.sorted(images, by: .repository, ascending: true).map(\.repository),
            ["app2", "app9", "app10"],
            "a plain string sort would put app10 before app2")
    }

    func testEqualSizesTieBreakOnRepositorySoTheTableDoesNotReshuffle() {
        let images = [
            image(id: "sha256:a", tags: ["zebra:1"], size: 500),
            image(id: "sha256:b", tags: ["alpha:1"], size: 500),
        ]

        XCTAssertEqual(
            TrackCImageList.sorted(images, by: .size, ascending: true).map(\.repository),
            ["alpha", "zebra"])
    }

    func testCreatedSortUsesTheTimestampNotTheString() {
        let images = [
            image(id: "sha256:old", tags: ["old:1"], ageSeconds: 90_000),
            image(id: "sha256:new", tags: ["new:1"], ageSeconds: 0),
        ]

        XCTAssertEqual(
            TrackCImageList.sorted(images, by: .created, ascending: false).map(\.repository),
            ["new", "old"])
    }

    // MARK: - Image sections

    func testDanglingLayersAreSplitOutAndOrderedLargestFirst() {
        let images = [
            image(id: "sha256:tagged", tags: ["nginx:latest"], size: 10),
            image(id: "sha256:d1", tags: [], size: 100),
            image(id: "sha256:d2", tags: ["<none>:<none>"], size: 900),
        ]

        let split = TrackCImageList.sections(
            images: images, query: "", sortKey: .repository, ascending: true)

        XCTAssertEqual(split.tagged.map(\.id), ["sha256:tagged"])
        XCTAssertEqual(
            split.dangling.map(\.id), ["sha256:d2", "sha256:d1"],
            "the dangling pile is ordered by what it costs, never alphabetically")
    }

    func testTheSearchFilterAppliesToBothSections() {
        let images = [
            image(id: "sha256:aaa111", tags: ["nginx:latest"]),
            image(id: "sha256:bbb222", tags: []),
        ]

        let split = TrackCImageList.sections(
            images: images, query: "bbb", sortKey: .repository, ascending: true)

        XCTAssertTrue(split.tagged.isEmpty)
        XCTAssertEqual(split.dangling.map(\.id), ["sha256:bbb222"])
    }

    func testTotalSizeIgnoresNegativeSizes() {
        let images = [
            image(id: "sha256:a", tags: ["a:1"], size: 400),
            image(id: "sha256:b", tags: ["b:1"], size: -100),
        ]
        XCTAssertEqual(TrackCImageList.totalSize(images), 400)
    }

    // MARK: - Pull log

    func testPullReferenceTrimsOnlyOuterWhitespace() {
        XCTAssertEqual(
            TrackCImagePullState.reference(from: " \n  nginx:alpine\t "),
            "nginx:alpine")
        XCTAssertEqual(
            TrackCImagePullState.reference(from: "registry.example:5000/team/image:1.2"),
            "registry.example:5000/team/image:1.2",
            "Docker, not the presentation layer, owns reference syntax validation")
        XCTAssertNil(TrackCImagePullState.reference(from: " \n\t "))
    }

    func testPullStateKeepsTerminalResultDistinctFromInFlightWork() {
        XCTAssertTrue(TrackCImagePullState.ready.allowsPull)
        XCTAssertFalse(TrackCImagePullState.ready.isWorking)
        XCTAssertNil(TrackCImagePullState.ready.reference)

        let working = TrackCImagePullState.pulling(reference: "nginx:alpine")
        XCTAssertTrue(working.isWorking)
        XCTAssertFalse(working.allowsPull)
        XCTAssertEqual(working.reference, "nginx:alpine")

        let succeeded = TrackCImagePullState.succeeded(reference: "nginx:alpine")
        XCTAssertFalse(succeeded.isWorking)
        XCTAssertFalse(succeeded.allowsPull, "a completed result should remain reviewable")
        XCTAssertEqual(succeeded.reference, "nginx:alpine")

        let failed = TrackCImagePullState.failed(reference: "private/image", message: "denied")
        XCTAssertFalse(failed.isWorking)
        XCTAssertTrue(failed.allowsPull, "a failure must expose a real retry state")
        XCTAssertEqual(failed.reference, "private/image")
        XCTAssertEqual(failed.failureMessage, "denied")
    }

    func testLayerKeyRecognisesALayerIDAndNothingElse() {
        XCTAssertEqual(TrackCPullLog.layerKey("a1b2c3d4e5f6: Downloading  4.2MB/91MB"), "a1b2c3d4e5f6")
        XCTAssertEqual(
            TrackCPullLog.layerKey(String(repeating: "ab", count: 32) + ": Pull complete"),
            String(repeating: "ab", count: 32),
            "some registries send the full 64-character digest as the id")

        XCTAssertNil(TrackCPullLog.layerKey("Pulling from library/nginx"))
        XCTAssertNil(
            TrackCPullLog.layerKey("Status: Downloaded newer image for nginx:latest"),
            "a status sentence is not a layer id, even though it contains a colon")
        XCTAssertNil(TrackCPullLog.layerKey("Digest: sha256:abcdef"))
        XCTAssertNil(
            TrackCPullLog.layerKey("latest: Pulling from library/nginx"),
            "the engine puts the tag in the id slot for this one line")
        XCTAssertNil(TrackCPullLog.layerKey("a1b2: too short to be a layer"))
        XCTAssertNil(TrackCPullLog.layerKey(": orphaned colon"))
    }

    func testConsecutiveUpdatesForOneLayerRewriteTheSameLine() {
        var lines: [String] = []
        lines = TrackCPullLog.appending("a1b2c3d4e5f6: Downloading  1MB/91MB", to: lines)
        lines = TrackCPullLog.appending("a1b2c3d4e5f6: Downloading  40MB/91MB", to: lines)
        lines = TrackCPullLog.appending("a1b2c3d4e5f6: Download complete", to: lines)

        XCTAssertEqual(lines, ["a1b2c3d4e5f6: Download complete"])
    }

    func testADifferentLayerStartsANewLine() {
        var lines: [String] = []
        lines = TrackCPullLog.appending("a1b2c3d4e5f6: Downloading  1MB/91MB", to: lines)
        lines = TrackCPullLog.appending("c3d4e5f6a1b2: Downloading  2MB/40MB", to: lines)
        lines = TrackCPullLog.appending("a1b2c3d4e5f6: Download complete", to: lines)

        XCTAssertEqual(
            lines,
            [
                "a1b2c3d4e5f6: Downloading  1MB/91MB",
                "c3d4e5f6a1b2: Downloading  2MB/40MB",
                "a1b2c3d4e5f6: Download complete",
            ],
            "collapsing only applies to the line immediately above, so interleaved layers all survive")
    }

    func testStatusLinesAreNeverCollapsedIntoEachOther() {
        // The bug this guards: `Status:` and `Digest:` both parse as a "prefix before a
        // colon", and a naive layer key would overwrite one with the other.
        var lines: [String] = []
        lines = TrackCPullLog.appending("Pulling from library/nginx", to: lines)
        lines = TrackCPullLog.appending("Pulling fs layer", to: lines)
        lines = TrackCPullLog.appending("Digest: sha256:aaaa", to: lines)
        lines = TrackCPullLog.appending("Status: Downloaded newer image for nginx:latest", to: lines)

        XCTAssertEqual(lines.count, 4)
    }

    func testBlankLinesAreDroppedAndWhitespaceIsTrimmed() {
        var lines = TrackCPullLog.appending("   ", to: [])
        XCTAssertTrue(lines.isEmpty)

        lines = TrackCPullLog.appending("  Pull complete\n", to: lines)
        XCTAssertEqual(lines, ["Pull complete"])
    }

    func testTheLogIsCappedAtTheLimitKeepingTheTail() {
        var lines: [String] = []
        for index in 0..<30 {
            lines = TrackCPullLog.appending("line \(index)", to: lines, limit: 10)
        }

        XCTAssertEqual(lines.count, 10)
        XCTAssertEqual(lines.first, "line 20")
        XCTAssertEqual(lines.last, "line 29")
    }

    func testBatchAppendMatchesLineByLineAppend() {
        let batch = [
            "aaaabbbbcccc: Downloading 1MB",
            "aaaabbbbcccc: Downloading 2MB",
            "ddddeeeeffff: Waiting",
            "Status: Downloaded",
        ]

        let batched = TrackCPullLog.appending(contentsOf: batch, to: [])
        let oneByOne = batch.reduce([String]()) { TrackCPullLog.appending($1, to: $0) }

        XCTAssertEqual(batched, oneByOne)
        XCTAssertEqual(
            batched,
            ["aaaabbbbcccc: Downloading 2MB", "ddddeeeeffff: Waiting", "Status: Downloaded"])
    }

    // MARK: - Pull buffer

    func testDrainReturnsEverythingBufferedThenEmpties() {
        let buffer = TrackCPullBuffer()
        buffer.append("one")
        buffer.append("two")

        XCTAssertEqual(buffer.drain(), ["one", "two"])
        XCTAssertEqual(buffer.drain(), [], "a second drain must not replay the same lines")
    }

    func testTheBufferPreservesOrderUnderConcurrentAppends() {
        // The reason the buffer exists: `DockerClient.pull` calls its progress closure
        // from a reader thread while the UI drains on the main actor.
        let buffer = TrackCPullBuffer()
        let finished = expectation(description: "appends complete")
        finished.expectedFulfillmentCount = 2

        DispatchQueue.global().async {
            for index in 0..<500 { buffer.append("a\(index)") }
            finished.fulfill()
        }
        DispatchQueue.global().async {
            for index in 0..<500 { buffer.append("b\(index)") }
            finished.fulfill()
        }
        wait(for: [finished], timeout: 5)

        let drained = buffer.drain()
        XCTAssertEqual(drained.count, 1_000)
        XCTAssertEqual(drained.filter { $0.hasPrefix("a") }, (0..<500).map { "a\($0)" })
        XCTAssertEqual(drained.filter { $0.hasPrefix("b") }, (0..<500).map { "b\($0)" })
    }

    // MARK: - Volumes

    func testUnusedPlanTakesOnlyUnusedVolumesBiggestFirst() {
        let volumes = [
            volume("attached", size: 9_000, refCount: 1),
            volume("small_orphan", size: 100, refCount: 0),
            volume("big_orphan", size: 5_000, refCount: 0),
        ]

        let plan = TrackCVolumeList.unusedPlan(volumes)

        XCTAssertEqual(plan.items.map(\.id), ["big_orphan", "small_orphan"])
        XCTAssertEqual(plan.knownBytes, 5_100)
        XCTAssertFalse(plan.hasUnknownSizes)
    }

    func testUnusedPlanLabelsAnonymousAndNamedVolumesDifferently() {
        let plan = TrackCVolumeList.unusedPlan([volume(anonymousName, size: 1), volume("db_data", size: 2)])

        let byID = Dictionary(uniqueKeysWithValues: plan.items.map { ($0.id, $0.detail) })
        XCTAssertEqual(byID["db_data"], "named · local")
        XCTAssertEqual(byID[anonymousName], "anonymous · local")
    }

    func testUnusedPlanFlagsAnUnreportedSize() {
        let plan = TrackCVolumeList.unusedPlan([volume("mystery", size: nil)])

        XCTAssertTrue(plan.hasUnknownSizes)
        XCTAssertEqual(plan.knownBytes, 0)
        XCTAssertNil(plan.items.first?.bytes)
    }

    func testAVolumeWithAnUnreportedRefCountIsNeverOfferedForPruning() {
        // The Engine omits usage data unless it was asked for, so a nil refCount
        // means "unknown", not "zero". Offering an unknown-usage volume for deletion
        // would be offering to delete data that may well be in use — so it stays out
        // of the plan, and the row says "Not scanned yet" rather than showing an
        // unused dot. The two must keep agreeing.
        let mystery = volume("no_usage_data", size: 10, refCount: nil)
        XCTAssertFalse(mystery.isUnused)
        XCTAssertEqual(TrackCVolumeInspector.referenceRowValue(for: mystery.refCount), "Not scanned yet")
        XCTAssertEqual(TrackCVolumeList.unusedPlan([mystery]).items.map(\.id), [])
    }

    func testVolumeSearchCoversNameDriverAndMountpoint() {
        let subject = volume("postgres_data", size: 1)
        XCTAssertTrue(TrackCVolumeList.matches(subject, query: "POSTGRES"))
        XCTAssertTrue(TrackCVolumeList.matches(subject, query: "local"))
        XCTAssertTrue(TrackCVolumeList.matches(subject, query: "/var/lib/docker"))
        XCTAssertFalse(TrackCVolumeList.matches(subject, query: "redis"))
    }

    func testVolumesWithUnknownSizesSortAlongsideZero() {
        let volumes = [volume("known", size: 50), volume("unknown", size: nil)]

        XCTAssertEqual(
            TrackCVolumeList.sorted(volumes, by: .size, ascending: true).map(\.name),
            ["unknown", "known"])
    }

    // MARK: - Networks

    func testNetworkCreateRequestKeepsTheV143BridgeAuthorityExplicit() {
        let labels = [
            NetworkCreateKeyValue(key: "com.example.owner", value: "operations"),
            NetworkCreateKeyValue(),
        ]
        let options = [
            NetworkCreateKeyValue(key: "com.docker.network.driver.mtu", value: "1450"),
        ]

        let result = NetworkCreateRequest.make(
            name: "project_default",
            enableIPv6: true,
            labels: labels,
            options: options)

        guard case .success(let request) = result else {
            return XCTFail("the bounded bridge request should be valid")
        }
        XCTAssertEqual(request.name, "project_default")
        XCTAssertEqual(request.driver, .bridge)
        XCTAssertEqual(request.ipv4Mode, .dockerDefault)
        XCTAssertTrue(request.enableIPv6)
        XCTAssertEqual(request.labels, ["com.example.owner": "operations"])
        XCTAssertEqual(request.options, ["com.docker.network.driver.mtu": "1450"])
    }

    func testNetworkCreateRequestRejectsAmbiguousAdvancedEntries() {
        XCTAssertEqual(
            NetworkCreateRequest.make(
                name: "project_default",
                enableIPv6: false,
                labels: [NetworkCreateKeyValue(key: "", value: "orphaned")],
                options: []),
            .failure(.labelKeyRequired))

        XCTAssertEqual(
            NetworkCreateRequest.make(
                name: "project_default",
                enableIPv6: false,
                labels: [
                    NetworkCreateKeyValue(key: "com.example.owner", value: "one"),
                    NetworkCreateKeyValue(key: "com.example.owner", value: "two"),
                ],
                options: []),
            .failure(.duplicateLabel("com.example.owner")))

        XCTAssertEqual(
            NetworkCreateRequest.make(
                name: "project_default",
                enableIPv6: false,
                labels: [],
                options: [NetworkCreateKeyValue(key: "", value: "1450")]),
            .failure(.optionKeyRequired))
    }

    func testNetworkMembershipCandidatesAreRunningAndNotAlreadyAttached() {
        let attached = NetworkInspection.Member(
            id: "container-api",
            name: "api",
            endpointID: nil,
            macAddress: nil,
            ipv4Address: nil,
            ipv6Address: nil,
            aliases: [])
        var stopped = container("worker", image: "worker:latest")
        stopped.state = "exited"
        stopped.status = "Exited (0) 1 minute ago"
        let available = container("database", image: "postgres:16")

        let candidates = NetworkMembershipCandidates.connectable(
            containers: [container("api", image: "api:latest"), stopped, available],
            members: [attached])

        XCTAssertEqual(candidates.map(\.id), ["container-database"])
        XCTAssertEqual(candidates.map(\.name), ["database"])
    }

    func testNetworkMembershipAliasesKeepOnlyNonemptyCommaSeparatedValues() {
        XCTAssertEqual(
            NetworkMembershipCandidates.aliases(from: " api , , database,cache "),
            ["api", "database", "cache"])
    }

    func testNetworkMembershipRespectsTheEngineScopeContract() {
        XCTAssertTrue(NetworkMembershipCandidates.canConnect(to: inspectedNetwork(scope: "local")))
        XCTAssertFalse(NetworkMembershipCandidates.canConnect(to: inspectedNetwork(scope: "global")))
        XCTAssertFalse(NetworkMembershipCandidates.canConnect(to: inspectedNetwork(scope: "swarm")))
        XCTAssertTrue(NetworkMembershipCandidates.canConnect(to: inspectedNetwork(scope: "swarm", isAttachable: true)))
        XCTAssertTrue(NetworkMembershipCandidates.canDisconnect(from: inspectedNetwork(scope: "local")))
        XCTAssertFalse(NetworkMembershipCandidates.canDisconnect(from: inspectedNetwork(scope: "swarm", isAttachable: true)))
    }

    func testNetworkMembershipAvailabilityReasonsMatchTheOfferedCommands() {
        let attached = NetworkInspection.Member(
            id: "container-api",
            name: "api",
            endpointID: nil,
            macAddress: nil,
            ipv4Address: nil,
            ipv6Address: nil,
            aliases: [])
        let running = container("api", image: "api:latest")
        var stopped = container("api", image: "api:latest")
        stopped.state = "exited"
        stopped.status = "Exited (0) 1 minute ago"

        XCTAssertNil(
            NetworkMembershipCandidates.connectAvailabilityReason(
                for: inspectedNetwork(scope: "local"),
                candidates: [NetworkMembershipCandidate(running)]))
        XCTAssertEqual(
            NetworkMembershipCandidates.connectAvailabilityReason(
                for: inspectedNetwork(scope: "swarm"),
                candidates: [NetworkMembershipCandidate(running)]),
            "Docker allows manual connections to a swarm network only when it is attachable.")
        XCTAssertEqual(
            NetworkMembershipCandidates.connectAvailabilityReason(
                for: inspectedNetwork(scope: "local"),
                candidates: []),
            "No running container is available to connect to this network.")

        XCTAssertNil(
            NetworkMembershipCandidates.disconnectUnavailableReason(
                for: inspectedNetwork(scope: "local", members: [attached]),
                members: [attached],
                containers: [stopped, running]))
        XCTAssertEqual(
            NetworkMembershipCandidates.disconnectUnavailableReason(
                for: inspectedNetwork(scope: "swarm", members: [attached]),
                members: [attached],
                containers: [running]),
            "Docker does not support disconnecting containers from a swarm-scoped network through this endpoint.")
        XCTAssertEqual(
            NetworkMembershipCandidates.disconnectUnavailableReason(
                for: inspectedNetwork(scope: "local", members: [attached]),
                members: [attached],
                containers: [stopped]),
            "Docker disconnects running containers. Stopped attached containers remain listed but are not offered for force-disconnect.")
        XCTAssertNil(
            NetworkMembershipCandidates.disconnectUnavailableReason(
                for: inspectedNetwork(scope: "local"),
                members: [],
                containers: []))
    }

    func testNetworkNameSortIncludesBuiltInAndUserDefinedRecords() {
        let networks = [
            network("none"),
            network("my_app_default", driver: "bridge", containers: 3),
            network("host", driver: "host"),
            network("bridge"),
        ]

        let visible = TrackCNetworkList.visible(
            networks: networks, query: "", sortKey: .name, ascending: true)

        XCTAssertEqual(
            visible.map(\.name),
            ["bridge", "host", "my_app_default", "none"])
    }

    func testNetworkKindSortIncludesBuiltInAndUserDefinedRecords() {
        let networks = [
            network("none"),
            network("app_default"),
            network("bridge"),
            network("host", driver: "host"),
        ]

        let visible = TrackCNetworkList.visible(
            networks: networks, query: "", sortKey: .kind, ascending: true)

        XCTAssertEqual(visible.map(\.name), ["bridge", "host", "none", "app_default"])
        XCTAssertEqual(
            visible.map(TrackCNetworkList.kindLabel(for:)),
            ["Built-in", "Built-in", "Built-in", "User-defined"])
    }

    func testUnusedNetworksNeverIncludeTheBuiltInsEvenWhenEmpty() {
        let networks = [
            network("bridge"),
            network("host", driver: "host"),
            network("none"),
            network("orphan_net"),
            network("busy_net", containers: 2),
        ]

        XCTAssertEqual(TrackCNetworkList.unused(networks).map(\.name), ["orphan_net"])
    }

    func testNetworkSortByContainerCountTieBreaksOnName() {
        let networks = [network("zeta", containers: 1), network("alpha", containers: 1)]

        XCTAssertEqual(
            TrackCNetworkList.sorted(networks, by: .containers, ascending: true).map(\.name),
            ["alpha", "zeta"])
    }

    func testNetworkSearchCoversNameDriverAndID() {
        let subject = network("my_app_default", driver: "bridge")
        XCTAssertTrue(TrackCNetworkList.matches(subject, query: "app"))
        XCTAssertTrue(TrackCNetworkList.matches(subject, query: "BRIDGE"))
        XCTAssertTrue(TrackCNetworkList.matches(subject, query: "net-my_app"))
        XCTAssertFalse(TrackCNetworkList.matches(subject, query: "overlay"))
    }

    func testNetworkInspectionKeepsDockerConfigurationAndMembersSeparateAndSortable() throws {
        let payload = """
        {
          "Id": "network-id",
          "Name": "project_default",
          "Driver": "bridge",
          "Scope": "local",
          "EnableIPv6": true,
          "Internal": false,
          "Attachable": true,
          "Ingress": false,
          "ConfigOnly": false,
          "ConfigFrom": { "Network": "template-network" },
          "IPAM": {
            "Driver": "default",
            "Config": [{
              "Subnet": "172.28.0.0/16",
              "Gateway": "172.28.0.1",
              "IPRange": "172.28.0.0/24",
              "AuxAddress": {
                "database": "172.28.0.10",
                "router": "172.28.0.2"
              }
            }]
          },
          "Options": {
            "com.docker.network.bridge.mtu": "1500",
            "com.docker.network.bridge.name": "br0"
          },
          "Labels": {
            "com.docker.compose.project": "project",
            "com.docker.compose.network": "default"
          },
          "Containers": {
            "container-worker": {
              "Name": "/worker",
              "EndpointID": "endpoint-worker",
              "MacAddress": "02:42:ac:1c:00:03",
              "IPv4Address": "172.28.0.3/16",
              "IPv6Address": "fd00::3/64"
            },
            "container-api": {
              "Name": "/api",
              "EndpointID": "endpoint-api",
              "IPv4Address": "172.28.0.2/16",
              "Aliases": ["project-api", "api"]
            }
          }
        }
        """

        let wire = try JSONDecoder().decode(Wire.Network.self, from: Data(payload.utf8))
        let inspection = NetworkInspection(wire)

        XCTAssertEqual(inspection.configFrom, "template-network")
        XCTAssertEqual(inspection.ipamDriver, "default")
        XCTAssertEqual(inspection.ipamConfigurations.count, 1)
        XCTAssertEqual(inspection.ipamConfigurations[0].subnet, "172.28.0.0/16")
        XCTAssertEqual(
            inspection.ipamConfigurations[0].auxiliaryAddresses.map(\.key),
            ["database", "router"])
        XCTAssertEqual(inspection.options.map(\.key), [
            "com.docker.network.bridge.mtu", "com.docker.network.bridge.name",
        ])
        XCTAssertEqual(inspection.labels.map(\.key), [
            "com.docker.compose.network", "com.docker.compose.project",
        ])

        // The endpoint map is keyed by opaque ID. The inspector must present its
        // human names in a stable order and keep addresses/aliases associated with
        // their exact member rather than flattening them into generic network facts.
        XCTAssertEqual(inspection.members.map(\.name), ["api", "worker"])
        XCTAssertEqual(inspection.members[0].id, "container-api")
        XCTAssertEqual(inspection.members[0].ipv4Address, "172.28.0.2/16")
        XCTAssertEqual(inspection.members[0].aliases, ["api", "project-api"])
        XCTAssertEqual(inspection.members[1].macAddress, "02:42:ac:1c:00:03")
        XCTAssertEqual(inspection.members[1].ipv6Address, "fd00::3/64")
    }
}

private final class StubImageUsageDockerClient: DockerClient, @unchecked Sendable {

    private let lock = NSLock()
    private var stubbedImages: [ImageSummary]
    private var stubbedContainers: [ContainerSummary]
    private var containersError: Error?

    init(images: [ImageSummary], containers: [ContainerSummary]) {
        self.stubbedImages = images
        self.stubbedContainers = containers
        super.init(socketPath: "/dev/null/test-image-usage.sock")
    }

    func setState(
        images: [ImageSummary],
        containers: [ContainerSummary],
        containersError: Error? = nil
    ) {
        lock.lock()
        stubbedImages = images
        stubbedContainers = containers
        self.containersError = containersError
        lock.unlock()
    }

    override func listContainers(all: Bool = true) async throws -> [ContainerSummary] {
        lock.lock()
        let error = containersError
        let containers = stubbedContainers
        lock.unlock()
        if let error { throw error }
        return all ? containers : containers.filter(\.isRunning)
    }

    override func listImages() async throws -> [ImageSummary] {
        lock.lock()
        let images = stubbedImages
        lock.unlock()
        return images
    }

    override func listVolumes() async throws -> [VolumeSummary] { [] }
    override func listNetworks() async throws -> [NetworkSummary] { [] }
    override func inspectContainer(id: String) async throws -> String { "{}" }
    override func removeContainer(id: String) async throws {}
    override func events() -> AsyncThrowingStream<DockerEvent, Error> { AsyncThrowingStream { _ in } }
}
