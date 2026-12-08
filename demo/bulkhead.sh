#!/usr/bin/env bash
# Put up or take down one bulkhead. Each layer is independent.
#   db    app:        one DB pool per workload (DB_POOLS=split) in the `api` pods
#   deps  mesh:       Envoy connection pool limits for `recommendations`
#   pods  Kubernetes: /checkout and /report,/export served by separate Deployments
set -euo pipefail
cd "$(dirname "$0")"
layer="${1:-}" state="${2:-}"

case "$layer:$state" in
  db:on|db:off)
    pools=$([[ $state == on ]] && echo split || echo shared)
    kubectl -n shop set env deploy/api DB_POOLS="$pools" >/dev/null
    kubectl -n shop rollout status deploy/api --timeout=120s >/dev/null
    # Wait for the old pods to finish terminating, so no traffic reaches them.
    while [[ -n $(kubectl -n shop get pods -l app=api -o jsonpath='{.items[?(@.metadata.deletionTimestamp)].metadata.name}') ]]; do sleep 1; done
    echo "db pools: $pools" ;;
  deps:on)  kubectl apply -f bulkheads/destinationrule.yaml >/dev/null; sleep 3; echo "deps: Envoy limits on" ;;
  deps:off) kubectl delete -f bulkheads/destinationrule.yaml --ignore-not-found >/dev/null; sleep 3; echo "deps: no limits" ;;
  pods:on)  kubectl apply --server-side --force-conflicts -f bulkheads/routes-split.yaml >/dev/null; sleep 3; echo "pods: split by path" ;;
  pods:off) kubectl apply --server-side --force-conflicts -f bulkheads/routes-monolith.yaml >/dev/null; sleep 3; echo "pods: one Deployment for all" ;;
  *) echo "usage: $0 db|deps|pods on|off" >&2; exit 1 ;;
esac
