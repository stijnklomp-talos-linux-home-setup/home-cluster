# buildkit-build

`buildkit-build-v1` builds a Dockerfile on a **platform-owned, per-tenant
BuildKit daemon** and writes the result back to the source workspace. It is the
task for release artifacts and for Dockerfiles that need real BuildKit:

- `# syntax=docker/dockerfile:1`
- `RUN --mount=type=cache`
- multi-stage `--target`
- `FROM scratch AS export-*` + `--output type=local` (the equivalent of
  `docker build --output`)

The task step runs under Pod Security `restricted` (UID 65532, no
capabilities). Only the builder in `tekton-builders` is privileged, and it is
confined to a pod user namespace (`hostUsers: false`). See
[`platform/cicd/cicd-buildkit`](../../../../platform/cicd/cicd-buildkit) and the
[ADR](../../../../developer/docs/architecture-decision-log/home/buildkit-builder-adr.md).

## When to use this instead of `build-push-v1`

| Need | Task |
|------|------|
| Push an image to a registry | `build-push-v1` (rootless Buildah) |
| Build normal multi-UID base images | `buildkit-build-v1` |
| `RUN --mount=type=cache`, `# syntax=`, local export | `buildkit-build-v1` |
| Release folder (`docker build --output`) | `buildkit-build-v1` |

`build-push-v1` remains the image-push path. The two tasks coexist; a future
change may move image pushes to the same builder.

## Prerequisites

1. The tenant has a `buildkit` block in
   `platform/cicd/tenant-platform/values/tenants.yaml` and `cicd-buildkit` is
   applied. That creates `buildkit-<namespace>` in `tekton-builders` and the
   tenant's egress allowance.
2. The PipelineRun sets `fsGroup: 65532` (and `fsGroupChangePolicy:
   OnRootMismatch`) so the exported files can be written to the workspace.
3. `BUILDER_ADDR` points at the tenant's own builder:
   `tcp://buildkit-<namespace>.tekton-builders.svc.cluster.local:1234`.

## Params

| Param | Default | Meaning |
|-------|---------|---------|
| `BUILDER_ADDR` | — (required) | gRPC address of the tenant's builder |
| `DOCKERFILE` | `Dockerfile` | Dockerfile path, relative to `source` |
| `CONTEXT` | `.` | Build context, relative to `source` |
| `TARGET` | `""` | Target stage; empty builds the final stage |
| `OUTPUT` | — (required) | Export directory, relative to `source`; must be a subdirectory |
| `BUILD_ARGS` | `""` | `KEY=VALUE`, one per line → `--opt build-arg:KEY=VALUE` |
| `EXTRA_ARGS` | `""` | Raw `buildctl` arguments, one per line |

`BUILD_ARGS` and `EXTRA_ARGS` are **strings**, one entry per line, not arrays:
the client image is Alpine and has no bash, so the step is POSIX sh. This also
avoids Tekton's array-in-script limitation.

`OUTPUT` is created and its previous contents are removed by the exporter
(`mode=delete`). It must not be the workspace root, and paths may not contain
`..`.

## Example

See [`usage-examples/v1/release-build-pipelinerun.yaml`](./usage-examples/v1/release-build-pipelinerun.yaml).
The short version:

```yaml
params:
  - name: BUILDER_ADDR
    value: tcp://buildkit-lost-video-game.tekton-builders.svc.cluster.local:1234
  - name: DOCKERFILE
    value: docker/Dockerfile.release
  - name: TARGET
    value: export-linux
  - name: OUTPUT
    value: builds/release/linux-x86_64
  - name: BUILD_ARGS
    value: |
      RUST_VERSION=1.99.1
workspaces:
  - name: source
    workspace: source
```

## Cache

`RUN --mount=type=cache` data lives on the builder's Longhorn cache PVC
(`buildkit-<namespace>-cache`), not in the tenant namespace, so it survives
PipelineRuns and does not count against the tenant storage quota. The builder
config keeps `exec.cachemount` for 30 days (the stock BuildKit policy prunes it
after 48h).

The context is streamed from the task pod to the builder; no tenant PVC is
mounted into the builder.

## Limits

- **No image push.** Use `build-push-v1` (or add a push exporter later).
- **3h per PipelineRun.** The cluster rejects longer runs. A cold Linux + Windows
  release in one PipelineRun may exceed it; split per platform if needed.
- **LFS and publishing are out of scope.** The release Dockerfile expects
  generated assets; CI LFS pull is still blocked by the open egress decision in
  `developer/docs/operations/git-lfs-nas-plan.md` §9, and uploading the artifact
  to a GitHub Release needs a token decision for a `build` tenant.

## Troubleshooting

- **`connection refused` / `no route to host` to the builder**: the builder is
  not ready (`kubectl -n tekton-builders get pods`), or the tenant is missing
  the `buildkit` block / egress rule. Apply `tenant-platform`, then
  `cicd-buildkit`.
- **`failed to mount ... idmap` / builder CrashLoopBackOff**: the node's
  filesystem or container runtime does not support idmapped mounts for a pod
  volume. Check `kubectl -n tekton-builders describe pod`; the builder needs
  Linux 6.3+ with xfs/ext4/tmpfs. Longhorn's xfs volumes are supported.
- **Every build is cold**: the builder cache PVC was recreated (registry entry
  removed) or GC pruned it. Check the cache PVC exists and the GC policy in the
  `buildkit-<namespace>-config` ConfigMap.
- **`permission denied` writing the export**: the PipelineRun is missing
  `fsGroup: 65532`.
- **`OUTPUT must be a subdirectory`**: pass a path like `builds/release/linux`,
  not `.` or an absolute path.
