# Retention

Cheat sheet: how long pipeline runs and their data stick around.

| Item | Retained | Notes |
|------|----------|-------|
| PipelineRun / TaskRun | ~24h, or the most recent N PaC runs (default 3, max 10), whichever comes first | visible in the Tekton Dashboard / `kubectl` until pruned |
| Logs | same as the run | read from the run's pods; nothing is archived, so copy a log out if you need it longer |
| Per-run workspace PVC | same as the run | e.g. the cloned source; owned by the run, so deleted with it |
| Deploy tenant PVC (`home-terraform-plans`) | volume: indefinite · plan files: cleaned automatically | lives in the deploy tenant namespace; one plan+apply pair at a time (RWO); removed after a successful apply, never-applied plans swept after ~30 days |
| BuildKit builder cache PVC (`tekton-builders`) | volume: indefinite · cache mounts: 30 days | platform storage, not tenant storage; survives runs and pods; deleted when the tenant's `buildkit` block is removed; BuildKit GC prunes `exec.cachemount` after 30 days |

**Rules of thumb**

- A run can disappear before a day if newer runs push it past the repository's count limit — export anything you need before it falls off.
- Terraform plan → apply: the plan file outlives the plan run (it's on the shared PVC), so the apply can run later; a failed apply keeps its plan for debugging.

## Cleanup mechanism

- **PaC count limit:** a PipelineRun without a `pipelinesascode.tekton.dev/max-keep-runs` annotation keeps only the 3 most recent runs per repository (`default-max-keep-runs` in the PaC ConfigMap); a repository may raise it up to 10 (`max-keep-run-upper-limit`), or a tenant may raise its PVC quota to match. This is what stops frequent pushes from accumulating one PVC per run.
- **Tekton time limit:** a Tekton pruner deletes finished PipelineRuns/TaskRuns older than 24h, hourly (TektonConfig `pruner`). It also catches manual (non-PaC) runs.
- Per-run PVCs are owned by their run, so Kubernetes deletes them with it; Longhorn reclaims the storage. Do not delete the PVC first: while a run's pods still reference it, `pvc-protection` keeps it `Terminating`, so delete the run (or its pods) instead.
- **Queued-run reaper:** `queued-run-reaper` (CronJob in `tekton-pipelines`, every 5 minutes) cancels a PipelineRun that is still queued (`pipelinesascode.tekton.dev/state=queued` + `spec.status=PipelineRunPending`) once its per-run Git token has expired, so a run that can no longer clone does not hold a concurrency slot. Such runs show as `Cancelled` with the `home.cluster/queued-run-reaper=expired-git-auth-token` annotation.
- Terraform plans: the apply task deletes the plan after a successful apply, and a nightly CronJob sweeps plan files older than 30 days that were never applied. The deploy tenant's volume itself is chart-managed and never pruned.
- Logs only live with the run's pods — Tekton Results is disabled, so there is no log archive.
