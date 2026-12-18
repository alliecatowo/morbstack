# First run and removal

Status: L1 implementation. This document is intentionally about a Mac that
has never had Docker Desktop, Homebrew's `docker`, or a pre-existing
`~/.docker` directory. Morbstack presents a native, terminal-free consent
sheet on a normal app launch when setup is needed; it is suppressed for
fixtures, captures, and diagnostics. It is not a substitute for a
clean-machine release test; that test remains an L1 gate in
[`roadmap.md`](roadmap.md).

## What a packaged app carries

`mise run app` refuses to assemble a release bundle unless these
hash-verified host executables have been fetched first:

```text
Morbstack.app/Contents/Resources/host-bin/docker
Morbstack.app/Contents/Resources/host-bin/cli-plugins/docker-compose
Morbstack.app/Contents/Resources/host-bin/cli-plugins/docker-buildx
```

They are the pinned, unmodified upstream client and plugins described in
[`NOTICE`](../NOTICE) and `scripts/fetch-guest-assets.sh`; they are not
borrowed from Docker Desktop or discovered from the user's `PATH`. The app
bundle signs those nested executables before sealing the outer bundle, so they
remain launchable after a quarantined DMG is installed.

For a source checkout, fetch just this host toolchain with:

```sh
./scripts/fetch-guest-assets.sh --host-cli
```

## The consented setup transaction

`MorbCliInstallation` is the shared implementation for the app's first-run
sheet and the transparent CLI equivalent:

```sh
/Applications/Morbstack.app/Contents/MacOS/morb install-cli --print-plan
/Applications/Morbstack.app/Contents/MacOS/morb install-cli
```

The plan is shown before any write. On a clean, default-zsh Mac, consenting
does all of the following without administrator access:

1. Symlinks the bundled `docker` to `~/.morbstack/bin/docker` when that target
   is missing or is an older Morbstack link; it does not replace another file
   or link even inside that per-user directory.
2. Symlinks `docker-compose` and `docker-buildx` to Docker's standard
   `~/.docker/cli-plugins/` directory (or `$DOCKER_CONFIG/cli-plugins` when
   the user deliberately set `DOCKER_CONFIG`). A missing target or an older
   Morbstack link is eligible; another tool's file or link is preserved and
   blocks setup until the person resolves that exact destination.
3. Adds one uniquely marked, reversible line block to `~/.zprofile`, placing
   `~/.morbstack/bin` on the PATH of future login shells.
4. Registers the standard Docker context named `morbstack`. If Docker is on
   its ordinary `default` context, it becomes current; if the person already
   selected any named context, that selection remains untouched. If a context
   named `morbstack` already points at another endpoint, setup preserves it and
   reports the exact repair; it never assumes that same name is ours.

The setup starts no VM and does not alter Docker data, credentials,
`credHelpers`, `credsStore`, or another Docker context. A Homebrew or Docker
Desktop client already first on PATH remains first by default; the explicitly
consented `--make-default` option is required to put Morbstack's client ahead
of it. Unsupported shells and a temporary `MORBSTACK_HOME` override are never
silently written into a persistent profile. A profile that exists but cannot be
read as UTF-8 text (permissions, encoding, a directory, or a symlink to a
missing file) is left byte-for-byte unchanged; the plan says why and how to add
the PATH line by hand. When the block is added, the original bytes are kept, a
symlinked profile stays a symlink, and the file keeps its permissions.

When the person explicitly selects the `morbstack` context, the update keeps
all unrelated `config.json` values, including inline registry `auths`, writes
through an existing `config.json` symlink, and retains the resolved target's
POSIX mode. This keeps the standard Docker credential and helper configuration
authoritative rather than copying it into a Morbstack-owned file.

The graphical first-run sheet invokes this same host-integration transaction
only after showing the exact links, PATH effect, Docker-context effect, and
socket effect. Its native `Form` provides `Not Now`, a visible mutually
exclusive engine-verification choice, and an explicit confirmation action:
`Set Up and Start` when the person chooses to start Morbstack, or `Set Up
Morbstack` when they choose host setup only. It never enables
`--make-default` behavior. The terminal commands remain available for
inspection and automation.

## Optional background service

The same first-run review sheet presents the background-service decision beside
the Docker CLI, context, and socket plan. It is a standard macOS `Toggle` that
starts **off** and explains the exact registration before the person confirms:
selecting it registers Morbstack's per-user `LaunchAgent` in Login Items, which
allows macOS to run the lightweight host service now and after that user signs
in. It does not start the VM or containers and does not change Docker data,
images, volumes, or credentials.

`MorbBackgroundService.status()` is used only to render the current state; it
does not register, launch, or connect to the service. Registration happens only
after the person selects the toggle and presses the review sheet's confirmation
button. They can later disable it in System Settings > Login Items or with:

```sh
morb service disable
```

The command-line equivalents (`morb service status`, `enable`, `disable`, and
`settings`) remain available for inspection, automation, and direct management.
See [`background-service.md`](background-service.md) for the signed-bundle,
Service Management, and update-registration requirements.

Immediately after that explicit registration, the setup flow waits briefly for the
authorized agent's control socket before it reports the no-window service outcome.
The bounded probe only connects to the host control socket; it does not issue a
daemon command, boot the VM, or start containers. A Login Items registration that
has not yet produced a reachable control socket stays a warning with an actionable
diagnostic instead of being presented as proven Docker availability.

## Post-setup verification

After the person confirms setup, both the first-run completion sheet and
`morb install-cli` re-read every host integration: the `docker`, Compose, and
Buildx links; the PATH decision; the `morbstack` Docker context; and the
conventional per-user discovery socket. Each entry states whether Morbstack
verified it, intentionally preserved another runtime's selection, or needs
attention.

Runtime observation is deliberately separate from integration success. The
verifier sends a read-only `status` request only when `morbstackd` is already
listening. It sends Docker's read-only `GET /_ping` only after that status says
the VM is running and Docker is ready. If no daemon or engine is already
running, the report says so and skips the Docker socket probe; it never starts
a daemon, VM, or background service to make a completion screen look healthy.

The app's selected `Start Morbstack and verify Docker` path is a distinct,
one-time, explicitly confirmed action before the verifier runs. It starts only
Morbstack's own daemon and VM, waits at most one minute for Docker to become
ready, and then invokes the same read-only verifier. It does not start
containers, change another Docker runtime, or access credentials. `Set up
tools without starting Morbstack` performs only the host-integration portion.
If the selected engine start or health check fails, the completion sheet keeps
the verified host-setup outcome and offers a repair action that repeats only
the already-confirmed Morbstack start plus read-only health check. It never
reapplies links, shell/profile changes, Docker context/socket setup, or the
Login Item selection.

This is host-setup evidence, not the clean-machine release gate. The full
first-ten-minutes transaction still needs serialized live evidence for a new
engine, Docker, Compose, Buildx, Testcontainers, Dev Containers, and IDE paths.

After opening a new terminal, the clean-machine smoke checks are:

```sh
docker version
docker compose version
docker buildx version
docker context show   # morbstack on a clean Docker config
```

The release gate adds an actual `docker run`, BuildKit build, Compose stack,
and Testcontainers/IDE discovery test with Docker Desktop and Homebrew removed
from PATH. The complete candidate, socket-discovery, and fixture rules are the
[clean-profile Docker acceptance matrix](clean-profile-acceptance.md). Merely
proving these files exist is not evidence that those tools work end to end.

## Coming from another Docker runtime

When the first-run sheet detects Docker Desktop, Colima, or OrbStack already
installed, it names what it found and offers to open the Migration route —
the same detection and review sheets `Nav.migration` always has, just reached
from the path a switching user actually walks first. It never starts a
transfer itself; the sheet only navigates.

That covers moving *data* — images and volumes. What behaves differently
about the *environment itself* once you switch — the credential-helper hang,
which file watchers go quiet, bind-mount roots, a stale `DOCKER_HOST`, and
the login-item/VM distinction — is
[`switching-from-docker-desktop.md`](switching-from-docker-desktop.md).

## Safe removal

The inverse is explicit and inspectable:

```sh
morb uninstall-cli --print-plan
morb uninstall-cli
```

It removes only links that point into a Morbstack bundle/check-out, the exact
marked shell-profile block, and a `morbstack` Docker context only when that
context still points at Morbstack's own socket. A same-named context pointing
somewhere else, any non-Morbstack link, every image/volume, runtime data, and
the app bundle itself are preserved.

Deleting the app or `~/.morbstack/data` is broader and potentially destructive
(the latter owns Docker images and volumes). A product-level app removal flow
must present those targets and their data-loss consequence separately; it is
not smuggled into the CLI-toolchain cleanup command.
