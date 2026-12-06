<!-- FOR AI AGENTS - Human readability is a side effect, not a goal -->
<!-- Managed by agent: opencode | Last updated: 2026-12-06 | Last verified: 2026-12-06 -->

# AGENTS.md (cicd-tekton-pipelines-as-code)

Git-triggered CI: Pipelines-as-Code (v0.50.0) + GitHub App (personal org). PaC runs the `.tekton/pipelinerun.yaml` from each repo in the namespace of the Repository CR that matched the event. Repository CRs are owned by `tenant-platform` and live in tenant namespaces; PaC auto-configure is disabled, so the registry is the only way a repository becomes PaC-enabled. A PipelineRun can still override its run namespace with the `pipelinesascode.tekton.dev/target-namespace` annotation (a Repository CR must exist there, and it must pass the tenancy admission gate).

## Overview
Overview of this component — see `README.md` for prose.

## Setup (deploy & teardown)

| Task | Command |
|------|---------|
| Expose | `helmfile -l stage=expose-operator apply` |
| GitHub App webhook | Configure `https://pipelines-as-code.settleman.uk` in the GitHub App; no in-cluster relay |
| Repository CRs | `cd ../tenant-platform && helmfile -l stage=tenancy apply` (this component no longer renders Repository CRs) |
| GitHub App secret | `kubectl apply -f secrets/pipelines-as-code-github-secrets.yaml` (fill from example first) |
| Retire the old relay | `helm uninstall gosmee-client -n default` (only if upgrading from the gosmee era; the release is no longer in the helmfile) |

## Commands
Full command table lives in the Setup section; offline validation: `helm template <rel> ./charts/<name>` and `helm lint` via the alpine/helm container (see workspace root AGENTS.md).

## Key files

| File | Notes |
|------|-------|
| `kustomizations/upstream/pipelines-as-code-0.50.0.yaml` | upstream release manifest (refresh via documented curl in README) |
| `kustomizations/pipelines-as-code/patches/configmaps.yaml` | controller URL (`pipelines-as-code.settleman.uk`) + dashboard URL + **PaC settings**: `auto-configure-new-github-repo: "false"`, auto-configure templates deleted (`null`), `require-ok-to-test-sha`, retention (`default-max-keep-runs: "3"`, `max-keep-run-upper-limit: "10"`) |
| `charts/expose-pipelines-as-code/` | HTTPRoute `pipelines-as-code` -> `pipelines-as-code-controller:8080`, attached by `sectionName: https-pac` to the Istio gateway; TLS terminates at the Gateway |
| `charts/queued-run-reaper/` | CronJob (`*/5`, namespace `tekton-pipelines`) that cancels a queued PipelineRun (`state=queued` + `spec.status=PipelineRunPending`) once the token in its `pac-gitauth-*` Secret has expired; skips runs that already started, non-PaC runs and tokens of unknown lifetime |
| `secrets/pipelines-as-code-github-secrets.example.yaml` | GitHub App id/key/webhook placeholders; the webhook URL is configured in GitHub, not in the Secret |

## Conventions & rules

- Public edge: PaC is served by the Istio Gateway `istio-internal` (`https-pac` listener) through `charts/expose-pipelines-as-code` (HTTPRoute, no Ingress/Certificate). Cloudflare terminates public TLS at `https://pipelines-as-code.settleman.uk`; the tunnel (`home-cloudflare-tunnel`) forwards to the Gateway. Keep the hostname and `controller-url` identical — the GitHub App webhook depends on them.
- The gosmee relay is retired. Do not re-add `charts/gosmee-client` or the `stage=gosmee` release; the GitHub App webhook points directly at the public hostname. Uninstall any old release with `helm uninstall gosmee-client -n default` (the release is no longer in the helmfile).
- Repository CRs are owned by the `tenant-platform` registry (`../tenant-platform/values/tenants.yaml`), not by this component. Never add a Repository template here; the old `pipelines-as-code-repositories` chart and release were deleted in ticket #8.
- Auto-configure is disabled (`auto-configure-new-github-repo: "false"`). An unregistered owner that installs the App creates no namespace, Repository CR or PipelineRun. Do not re-enable it to onboard a repository — add a registry entry instead.
- The tenant-platform `ValidatingAdmissionPolicy` rejects a Repository whose `spec.url` owner does not match the namespace `home.cluster/tenant` label. Test changes with `../tenant-platform/tests/admission-checks.sh`.
- No `settings.policy` anywhere: PaC GitHub policies are TEAM slugs (org-only; on a personal account the team lookup 404s) and a set policy short-circuits the built-in ACL. Single-user repos rely on the built-in ACL (repo owner/collaborator/org member/push permissions); external whitelists go in a root `OWNERS` file (PaC reads `OWNERS` from the default branch, NOT `.tekton/OWNERS`).
- Per-run namespace override: `pipelinesascode.tekton.dev/target-namespace: "<ns>"` on the PipelineRun + a Repository CR for the repo in `<ns>` (add `<ns>` to the TektonConfig cluster-resolver allow-list too). In the tenancy model the run namespace is already the tenant namespace, so this is an exception path.
- Upstream manifest must be re-downloaded on bump, never edited in place.
- The webhook endpoint is public: PaC's HMAC validation of the webhook secret is the authentication boundary. If Cloudflare bot protection challenges GitHub deliveries, add a WAF skip rule for this hostname (runbook: `developer/docs/operations/cloudflare-domain-cutover.md`).
- The GitHub App `repository` event is now optional: it only matters for auto-configure, which is off. Keep `push`, `pull_request`, `check_run`, `check_suite`, `commit_comment` and `issue_comment`.
- Retention is deliberately two-layered: PaC keeps the 3 most recent runs per repository (`default-max-keep-runs`, raised per run up to 10 via `max-keep-runs`), and the Tekton pruner deletes anything finished over 24h. Per-run PVCs are owned by their PipelineRun, so deleting the run frees the PVC. Keep the default low enough for the 4-PVC build tier; raising it requires a tenant quota override.
- A queued run's Git token expires before it can start: PaC v0.50.0 mints the per-run `pac-gitauth-*` token when it creates the run and never refreshes it, so a run queued longer than the 1h GitHub App token lifetime can only fail at git-clone (and holds a `concurrency_limit` slot until then). `queued-run-reaper` cancels such runs every 5 minutes. It reads the token's `exp` claim (falling back to the Secret creation time plus `tokenTTLSeconds` for opaque `ghs_` tokens) and patches `spec.status: Cancelled`, annotating the run `home.cluster/queued-run-reaper=expired-git-auth-token`. Never broaden it to cancel started runs or tokens of unknown lifetime. Newer PaC refreshes queued tokens at release; if this component is upgraded, revisit the reaper because it would pre-empt that refresh.
- Cross-repo rules: workspace root `AGENTS.md`.

## Security
- No real secrets, keys, or kubeconfigs may be committed; `*.example.yaml` + `.gitignore` are the only allowed pattern.
- `queued-run-reaper` is the only workload that reads tenant Git tokens directly (cluster-wide Secret `get`); it needs the token's `exp` claim. Do not widen its RBAC to list/write Secrets.
- `<ingress-ip>`, `<your-github-org>`, `<region>`, `<user-pool-id>` are TODOs, not values to invent.
- Do not put Cloudflare Access in front of this hostname: GitHub webhooks cannot present an Access session. The webhook secret is the gate.

## Checklist
- [ ] helmfile chart paths / terragrunt sources resolve (no dangling `./charts/...`)
- [ ] YAML parses (`helm template` or a yaml lint)
- [ ] no Repository CR is rendered by this component (the registry owns them)
- [ ] auto-configure stays off and the template keys stay deleted
- [ ] `queued-run-reaper` RBAC stays `pipelineruns get/list/patch` + `secrets get` (no list/delete/write)
- [ ] no gosmee release or chart is reintroduced; the GitHub App webhook points at `https://pipelines-as-code.settleman.uk`
- [ ] No real secrets added (only `*.example.yaml`)
- [ ] No placeholder replaced with a fabricated value

## Examples
`cicd-tekton-operator` is the reference helmfile pattern; `tenant-platform` shows the registry-driven approach.

## When stuck
- For pipeline/auth issues: `developer/docs/cicd/pipelines/troubleshoot/` and the restricted wiki runbooks.
- Public edge: `kubectl -n cloudflared logs deploy/cloudflared`; `kubectl -n pipelines-as-code get httproute pipelines-as-code -o yaml`.
