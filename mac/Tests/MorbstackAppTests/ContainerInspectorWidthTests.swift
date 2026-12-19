// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").
//
// Offscreen layout regression for #35: no control in the container inspector may be
// wider than the column that hosts it. This checks AppKit view frames only; it makes no
// claim about window chrome, which still needs a real window.

import AppKit
import SwiftUI
import XCTest

@testable import MorbstackAppCore

@MainActor
final class ContainerInspectorWidthTests: XCTestCase {

    func testOverviewControlsStayInsideNarrowAndIdealWidths() {
        _ = NSApplication.shared
        var container = ShotFixtures.container("shopfront-api-1")
        container.ports = [
            PortMapping(hostIP: "127.0.0.1", hostPort: 8080, containerPort: 80, proto: "tcp")
        ]
        let model = AppModel(
            client: ShotDockerClient(logLines: []),
            daemon: ShotDaemonClient(reporting: ShotFixtures.engineRunning))

        for width: CGFloat in [270, 340, 400] {
            let host = NSHostingView(
                rootView: ContainerDetailView(
                    container: container,
                    model: model,
                    hub: TrackBStatsHub(),
                    preloadedInspectJSON: ShotFixtures.inspectJSON(for: container)
                )
                .frame(width: width, height: 1900))
            let window = NSWindow(
                contentRect: NSRect(x: -5000, y: -5000, width: width, height: 1900),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = host
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            host.layoutSubtreeIfNeeded()

            var segmentedControls = 0
            func check(_ view: NSView) {
                let frame = view.convert(view.bounds, to: host)
                XCTAssertGreaterThanOrEqual(
                    frame.minX, -0.5, "\(type(of: view)) is cut off at width \(width)")
                XCTAssertLessThanOrEqual(
                    frame.maxX, width + 0.5, "\(type(of: view)) is cut off at width \(width)")
                if view is NSSegmentedControl { segmentedControls += 1 }
                view.subviews.forEach(check)
            }
            check(host)
            XCTAssertEqual(segmentedControls, 1, "tab picker missing at width \(width)")
            if let out = ProcessInfo.processInfo.environment["PROBE_OUT"] {
                let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(out)/n\(Int(width)).png"))
            }
            window.close()
        }
    }
}
