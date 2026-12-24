#!/usr/bin/env bash
# Run against a kind cluster that has the images loaded (see the Makefile):
#
#   tests/e2e.sh
#
# Deploys the prod overlay, keeps a steady load on it, and then does the things that go wrong in real life,
# counting failed requests each time.
set -euo pipefail
cd "$(dirname "$0")/.."
NS=rollout-prod
# shellcheck source=tests/lib.sh
source tests/lib.sh
trap 'diagnostics' ERR

step "deploy 1.0.0 (prod overlay: 3 replicas, PodDisruptionBudget, NetworkPolicy)"
kubectl apply -k k8s/overlays/prod
kc rollout status deployment/rollout-app --timeout=120s
expect "three replicas are ready" test "$(kc get deployment rollout-app -o jsonpath='{.status.readyReplicas}')" = 3
expect "the PodDisruptionBudget allows one pod to go at a time" \
  test "$(kc get poddisruptionbudget rollout-app -o jsonpath='{.status.disruptionsAllowed}')" = 1

step "start the load"
start_load
sleep 5
expect "no request fails before anything changes" test "$(failed_since 0)" = 0
expect "and 1.0.0 is the only version that answers" test "$(versions_since 0)" = "1.0.0 "

step "rolling update to 1.1.0 under load"
mark=$(load_total)
kc set image deployment/rollout-app app="${IMAGE_REPO}:1.1.0"
kc rollout status deployment/rollout-app --timeout=120s
sleep 3
note "rolling update: $(requests_since "$mark") requests, $(failed_since "$mark") failed, versions that answered: $(versions_since "$mark")"
expect "no request failed during the rollout" test "$(failed_since "$mark")" = 0
expect "the load saw both versions, so it really overlapped the rollout" \
  test "$(versions_since "$mark")" = "1.0.0 1.1.0 "
expect "three replicas of 1.1.0 are ready" \
  test "$(kc get deployment rollout-app -o jsonpath='{.status.readyReplicas}')" = 3

step "a release that never becomes ready is stopped, and rolled back"
mark=$(load_total)
kc set image deployment/rollout-app app="${IMAGE_REPO}:1.2.0-bad"
if kc rollout status deployment/rollout-app --timeout=120s; then
  bad "the rollout of a release that is never ready was reported as finished"
else
  ok "the rollout of a release that is never ready is reported as failed"
fi
expect "the Deployment says why: ProgressDeadlineExceeded" \
  test "$(kc get deployment rollout-app -o jsonpath='{.status.conditions[?(@.type=="Progressing")].reason}')" = ProgressDeadlineExceeded
expect "the three working pods are still serving" \
  test "$(kc get deployment rollout-app -o jsonpath='{.status.availableReplicas}')" = 3
note "bad release: $(requests_since "$mark") requests while it was stuck, $(failed_since "$mark") failed"
expect "no request failed while the bad release was stuck" test "$(failed_since "$mark")" = 0
expect "the bad release never answered a request" test "$(versions_since "$mark")" = "1.1.0 "
kc rollout undo deployment/rollout-app
kc rollout status deployment/rollout-app --timeout=120s
expect "after the rollback the image is 1.1.0 again" \
  test "$(kc get deployment rollout-app -o jsonpath='{.spec.template.spec.containers[0].image}')" = "${IMAGE_REPO}:1.1.0"
expect "three replicas are ready again" test "$(kc get deployment rollout-app -o jsonpath='{.status.readyReplicas}')" = 3
expect "no request failed during the rollback either" test "$(failed_since "$mark")" = 0

step "draining a node respects the PodDisruptionBudget"
node=$(busiest_node)
note "draining $node, which runs $(kc get pods -l app.kubernetes.io/name=rollout-app --field-selector "spec.nodeName=$node" -o name | wc -l) of the 3 pods"
mark=$(load_total)
samples=$(mktemp)
sample_ready "$samples" &
sampler=$!
kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=240s
kc rollout status deployment/rollout-app --timeout=120s
stop_sampler "$sampler"
expect "no app pod is left on the drained node" \
  test "$(kc get pods -l app.kubernetes.io/name=rollout-app --field-selector "spec.nodeName=$node" -o name | wc -l)" = 0
expect "three replicas are ready on the other nodes" \
  test "$(kc get deployment rollout-app -o jsonpath='{.status.readyReplicas}')" = 3
note "node drain: $(requests_since "$mark") requests, $(failed_since "$mark") failed, fewest ready pods $(fewest_ready "$samples")"
expect "the drain was watched all the way (at least 20 samples of the ready count)" enough_samples "$samples"
expect "the PodDisruptionBudget kept at least two pods ready during the whole drain" \
  test "$(fewest_ready "$samples")" -ge 2
expect "no request failed during the drain" test "$(failed_since "$mark")" = 0
kubectl uncordon "$node"

step "the NetworkPolicy lets clients in and keeps everyone else out"
# The namespaces enforce the "restricted" Pod Security profile, so even a probe pod has to comply with it.
restricted_overrides() { # restricted_overrides container-name
  printf '{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":10001,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"%s","securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}' "$1"
}
probe() { # probe namespace [labels]: prints the HTTP status, or "blocked"
  local ns=$1 labels=${2:-}
  local ip name=probe-$RANDOM
  ip=$(kc get service rollout-app -o jsonpath='{.spec.clusterIP}')
  kubectl -n "$ns" run "$name" --rm -i --restart=Never --quiet \
    --image="${IMAGE_REPO}:1.0.0" --image-pull-policy=IfNotPresent ${labels:+--labels="$labels"} \
    --override-type=strategic --overrides="$(restricted_overrides "$name")" \
    --command -- python -c "
import urllib.request
try:
    print(urllib.request.urlopen('http://$ip/', timeout=4).status)
except Exception:
    print('blocked')
"
}
kubectl create namespace rollout-other --dry-run=client -o yaml | kubectl apply -f -
expect "a labelled client in the same namespace gets through" \
  test "$(probe "$NS" rollout-lab/access=client)" = 200
expect "an unlabelled pod in the same namespace is blocked" test "$(probe "$NS")" = blocked
expect "a labelled pod in another namespace is blocked" \
  test "$(probe rollout-other rollout-lab/access=client)" = blocked

step "Pod Security: the namespace refuses pods that are not restricted"
# --dry-run=server runs the real admission chain, including Pod Security, without creating anything.
admit() { # admit [extra kubectl run args]: prints "admitted", or the reason it was refused
  local out
  if out=$(kc run admit-check --image="${IMAGE_REPO}:1.0.0" --image-pull-policy=IfNotPresent --restart=Never \
    --dry-run=server --override-type=strategic "$@" 2>&1); then echo admitted; else echo "$out"; fi
}
expect "the namespace enforces the restricted profile" \
  test "$(kubectl get namespace "$NS" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" = restricted
expect "a pod built like the app's own pods is admitted" \
  test "$(admit --overrides="$(restricted_overrides admit-check)")" = admitted
is_refused() { [[ "$1" == *'violates PodSecurity "restricted'* ]]; }
expect "a pod with no security context is refused" is_refused "$(admit)"
expect "a privileged pod is refused" \
  is_refused "$(admit --overrides="$(restricted_overrides admit-check | sed 's/"allowPrivilegeEscalation":false/"privileged":true/')")"

step "a request that is still running when its pod gets SIGTERM finishes with 200"
# 9 s is longer than the 5 s drain, so a service that exits when the drain is over would cut the request off.
phase_is() { test "$(kc get pod "$1" -o jsonpath='{.status.phase}')" = "$2"; }
victim=$(kc get pods -l app.kubernetes.io/name=rollout-app --field-selector status.phase=Running -o jsonpath='{.items[0].metadata.name}')
victim_ip=$(kc get pod "$victim" -o jsonpath='{.status.podIP}')
kc run slow-client --restart=Never --quiet --image="${IMAGE_REPO}:1.0.0" --image-pull-policy=IfNotPresent \
  --labels=rollout-lab/access=client --override-type=strategic --overrides="$(restricted_overrides slow-client)" \
  --command -- python -c "
import urllib.request
try:
    print(urllib.request.urlopen('http://$victim_ip:8080/slow?ms=9000', timeout=30).status)
except Exception as e:
    print('failed', type(e).__name__)
"
wait_until 30 phase_is slow-client Running
sleep 2 # the request is on its way to the pod and is being held there
kc delete pod "$victim" --wait=false
wait_until 60 phase_is slow-client Succeeded
expect "the slow request that was running when its pod got SIGTERM was answered with 200" \
  test "$(kc logs slow-client)" = 200
kc delete pod slow-client --ignore-not-found --wait=false
kc rollout status deployment/rollout-app --timeout=120s
expect "three replicas are ready again" test "$(kc get deployment rollout-app -o jsonpath='{.status.readyReplicas}')" = 3

step "a slow start is not killed by the liveness probe"
# Two pods built from the Deployment's own pod template, both told to wait 25 s before they listen. The liveness probe
# gives up after about 10 s, so only the startup probe (40 s) stands between a slow start and a restart loop.
slow_pod() { # slow_pod name [jq filter]: a pod with the Deployment's spec and START_DELAY=25
  kc get deployment rollout-app -o json | jq --arg name "$1" "{apiVersion: \"v1\", kind: \"Pod\", metadata: {name: \$name},
      spec: (.spec.template.spec | del(.topologySpreadConstraints) | .containers[0].env += [{name: \"START_DELAY\", value: \"25\"}])}
      ${2:-}" | kc apply -f -
}
restarts() { kc get pod "$1" -o jsonpath='{.status.containerStatuses[0].restartCount}'; }
is_ready() { test "$(kc get pod "$1" -o jsonpath='{.status.containerStatuses[0].ready}')" = true; }
restarted() { test "$(restarts "$1")" -ge 1; }
expect "the Deployment has a startup probe on the app container" \
  test "$(kc get deployment rollout-app -o jsonpath='{.spec.template.spec.containers[0].startupProbe.httpGet.path}')" = /healthz
slow_pod slow-start
slow_pod slow-start-control '| del(.spec.containers[0].startupProbe)'
expect "the pod with the startup probe is ready after its 25 s start" wait_until 90 is_ready slow-start
expect "and it was not restarted on the way" test "$(restarts slow-start)" = 0
expect "the same pod without a startup probe is killed by the liveness probe before it has started (the control)" \
  wait_until 60 restarted slow-start-control
note "slow start: with the startup probe $(restarts slow-start) restarts, without it $(restarts slow-start-control)"
kc delete pod slow-start slow-start-control --ignore-not-found --wait=false

step "the whole run"
note "whole run: $(load_total) requests, $(failed_since 0) failed"
expect "not one request failed in the whole run" test "$(failed_since 0)" = 0

trap - ERR
if ((FAILED)); then
  diagnostics
  echo
  echo "Some checks failed."
  exit 1
fi
echo
echo "All checks passed."
