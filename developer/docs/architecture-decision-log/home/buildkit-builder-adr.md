# BuildKit builders are a platform service, one per tenant

## Status

Accepted (2026-12-12). Spec: [tenancy spec](../../cicd/pipelines/tenancy/spec.md).
Task: `developer/pipelines/charts/buildkit-build`. Component:
`platform/cicd/cicd-buildkit`.

## Context

The shared catalog builds images with `build-push-v1`, a rootless Buildah task
under Pod Security `restricted`. That design works for images whose layers are
all UID/GID 0 (`scratch`, distroless), but it cannot extract a normal base image:
with a single-UID mapping, a layer file owned by `0:42` (for example
`/etc/shadow` in `alpine`) fails at extraction. The limitation is documented in
`developer/pipelines/charts/docker-build-publish/README.md`.

The `lost-video-game` release Dockerfile needs more than a fixed Buildah:

- `# syntax=docker/dockerfile:1` (an external frontend image)
- `RUN --mount=type=cache` for the Cargo registry, target directory and xwin
- multi-stage `--target`
- `FROM scratch AS export-*` with `--output type=local`, i.e. the
  `docker build --output` folder export

Those are BuildKit features. A Docker daemon is not required and would be a
worse fit: it is stateful, needs privileged mode, and its local export is not
the primitive the Dockerfile is written against.

The tenancy model (see [pac-tenancy-adr.md](./pac-tenancy-adr.md)) keeps every
tenant namespace at Pod Security `restricted` and forbids privileged pods, host
namespaces and hostPath there. BuildKit needs mount/overlay/cgroup privileges,
so it cannot run inside a tenant namespace without weakening that guarantee for
every build tenant.

Kubernetes 1.36 makes user namespaces stable. A pod with `hostUsers: false`
runs as root **inside its own user namespace**, with capabilities that are void
outside it, and Pod Security relaxes `runAsUser`/`runAsNonRoot` for such pods.

## Decision

- Run a **per-tenant BuildKit daemon** in a platform-owned `tekton-builders`
  namespace, as a single-replica Deployment with `hostUsers: false` and
  `privileged: true`. Privilege is scoped to the pod user namespace, not the
  node.
- Keep tenant namespaces `restricted`. A shared task,
  `buildkit-build-v1`, runs as UID 65532 in the tenant namespace, streams the
  build context to the builder over gRPC (`buildctl`, TCP 1234) and writes the
  local export back to the tenant workspace. No tenant PVC is mounted into the
  builder.
- Give each builder a Longhorn cache PVC (`buildkit-<namespace>-cache`, 100Gi by
  default) and a BuildKit GC policy that keeps `exec.cachemount` for 30 days.
  The stock policy prunes cache mounts after 48h.
- Derive the builder list from the existing tenant registry: a tenant opts in
  with a `buildkit` block in `platform/cicd/tenant-platform/values/tenants.yaml`.
  The registry remains the only tenant list.
- Network: the builder accepts gRPC only from its own tenant namespace (plus
  host probes), and has DNS + internet egress only. No Kubernetes API, no
  RFC1918/LAN, no ServiceAccount token.
- Constrain the privileged namespace with a `ValidatingAdmissionPolicy`
  (`failurePolicy: Fail`): a pod there must be the pinned buildkitd image, set
  `hostUsers: false`, `automountServiceAccountToken: false`, use a
  `buildkit-*` ServiceAccount, have one container, and mount no hostPath.
- Leave `build-push-v1` unchanged. Image pushes stay on Buildah until a
  separate change moves them.

## Rationale

| Alternative | Why it lost |
|---|---|
| **User-namespace policy inside each tenant namespace** | Least machinery, but replaces `restricted` with a custom policy for every build tenant. One policy mistake affects all of them; the tenant namespace is the tenancy boundary, and it should stay a one-line PSA guarantee. |
| **Dedicated `<tenant>-build` namespace** | Keeps the run namespace restricted, but duplicates the SA/quota/netpol/npmrc and changes the PaC target-namespace model for every build. More moving parts than one platform namespace. |
| **Privileged DinD sidecar per PipelineRun** | Literally violates the "no privileged pods in tenant namespaces" rule and puts a daemon with a tenant-controlled context next to tenant secrets. |
| **External builder host/VM** | Strongest isolation, but a new machine to provision, patch, back up and secure, for one build consumer. |
| **Keep Buildah and rewrite the Dockerfile** | Throws away `--mount=type=cache` and the local export, and still cannot build a normal multi-UID base image. |
| **Single shared builder** | Cheaper, but cache mounts, build containers and any future registry credentials would be shared across tenants. A per-tenant worker keeps the blast radius at one tenant. |

`hostUsers: false` is what makes the privileged builder acceptable: root inside
the pod cannot touch host processes, host files or other pods' user namespaces.
The VAP narrows the namespace to exactly one known pod, so the `privileged` PSA
label cannot be used to run anything else.

## Consequences

Easier:

- Normal base images build; the `0:42` layer-extraction failure is gone.
- `# syntax=`, cache mounts, targets and local export behave as they do with
  `docker build --output`.
- Release builds reuse the Cargo/xwin cache across PipelineRuns for a month.
- Tenant namespaces keep `restricted`; the privileged surface is one platform
  namespace with an admission policy.

Harder:

- `tekton-builders` is a new privileged namespace. It must be reviewed like
  `kube-system`, not like an app namespace.
- One builder per tenant: a 100Gi Longhorn volume and ~1 CPU/2Gi reserved per
  tenant. The cache is a cache; deleting the registry entry deletes it.
- BuildKit gRPC is plain TCP inside the cluster. A `RUN` container in the
  builder can reach `127.0.0.1:1234` and call the API; it is the tenant's own
  code on the tenant's own builder, with no credentials mounted. mTLS is a
  possible follow-up.
- The builder cannot use cgroup controllers inside the user namespace
  (`mkdir /sys/fs/cgroup/init: permission denied`). Build parallelism is
  therefore bounded by the container limit, not by BuildKit's cgroup setup.
- The 3h PipelineRun cap still applies. A cold Linux + Windows release may need
  splitting per platform.
- LFS pull and artifact publishing remain open (see below).

## Verification (2026-12-12, live on `home-cluster-1`)

- `moby/buildkit:v0.35.2` started on the CI node with `hostUsers: false`,
  `privileged: true`, the Longhorn cache PVC and the **overlayfs** snapshotter
  inside the user namespace.
- A synthetic `alpine:3.22` build with `# syntax=docker/dockerfile:1`, a
  `0:42 /etc/shadow` file, a `RUN --mount=type=cache` and a
  `FROM scratch AS export` stage exported `hello.txt` into the tenant workspace
  as UID 65532.
- A second identical run was fully `CACHED`, proving the builder cache survives
  PipelineRuns and pods.
- Negative checks: a privileged pod in `lost-video-game` is rejected by PSA; a
  wrong-image pod and a `hostUsers: true` pod in `tekton-builders` are rejected
  by the VAP; the builder cannot reach the API server (`10.96.0.1`) or the LAN,
  but resolves DNS and reaches the internet.

## Open items

- CI LFS pull and generated assets: blocked by
  `developer/docs/operations/git-lfs-nas-plan.md` §9.
- Uploading `builds/release/<platform>/` to a GitHub Release: needs a token and
  a security decision for a `build` tenant.
- Moving `build-push-v1` image pushes onto the same builder: separate change.
- mTLS on the BuildKit gRPC port: not needed while only one tenant namespace
  can reach it; revisit if the builder becomes multi-consumer.
