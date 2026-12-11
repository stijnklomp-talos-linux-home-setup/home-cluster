# git-clone

`git-clone-v1`: clones a repository into the `output` workspace and reports
the checked-out commit. This is the tektoncd catalog task with the cluster's
UID 65532 / `restricted` security context and an optional Git LFS step.

## LFS support

The `lfs-pull` step runs after `clone`. It does nothing unless `lfsInclude` is
non-empty, so existing pipelines are unaffected.

| Param | Default | Meaning |
|-------|---------|---------|
| `lfsInclude` | `""` | Comma-separated patterns for `git lfs pull --include`. Empty fetches no objects. |
| `lfsImage` | `docker.io/alpine/git:2.47.2` | Image used for the LFS step. The default is a shell placeholder **without** `git-lfs`; set an image that carries it before setting `lfsInclude`. |

The image is a param on purpose. No maintained distroless image carries
`git-lfs`, `apk add` needs root, and the pod runs under `restricted`. Do not
invent a tag. When CI is unblocked, evaluate either a repository-built image
from a two-line `Dockerfile` or an upstream image verified to run as non-root
with `git-lfs` present.

A PipelineRun that wants objects sets both params:

```yaml
params:
  - name: lfsImage
    value: registry.example.com/ci/git-lfs:<digest-or-tag>
  - name: lfsInclude
    value: "assets/sprites/**"
```

The step copies the `basic-auth` workspace into `$HOME` exactly like `clone`,
so the same credentials authenticate the LFS endpoint.

## Enabling LFS in CI is blocked today

Tenant namespaces cannot resolve `lfs.settleman.uk` and their egress policy
does not allow `istio-ingress` or the LAN. Setting `lfsInclude` before that
decision is made fails with a pointer to
`developer/docs/operations/git-lfs-nas-plan.md` section 9. Do not relax the
tenant policy to work around it.

## Notes

- `git lfs pull --include` takes a comma-separated pattern list.
- `actions/checkout` with `lfs: true` **ignores `.lfsconfig`**; the equivalent
  for GitHub Actions is an explicit `git lfs pull` step. That is a change in
  each asset repository, not in this chart.
- The step runs as UID/GID 65532 with no capabilities, like every other step
  in this catalog.
