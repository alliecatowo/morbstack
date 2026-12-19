// Copyright 2026 The Morbstack Authors.
// Licensed under the Apache License, Version 2.0 (the "License").
//
// The consented first-run setup for the host Docker toolchain.
//
// A packaged Morbstack carries an upstream `docker` client plus the compose and buildx
// plugins under Contents/Resources/host-bin.  This module deliberately contains no UI
// and no prompt: callers show ``Plan`` first, obtain consent in their own surface, then
// call ``install(environment:makeDefault:)``.  That makes it usable from the app's
// eventual first-run sheet *and* from `morb install-cli`, while keeping the side effects
// small, auditable and reversible.

import Darwin
import Foundation

public enum MorbCliInstallation {

    // MARK: - Managed locations

    /// The unprivileged directory in which Morbstack exposes its `docker` client.
    ///
    /// `/usr/local/bin` needs administrator authority and may already belong to another
    /// Docker installation.  A per-user directory lets first run work without a helper
    /// tool or a password, and the exact one-line shell profile block below makes it
    /// visible to new Terminal sessions on a clean macOS installation.
    public static func binDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        root(environment: environment).appendingPathComponent("bin", isDirectory: true)
    }

    public static func dockerDestination(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        binDirectory(environment: environment).appendingPathComponent("docker", isDirectory: false)
    }

    /// The unique block this installer may add to the user's login profile.  It is both
    /// deliberately tiny and byte-stable so uninstallation can remove *only* what this
    /// installer owns instead of attempting to interpret arbitrary shell code.
    public static let profileBlock = """
    # >>> Morbstack CLI >>>
    export PATH="$HOME/.morbstack/bin:$PATH"
    # <<< Morbstack CLI <<<

    """

    private static let profileStart = "# >>> Morbstack CLI >>>"
    private static let profileEnd = "# <<< Morbstack CLI <<<"

    /// macOS's stock shell is zsh.  Bash remains supported for people who explicitly
    /// selected it; shells with their own configuration grammar are never guessed at.
    public static func loginProfile(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        let shell = URL(fileURLWithPath: environment["SHELL"] ?? "/bin/zsh").lastPathComponent
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch shell {
        case "zsh": return home.appendingPathComponent(".zprofile", isDirectory: false)
        case "bash": return home.appendingPathComponent(".bash_profile", isDirectory: false)
        default: return nil
        }
    }

    // MARK: - Planning

    public struct LinkItem: Equatable, Sendable {
        public let name: String
        public let source: String?
        public let destination: String
        public let alreadyPresent: Bool
        public let alreadyCorrect: Bool
        /// Only a positively identified older Morbstack link may be updated. A
        /// destination supplied by another Docker installation remains untouched.
        public let existingIsManaged: Bool
        public var willReplace: Bool {
            alreadyPresent && !alreadyCorrect && existingIsManaged
        }
        public var hasUnmanagedConflict: Bool {
            alreadyPresent && !alreadyCorrect && !existingIsManaged
        }
    }

    public enum PathRegistration: Equatable, Sendable {
        /// The runtime bin is already on this process's PATH, so no profile edit is
        /// necessary (and none is made).
        case alreadyReachable
        /// A different docker client resolves first.  We leave that choice alone unless
        /// the person explicitly opts into `--make-default`.
        case preservesExistingDocker(String)
        /// A supported shell profile will receive exactly ``profileBlock``.
        case addToProfile(String)
        /// The same complete managed block is already present.
        case profileAlreadyManaged(String)
        /// `MORBSTACK_HOME` is a developer/test isolation override.  Persisting that
        /// temporary path into a real profile would be surprising, so do not do it.
        case skippedForHomeOverride
        /// A shell we cannot safely configure (fish, custom shell, etc.).
        case unsupportedShell
        /// One marker is present but the managed block has been hand-edited; never try
        /// to repair or remove ambiguous user shell code automatically.
        case malformedExistingBlock(String)
        /// The profile exists but could not be read or is not UTF-8 text (or is a
        /// symlink whose target is missing).  Writing would risk replacing the user's
        /// shell code with only the PATH block, so the profile is left untouched.
        /// Carries only the path so ``Plan`` equality stays deterministic.
        case unreadableProfile(String)

        /// Actionable, user-facing guidance for states that leave the profile
        /// unchanged and need the person to act.  `nil` when nothing is required.
        public var guidance: String? {
            switch self {
            case .unreadableProfile(let profile):
                return "Morbstack could not read \(profile) as UTF-8 text, so it was left unchanged. "
                    + "Make sure it is a regular file (or a symlink to one) that you can read (for example `chmod u+r \(profile)`) "
                    + "and that it is saved as UTF-8, or add `export PATH=\"$HOME/.morbstack/bin:$PATH\"` to it yourself, "
                    + "then review setup again."
            case .malformedExistingBlock(let profile):
                return "Inspect the Morbstack marker lines in \(profile); restore or remove the whole block, then review setup again."
            default:
                return nil
            }
        }
    }

    public enum ContextRegistration: Equatable, Sendable {
        case willCreateAndUse
        case willCreateWithoutChangingCurrent(String)
        case alreadyCurrent
        /// Registered, but Docker is still on its `default` context (for example after
        /// an earlier switch failed). Applying the plan makes `morbstack` current.
        case alreadyRegisteredWillUse
        case alreadyRegisteredWithoutChangingCurrent(String)
        /// A context using Morbstack's reserved name already points at a different
        /// endpoint. Its provenance cannot be determined from Docker's meta.json, so
        /// setup must leave it alone and name the repair rather than overwriting it.
        case conflictingRegistration(String)
    }

    public struct Plan: Equatable, Sendable {
        public let docker: LinkItem
        public let plugins: [LinkItem]
        public let pathRegistration: PathRegistration
        public let contextRegistration: ContextRegistration
        /// The conventional per-user Docker socket location. The installer creates
        /// only a missing, user-owned link and preserves every existing path.
        public let directSocket: MorbDockerContext.DirectSocketStatus

        /// Every binary that the clean-machine contract requires is available from this
        /// app bundle or this checkout.  Callers must refuse to install a partial
        /// toolchain: having `docker` but not `docker buildx` recreates parity #13.
        public var hasCompleteToolchain: Bool {
            docker.source != nil && plugins.allSatisfy { $0.source != nil }
        }

        /// The bundle contains the complete toolchain *and* every target is either
        /// absent, already correct, or a recognisable Morbstack upgrade target.
        /// This stays distinct from ``hasCompleteToolchain`` so callers can tell a
        /// broken bundle from a deliberately preserved user installation.
        public var isInstallable: Bool {
            hasCompleteToolchain && !([docker] + plugins).contains(where: \.hasUnmanagedConflict)
        }
    }

    /// Computes the exact first-run work without writing any files.
    public static func plan(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        makeDefault: Bool = false
    ) -> Plan {
        let toolchain = MorbCliPlugins.sourceToolchain()
        let docker = linkItem(
            name: "docker",
            source: toolchain?.docker,
            destination: dockerDestination(environment: environment))
        let plugins = MorbCliPlugins.all.map { plugin in
            linkItem(
                name: plugin.binaryName,
                source: toolchain?.source(for: plugin),
                destination: MorbCliPlugins.cliPluginsDirectory(environment: environment)
                    .appendingPathComponent(plugin.binaryName, isDirectory: false))
        }

        let pathRegistration = pathRegistration(
            environment: environment, makeDefault: makeDefault)
        let directSocket = MorbDockerContext.directSocketStatus(environment: environment)
        let contextRegistration = contextRegistration(
            for: MorbDockerContext.status(environment: environment))

        return Plan(
            docker: docker,
            plugins: plugins,
            pathRegistration: pathRegistration,
            contextRegistration: contextRegistration,
            directSocket: directSocket)
    }

    /// What ``install(environment:makeDefault:reviewedPlan:)`` will do to the Docker
    /// context. It must agree with `MorbDockerContext.use(force: false)`, which
    /// switches away from `default` whether or not the context was already registered.
    static func contextRegistration(for context: MorbDockerContext.Status) -> ContextRegistration {
        if context.registered && context.matchesSocket {
            if context.isCurrent { return .alreadyCurrent }
            return context.wouldRefuseUse
                ? .alreadyRegisteredWithoutChangingCurrent(context.currentContext)
                : .alreadyRegisteredWillUse
        }
        if context.registered {
            return .conflictingRegistration(context.registeredHost ?? "an unrecognized endpoint")
        }
        return context.wouldRefuseUse
            ? .willCreateWithoutChangingCurrent(context.currentContext)
            : .willCreateAndUse
    }

    // MARK: - Installation

    public struct InstallResult: Equatable, Sendable {
        public let links: [String: LinkResult]
        public let pathRegistration: PathRegistration
        /// The verified post-install state of `~/.docker/run/docker.sock`. A non-ready
        /// state is never treated as an error when it belongs to another tool; it is
        /// reported so the caller can explain that Morbstack left it untouched.
        public let directSocket: MorbDockerContext.DirectSocketStatus
        public let contextCreated: Bool
        public let contextBecameCurrent: Bool
        /// Context setup has a useful partial-success state: links/profile were safely
        /// installed, but an invalid user-owned Docker config prevented switching the
        /// default.  Keep it explicit rather than hiding it behind a failed install.
        public let contextError: String?
    }

    public enum LinkResult: Equatable, Sendable {
        case linked
        case alreadyCorrect
    }

    /// Installs the entire host toolchain after the caller has shown the plan and
    /// obtained consent.  `makeDefault` changes profile precedence only; it never
    /// overrides another explicit Docker *context* (docs/compat.md's no-stomping rule).
    @discardableResult
    public static func install(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        makeDefault: Bool = false,
        reviewedPlan: Plan? = nil
    ) throws -> InstallResult {
        let installPlan = plan(environment: environment, makeDefault: makeDefault)
        if let reviewedPlan, reviewedPlan != installPlan {
            throw MorbError.config(
                "Docker CLI setup changed since it was reviewed; inspect the new plan and confirm it again")
        }
        guard installPlan.hasCompleteToolchain else {
            throw MorbError.notFound(
                "the bundled Docker CLI toolchain is incomplete; expected docker, docker-compose, and docker-buildx")
        }
        let conflicts = ([installPlan.docker] + installPlan.plugins)
            .filter(\.hasUnmanagedConflict)
            .map(\.destination)
        guard conflicts.isEmpty else {
            throw MorbError.config(
                "refusing to replace an existing non-Morbstack Docker tool link at "
                    + conflicts.joined(separator: ", ")
                    + "; move or remove it yourself, then review setup again")
        }

        var results: [String: LinkResult] = [:]
        guard let toolchain = MorbCliPlugins.sourceToolchain() else {
            throw MorbError.notFound(
                "the bundled Docker CLI toolchain disappeared or no longer passed provenance verification while first-run setup was starting")
        }
        results["docker"] = try installLink(
            source: toolchain.docker, destination: dockerDestination(environment: environment))

        for plugin in MorbCliPlugins.all {
            guard let source = toolchain.source(for: plugin) else {
                throw MorbError.notFound(
                    "the verified Docker CLI toolchain omitted \(plugin.binaryName) while first-run setup was starting")
            }
            let destination = MorbCliPlugins.cliPluginsDirectory(environment: environment)
                .appendingPathComponent(plugin.binaryName, isDirectory: false)
            results[plugin.binaryName] = try installLink(source: source, destination: destination)
        }

        try installPathRegistration(installPlan.pathRegistration)
        let directSocket = try MorbDockerContext.installDirectSocket(environment: environment)

        var created = false
        var becameCurrent = false
        var contextError: String?
        switch installPlan.contextRegistration {
        case .conflictingRegistration(let endpoint):
            contextError = "the existing \(MorbDockerContext.name) context points at \(endpoint); Morbstack preserved it. Rename or remove that context, then run setup again."
        default:
            do {
                created = try MorbDockerContext.create(environment: environment)
                // `use(force: false)` only writes when the current context is Docker's
                // ordinary default.  A remote/desktop/etc. context remains untouched.
                if case .current = try MorbDockerContext.use(force: false, environment: environment) {
                    becameCurrent = true
                }
            } catch {
                contextError = (error as? MorbError)?.description ?? error.localizedDescription
            }
        }

        return InstallResult(
            links: results,
            pathRegistration: installPlan.pathRegistration,
            directSocket: directSocket,
            contextCreated: created,
            contextBecameCurrent: becameCurrent,
            contextError: contextError)
    }

    // MARK: - Uninstallation

    public struct UninstallResult: Equatable, Sendable {
        public let removedLinks: [String]
        public let preservedLinks: [String]
        public let removedProfileBlock: Bool
        public let directSocket: MorbDockerContext.DirectSocketRemoveResult
        public let context: MorbDockerContext.RemoveResult
    }

    /// Removes only symlinks and shell text that this installer can positively identify
    /// as its own.  It intentionally does not remove `~/.morbstack/data`, the app
    /// bundle, an unrelated Docker client, or an unrelated context; those have broader
    /// ownership and require a separately-worded destructive uninstall flow.
    @discardableResult
    public static func uninstall(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> UninstallResult {
        var removed: [String] = []
        var preserved: [String] = []
        let destinations = [dockerDestination(environment: environment)]
            + MorbCliPlugins.all.map {
                MorbCliPlugins.cliPluginsDirectory(environment: environment)
                    .appendingPathComponent($0.binaryName, isDirectory: false)
            }
        for destination in destinations {
            if try removeManagedLink(at: destination) {
                removed.append(destination.lastPathComponent)
            } else if FileManager.default.fileExists(atPath: destination.path)
                        || (try? FileManager.default.destinationOfSymbolicLink(atPath: destination.path)) != nil {
                preserved.append(destination.lastPathComponent)
            }
        }

        let removedProfileBlock = try removeProfileBlock(environment: environment)
        let directSocket = try MorbDockerContext.removeDirectSocket(environment: environment)
        let context = try MorbDockerContext.remove(environment: environment)
        return UninstallResult(
            removedLinks: removed.sorted(), preservedLinks: preserved.sorted(),
            removedProfileBlock: removedProfileBlock, directSocket: directSocket, context: context)
    }

    // MARK: - Details

    private static func root(environment: [String: String]) -> URL {
        if let override = environment["MORBSTACK_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".morbstack", isDirectory: true)
    }

    private static func linkItem(name: String, source: URL?, destination: URL) -> LinkItem {
        let fm = FileManager.default
        let rawTarget = try? fm.destinationOfSymbolicLink(atPath: destination.path)
        let present = fm.fileExists(atPath: destination.path) || rawTarget != nil
        let correct: Bool = {
            guard let source, let rawTarget else { return false }
            return resolvedLink(rawTarget, relativeTo: destination.deletingLastPathComponent())
                == source.standardizedFileURL.path
        }()
        let existingIsManaged: Bool = {
            guard let rawTarget else { return false }
            return MorbCliPlugins.isManagedInstalledBinaryTarget(
                resolvedLink(rawTarget, relativeTo: destination.deletingLastPathComponent()),
                binaryName: name)
        }()
        return LinkItem(
            name: name, source: source?.path, destination: destination.path,
            alreadyPresent: present, alreadyCorrect: correct,
            existingIsManaged: existingIsManaged)
    }

    private static func pathRegistration(
        environment: [String: String], makeDefault: Bool
    ) -> PathRegistration {
        // Do not leak temporary/test `MORBSTACK_HOME` values into a persistent shell
        // profile.  The caller can set PATH itself for that intentionally isolated run.
        if let homeOverride = environment["MORBSTACK_HOME"], !homeOverride.isEmpty {
            return .skippedForHomeOverride
        }
        let bin = binDirectory(environment: environment)
        if pathContains(bin, environment: environment) { return .alreadyReachable }
        guard let profile = loginProfile(environment: environment) else { return .unsupportedShell }
        return profileRegistration(profile: profile, environment: environment, makeDefault: makeDefault)
    }

    /// Profile-specific half of ``pathRegistration(environment:makeDefault:)``.
    /// Internal so tests can point it at a disposable profile instead of `$HOME`.
    static func profileRegistration(
        profile: URL, environment: [String: String], makeDefault: Bool
    ) -> PathRegistration {
        let bin = binDirectory(environment: environment)
        let contents: String
        var readable = true
        switch readProfile(at: profile) {
        case .missing: contents = ""
        case .unreadable: contents = ""; readable = false
        case .text(let text, _): contents = text
        }
        let hasStart = contents.contains(profileStart)
        let hasEnd = contents.contains(profileEnd)
        if hasStart || hasEnd {
            return contents.contains(profileBlock)
                ? .profileAlreadyManaged(profile.path)
                : .malformedExistingBlock(profile.path)
        }
        if !makeDefault, let existing = dockerOnPath(excluding: bin, environment: environment) {
            // No profile edit is planned here, so an unreadable profile is irrelevant.
            return .preservesExistingDocker(existing)
        }
        // Never plan a write over a profile whose existing contents are unknown.
        return readable ? .addToProfile(profile.path) : .unreadableProfile(profile.path)
    }

    private static func pathContains(_ wanted: URL, environment: [String: String]) -> Bool {
        guard let path = environment["PATH"] else { return false }
        let normalized = wanted.standardizedFileURL.path
        return path.split(separator: ":").contains { component in
            URL(fileURLWithPath: String(component)).standardizedFileURL.path == normalized
        }
    }

    private static func dockerOnPath(excluding excluded: URL, environment: [String: String]) -> String? {
        guard let path = environment["PATH"] else { return nil }
        let excludedPath = excluded.standardizedFileURL.path
        for component in path.split(separator: ":") {
            let directory = URL(fileURLWithPath: String(component)).standardizedFileURL
            if directory.path == excludedPath { continue }
            let candidate = directory.appendingPathComponent("docker", isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate.path }
        }
        return nil
    }

    private static func installLink(source: URL, destination: URL) throws -> LinkResult {
        let fm = FileManager.default
        let directory = destination.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw MorbError.io("could not create \(directory.path): \(error.localizedDescription)")
        }
        if let raw = try? fm.destinationOfSymbolicLink(atPath: destination.path),
           resolvedLink(raw, relativeTo: directory) == source.standardizedFileURL.path
        {
            return .alreadyCorrect
        }
        do {
            if fm.fileExists(atPath: destination.path)
                || (try? fm.destinationOfSymbolicLink(atPath: destination.path)) != nil
            {
                guard let raw = try? fm.destinationOfSymbolicLink(atPath: destination.path),
                      MorbCliPlugins.isManagedInstalledBinaryTarget(
                        resolvedLink(raw, relativeTo: directory),
                        binaryName: destination.lastPathComponent)
                else {
                    throw MorbError.config(
                        "refusing to replace non-Morbstack file or link at \(destination.path)")
                }
                try fm.removeItem(at: destination)
            }
            try fm.createSymbolicLink(at: destination, withDestinationURL: source)
            return .linked
        } catch let error as MorbError {
            throw error
        } catch {
            throw MorbError.io("could not link \(destination.path) to \(source.path): \(error.localizedDescription)")
        }
    }

    /// What reading an existing login profile produced.  Only a genuinely absent file
    /// may be treated as empty; any other failure must stop the profile edit.
    enum ProfileRead: Equatable {
        case missing
        /// Present but unreadable, not UTF-8, not a regular file, or a dangling symlink.
        case unreadable
        /// The decoded text plus the exact original bytes, which are what gets written
        /// back so no re-encoding can alter the person's file.
        case text(String, Data)
    }

    static func readProfile(at profile: URL) -> ProfileRead {
        // Open without blocking before validating the descriptor so a FIFO (or a
        // symlink to one) cannot hang setup, and read from the validated descriptor
        // rather than reopening by path. Normal symlinks are followed as usual.
        let openResult: (fd: Int32, error: Int32) = profile.withUnsafeFileSystemRepresentation { path in
            guard let path else { return (-1, EINVAL) }
            while true {
                let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
                if descriptor >= 0 {
                    return (descriptor, 0)
                }
                let code = errno
                if code == EINTR { continue }
                return (-1, code)
            }
        }
        guard openResult.fd >= 0 else {
            if openResult.error == ENOENT {
                // Distinguish a genuinely absent path from a dangling symlink or an
                // inaccessible path error (EACCES, ENOTDIR, ELOOP, etc.).
                let lstatResult: (status: Int32, error: Int32) = profile.withUnsafeFileSystemRepresentation { path in
                    guard let path else { return (-1, EINVAL) }
                    var linkInfo = stat()
                    if Darwin.lstat(path, &linkInfo) == 0 {
                        return (0, 0)
                    }
                    return (-1, errno)
                }
                if lstatResult.status != 0 && lstatResult.error == ENOENT {
                    return .missing
                }
            }
            return .unreadable
        }

        let fd = openResult.fd
        defer { _ = Darwin.close(fd) }

        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
        else {
            return .unreadable
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count: Int = buffer.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let n = Darwin.read(fd, base, raw.count)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            if count > 0 {
                data.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                break
            } else {
                return .unreadable
            }
        }

        guard let text = String(data: data, encoding: .utf8) else {
            return .unreadable
        }
        return .text(text, data)
    }

    static func installPathRegistration(_ registration: PathRegistration) throws {
        guard case .addToProfile(let path) = registration else { return }
        let profile = URL(fileURLWithPath: path, isDirectory: false)
        let oldText: String
        let oldData: Data
        var existed = true
        switch readProfile(at: profile) {
        case .missing:
            oldText = ""
            oldData = Data()
            existed = false
        case .unreadable:
            throw MorbError.config(
                "\(profile.path) exists but could not be read as UTF-8 text; refusing to edit it. "
                    + (PathRegistration.unreadableProfile(profile.path).guidance ?? ""))
        case .text(let text, let data):
            oldText = text
            oldData = data
        }
        guard !oldText.contains(profileStart), !oldText.contains(profileEnd) else {
            throw MorbError.config("\(profile.path) contains an incomplete Morbstack CLI profile block; refusing to edit it")
        }
        let separator = oldData.isEmpty || oldData.last == UInt8(ascii: "\n") ? "" : "\n"
        let newData = oldData + Data((separator + profileBlock).utf8)
        do {
            try writePreservingFile(newData, to: profile, existed: existed)
        } catch {
            throw MorbError.io("could not write \(profile.path): \(error.localizedDescription)")
        }
    }

    /// Atomically replaces the profile's contents while keeping what the person owns:
    /// a symlinked profile stays a symlink (the real target is updated) and an existing
    /// file keeps its POSIX mode.  A brand-new profile is written as before.
    private static func writePreservingFile(_ data: Data, to profile: URL, existed: Bool) throws {
        guard existed else {
            try data.write(to: profile, options: .atomic)
            return
        }
        let fm = FileManager.default
        let target = profile.resolvingSymlinksInPath()
        let mode = (try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?.int16Value
        let temporary = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).morbstack-\(UUID().uuidString)", isDirectory: false)
        // Create the temporary owner-only and apply the original mode before any byte
        // is written, so a private profile is never briefly world-readable.
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw MorbError.io(String(cString: strerror(errno))) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            if let mode, fchmod(fd, mode_t(mode)) != 0 {
                throw MorbError.io(String(cString: strerror(errno)))
            }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard rename(temporary.path, target.path) == 0 else {
                throw MorbError.io(String(cString: strerror(errno)))
            }
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }

    private static func removeManagedLink(at destination: URL) throws -> Bool {
        let fm = FileManager.default
        guard let raw = try? fm.destinationOfSymbolicLink(atPath: destination.path) else { return false }
        let resolved = resolvedLink(raw, relativeTo: destination.deletingLastPathComponent())
        // The source may already be gone because the app was moved to Trash. Match
        // the exact managed layout, including the nested CLI-plugin directory, rather
        // than requiring the old target to still exist.
        guard MorbCliPlugins.isManagedInstalledBinaryTarget(
            resolved, binaryName: destination.lastPathComponent)
        else { return false }
        do {
            try fm.removeItem(at: destination)
            return true
        } catch {
            throw MorbError.io("could not remove \(destination.path): \(error.localizedDescription)")
        }
    }

    private static func removeProfileBlock(environment: [String: String]) throws -> Bool {
        guard environment["MORBSTACK_HOME"]?.isEmpty != false,
              let profile = loginProfile(environment: environment),
              let old = try? String(contentsOf: profile, encoding: .utf8),
              old.contains(profileBlock)
        else { return false }
        let new = old.replacingOccurrences(of: profileBlock, with: "")
        do {
            try new.write(to: profile, atomically: true, encoding: .utf8)
            return true
        } catch {
            throw MorbError.io("could not update \(profile.path): \(error.localizedDescription)")
        }
    }

    private static func resolvedLink(_ raw: String, relativeTo directory: URL) -> String {
        if raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw).standardizedFileURL.path
        }
        return directory.appendingPathComponent(raw).standardizedFileURL.path
    }
}
