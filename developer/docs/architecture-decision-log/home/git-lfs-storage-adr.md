# Git LFS objects live on the NAS, not GitHub

## Status

Accepted (2026-12-10)

## Context

A private, asset-heavy repository (`lost-video-game/lost-video-game`) will
carry large binary assets. GitHub bills LFS storage and bandwidth separately
from the plan, so keeping the objects there turns the repository into a
recurring cloud cost.

A NAS is already on the LAN, has free SATA bays, and will hold nothing else.
The cluster is LAN-first: services are exposed on the internal Istio Gateway,
and public access is a deliberate, separately reviewed change. The git history
stays on GitHub; only the object bytes need another home.

## Decision

- Run **LFSX 1.26.153** in the cluster, in the `git-lfs` namespace, as one
  replica with a digest-pinned image.
- Store objects on the NAS through a **static PV/PVC** over NFSv4.1
  (`/volume1/lfs`), `Retain`, `no_root_squash`, restricted to the four node
  addresses.
- Delegate authentication to GitHub. The client presents its GitHub token;
  LFSX asks the forge what that token may do, caches the answer for 60 seconds,
  and keeps no account list.
- Admit repositories through an **explicit allowlist** in
  `platform/cluster/home-git-lfs/values/lfsx-values.yaml`, default deny, no
  wildcards, `anonymousRead: false`.
- Expose the service on the existing `istio-internal` Gateway through a new
  `https-lfs` listener and an `HTTPRoute` with a 3600-second timeout, but **do
  not** add a Cloudflare Tunnel route. The endpoint is LAN-only for now.
- Add the CI pull mechanism in an inert form (empty include list), and enable
  it only after the egress decision recorded in
  `developer/docs/operations/git-lfs-nas-plan.md` section 9.

## Rationale

| Alternative | Why it lost |
|---|---|
| **GitHub LFS** | Metered storage and bandwidth; it is the cost this decision removes. |
| **Giftless** | No release since 2024, owns a WSGI deployment, and has no first-class forge delegation. |
| **Rudolfs** | No authentication, and its batch response claims transfers are pre-authenticated, which breaks behind a proxy. |
| **Forgejo/Gitea** | An LFS endpoint only serves repositories the forge itself hosts; a read-only mirror cannot accept object pushes. |
| **NFS CSI driver** | One volume for one consumer. A provisioner adds a controller and a node DaemonSet to upgrade for no benefit. |
| **Longhorn** | The objects would consume cluster storage that is not designed or backed up as an asset store, and the NAS bays would stay empty. |

LFSX is the only candidate that delegates auth to GitHub, ships as a single
binary with no database, publishes a Helm chart, and stores objects
content-addressed. That last property is also the hedge against the project
being young: the files are portable, the image is pinned by digest, and moving
to another server is a redeploy rather than a data migration.

## Consequences

Easier:

- No LFS meter. Capacity is one disk the operator already owns.
- Revoking a token on GitHub revokes access here on the next cache miss.
- Adding a repository is a reviewed commit to `auth.allowed`, not a new
  account or a new server.
- Git history and pointers stay on GitHub, so the repository remains cloneable
  and reviewable in the usual way.

Harder:

- The assets are not publicly cloneable; outside the LAN the name does not
  resolve. Public access needs a tunnel host and a new decision.
- Contributors must run `git lfs install` before cloning and add a hosts entry
  for `lfs.settleman.uk`.
- `git lfs lock` is answered by LFSX, not GitHub, so GitHub's UI no longer
  shows locks.
- One replica is structural: uploads are staged and renamed into place, which
  is atomic on one filesystem and undefined across two.
- Authentication requires `api.github.com` to be reachable from the pod.
- CI cannot pull the objects until the tenant egress and name-resolution
  decision is made.
- The cluster does not back the objects up. Durability is the NAS (RAID 6,
  Btrfs snapshots) plus the operator's offsite copy.
