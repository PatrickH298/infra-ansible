#!/usr/bin/env bash
# The authentik outpost must never be newer than the authentik it connects to:
# an outpost speaks its own version's API, and authentik only promises that
# outposts of its own version work. authentik is deployed from
# stacks/authentik in the same commit, so that is what this compares against.
#
#   outpost == authentik   ok
#   outpost <  authentik   ok, with a warning: merge the outpost's pending
#                          Renovate pull request
#   outpost >  authentik   fails: merge authentik's update first, then
#                          re-run this job
#
# Needs GNU sort. Reads nothing secret.
set -euo pipefail
cd "$(dirname "$0")/.."

# authentik is the stack beside this one, in the same commit.
AUTHENTIK_COMPOSE=../authentik/compose.yml

version_of() { # <image name> <file>: the first tag of that image in the file
  local image
  image=$(grep -m1 -oE "$1:[0-9][^@[:space:]\"]*" "$2") || true
  echo "${image##*:}"
}

outpost=$(version_of 'ghcr\.io/goauthentik/proxy' compose.yml)
[ -n "$outpost" ] || { echo "::error title=No outpost image::No ghcr.io/goauthentik/proxy:<version> in compose.yml"; exit 1; }

server=$(version_of 'ghcr\.io/goauthentik/server' "$AUTHENTIK_COMPOSE")
[ -n "$server" ] || { echo "::error title=No authentik version::No ghcr.io/goauthentik/server:<version> in $AUTHENTIK_COMPOSE"; exit 1; }

summary() { echo "$*"; [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "$*" >>"$GITHUB_STEP_SUMMARY"; }

if [ "$outpost" = "$server" ]; then
  summary "authentik outpost $outpost, the same as authentik on its VM (stacks/authentik)."
elif [ "$(printf '%s\n%s\n' "$outpost" "$server" | sort -V | tail -1)" = "$server" ]; then
  echo "::warning title=Outpost behind authentik::The outpost is $outpost, authentik runs $server: merge the outpost's Renovate pull request."
  summary "authentik outpost $outpost is behind authentik $server (stacks/authentik): merge the outpost's Renovate pull request."
else
  echo "::error title=Outpost ahead of authentik::The outpost would be $outpost, authentik runs $server. Merge authentik's update to $outpost first, then re-run this job."
  summary "authentik outpost $outpost would be newer than authentik $server (stacks/authentik). Merge authentik's update first, then re-run this job."
  exit 1
fi
