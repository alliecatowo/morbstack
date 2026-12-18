# Kubernetes (`morb k8s`)

A local single-node cluster wired to the same `dockerd` everything else in
Morbstack already uses. Off by default and costs nothing until you ask for
it.

Status: **working**, verified live end to end (cold enable to a Ready
node, `docker build` running with no registry push, a Service reachable
from the Mac, clean disable). See "What was actually measured" below for
the numbers this status rests on, and "Known gap" for the one thing this
pass found and fixed.

## Why this shape

The obvious way to add Kubernetes to a VM is to let k3s run its own
embedded containerd. Morbstack deliberately does not do that. `k3s` is
started with `--container-runtime-endpoint` pointed at `cri-dockerd`,
which translates kubelet's CRI calls into Docker Engine API calls against
the very same `/var/run/docker.sock` every `docker build` already writes
to. That is the entire ergonomic point of this feature:

```sh
docker build -t local-only:v1 .
kubectl apply -f deploy.yaml   # imagePullPolicy: IfNotPresent
```

runs the image you just built, in the cluster, with **no registry push
and no `kind load`** — verified directly: `kubectl describe pod` on the
running pod reports

```
Normal  Pulled  3s  kubelet  Container image "local-only:v1" already present on machine and can be accessed by the pod
```

not a pull event, because there is nothing to pull.

## Turning it on

```sh
morb k8s enable      # installs the payload if needed, then starts the cluster
morb k8s status      # installed / enabled / phase / node & pod readiness
morb k8s diagnose    # read-only recovery guidance from guest and daemon facts
morb k8s kubeconfig  # writes ~/.morbstack/kubeconfig
morb k8s describe pod default hello-web-6d9c8f7b7-x4n2q
morb k8s describe node morbstack-vm
morb k8s port-forward status
morb k8s port-forward start <namespace> <pod> <uid> <pod-port> \
  [--container <name>] [--local-port <port>]
morb k8s port-forward cancel <lease>
morb k8s disable      # stops the cluster; the payload and its data are kept
```

`morb k8s enable` is one command on purpose. "Enable Kubernetes" is a
single intention; a two-step flow whose first step is "upload 122 MB" is
an implementation detail escaping into the interface. The payload (`k3s`
+ `cri-dockerd`, streamed over vsock port 2377 — see
[`protocol.md`](protocol.md) §3.4) is sha256-verified on both ends and
skipped if the guest already has a byte-identical copy, so the second and
later `enable` calls do no transfer at all.

### Diagnosing recovery

`morb k8s diagnose` is a read-only reconciliation, not a repair command. It
combines the guest's authoritative `k8s_status` reply (installation,
enablement, ready-node and pod counts, plus its current message) with the
daemon's actual loopback API-forward port and the presence of Morbstack's
private kubeconfig. It then recommends exactly one existing safe action:

- enable Kubernetes when the cluster is off or not installed;
- refresh status while the guest is still bringing a node up or the API
  forward is reconciling; or
- generate Morbstack's private kubeconfig when the cluster is ready but the
  host has none.

The app exposes the same report in a native recovery sheet, with only that
recommended action. Neither surface restarts k3s, deletes pods, changes
workloads, or edits `~/.kube/config` while diagnosing. Run `morb start`
first when the VM is stopped: a guest status is required to make a truthful
recommendation. The current guest protocol has no structured service logs or
per-workload recovery operations, so those remain intentionally outside this
diagnosis rather than being guessed from pod counts.

### The kubeconfig rule

`morb k8s kubeconfig` writes `~/.morbstack/kubeconfig` — **never**
`~/.kube/config`. That file routinely holds production clusters, and a
tool that rewrites it because you flipped a local toggle is a tool that
will eventually point `kubectl delete` at the wrong cluster. Merging
Morbstack's context into `~/.kube/config` is a separate, explicit
`morb k8s kubeconfig --merge`, which takes a timestamped backup first and
never switches an existing `current-context` unless asked. A missing or
empty `~/.kube/config` has no selection to protect, so it receives
Morbstack's own config with `current-context: morbstack`, and the merge
reports that it is now current. Verified directly in this
pass: after a plain `morb k8s kubeconfig`, `~/.kube/config` did not
exist — nothing touched it.

### Read-only pod observability in the app

When the cluster is Ready and Morbstack's own kubeconfig exists, the native
Kubernetes screen reads pods and nodes from the readiness-gated loopback API
forward. Selecting a pod opens the standard inspector, which shows the regular
container inventory and makes two additional, independent **read-only** API
requests:

- a current, timestamped log snapshot for the selected regular container, limited
  to its most recent 200 lines; and
- retained `core/v1` Events field-selected by that pod's Kubernetes UID, so an
  event from an earlier pod with the same name is never presented as current.

The reader uses only `~/.morbstack/kubeconfig`, pins its embedded certificate
authority, presents its embedded client identity, and connects only to the
daemon-published `https://127.0.0.1:<port>` endpoint. It never invokes
`kubectl`, reads `~/.kube/config`, watches a resource, or falls back to
summary counts. A log error and an event error are shown separately in the
inspector because either Kubernetes subresource can be unavailable while the
pod list remains useful.

This native app view is intentionally an inspection feature, not workload
control. It cannot create, delete, restart, edit, exec into, attach to, or
port-forward a workload; it does not follow logs or request a previous
container's logs. The separate daemon-owned CLI boundary below is the sole
source-level exception proposed for one selected Pod TCP lease. Kubernetes
controls log rotation and Event retention, so an empty result means only that
no retained data was returned at that moment.

### Selected-Pod local port-forward

**Status: daemon coordinator and IPC, `morb` CLI, and a native inspector
action, all against the one shared lease — not yet run through the full
acceptance matrix below on a real cluster.** This is the only port-forward
capability Morbstack offers. It is deliberately a small local-development
escape hatch, not a general Kubernetes proxy and not a replacement for a
person's `kubectl` installation. `K8sManager` owns the bounded session model,
and there is exactly **one** lease at a time, daemon-process-local — starting
a second forward requires cancelling the first, whether it was started by the
CLI or the app.

```sh
# The UID must be copied from the exact currently selected Pod, not inferred
# from its reusable name. Omitting --local-port asks for a loopback ephemeral port.
morb k8s port-forward start <namespace> <pod> <uid> <pod-port> \
  [--container <name>] [--local-port <port>]
morb k8s port-forward status
morb k8s port-forward cancel <lease>
```

`start` accepts exactly one namespace/name/UID tuple, one decimal Pod TCP port,
and optional selected-container and decimal local TCP port fields. The daemon
does not accept arbitrary `kubectl` arguments, resource selectors, API paths,
transport choices, remote bind addresses, port ranges, or a missing UID. It
returns only an opaque lease ID and the non-secret loopback target facts;
`cancel` needs that exact lease ID and a stale lease is a no-op. `status` only
reads the in-memory lease and never probes Kubernetes or starts an engine.

`start` is non-auto-starting: it requires a currently running Morbstack VM and
a Ready Kubernetes runtime. It does not enable Kubernetes, generate a
kubeconfig, or publish the Kubernetes API just because a command asks for a
Pod forward.

**The native action** lives in the selected Pod's inspector
(`KubernetesRootView.podPortForwardSection`), below its Containers section: a
Pod-port field, an optional local-port field, and Start/Cancel, plus
Open-in-Browser and Copy-Address once a forward is live. It calls the exact
same `k8s-port-forward-start` / `-status` / `-cancel` daemon commands the CLI
above does, through typed `DaemonClient` methods and a client-facing
`K8s.PodPortForwardLease` decoded from the identical IPC reply — there is no
second implementation to drift from the CLI's. Because the daemon holds only
one lease, the inspector shows an honest "a forward to `<namespace>/<pod>` is
active" state, with its own cancel action, when the active lease belongs to a
different Pod than the one currently selected, rather than presenting a
`start` action that would just fail. Changing the pod or node selection,
switching the resource picker, or leaving the Kubernetes route cancels a
forward *this route started* for the pod being left — matching "Cancellation
and cleanup" in the table below — but never touches a lease that belongs to a
different Pod (for example one left running by `morb k8s port-forward`, or
one for a Pod selected earlier in the same session): browsing away from
*viewing* that fact must not be read as cancelling it.

This source-level CLI boundary does not claim that a command-line caller is
the app's current visual selection, and the native action does not claim
CLI-started forwards as its own for teardown purposes. Both revalidate the
exact live namespace/name/UID and requested running container before and
after helper readiness; a reused Pod name cannot be adopted.

The source tree records the exact Darwin arm64 `kubectl` release the
coordinator uses, and `scripts/fetch-guest-assets.sh` fetches and
hash-verifies it by default (`--host-kubectl-only` to fetch just it), landing
it at the private bundle path
`Contents/Resources/host-bin/kubernetes/kubectl`. It is already
sha256-pinned and sidecar-verified before it ever touches disk, same as
every other host asset here, so it is no longer withheld by default. A
bundle assembled from an older or partial asset cache can still be missing
it, though; a missing, symlinked, non-executable, or hash-mismatched helper
remains an explicit unavailable result, and it will not fall back to `PATH`,
a user-installed `kubectl`, `KUBECONFIG`, or `~/.kube/config`. Without the
verified helper, the explicit daemon/CLI boundary fails as unavailable
before it creates a listener, child process, credential material, or
practical port-forward capability. It has no PATH fallback.

The daemon will accept a request only for the exact Pod identity supplied by
the selected CLI operation: its namespace, DNS-style name, and current
Kubernetes UID, plus one validated TCP Pod port and a requested loopback TCP
port. It will reject Services, Deployments, label selectors, arbitrary API
paths, UDP, remote addresses, port ranges, `0.0.0.0`, and any request that does
not identify the exact selected UID. A future native action must submit its
current visual selection through this same contract. The listener will bind
only `127.0.0.1`; choosing an ephemeral local port is permitted, but it will
never publish a LAN, VPN, or wildcard listener.

The daemon owns the whole protocol. It will invoke only Morbstack's bundled,
pinned `kubectl` binary by absolute path with a fixed port-forward argument
shape; it will not search `PATH`, shell out through a command string, inherit
`KUBECONFIG`, or invoke a user-installed `kubectl`. Its input is a
daemon-created, mode-restricted temporary credential file derived from
Morbstack's own private Kubernetes identity. It never reads, merges, writes,
or switches `~/.kube/config`, and it never exposes that private file or client
credentials in the UI, logs, diagnostics, process arguments, or an exported
command.

Before allocating the listener, and again after the child process reports it
is ready, the daemon must revalidate all of the following: the engine and
cluster are Ready; Morbstack's loopback API forward and pinned credentials are
current; the exact namespace/name/UID is still the selected running Pod; and
the requested TCP port remains valid for that Pod. A failed revalidation must
close the listener and report the reason; it must not start the engine,
generate a kubeconfig, select a replacement Pod, or fall back to a user
configuration.

The forward is one cancellable lease owned by the daemon. Cancelling it,
changing selection, leaving the route, stopping the VM or Kubernetes,
credential/API-forward invalidation, child exit, or a listener error closes the
listener and every relay, terminates the child process group, removes the
temporary credential material, and records only a bounded non-secret
diagnostic. A vanished, restarted, or rescheduled Pod ends the lease. There is
no transparent reconnect, retarget, retry loop, background persistence, or
restoration after restart: the person selects the current Pod and explicitly
starts a new forward.

Required acceptance before this status can change to fully verified:

| Case | Required proof | Status |
| --- | --- | --- |
| Exact selection and authority | A selected Pod/UID succeeds; an old UID, another Pod, Service, selector, arbitrary command, user `kubectl`, and user kubeconfig are each rejected or unused. | Validation paths unit-tested (`K8sPortForwardTests`-style DNS/port rejection); UID/Pod-changed rejection reachable but not yet exercised against a real cluster. |
| Listener boundary | The usable endpoint is TCP on `127.0.0.1` only; wildcard, LAN, VPN, UDP, ranges, and invalid ports fail without a listener. | By construction (`--address 127.0.0.1`, fixed args); not independently probed with a socket client. |
| Credential and binary provenance | The daemon uses the bundled pinned binary and its private ephemeral credential input; `PATH`, `KUBECONFIG`, `~/.kube/config`, and logs/process arguments contain no controlling or leaked user credential state. | By construction; not independently audited on a live run. |
| Readiness and drift | Cluster/API/credential/Pod/port changes both before readiness and after startup close or prevent the forward with a specific recovery message. | Not exercised live. |
| Cancellation and cleanup | Explicit cancel, route/selection change, VM/Kubernetes stop, child failure, and listener failure close all sockets/relays, kill the child group, and remove temporary credentials. | Daemon-side (explicit cancel, VM/Kubernetes stop) already existed and is unchanged. App-side "route/selection change" is now implemented (`cancelOwnedPortForwardIfNeeded`) but not exercised live. |
| No implicit restoration | Pod restart/reschedule, daemon/app restart, and VM recovery leave no listener or child; a new current selection and explicit request are required. | By construction (no persisted lease state anywhere); not independently probed. |

Passing that matrix on a real local cluster, including through the native
action, is a prerequisite for an implementation claim. It is not evidence of a
general port-forward feature or of Docker Desktop replacement release
readiness.

### Bounded Pod and Node descriptions

`morb k8s describe pod <namespace> <name>` and `morb k8s describe node
<name>` use the same daemon-owned description contract as the selected native
table inspector. They are read-only, fixed Kubernetes `GET` requests for one
DNS-style Pod or Node name; they are not a generic `kubectl describe` proxy.
The response contains bounded metadata, kind-specific facts, conditions, and
at most 24 labels and annotations. It does not return arbitrary object bodies,
Secrets, log streams, watch results, credentials, or any workload-control
capability.

The daemon first checks the guest's actual Ready state and that its existing
loopback API forward is published. It **does not** start the engine, create a
forward, or write a kubeconfig while answering the command. The person must
have already generated `~/.morbstack/kubeconfig`; the reader pins that file's
embedded CA/client identity and accepts only its `https://127.0.0.1:<port>`
endpoint. A stale kubeconfig or a disappeared selection returns an honest error
and requires refresh or explicit kubeconfig generation.

For broader scripted inspection, generate Morbstack's kubeconfig explicitly
and use `kubectl --kubeconfig ~/.morbstack/kubeconfig …`; that remains a
separate user-directed command.

### Reaching a Service from the Mac

k3s's `servicelb` (klipper-lb) is deliberately kept on (`traefik` and
`metrics-server` are the ones turned off, to cut boot time). It schedules
a small proxy pod with a host port for every `LoadBalancer` Service;
`cri-dockerd` creates that pod's sandbox as an ordinary Docker container
with a published port, and the same `PortForwarder` that already mirrors
every other published container port onto `127.0.0.1` picks it up — no
Kubernetes-aware code in that path at all. A `NodePort` Service works the
same way via kube-proxy's own port. Ports below 1024 need root to bind on
the Mac side, same as any other published port in Morbstack; pick a
Service port above 1024 (or run the daemon with elevated privileges) if
you need one of those.

## What was actually measured

Everything below was run live, one guest boot, in the priority order this
milestone specified — not simulated and not carried over from a previous
write-up.

**Cold `morb k8s enable` to a Ready node: 8.3 seconds**, measured against
a guest with no k3s payload and no prior cluster state at all (both wiped
before the run). That number includes the payload transfer — locally over
vsock, `k3s` (70 MB) and `cri-dockerd` (46 MB) landed in 0.6s and 0.3s
respectively, well over 100 MB/s — so the remaining ~7.4s is genuinely
`k3s` + `cri-dockerd` starting and the node registering Ready. A later
`enable` against a guest that already has the payload and prior cluster
state (the common case — most users install once) reaches Ready in about
4 seconds.

**Idle cost, Kubernetes on vs off**, sampled after the cluster settled
with nothing deployed against it beyond the smoke-test workload above:

| | k8s off | k8s on, idle |
| --- | --- | --- |
| Guest memory used (`free -m` in the guest) | ~137 MB | ~617 MB |
| Host-side VM process CPU (`top`, sampled over ~20s) | ~0.7% | ~20-23% |

The guest-memory delta (~480 MB) is `k3s` + `kubelet` + `cri-dockerd` +
`coredns` + `local-path-provisioner` sitting resident. The CPU delta is
almost entirely kubelet/k3s's own reconcile-and-watch loops running with
nothing to do — there is no workload in this measurement, so this is the
cost of the toggle being on, not of anything it is running.

**`morb k8s disable` stops the cluster cleanly and the engine keeps
working.** Verified: `docker ps` and a fresh `docker run --rm hello-world`
both succeed immediately after `disable`, and the Kubernetes-created
containers (`coredns`, the app pod, etc.) are simply ordinary stopped
Docker containers afterward — disable stops `k3s`/`cri-dockerd`, it does
not touch dockerd or anything dockerd already has.

**Node runtime, confirmed via `kubectl get nodes -o wide`:**
`CONTAINER-RUNTIME docker://29.7.1` — the cluster is provably running on
the same engine version as everything else, not a separate embedded one.

## Known gap this pass found (and fixed)

Kubernetes Service routing (`ClusterIP`, `NodePort`, `LoadBalancer`) did
not work at all before this pass, for every Service including the
cluster's own `kube-dns` — kube-proxy's `iptables-restore` failed
permanently with `unknown option "--xor-mark"` on every 30-second retry.
Nothing about the node or the API server showed this: nodes went Ready,
pods went Running, `docker build` + `IfNotPresent` worked, and the only
symptom was that a curl to a Service's ClusterIP or published port hung
forever.

Root cause: `scripts/mkinitramfs.sh` builds the initramfs on the Mac's
boot volume, which is APFS in its default case-**in**sensitive mode.
Alpine's `iptables` package ships both `usr/lib/xtables/libxt_MARK.so`
(the `MARK` jump target kube-proxy's rules use) and
`usr/lib/xtables/libxt_mark.so` (the unrelated `-m mark` *match* module)
in the same directory. Extracted onto a case-insensitive filesystem, the
second file silently overwrote the first — `tar` reported no error, the
initramfs built and booted fine, and the failure only surfaced minutes
later and two layers away. Fixed by staging the initramfs on a
just-in-time, case-sensitive APFS scratch volume (`hdiutil create -fs
"Case-sensitive APFS"`) instead of a plain `mktemp -d`. Verified after the
fix: both files are present in the built initramfs, kube-proxy's
`KUBE-SERVICES` chain populates real per-Service rules, and the curl in
"Why this shape" above actually returns the response over the
`LoadBalancer` Service it claims to.

This is a general fix, not a special case for these two filenames — it is
the same class of bug for any future package that ships two files whose
names differ only by case, and a plain `mktemp -d` staging directory on a
Mac cannot represent that regardless of which package hits it next.

## What is not covered

- **Streaming or workload-control paths.** The app's log inspector is a
  bounded non-follow snapshot only. `kubectl exec`, `kubectl attach`,
  `kubectl logs -f`, previous-container logs, workload edits, and workload
  deletion are not app features. The selected-Pod local port-forward above is
  a planned, bounded contract, not a current capability. `kubectl logs`
  (non-follow) and `kubectl describe` both work; the streaming/exec paths
  were not verified either way and no claim is made about them here.
- **Multi-node.** The node is fixed as `morbstack`; there is no join flow
  and none is planned — this is a local single-node cluster, not a
  cluster simulator.
- **`traefik` and `metrics-server`** are disabled by default (see "Why
  this shape") — `kubectl top` and ingress need an explicit
  `kubectl apply` for anyone who wants them. Without that, `kubectl top`
  fails with kubectl's own "Metrics API not available", which reads like a
  broken cluster rather than a documented default; `morb k8s status`/`morb
  k8s diagnose` say so explicitly once the cluster is ready, name the exact
  `kubectl apply` command that installs metrics-server, and point at
  `docker stats` for live CPU/memory in the meantime — every Pod is an
  ordinary container on the same shared Docker engine, so it already
  reports there (UX-20).

## See also

- [`protocol.md`](protocol.md) §3.4 — the vsock 2377 payload install wire
  protocol, including the `HAVE`/`PUT` handshake and why it is
  sha256-verified on both ends.
- [`roadmap.md`](roadmap.md) — milestone sequencing.
