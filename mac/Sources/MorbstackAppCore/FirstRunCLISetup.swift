// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").
//
// First-run Morbstack setup.
//
// This file deliberately owns the presentation and nothing else.  The exact plan and
// every file-system mutation belong to `MorbCliInstallation` and
// `MorbBackgroundService`, which are also the sources of truth for `morb install-cli`
// and `morb service`. Keeping the app as a thin, explicit-consent client of those
// transactions means the graphical and terminal paths cannot quietly diverge.

import Foundation
import MorbMigrate
import MorbstackKit
import Observation
import SwiftUI

/// The engine is a one-time action in the reviewed setup transaction, not a durable
/// preference. A Picker makes the mutually exclusive choices visible before the sheet's
/// confirmation button is pressed; it is intentionally not the Login Item Toggle.
enum FirstRunEngineVerificationChoice: String, CaseIterable, Identifiable {
    case startAndVerify
    case configureOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .startAndVerify:
            return "Start Morbstack, then check Docker"
        case .configureOnly:
            return "Set up without starting Morbstack"
        }
    }

    var detail: String {
        switch self {
        case .startAndVerify:
            return "Starts Morbstack after setup and waits for Docker to respond."
        case .configureOnly:
            return "Leaves Morbstack stopped until you start it from the app."
        }
    }

    var confirmationTitle: String {
        switch self {
        case .startAndVerify: return "Set Up and Start"
        case .configureOnly: return "Set Up Morbstack"
        }
    }
}

// MARK: - Migration offer (pure, testable without a probe)

/// The presentation logic for the first-run sheet's "switching from another Docker
/// runtime" offer, kept separate from ``FirstRunCLISetupModel`` so it is testable
/// against literal name lists rather than a real install/socket probe.
enum FirstRunMigrationOffer {

    /// Whether anything was actually found. Never true for an empty list — the sheet
    /// says nothing rather than showing a migration offer with no detected source
    /// (§1.8).
    static func offers(_ sourceNames: [String]) -> Bool { !sourceNames.isEmpty }

    /// States the one fact this offer depends on, once: "Docker Desktop is on this
    /// Mac.", "Docker Desktop and Colima are on this Mac.", or the Oxford-comma join
    /// of all three. Returns an empty string for an empty list rather than guessing
    /// at a grammatical fallback nobody should see — callers must check ``offers(_:)``
    /// first.
    static func detectionSentence(for sourceNames: [String]) -> String {
        let names: String
        switch sourceNames.count {
        case 0:
            return ""
        case 1:
            return "\(sourceNames[0]) is on this Mac."
        case 2:
            names = "\(sourceNames[0]) and \(sourceNames[1])"
        default:
            let allButLast = sourceNames.dropLast().joined(separator: ", ")
            names = "\(allButLast), and \(sourceNames[sourceNames.count - 1])"
        }
        return "\(names) are on this Mac."
    }
}

// MARK: - Model

/// The state behind the first-run setup sheet.
///
/// `MorbCliInstallation.plan()` is read-only and is always calculated before the sheet
/// is presented.  The one mutation happens only in ``install()``, after the person has
/// pressed the clearly labelled confirmation button.  In particular, this model never
/// passes `makeDefault: true`: an existing Docker client or named context keeps its
/// priority unless the person uses the explicit terminal option designed for that.
@MainActor
@Observable
final class FirstRunCLISetupModel {

    private(set) var plan: MorbCliInstallation.Plan?
    private(set) var result: MorbCliInstallation.InstallResult?
    private(set) var backgroundServiceStatus: MorbBackgroundService.Status?
    private(set) var verification: MorbSetupVerification.Report?
    private(set) var errorMessage: String?
    private(set) var engineRepairMessage: String?
    private(set) var progressDescription: String?
    private(set) var isLoading = false
    private(set) var isInstalling = false
    private(set) var hasCompletedSetup = false

    /// Other Docker runtimes found installed on this Mac, in the fixed order this
    /// module always probes them. Read-only — the same detection `morb migrate detect`
    /// and the Migration route already run, not a second implementation of it. Empty
    /// unless something was actually found; the sheet says nothing when this is empty
    /// rather than showing a migration offer with no destination (§1.8).
    private(set) var migrationSourceNames: [String] = []

    /// The only route to `MorbBackgroundService.enable()`. This starts false so a
    /// durable per-user service is an affirmative choice made from the review sheet.
    var enableBackgroundService = false

    /// This explicit one-time choice is separate from the durable Background Service
    /// preference in Settings.
    /// Host setup is the safe default: someone must choose the one-time engine start
    /// separately. The sheet names either operation in both the Picker and its
    /// confirmation button before it runs.
    var engineVerificationChoice: FirstRunEngineVerificationChoice = .configureOnly

    private let daemon: DaemonClient
    private var hasPrepared = false
    private var engineStartWasConfirmed = false

    init(daemon: DaemonClient = DaemonClient()) {
        self.daemon = daemon
    }

    /// Whether the app should offer first-run setup for the current machine state.
    ///
    /// An incomplete development bundle is not a CLI consent opportunity: the model
    /// leaves that plan alone rather than presenting a button that can never succeed.
    /// The separately available background-service preference belongs in Settings.
    /// It must not turn an otherwise configured installation into a first-run block.
    var requiresConsent: Bool {
        guard plan != nil, !hasCompletedSetup else { return false }
        return needsCLISetup
    }

    /// There is a concrete CLI transaction to review and apply.
    var needsCLISetup: Bool {
        guard let plan, plan.hasCompleteToolchain, result == nil else { return false }

        let needsLinks = !plan.docker.alreadyCorrect
            || plan.plugins.contains(where: { !$0.alreadyCorrect })
        let needsPathRegistration: Bool
        switch plan.pathRegistration {
        case .addToProfile:
            needsPathRegistration = true
        case .alreadyReachable, .preservesExistingDocker, .profileAlreadyManaged,
             .skippedForHomeOverride, .unsupportedShell, .malformedExistingBlock,
             .unreadableProfile:
            needsPathRegistration = false
        }
        let needsContextRegistration: Bool
        switch plan.contextRegistration {
        case .willCreateAndUse, .willCreateWithoutChangingCurrent,
             .alreadyRegisteredWillUse, .conflictingRegistration:
            needsContextRegistration = true
        case .alreadyCurrent, .alreadyRegisteredWithoutChangingCurrent:
            needsContextRegistration = false
        }
        return needsLinks || needsPathRegistration || needsContextRegistration
            || plan.directSocket.canCreate
    }

    /// Registration is possible only from a complete bundled app and only when macOS
    /// says the per-user service is not currently registered. A pending Login Items
    /// approval is deliberately not re-registered here.
    var offersBackgroundService: Bool {
        switch backgroundServiceStatus?.registration {
        case .notRegistered, .notFound:
            return true
        case .unavailable, .enabled, .requiresApproval, .unknown, .none:
            return false
        }
    }

    /// Prevent a confirmation button that would intentionally make no changes when
    /// command-line setup is already complete and the optional service is unchecked.
    var canApplyReviewedSetup: Bool {
        needsCLISetup || (offersBackgroundService && enableBackgroundService)
    }

    /// Whether the sheet has anything true to say about switching from another Docker
    /// runtime. `migrationSourceNames` is only ever populated from an actual install
    /// probe, so this is never shown as a guess.
    var offersMigration: Bool { FirstRunMigrationOffer.offers(migrationSourceNames) }

    /// States the one fact this offer depends on, once. See
    /// ``FirstRunMigrationOffer/detectionSentence(for:)``. Callers must check
    /// `offersMigration` first; this returns an empty string otherwise rather than
    /// guessing at a grammatical fallback nobody should see.
    var migrationDetectionSentence: String {
        FirstRunMigrationOffer.detectionSentence(for: migrationSourceNames)
    }

    /// Whether dismissing the sheet should suppress only its automatic first-run
    /// presentation. Manual presentation from the app menu remains available.
    var shouldPersistFirstRunDeferral: Bool {
        !hasCompletedSetup && needsCLISetup
    }

    var confirmationTitle: String { engineVerificationChoice.confirmationTitle }

    var confirmationHelp: String {
        switch engineVerificationChoice {
        case .startAndVerify:
            return "Apply this reviewed setup, start Morbstack, and check Docker"
        case .configureOnly:
            return "Apply this reviewed setup without starting Morbstack"
        }
    }

    var needsEngineRepair: Bool { engineRepairMessage != nil && engineStartWasConfirmed }

    var transactionSummary: String {
        switch engineVerificationChoice {
        case .startAndVerify:
            return "Applies the reviewed host changes, starts only Morbstack, then runs a read-only Docker health check. It does not start containers, change another Docker runtime, or access credentials."
        case .configureOnly:
            return "Applies the reviewed host changes only. Morbstack stays stopped. It does not start containers, change another Docker runtime, or access credentials."
        }
    }

    /// Reads the current state without writing to disk.  A detached task keeps profile
    /// and Docker-config inspection out of the main-actor rendering path.
    func prepare() async {
        guard !hasPrepared, !isLoading else { return }
        isLoading = true
        let planned = await Task.detached(priority: .userInitiated) {
            MorbCliInstallation.plan()
        }.value
        plan = planned
        // `status()` only inspects Service Management and the control-socket path. It
        // never registers, launches, or connects to the background service.
        backgroundServiceStatus = MorbBackgroundService.status()
        // The same read-only install/socket probes `morb migrate detect` and the
        // Migration route already run — not a second detector. "Installed" (not
        // "running") is the bar: someone who quit Docker Desktop before switching
        // still has images and volumes worth offering to bring over, and the
        // Migration route itself already shows a not-running source honestly.
        migrationSourceNames = await Task.detached(priority: .userInitiated) {
            [RuntimeDetect.detectDockerDesktop(), RuntimeDetect.detectColima(), RuntimeDetect.detectOrbStack()]
                .filter(\.installed)
                .map(\.name)
        }.value
        hasPrepared = true
        isLoading = false
    }

    /// Applies the reviewed, conservative selections. No `--make-default` equivalent
    /// is exposed here: when another Docker client is first on PATH it stays first, and
    /// a named Docker context stays current. Background-service registration occurs
    /// only after the person has selected its clearly described toggle and confirms.
    func install() async {
        guard let reviewedPlan = plan, !isInstalling, canApplyReviewedSetup else { return }

        let startEngine = engineVerificationChoice == .startAndVerify
        isInstalling = true
        errorMessage = nil
        engineRepairMessage = nil
        verification = nil
        progressDescription = "Applying the selected setup"
        engineStartWasConfirmed = startEngine
        defer {
            progressDescription = nil
            isInstalling = false
        }

        do {
            if needsCLISetup {
                progressDescription = "Installing the selected command-line tools"
                result = try await Task.detached(priority: .userInitiated) {
                    try MorbCliInstallation.install(reviewedPlan: reviewedPlan)
                }.value
            }
            if offersBackgroundService && enableBackgroundService {
                // ServiceManagement owns the user-visible Login Items state. This is
                // intentionally on the explicit setup path, never in `prepare()`.
                progressDescription = "Registering the selected Login Item"
                backgroundServiceStatus = try MorbBackgroundService.enable()
                // `register()` authorizes launchd but returns before an agent has
                // necessarily bound its control socket. Wait off the main actor so
                // the review sheet can give a truthful no-window handoff without
                // freezing its native progress UI. This is observation only: it
                // neither starts the daemon nor boots the VM.
                progressDescription = "Checking the selected Login Item"
                backgroundServiceStatus = await Task.detached(priority: .userInitiated) {
                    MorbBackgroundService.waitForControlSocket()
                }.value
            }

            if startEngine {
                await startAndVerifyEngine()
            } else {
                await verifySelectedSetup()
            }
            hasCompletedSetup = true
        } catch {
            errorMessage = (error as? MorbError)?.description ?? error.localizedDescription
        }
    }

    /// Repeats only the explicitly consented engine-start and health-verification phase.
    /// The CLI links, Docker context, profile, direct socket, Login Item selection, and
    /// every other runtime remain untouched while a person repairs a failed first boot.
    func repairEngineHealth() async {
        guard needsEngineRepair, !isInstalling else { return }
        isInstalling = true
        engineRepairMessage = nil
        progressDescription = "Retrying Morbstack’s engine health check"
        defer {
            progressDescription = nil
            isInstalling = false
        }
        await startAndVerifyEngine()
    }

    func retry() async {
        result = nil
        errorMessage = nil
        backgroundServiceStatus = nil
        verification = nil
        hasCompletedSetup = false
        engineRepairMessage = nil
        progressDescription = nil
        hasPrepared = false
        engineStartWasConfirmed = false
        await prepare()
    }

    /// Starts only Morbstack's own daemon/VM after the confirmation action has made
    /// that authority explicit. The subsequent verifier remains observational: it
    /// performs its guarded daemon status read and Docker `GET /_ping` only.
    private func startAndVerifyEngine() async {
        progressDescription = "Starting Morbstack and waiting for Docker"
        do {
            try await daemon.start()
        } catch {
            await verifySelectedSetup()
            engineRepairMessage = "Morbstack could not start: \((error as? MorbError)?.description ?? error.localizedDescription). The selected host setup remains in place; try the engine health check again when you are ready."
            return
        }

        let becameReady = await waitForDockerReady()
        await verifySelectedSetup()
        guard let verification, dockerHealthPassed(verification) else {
            if becameReady {
                engineRepairMessage = "Morbstack started, but Docker did not pass its post-start health check. The selected host setup remains in place; try the engine health check again."
            } else {
                engineRepairMessage = "Docker did not become ready within one minute. The selected host setup remains in place; try the engine health check again."
            }
            return
        }
    }

    /// `DaemonClient.start()` returns when the VM launch has completed, which can be
    /// before dockerd has completed its guest handshake. Polling `status()` here is
    /// read-only and bounded; it never creates a daemon or a VM on its own.
    private func waitForDockerReady(timeout: TimeInterval = 60) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard !Task.isCancelled else { return false }
            if (await daemon.status()).state == "running" { return true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return false
    }

    private func verifySelectedSetup() async {
        progressDescription = "Verifying the selected setup"
        let serviceVerification: MorbSetupVerification.BackgroundService
        if enableBackgroundService, backgroundServiceStatus != nil {
            // Re-read liveness at the point the setup transaction finishes. In the
            // start-and-verify path `DaemonClient` may have won the launch race; in
            // setup-only mode this distinguishes a registered Login Item from a host
            // service that still has not become available to a later Docker client.
            let currentServiceStatus = await Task.detached(priority: .userInitiated) {
                MorbBackgroundService.status(checkControlSocket: true)
            }.value
            self.backgroundServiceStatus = currentServiceStatus
            serviceVerification = .status(currentServiceStatus)
        } else {
            serviceVerification = .notRequested
        }
        let completedInstallation = result
        // The verifier is intentionally observational: it does not follow any daemon
        // auto-start path and probes Docker only after the daemon reports an already
        // running, Docker-ready engine. Keep its bounded socket I/O off the main actor.
        verification = await Task.detached(priority: .userInitiated) {
            MorbSetupVerification.verify(
                installation: completedInstallation,
                backgroundService: serviceVerification)
        }.value
    }

    private func dockerHealthPassed(_ report: MorbSetupVerification.Report) -> Bool {
        report.runtime.contains { check in
            check.name == "Docker engine" && check.status == .pass
        }
    }
}

// MARK: - Sheet

/// Native first-run consent for Morbstack's bundled Docker CLI.
///
/// This is intentionally a normal macOS sheet containing a `Form`, not an overlay or
/// dashboard.  The system owns the sheet's glass and transition; the plan remains a
/// dense, legible content surface beneath it.
struct FirstRunCLISetupSheet: View {

    @Bindable var model: FirstRunCLISetupModel
    @Binding var isPresented: Bool
    let deferFirstRunSetup: () -> Void
    let openMigration: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if model.isLoading || model.plan == nil {
                    ProgressView("Checking Docker command-line setup…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage = model.errorMessage {
                    failureView(errorMessage)
                } else if model.hasCompletedSetup {
                    completionView()
                } else if let plan = model.plan {
                    planForm(plan)
                }
            }
            .navigationTitle("Set Up Morbstack")
            .toolbar { toolbar }
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 460, idealHeight: 540)
        .task {
            await model.prepare()
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(model.hasCompletedSetup ? "Done" : "Not Now") {
                if !model.hasCompletedSetup {
                    deferFirstRunSetup()
                }
                isPresented = false
            }
            .disabled(model.isInstalling)
        }

        if model.errorMessage != nil || model.result?.contextError != nil {
            ToolbarItem(placement: .confirmationAction) {
                Button("Review Setup Again") {
                    Task { await model.retry() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.isInstalling)
            }
        } else if model.needsEngineRepair {
            ToolbarItem(placement: .confirmationAction) {
                Button("Try Engine Health Check Again") {
                    Task { await model.repairEngineHealth() }
                }
                .help("Retry only the previously authorized Morbstack start and Docker health check")
                .keyboardShortcut(.defaultAction)
                .disabled(model.isInstalling)
            }
        } else if model.plan != nil, !model.hasCompletedSetup {
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    Task { await model.install() }
                } label: {
                    if model.isInstalling {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(model.confirmationTitle)
                    }
                }
                .accessibilityLabel(model.confirmationTitle)
                .help(model.confirmationHelp)
                .keyboardShortcut(.defaultAction)
                .disabled(model.isInstalling || !model.canApplyReviewedSetup)
            }
        }
    }

    private func planForm(_ plan: MorbCliInstallation.Plan) -> some View {
        Form {
            Section {
                Text(
                    "Set up Morbstack’s bundled Docker, Compose, and Buildx tools for new Terminal sessions. Review the changes below before continuing."
                )
                .fixedSize(horizontal: false, vertical: true)
            }

            if model.offersMigration {
                migrationOfferSection
            }

            Section("Command-Line Tools") {
                linkRow(plan.docker)
                ForEach(plan.plugins, id: \.name) { item in
                    linkRow(item)
                }
            }

            Section("Shell and Docker Access") {
                planLine(title: "PATH", detail: plan.pathRegistration.firstRunDescription)
                planLine(title: "Context", detail: plan.contextRegistration.firstRunDescription)
                planLine(title: "Direct socket", detail: plan.directSocket.firstRunDescription)
            }

            backgroundServiceSection
            engineVerificationSection

            Section {
                Label(
                    model.transactionSummary,
                    systemImage: "checkmark.shield"
                )
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                if case .preservesExistingDocker = plan.pathRegistration {
                    Label(
                        "Your existing Docker client remains first on PATH.",
                        systemImage: "arrow.right.circle"
                    )
                    .foregroundStyle(.secondary)
                }
            } header: {
                Text("Review")
            } footer: {
                Text(
                    "This sheet never changes a named Docker context you already selected. You can inspect or remove this setup later with morb uninstall-cli."
                )
            }

            if model.isInstalling {
                Section("Setting Up") {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(model.progressDescription ?? "Applying the selected setup")
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .disabled(model.isInstalling)
    }

    private func linkRow(_ item: MorbCliInstallation.LinkItem) -> some View {
        LabeledContent(item.name) {
            VStack(alignment: .trailing, spacing: 2) {
                Text(item.source ?? "Bundled client unavailable")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
                Image(systemName: "arrow.down")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    // Decorative: the source and destination lines above and below
                    // already carry the relationship for VoiceOver.
                    .accessibilityHidden(true)
                Text(item.destination)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
                if item.willReplace {
                    Label("Replaces the existing file or link", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if item.alreadyCorrect {
                    Label("Already linked", systemImage: "checkmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func planLine(title: String, detail: String) -> some View {
        LabeledContent(title) {
            Text(detail)
                .font(.callout)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Only ever shown when `model.offersMigration` is true — an actual install probe
    /// found something, not a standing invitation. Deep-links to the existing
    /// Migration route (`MigrationRootView`) rather than duplicating any of its
    /// detection, review, or transfer logic here.
    private var migrationOfferSection: some View {
        Section("Switching From Another Runtime") {
            Text(
                "\(model.migrationDetectionSentence) Morbstack can review its images and volumes before you switch — nothing transfers until you review and confirm it on the Migration screen."
            )
            .fixedSize(horizontal: false, vertical: true)

            Button("Review Migration…") {
                if !model.hasCompletedSetup {
                    deferFirstRunSetup()
                }
                isPresented = false
                openMigration()
            }
            .accessibilityIdentifier("app.firstRunSetup.reviewMigration")
        }
    }

    @ViewBuilder
    private var backgroundServiceSection: some View {
        if model.offersBackgroundService {
            Section("Optional Background Service") {
                Toggle("Start Morbstack’s lightweight host service at login", isOn: $model.enableBackgroundService)

                Text(
                    "Registers a per-user service in Login Items. macOS may run it now and after sign-in; it never starts the VM or containers, and does not change Docker data, images, volumes, or credentials."
                )
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                Text(
                    "Turn it off later in System Settings > Login Items or with morb service disable."
                )
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        } else if let status = model.backgroundServiceStatus,
                  status.registration != .unavailable {
            Section("Background Service") {
                LabeledContent("Status") {
                    Text(status.registration.firstRunDescription)
                }
                Text(status.diagnostic)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if status.registration == .requiresApproval {
                    Button("Open Login Items…") {
                        MorbBackgroundService.openLoginItemsSettings()
                    }
                }
            }
        }
    }

    private var engineVerificationSection: some View {
        Section("After Setup") {
            Picker("What happens next", selection: $model.engineVerificationChoice) {
                ForEach(FirstRunEngineVerificationChoice.allCases) { choice in
                    Text(choice.title)
                        .tag(choice)
                }
            }
            .pickerStyle(.radioGroup)

            Text(model.engineVerificationChoice.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func completionView() -> some View {
        Form {
            Section {
                if let result = model.result {
                    Label(
                        result.contextError == nil
                            ? "Command-Line Setup Complete"
                            : "Command-Line Tools Installed",
                        systemImage: "checkmark.circle"
                    )
                    Text(result.completionDescription)
                        .fixedSize(horizontal: false, vertical: true)

                    if let contextError = result.contextError {
                        Label(contextError, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("The CLI links were installed. Fix the Docker configuration issue, then try setup again.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Label("Command-Line Setup Complete", systemImage: "checkmark.circle")
                    Text("The command-line configuration was already ready.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Setup Complete")
            }
            if let status = model.backgroundServiceStatus {
                Section("Background Service") {
                    LabeledContent("Status") {
                        Text(status.registration.firstRunDescription)
                    }
                    Text(status.diagnostic)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if status.registration == .requiresApproval {
                        Button("Open Login Items…") {
                            MorbBackgroundService.openLoginItemsSettings()
                        }
                    }
                }
            }
            if let verification = model.verification {
                verificationSection(
                    title: "Host Setup",
                    checks: verification.integrations)
                verificationSection(
                    title: "Docker",
                    checks: verification.runtime)
            }
            if let engineRepairMessage = model.engineRepairMessage {
                Section("Engine Verification Needs Attention") {
                    Label("Docker Health Check Didn’t Pass", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text(engineRepairMessage)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(
                        "Try Engine Health Check Again repeats only the Morbstack start and read-only Docker health check you approved. It leaves your host setup and Login Item choice unchanged."
                    )
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            if model.needsEngineRepair || model.result == nil {
                Section("Next Step") {
                    if model.needsEngineRepair {
                        Text("Retry Morbstack’s engine health check when you are ready.")
                    } else {
                        Text("Start the engine from the Morbstack menu when you are ready.")
                    }
                }
            }
        }
    }

    private func verificationSection(
        title: String,
        checks: [MorbSetupVerification.Check]
    ) -> some View {
        Section(title) {
            ForEach(checks) { check in
                LabeledContent(check.name) {
                    Label(check.status.firstRunTitle, systemImage: check.status.symbol)
                }
                Text(check.detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func failureView(_ message: String) -> some View {
        Form {
            Section {
                Label("Could Not Finish Setup", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text(message)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Setup Needs Attention")
            } footer: {
                Text("Review the current setup before applying it again. Any completed command-line changes remain in place.")
            }
        }
    }
}

// MARK: - Plan rendering

private extension MorbCliInstallation.PathRegistration {

    var firstRunDescription: String {
        switch self {
        case .alreadyReachable:
            return "Morbstack’s command-line tools are already on PATH. No shell profile changes."
        case .preservesExistingDocker(let existing):
            return "Leaves \(existing) ahead of Morbstack on PATH."
        case .addToProfile(let profile):
            return "Adds one reversible Morbstack PATH block to \(profile)."
        case .profileAlreadyManaged(let profile):
            return "The managed Morbstack block in \(profile) is already correct."
        case .skippedForHomeOverride:
            return "Not persisted because MORBSTACK_HOME is overridden."
        case .unsupportedShell:
            return "Not changed because this shell cannot be configured safely."
        case .malformedExistingBlock(let profile):
            return "Not changed: \(profile) contains a hand-edited Morbstack block."
        case .unreadableProfile:
            return "Not changed. " + (guidance ?? "")
        }
    }
}

private extension MorbCliInstallation.ContextRegistration {

    var firstRunDescription: String {
        switch self {
        case .willCreateAndUse:
            return "Creates the morbstack context and makes it current because Docker uses its default context."
        case .willCreateWithoutChangingCurrent(let current):
            return "Registers morbstack and leaves the named context \(current) current."
        case .alreadyCurrent:
            return "The morbstack context is already registered and current."
        case .alreadyRegisteredWillUse:
            return "Morbstack is registered; makes it current because Docker uses its default context."
        case .alreadyRegisteredWithoutChangingCurrent(let current):
            return "Morbstack is registered; the named context \(current) stays current."
        case .conflictingRegistration(let endpoint):
            return "Leaves the existing morbstack context for \(endpoint) unchanged. Rename or remove it before registering Morbstack."
        }
    }
}

private extension MorbDockerContext.DirectSocketStatus {

    var firstRunDescription: String {
        switch state {
        case .missing:
            return "Creates \(path) → \(expectedDestination) for tools that use Docker’s conventional per-user socket."
        case .correct:
            return "\(path) already points to Morbstack."
        case .pointsElsewhere(let destination):
            return "Leaves the existing link to \(destination) unchanged."
        case .occupied(let kind):
            return "Leaves the existing \(kind) at \(path) unchanged."
        case .unavailable(let reason):
            return "Not changed: \(reason)."
        }
    }
}

private extension MorbCliInstallation.InstallResult {

    var completionDescription: String {
        var lines = ["Open a new Terminal, then run docker version, docker compose version, and docker buildx version."]
        if contextBecameCurrent {
            lines.append("Docker’s current context is now morbstack.")
        } else if contextCreated {
            lines.append("The morbstack Docker context was registered without changing your selected context.")
        }
        switch directSocket.state {
        case .correct:
            lines.append("Docker’s conventional per-user socket now points to Morbstack.")
        case .pointsElsewhere, .occupied, .unavailable, .missing:
            lines.append("An existing Docker discovery path was left unchanged.")
        }
        return lines.joined(separator: " ")
    }
}

private extension MorbBackgroundService.Registration {

    var firstRunDescription: String {
        switch self {
        case .unavailable:
            return "Unavailable from this app bundle"
        case .notRegistered, .notFound:
            return "Not enabled"
        case .enabled:
            return "Enabled at login"
        case .requiresApproval:
            return "Needs approval in Login Items"
        case .unknown:
            return "Needs review in Login Items"
        }
    }
}

private extension MorbSetupVerification.Status {

    var firstRunTitle: String {
        switch self {
        case .pass:
            return "Verified"
        case .info:
            return "Not changed"
        case .warning:
            return "Needs attention"
        case .failure:
            return "Not verified"
        }
    }

    var symbol: String {
        switch self {
        case .pass:
            return "checkmark"
        case .info:
            return "info.circle"
        case .warning:
            return "exclamationmark.triangle"
        case .failure:
            return "xmark.octagon"
        }
    }
}
