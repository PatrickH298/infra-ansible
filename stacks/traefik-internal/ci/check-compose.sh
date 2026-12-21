#!/usr/bin/env bash
# Static checks of the compose files, run by CI on every change. Takes seconds
# and starts nothing.
#
#  1. Every combination a host can choose is valid, and a missing required
#     setting is an error, not a silently empty value.
#  2. The merged configuration with every overlay keeps the rules of
#     infra-ansible's "Compose Stacks" checklist and this stack's hardening:
#     pinned images, no build, no container_name, a health check on every
#     long-running service, quick stops, no anonymous volumes, read-only root
#     filesystems, no capabilities, and so on.
# ci/smoke-test.sh checks the same properties on running containers.
# The filters below are jq programs: their $names are jq variables.
# shellcheck disable=SC2016
set -euo pipefail
cd "$(dirname "$0")/.."

status=0
ok()   { printf 'ok:   %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; status=1; }

# Every setting a combination might need, with harmless values. Tests unset
# them one by one below.
export DOCKER_GID=999 ACME_DNS_DOMAIN=example.com MTLS_ENTRYPOINT_CA=ci \
  DASHBOARD_HOST=traefik.example.com DASHBOARD_MIDDLEWARES=personalallowlist@file \
  VOLUME_DIR=/srv/volumes/traefik
unset COMPOSE_FILE

everything=compose.yaml:overlays/mtls-entrypoint.yaml:overlays/dashboard.yaml:overlays/bind-volumes.yaml:compose.override.example.yaml

# --- 1. combinations ----------------------------------------------------------------
valid() { # <description> <COMPOSE_FILE>
  if COMPOSE_FILE=$2 docker compose config --quiet 2>/dev/null; then ok "valid: $1"; else
    fail "invalid: $1"; COMPOSE_FILE=$2 docker compose config --quiet || true; fi
}
refused() { # <description> <variable to unset> <COMPOSE_FILE>
  if env -u "$2" COMPOSE_FILE="$3" docker compose config --quiet >/dev/null 2>&1; then
    fail "accepted without $2: $1"; else ok "refused without $2: $1"; fi
}

valid "base stack" compose.yaml
for overlay in overlays/*.yaml; do valid "$overlay" "compose.yaml:$overlay"; done
valid "per-host networks template" compose.yaml:compose.override.example.yaml
valid "everything a host can combine (Nexus)" "$everything"
valid "Panda" compose.yaml:compose.override.example.yaml
valid "CI's smoke test" "$everything:ci/compose.test.yaml"
valid "CI's smoke test without IPv6" "$everything:ci/compose.test.yaml:ci/compose.no-ipv6.yaml"

refused "base stack" DOCKER_GID compose.yaml
refused "base stack" ACME_DNS_DOMAIN compose.yaml
refused "mtls entry point" MTLS_ENTRYPOINT_CA compose.yaml:overlays/mtls-entrypoint.yaml
refused "dashboard" DASHBOARD_HOST compose.yaml:overlays/dashboard.yaml
refused "dashboard: never without a middleware" DASHBOARD_MIDDLEWARES compose.yaml:overlays/dashboard.yaml
refused "bind volumes" VOLUME_DIR compose.yaml:overlays/bind-volumes.yaml

if COMPOSE_FILE=$everything docker compose config --networks | grep -qx traefik-example; then
  ok "COMPOSE_FILE loads compose.override.yaml when it lists it"
else
  fail "the per-host networks are missing from the merged configuration"
fi

# --- 2. rules ------------------------------------------------------------------------
check() { # <what must hold> <jq filter printing each offender>
  local what=$1 filter=$2 offenders
  offenders=$(jq -r "$filter" <<<"$config")
  if [ -n "$offenders" ]; then
    fail "$what. Offending:"
    while IFS= read -r line; do printf '        %s\n' "$line"; done <<<"$offenders"
  else
    ok "$what"
  fi
}

named=$(grep -lE '^name:' compose.yaml overlays/*.yaml compose.override.example.yaml || true)
if [ -n "$named" ]; then
  fail "a project name is set in: $named (the inventory's stack name is the project name)"
else
  ok "no project name in any compose file (the inventory's stack name is the project name)"
fi

config=$(COMPOSE_FILE=$everything docker compose config --format json)

# One-shot services: restart "no", and some service waits for them to finish.
oneshot='([.services | to_entries[] | .value.depends_on // {} | to_entries[]
          | select(.value.condition == "service_completed_successfully") | .key] | unique)'

check "every image pinned by tag and digest" \
  '.services | to_entries[] | select(.value.image | test("^[^@$]+:[^@$]+@sha256:[0-9a-f]{64}$") | not) | "\(.key): \(.value.image)"'
check "no build: images are pulled before the stop, a build would happen during it" \
  '.services | to_entries[] | select(.value.build) | .key'
check "no container_name: containers are <stack>-<service>-1" \
  '.services | to_entries[] | select(.value.container_name) | .key'
check "one-shot services exit and are waited for (restart \"no\")" \
  "$oneshot"' as $o | .services | to_entries[] | select((.key | IN($o[])) and .value.restart != "no") | .key'
check "long-running services restart unless-stopped" \
  "$oneshot"' as $o | .services | to_entries[] | select((.key | IN($o[]) | not) and .value.restart != "unless-stopped") | .key'
check "a health check on every long-running service" \
  "$oneshot"' as $o | .services | to_entries[] | select((.key | IN($o[]) | not) and ((.value.healthcheck // {}) | (.test == null or .disable == true))) | .key'
check "every service stops well within 120 seconds of SIGTERM" \
  '.services | to_entries[] | select(((.value.stop_grace_period // "10s") | capture("^((?<m>[0-9]+)m)?((?<s>[0-9]+)s)?$")
     | ((.m // "0" | tonumber) * 60 + (.s // "0" | tonumber))) > 60) | .key'
check "no anonymous volumes (each daily run would start them empty)" \
  '.services | to_entries[] | .key as $svc | .value.volumes[]? | select(.type == "volume" and ((.source // "") == "")) | "\($svc): \(.target)"'
check "named volumes are declared at the top level" \
  '(.volumes // {} | keys) as $v | .services | to_entries[] | .key as $svc | .value.volumes[]?
     | select(.type == "volume" and .source != null and (.source | IN($v[]) | not)) | "\($svc): \(.source)"'
check "read-only root filesystem on every service" \
  '.services | to_entries[] | select(.value.read_only != true) | .key'
check "every capability dropped on every service" \
  '.services | to_entries[] | select((.value.cap_drop // []) | index("ALL") | not) | .key'
check "capabilities added back only to one-shot services" \
  "$oneshot"' as $o | .services | to_entries[] | select((.key | IN($o[]) | not) and ((.value.cap_add // []) | length > 0)) | .key'
check "no-new-privileges on every service" \
  '.services | to_entries[] | select((.value.security_opt // []) | index("no-new-privileges:true") | not) | .key'
check "nothing privileged, no host namespaces" \
  '.services | to_entries[] | select(.value.privileged == true or .value.network_mode == "host" or .value.pid == "host" or .value.ipc == "host") | .key'
check "long-running services do not run as root" \
  "$oneshot"' as $o | .services | to_entries[] | select((.key | IN($o[]) | not) and ((.value.user // "") | test("^(|root|0)(:|$)"))) | .key'
check "Traefik runs as its own uid and gid, 24180 (it owns the certificate key and the token)" \
  'select(.services.traefik.user != "24180:24180") | "traefik: \(.services.traefik.user)"'
check "no other service shares Traefik's uid" \
  '.services | to_entries[] | select(.key != "traefik" and ((.value.user // "") | test("^24180(:|$)"))) | .key'
check "volume-init and the tmpfs give Traefik's files to the same uid" \
  'select((.services["volume-init"].command | tostring | contains("chown -R 24180:24180") | not)
     or ([.services.traefik.tmpfs[]? | select(contains("uid=24180,gid=24180"))] | length == 0)) | "volume-init or tmpfs"'
check "rotated logs (local driver) on every service" \
  '.services | to_entries[] | select(.value.logging.driver != "local") | .key'
check "memory and process limits on every long-running service" \
  "$oneshot"' as $o | .services | to_entries[] | select((.key | IN($o[]) | not) and (.value.mem_limit == null or .value.pids_limit == null)) | .key'
check "only Traefik publishes ports" \
  '.services | to_entries[] | select(.key != "traefik" and (.value.ports // [] | length > 0)) | .key'
check "the Docker socket only in the socket proxy, read-only" \
  '.services | to_entries[] | .key as $svc | .value.volumes[]? | select((.source // "") | test("docker\\.sock"))
     | select($svc != "socket-proxy" or .read_only != true) | $svc'
check "the socket proxy's network has no route out" \
  'select(.networks["socket-proxy"].internal != true) | "socket-proxy"'
check "Traefik's default route stays on its own network (gw_priority)" \
  'select(.services.traefik.networks.default.gw_priority != 1) | "traefik"'

# Compose names a network <project>_<key> unless it sets name:. Under an
# unusual project name, any network without one shows that prefix.
unnamed=$(COMPOSE_FILE=$everything:ci/compose.test.yaml docker compose --project-name zz-name-check config --format json \
  | jq -r '.networks | to_entries[] | select(.value.name | startswith("zz-name-check_")) | .key')
if [ -n "$unnamed" ]; then
  fail "networks without an explicit name, so named after the stack: $(tr '\n' ' ' <<<"$unnamed")"
else
  ok "every network has an explicit name, independent of the stack's name"
fi

if [ "$status" -ne 0 ]; then
  printf '\nchecks failed\n'
fi
exit "$status"
