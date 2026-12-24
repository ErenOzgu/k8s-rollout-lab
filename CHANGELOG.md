# Changelog

Format: [Keep a Changelog](https://keepachangelog.com/), versions follow [SemVer](https://semver.org/).

## Unreleased

### Added
- A control for the node drain: `tests/control-pdb.sh` drains a node of the prod overlay without its PodDisruptionBudget
  and requires the ready count to fall below two, and `tests/e2e.sh` now requires that the drain with the budget never
  left fewer than two pods ready (sampled every 0.2 s). The requests lost without the budget are measured and reported.
- `make control-pdb`, and the new overlay is rendered and validated by the manifests job.

## 0.3.0 - 2026-12-03

### Added
- A `startupProbe` (40 s for `/healthz` to answer) in the Deployment. The cluster test builds two pods from the pod
  template with a 25 s start delay: the one with the startup probe becomes ready with no restart, the one without it is
  restarted by the liveness probe.

### Changed
- The control experiment also removes the startup probe: it holds a pod back until `/healthz` answers, which
  hid the missing readiness probe and made the control drop no requests.
- The liveness probe is stricter now that the startup probe covers slow starts: every 5 s, three failures (it was every
  10 s with a 5 s initial delay).

## 0.2.0 - 2026-11-12

### Added
- `/slow?ms=` on the service (0 to 60000 ms), a request that takes as long as it is told to. A cluster test sends a
  9 s request straight to a pod, deletes the pod while it runs, and requires a 200.
- The `dev` and `prod` namespaces enforce the Pod Security `restricted` profile. The cluster test checks the label,
  that a pod built like the app's is admitted, and that a pod with no security context and a privileged pod are refused.

### Fixed
- A request still running when the drain ended was cut off, because the process exited with its handler threads
  killed. The service now waits for running requests, up to `FINISH_SECONDS` (default 20, less than the 30 s grace
  period minus the 5 s drain). A unit test fails if the wait is removed.

### Changed
- The probe pods of the NetworkPolicy test now carry a restricted security context, as the namespace requires.

## 0.1.0 - 2026-10-18

### Added
- A small service (`app/server.py`, standard library only) with `/healthz`, `/readyz` and `/`, which stops being ready
  on SIGTERM and keeps serving while it drains. `START_DELAY` and `FAIL_READY` make a slow release and a release that
  never becomes ready.
- A load generator (`app/loadgen.py`) that logs one line per request.
- Kustomize base, `dev` and `prod` overlays: rolling update with `maxUnavailable: 0`, probes, a progress deadline, a
  non-root read-only container, a PodDisruptionBudget and topology spread in prod, a NetworkPolicy.
- Cluster tests on kind (`tests/e2e.sh`): a rolling update, a bad release that is stopped and rolled back, a node drain
  and the NetworkPolicy, all under load, with failed requests counted. A control experiment (`tests/control.sh`) that
  must drop requests.
- Unit tests for the service and the load generator, manifest validation with kubeconform, shellcheck and actionlint.
- `docs/design-notes.md`, `ROADMAP.md`, and a release workflow that publishes the rendered manifests.
