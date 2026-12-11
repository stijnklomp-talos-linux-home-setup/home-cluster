<!-- FOR AI AGENTS - Human readability is a side effect, not a goal -->
<!-- Managed by agent: opencode | Last updated: 2026-12-11 -->

# AGENTS.md (home-git-lfs)

Day-0 platform service: LFSX 1.26.153 serves Git LFS objects for allowlisted
GitHub repositories from the NAS. Git history stays on GitHub; objects live on
a static NFS volume. Authentication is delegated to GitHub, and only the
repositories in `values/lfsx-values.yaml` are served.

## Overview
Overview of this component — see `README.md` for prose.

## Setup (deploy & teardown)

| Task | Command |
|------|---------|
| Prerequisite | `home-istio` edge Gateway applied: it owns the `git-lfs` namespace, the `https-lfs` listener and the `lfs.settleman.uk` SAN |
| Prerequisite (storage) | NAS export `/volume1/lfs` on `192.168.1.113`, NFSv4.1, read/write, `no_root_squash`, clients restricted to the four node IPs |
| Apply | `helmfile apply` (this dir) |
| Verify | `kubectl -n git-lfs get pod,pvc,pv`; `kubectl -n git-lfs exec deploy/lfsx -- wget -qO- localhost:8080/ready`; from the LAN `curl -sS https://lfs.settleman.uk/health` |
| Cleanup | `helmfile destroy` — objects survive (PV `Retain`, static claim, NAS untouched) |

## Commands
Full command table lives in the Setup section; offline validation: `helm lint ./charts/lfs-route`, `helm template lfs-route ./charts/lfs-route`, and `helm template lfsx ./charts/upstream/lfsx-1.26.153.tgz -f values/lfsx-values.yaml` via the alpine/helm container (see workspace root AGENTS.md).

## Key files

| File | Notes |
|------|-------|
| `charts/upstream/lfsx-1.26.153.tgz` | vendored with `helm pull oci://ghcr.io/ferrlabs/charts/lfsx --version 1.26.153`; OCI manifest digest `sha256:0d09131da3a8398ec564254378fa2cf487e127095a7cbd6c095fd5f5fda99208`, archive sha256 `df777a2e4c7f5c92306477438e99fb2ec7807dbd053a74a3d0275c0ab24270f0`; never edit in place |
| `values/lfsx-values.yaml` | public URL, GitHub auth, repo allowlist, 5 GiB object cap, `existingClaim: lfsx-data`, digest-pinned image |
| `kustomizations/lfs-storage/storage.yaml` | static PV `git-lfs-nfs` + PVC `lfsx-data`; `Retain`, `storageClassName: ""`, NFSv4.1 |
| `kustomizations/lfs-network/networkpolicy.yaml` | CiliumNetworkPolicy: gateway → 8080/HBONE 15008, DNS, GitHub 443 |
| `charts/lfs-route/` | HTTPRoute `git-lfs/lfs`; binds `https-lfs` by `sectionName`, 3600s timeout |
| `helmfile.yaml` | `lfsx` release with presync storage/network hooks, then `lfs-route`; `createNamespace: false` |

## Conventions & rules

- The `git-lfs` namespace is owned by `home-istio/kustomizations/edge-route-namespaces/namespaces.yaml`. Never create it here; two owners would let an apply prune the other's `istio.io/edge-route` label.
- One replica is structural: LFSX stages an upload and renames it into place, which is atomic on one filesystem and undefined across two. The chart refuses `replicaCount > 1` on a local volume.
- Storage is a static PV/PVC, not the NFS CSI driver. Keep `storageClassName: ""` and `persistentVolumeReclaimPolicy: Retain`; the objects are the only copy the cluster has.
- NFS must be v4.1 (Talos has no `rpc.statd` for v3) and `no_root_squash` (the kubelet chowns the mount for `fsGroup: 65532`). The node-IP allowlist is the control.
- Adding a repository is a reviewed commit to `auth.allowed`. No wildcards, `anonymousRead: false`.
- The host is LAN-only. Do not add it to `home-cloudflare-tunnel`'s `httpHosts` without treating it as a public-perimeter decision.
- Pin the image by digest; `config.publicUrl` must be the exact client-facing URL or every transfer fails after a successful batch negotiation.
- No Prometheus is installed: keep `podAnnotations: null` (an empty map would not clear the chart defaults) and `dashboard.enabled: false`.
- The Cilium policy selector must match the rendered pod labels (`app.kubernetes.io/name: lfsx`). A policy that selects nothing is silently useless.
- Cross-repo rules: workspace root `AGENTS.md`.

## Security
- No real secrets, keys, or kubeconfigs may be committed; `*.example.yaml` + `.gitignore` are the only allowed pattern.
- GitHub tokens are client-side only. The server stores no credentials; it forwards the presented token to `api.github.com`.
- The NAS address is LAN-only infrastructure data. Do not add public DNS, a tunnel host, or an internet-facing route without a new decision.

## Checklist
- [ ] helmfile chart paths resolve (no dangling `./charts/...`)
- [ ] `helm lint` / `helm template` pass for `charts/lfs-route` and the vendored LFSX chart
- [ ] vendored chart archive matches the recorded digest; no file in `charts/upstream/` was edited
- [ ] the CiliumNetworkPolicy selector matches the rendered Deployment labels
- [ ] no tenant namespace is created or labelled by this component
- [ ] no real secrets added (only `*.example.yaml`)
- [ ] no placeholder replaced with a fabricated value

## Examples
`home-metallb` is the reference helmfile pattern; `home-istio` shows the edge Gateway and the presync namespace hook.

## When stuck
- `kubectl -n git-lfs describe pod,pvc`; a `FailedMount` means the NAS export, the node-IP allowlist, or `no_root_squash`.
- If the pod is Ready but routes return 503, check the CiliumNetworkPolicy and that the Gateway listener exists.
- TLS errors from a LAN client usually mean the hosts entry or the re-issued `edge-tls`, not LFSX.
