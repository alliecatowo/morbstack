// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0.

import Foundation
import MorbFeatures
import SwiftUI

/// State for one selected-volume browse session. Request identity prevents a slower
/// directory response from replacing the result of a later navigation or selection.
struct VolumeContentBrowserOperation: Identifiable {
    let id = UUID()
    let volumeName: String
    var path = "/"
    var activeRequestID: UUID?
    var listing: VolumeContentListing?
    var errorMessage: String?

    func accepts(requestID: UUID, selectedVolumeName: String?) -> Bool {
        activeRequestID == requestID && selectedVolumeName == volumeName
    }
}

struct VolumeContentBrowserSheet: View {
    let operation: VolumeContentBrowserOperation
    let openDirectory: (String) -> Void
    let close: () -> Void

    private var parentPath: String? {
        guard operation.path != "/" else { return nil }
        let parent = (operation.path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                Form {
                    Section("Volume") {
                        LabeledContent("Docker Name") {
                            Text(operation.volumeName)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(2)
                                .truncationMode(.middle)
                        }
                        LabeledContent("Path") {
                            Text(operation.path)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(2)
                                .truncationMode(.middle)
                        }
                    }
                }
                .formStyle(.automatic)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                if let listing = operation.listing {
                    if listing.entries.isEmpty {
                        ContentUnavailableView(
                            "Empty Directory",
                            systemImage: "folder",
                            description: Text("This directory has no listed entries."))
                    } else {
                        List(listing.entries) { entry in
                            if entry.kind == .directory {
                                Button {
                                    guard let path = try? VolumeContentBrowser.childPath(
                                        of: operation.path, name: entry.name) else { return }
                                    openDirectory(path)
                                } label: {
                                    entryRow(entry)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Open directory \(entry.name)")
                                .accessibilityHint("Browse this directory read-only")
                                .accessibilityIdentifier("volumes.browser.directory.\(entry.name)")
                            } else {
                                entryRow(entry)
                            }
                        }
                        .accessibilityIdentifier("volumes.browser.entries")
                    }
                    if listing.isTruncated || listing.rejectedEntryCount > 0 {
                        Text(browserFootnote(for: listing))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                            .padding(.bottom, 8)
                    }
                } else if let errorMessage = operation.errorMessage {
                    ContentUnavailableView {
                        Label("Couldn’t Browse Volume", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("Retry") { openDirectory(operation.path) }
                    }
                } else {
                    ContentUnavailableView {
                        ProgressView("Reading directory…")
                    } description: {
                        Text("Contents are read from a temporary stopped helper mounted read-only.")
                    }
                }
            }
            .navigationTitle("Browse Volume")
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    if let parentPath {
                        Button("Up") { openDirectory(parentPath) }
                            .accessibilityIdentifier("volumes.browser.up")
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: close)
                        .accessibilityIdentifier("volumes.browser.done")
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text("Read-only · No files are changed and no image is pulled.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
            }
        }
        .frame(minWidth: 520, idealWidth: 680, minHeight: 420, idealHeight: 560)
    }

    private func entryRow(_ entry: VolumeContentEntry) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol(for: entry.kind))
                .foregroundStyle(.secondary)
            Text(entry.name)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if entry.kind == .directory {
                Image(systemName: "chevron.forward")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            } else {
                Text(entry.kind == .file ? Formatters.bytesString(entry.size) : kindLabel(entry.kind))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .help(entry.linkTarget.map { "Symbolic link to \($0)" } ?? kindLabel(entry.kind))
    }

    private func symbol(for kind: VolumeContentEntry.Kind) -> String {
        switch kind {
        case .directory: "folder"
        case .file: "doc"
        case .symlink: "arrowshape.turn.up.right"
        case .other: "questionmark.folder"
        }
    }

    private func kindLabel(_ kind: VolumeContentEntry.Kind) -> String {
        switch kind {
        case .directory: "Directory"
        case .file: "File"
        case .symlink: "Symbolic link"
        case .other: "Other"
        }
    }

    private func browserFootnote(for listing: VolumeContentListing) -> String {
        var notes: [String] = []
        if listing.isTruncated {
            notes.append("Listing limit reached. Open a subdirectory to see more.")
        }
        if listing.rejectedEntryCount > 0 {
            notes.append("\(listing.rejectedEntryCount) unsafe archive entr\(listing.rejectedEntryCount == 1 ? "y was" : "ies were") omitted.")
        }
        return notes.joined(separator: " ")
    }
}
