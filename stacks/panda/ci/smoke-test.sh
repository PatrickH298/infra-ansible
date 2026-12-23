#!/usr/bin/env bash
# Deploys each stack the way infra-ansible does on Panda, then checks what it
# is for, end to end:
#  - a copy of the stack's directory, .env with DOCKER_GID, and the files the
#    inventory places (wol-relay's config as a link to a 0400 file owned by
#    its uid);
#  - `docker compose up --detach --wait`: every container healthy;
#  - wol-relay answers with the right token only, and no other uid can read
#    its config;
#  - each stops quickly and cleanly on SIGTERM.
# Runs under its own project names, so the volumes it removes afterwards are
# its own. Refuses to run where Panda's stacks run.
#
#   ci/smoke-test.sh                  every check
#   KEEP_RUNNING=1 ci/smoke-test.sh   leave everything running to inspect
#   SKIP_PULL=1 ci/smoke-test.sh      use the images already present
set -euo pipefail
cd "$(dirname "$0")/.."
repo=$PWD

prefix=smoke
# Panda's stacks this test deploys, in their order there.
stacks=(wol-relay)
work=$(mktemp -d)
failures=0
sudo=()
if [ "$(id -u)" != 0 ]; then sudo=(sudo); fi

ok()   { printf 'ok:   %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; failures=$((failures + 1)); }
section() { printf '\n== %s\n' "$*"; }

compose() { # <stack> <args...>: Compose in the deployed copy, as infra-ansible runs it
  local stack=$1; shift
  (cd "$work/stacks/$stack" && docker compose --project-name "$prefix-$stack" "$@")
}

cleanup() {
  local rc=$?
  if [ "${KEEP_RUNNING:-}" = 1 ]; then
    printf '\nLeft running (KEEP_RUNNING=1). Work directory: %s\n' "$work"
    exit "$rc"
  fi
  if [ "$rc" -ne 0 ] || [ "$failures" -ne 0 ]; then
    for stack in "${stacks[@]}"; do
      [ -d "$work/stacks/$stack" ] && { printf '\n--- %s logs\n' "$stack"; compose "$stack" logs --no-color --tail 50 || true; }
    done
  fi
  for stack in "${stacks[@]}"; do
    [ -d "$work/stacks/$stack" ] && compose "$stack" down --volumes --remove-orphans --timeout 30 >/dev/null 2>&1 || true
  done
  "${sudo[@]}" rm -rf "$work"
  exit "$rc"
}
trap cleanup EXIT

# Not where Panda's stacks run: wol-relay's project name is Panda's.
if [ -n "$(docker ps -aq --filter label=com.docker.compose.project=wol-relay)" ]; then
  echo "Compose project wol-relay exists already: this looks like Panda. Not running here."
  exit 1
fi

deploy() { # <stack>: stage the stack's directory as infra-ansible does
  local stack=$1 dir=$work/stacks/$1 gid
  mkdir -p "$dir"
  (cd "$repo/$stack" && tar --exclude=.git -cf - .) | tar -xf - -C "$dir"
  gid=$(getent group docker | cut -d: -f3 || true)
  printf 'DOCKER_GID=%s\n' "${gid:-999}" >"$dir/.env"
}

up() { # <stack>: start it and wait until every container is healthy
  local stack=$1 start=$SECONDS
  if [ "${SKIP_PULL:-}" != 1 ]; then compose "$stack" pull --quiet; fi
  if compose "$stack" up --detach --wait --wait-timeout 300 --remove-orphans --quiet-pull; then
    ok "$stack: up and healthy in $((SECONDS - start)) s"
  else
    fail "$stack: not healthy within 300 s"
    compose "$stack" ps -a
    exit 1
  fi
}

stops_cleanly() { # <stack> <most seconds>: stop on SIGTERM, every container exiting 0
  local stack=$1 most=$2 start=$SECONDS took codes
  compose "$stack" stop --timeout 120 >/dev/null 2>&1
  took=$((SECONDS - start))
  codes=$(compose "$stack" ps -a --format '{{.Service}}={{.ExitCode}}' | tr '\n' ' ')
  if [ "$took" -le "$most" ] && ! grep -qvE '^([^=]+=0 ?)+$' <<<"$codes"; then
    ok "$stack: stops on SIGTERM in $took s, exit codes $codes"
  else
    fail "$stack: stop took $took s (want at most $most), exit codes $codes"
  fi
}

# --- wol-relay -------------------------------------------------------------------
section wol-relay
uid=24181
token=$(jq -r '.requesters.ci.token' ci/wol-relay-config.json)
base=http://127.0.0.1:$(jq -r '.bind_port' ci/wol-relay-config.json)

deploy wol-relay
# As infra-ansible does: the config written from the vault outside the stack's
# directory, owned by the relay's uid with mode 0400, and a link to it here.
secret=$work/srv/secrets/wol-relay/config.json
"${sudo[@]}" install -d -m 0700 "$(dirname "$secret")"
"${sudo[@]}" install -m 0400 -o "$uid" -g "$uid" ci/wol-relay-config.json "$secret"
ln -s "$secret" "$work/stacks/wol-relay/secrets/config.json"
up wol-relay

expect() { # <what> <status> <curl args...>
  local what=$1 want=$2 got; shift 2
  got=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "$@" || true)
  if [ "$got" = "$want" ]; then ok "wol-relay: $what ($got)"; else fail "wol-relay: $what: expected $want, got $got"; fi
}
expect "health"            200 "$base/health"
expect "wake with a token" 200 -X POST -H "Authorization: Bearer $token" "$base/wake/ci-target"
expect "wrong token"       401 -X POST -H "Authorization: Bearer wrong" "$base/wake/ci-target"
expect "no token"          401 -X POST "$base/wake/ci-target"

container=$prefix-wol-relay-wol-relay-1
if [ "$(docker inspect -f '{{.State.Health.Status}}' "$container")" = healthy ]; then
  ok "wol-relay: the image's own health check reports healthy"
else
  fail "wol-relay: the image's health check does not report healthy"
fi
running_as=$(docker exec "$container" id -u):$(docker exec "$container" id -g)
if [ "$running_as" = "$uid:$uid" ]; then ok "wol-relay: runs as $running_as"
else fail "wol-relay: runs as $running_as, not $uid:$uid"; fi
if docker exec -u 1000:1000 "$container" cat /run/secrets/config.json >/dev/null 2>&1; then
  fail "wol-relay: another uid can read the config"
else
  ok "wol-relay: no other uid can read the config"
fi

stops_cleanly wol-relay 5

if [ "$failures" -ne 0 ]; then
  printf '\n%d check(s) failed\n' "$failures"
  exit 1
fi
printf '\nall checks passed\n'
