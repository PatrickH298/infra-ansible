#!/usr/bin/env bash
# Diagnostic only: how often does a container with published ports fail to
# start ("address already in use") when it joins a dual-stack network with
# gw_priority 1 and an IPv4-only network with a route out?
set -uo pipefail
cd "$(dirname "$0")" || exit
runs=${RUNS:-40}
variant() { # variant <name> <compose file>
  local name=$1 file=$2 fail=0 since
  for i in $(seq "$runs"); do
    since=$(date '+%Y-%m-%d %H:%M:%S')
    if ! out=$(docker compose -p diag -f "$file" up -d 2>&1); then
      fail=$((fail + 1))
      echo "--- $name run $i failed: $(grep -o 'failed to bind host port [^ ]*' <<<"$out")"
      sudo journalctl -u docker --since "$since" --no-pager -o cat | grep -E 'sbJoin|bind host port|Programming external' | head -20
    fi
    docker compose -p diag -f "$file" down -t 0 >/dev/null 2>&1
  done
  echo "=== $name: $fail of $runs failed"
}
variant "two networks with routes out, IPv6 on default" both-v6.yaml
variant "two networks with routes out, IPv4 only" both-v4.yaml
variant "default only, IPv6" default-v6.yaml
