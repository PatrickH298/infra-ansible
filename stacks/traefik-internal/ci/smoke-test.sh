#!/usr/bin/env bash
# End-to-end smoke test for the internal ingress, run by CI on every change.
#
# Deploys the stack the way infra-ansible's stacks role does, with every
# overlay Nexus uses: the checkout without .git, the files the inventory places
# (compose.override.yaml, a client CA, the Cloudflare token as a link to a host
# file), .env with DOCKER_GID first, then `pull`, `up --wait` and the role's
# health rule. Then it checks behaviour, not just that containers start:
# redirects, TLS policy, headers, allowlists, forward auth, the dashboard, the
# mTLS entry point and routes, socket proxy allowlists, the container
# hardening, the bind volumes, a daily run's stop and start, and that a
# malformed setting fails closed.
#
# No ACME traffic: the CA address is unreachable, and the test brings its own
# certificate for *.example.test. Everything it creates lives in a temporary
# directory and in Docker objects named ci-* or traefik-ci*, removed on exit.
#
# Needs Docker with compose, git, curl, openssl and jq. Run from anywhere:
#   ci/smoke-test.sh
# Variables:
#   KEEP_RUNNING=1   leave everything up afterwards
#   SKIP_IPV6=1      no IPv6 on Traefik's network, and no IPv6 checks (for
#                    kernels without IPv6; ci/compose.no-ipv6.yaml)
#   SKIP_PULL=1      use the images already on this machine (when the registry
#                    rate-limits it); `up` still pulls any that are missing
set -euo pipefail

cd "$(dirname "$0")/.."
project=traefik-ci
work=$(mktemp -d)
stack=$work/opt/stacks/$project # /opt/stacks/<name> on a host
host_secrets=$work/srv/secrets/traefik # /srv/secrets/traefik
volume_dir=$work/volumes # Nexus's dataset
pki=$work/pki # test CAs and client certificates
domain=example.test
host=whoami.$domain
export WHOAMI_HOST=$host # examples/whoami
failures=0

log()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
pass() { printf '  \033[32mok\033[0m   %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; failures=$((failures + 1)); }
check() { # check <description> <command...>: passes when the command succeeds
  local d=$1; shift
  if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi
}
check_not() { # check_not <description> <command...>: passes when the command fails
  local d=$1; shift
  if "$@" >/dev/null 2>&1; then fail "$d"; else pass "$d"; fi
}
# As infra-ansible runs it: by project name, from the stack's directory.
stack_compose() { (cd "$stack" && docker compose --project-name "$project" "$@"); }
app=(docker compose --project-name ci-whoami -f "$stack/examples/whoami/compose.yaml")
# curl to the published ports on this machine, whatever the host name, never
# through a proxy from the environment.
c() {
  curl -sS --noproxy '*' --max-time 10 --connect-to ::127.0.0.1: \
    --cacert "$pki/server.pem" "$@"
}
status() { c -o /dev/null -w '%{http_code}' "$@" || true; }
with_cert() { c --cert "$pki/$1.pem" --key "$pki/$1.key" "${@:2}"; } # with_cert <client> <curl args>
cert_status() { with_cert "$1" -o /dev/null -w '%{http_code}' "${@:2}" || true; }
wait_for() { # wait_for <status> <curl args>: until the request answers that status
  local want=$1; shift
  for _ in $(seq 1 30); do
    [ "$(status "$@")" = "$want" ] && return 0
    sleep 2
  done
  return 1
}
alert_for() { # alert_for <alert> <curl args>: the handshake ends with that TLS alert
  local want=$1 out; shift
  out=$(c -o /dev/null "$@" 2>&1 || true)
  grep -q "alert $want" <<< "$out"
}
tls_alert() { # tls_alert <alert text> <openssl s_client options>: the server's own alert
  local want=$1 out; shift
  out=$(openssl s_client -connect 127.0.0.1:443 -servername "$host" "$@" </dev/null 2>&1 || true)
  grep -q "$want" <<< "$out"
}
# infra-ansible's health rule (roles/stacks/tasks/health.yml): every container
# running and healthy (or without a health check), or exited with status 0.
healthy() {
  docker compose --project-name "$project" ps --all --format json | jq -s -e '
    length > 0 and all(.[]; (.State == "running" and (.Health == "" or .Health == "healthy"))
                            or (.State == "exited" and .ExitCode == 0))'
}
write_env() { # write_env [extra lines]: .env as infra-ansible writes it
  local no_ipv6=
  [ "${SKIP_IPV6:-0}" != 1 ] || no_ipv6=:ci/compose.no-ipv6.yaml
  {
    echo "# Written by Ansible from infra-ansible's inventory; DOCKER_GID is this host's."
    echo "DOCKER_GID=$(getent group docker | cut -d: -f3)"
    cat <<EOF
COMPOSE_FILE=compose.yaml:overlays/mtls-entrypoint.yaml:overlays/dashboard.yaml:overlays/bind-volumes.yaml:compose.override.yaml:ci/compose.test.yaml${no_ipv6}
ACME_DNS_DOMAIN=$domain
ACME_CA_SERVER=https://127.0.0.1:9/directory
VOLUME_DIR=$volume_dir
MTLS_ENTRYPOINT_CA=ci
MTLS_CLIENT_CAS=ci-pinned
DASHBOARD_HOST=traefik.$domain
DASHBOARD_MIDDLEWARES=authentik@file
AUTHENTIK_OUTPOST_URL=http://ci-outpost:9000
ACCESS_LOG=true
EOF
    printf '%s\n' "$@"
  } > "$stack/.env"
  chmod 0600 "$stack/.env"
}

cleanup() {
  local rc=$?
  if [ "$rc" -ne 0 ] || [ "$failures" -ne 0 ]; then
    log "logs (failure)"
    stack_compose ps -a || true
    stack_compose logs --no-color --tail=80 || true
  fi
  if [ "${KEEP_RUNNING:-0}" != 1 ]; then
    docker rm -f ci-apps ci-outpost >/dev/null 2>&1 || true
    "${app[@]}" down --remove-orphans >/dev/null 2>&1 || true
    stack_compose down --volumes --remove-orphans >/dev/null 2>&1 || true
    # The volume directory belongs to Traefik's uid now.
    docker run --rm --network none -v "$work:/work" --entrypoint rm "$traefik_image" -rf /work/volumes >/dev/null 2>&1 || true
    rm -rf "$work"
  else
    printf '\nLeft running; files in %s\n' "$work"
  fi
}
traefik_image=$(sed -n 's/^ *image: \(traefik:.*\)$/\1/p' compose.yaml | head -n1)
trap cleanup EXIT

log "stage the stack as infra-ansible does"
mkdir -p "$stack" "$host_secrets" "$volume_dir" "$pki"
# The checkout without .git: tracked files and new ones git does not ignore.
git ls-files -z --cached --others --exclude-standard \
  | while IFS= read -r -d '' f; do [ -e "$f" ] && printf '%s\0' "$f"; done \
  | tar --null -T - -cf - | tar -xf - -C "$stack"

# The test server certificate, for every name under the test domain.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
  -subj "/CN=$domain" -addext "subjectAltName=DNS:$domain,DNS:*.$domain" \
  -keyout "$pki/server.key" -out "$pki/server.pem" 2>/dev/null
mkdir -p "$stack/traefik/dynamic/ci-test.local"
install -m 0644 "$pki/server.pem" "$stack/traefik/dynamic/ci-test.local/cert.pem"
install -m 0644 "$pki/server.key" "$stack/traefik/dynamic/ci-test.local/key.pem"
cat > "$stack/traefik/dynamic/ci-test.local/certificate.yaml" <<'EOF'
tls:
  certificates:
    - certFile: /etc/traefik/dynamic/ci-test.local/cert.pem
      keyFile: /etc/traefik/dynamic/ci-test.local/key.pem
EOF

# Test CAs and client certificates, as docs/operations.md issues them.
make_ca() { # make_ca <name>
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
    -subj "/CN=$1" -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$pki/$1.key" -out "$pki/$1.pem" 2>/dev/null
}
issue() { # issue <ca> <client> <extendedKeyUsage>
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$2" \
    -keyout "$pki/$2.key" -out "$pki/$2.csr" 2>/dev/null
  openssl x509 -req -in "$pki/$2.csr" -CA "$pki/$1.pem" -CAkey "$pki/$1.key" \
    -set_serial "0x$(openssl rand -hex 16)" -days 1 -out "$pki/$2.pem" -extfile <(printf '%s\n' \
      "basicConstraints=critical,CA:FALSE" "keyUsage=critical,digitalSignature" \
      "extendedKeyUsage=$3") 2>/dev/null
}
make_ca ci-ca && issue ci-ca worker clientAuth && issue ci-ca server-only serverAuth
make_ca pinned-ca && issue pinned-ca pinned-client clientAuth
make_ca rogue-ca && issue rogue-ca rogue clientAuth

# The files the inventory places.
install -m 0644 compose.override.example.yaml "$stack/compose.override.yaml"
install -m 0644 "$pki/ci-ca.pem" "$stack/traefik/client-ca/ci.pem"
install -m 0644 "$pki/pinned-ca.pem" "$stack/traefik/client-ca/ci-pinned.pem"
# The token, written from the vault on the host, linked from the stack. Never
# used: no ACME traffic.
printf 'ci-dummy-token' > "$host_secrets/cf_dns_api_token"
chmod 0444 "$host_secrets/cf_dns_api_token"
ln -s "$host_secrets/cf_dns_api_token" "$stack/secrets/cf_dns_api_token"
# The bind volume's directory (the inventory's host_dirs), holding an
# acme.json copied in from the hand-built stack with the wrong mode.
mkdir -p "$volume_dir/acme"
printf '{}\n' > "$volume_dir/acme/acme.json"
chmod 0644 "$volume_dir/acme/acme.json"
write_env

log "deploy: pull, then up --wait, as infra-ansible does"
if [ "${SKIP_PULL:-0}" != 1 ]; then
  stack_compose pull --quiet --ignore-buildable
fi
stack_compose up --detach --wait --wait-timeout 600 --remove-orphans --quiet-pull
check "infra-ansible's health rule: every container healthy or exited 0" healthy

log "applications"
"${app[@]}" up --detach --wait --wait-timeout 120 --quiet-pull
whoami_image=$(docker inspect -f '{{.Config.Image}}' "$("${app[@]}" ps -q whoami)")
# A stand-in for the authentik outpost: answers 200 to every request, so
# forward auth lets everything through while it runs.
docker run -d --name ci-outpost --network traefik-example --network-alias ci-outpost \
  --user 65532:65532 --read-only --cap-drop ALL --security-opt no-new-privileges:true \
  "$whoami_image" --port 9000 >/dev/null
# One echo server behind several routers, one per behaviour under test.
labels=(
  --label traefik.enable=true
  --label traefik.docker.network=traefik-example
  --label traefik.http.services.ci-apps.loadbalancer.server.port=8080
  # HTTP on purpose: wins over the redirect, which has the lowest priority.
  --label "traefik.http.routers.ci-plain.rule=Host(\`plain.$domain\`)"
  --label traefik.http.routers.ci-plain.entrypoints=web
  --label "traefik.http.routers.ci-lan.rule=Host(\`lan.$domain\`)"
  --label traefik.http.routers.ci-lan.middlewares=personalallowlist@file
  --label "traefik.http.routers.ci-ha.rule=Host(\`ha.$domain\`)"
  --label traefik.http.routers.ci-ha.middlewares=haallowlist@file
  --label "traefik.http.routers.ci-signed-in.rule=Host(\`signed-in.$domain\`)"
  --label traefik.http.routers.ci-signed-in.middlewares=authentik@file
  --label "traefik.http.routers.ci-mtls.rule=Host(\`mtls.$domain\`)"
  --label traefik.http.routers.ci-mtls.entrypoints=mtls
  --label "traefik.http.routers.ci-pinned.rule=Host(\`pinned.$domain\`)"
  --label traefik.http.routers.ci-pinned.tls.options=mtls-ci-pinned@file
  # One host on both entry points, as applications on Nexus do: an allowlisted
  # router on 443 and a certificate-only one on 48000.
  --label "traefik.http.routers.ci-both.rule=Host(\`both.$domain\`)"
  --label traefik.http.routers.ci-both.entrypoints=websecure
  --label traefik.http.routers.ci-both.middlewares=personalallowlist@file
  --label "traefik.http.routers.ci-both-mtls.rule=Host(\`both.$domain\`)"
  --label traefik.http.routers.ci-both-mtls.entrypoints=mtls
)
docker run -d --name ci-apps --network traefik-example \
  --user 65532:65532 --read-only --cap-drop ALL --security-opt no-new-privileges:true \
  "${labels[@]}" "$whoami_image" --port 8080 >/dev/null
check "HTTPS reaches the application" wait_for 200 "https://$host/"
check "every router loaded" wait_for 403 "https://lan.$domain/"

log "routing"
echo_body=$(c "https://$host/")
check "Traefik reaches the application from its fixed address 172.31.250.2 (compose.override.yaml)" \
  grep -q '^RemoteAddr: 172\.31\.250\.2:' <<< "$echo_body"
redirect=$(c -o /dev/null -w '%{http_code} %{redirect_url}' "http://$host/a/b?c=d" || true)
check "port 80 redirects permanently to https://$host/a/b?c=d (no port)" \
  test "$redirect" = "301 https://$host/a/b?c=d"
check "a router on port 80 on purpose wins over the redirect" test "$(status "http://plain.$domain/")" = 200

log "TLS policy"
check "TLS 1.2 is accepted" c -o /dev/null --tlsv1.2 --tls-max 1.2 "https://$host/"
check "TLS 1.3 is accepted" c -o /dev/null --tlsv1.3 "https://$host/"
check "TLS 1.1 is refused by the server" tls_alert 'alert protocol version' -tls1_1 -cipher 'DEFAULT:@SECLEVEL=0'
check "TLS 1.2 CBC suites are refused by the server" \
  tls_alert 'alert handshake failure' -tls1_2 -cipher ECDHE-ECDSA-AES128-SHA:ECDHE-RSA-AES128-SHA
check_not "unknown SNI gets no certificate (sniStrict)" c -k -o /dev/null https://unknown.test/

log "response headers (secure-headers on every router)"
headers=$(c -D - -o /dev/null "https://$host/")
check "HSTS for one year, subdomains, preload" \
  grep -qi '^strict-transport-security: max-age=31536000; includeSubDomains; preload' <<< "$headers"
check "X-Content-Type-Options: nosniff" grep -qi '^x-content-type-options: nosniff' <<< "$headers"
check "X-Frame-Options: SAMEORIGIN" grep -qi '^x-frame-options: SAMEORIGIN' <<< "$headers"
check "Referrer-Policy" grep -qi '^referrer-policy: strict-origin-when-cross-origin' <<< "$headers"
check_not "no Server header" grep -qi '^server:' <<< "$headers"

log "request headers clients could lie with are removed (strip-client-headers)"
echo_body=$(c "https://$host/" \
  -H 'X-Forwarded-For: 6.6.6.6' -H 'X-Real-Ip: 9.9.9.9' -H 'X-Client-IP: 7.7.7.7' \
  -H 'True-Client-IP: 7.7.7.7' -H 'CF-Connecting-IP: 7.7.7.7' -H 'Forwarded: for=7.7.7.7' \
  -H 'X-Original-URL: /admin' -H 'X_Auth_User: spoof' \
  -H 'X-Forwarded-Tls-Client-Cert: forged' -H 'X-Forwarded-Tls-Client-Cert-Info: forged')
check "the application answered" grep -qi "^Host: $host" <<< "$echo_body"
check_not "client X-Forwarded-For and X-Real-Ip discarded" grep -qE '6\.6\.6\.6|9\.9\.9\.9' <<< "$echo_body"
check_not "vendor client-address headers and Forwarded removed" grep -q '7\.7\.7\.7' <<< "$echo_body"
check_not "X-Original-URL removed" grep -qi '^X-Original-Url:' <<< "$echo_body"
check_not "aliasing header X_Auth_User removed" grep -qi '^X_Auth_User:' <<< "$echo_body"
check_not "forged client-certificate headers removed" grep -qi 'forged' <<< "$echo_body"
check "encoded NUL in the path is rejected" test "$(status "https://$host/a%00b")" = 400
check "encoded backslash in the path is rejected" test "$(status "https://$host/a%5Cb")" = 400

log "allowlists (traefik/dynamic/allowlists.yaml)"
check "personalallowlist refuses an address off the LAN" test "$(status "https://lan.$domain/")" = 403
check "haallowlist refuses an address off the LAN" test "$(status "https://ha.$domain/")" = 403

log "forward auth (AUTHENTIK_OUTPOST_URL, traefik/dynamic/authentik.yaml)"
check "a router behind authentik@file is served while the outpost lets it through" \
  test "$(status "https://signed-in.$domain/")" = 200
check_not "a client cannot send authentik's identity headers itself" grep -qi 'forged' <<< \
  "$(c "https://signed-in.$domain/" -H 'X-authentik-username: forged' -H 'X-authentik-groups: forged')"
docker stop ci-outpost >/dev/null
outage=$(status "https://signed-in.$domain/")
check "with the outpost down, nothing gets through (got $outage)" test "$outage" != 200
docker start ci-outpost >/dev/null

log "dashboard (overlays/dashboard.yaml)"
check "the dashboard answers at https://traefik.$domain/dashboard/" wait_for 200 "https://traefik.$domain/dashboard/"
middlewares=$(c "https://traefik.$domain/api/http/middlewares?per_page=100")
for mw in strip-client-headers secure-headers client-cert-info rate-limit public-chain https-redirect \
  strip-client-cert-headers personalallowlist haallowlist authentik; do
  # shellcheck disable=SC2016 # $n is a jq variable
  check "middleware $mw@file is defined and enabled" \
    jq -e --arg n "$mw@file" 'any(.[]; .name == $n and .status == "enabled")' <<< "$middlewares"
done
check "authentik@file calls the outpost's auth endpoint" \
  jq -e 'any(.[]; .name == "authentik@file" and .forwardAuth.address == "http://ci-outpost:9000/outpost.goauthentik.io/auth/traefik")' <<< "$middlewares"
routers=$(c "https://traefik.$domain/api/http/routers?per_page=100")
check "the dashboard router has the entry point's middlewares, then DASHBOARD_MIDDLEWARES" \
  jq -e 'any(.[]; .name == "traefik-dashboard@file"
    and .middlewares == ["strip-client-headers@file", "secure-headers@file", "authentik@file"])' <<< "$routers"
check "no router has an error" jq -e 'all(.[]; .status == "enabled")' <<< "$routers"
check "the API is not reachable on another host name" test "$(status "https://unrouted.$domain/api/overview")" = 404

log "mtls entry point (overlays/mtls-entrypoint.yaml, MTLS_ENTRYPOINT_CA)"
mtls=https://mtls.$domain:48000/
check "a certificate from the entry point's CA is accepted" test "$(cert_status worker "$mtls")" = 200
check "the application learns who connected (X-Forwarded-Tls-Client-Cert-Info)" \
  grep -qi '^X-Forwarded-Tls-Client-Cert-Info:.*CN%3Dworker' <<< "$(with_cert worker "$mtls")"
check_not "a client cannot forge it" grep -qi 'forged' <<< \
  "$(with_cert worker "$mtls" -H 'X-Forwarded-Tls-Client-Cert-Info: forged')"
check "no client certificate: refused (alert certificate required)" alert_for "certificate required" "$mtls"
check "a certificate from another CA: refused (alert unknown ca)" \
  alert_for "unknown ca" --cert "$pki/rogue.pem" --key "$pki/rogue.key" "$mtls"
check "right CA but no clientAuth usage: refused (alert bad certificate)" \
  alert_for "bad certificate" --cert "$pki/server-only.pem" --key "$pki/server-only.key" "$mtls"
check "TLS 1.2, even with a valid certificate: refused (alert protocol version)" \
  alert_for "protocol version" --tls-max 1.2 --cert "$pki/worker.pem" --key "$pki/worker.key" "$mtls"
check "secure-headers apply there too" grep -qi '^x-frame-options: SAMEORIGIN' <<< \
  "$(with_cert worker -D - -o /dev/null "$mtls")"
check "the entry point's routers are not on 443" test "$(status "https://mtls.$domain/")" = 404
# strictTLSOptions compares TLS options per entry point: the same host may have
# default options on 443 and the mtls option on 48000.
check "one host on both entry points: 443 applies its allowlist, no certificate asked" \
  test "$(status "https://both.$domain/")" = 403
check "one host on both entry points: 48000 serves a holder of a certificate" \
  test "$(cert_status worker "https://both.$domain:48000/")" = 200
check "one host on both entry points: 48000 still refuses anyone without one" \
  alert_for "certificate required" "https://both.$domain:48000/"

log "a route on 443 requiring a certificate (MTLS_CLIENT_CAS, mtls-<name>@file)"
pinned=https://pinned.$domain/
check "a certificate from its own CA is accepted" test "$(cert_status pinned-client "$pinned")" = 200
check "the entry point's CA opens nothing here (alert unknown ca)" \
  alert_for "unknown ca" --cert "$pki/worker.pem" --key "$pki/worker.key" "$pinned"
check "no client certificate: refused (alert certificate required)" alert_for "certificate required" "$pinned"
check "a session opened for another host cannot reach it (421: no domain fronting)" \
  test "$(status -H "Host: pinned.$domain" "https://$host/")" = 421
check "other routers on 443 need no certificate" test "$(status "https://$host/")" = 200

log "Docker socket proxy"
in_traefik() { stack_compose exec -T traefik wget -q -T 5 -O /dev/null "$@"; }
traefik_id=$(stack_compose ps -q traefik)
api=http://socket-proxy:2375/v1.44
check "Traefik may list containers" in_traefik "$api/containers/json"
check_not "Traefik may not create containers" in_traefik --post-data '{}' "$api/containers/create"
check_not "Traefik may not read container logs" in_traefik "$api/containers/$traefik_id/logs?stdout=1"
check_not "Traefik may not exec into containers" in_traefik --post-data '{}' "$api/containers/$traefik_id/exec"
check_not "the socket proxy has no route out" \
  docker run --rm --network traefik-socket-proxy --entrypoint wget "$traefik_image" -q -T 3 -O /dev/null http://1.1.1.1/

log "container hardening"
for svc in traefik socket-proxy; do
  inspect=$(docker inspect "$(stack_compose ps -q "$svc")")
  check "$svc: read-only root filesystem" jq -e '.[0].HostConfig.ReadonlyRootfs == true' <<< "$inspect"
  check "$svc: all capabilities dropped, none added" \
    jq -e '(.[0].HostConfig.CapDrop | index("ALL")) and ((.[0].HostConfig.CapAdd // []) | length == 0)' <<< "$inspect"
  check "$svc: no-new-privileges" jq -e '.[0].HostConfig.SecurityOpt | index("no-new-privileges:true")' <<< "$inspect"
  check "$svc: rotated logs (local driver)" jq -e '.[0].HostConfig.LogConfig.Type == "local"' <<< "$inspect"
  check "$svc: memory limit" jq -e '.[0].HostConfig.Memory > 0' <<< "$inspect"
  check "$svc: restart unless-stopped" jq -e '.[0].HostConfig.RestartPolicy.Name == "unless-stopped"' <<< "$inspect"
done
check "traefik runs as its own uid and gid, 24180" test "$(stack_compose exec -T traefik id -u):$(stack_compose exec -T traefik id -g)" = 24180:24180
check "the application runs as another uid than Traefik" \
  test "$(docker inspect -f '{{.Config.User}}' "$("${app[@]}" ps -q whoami)" | cut -d: -f1)" != 24180
check "socket-proxy runs as nobody" \
  test "$(docker inspect -f '{{.Config.User}}' "$(stack_compose ps -q socket-proxy)" | cut -d: -f1)" = 65534
check "containers are named <stack>-<service>-1" test "$(docker inspect -f '{{.Name}}' "$traefik_id")" = "/$project-traefik-1"

log "networks"
# The interface holding the default route must carry Traefik's address on its
# own network, even with ci/compose.test.yaml's network sorting first.
default_route=$(stack_compose exec -T traefik ip route | grep '^default' || true)
route_dev=$(awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}' <<< "$default_route")
own_ip=$(docker inspect -f "{{(index .NetworkSettings.Networks \"traefik-default\").IPAddress}}" "$traefik_id")
check "Traefik's default route, and so its published ports, stays on its own network ($own_ip)" \
  grep -q "inet $own_ip/" <<< "$(stack_compose exec -T traefik ip addr show dev "${route_dev:-none}" 2>&1 || true)"
if [ "${SKIP_IPV6:-0}" != 1 ]; then
  check "Traefik's own network has IPv6" \
    jq -e '.[0].EnableIPv6 == true' <<< "$(docker network inspect traefik-default)"
fi

log "state (overlays/bind-volumes.yaml)"
acme_dir=$(docker run --rm --network none -v "$volume_dir:/v:ro" --entrypoint stat "$traefik_image" -c '%u:%g %a' /v/acme)
check "the volume is VOLUME_DIR/acme, Traefik's alone ($acme_dir)" test "$acme_dir" = "24180:24180 700"
acme_file=$(docker run --rm --network none -v "$volume_dir:/v:ro" --entrypoint stat "$traefik_image" -c '%u:%g %a' /v/acme/acme.json)
check "a copied-in acme.json is repaired by volume-init ($acme_file)" test "$acme_file" = "24180:24180 600"
check_not "Traefik accepted it (no 'too open' error)" grep -qi 'too open' <<< "$(stack_compose logs traefik 2>&1)"
mapfile -t containers < <(stack_compose ps -aq)
anonymous=$(docker inspect "${containers[@]}" | jq -r '.[] | .Mounts[] | select(.Type == "volume" and (.Name | test("^[0-9a-f]{64}$"))) | .Destination')
check "no anonymous volumes${anonymous:+ (found: $anonymous)}" test -z "$anonymous"

log "a daily run: applications stop, then the ingress; then all start again"
docker rm -f ci-apps ci-outpost >/dev/null
"${app[@]}" down >/dev/null 2>&1
start=$(date +%s)
stack_compose down --remove-orphans --timeout 120 >/dev/null 2>&1
took=$(( $(date +%s) - start ))
check "the stack stops in well under 120 seconds (${took}s)" test "$took" -lt 60
check_not "its networks are removed with it" docker network inspect traefik-example
stack_compose up --detach --wait --wait-timeout 600 --remove-orphans --quiet-pull >/dev/null 2>&1
check "it starts again (volume-init on its own directory, mode 0700)" healthy
"${app[@]}" up --detach --wait --wait-timeout 120 >/dev/null 2>&1
check "the application is served again" wait_for 200 "https://$host/"

log "a malformed setting fails closed"
write_env 'DASHBOARD_MIDDLEWARES=personalallowlist@file, oops: {'
# A changed .env changes the container's configuration: a sync recreates it.
stack_compose up --detach --wait --wait-timeout 600 --remove-orphans >/dev/null 2>&1
check "no dashboard router at all (404), rather than one with fewer middlewares" \
  wait_for 404 "https://traefik.$domain/dashboard/"
check "every other router still works" test "$(status "https://$host/")" = 200
check "infra-ansible's health rule still holds" healthy
write_env

echo
if [ "$failures" -ne 0 ]; then
  printf '\033[31m%d check(s) failed\033[0m\n' "$failures"
  exit 1
fi
printf '\033[32mall checks passed\033[0m\n'
