#!/usr/bin/env bash
# Static checks of every stack in this repository, run by CI on every change.
# Takes seconds and starts nothing. A stack is a directory with a compose file
# (compose.yaml or compose.yml); a new one is checked without changes here.
#
# Each stack must keep the rules of infra-ansible's "Compose Stacks"
# checklist (pinned images, no build, no container_name, a health check on
# every long-running service, quick stops, no anonymous volumes...), plus what
# Nexus relies on: every named volume bound into the stack's own dataset (or
# one listed below), never a dataset path created by Docker, secrets
# only from /srv/secrets, and the networks Traefik shares.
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
image_healthcheck=(
  alert/gotify
  authentik-proxy-outpost/authentikproxyoutpost
  immich/immich-server
  immich/immich-machine-learning
  immich/database
  ipvalet/dashboard
  ipvalet/unifi
  minecraft/minecraft
  paperless/webserver
  vaultwarden/vaultwarden
)

# Datasets several stacks use, made by hand: a stack may bind into them
# besides its own. Mountpoints.
shared_datasets=(/mnt/hddpool/encrypted-parent/bb-media)

# A stack's own datasets outside the usual paths, as <stack>:<mountpoint>.
# Syncthing's bitwarden-backups is outside encrypted-parent, unencrypted on
# purpose: it holds Bitwarden's exports, encrypted themselves.
own_elsewhere=(syncthing:/mnt/hddpool/bitwarden-backups)

# Services with a uid and gid of their own, which nothing else on Nexus uses
# (infra-ansible's AGENTS.md lists them), as <stack>/<service>=<uid>:<gid>.
# The compose file sets them with user:, or the image's PUID/PGID or
# UID/GID. Their datasets belong to them (the inventory's dirs).
own_uid=(
  syncthing/syncthing=24183:24183
  step-ca/step-ca=24184:24184
  suwayomi/suwayomi=24185:24185
  minecraft/minecraft=24186:24186
  authentik-proxy-outpost/authentikproxyoutpost=24187:24187
  paperless/webserver=6952:6952
)

# Services slow to start on Nexus, as <stack>/<service>=<seconds>: their
# health check's start_period is at least that, or Docker marks them
# unhealthy before they are up, and the daily run, which starts a new
# container each day, fails. Measured on Nexus during a daily run, with room
# to spare:
#  - baikal: its image re-owns its files (3 min).
# start_period plus the failed checks Docker allows must stay under the
# stack's wait in infra-ansible (wait_timeout, 600 s by default).
slow_start=(
  baikal/baikal=450
)

# Services that send people to an address of their own, from a setting, as
# <stack>/<service>=<variable>: the setting is https:// and the host of one of
# the service's Traefik routers. Sign-in returns people to that address, so
# any other breaks it.
public_url=(
  ipvalet/dashboard=IPVALET_DASHBOARD_PUBLIC_URL
)

mapfile -t stacks < <(find . -mindepth 2 -maxdepth 2 \( -name compose.yaml -o -name compose.yml \) \
  -not -path './ci/*' -printf '%h\n' | sed 's|^\./||' | sort)
if [ "${#stacks[@]}" -eq 0 ]; then
  fail "no stacks found"
  exit 1
fi

image_hc_json=$(printf '%s\n' "${image_healthcheck[@]}" | jq -R . | jq -s .)

# Each stack is checked in a copy whose /srv/secrets paths point into a
# scratch directory holding empty env files: Compose insists the env files
# exist, and they exist only on Nexus.
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
shared_json=$(printf '%s\n' "${shared_datasets[@]}" | jq -R . | jq -s .)
elsewhere_json=$(printf '%s\n' "${own_elsewhere[@]}" | jq -R 'split(":")' \
  | jq -s 'reduce .[] as [$stack, $dev] ({}; .[$stack] += [$dev])')
own_uid_json=$(printf '%s\n' "${own_uid[@]}" | jq -R 'split("=")' | jq -s 'map({(.[0]): .[1]}) | add')
slow_start_json=$(printf '%s\n' "${slow_start[@]}" | jq -R 'split("=")' | jq -s 'map({(.[0]): (.[1] | tonumber)}) | add')
public_url_json=$(printf '%s\n' "${public_url[@]}" | jq -R 'split("=")' | jq -s 'map({(.[0]): .[1]}) | add')

check() { # <stack> <what must hold> <jq filter printing each offender>
  local stack=$1 what=$2 filter=$3 offenders
  offenders=$(jq -r --arg stack "$stack" --arg dir "$copy" --arg secrets "$scratch/srv-secrets/" \
    --argjson image_hc "$image_hc_json" --argjson shared "$shared_json" --argjson elsewhere "$elsewhere_json" \
    --argjson own_uid "$own_uid_json" --argjson slow_start "$slow_start_json" --argjson public_url "$public_url_json" \
    "$filter" <<<"$config")
  if [ -n "$offenders" ]; then
    fail "$stack: $what. Offending:"
    while IFS= read -r line; do printf '        %s\n' "$line"; done <<<"$offenders"
  else
    ok "$stack: $what"
  fi
}

# The uid:gid a service is set to run as: user:, or the image's PUID/PGID or
# UID/GID (Syncthing's, Minecraft's), or "" for the image's own.
runs_as='((.value.environment // {}) as $env
          | .value.user // (if $env.PUID then "\($env.PUID):\($env.PGID)"
                           elif $env.UID then "\($env.UID):\($env.GID)" else "" end))'

# One-shot services: some service waits for them to finish.
oneshot='([.services | to_entries[] | .value.depends_on // {} | to_entries[]
          | select(.value.condition == "service_completed_successfully") | .key] | unique)'

for stack in "${stacks[@]}"; do
  compose_file=$(find "$stack" -maxdepth 1 \( -name compose.yaml -o -name compose.yml \) | head -n1)
  copy=$scratch/stacks/$stack
  mkdir -p "$copy"
  cp -R "$stack/." "$copy/"
  sed -i "s|/srv/secrets/|$scratch/srv-secrets/|g" "$copy/$(basename "$compose_file")"
  while IFS= read -r env_file; do
    mkdir -p "$(dirname "$env_file")"; : >"$env_file"
  done < <(grep -oE "path:[[:space:]]*$scratch/srv-secrets/[A-Za-z0-9._/-]+" "$copy/$(basename "$compose_file")" \
             | sed -E 's/^path:[[:space:]]*//' || true)
  compose=(env DOCKER_GID=999 docker compose --project-directory "$copy" --project-name "$stack"
           -f "$copy/$(basename "$compose_file")")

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
  check "$stack" "no image health check switched off" \
    '.services | to_entries[] | select(.value.healthcheck.disable == true) | .key'
  check "$stack" "services slow to start on Nexus have a start_period that covers it (slow_start in this script)" \
    'def secs: [scan("([0-9.]+)(h|ms|m|s)") | (.[0] | tonumber) * {"h": 3600, "m": 60, "s": 1, "ms": 0.001}[.[1]]] | add // 0;
     .services | to_entries[] | ("\($stack)/\(.key)") as $id | select($slow_start[$id])
       | ((.value.healthcheck.start_period // "0s") | secs) as $period | select($period < $slow_start[$id])
       | "\(.key): start_period \($period) s, not at least \($slow_start[$id]) s"'
  check "$stack" "every service stops well within 120 seconds of SIGTERM" \
    '.services | to_entries[] | select(((.value.stop_grace_period // "10s") | capture("^((?<m>[0-9]+)m)?((?<s>[0-9]+)s)?$")
       | ((.m // "0" | tonumber) * 60 + (.s // "0" | tonumber))) > 60) | .key'
  check "$stack" "no anonymous volumes (each daily run would start them empty)" \
    '.services | to_entries[] | .key as $svc | .value.volumes[]? | select(.type == "volume" and ((.source // "") == "")) | "\($svc): \(.target)"'
  check "$stack" "named volumes are declared at the top level" \
    '(.volumes // {} | keys) as $v | .services | to_entries[] | .key as $svc | .value.volumes[]?
       | select(.type == "volume" and .source != null and (.source | IN($v[]) | not)) | "\($svc): \(.source)"'
  # Nexus backs up its datasets, not /var/lib/docker: a plain named volume
  # would hold state no backup sees.
  check "$stack" "every named volume binds into the stack's own datasets (or one listed here), or a shared one listed here" \
    '.volumes // {} | to_entries[] | .key as $v | .value.driver_opts.device as $dev
       | select(.value.driver_opts.type != "none" or .value.driver_opts.o != "bind" or ($dev == null)
           or (($dev | startswith("/mnt/nvmepool/encrypted-parent/docker-volumes/\($stack)/"))
               or ($dev == "/mnt/hddpool/encrypted-parent/group-replicated/\($stack)")
               or ($dev | startswith("/mnt/hddpool/encrypted-parent/group-replicated/\($stack)/"))
               or ($dev | IN(($elsewhere[$stack] // [])[]))
               or ($dev | IN($shared[]))
               or any($shared[]; . as $s | $dev | startswith($s + "/")) | not))
       | "\($v): \($dev // "not a bind")"'
  # The short syntax creates a missing path, and so does create_host_path:
  # true. Compose prints both the same as the long syntax without it, so the
  # file itself is read.
  offenders=$(grep -nE '^[[:space:]]*-[[:space:]]*["'"'"']?/mnt/|create_host_path:[[:space:]]*true' "$compose_file" || true)
  if [ -n "$offenders" ]; then
    fail "$stack: a bind creates a missing path on a dataset (/mnt): use the long syntax, without create_host_path. Offending:"
    while IFS= read -r line; do printf '        %s\n' "$line"; done <<<"$offenders"
  else
    ok "$stack: no bind creates a missing path on a dataset (/mnt)"
  fi
  # Compose prints a relative bind as an absolute path in the stack's
  # directory.
  check "$stack" "no state in the stack's directory, which every deployment rewrites (read-only binds from it only)" \
    '.services | to_entries[] | .key as $svc | .value.volumes[]?
       | select(.type == "bind" and ((.source // "") | startswith($dir + "/")) and .read_only != true) | "\($svc): \(.source)"'
  # Compose prints required: true, the default, as nothing.
  check "$stack" "env files only from /srv/secrets, which infra-ansible writes, and required" \
    '.services | to_entries[] | .key as $svc | .value.env_file[]?
       | select((.path | startswith($secrets) | not) or .required == false) | "\($svc): \(.path | sub($secrets; "/srv/secrets/"))"'
  # traefik.docker.network holds a network's name; a service lists networks by
  # key. With a name the container is not on, Traefik picks a network itself:
  # a 502 or 504 on a container with several.
  check "$stack" "Traefik's network is named in traefik.docker.network, and the service is on it" \
    '. as $c | .services | to_entries[] | select(.value.labels["traefik.enable"] == "true")
       | .key as $svc | .value.labels["traefik.docker.network"] as $net
       | [(.value.networks // {}) | keys[] | $c.networks[.].name] as $names
       | select($net == null or ($names | index($net) | not))
       | "\($svc): traefik.docker.network=\($net // "unset"), on \($names | join(", "))"'
  check "$stack" "Traefik's networks are external, named traefik-<app>: Traefik's stack creates them" \
    '[.services[] | select(.labels["traefik.enable"] == "true") | .labels["traefik.docker.network"] // empty] as $nets
       | .networks // {} | to_entries[] | select(.value.name | IN($nets[]))
       | select(.value.external != true or (.value.name | startswith("traefik-") | not)) | .key'
  check "$stack" "services with a uid of their own run as it (own_uid in this script)" \
    '.services | to_entries[] | ("\($stack)/\(.key)") as $id | select($own_uid[$id])
       | '"$runs_as"' as $runs | select($runs != $own_uid[$id]) | "\(.key): set to \"\($runs)\", not \($own_uid[$id])"'
  check "$stack" "services with a uid of their own set by user: mount their volumes with nocopy (Docker would give an empty dataset directory the image's owner)" \
    '.services | to_entries[] | ("\($stack)/\(.key)") as $id | select($own_uid[$id] and .value.user)
       | .key as $svc | .value.volumes[]? | select(.type == "volume" and .volume.nocopy != true) | "\($svc): \(.target)"'
  check "$stack" "no service set to run as uid 1000, many images' default user" \
    '.services | to_entries[] | select('"$runs_as"' | split(":")[0] == "1000") | .key'
  check "$stack" "services with an address of their own have their router's host there (public_url in this script)" \
    '.services | to_entries[] | ("\($stack)/\(.key)") as $id | select($public_url[$id]) | .key as $svc
       | (.value.environment // {})[$public_url[$id]] as $url
       | [.value.labels // {} | to_entries[] | select(.key | test("^traefik\\.http\\.routers\\.[^.]+\\.rule$"))
          | .value | scan("Host\\(`([^`]+)`\\)")[0] | "https://\(.)"] as $routed
       | select(($url // "") | IN($routed[]) | not)
       | "\($svc): \($public_url[$id])=\($url // "unset"), routers serve \($routed | unique | join(", "))"'
  check "$stack" "no published port for what Traefik serves (it would bypass TLS and the allowlists)" \
    '.services | to_entries[] | select(.value.labels["traefik.enable"] == "true") | .key as $svc
       | [.value.labels | to_entries[] | select(.key | test("^traefik\\.http\\.services\\..*\\.loadbalancer\\.server\\.port$")) | .value] as $served
       | .value.ports[]? | select((.target | tostring) | IN($served[])) | "\($svc): \(.published // "")->\(.target)"'
done

if [ "$status" -ne 0 ]; then
  printf '\nchecks failed\n'
fi
exit "$status"
