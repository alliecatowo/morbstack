// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").

import Darwin
import Foundation
@testable import MorbFeatures
import XCTest

/// One-response Engine API fixture over a private Unix socket. The test never runs a
/// container or connects to the remote address carried in the mocked volume options.
private final class MockVolumeEngine: @unchecked Sendable {
    let socketPath: String
    private let listener: Int32
    private let response: Data
    private let lock = NSLock()
    private var received: [String] = []

    var requests: [String] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    init(responseBody: Data) throws {
        socketPath = "/tmp/morb-volume-export-\(UUID().uuidString).sock"
        response = Data(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(responseBody.count)\r\nConnection: close\r\n\r\n".utf8
        ) + responseBody

        listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let copied = withUnsafeMutablePointer(to: &address.sun_path.0) { destination in
            socketPath.withCString { source in Darwin.strlcpy(destination, source, capacity) }
        }
        guard copied < capacity else {
            Darwin.close(listener)
            throw POSIXError(.init(rawValue: ENAMETOOLONG) ?? .ENAMETOOLONG)
        }
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(listener, 1) == 0 else {
            let error = errno
            Darwin.close(listener)
            throw POSIXError(.init(rawValue: error) ?? .EIO)
        }
        DispatchQueue.global().async { [self] in serveOneRequest() }
    }

    deinit {
        Darwin.close(listener)
        Darwin.unlink(socketPath)
    }

    private func serveOneRequest() {
        let client = Darwin.accept(listener, nil, nil)
        guard client >= 0 else { return }
        defer { Darwin.close(client) }

        var request = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        let terminator = Data("\r\n\r\n".utf8)
        while request.range(of: terminator) == nil {
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.recv(client, raw.baseAddress, raw.count, 0)
            }
            guard count > 0 else { return }
            request.append(contentsOf: buffer[..<count])
        }
        let line = String(decoding: request.prefix { $0 != 13 }, as: UTF8.self)
        lock.lock()
        received.append(line)
        lock.unlock()

        response.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let count = Darwin.send(client, base.advanced(by: offset), raw.count - offset, 0)
                guard count > 0 else { return }
                offset += count
            }
        }
    }
}

final class VolumeArchiveExportTests: XCTestCase {
    func testAcceptsDefaultLocalOptions() throws {
        let volumes: [[String: Any]] = [
            ["Driver": "local"],
            ["Driver": "local", "Options": NSNull()],
            ["Driver": "local", "Options": [String: String]()],
        ]
        for volume in volumes {
            XCTAssertEqual(try VolumeArchiveExporter.requireExportableVolume(volume), "local")
        }
    }

    func testRefusesMalformedOptionsAndOtherDrivers() {
        for options in ["invalid", ["o": "bind"], ["type": "cifs"]] as [Any] {
            XCTAssertThrowsError(try VolumeArchiveExporter.requireExportableVolume(
                ["Driver": "local", "Options": options]
            )) { error in
                XCTAssertEqual(error as? VolumeArchiveExportError, .unsupportedVolumeOptions)
            }
        }
        XCTAssertThrowsError(try VolumeArchiveExporter.requireExportableVolume(["Driver": "other"]))
    }

    func testRejectsNetworkBackedLocalVolumeBeforeListingImagesOrCreatingHelper() throws {
        let metadata = Data(
            #"{"Driver":"local","Name":"remote-volume","Options":{"type":"nfs","o":"addr=203.0.113.7,rw","device":":/exports/data"}}"#.utf8
        )
        let engine = try MockVolumeEngine(responseBody: metadata)
        let outputDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("morb-volume-export-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: outputDirectory) }
        let output = outputDirectory.appendingPathComponent("volume.tar")

        XCTAssertThrowsError(
            try VolumeArchiveExporter.export(
                volumeName: "remote-volume",
                to: output,
                replaceExisting: false,
                engine: EngineClient(socketPath: engine.socketPath),
                timeout: 2)
        ) { error in
            XCTAssertEqual(error as? VolumeArchiveExportError, .unsupportedVolumeOptions)
        }

        XCTAssertEqual(engine.requests, ["GET /v1.43/volumes/remote-volume HTTP/1.1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outputDirectory.path), [])
    }
}
