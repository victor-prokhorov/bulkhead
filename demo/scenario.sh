#!/usr/bin/env bash
# Runs one scenario from inside the cluster (fortio in namespace `load`), through
# the ingress gateway, like real users would:
#   storm  a burst of traffic on the route that goes bad, for 40 s
#   probe  steady traffic on the route that should stay healthy, from +10 s to +30 s
# and prints latency percentiles and status codes for both. `-uniform` spreads each
# connection's requests over time; without it all connections fire at the same instant.
#
#   calm  probe only, nothing else going on (the baseline)
#   db    storm on /report: slow SQL, 2 s per query, holds DB connections
#   deps  storm on /recommendations: 2.5x more than the service can handle
#   cpu   storm on /export: CPU-heavy, the pod hits its CPU limit
set -euo pipefail
base=http://shop-istio.shop
fortio() { kubectl -n load exec deploy/fortio -- fortio load -quiet -json - -p 50,90,99 -uniform -timeout 15s -allow-initial-errors "$@"; }

# One line per run: requests, p50 / p90 / p99 / max in ms, status codes.
summary() {
  jq -r --arg name "$1" '
    def ms: (. * 1000 | if . < 10 then (. * 10 | round / 10) else round end | tostring) + " ms";
    .DurationHistogram as $h
    | ($h.Percentiles | map({key: (.Percentile | tostring), value: .Value}) | from_entries) as $p
    | [$name, ($h.Count | tostring),
       ($p["50"] | ms), ($p["90"] | ms), ($p["99"] | ms), ($h.Max | ms),
       (.RetCodes | to_entries | map("\(.key)x\(.value)") | join(" "))]
    | @tsv'
}

scenario="${1:-}"
probe=(-c 4 -qps 20 -t 20s "$base/checkout")
case "$scenario" in
  calm) storm=() ;;
  db)   storm=(-c 40 -qps 40 -t 40s "$base/report") ;;
  cpu)  storm=(-c 16 -qps 40 -t 40s "$base/export") ;;
  deps) storm=(-c 64 -qps 100 -t 40s "$base/recommendations")
        probe=(-c 2 -qps 4 -t 20s "$base/recommendations") ;;   # one more user, arriving during the storm
  *) echo "usage: $0 calm|db|deps|cpu" >&2; exit 1 ;;
esac

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
if (( ${#storm[@]} )); then
  fortio "${storm[@]}" >"$tmp/storm" 2>/dev/null &
  sleep 10
fi
fortio "${probe[@]}" >"$tmp/probe" 2>/dev/null
wait

{
  printf 'traffic\treqs\tp50\tp90\tp99\tmax\tstatus codes\n'
  [[ -s $tmp/storm ]] && summary "storm ${storm[-1]#$base}" <"$tmp/storm"
  summary "probe ${probe[-1]#$base}" <"$tmp/probe"
} | column -t -s $'\t'
