#!/usr/bin/env bash
# Static checks of every stack in this repository, run by CI on every change.
# Takes seconds and starts nothing. A stack is a directory with a compose file
# (compose.yaml or compose.yml); a new one is checked without changes here.
#
# Each stack must keep the rules of infra-ansible's "Compose Stacks"
# checklist (pinned images, no build, no container_name, a health check on
# every long-running service, quick stops, no anonymous volumes...), plus what
# Panda relies on: the names its data is in, and the networks Traefik shares.
# ci/smoke-test.sh checks the running containers.
# The filters below are jq programs: their $names are jq variables.
# shellcheck disable=SC2016
set -euo pipefail
cd "$(dirname "$0")/.."

status=0
ok()   { printf 'ok:   %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; status=1; }

# Services whose health check is the image's own HEALTHCHECK, which compose
# config does not show. ci/smoke-test.sh checks that each reports healthy.
image_healthcheck=("wol-relay/wol-relay")

# The named volumes Panda's data is in: Compose names them <stack>_<key>, so a
# renamed key would start empty. Stack, then its volume keys. None today:
# wol-relay keeps no data, and Technitium, which did, moved to Nexus.
declare -A kept_volumes=()

mapfile -t stacks < <(find . -mindepth 2 -maxdepth 2 \( -name compose.yaml -o -name compose.yml \) \
  -not -path './ci/*' -printf '%h\n' | sed 's|^\./||' | sort)
if [ "${#stacks[@]}" -eq 0 ]; then
  fail "no stacks found"
  exit 1
fi

check() { # <stack> <what must hold> <jq filter printing each offender>
  local stack=$1 what=$2 filter=$3 offenders
  offenders=$(jq -r --arg stack "$stack" --argjson image_hc "$image_hc_json" "$filter" <<<"$config")
  if [ -n "$offenders" ]; then
    fail "$stack: $what. Offending:"
    while IFS= read -r line; do printf '        %s\n' "$line"; done <<<"$offenders"
  else
    ok "$stack: $what"
  fi
}

image_hc_json=$(printf '%s\n' "${image_healthcheck[@]}" | jq -R . | jq -s .)

# One-shot services: some service waits for them to finish.
oneshot='([.services | to_entries[] | .value.depends_on // {} | to_entries[]
          | select(.value.condition == "service_completed_successfully") | .key] | unique)'

for stack in "${stacks[@]}"; do
  compose_file=$(find "$stack" -maxdepth 1 \( -name compose.yaml -o -name compose.yml \) | head -n1)
  compose=(docker compose --project-directory "$stack" --project-name "$stack" -f "$compose_file")

  if ! "${compose[@]}" config --quiet 2>/dev/null; then
    fail "$stack: invalid compose file"
    "${compose[@]}" config --quiet || true
    continue
  fi
  ok "$stack: valid compose file"

  if grep -qE '^name:' "$compose_file"; then
    fail "$stack: a project name is set (the inventory's stack name is the project name)"
  else
    ok "$stack: no project name (the inventory's stack name is the project name)"
  fi

  config=$("${compose[@]}" config --format json)

  check "$stack" "every image pinned by tag and digest" \
    '.services | to_entries[] | select(.value.image | test("^[^@$]+:[^@$]+@sha256:[0-9a-f]{64}$") | not) | "\(.key): \(.value.image)"'
  check "$stack" "no build: images are pulled before the stop, a build would happen during it" \
    '.services | to_entries[] | select(.value.build) | .key'
  check "$stack" "no container_name: containers are <stack>-<service>-1" \
    '.services | to_entries[] | select(.value.container_name) | .key'
  check "$stack" "one-shot services exit and are waited for (restart \"no\")" \
    "$oneshot"' as $o | .services | to_entries[] | select((.key | IN($o[])) and .value.restart != "no") | .key'
  check "$stack" "long-running services restart unless-stopped" \
    "$oneshot"' as $o | .services | to_entries[] | select((.key | IN($o[]) | not) and .value.restart != "unless-stopped") | .key'
  check "$stack" "a health check on every long-running service (or the image's, listed in this script)" \
    "$oneshot"' as $o | .services | to_entries[]
       | select((.key | IN($o[]) | not) and (("\($stack)/\(.key)") | IN($image_hc[]) | not)
                and ((.value.healthcheck // {}) | (.test == null or .disable == true))) | .key'
  check "$stack" "every service stops well within 120 seconds of SIGTERM" \
    '.services | to_entries[] | select(((.value.stop_grace_period // "10s") | capture("^((?<m>[0-9]+)m)?((?<s>[0-9]+)s)?$")
       | ((.m // "0" | tonumber) * 60 + (.s // "0" | tonumber))) > 60) | .key'
  check "$stack" "no anonymous volumes (each daily run would start them empty)" \
    '.services | to_entries[] | .key as $svc | .value.volumes[]? | select(.type == "volume" and ((.source // "") == "")) | "\($svc): \(.target)"'
  check "$stack" "named volumes are declared at the top level" \
    '(.volumes // {} | keys) as $v | .services | to_entries[] | .key as $svc | .value.volumes[]?
       | select(.type == "volume" and .source != null and (.source | IN($v[]) | not)) | "\($svc): \(.source)"'
  check "$stack" "no state in the stack's directory, which every deployment rewrites (read-only binds only)" \
    '.services | to_entries[] | .key as $svc | .value.volumes[]? | select(.type == "bind" and .read_only != true) | "\($svc): \(.source)"'
  # traefik.docker.network holds a network's name; a service lists networks by
  # key. With a name the container is not on, Traefik picks a network itself:
  # a 502 or 504 on a container with several.
  check "$stack" "Traefik's network is named in traefik.docker.network, and the service is on it" \
    '. as $c | .services | to_entries[] | select(.value.labels["traefik.enable"] == "true")
       | .key as $svc | .value.labels["traefik.docker.network"] as $net
       | [(.value.networks // {}) | keys[] | $c.networks[.].name] as $names
       | select($net == null or ($names | index($net) | not))
       | "\($svc): traefik.docker.network=\($net // "unset"), on \($names | join(", "))"'
  check "$stack" "Traefik's networks are external: Traefik's stack creates them" \
    '[.services[] | select(.labels["traefik.enable"] == "true") | .labels["traefik.docker.network"] // empty] as $nets
       | .networks // {} | to_entries[] | select(.value.name | IN($nets[])) | select(.value.external != true) | .key'
  check "$stack" "no published port for what Traefik serves (it would bypass TLS and the allowlists)" \
    '.services | to_entries[] | select(.value.labels["traefik.enable"] == "true") | .key as $svc
       | [.value.labels | to_entries[] | select(.key | test("^traefik\\.http\\.services\\..*\\.loadbalancer\\.server\\.port$")) | .value] as $served
       | .value.ports[]? | select((.target | tostring) | IN($served[])) | "\($svc): \(.published // "")->\(.target)"'

  if [ -n "${kept_volumes[$stack]:-}" ]; then
    want=$(tr ' ' '\n' <<<"${kept_volumes[$stack]}" | sort | tr '\n' ' ')
    have=$(jq -r '.volumes // {} | keys[]' <<<"$config" | sort | tr '\n' ' ')
    if [ "$want" = "$have" ]; then
      ok "$stack: volumes keep the names Panda's data is in (${kept_volumes[$stack]})"
    else
      fail "$stack: volumes are '$have', Panda's data is in '$want': a renamed volume starts empty"
    fi
  fi
done

if [ "$status" -ne 0 ]; then
  printf '\nchecks failed\n'
fi
exit "$status"
