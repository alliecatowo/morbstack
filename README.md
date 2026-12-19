<picture>
  <source media="(prefers-color-scheme: dark)" srcset="brand/out/wordmark-dark.png">
  <img alt="Morbstack" src="brand/out/wordmark.png" width="420">
</picture>

**The Docker you wish Docker shipped.**

Morbstack is a free, Apache-2.0, native replacement for Docker Desktop on
macOS. It runs unmodified upstream Moby — `dockerd` and `containerd`,
stock, no downstream patch — inside a single shared, lightweight Linux VM
powered by `Virtualization.framework`. Published ports (including
`docker run -P`) are held on the Mac by a small Morbstack userland proxy,
invoked through dockerd's own stock `--userland-proxy-path` hook — no
engine patch required. Everything else — the CLI, the daemon, and the
app — is thin, native Swift glue.

[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)
[![CI](https://github.com/alliecatowo/morbstack/actions/workflows/ci.yml/badge.svg)](https://github.com/alliecatowo/morbstack/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/alliecatowo/morbstack?include_prereleases&sort=semver)](https://github.com/alliecatowo/morbstack/releases)
![macOS 26+](https://img.shields.io/badge/macOS-26%2B-lightgrey)
![Apple Silicon](https://img.shields.io/badge/arch-Apple%20Silicon-lightgrey)

- **1.79 s cold boot, 0 % idle CPU — and you can check it yourself.**
  `morb bench run` is the same one-command harness that produced those
  numbers; it measures your own machine rather than asking you to trust
  ours. Full run and methodology: [`docs/audit/ENGINE-MATRIX.md`](docs/audit/ENGINE-MATRIX.md) §10.
![Morbstack dark native Images view showing four local images with nginx:alpine selected and two container references](docs/screenshots/images.png)

- **Free forever**, Apache-2.0 — no license nags, no seat count, no
  "personal use only."
- **No account.** Nothing to sign in to, nothing phoning home to gate a
  feature.
- **No telemetry.** Verified by grepping `mac/Sources` for any
  analytics/telemetry SDK: there isn't one. (The only hits for words like
  "analytics" or "sentry" in that tree are deterministic fixture strings used for
  local app/UI-test data — not code that runs, and not data that goes anywhere.)
- **Unmodified upstream Docker Engine.** Morbstack doesn't reimplement
  Docker Engine — it fetches the real static Docker release binaries
  (`dockerd`, `containerd`, `runc`, the `docker` CLI, Compose, Buildx) and
  runs them verbatim, archive-hash-pinned. Published ports are made
  reachable from the Mac by a small Morbstack userland proxy that dockerd
  execs through its own stock `--userland-proxy-path` flag — no engine
  patch, no fork. The API surface, the CLI, and Compose files behave the
  way real Docker does. See [`docs/compat.md`](docs/compat.md).
- **Native SwiftUI, zero web views.** The app is AppKit/SwiftUI, not an
  embedded browser — see "The five differentiation domains" in
  [`docs/architecture.md`](docs/architecture.md).
- **Leaving is one command, and it is tested.** `morb migrate --to
  <runtime|socket>` moves your images and volumes back out to Docker
  Desktop, Colima, OrbStack, or any socket, then verifies every copy with
  a config-ID and sha256sum check before it says done. No other Docker
  Desktop alternative ships a supported way out at all — OrbStack's own
  [issue #2517](https://github.com/orbstack/orbstack/issues/2517) asking
  for one is still open.

## What it looks like

Real windows, captured off a running engine — not mockups, not offscreen
renders. [**The full gallery**](docs/gallery/) covers every route that has been
photographed (and, for the surfaces where motion is the actual claim, animated
with [`scripts/capture-gif.sh`](scripts/capture-gif.sh) — same one-window,
never-a-screen-region capture as the stills, just looped into a GIF), and names
the ones that haven't.

[![Containers, grouped by Compose project](docs/gallery/containers-compose-grouping.png)](docs/gallery/)

38 containers, sixteen of them Kubernetes' own `k8s_POD_*`/`k8s_*` scaffolding — and
the scaffolding is one collapsed row headed "8 of 16 running", not sixteen rows of
60-character names burying the containers you started. Compose projects group under
their own name, headed by how many of their services are actually up. Nothing on
this screen is custom chrome: a `NavigationSplitView`, a system list, and real
`docker ps` data.

[![Images](docs/gallery/images.png)](docs/gallery/)

A real `Table` with sortable columns and a real `.inspector`, not a hand-drawn
grid. Architecture is a first-class field, so an `amd64` image is flagged before
you run it rather than after `exec format error`.

[![Disk](docs/gallery/disk.png)](docs/gallery/)

The number that matters is the pair: the VM disk reserves **77.31 GB** and
actually occupies **6.57 GB** on APFS. Most "why is Docker eating my disk"
confusion is one of those two figures shown alone. Reclaim is automatic — the
screen states when the last sweep ran and what it found.

[![Container terminal, a real command running](docs/gallery/container-terminal.gif)](docs/gallery/)

A live `exec` session, not a mock: the GIF above types a command into a real
shell in a running container and shows the output arriving one line at a time.
The gallery has four more of these — including an honest one of the trailing
`.inspector`'s reveal, which pops rather than slides and is now measured and
documented as a macOS platform floor, not glossed over as fixed.

## Status: pre-release (milestone M0)

Morbstack is not yet daily-driver ready. An ad-hoc-signed, unnotarized Apple
Silicon `v0.1.2-m0` prerelease ZIP (`Morbstack.app`) and local source builds
are covered under "Install" below, and real gaps remain — read this section
before trying it, not after something breaks.

**What works** is split deliberately between live evidence and newly landed
release plumbing. The historical VM results live in
[`docs/parity.md`](docs/parity.md); implementation that still needs a fresh,
clean-profile VM pass is marked that way rather than promoted to a claim.

- `docker run`, `docker exec`, `docker logs`, `docker cp`, `docker stats`,
  `docker events`, `docker system df/prune` — the core CLI, byte-for-byte
  the same shape of output as real Docker.
- Published ports (`docker run -p`), reachable from the Mac.
- Container outbound networking (NAT) and disk persistence across a
  `morb stop`/`morb start` cycle.
- `docker compose up -d` — multi-service projects, healthchecks,
  `depends_on: condition: service_healthy`, named volumes, custom
  networks.
- VirtioFS bind mounts, same-absolute-path mapping — see
  [`docs/sharing.md`](docs/sharing.md).
- amd64 images via Rosetta — verified with `mysql:5.7`, which ships no
  arm64 manifest at all — see [`docs/amd64.md`](docs/amd64.md).
- A local Kubernetes cluster (`morb k8s enable`), wired to the same
  `dockerd` everything else uses, off by default — see
  [`docs/k8s.md`](docs/k8s.md).
- Docker-in-Docker via the bind-mounted socket, OOM/disk-full failure
  modes matching real Docker's contract, and restart policies surviving
  a daemon restart.
- `Morbstack.app` bundles ad-hoc-signed upstream `docker`, Compose, and Buildx
  binaries alongside the versioned runtime payload (kernel, initramfs, and
  Kubernetes binaries; Kubernetes stays off by default). Consented setup
  installs only Morbstack-owned links, registers the `morbstack` Docker
  context, and creates `~/.docker/run/docker.sock` only when that path is
  absent and safe to own. **Clean-profile, real-VM evidence is still pending**
  before this is called an out-of-the-box release guarantee.

**What does not work yet** — the honest list, not softened:

- **No Developer ID-signed or notarized DMG.** The `v0.1.2-m0` prerelease
  ships an ad-hoc-signed, unnotarized Apple Silicon ZIP
  (`Morbstack-0.1.2-m0-macos-arm64.zip`), so Gatekeeper blocks first launch
  until you explicitly allow it (see "Install" below).
- **No `morb.local` domains or general split-DNS integration.**
  `host.docker.internal` and `gateway.docker.internal` are wired to resolve to
  the VM NAT gateway inside containers; live bare-name revalidation is still
  pending (see [`docs/parity.md`](docs/parity.md)).
- **The per-user background service is implemented, but release evidence is
  pending.** It is an explicit, default-off Login Items choice backed by a
  signed `SMAppService` LaunchAgent; it never starts the VM or containers on
  its own. `morb service status`, `enable`, `disable`, and `settings` are
  available for direct management. The complete clean-profile proof—consented
  registration, app update, engine reachability after the window closes, and
  repair/uninstall behavior—remains a release gate. See
  [`docs/background-service.md`](docs/background-service.md).
- **Buildx is bundled, pending clean-profile evidence.** The app's Buildx
  plugin is the unmodified upstream binary and setup installs it in Docker's
  standard plugin location. Its live clean-machine contract is not claimed
  complete until the release matrix proves it against a fresh VM.
- **No inotify across a VirtioFS bind mount.** A host-side edit is
  correct the instant you read it, but hot-reload watchers (`nodemon`,
  `webpack --watch`, `vite`) never see the change-notification event.
  `--legacy-watch`/polling-based watchers work as a mitigation.
- **Custom share lists can still make `/tmp` guest-local.** With the default
  live `/private/tmp` share, the guest aliases `/tmp` to it and bare
  `/tmp/...` bind sources work as they do on macOS. If you remove that share
  or it fails to mount, those sources can still be empty; `morb doctor`
  reports the condition.
- **UDP publishes use the event-confirmed datagram relay.** UDP is loopback-only like
  TCP by default, and supports real datagram/reply flows once Docker reveals the concrete port;
  it deliberately does not claim TCP-style synchronous reservation for dynamic or
  ranged publishes. `morb.local` DNS/domains remain unavailable.

[`docs/parity.md`](docs/parity.md)'s own tally, from a live audit against
a real guest, not simulated: **20 PASS, 3 PARTIAL, 6 FAIL** out of 29
checks — read it for the full list, including behavioral differences
from real Docker that pass every manual test and then break exactly one
person's CI script (a `docker run -p` against an already-bound host port
succeeds where Docker Desktop fails synchronously, for example).

## Native-window validation

Every image in [`docs/gallery/`](docs/gallery/) is a real window, captured by
[`scripts/capture-window.sh`](scripts/capture-window.sh), which asks WindowServer for one
window's own composited content — so the frame, traffic lights, unified toolbar, sidebar
material, inspector and Liquid Glass in those files are the real thing, and nothing else on
the desktop can leak into the frame.

![Morbstack dark native Containers view showing four running containers—standalone web-preview and worker at top, and storefront-cache-1 and storefront-gateway-1 grouped under the storefront Compose project—with the container inspector unselected](docs/screenshots/containers.png)

*Containers view: standalone containers (`web-preview`, `worker`) appear ungrouped at the top, while Compose services (`storefront-cache-1`, `storefront-gateway-1`) are grouped under their `storefront` project header.*

The repository deliberately does **not** publish synthetic inner-content screenshots as
evidence of the native UI. A headless SwiftUI/AppKit image cannot represent any of the
chrome above, and this project has been misled by one before. `cd mac && swift run MorbShots`
validates deterministic fixture data only; it writes no images.

For a visual review, launch the app in a real window and inspect it with Computer Use in
both appearances and at normal/narrow widths. The repository also carries a macOS XCUITest
host for repeatable accessibility and screenshot evidence; macOS must authorize Xcode Helper
under Accessibility before it can drive the app. See
[`docs/development/codex.md`](docs/development/codex.md).

## Requirements

- **Apple silicon.** `Virtualization.framework`'s Rosetta-backed amd64
  path and this project's own testing both assume arm64; there is no
  Intel Mac support story.
- **macOS 26 (Tahoe) or later** to run Morbstack — `mac/Package.swift`
  declares a `macOS(.v26)` deployment target and `Info.plist` sets
  `LSMinimumSystemVersion` to `26.0`, so the app adopts Tahoe's native window
  and Liquid Glass behavior rather than compatibility metrics.
- **For local builds from source:** **Xcode 26 or later** (needed for the
  Swift 6.3 compiler and `Virtualization.framework`),
  **[mise](https://mise.jdx.dev/)** (pins Rust and build tooling in
  [`mise.toml`](mise.toml)), and the `aarch64-unknown-linux-musl` cross
  toolchain when building the guest initramfs or `Morbstack.app` (see
  [`dist/CROSS_COMPILE.md`](dist/CROSS_COMPILE.md)).

## Install

### Pre-release ZIP (`v0.1.2-m0`, Apple Silicon)

Download `Morbstack-0.1.2-m0-macos-arm64.zip` and `checksums.txt` from the
[`v0.1.2-m0` prerelease](https://github.com/alliecatowo/morbstack/releases/tag/v0.1.2-m0)
(Apple Silicon, macOS 26+). The archive contains `Morbstack.app`
(`MorbstackApp`, `morbstackd`, `morb`), the bundled upstream `docker`, Compose,
and Buildx binaries, and the versioned runtime payload (kernel, initramfs, and
Kubernetes binaries; Kubernetes remains off by default).

`Morbstack.app` is **ad-hoc signed and not notarized** (no DMG), so Gatekeeper
may block first launch. Verify the source and checksum before opening it.

```sh
shasum -a 256 -c checksums.txt
```

If verification succeeds, extract the ZIP in Finder and drag the app to
`/Applications`. If macOS blocks it, review the warning in System Settings
under Privacy & Security before deciding whether to proceed.

Launch `/Applications/Morbstack.app` and review the first-run setup sheet, which
links the bundled `docker`, Compose, and Buildx binaries and registers the
`morbstack` Docker context without overwriting existing contexts or credentials
([`docs/first-run.md`](docs/first-run.md)). Terminal equivalent:

```sh
/Applications/Morbstack.app/Contents/MacOS/morb install-cli --print-plan
/Applications/Morbstack.app/Contents/MacOS/morb install-cli
```

### Local build (from source)

Clone the repo and bootstrap `mise` (trust is required once before `mise` will
read [`mise.toml`](mise.toml)):

```sh
git clone https://github.com/alliecatowo/morbstack.git
cd morbstack
mise trust && mise install
```

To assemble a local ad-hoc-signed `dist/Morbstack.app`:

```sh
# One-time guest cross-compilation setup (see dist/CROSS_COMPILE.md):
brew tap messense/macos-cross-toolchains
brew install messense/macos-cross-toolchains/aarch64-unknown-linux-musl
mise x -- rustup target add aarch64-unknown-linux-musl

# Fetch pinned upstream assets, build the guest initramfs, and assemble the app:
./scripts/fetch-guest-assets.sh
mise run guest-image
mise run app
open dist/Morbstack.app
```

`mise run app` verifies the staged host CLI binaries against their SHA-256 pins,
packages the already-fetched runtime payload (`kernel/vmlinux`,
`kernel/initrd.img`, `k8s/k3s`, `k8s/cri-dockerd`) with a generated manifest,
and ad-hoc signs inside-out so `morbstackd` keeps its
`com.apple.security.virtualization` entitlement. After changes under
`guest/morbinit/`, re-run `mise run guest-image` and then `mise run app` to
update the bundle.

For a host-only debug build (`morbstackd`, `morb`, and host-arch `morbinit`, no
`.app`), run `mise run build` and continue under "Running" below. See
[`docs/build.md`](docs/build.md) for all `mise` tasks and
[`CONTRIBUTING.md`](CONTRIBUTING.md) for local checks and tests.

## Running

If you installed `Morbstack.app` from the `v0.1.2-m0` prerelease ZIP or
`mise run app`, launch the app, complete the first-run CLI setup, and run the
`docker` commands at the end of this section (do not also run
`mise run run-daemon` while the app's daemon is active, as both share
`~/.morbstack/run/morbstackd.lock`).

To run the debug daemon and CLI directly from a fresh source checkout:

```sh
mise trust && mise install
mise run build
```

Check the host is capable, and see what setup is outstanding:

```sh
./mac/.build/debug/morb doctor
```

Fetch and hash-verify the pinned guest kernel, Docker engine binaries,
Alpine minirootfs, guest fsutils, optional Kubernetes payload, and the
complete host Docker toolchain (`docker`, Compose, and buildx) — see
[`NOTICE`](NOTICE) for exactly what these are and where they come from:

```sh
./scripts/fetch-guest-assets.sh
```

On a clean Mac, install that bundled host toolchain with an explicit,
inspectable consent step. It links `docker` into `~/.morbstack/bin`, installs
the standard Docker CLI plugins, and registers the `morbstack` context without
overwriting another named context. See [`docs/first-run.md`](docs/first-run.md)
for every file it may touch and the inverse removal command.

```sh
./mac/.build/debug/morb install-cli --print-plan
./mac/.build/debug/morb install-cli
# Open a new login shell after the PATH step, then use docker normally.
```

Cross-compile `morbinit` and assemble the bootable initramfs (requires the
`aarch64-unknown-linux-musl` cross toolchain and Rust target from "Local build
(from source)" above; see [`dist/CROSS_COMPILE.md`](dist/CROSS_COMPILE.md)):

```sh
mise run guest-image
```

Start the daemon (builds, ad-hoc codesigns with the entitlements needed
to open a VM, and runs it in the foreground — the VM itself doesn't boot
until the first client connects, via socket activation):

```sh
mise run run-daemon
```

In another terminal, use Docker normally (the clean-machine `install-cli`
transaction selected the `morbstack` context):

```sh
docker ps
docker run --rm hello-world
docker run -d -p 8080:80 nginx
curl -fsS http://127.0.0.1:8080   # nginx welcome page, from the Mac
```

If you deliberately kept another Docker context current, use the one-command
override (`DOCKER_CONTEXT=morbstack docker ps`) or switch explicitly with
`./mac/.build/debug/morb context use --force` (or
`docker context use morbstack`).

`docker compose version` and `docker buildx version` should now both work
without a separate plugin-install step.

Full detail, including troubleshooting the `credsStore`/`docker-credential-desktop`
hang and the port-forwarder retry behavior, lives in
[`CONTRIBUTING.md`](CONTRIBUTING.md) and [`docs/architecture.md`](docs/architecture.md).

Coming from Docker Desktop, Colima, or OrbStack? See
[`docs/switching-from-docker-desktop.md`](docs/switching-from-docker-desktop.md)
for the handful of things that behave differently in the first ten minutes —
the credential-helper hang above is one of five.

## Architecture

```mermaid
graph TB
    subgraph Mac["macOS host"]
        App["Morbstack.app<br/>(SwiftUI)"]
        CLI["morb CLI"]
        DockerCLI["docker CLI<br/>(unmodified)"]
        Sock["~/.morbstack/run/docker.sock"]
        Daemon["morbstackd"]
        PF["PortForwarder<br/>(127.0.0.1 only)"]

        App -- "morbstackd.sock, NDJSON" --> Daemon
        CLI -- "morbstackd.sock, NDJSON" --> Daemon
        DockerCLI --> Sock
        Sock --> Daemon
        Daemon --> PF
    end

    subgraph Guest["Linux guest VM (Virtualization.framework)"]
        Init["morbinit<br/>(PID 1, Rust)"]
        Engine["dockerd / containerd<br/>(unmodified upstream)"]
        Containers["containers"]
        VFS["VirtioFS shares<br/>(/Users, /Volumes, /private/tmp)"]

        Init --> Engine
        Engine --> Containers
        Init -.-> VFS
    end

    Daemon -- "vsock 1024: MRB0 control<br/>(ping/info/clock_sync/shutdown)" --> Init
    Daemon -- "vsock 2375: Docker Engine API relay" --> Engine
    PF -- "vsock 2376: stream-dial<br/>(published ports)" --> Init
    Daemon -- "vsock 2377: bulk payload install<br/>(k3s + cri-dockerd)" --> Init
    Containers -.->|"same-path bind mounts"| VFS
```

- **Host**: `Morbstack.app` (a real main window plus a menu-bar extra) and
  the `morb` CLI both talk to
  `morbstackd` over a Unix control socket. `morbstackd` owns the VM's
  lifecycle via `Virtualization.framework`, relays
  `~/.morbstack/run/docker.sock` to the guest over vsock, and mirrors
  published container ports onto `127.0.0.1` by default (set
  `allow_lan_port_publishing = true` in `~/.morbstack/config.toml` to let
  `0.0.0.0` publishes bind the Mac's network interfaces).
- **Guest**: `morbinit`, a static Rust binary, runs as PID 1, brings up
  networking and the data disk, and supervises unmodified upstream
  `dockerd` and `containerd`. `dockerd` is started with
  `--userland-proxy-path` pointed at a multi-call symlink to `morbinit`
  itself, so every published port is leased from the Mac through a stock
  dockerd hook rather than an engine patch.
- **Wire protocols**: vsock port 1024 carries MRB0-framed JSON guest
  control; port 2375 is a raw relay of the Docker Engine API; port 2376
  is a one-line-handshake stream-dial used for published ports (and the
  Kubernetes API server); port 2377 is a bulk payload-install channel,
  today used only for the optional Kubernetes payload. Full wire-level
  detail in [`docs/protocol.md`](docs/protocol.md).

## How Morbstack compares

A short teaser — the full matrix (Docker Desktop, OrbStack, Colima,
Rancher Desktop) is in [`docs/comparison.md`](docs/comparison.md).

| | Morbstack | Docker Desktop |
|---|---|---|
| Price | Free forever | Free for personal use; paid for larger companies |
| License | Apache-2.0, source available | Proprietary |
| Engine | Unmodified upstream `dockerd` (published ports via stock `--userland-proxy-path`) | Unmodified upstream `dockerd` |
| Host UI | Native SwiftUI | Electron |
| Telemetry | None | Present |

## Documentation

[`docs/README.md`](docs/README.md) is the full index. The short list:

- [`docs/gallery/`](docs/gallery/) — real captures of every route that has
  one, and an honest list of the ones that don't.
- [`docs/architecture.md`](docs/architecture.md) — how the pieces fit and
  why the load-bearing decisions were made that way.
- [`docs/sharing.md`](docs/sharing.md) — file sharing: the same-path
  rule, `shared_paths`, and why an unshared bind mount fails silently.
- [`docs/amd64.md`](docs/amd64.md) — running amd64 images through
  Rosetta, and what the qemu fallback does not yet cover.
- [`docs/protocol.md`](docs/protocol.md) — the vsock wire protocols.
- [`docs/dynamic-port-allocation.md`](docs/dynamic-port-allocation.md) — the
  truthful allocation boundary for dynamic published ports.
- [`docs/compat.md`](docs/compat.md) — the drop-in compatibility
  contract and CI-enforced ecosystem matrix.
- [`docs/parity.md`](docs/parity.md) — a live, honest audit of where
  "same Docker CLI, same everything" holds today and where it doesn't.
- [`docs/k8s.md`](docs/k8s.md) — the local Kubernetes cluster.
- [`docs/roadmap.md`](docs/roadmap.md) — milestones and the public
  performance-target table.
- [`docs/comparison.md`](docs/comparison.md) — the full comparison
  matrix against Docker Desktop, OrbStack, Colima, and Rancher Desktop.

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md) — development environment
setup, the DCO sign-off requirement, build/test commands, code style,
and the PR process. [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md) applies to
all project spaces.

## Security

See [`SECURITY.md`](SECURITY.md) for the threat model, what's in and out
of scope, and how to report a vulnerability privately. Please do not
open a public issue for a security finding.

## License

Apache-2.0. See [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE) — the latter
lists every third-party component Morbstack's build/runtime tooling
fetches (kernel, Alpine rootfs, Docker engine, k3s, cri-dockerd, and
more) and is explicit about what is and isn't redistributed by this git
repository itself.

---

**Everything that runs on your machine is free forever.**
