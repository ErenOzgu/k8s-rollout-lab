#!/usr/bin/env bash
# The control for the PodDisruptionBudget. Run on the same cluster, after e2e.sh:
#
#   tests/control-pdb.sh
#
# The prod overlay without its PodDisruptionBudget, drained under load. e2e.sh says that a drain never left fewer than
# two pods ready; this shows what a drain does when nothing stops it, so that the sentence means something. The test
# passes only if the ready count did fall below two. Whether that cost requests is measured and reported, not
# required: the pods that are being deleted keep answering during their drain, and that can hide the dip.
set -euo pipefail
cd "$(dirname "$0")/.."
NS=rollout-control-pdb
# shellcheck source=tests/lib.sh
source tests/lib.sh
trap 'diagnostics' ERR

step "deploy the prod overlay without a PodDisruptionBudget"
# The namespaces of the other tests go first, so that their pods and budgets take no part in the drain.
kubectl delete namespace rollout-prod rollout-control --ignore-not-found --wait=true
kubectl apply -k tests/control-pdb
kc rollout status deployment/rollout-app --timeout=120s
expect "three replicas are ready" test "$(kc get deployment rollout-app -o jsonpath='{.status.readyReplicas}')" = 3
expect "there is no PodDisruptionBudget" test "$(kc get poddisruptionbudget -o name | wc -l)" = 0
start_load
expect "before the drain every request succeeds" test "$(failed_since 0)" = 0

step "drain the busiest node"
node=$(busiest_node)
pods_there=$(kc get pods -l app.kubernetes.io/name=rollout-app --field-selector "spec.nodeName=$node" -o name | wc -l)
note "draining $node, which runs $pods_there of the 3 pods"
expect "the node runs at least two pods, so a drain without a budget can take two at once" test "$pods_there" -ge 2
mark=$(load_total)
samples=$(mktemp)
sample_ready "$samples" &
sampler=$!
kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=240s
kc rollout status deployment/rollout-app --timeout=120s
sleep 3
stop_sampler "$sampler"
kubectl uncordon "$node"
failed=$(failed_since "$mark")
fewest=$(fewest_ready "$samples")
note "drain without a PodDisruptionBudget: $(requests_since "$mark") requests, $failed failed, fewest ready pods $fewest"
expect "the drain was watched all the way (at least 20 samples of the ready count)" enough_samples "$samples"
expect "without a budget the drain takes the ready count below two (the PodDisruptionBudget is what prevents it)" \
  test "$fewest" -lt 2

trap - ERR
if ((FAILED)); then
  diagnostics
  echo
  echo "The control did not behave as expected."
  exit 1
fi
echo
echo "The control behaved as expected."
