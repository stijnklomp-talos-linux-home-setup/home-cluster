# Troubleshoot

- PaC tenancy (tenant namespaces, Repository admission, Cilium policy): see the [tenancy runbook](../tenancy/runbook.md#troubleshooting).
- PipelineRun stuck in `ResolvingTaskRef`: resolver blocked namespace — check TektonConfig `cluster-resolver-config` allow-list.
- A PipelineRun stays `Pending`/queued under a Repository `concurrency_limit`: PaC mints its per-run `pac-gitauth-*` token at creation and does not refresh it, so a run queued longer than the 1h GitHub App token lifetime can only fail at git-clone. `queued-run-reaper` (CronJob in `tekton-pipelines`) cancels it within ~5 minutes with the `home.cluster/queued-run-reaper=expired-git-auth-token` annotation. If runs keep getting reaped, the predecessor is overrunning its slot (or `concurrencyLimit` is too low), not the reaper.
- PipelineRun/TaskRun rejected at creation with `Tekton run timeout must be greater than 0s and at most 3h`: the cluster-wide `tekton-run-timeout-cap` admission policy (`cicd-tekton-operator`) rejects `spec.timeouts.pipeline`/`spec.timeout` above 3h and `0`. There is no per-run override; ask for a *shorter* timeout or split the work. Runs that set no timeout default to 3h (`default-timeout-minutes: 180`).
- A run that ends with reason `PipelineRunTimeout`/`TaskRunTimeout` hit the 3h cap (or a shorter timeout it declared). Make the pipeline fit in 3h or split it; raising the timeout is rejected.
- TaskRun pods pending: `kubectl describe pod -n <ns> -l tekton.dev/task=<task>`; check PVC/PV binding (`kubectl get pvc -A`), the `longhorn` StorageClass, and node taints.
- oauth2-proxy login loop: check `oauth2-proxy-secret` values (client-id/secret, cookie-secret) and that the Cognito app client's callback URLs match the ingress host.
- Pinniped `helm upgrade` re-run needed after first install (CA secret lookup — see `home-sso-auth-rbac` README).
- Plan apply fails with "Plan file not found": plan and apply must reference the same `plan-key` result.