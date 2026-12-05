# CI/CD Tekton Pipelines as Code

Git-triggered CI via Pipelines-as-Code (v0.50.0) + a GitHub App in the
personal org. GitHub webhooks reach the controller directly through the
public Cloudflare Tunnel at `https://pipelines-as-code.settleman.uk`; the
gosmee relay is retired.

## Prerequisites

- Cluster up, connected via Pinniped kubeconfig.
- Tekton Operator installed first (`cicd-tekton-operator`).
- Public edge reachable through the Istio Gateway and the Cloudflare Tunnel
  (`https://pipelines-as-code.settleman.uk`; see `home-cloudflare-tunnel`).

## Download upstreams

Already vendored in `kustomizations/upstream/`. To refresh:

```sh
curl -L -o ./kustomizations/upstream/pipelines-as-code-0.50.0.yaml https://github.com/openshift-pipelines/pipelines-as-code/releases/download/v0.50.0/release.k8s.yaml
```

## GitHub App

1. Create/verify the GitHub App in the personal org (`https://github.com/apps/pac-talos-linux-home-setup`):
   - Webhook URL = `https://pipelines-as-code.settleman.uk`
   - Repository permissions: Checks `Read & Write`, Contents `Read & Write`, Issues `Read & Write`, Metadata `Read-only`, Pull requests `Read & Write`; Organization: Members `Read-only`
   - Events: `check_run`, `check_suite`, `commit_comment`, `issue_comment`, `pull_request`, `push`; `repository` is optional now that auto-configure is off.
2. Copy `secrets/pipelines-as-code-github-secrets.example.yaml` → `secrets/pipelines-as-code-github-secrets.yaml` and fill in the app id, webhook secret and the app's private key.
3. Install the App on the org (and any other account/org that should run CI).

The webhook endpoint is public, so PaC relies on the webhook secret (HMAC) to
authenticate every delivery. Do not disable that check. If Cloudflare's bot
protection challenges GitHub's deliveries, add a WAF skip rule for this
hostname (see the domain-cutover runbook).

## Run namespace

Every PipelineRun runs in the namespace of the Repository CR that matched the
event. Repository CRs are created by `tenant-platform` in the tenant namespace
(e.g. `stijnklomp-lave`), so that namespace is the run namespace. It holds the
tenant's `tekton-bot` service account, `npm-npmrc` ConfigMap and secrets;
shared Tasks and Pipelines stay in `tekton-pipelines` and are resolved through
the cluster resolver. A PipelineRun can still override its run namespace with
the `pipelinesascode.tekton.dev/target-namespace: "<ns>"` annotation; PaC then
looks up the Repository CR in `<ns>` (it must exist there, pass the admission
gate) and `<ns>` must be in the TektonConfig cluster-resolver allow-list.

The old single-namespace path (`tekton-pipelines`) is retired: the
`pipelines-as-code-repositories` chart and release are gone (chart deleted in
ticket #8, release uninstalled), and the admission gate rejects Repository CRs
in namespaces without a `home.cluster/tenant` label. `tekton-pipelines` holds
shared Tasks/Pipelines and Tekton configuration only. Do not re-add the chart
or release.

## Auto-configure

Auto-configure is **off** (`auto-configure-new-github-repo: "false"` in
`kustomizations/pipelines-as-code/patches/configmaps.yaml`, and the
`auto-configure-repo-*` template keys are deleted from the live ConfigMap).
Installing the GitHub App on an unregistered owner creates no namespace, no
Repository CR and no PipelineRun.

The tenant registry is the only way a repository becomes PaC-enabled:

```sh
cd ../tenant-platform
helmfile -l stage=tenancy apply
```

Authorization uses the built-in ACL (repo owner/collaborator/org member/push
permissions) plus an optional root `OWNERS` file — no `settings.policy` is set
(GitHub policy entries are team slugs, org-only, and a set policy
short-circuits the built-in ACL). A Repository CR whose `spec.url` owner does
not match the tenant namespace label is denied by the
`tenant-platform-repository-owner` ValidatingAdmissionPolicy (defense-in-depth;
the registry is the primary control).

## Retention

PaC keeps only the 3 most recent PipelineRuns per repository
(`default-max-keep-runs: "3"`); a repository can raise that with
`pipelinesascode.tekton.dev/max-keep-runs`, capped at 10 by
`max-keep-run-upper-limit`. Each run owns its `volumeClaimTemplate` PVCs, so
deleting the run frees the PVC and its Longhorn volume. The Tekton pruner (24h)
still removes finished manual runs and is the time-based backstop. Keep the
default at or below the smallest tenant PVC quota (the build tier allows 4); a
higher per-repository limit needs a tenant quota override. See
`developer/docs/cicd/pipelines/retention/README.md`.

## Deploy

```sh
kubectl apply -f secrets/pipelines-as-code-github-secrets.yaml

helmfile -l stage=expose-operator apply
```

Repository CRs are not rendered by this component; apply the tenant registry:

```sh
cd ../tenant-platform && helmfile -l stage=tenancy apply
```

If you are upgrading from the gosmee era, uninstall the old relay once the
GitHub App webhook points at the domain. The release is no longer in the
helmfile, so use Helm directly:

```sh
helm uninstall gosmee-client -n default
```

## Cleanup

```sh
helmfile -l stage=expose-operator destroy
helmfile -l stage=operator destroy

kubectl delete -f secrets/pipelines-as-code-github-secrets.yaml

kubectl delete namespace pipelines-as-code
```

Deleting the PaC namespace also deletes any global Repository CR (none exists
in this cluster today); tenant Repository CRs live in tenant namespaces and
are removed with `tenant-platform` (or the pruner).

## Domain cutover

The public hostname is `pipelines-as-code.settleman.uk`; TLS terminates at
Cloudflare's edge and the tunnel forwards to the Istio Gateway listener
`https-pac`. The old gosmee relay (`hook.pipelinesascode.com`) and the
`pipelines-as-code.<lb-ip>` host are retired. The full cutover
sequence is in
`developer/docs/operations/cloudflare-domain-cutover.md`.
