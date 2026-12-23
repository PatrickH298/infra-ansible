#!/usr/bin/env bash
# Which parts of CI a change needs: reads the changed paths, one per line, on
# stdin, and prints key=value lines for $GITHUB_OUTPUT. With --all, prints
# every key true (a push to main, the weekly run, a run by hand).
#
#   ansible   the end-to-end test: anything but stacks/, the inventory,
#             files/, docs and examples, which the lint job checks, and
#             images/, which has its own workflow
#   <group>   stacks/<group>'s compose checks and smoke tests (stacks-<group>.yml):
#             its directory, its workflow, or a stack its tests use
#
# A change to CI itself (ci.yml, this script) runs everything.
set -euo pipefail

groups=(authentik ip-valet panda traefik-crowdsec traefik-internal)
# What each group's smoke test takes from the stacks beside it.
declare -A uses=(
  [authentik]="traefik-crowdsec"
  [ip-valet]="traefik-crowdsec authentik"
)

declare -A run=([ansible]=false)
for g in "${groups[@]}"; do run[$g]=false; done

all() { for k in "${!run[@]}"; do run[$k]=true; done; }

if [ "${1:-}" = --all ]; then
  all
else
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    case $path in
      .github/workflows/ci.yml | ci/changes.sh) all ;;
      stacks/*)
        g=${path#stacks/}; g=${g%%/*}
        [ -z "${run[$g]+x}" ] || run[$g]=true ;;
      .github/workflows/stacks-*.yml)
        g=${path#.github/workflows/stacks-}; g=${g%.yml}
        [ -z "${run[$g]+x}" ] || run[$g]=true ;;
      inventory/* | files/* | docs/* | examples/* | images/* | *.md | renovate.json | .github/workflows/*) ;;
      *) run[ansible]=true ;;
    esac
  done
  for g in "${!uses[@]}"; do
    for used in ${uses[$g]}; do
      [ "${run[$used]}" = false ] || run[$g]=true
    done
  done
fi

for k in ansible "${groups[@]}"; do printf '%s=%s\n' "$k" "${run[$k]}"; done
