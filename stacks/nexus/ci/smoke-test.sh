#!/usr/bin/env bash
# Deploys stacks the way infra-ansible does on Nexus, then checks each one:
#  - a copy of the stack's directory, .env with DOCKER_GID (and COMPOSE_FILE
#    with ci/overlays/<stack>.yaml where the runner lacks Nexus's hardware,
#    or where Nexus's setting lives in the stack's data),
#    the files the inventory places (secrets as links to files under
#    /srv/secrets, with throwaway values), and the dataset directories the
#    named volumes bind to, owned as the inventory's dirs make them;
#  - the networks other stacks create (Traefik's traefik-<app>, internal;
#    alert-apps), made first;
#  - `docker compose up --detach --wait`: every container healthy;
#  - no anonymous volume, which each daily run would start empty;
#  - Traefik can reach each routed service over its network;
#  - what the stack is for (below), then a stop within 120 s of SIGTERM.
# A stack that needs another running (listed in needs) gets it started first.
#
# It writes under /mnt and /srv/secrets, the paths Nexus uses, so run it on a
# disposable machine only (CI's runners). It refuses where /mnt/nvmepool
# exists and is not its own.
#
#   ci/smoke-test.sh                 every stack that can start here
#   ci/smoke-test.sh alert bytedav   those stacks
#   KEEP_RUNNING=1                   leave everything up afterwards
#   SKIP_PULL=1                      use the images already present
#   DOCKERHUB_MIRROR=mirror.gcr.io   pull Docker Hub's images from a mirror
#                                    (same digests), when Docker Hub
#                                    rate-limits the machine
set -euo pipefail
cd "$(dirname "$0")/.."
repo=$PWD

prefix=smoke
work=$(mktemp -d)
failures=0
marker=/mnt/nvmepool/.nexus-pub-smoke-test
curl_image=curlimages/curl:8.24.0@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c
if [ -n "${DOCKERHUB_MIRROR:-}" ]; then curl_image=$DOCKERHUB_MIRROR/curlimages/curl@${curl_image##*@}; fi
sudo=()
if [ "$(id -u)" != 0 ]; then sudo=(sudo); fi

# Stacks that need what only Nexus reaches: authentik, Cloudflare's API with
# a real token, ip-valet's API and the router. ci/check-compose.sh checks them.
not_here=(authentik-proxy-outpost cloudflareddns ipvalet)

# Owners of dataset directories, as Nexus's inventory creates them (dirs).
# Anything else: root.
declare -A dir_owner=(
  [/mnt/nvmepool/encrypted-parent/docker-volumes/alert/data]=5945:5945
  [/mnt/nvmepool/encrypted-parent/docker-volumes/komga/data]=2002:2000
  [/mnt/nvmepool/encrypted-parent/docker-volumes/step-ca/data]=24184:24184
  [/mnt/nvmepool/encrypted-parent/docker-volumes/suwayomi/data]=24185:24185
  [/mnt/nvmepool/encrypted-parent/docker-volumes/paperless/data]=6952:6952
  [/mnt/nvmepool/encrypted-parent/docker-volumes/paperless/media]=6952:6952
  [/mnt/hddpool/encrypted-parent/group-replicated/suwayomi/downloads]=24185:24185
  [/mnt/nvmepool/encrypted-parent/docker-volumes/syncthing/config/]=24183:24183
  [/mnt/nvmepool/encrypted-parent/docker-volumes/minecraft/data]=24186:24186
)

# Seconds `up --wait` may take, as the inventory's wait_timeout.
declare -A wait_timeout=([immich]=900 [paperless]=900 [ha]=600 [minecraft]=900)

# Stacks another stack needs running first: its network, its API. Started
# before it, without checks of their own.
# None today.
declare -A needs=()

ok()   { printf 'ok:   %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; failures=$((failures + 1)); }
section() { printf '\n== %s\n' "$*"; }

compose() { # <stack> <args...>: Compose in the deployed copy, as infra-ansible runs it: as root,
  # which reads the env files under /srv/secrets (root, mode 0600)
  local stack=$1; shift
  (cd "$work/stacks/$stack" && "${sudo[@]}" docker compose --project-name "$prefix-$stack" "$@")
}

stacks=("$@")
if [ "${#stacks[@]}" -eq 0 ]; then
  mapfile -t stacks < <(find . -mindepth 2 -maxdepth 2 -name compose.yaml -not -path './ci/*' -printf '%h\n' \
    | sed 's|^\./||' | sort | grep -vxF -f <(printf '%s\n' "${not_here[@]}"))
fi

deployed=()
created_nets=()
cleanup() {
  local rc=$?
  if [ "${KEEP_RUNNING:-}" = 1 ]; then
    printf '\nLeft running (KEEP_RUNNING=1). Work directory: %s\n' "$work"
    exit "$rc"
  fi
  if [ "$rc" -ne 0 ] || [ "$failures" -ne 0 ]; then
    for stack in "${deployed[@]}"; do
      printf '\n--- %s\n' "$stack"; compose "$stack" ps -a || true
      compose "$stack" logs --no-color --tail 40 || true
    done
  fi
  for stack in "${deployed[@]}"; do compose "$stack" down --volumes --remove-orphans --timeout 30 >/dev/null 2>&1 || true; done
  for net in "${created_nets[@]}"; do docker network rm "$net" >/dev/null 2>&1 || true; done
  if [ -f "$marker" ]; then
    "${sudo[@]}" rm -rf /mnt/nvmepool /mnt/hddpool /mnt/scratch /srv/secrets
  fi
  "${sudo[@]}" rm -rf "$work"
  exit "$rc"
}
trap cleanup EXIT

if [ -e /mnt/nvmepool ] && [ ! -f "$marker" ]; then
  echo "/mnt/nvmepool exists and is not this test's: this looks like Nexus. Not running here."
  trap - EXIT; rm -rf "$work"; exit 1
fi
"${sudo[@]}" mkdir -p /mnt/nvmepool
"${sudo[@]}" touch "$marker"

# A file of the stack's, written as infra-ansible writes secrets: under
# /srv/secrets, with its owner and mode.
secret() { # <path> <owner> <mode> <content>
  "${sudo[@]}" install -d -m 0700 "$(dirname "$1")"
  printf '%s' "$4" | "${sudo[@]}" install -m "$3" -o "${2%%:*}" -g "${2##*:}" /dev/stdin "$1"
}
link() { # <stack> <path in the stack> <target>: a file the inventory places as a link
  mkdir -p "$(dirname "$work/stacks/$1/$2")"
  ln -sfn "$3" "$work/stacks/$1/$2"
}

# The inventory's files and secrets, with throwaway values.
place() { # <stack>
  case $1 in
    bytedav)
      local hash
      hash=$(docker run --rm --entrypoint htpasswd "$(compose bytedav config --images | head -n1)" -nbB ci ci-password)
      secret /srv/secrets/bytedav/htpasswd 4115:4115 0400 "$hash"
      link bytedav htpasswd /srv/secrets/bytedav/htpasswd
      # The shared media dataset, with a file in it.
      "${sudo[@]}" mkdir -p /mnt/hddpool/encrypted-parent/bb-media
      printf 'media\n' | "${sudo[@]}" tee /mnt/hddpool/encrypted-parent/bb-media/ci.txt >/dev/null
      "${sudo[@]}" chmod 0644 /mnt/hddpool/encrypted-parent/bb-media/ci.txt ;;
    beszel)
      "${sudo[@]}" mkdir -p /mnt/hddpool/encrypted-parent/bb-media/.beszel /mnt/scratch/.beszel ;;
    komga)
      # A book in the manga library (a CBZ is a zip of images), readable by
      # Komga's group as on Nexus.
      local book=/mnt/hddpool/encrypted-parent/bb-media/media/manga/ci-series/ci-book.cbz
      "${sudo[@]}" mkdir -p "$(dirname "$book")"
      python3 -c 'import base64, sys, zipfile
png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg==")
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("001.png", png)' "$work/ci-book.cbz"
      "${sudo[@]}" install -m 0644 "$work/ci-book.cbz" "$book" ;;
    immich)
      secret /srv/secrets/immich.env root:root 0600 $'DB_PASSWORD=ci-immich\nPOSTGRES_PASSWORD=ci-immich\n'
      # The server's cache, on the scratch disk as on Nexus.
      "${sudo[@]}" mkdir -p /mnt/scratch/immich/cache ;;
    paperless)
      secret /srv/secrets/paperless.env root:root 0600 $'PAPERLESS_SECRET_KEY=ci-secret-key\nPAPERLESS_DBPASS=ci-paperless\n'
      secret /srv/secrets/paperless-db.env root:root 0600 $'POSTGRES_PASSWORD=ci-paperless\n' ;;
  esac
}

deploy() { # <stack>
  local stack=$1 dir=$work/stacks/$1 gid files=compose.yaml
  mkdir -p "$dir"
  (cd "$repo/$stack" && tar --exclude=.git -cf - .) | tar -xf - -C "$dir"
  if [ -f "$repo/ci/overlays/$stack.yaml" ]; then
    cp "$repo/ci/overlays/$stack.yaml" "$dir/ci-overlay.yaml"
    files=$files:ci-overlay.yaml
  fi
  gid=$(getent group docker | cut -d: -f3 || true)
  printf 'DOCKER_GID=%s\nCOMPOSE_FILE=%s\n' "${gid:-999}" "$files" >"$dir/.env"
  deployed+=("$stack")
  place "$stack"

  local config
  config=$(compose "$stack" config --format json)
  if [ -n "${DOCKERHUB_MIRROR:-}" ]; then
    local mirrored
    mirrored=$(jq -r --arg m "$DOCKERHUB_MIRROR" '.services | to_entries[] | .value.image as $i
        | ($i | split("/")) as $p
        | select(($p | length) < 2 or (($p[0] | test("[.:]") | not)) or $p[0] == "docker.io")
        | ($i | sub("^docker\\.io/"; "")) as $j
        | (if ($j | split("/") | length) == 1 then "library/" + $j else $j end) as $r
        | "  \(.key):\n    image: \($m)/\($r | sub(":[^@]+@"; "@"))"' <<<"$config")
    if [ -n "$mirrored" ]; then
      printf 'services:\n%s\n' "$mirrored" >"$dir/ci-mirror.yaml"
      sed -i "s|^COMPOSE_FILE=.*|&:ci-mirror.yaml|" "$dir/.env"
      config=$(compose "$stack" config --format json)
    fi
  fi

  # Dataset directories, as the inventory's dirs create them.
  local dev
  while IFS= read -r dev; do
    "${sudo[@]}" mkdir -p "$dev"
    "${sudo[@]}" chown "${dir_owner[$dev]:-0:0}" "$dev"
  done < <(jq -r '.volumes // {} | .[] | .driver_opts.device // empty' <<<"$config")

  # Networks other stacks create: Traefik's (internal), alert-apps.
  local net
  while IFS= read -r net; do
    docker network inspect "$net" >/dev/null 2>&1 && continue
    if [[ $net == traefik-* ]]; then docker network create --internal "$net" >/dev/null
    else docker network create "$net" >/dev/null; fi
    created_nets+=("$net")
  done < <(jq -r '.networks // {} | .[] | select(.external == true) | .name' <<<"$config")
}

up() { # <stack>
  local stack=$1 start=$SECONDS timeout=${wait_timeout[$1]:-300} attempt
  if [ "${SKIP_PULL:-}" != 1 ]; then
    # Registries rate-limit the addresses CI runners share (GHCR answers
    # "toomanyrequests"): a failed pull is tried again after a pause, so a
    # stack fails only when its images cannot be had.
    for attempt in 1 2 3 4; do
      if compose "$stack" pull --quiet; then break; fi
      if [ "$attempt" = 4 ]; then fail "$stack: its images could not be pulled"; return 1; fi
      echo "pull failed (attempt $attempt of 4); trying again in $((attempt * 60)) s"
      sleep $((attempt * 60))
    done
  fi
  if compose "$stack" up --detach --wait --wait-timeout "$timeout" --remove-orphans --quiet-pull; then
    ok "$stack: up and healthy in $((SECONDS - start)) s"
  else
    fail "$stack: not healthy within $timeout s"
    return 1
  fi
}

containers() { compose "$1" ps -a --format '{{.Name}}'; }

generic_checks() { # <stack>
  local stack=$1 c anon config
  # Every container has a health status and reports healthy (the image's own
  # check counts), or has finished with status 0.
  while IFS= read -r c; do
    local state health code
    state=$(docker inspect -f '{{.State.Status}}' "$c")
    health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$c")
    code=$(docker inspect -f '{{.State.ExitCode}}' "$c")
    if [ "$state" = running ] && [ "$health" = healthy ]; then ok "$c: healthy"
    elif [ "$state" = exited ] && [ "$code" = 0 ]; then ok "$c: finished with 0"
    else fail "$c: $state, health $health, exit code $code"; fi
  done < <(containers "$stack")

  # Anonymous volumes: a VOLUME the image declares that nothing maps.
  anon=$(for c in $(containers "$stack"); do
    docker inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{$.Name}} {{.Destination}} {{.Name}}{{"\n"}}{{end}}{{end}}' "$c"
  done | awk '$3 ~ /^[0-9a-f]{64}$/ {print $1 " " $2}')
  if [ -z "$anon" ]; then ok "$stack: no anonymous volumes"
  else fail "$stack: anonymous volumes, started empty by every daily run: $anon"; fi

  # Traefik reaches each routed service over its network, at its port.
  config=$(compose "$stack" config --format json)
  local svc net port code ip
  while IFS=$'\t' read -r svc net port; do
    ip=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$net\").IPAddress}}" "$(compose "$stack" ps -q "$svc")")
    code=$(docker run --rm --network "$net" "$curl_image" -sS -o /dev/null -w '%{http_code}' --max-time 15 \
      "http://$ip:$port/" || true)
    if [[ $code =~ ^[1-4][0-9][0-9]$ ]]; then ok "$stack/$svc: answers Traefik's network $net on port $port ($code)"
    else fail "$stack/$svc: no answer on $net port $port (got '$code')"; fi
  done < <(jq -r '.services | to_entries[] | select(.value.labels["traefik.enable"] == "true")
      | [.key, .value.labels["traefik.docker.network"],
         (.value.labels | to_entries[] | select(.key | test("^traefik\\.http\\.services\\..*\\.loadbalancer\\.server\\.port$")) | .value)]
      | @tsv' <<<"$config")
}

# What each stack is for, beyond being healthy.
specific_checks() { # <stack>
  local code
  case $1 in
    alert)
      # Beszel and Uptime Kuma reach Gotify by its old container name.
      code=$(docker run --rm --network alert-apps "$curl_image" -sS -o /dev/null -w '%{http_code}' --max-time 10 http://alert/health || true)
      if [ "$code" = 200 ]; then ok "alert: Gotify answers as \"alert\" on alert-apps"
      else fail "alert: Gotify as \"alert\" on alert-apps answered '$code'"; fi ;;
    bytedav)
      local ip
      ip=$(docker inspect -f '{{(index .NetworkSettings.Networks "traefik-bytedav").IPAddress}}' "$(compose bytedav ps -q bytedav)")
      code=$(docker run --rm --network traefik-bytedav "$curl_image" -sS -o /dev/null -w '%{http_code}' --max-time 10 -X PROPFIND -H 'Depth: 1' "http://$ip:8080/" || true)
      if [ "$code" = 401 ]; then ok "bytedav: refuses without credentials"; else fail "bytedav: without credentials: '$code'"; fi
      code=$(docker run --rm --network traefik-bytedav "$curl_image" -sS -o /dev/null -w '%{http_code}' --max-time 10 -u ci:ci-password -X PROPFIND -H 'Depth: 1' "http://$ip:8080/" || true)
      if [ "$code" = 207 ]; then ok "bytedav: lists the media with the password file's credentials"; else fail "bytedav: PROPFIND: '$code'"; fi
      code=$(docker run --rm --network traefik-bytedav "$curl_image" -sS -o /dev/null -w '%{http_code}' --max-time 10 -u ci:ci-password -X PUT --data x "http://$ip:8080/new.txt" || true)
      if [ "$code" = 401 ] || [ "$code" = 403 ] || [ "$code" = 405 ]; then ok "bytedav: refuses writes ($code)"; else fail "bytedav: PUT: '$code'"; fi ;;
    komga)
      # Komga, as its own uid, writes its database to the data directory (an
      # admin account is created), and reads the manga library: a scan finds
      # the book place() put there.
      local ip books=0
      ip=$(docker inspect -f '{{(index .NetworkSettings.Networks "traefik-komga").IPAddress}}' "$(compose komga ps -q komga)")
      komga_api() { docker run --rm --network traefik-komga "$curl_image" -fsS --max-time 15 "$@"; }
      if komga_api -o /dev/null -X POST -H 'X-Komga-Email: ci@example.com' -H 'X-Komga-Password: ci-Password-1' \
           "http://$ip:25600/api/v1/claim"; then ok "komga: an admin account is created"
      else fail "komga: claiming the server failed"; fi
      komga_api -o /dev/null -u ci@example.com:ci-Password-1 -H 'Content-Type: application/json' \
        -d '{"name": "manga", "root": "/volumes/manga"}' "http://$ip:25600/api/v1/libraries" || true
      for _ in $(seq 1 30); do
        books=$(komga_api -u ci@example.com:ci-Password-1 "http://$ip:25600/api/v1/books?size=1" | jq -r '.totalElements' || true)
        [ "$books" = 1 ] && break
        sleep 2
      done
      if [ "$books" = 1 ]; then ok "komga: a scan of /volumes/manga finds its book"
      else fail "komga: a scan of /volumes/manga found '$books' books, not 1"; fi ;;
    suwayomi)
      # Its settings and database on the data dataset, written as its uid.
      local data=/mnt/nvmepool/encrypted-parent/docker-volumes/suwayomi/data
      local downloads=/mnt/hddpool/encrypted-parent/group-replicated/suwayomi/downloads owner
      owner=$("${sudo[@]}" stat -c %u:%g "$data/server.conf" || true)
      if [ "$owner" = 24185:24185 ]; then ok "suwayomi: its settings are on the data dataset, owned by 24185:24185"
      else fail "suwayomi: its settings on the data dataset are owned by '$owner', not 24185:24185"; fi
      owner=$("${sudo[@]}" stat -c %u:%g "$data" "$downloads" | sort -u | paste -sd' ' || true)
      if [ "$owner" = 24185:24185 ]; then ok "suwayomi: its dataset directories still belong to 24185:24185"
      else fail "suwayomi: its dataset directories belong to '$owner', not 24185:24185"; fi
      # A download lands on the downloads dataset, mounted over the data's
      # downloads directory, not in the data.
      if compose suwayomi exec -T suwayomi touch /home/suwayomi/.local/share/Tachidesk/downloads/ci-download \
         && "${sudo[@]}" test -f "$downloads/ci-download" && ! "${sudo[@]}" test -e "$data/downloads/ci-download"; then
        ok "suwayomi: downloads land on the downloads dataset"
      else fail "suwayomi: a file written to its downloads is not on the downloads dataset"; fi
      "${sudo[@]}" rm -f "$downloads/ci-download"
      # Healthy with its own sign-in on (ci/overlays/suwayomi.yaml), as on
      # Nexus: the API refuses a request without credentials.
      code=$(compose suwayomi exec -T suwayomi curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
        http://127.0.0.1:4567/api/v1/settings/about || true)
      if [ -n "$code" ] && [ "$code" != 200 ] && [ "$code" != 000 ]; then ok "suwayomi: healthy with its own sign-in on (the API answers $code without credentials)"
      else fail "suwayomi: its own sign-in is not on (the API answered '$code' without credentials)"; fi ;;
    syncthing)
      # Your devices connect on the published port.
      if timeout 5 bash -c '</dev/tcp/127.0.0.1/22000' 2>/dev/null; then ok "syncthing: listens for devices on the published TCP 22000"
      else fail "syncthing: nothing listens on the published TCP 22000"; fi
      # Its keys and configuration are on the config dataset, written as
      # 24183:24183 (PUID, PGID).
      local owner
      owner=$("${sudo[@]}" stat -c %u:%g /mnt/nvmepool/encrypted-parent/docker-volumes/syncthing/config/cert.pem || true)
      if [ "$owner" = 24183:24183 ]; then ok "syncthing: its keys are on the config dataset, owned by 24183:24183"
      else fail "syncthing: its keys on the config dataset are owned by '$owner', not 24183:24183"; fi ;;
    step-ca)
      # The CA it created on its first start is on the data dataset, written
      # as its uid; the directory still belongs to it (nocopy).
      local owner data=/mnt/nvmepool/encrypted-parent/docker-volumes/step-ca/data
      owner=$("${sudo[@]}" stat -c %u:%g "$data" "$data/certs/root_ca.crt" | sort -u | paste -sd' ' || true)
      if [ "$owner" = 24184:24184 ]; then ok "step-ca: its CA and its directory on the data dataset belong to 24184:24184"
      else fail "step-ca: its CA and its directory on the data dataset belong to '$owner', not 24184:24184"; fi ;;
    paperless)
      # The documents are on the stack's NVMe dataset, not the HDD pool.
      local media=/mnt/nvmepool/encrypted-parent/docker-volumes/paperless/media
      if compose paperless exec -T webserver touch /usr/src/paperless/media/ci-document \
         && "${sudo[@]}" test -f "$media/ci-document"; then
        ok "paperless: the documents are on the stack's NVMe dataset"
      else fail "paperless: a file written to its media is not in $media"; fi
      "${sudo[@]}" rm -f "$media/ci-document"
      # Rootless: started as 6952, so the image maps no uid, and usermod
      # never re-owns the application (14 min on Nexus).
      local log
      log=$(compose paperless logs --no-color webserver 2>&1 || true)
      if grep -qF 'running under a user (6952:6952)' <<<"$log" && ! grep -qF 'Mapping UID' <<<"$log"; then
        ok "paperless: starts as 6952:6952, with no uid mapping"
      else fail "paperless: did not start rootless as 6952:6952"; fi ;;
    minecraft)
      # The server writes its world and settings as its uid (UID, GID).
      local owner
      owner=$("${sudo[@]}" stat -c %u:%g /mnt/nvmepool/encrypted-parent/docker-volumes/minecraft/data/server.properties || true)
      if [ "$owner" = 24186:24186 ]; then ok "minecraft: its settings are on the data dataset, owned by 24186:24186"
      else fail "minecraft: its settings on the data dataset are owned by '$owner', not 24186:24186"; fi ;;
    uptime-kuma)
      # Uptime Kuma reaches the socket proxy by its old container name, and
      # the proxy reads the Docker API with the docker group's gid.
      code=$(compose uptime-kuma exec -T uptime-kuma curl -sS -o /dev/null -w '%{http_code}' --max-time 10 http://dockerproxy-kuma:2375/v1.43/containers/json || true)
      if [ "$code" = 200 ]; then ok "uptime-kuma: lists containers through dockerproxy-kuma"
      else fail "uptime-kuma: dockerproxy-kuma answered '$code'"; fi ;;
    immich)
      # Postgres 19 in data/19, the layout Immich's image keeps on the old
      # mount point, with vchord for Immich.
      local pgdata=/mnt/nvmepool/encrypted-parent/docker-volumes/immich/postgress version vchord
      version=$("${sudo[@]}" cat "$pgdata/19/PG_VERSION" 2>/dev/null || true)
      if [ "$version" = 19 ]; then ok "immich: the database's cluster is Postgres 19, in postgress/19"
      else fail "immich: expected Postgres 19 in postgress/19, found '$version'"; fi
      vchord=$(compose immich exec -T database psql -U postgres -d immich -tAc \
        "SELECT current_setting('server_version_num')::int / 10000 || ' ' || extversion FROM pg_extension WHERE extname = 'vchord'" || true)
      if [[ $vchord == "19 "* ]]; then ok "immich: Postgres 19 runs, with vchord ${vchord#19 }"
      else fail "immich: expected Postgres 19 with vchord, got '$vchord'"; fi ;;
    beszel)
      if compose beszel exec -T beszel-agent test -S /beszel_socket/beszel.sock; then ok "beszel: the agent listens on the shared socket"
      else fail "beszel: no agent socket"; fi ;;
  esac
}

ensure_running() { # <stack>: a stack another needs, deployed and started, or started again
  local stack=$1
  if [[ " ${deployed[*]} " == *" $stack "* ]]; then
    compose "$stack" up --detach --wait --wait-timeout "${wait_timeout[$stack]:-300}" --quiet-pull >/dev/null
  else
    deploy "$stack" && up "$stack"
  fi
}

stops_cleanly() { # <stack>
  local stack=$1 start=$SECONDS took
  compose "$stack" stop --timeout 120 >/dev/null 2>&1
  took=$((SECONDS - start))
  if [ "$took" -le 100 ]; then ok "$stack: stops in $took s"
  else fail "$stack: stop took $took s (infra-ansible waits 120 s, then kills)"; fi
}

for stack in "${stacks[@]}"; do
  section "$stack"
  if [ -n "${needs[$stack]:-}" ] && ! ensure_running "${needs[$stack]}"; then
    fail "$stack: ${needs[$stack]}, which it needs, would not start"
    continue
  fi
  deploy "$stack"
  if up "$stack"; then
    generic_checks "$stack"
    specific_checks "$stack"
    stops_cleanly "$stack"
  fi
done

if [ "$failures" -ne 0 ]; then
  printf '\n%d check(s) failed\n' "$failures"
  exit 1
fi
printf '\nall checks passed\n'
