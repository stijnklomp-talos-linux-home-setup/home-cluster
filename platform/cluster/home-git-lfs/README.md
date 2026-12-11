# Git LFS storage

## What this is

Large assets for GitHub repositories live on the NAS; git history stays on
GitHub. A single LFSX 1.26.153 pod answers the Git LFS batch API, delegates
every permission check to GitHub, and stores objects as content-addressed
files on a static NFS volume.

GitHub bills LFS storage and bandwidth separately from the plan. Moving the
objects to a disk that is already on the LAN removes that meter without moving
the repository itself.

## How a request flows

```text
git (workstation)
  │  lfs.settleman.uk → /etc/hosts → 192.168.1.200
  ▼
istio-internal Gateway (istio-ingress, TLS terminated, edge-tls)
  │  https-lfs listener, sectionName https-lfs
  ▼
HTTPRoute lfs (namespace git-lfs)
  ▼
lfsx pod (uid 65532) ── egress 443 ──▶ api.github.com   (permission check, 60s cache)
  │  /var/lib/lfsx  (content-addressed <sha256> objects)
  ▼
PVC lfsx-data ──▶ PV git-lfs-nfs ──▶ NFSv4.1 ──▶ NAS 192.168.1.113:/volume1/lfs
```

The client presents the same GitHub token it would clone with. LFSX asks the
forge what that token may do; a revoked token stops working here on the next
cache miss. There is no second account list and no write path that skips the
forge.

The route has a 3600-second request timeout. Envoy's 15-second default would
kill the first large transfer halfway through, after the batch request had
already succeeded.

## Deploy

Apply the edge Gateway first (`home-istio`, `helmfile-edge.yaml.gotmpl`): it
creates the `git-lfs` namespace with its `istio.io/edge-route` label, the
`https-lfs` listener, and the `lfs.settleman.uk` SAN on `edge-tls`. Then:

```sh
cd platform/cluster/home-git-lfs
helmfile apply
```

Two presync hooks apply raw manifests that Helm does not own: the static PV
and PVC (`git-lfs-nfs` / `lfsx-data`) and the CiliumNetworkPolicy. The first
pull of the LFSX image is the slow part; the release timeout is 15 minutes.

The chart runs one replica. An upload is staged and renamed into place, which
is atomic on one filesystem and undefined across two; the chart refuses
`replicaCount > 1` on a local volume, and the claim is `ReadWriteOnce`.

## Enable a repository

Add the repository to `auth.allowed` in `values/lfsx-values.yaml` and apply.
The list is the approval gate: a repository that is not in it gets a 404 on
every request, and there are no wildcards.

Then commit a `.lfsconfig` in that repository:

```ini
[lfs]
	url = https://lfs.settleman.uk/lost-video-game/lost-video-game
```

The last two path segments are the org and repo and scope the storage.

## Client setup

1. Install LFS **before** cloning:

   ```sh
   git lfs install
   ```

   Without it the clone succeeds and every asset is a 130-byte pointer file.

2. Add the hosts entry. There is no LAN DNS for this name:

   ```text
   192.168.1.200 lfs.settleman.uk
   ```

3. Store a GitHub token for the host (a classic PAT with `repo` scope). One
   token per device, so a lost machine is one revocation:

   ```sh
   git config --global credential.https://lfs.settleman.uk.username git
   printf 'protocol=https\nhost=lfs.settleman.uk\nusername=git\npassword=%s\n' "$TOKEN" \
     | git credential approve
   ```

   `credential approve` writes through the configured helper; with the default
   `store` that is plaintext in `~/.git-credentials`. Prefer `libsecret` on
   Linux or `osxkeychain` on macOS.

## Operate

`/health` says the process is alive. `/ready` says the storage is writable: it
writes and removes a probe file, so a NAS reboot takes the pod `NotReady`
instead of serving corrupt data into an in-flight transfer.

Objects are stored under `<prefix>/<oid>` as content-addressed files. A future
server change is a redeploy, not a migration.

There is no Prometheus in this cluster, so `/metrics` is not scraped.

## Not backed up by the cluster

The cluster does not back these objects up. Longhorn has no backup target and
nothing else in the cluster holds a copy. Durability is the NAS: RAID 6 plus
Btrfs snapshots, and the operator's manual offsite copy.

The PV is `Retain`, so deleting the release, the PVC, or the namespace never
deletes the objects on the NAS.

## Known limitations

- Outside the LAN the name does not resolve and there is no tunnel route. That
  is deliberate; public access is a separate decision.
- Contributors need `git lfs install` and a hosts entry. A missing install
  produces pointer files, not an error.
- `git lfs lock` is answered here, not by GitHub.
- GitHub's UI does not render objects stored here.
- CI does not pull these objects yet; tenant egress cannot reach the gateway.
  See `developer/docs/operations/git-lfs-nas-plan.md` section 9.
- One replica, no metrics consumer, no backup target.

## Recover

The objects are files under `/volume1/lfs` on the NAS. Copy that directory to
restore them elsewhere; the layout is content-addressed and does not depend on
this deployment.

To rebuild the serving side, reapply the edge Gateway and then `helmfile
apply` in this directory. The static PV binds to the existing export, so the
server comes back with the objects it had.
