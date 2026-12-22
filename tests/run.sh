#!/bin/bash
# End-to-end test: infra-run against Debian 13 containers.
#
#   authentik  a "cloud VM": set up from scratch, four stacks
#   panda      a "host at home": taken over by the daily run, one stack
#   pi         Pi's roles (the control role), managed over SSH here
#   storagebox the Borg server, one user per host
#   registry   a local registry the stacks pull their image from, so the
#              test needs Docker Hub once, for busybox and the registry
#
# This machine plays Pi: it runs bin/infra-run with the test inventory
# (tests/inventory, tests/private/inventory). The hosts are privileged
# containers running systemd, with their own Docker inside.
#
#   tests/run.sh            run every scenario, then remove the containers
#   KEEP=1 tests/run.sh     leave the containers running afterwards
#
# Behind a TLS-inspecting proxy (as in some sandboxes), set TEST_PROXY_PORT
# to the local proxy's port and TEST_EXTRA_CA to its CA certificate: the
# containers reach it through the network's gateway.
set -Eeuo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export TEST_WORK=${TEST_WORK:-$(mktemp -d /tmp/infra-test.XXXXXX)}
readonly NET=infra-test SUBNET=172.29.250.0/24 GATEWAY=172.29.250.1
readonly HOSTS=(authentik panda pi)
declare -A IP=([authentik]=172.29.250.11 [panda]=172.29.250.12 [pi]=172.29.250.13 [storagebox]=172.29.250.20 [registry]=172.29.250.21)
readonly BUSYBOX=busybox:1.37 REGISTRY_IMAGE=registry:3
HELPER_PIDS=()

step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
fail() { printf '\033[31mFAIL: %s\033[0m\n' "$*" >&2; exit 1; }
pass() { printf '\033[32mok: %s\033[0m\n' "$*"; }
on() { local host=$1; shift; docker exec "infra-test-$host" "$@"; }

cleanup() {
  local rc=$?
  if [[ ${KEEP:-} != 1 ]]; then
    for c in "${HOSTS[@]}" storagebox registry; do docker rm -f -v "infra-test-$c" >/dev/null 2>&1 || true; done
    docker network rm "$NET" >/dev/null 2>&1 || true
  fi
  ((${#HELPER_PIDS[@]} == 0)) || kill "${HELPER_PIDS[@]}" 2>/dev/null || true
  if ((rc == 0)); then echo "All scenarios passed."; else echo "Failed (exit $rc). Work directory: $TEST_WORK"; fi
}
trap cleanup EXIT

# --- keys and repositories -----------------------------------------------------

step "Keys and repositories in $TEST_WORK"
mkdir -p "$TEST_WORK"/{keys,repos,pi/cache,pi/config}
ssh-keygen -q -t ed25519 -N '' -C workstation -f "$TEST_WORK/keys/workstation"
ssh-keygen -q -t ed25519 -N '' -C laptop -f "$TEST_WORK/keys/laptop"
ssh-keygen -q -t ed25519 -N '' -C pi-ansible -f "$TEST_WORK/keys/pi"
for h in "${HOSTS[@]}"; do ssh-keygen -q -t ed25519 -N '' -C "borg-$h" -f "$TEST_WORK/keys/borg-$h"; done

new_repo() { # <dir>: commits everything in it on main
  git -C "$1" init -q -b main
  git -C "$1" add -A
  git -C "$1" -c user.name=test -c user.email=test@example.invalid commit -qm "$2"
}
commit() { git -C "$1" add -A && git -C "$1" -c user.name=test -c user.email=test@example.invalid commit -qm "$2"; }

mkdir -p "$TEST_WORK/repos/ssh-pubkeys"/{current-workstations,automation}
cp "$TEST_WORK/keys/workstation.pub" "$TEST_WORK/repos/ssh-pubkeys/current-workstations/id_workstation.pub"
cp "$TEST_WORK/keys/laptop.pub" "$TEST_WORK/repos/ssh-pubkeys/current-workstations/id_laptop.pub"
cp "$TEST_WORK/keys/pi.pub" "$TEST_WORK/repos/ssh-pubkeys/automation/pi-ansible.pub"
new_repo "$TEST_WORK/repos/ssh-pubkeys" "keys"
cp -r "$REPO/tests/fixtures/stack-web" "$TEST_WORK/repos/stack-web"
new_repo "$TEST_WORK/repos/stack-web" "stack web"
# A repository holding several stacks, one directory each: proxy is deployed
# from its proxy/ directory (path).
mkdir -p "$TEST_WORK/repos/stack-group"
cp -r "$REPO/tests/fixtures/stack-proxy" "$TEST_WORK/repos/stack-group/proxy"
echo "Stacks, one directory each." >"$TEST_WORK/repos/stack-group/README.md"
new_repo "$TEST_WORK/repos/stack-group" "stack group"

# --- helpers: an HTTP sink for pings and Pushover, and the proxy -------------------

step "Network and containers"
docker network inspect "$NET" >/dev/null 2>&1 || docker network create --subnet "$SUBNET" --gateway "$GATEWAY" "$NET" >/dev/null

cat >"$TEST_WORK/sink.py" <<'PY'
# Records every request: one JSON line per request in the file named first.
import http.server, json, sys, urllib.parse
log = open(sys.argv[1], "a", buffering=1)
class H(http.server.BaseHTTPRequestHandler):
    def handle_one(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        log.write(json.dumps({"path": self.path, "form": dict(urllib.parse.parse_qsl(body))}) + "\n")
        reply = b'{"status":1,"request":"test"}'
        self.send_response(200); self.send_header("Content-Length", str(len(reply))); self.end_headers(); self.wfile.write(reply)
    do_GET = do_POST = handle_one
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer((sys.argv[2], int(sys.argv[3])), H).serve_forever()
PY
python3 "$TEST_WORK/sink.py" "$TEST_WORK/requests.jsonl" "$GATEWAY" 8099 &
HELPER_PIDS+=($!)

build_args=()
if [[ -n ${TEST_PROXY_PORT:-} ]]; then
  cat >"$TEST_WORK/forward.py" <<'PY'
# Forwards <listen host>:<port> to 127.0.0.1:<port>, so containers reach a proxy bound to localhost.
import asyncio, sys
async def pipe(r, w):
    try:
        while data := await r.read(65536):
            w.write(data); await w.drain()
    finally:
        w.close()
async def handle(r, w):
    ur, uw = await asyncio.open_connection("127.0.0.1", int(sys.argv[2]))
    await asyncio.gather(pipe(r, uw), pipe(ur, w), return_exceptions=True)
async def main():
    server = await asyncio.start_server(handle, sys.argv[1], int(sys.argv[2]))
    await server.serve_forever()
asyncio.run(main())
PY
  python3 "$TEST_WORK/forward.py" "$GATEWAY" "$TEST_PROXY_PORT" &
  HELPER_PIDS+=($!)
  # Builds run on the host network, where the proxy is on localhost; the
  # containers reach it on the gateway (rewritten once they run, below).
  build_args+=(--network host
    --build-arg "TEST_PROXY=http://127.0.0.1:$TEST_PROXY_PORT"
    --build-arg "https_proxy=http://127.0.0.1:$TEST_PROXY_PORT"
    --build-arg "http_proxy=http://127.0.0.1:$TEST_PROXY_PORT")
fi
mkdir -p "$TEST_WORK/images"
cp "$REPO"/tests/images/*.Dockerfile "$TEST_WORK/images/"
if [[ -n ${TEST_EXTRA_CA:-} ]]; then cp "$TEST_EXTRA_CA" "$TEST_WORK/images/extra-ca.crt"; else : >"$TEST_WORK/images/extra-ca.crt"; fi
docker build -q -t infra-test-host -f "$TEST_WORK/images/host.Dockerfile" "${build_args[@]}" "$TEST_WORK/images" >/dev/null
docker build -q -t infra-test-storagebox -f "$TEST_WORK/images/storagebox.Dockerfile" "${build_args[@]}" "$TEST_WORK/images" >/dev/null

cgroup=(-v /sys/fs/cgroup:/sys/fs/cgroup:rw)
[[ $(stat -fc %T /sys/fs/cgroup) == cgroup2fs ]] && cgroup+=(--cgroupns=host)
# A container sees the machine's swap list. When the machine's swap file is
# /swapfile too (some CI runners), mkswap refuses the cloud hosts' new one as
# "mounted". Each host gets an empty list, as a fresh VM has.
printf 'Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n' >"$TEST_WORK/swaps"
for h in "${HOSTS[@]}"; do
  docker rm -f "infra-test-$h" >/dev/null 2>&1 || true
  docker run -d --name "infra-test-$h" --hostname "$h-image" --network "$NET" --ip "${IP[$h]}" \
    --privileged "${cgroup[@]}" --tmpfs /run --tmpfs /run/lock -v /var/lib/docker -v /var/lib/containerd \
    -v "$TEST_WORK/swaps:/proc/swaps:ro" infra-test-host >/dev/null
done
docker rm -f infra-test-storagebox >/dev/null 2>&1 || true
docker run -d --name infra-test-storagebox --network "$NET" --ip "${IP[storagebox]}" infra-test-storagebox >/dev/null

# The stacks' image, from a local registry (plain HTTP: the test inventory
# lists it in Docker's insecure-registries).
docker image inspect "$BUSYBOX" >/dev/null 2>&1 || docker pull -q "$BUSYBOX" >/dev/null
docker image inspect "$REGISTRY_IMAGE" >/dev/null 2>&1 || docker pull -q "$REGISTRY_IMAGE" >/dev/null
docker rm -f infra-test-registry >/dev/null 2>&1 || true
docker run -d --name infra-test-registry --network "$NET" --ip "${IP[registry]}" -p 127.0.0.1:5999:5000 "$REGISTRY_IMAGE" >/dev/null
for _ in $(seq 30); do curl -fs --noproxy '*' http://127.0.0.1:5999/v2/ >/dev/null && break; sleep 1; done
docker tag "$BUSYBOX" "127.0.0.1:5999/$BUSYBOX"
docker push -q "127.0.0.1:5999/$BUSYBOX" >/dev/null

if [[ -n ${TEST_PROXY_PORT:-} ]]; then
  # The images were built with the proxy on localhost; inside the containers it
  # is on the gateway.
  for h in "${HOSTS[@]}"; do
    on "$h" sh -c "sed -i 's#127.0.0.1:$TEST_PROXY_PORT#$GATEWAY:$TEST_PROXY_PORT#g' /etc/apt/apt.conf.d/90proxy /etc/environment /etc/systemd/system/docker.service.d/05-proxy.conf /etc/systemd/system.conf.d/proxy.conf 2>/dev/null; systemctl daemon-reexec; true"
  done
  docker exec infra-test-storagebox sh -c "sed -i 's#127.0.0.1:$TEST_PROXY_PORT#$GATEWAY:$TEST_PROXY_PORT#g' /etc/apt/apt.conf.d/90proxy; true"
fi

for h in "${HOSTS[@]}"; do
  for _ in $(seq 60); do
    state=$(on "$h" systemctl is-system-running 2>/dev/null || true)
    [[ $state == running || $state == degraded ]] && break
    sleep 1
  done
done

# --- the Storage Box ---------------------------------------------------------------

step "Storage Box users"
for h in "${HOSTS[@]}"; do
  docker exec infra-test-storagebox sh -c "useradd -m -s /bin/sh borg-$h && install -d -m 0700 -o borg-$h /home/borg-$h/.ssh"
  docker exec -i infra-test-storagebox sh -c "umask 077; cat > /home/borg-$h/.ssh/authorized_keys && chown borg-$h /home/borg-$h/.ssh/authorized_keys" <"$TEST_WORK/keys/borg-$h.pub"
done
for _ in $(seq 20); do
  ssh-keyscan -T 2 "${IP[storagebox]}" >"$TEST_WORK/keys/storagebox_known_hosts" 2>/dev/null && [[ -s $TEST_WORK/keys/storagebox_known_hosts ]] && break
  sleep 1
done
[[ -s $TEST_WORK/keys/storagebox_known_hosts ]] || fail "no host key from the Storage Box"

# --- first login (what cloud-infra's user_data does, or by hand at home) -----------

step "First login on each host"
# Panda and Pi already have an admin account, with other ids than Ansible's
# (1500, and a group admin with gid 1500): Ansible gives it those ids and
# keeps its groups, shell and password. Panda's has its own group, as an
# installer makes it, with a crontab; Pi's a shared primary group.
on panda sh -c 'groupadd -g 1234 admin && useradd -m -u 1234 -g admin -G audio,users -s /bin/sh admin && echo "admin:old-admin-password" | chpasswd'
on panda install -d /var/spool/cron/crontabs
on panda install -m 0600 -o admin /dev/null /var/spool/cron/crontabs/admin
on pi useradd -m -u 1235 -g users -s /bin/bash admin
# Pi's UPS is NUT's dummy driver, which reads this file (ups_reads, below).
on pi sh -c 'install -d -m 0755 /etc/nut-test && printf "battery.charge: 100\nbattery.runtime: 3600\nups.status: OL\n" >/etc/nut-test/ups.dev'
admin_before=$(on panda getent shadow admin | cut -d: -f2)
# Panda's default user logs in with its own key: locked, not disabled.
ssh-keygen -q -t ed25519 -N '' -C debian -f "$TEST_WORK/keys/debian"
on panda install -d -m 0700 -o debian -g debian /home/debian/.ssh
docker exec -i infra-test-panda install -m 0600 -o debian -g debian /dev/stdin /home/debian/.ssh/authorized_keys <"$TEST_WORK/keys/debian.pub"
for h in "${HOSTS[@]}"; do
  docker cp "$TEST_WORK/repos/ssh-pubkeys" "infra-test-$h:/root/ssh-pubkeys"
  docker cp "$REPO/bootstrap/first-login.sh" "infra-test-$h:/root/first-login.sh"
  on "$h" bash /root/first-login.sh --keys-dir /root/ssh-pubkeys >/dev/null
done
# Hosts at home: their keys are checked once, by hand; here, scanned.
: >"$TEST_WORK/known_hosts"
for h in panda pi; do ssh-keyscan -T 5 "${IP[$h]}" >>"$TEST_WORK/known_hosts" 2>/dev/null; done

# --- this machine as Pi ----------------------------------------------------------------

export INFRA_INVENTORY=$REPO/tests/inventory
export INFRA_PRIVATE_DIR=$REPO/tests/private
export INFRA_CACHE_DIR=$TEST_WORK/pi/cache
export INFRA_CONFIG_DIR=$TEST_WORK/pi/config
export INFRA_KNOWN_HOSTS=$TEST_WORK/known_hosts
export INFRA_NO_PULL=1
export PUSHOVER_API_URL=http://$GATEWAY:8099/pushover
export ANSIBLE_SSH_ARGS="-o ControlMaster=auto -o ControlPersist=60s -o BatchMode=yes -o UserKnownHostsFile=$TEST_WORK/known_hosts -o IdentityFile=$TEST_WORK/keys/pi -o IdentitiesOnly=yes"
cat >"$INFRA_CONFIG_DIR/notify.json" <<EOF
{"pushover": {"token": "test-app-token", "user": "test-user-key",
  "e2ee_key": "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"},
 "healthchecks": {"run_started": "http://$GATEWAY:8099/ping/run-started",
  "run_finished": "http://$GATEWAY:8099/ping/run-finished"}}
EOF
infra_run() { python3 "$REPO/bin/infra-run" "$@"; }
last_result() { # <host>: the newest result file of that host
  find "$INFRA_CACHE_DIR/runs" -name "$1.json" -printf '%T@ %p\n' | sort -n | tail -n1 | cut -d' ' -f2-
}
result_field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$(last_result "$1")" "$2"; }
running() { on "$1" docker ps --filter "label=com.docker.compose.project=$2" --filter status=running -q | grep -c . || true; }
pushovers() { grep -c '"/pushover"' "$TEST_WORK/requests.jsonl" 2>/dev/null || true; }
ups_reads() { # <charge> <runtime> <status>: what pi's dummy UPS reports from now on
  on pi sh -c "printf 'battery.charge: %s\nbattery.runtime: %s\nups.status: %s\n' $1 $2 $3 >/etc/nut-test/ups.dev"
}
within() { # <seconds> <host> <command>...: until the command succeeds there
  local seconds=$1 host=$2
  shift 2
  for _ in $(seq "$seconds"); do on "$host" "$@" && return 0; sleep 1; done
  return 1
}

# --- scenarios ---------------------------------------------------------------------------

step "Check mode on a host Ansible has not configured yet"
# How a host at home is reviewed before the takeover (README.md). Nothing the
# run would install is there yet: the heartbeat and daily timers, the Borg
# client. The check must pass, leave the backup to the real run, and write
# none of them.
# A Debian host at home has python3-apt, which the apt module needs in check
# mode: it installs it itself only when it may change the host. The other
# hosts stay without it, so their first real runs still install it.
on pi sh -c 'apt-get update -qq && apt-get install -y -qq --no-install-recommends python3-apt >/dev/null' ||
  fail "could not install python3-apt on pi"
# Pi's admin is in use: the check says the run would refuse it, and goes on.
docker exec -d infra-test-pi runuser -u admin -- sleep 600
infra_run daily --check pi || fail "check mode on a new host"
[[ $(result_field pi status) == ok ]] ||
  fail "check mode on a new host: $(result_field pi status) in $(result_field pi step): $(result_field pi message)"
on pi pkill -u admin || fail "nothing ran as pi's admin"
[[ $(on pi id -u admin) == 1235 ]] || fail "check mode changed admin's uid"
[[ $(result_field pi backup_failed) == False ]] ||
  fail "check mode on a new host reported a failed backup: $(result_field pi backup_message)"
for f in /etc/systemd/system/heartbeat.timer /etc/systemd/system/infra-daily.timer /usr/local/sbin/borg-run /etc/nut; do
  on pi test -e "$f" && fail "check mode on a new host wrote $f"
done
pass "check mode on a new host: passes, leaves the backup to the real run, writes nothing"

step "Setup of the cloud VM"
infra_run setup authentik || fail "setup authentik"
[[ $(running authentik proxy) -ge 1 && $(running authentik web) -ge 1 ]] || fail "stacks not running after setup"
on authentik test -f /opt/stacks/proxy/config/placed.txt || fail "file from infra-ansible not placed"
on authentik grep -q EXTRA /opt/stacks/proxy/compose.extra.yaml || fail "file from another stack not placed"
on authentik test -f /opt/stacks/proxy/compose.yaml || fail "the stack's directory (path) was not deployed"
on authentik test -e /opt/stacks/proxy/README.md && fail "the rest of the repository was deployed with the stack"
[[ $(running authentik own) -ge 1 && $(running authentik private) -ge 1 ]] || fail "stacks from src and private_src not running"
on authentik test -f /opt/stacks/own/compose.yaml || fail "the stack from src (infra-ansible) was not deployed"
on authentik test -f /opt/stacks/private/compose.yaml || fail "the stack from private_src (infra-private) was not deployed"
on authentik test -f /opt/stacks/own/site/from-private.html || fail "file from a private_src stack not placed"
[[ $(on authentik cat /srv/secrets/web/token) == test-token ]] || fail "secret not written"
[[ $(on authentik stat -c %a /srv/secrets/web/token) == 400 ]] || fail "secret mode"
on authentik grep -q '^AllowUsers admin ansible debian$' /etc/ssh/sshd_config.d/00-ansible.conf || fail "sshd: AllowUsers"
on authentik grep -q '^Match User debian$' /etc/ssh/sshd_config.d/00-ansible.conf || fail "sshd: the locked account's own keys"
on authentik test -e /etc/ssh/sshd_config.d/00-user-data.conf && fail "first-login's sshd file not removed"
[[ $(on authentik passwd -S debian | awk '{print $2}') == L ]] || fail "default user's password not locked"
[[ $(on authentik getent passwd debian | cut -d: -f7) == /bin/bash ]] || fail "default user's shell changed"
[[ -z $(on authentik getent shadow debian | cut -d: -f8) ]] || fail "default user expired"
[[ $(on authentik passwd -S root | awk '{print $2}') == L ]] || fail "root not locked on a cloud VM without a hash"
on authentik systemctl is-active -q heartbeat.timer || fail "heartbeat timer"
on authentik dpkg -s unattended-upgrades >/dev/null 2>&1 && fail "unattended-upgrades still installed"
pass "authentik set up: stacks (from repositories, src and private_src), files, secrets, users, sshd, heartbeat"

step "Refuses anything but one named host"
for args in "-e target=all" "-e target=authentik,panda" ""; do
  # shellcheck disable=SC2086
  if ANSIBLE_CONFIG=$REPO/ansible.cfg "$INFRA_CACHE_DIR/venv/bin/ansible-playbook" -i "$INFRA_INVENTORY" \
    "$REPO/playbooks/stacks-down.yml" $args >/dev/null 2>&1; then
    fail "stacks-down ran with '$args'"
  fi
done
[[ $(running authentik web) -ge 1 ]] || fail "a refused stacks-down stopped something"
pass "stacks-down refuses a group, a pattern and no target"

step "An account in use keeps its ids"
# A process of admin's on the host stops the run before anything changes.
docker exec -d infra-test-panda runuser -u admin -- sleep 600
infra_run sync panda && fail "sync changed the ids of an account in use"
[[ $(result_field panda step) == keys ]] || fail "panda failed at $(result_field panda step), not keys"
result_field panda message | grep -q 'admin has processes running' || fail "no word of admin's processes: $(result_field panda message)"
[[ $(on panda id -u admin) == 1234 && $(on panda getent group admin | cut -d: -f3) == 1234 ]] || fail "admin's ids changed while in use"
on panda pkill -u admin || fail "nothing ran as panda's admin"
pass "an account in use: the run stops and changes nothing"

step "Daily run, every host"
# A process under another root, as in a container, running as admin's uid:
# it does not stop the change, as it does not stop usermod.
# shellcheck disable=SC2016 # expanded on panda
on panda sh -c 'mkdir -p /root/jail && cp --parents /usr/bin/sleep $(ldd /usr/bin/sleep | grep -o "/[^ ]*") /root/jail'
docker exec -d infra-test-panda chroot --userspec=1234:1234 /root/jail /usr/bin/sleep 600
count=$(pushovers)
infra_run daily || fail "daily run"
for h in "${HOSTS[@]}"; do [[ $(result_field "$h" status) == ok ]] || fail "$h: $(result_field "$h" status)"; done
grep -q '/ping/run-started' "$TEST_WORK/requests.jsonl" || fail "no run-started ping"
grep -q '/ping/run-finished' "$TEST_WORK/requests.jsonl" || fail "no run-finished ping"
[[ $(running panda web) -ge 1 ]] || fail "panda's stack not running"
for h in "${HOSTS[@]}"; do
  on "$h" borg-run list --short | grep -q "^$h-" || fail "$h: no Borg archive"
done
root_hash=$(sed -n "s/^vault_root_password_hash: '\(.*\)'$/\1/p" "$REPO/tests/private/inventory/group_vars/home.yml")
for h in panda pi; do
  [[ $(on "$h" getent shadow root | cut -d: -f2) == "$root_hash" ]] || fail "$h: root's password is not the vault's hash"
done
on panda pkill -u 1234 || fail "the process under another root did not run"
for h in panda pi; do
  [[ $(on "$h" id -u admin) == 1500 && $(on "$h" id -g admin) == 1500 && $(on "$h" id -gn admin) == admin ]] ||
    fail "$h: admin is $(on "$h" id admin), not uid 1500 in its group admin, gid 1500"
  [[ $(on "$h" stat -c %u:%g /home/admin /home/admin/.bashrc) == $'1500:1500\n1500:1500' ]] ||
    fail "$h: admin's home did not follow its ids"
  on "$h" id -nG admin | tr ' ' '\n' | grep -qx sudo || fail "$h: existing admin not added to sudo"
  on "$h" id -nG admin | tr ' ' '\n' | grep -qx users || fail "$h: existing admin lost a group"
done
on panda id -nG admin | tr ' ' '\n' | grep -qx audio || fail "existing admin lost a group"
[[ $(on panda stat -c %U /var/spool/cron/crontabs/admin) == admin ]] || fail "admin's crontab not given its new uid"
[[ $(on panda getent passwd admin | cut -d: -f7) == /bin/sh ]] || fail "existing admin's shell changed"
[[ $(on pi getent passwd admin | cut -d: -f7) == /bin/bash ]] || fail "existing admin's shell changed"
[[ $(on panda getent shadow admin | cut -d: -f2) == "$admin_before" ]] || fail "existing admin's password changed"
ssh -q -i "$TEST_WORK/keys/debian" -o IdentitiesOnly=yes -o BatchMode=yes -o UserKnownHostsFile="$TEST_WORK/known_hosts" \
  "debian@${IP[panda]}" true || fail "a locked account cannot log in with its own key"
pass "root's hash set at home; existing admins given Ansible's ids, the rest kept; other accounts locked, keys still work"
# admin has two keys: each on a line of its own, and each lets admin in.
for h in "${HOSTS[@]}"; do
  [[ $(on "$h" ssh-keygen -l -f /etc/ssh/authorized_keys/admin | wc -l) == 2 ]] ||
    fail "$h: admin's keys file does not hold its two keys, one per line"
done
for k in workstation laptop; do
  ssh -q -i "$TEST_WORK/keys/$k" -o IdentitiesOnly=yes -o BatchMode=yes -o UserKnownHostsFile="$TEST_WORK/known_hosts" \
    "admin@${IP[panda]}" true || fail "admin cannot log in with its $k key"
done
pass "admin's keys installed one per line; each lets admin in"
on pi test -x /usr/local/bin/infra-run || fail "pi: infra-run wrapper"
on pi systemctl is-enabled -q infra-daily.timer || fail "pi: daily timer"
[[ $(on pi stat -c %a /home/ansible/.config/infra/notify.json) == 600 ]] || fail "pi: notify.json mode"
on pi systemctl cat infra-daily.timer | grep -q 'OnCalendar=\*-\*-\* 05:00:00 America/New_York' || fail "pi: timer schedule"
(($(pushovers) == count)) || fail "a healthy run sent a Pushover"
# stack-web serves authentik and panda: fetched once. Plus stack-group. own
# and private, from src and private_src, need no checkout of their own.
checkouts=$(find "$INFRA_CACHE_DIR/repos/stacks" -mindepth 1 -maxdepth 1 -type d | wc -l)
((checkouts == 2)) || fail "expected 2 checkouts, one per repository, found $checkouts"
pass "daily run: every host ok, backups taken, pings sent, no notification"

step "Low battery shuts the host down and asks the UPS to power off"
# The daily run's own check passed: the UPS answers and upsmon is logged in.
# upsd answers this host only.
[[ $(on pi upsc ups@127.0.0.1 ups.status) == OL ]] || fail "the UPS does not read on mains power"
[[ $(on pi ss -Hltn 'sport = :3493' | awk '{print $4}') == 127.0.0.1:3493 ]] || fail "upsd listens beyond 127.0.0.1"
# A short outage: on battery, neither threshold reached.
ups_reads 95 2400 OB
sleep 15
on pi test -e /run/nut-test-shutdown && fail "upsmon shut the host down with the battery far from low"
# On battery, with 40% and 50 minutes left: low by nut_low_charge (50), though
# the UPS itself sets no low-battery flag.
ups_reads 40 3000 OB
within 60 pi test -e /run/nut-test-shutdown || fail "upsmon did not shut the host down: $(on pi upsc ups@127.0.0.1 ups.status)"
[[ $(on pi upsc ups@127.0.0.1 ups.status) == *LB* ]] || fail "the driver did not raise low battery"
on pi test -e /etc/killpower || fail "upsmon did not ask for the UPS to power off"
# Mains power back. upsd keeps the forced shutdown until it starts again, and
# upsmon, started again, clears the flag.
ups_reads 100 3600 OL
on pi rm /run/nut-test-shutdown
on pi systemctl restart nut-driver@ups.service nut-server.service nut-monitor.service
within 10 pi test ! -e /etc/killpower || fail "upsmon kept the power-off flag after a start"
# Plenty of charge, too little runtime: low by nut_low_runtime (600).
ups_reads 90 300 OB
within 60 pi test -e /run/nut-test-shutdown || fail "upsmon did not shut the host down with 5 minutes left"
ups_reads 100 3600 OL
on pi rm /run/nut-test-shutdown
on pi systemctl restart nut-driver@ups.service nut-server.service nut-monitor.service
pass "a short outage leaves the host up; low charge or low runtime shuts it down and asks the UPS to power off"

step "Sync deploys only what changed"
# A new setting for web, and a new commit of its repository; proxy takes a
# file from that repository too, but not one that changed.
sed -i 's/start_period: 5s/start_period: 6s/' "$TEST_WORK/repos/stack-web/compose.yaml"
commit "$TEST_WORK/repos/stack-web" "change"
before_proxy=$(on authentik docker inspect -f '{{.Id}}' proxy-proxy-1)
before_web=$(on authentik docker inspect -f '{{.Id}}' web-web-1)
TEST_MESSAGE=changed infra_run sync authentik || fail "sync"
[[ $(on authentik docker inspect -f '{{.Id}}' proxy-proxy-1) == "$before_proxy" ]] || fail "unchanged stack redeployed"
[[ $(on authentik docker inspect -f '{{.Id}}' web-web-1) != "$before_web" ]] || fail "changed stack not redeployed"
on authentik docker exec web-web-1 cat /tmp/index.html | grep -q changed || fail "new setting not applied"
on authentik grep -q 'start_period: 6s' /opt/stacks/web/compose.yaml || fail "new commit not deployed"
pass "sync redeployed web only, with its new setting and commit"

step "A changed secret recreates its stack, and only that stack"
# Only the secret changes: MESSAGE stays as the last sync left it and web's
# repository is as that sync deployed it, so nothing in web's configuration
# changes and Compose alone would keep its containers.
before_proxy=$(on authentik docker inspect -f '{{.Id}}' proxy-proxy-1)
before_web=$(on authentik docker inspect -f '{{.Id}}' web-web-1)
TEST_MESSAGE=changed TEST_TOKEN=rotated-token infra_run sync authentik || fail "sync with a changed secret"
[[ $(on authentik docker inspect -f '{{.Id}}' proxy-proxy-1) == "$before_proxy" ]] || fail "a stack whose secrets did not change was recreated"
[[ $(on authentik docker inspect -f '{{.Id}}' web-web-1) != "$before_web" ]] || fail "the stack whose secret changed was not recreated"
[[ $(on authentik docker exec web-web-1 cat /run/secrets/token) == rotated-token ]] || fail "web does not read the new secret"
pass "sync recreated web, whose secret changed, and left proxy alone"

step "Stacks down and up touch one host only"
infra_run stacks-down panda || fail "stacks-down"
(($(running panda web) == 0)) || fail "panda's stacks still running"
[[ $(running authentik web) -ge 1 ]] || fail "stacks-down on panda stopped authentik's"
infra_run stacks-up panda || fail "stacks-up"
[[ $(running panda web) -ge 1 ]] || fail "panda's stacks not started"
pass "stacks-down/up acted on panda alone"

step "Stacks up passes over a stack never deployed"
# A VM taken over fresh has nothing deployed: when Pi loses it in its first
# daily run, infra-run's stacks-up has nothing to start, and must not wait
# for the health of stacks that are not there.
infra_run stacks-down panda || fail "stacks-down"
on panda mv /opt/stacks/web /opt/stacks/web.away
infra_run stacks-up panda >"$TEST_WORK/undeployed.log" 2>&1 || fail "stacks-up failed with web never deployed"
grep -q 'Not deployed on panda, so not started: web' "$TEST_WORK/undeployed.log" \
  || fail "stacks-up did not say that web is not deployed"
grep -A3 "Check each stack's containers" "$TEST_WORK/undeployed.log" | grep -q 'item=web' && fail "stacks-up checked the health of web, which is not deployed"
on panda mv /opt/stacks/web.away /opt/stacks/web
infra_run stacks-up panda || fail "stacks-up with web back"
[[ $(running panda web) -ge 1 ]] || fail "panda's stacks not started"
pass "stacks-up named the stack never deployed, and waited for none"

step "Stacks down and up for one stack only"
infra_run stacks-down authentik --stack web || fail "stacks-down --stack"
(($(running authentik web) == 0)) || fail "web still running"
[[ $(running authentik proxy) -ge 1 ]] || fail "stacks-down --stack web stopped proxy"
infra_run stacks-up authentik --stack nope && fail "stacks-up accepted an unknown stack"
[[ $(result_field authentik step) == start && $(result_field authentik message) == "nope: not a stack of authentik"* ]] \
  || fail "the refusal was recorded as: $(result_field authentik step): $(result_field authentik message)"
infra_run stacks-up authentik --stack web || fail "stacks-up --stack"
[[ $(running authentik web) -ge 1 ]] || fail "web not started"
pass "stacks-down/up --stack acted on that stack alone, and refused an unknown one"

step "Stacks restart for one stack only"
before_proxy=$(on authentik docker inspect -f '{{.Id}}' proxy-proxy-1)
before_web=$(on authentik docker inspect -f '{{.Id}}' web-web-1)
infra_run stacks-restart authentik --stack nope && fail "stacks-restart accepted an unknown stack"
[[ $(result_field authentik step) == restart && $(result_field authentik message) == "nope: not a stack of authentik"* ]] \
  || fail "the refusal was recorded as: $(result_field authentik step): $(result_field authentik message)"
infra_run stacks-restart authentik --stack web || fail "stacks-restart --stack web"
[[ $(on authentik docker inspect -f '{{.Id}}' web-web-1) != "$before_web" ]] || fail "web was not given a new container"
[[ $(running authentik web) -ge 1 ]] || fail "web not running after the restart"
[[ $(on authentik docker inspect -f '{{.Id}}' proxy-proxy-1) == "$before_proxy" ]] || fail "stacks-restart --stack web touched proxy"
pass "stacks-restart --stack recreated that stack alone, and refused an unknown one"

step "A stack whose filesystem is not mounted"
# web needs /mnt/test-scratch (mounts), with a host directory on it.
mkdir -p "$TEST_WORK/inventory-mounts"
cp -r "$REPO/tests/inventory/." "$TEST_WORK/inventory-mounts/"
python3 - "$TEST_WORK/inventory-mounts/host_vars/authentik.yml" <<'PY'
import sys, yaml
p = sys.argv[1]; d = yaml.safe_load(open(p))
web = next(s for s in d["stacks"] if s["name"] == "web")
web["mounts"] = ["/mnt/test-scratch"]
web["host_dirs"].append({"path": "/mnt/test-scratch/web", "mode": "0750"})
yaml.safe_dump(d, open(p, "w"), sort_keys=False)
PY
infra_mounts() { INFRA_INVENTORY=$TEST_WORK/inventory-mounts infra_run "$@"; }
on authentik mkdir -p /mnt/test-scratch
before_web=$(on authentik docker inspect -f '{{.Id}}' web-web-1)
infra_mounts sync authentik && fail "sync ran with /mnt/test-scratch not mounted"
[[ $(result_field authentik step) == stage && $(result_field authentik message) == "Not mounted: /mnt/test-scratch (needed by web)"* ]] \
  || fail "the refusal was recorded as: $(result_field authentik step): $(result_field authentik message)"
on authentik test -e /mnt/test-scratch/web && fail "a host directory was created on the root filesystem"
[[ $(on authentik docker inspect -f '{{.Id}}' web-web-1) == "$before_web" ]] || fail "web was touched"
on authentik mount -t tmpfs -o size=1m tmpfs /mnt/test-scratch
infra_mounts sync authentik || fail "sync with /mnt/test-scratch mounted"
[[ $(on authentik stat -c %a /mnt/test-scratch/web) == 750 ]] || fail "the host directory was not created on the filesystem"
pass "the stage step stopped while the filesystem was not mounted, changing nothing; went on once it was"

infra_mounts stacks-down authentik || fail "stacks-down"
on authentik umount /mnt/test-scratch
infra_mounts stacks-up authentik && fail "stacks-up passed with /mnt/test-scratch not mounted"
[[ $(result_field authentik step) == start && $(result_field authentik message) == "Not started: web (not mounted: /mnt/test-scratch)."* ]] \
  || fail "the failure was recorded as: $(result_field authentik step): $(result_field authentik message)"
(($(running authentik web) == 0)) || fail "web started without its filesystem"
[[ $(running authentik proxy) -ge 1 ]] || fail "proxy was not started"
on authentik mount -t tmpfs -o size=1m tmpfs /mnt/test-scratch
infra_mounts stacks-up authentik || fail "stacks-up with /mnt/test-scratch mounted"
[[ $(running authentik web) -ge 1 ]] || fail "web not started"
on authentik umount /mnt/test-scratch
pass "a start left web down while its filesystem was not mounted, and started the other stack"

# One daily run for both failure paths: the Storage Box is down (every
# backup fails) and panda's stack is unhealthy.
step "A failed backup, and a failed host that skips the hosts depending on it"
docker stop infra-test-storagebox >/dev/null
count=$(pushovers)
TEST_PANDA_FAIL=1 infra_run daily && fail "the daily run passed with panda failing"
docker start infra-test-storagebox >/dev/null
[[ $(result_field authentik status) == ok ]] || fail "a failed backup failed authentik"
[[ $(result_field authentik backup_failed) == True ]] || fail "authentik's failed backup not recorded"
[[ $(running authentik web) -ge 1 ]] || fail "authentik's apps not running after a failed backup"
[[ $(result_field panda status) == failed ]] || fail "panda should have failed"
# An unhealthy container fails `up --wait`, in the start step.
[[ $(result_field panda step) == start ]] || fail "panda failed at $(result_field panda step), not start"
newest=$(find "$INFRA_CACHE_DIR/runs" -maxdepth 1 -name '*-daily' | sort | tail -n1)
python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["hosts"]["pi"]; assert s["status"]=="skipped", s' "$newest/summary.json" \
  || fail "pi was not skipped"
(($(pushovers) == count + 2)) || fail "expected two Pushovers, got $(($(pushovers) - count))"
python3 - "$TEST_WORK/requests.jsonl" "$REPO/bin" <<'PY' || fail "the Pushovers were not as expected"
import json, sys
sys.path.insert(0, sys.argv[2])
import pushover_e2ee
key = pushover_e2ee.parse_key("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
sent = [json.loads(l)["form"] for l in open(sys.argv[1]) if '"/pushover"' in l][-2:]
found = {}
for req in sent:
    assert req["encrypted"] == "1" and req["token"] == "test-app-token", req
    title, message = (pushover_e2ee.decrypt_field(key, req[k]) for k in ("title", "message"))
    found[title.split(":")[0]] = message
    print(f"  Pushover: {title!r} / {message!r}")
assert "upgrade was skipped" in found["authentik"], found
assert "Skipped: pi" in found["panda failed"], found
PY
# Back to healthy, with a project Ansible does not manage running on panda.
on panda sh -c 'mkdir -p /root/old-web && printf "services:\n  old:\n    image: 172.29.250.21:5000/busybox:1.37\n    command: [sleep, infinity]\n    init: true\n" > /root/old-web/compose.yaml && cd /root/old-web && docker compose -p old-web up -d --quiet-pull' >/dev/null 2>&1
infra_run sync panda >"$TEST_WORK/sync-recover.log" 2>&1 || fail "panda did not recover"
grep -q 'not managed by Ansible: old-web' "$TEST_WORK/sync-recover.log" || fail "no warning about old-web"
[[ $(running panda old-web) -ge 1 ]] || fail "the unmanaged project was touched"
on panda sh -c 'cd /root/old-web && docker compose -p old-web down' >/dev/null 2>&1
pass "failed backup reported, apps kept running; panda failed, pi skipped, encrypted Pushovers; an unmanaged project reported and left alone"

step "A stack removed from the inventory is taken down"
mkdir -p "$TEST_WORK/inventory-removed"
cp -r "$REPO/tests/inventory/." "$TEST_WORK/inventory-removed/"
python3 - "$TEST_WORK/inventory-removed/host_vars/authentik.yml" <<'PY'
import sys, yaml
p = sys.argv[1]; d = yaml.safe_load(open(p))
d["stacks"] = [s for s in d["stacks"] if s["name"] != "proxy"]
yaml.safe_dump(d, open(p, "w"), sort_keys=False)
PY
INFRA_INVENTORY=$TEST_WORK/inventory-removed infra_run sync authentik || fail "sync after removal"
(($(running authentik proxy) == 0)) || fail "removed stack still running"
on authentik test -e /opt/stacks/proxy && fail "removed stack's files still there"
[[ $(running authentik web) -ge 1 ]] || fail "the other stack stopped"
pass "removed stack taken down, the other untouched"

step "Check mode changes nothing"
before_web=$(on panda docker inspect -f '{{.Id}}' web-web-1)
archives=$(on panda borg-run list --short | wc -l)
# The check compares the host with the stacks as they are now: a new commit,
# and no stage left on Pi, as before a host's first check.
printf '# a change the check must see\n' >>"$TEST_WORK/repos/stack-web/compose.yaml"
commit "$TEST_WORK/repos/stack-web" "a change the check must see"
rm -rf "$INFRA_CACHE_DIR/stage/panda"
infra_run daily --check panda || fail "check-mode daily run"
[[ $(result_field panda status) == ok ]] ||
  fail "check mode: $(result_field panda status) in $(result_field panda step): $(result_field panda message)"
grep -q '^# a change the check must see$' "$INFRA_CACHE_DIR/stage/panda/web/compose.yaml" ||
  fail "check mode compared the host with an old stage, or none"
on panda grep -rq '^# a change the check must see$' /opt/stacks && fail "check mode sent the new files to the host"
[[ $(on panda docker inspect -f '{{.Id}}' web-web-1) == "$before_web" ]] || fail "check mode restarted a stack"
[[ $(on panda borg-run list --short | wc -l) == "$archives" ]] || fail "check mode made a backup"
pass "check mode staged the current stacks on Pi, and changed nothing on the host"

step "Check mode before a host at home is taken over"
# Its stacks run under their inventory names, but not from /opt/stacks, which
# only a real run creates: the check must not need it. Its stacks may be
# stopped (to give their files new owners first): a check starts none, so it
# must not wait for them to be healthy.
on panda mv /opt/stacks /root/stacks-before-takeover
on panda docker stop web-web-1 >/dev/null
infra_run daily --check panda || fail "check mode before the takeover"
[[ $(result_field panda status) == ok ]] ||
  fail "check mode before the takeover: $(result_field panda status) in $(result_field panda step): $(result_field panda message)"
on panda test -e /opt/stacks && fail "check mode created /opt/stacks"
[[ $(on panda docker inspect -f '{{.State.Running}}' web-web-1) == false ]] || fail "check mode started a stopped stack"
[[ $(on panda docker inspect -f '{{.Id}}' web-web-1) == "$before_web" ]] || fail "check mode recreated a stack"
# Its files back first: the container binds its secret from there.
on panda mv /root/stacks-before-takeover /opt/stacks
on panda docker start web-web-1 >/dev/null
pass "check mode before the takeover: passes with a stack stopped, creates and starts nothing"

step "A host with no backup"
# backup_method: none, for a host with nothing worth keeping: the daily run as usual, but no Borg
# client set up and no backup made. /etc/borg is moved away, so that a Borg
# client set up again shows.
mkdir -p "$TEST_WORK/inventory-nobackup"
cp -r "$REPO/tests/inventory/." "$TEST_WORK/inventory-nobackup/"
printf 'backup_method: none\n' >>"$TEST_WORK/inventory-nobackup/host_vars/panda.yml"
archives=$(on panda borg-run list --short | wc -l)
on panda mv /etc/borg /root/etc-borg
INFRA_INVENTORY=$TEST_WORK/inventory-nobackup infra_run daily panda || fail "daily run with no backup"
[[ $(result_field panda status) == ok ]] || fail "no backup: $(result_field panda status)"
on panda test -e /etc/borg && fail "the Borg client was set up"
on panda mv /root/etc-borg /etc/borg
[[ $(on panda borg-run list --short | wc -l) == "$archives" ]] || fail "a backup was made"
[[ $(running panda web) -ge 1 ]] || fail "panda's stack not running"
pass "no Borg client, no backup; the rest of the daily run as usual"

step "A host lost after its stacks stop gets them started again"
# Ansible runs neither rescue nor always for a host it can no longer reach, so
# daily.yml cannot start the stacks again: infra-run does, with stacks-up.
# TEST_PANDA_DROP=1 makes panda unreachable from its backup step on, once its
# stack is stopped; ansible.cfg's retries try it twice more first.
TEST_PANDA_DROP=1 INFRA_RECOVER_WAIT=1 infra_run daily panda >"$TEST_WORK/drop.log" 2>&1 \
  && fail "the daily run passed with panda lost"
grep -A2 'Stop each stack' "$TEST_WORK/drop.log" | grep -q 'changed: \[panda\] => (item=web)' \
  || fail "panda's stack was not stopped before panda was lost"
[[ $(result_field panda status) == unreachable ]] || fail "lost panda: $(result_field panda status)"
grep -q 'event=recover host=panda' "$TEST_WORK/drop.log" || fail "the run did not say it starts panda's stacks again"
python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["recovery"]; assert r["status"]=="ok", r' "$(last_result panda)" \
  || fail "stacks-up did not start panda's stacks again"
[[ $(running panda web) -ge 1 ]] || fail "panda's stack not running after it was lost"
infra_run status | grep -q 'panda=unreachable(stacks-up ok)' || fail "infra-run status does not show the recovery"
pass "panda lost after the stop: its stack started again by stacks-up, and recorded"

step "A host whose daily Borg backup is off"
# borg_daily: false, as on Nexus while its first backup runs by hand: the
# client is still set up (/etc/borg is moved away, so that it shows), but the
# daily run makes no backup, says so, and the rest of it goes on.
mkdir -p "$TEST_WORK/inventory-borgoff"
cp -r "$REPO/tests/inventory/." "$TEST_WORK/inventory-borgoff/"
printf 'borg_daily: false\n' >>"$TEST_WORK/inventory-borgoff/host_vars/panda.yml"
archives=$(on panda borg-run list --short | wc -l)
on panda mv /etc/borg /root/etc-borg
INFRA_INVENTORY=$TEST_WORK/inventory-borgoff infra_run daily panda >"$TEST_WORK/borg-off.log" 2>&1 || fail "daily run with Borg off"
[[ $(result_field panda status) == ok ]] || fail "Borg off: $(result_field panda status)"
on panda test -e /etc/borg/env || fail "the Borg client was not set up"
on panda rm -rf /root/etc-borg
grep -q 'borg_daily is false for panda' "$TEST_WORK/borg-off.log" || fail "the run did not say that Borg is off"
[[ $(on panda borg-run list --short | wc -l) == "$archives" ]] || fail "a backup was made"
[[ $(running panda web) -ge 1 ]] || fail "panda's stack not running"
pass "Borg off: client set up, no backup, and the run says so"

step "A host whose stacks keep running through the daily run"
# stacks_daily_stop: false, as for DNS: the daily run stops nothing and
# deploys only the stacks that changed, as a sync does. backup_method: none,
# as check.yml requires. Compose's down removes containers, so an unchanged
# container id means web was never taken down.
mkdir -p "$TEST_WORK/inventory-keep"
cp -r "$REPO/tests/inventory/." "$TEST_WORK/inventory-keep/"
printf 'stacks_daily_stop: false\nbackup_method: none\n' >>"$TEST_WORK/inventory-keep/host_vars/panda.yml"
infra_keep() { INFRA_INVENTORY=$TEST_WORK/inventory-keep infra_run "$@"; }
before_web=$(on panda docker inspect -f '{{.Id}}' web-web-1)
infra_keep daily panda || fail "daily run with the stacks kept running"
[[ $(result_field panda status) == ok ]] || fail "stacks kept running: $(result_field panda status)"
[[ $(on panda docker inspect -f '{{.Id}}' web-web-1) == "$before_web" ]] || fail "web was taken down"
sed -i 's/start_period: 6s/start_period: 8s/' "$TEST_WORK/repos/stack-web/compose.yaml"
commit "$TEST_WORK/repos/stack-web" "change for panda"
infra_keep daily panda || fail "daily run with a changed stack kept running"
[[ $(on panda docker inspect -f '{{.Id}}' web-web-1) != "$before_web" ]] || fail "the changed stack was not deployed"
on panda grep -q 'start_period: 8s' /opt/stacks/web/compose.yaml || fail "new commit not deployed"
pass "nothing taken down; the changed stack alone deployed"

step "A key list with no key changes nothing"
git -C "$TEST_WORK/repos/ssh-pubkeys" rm -q automation/pi-ansible.pub
commit "$TEST_WORK/repos/ssh-pubkeys" "remove the key"
infra_run sync authentik && fail "sync accepted an empty key list"
on authentik grep -q pi-ansible /etc/ssh/authorized_keys/ansible || fail "installed keys changed"
pass "empty key list refused, keys kept"

step "A stacks-only sync leaves the keys alone"
# The key list is still empty, so a sync stops at its keys step. sync-stacks
# has no keys step: it deploys web's new commit and keeps the installed keys.
sed -i -E 's/start_period: [0-9]+s/start_period: 7s/' "$TEST_WORK/repos/stack-web/compose.yaml"
commit "$TEST_WORK/repos/stack-web" "change again"
infra_run sync-stacks authentik ||
  fail "sync-stacks: $(result_field authentik status) in $(result_field authentik step): $(result_field authentik message)"
on authentik grep -q 'start_period: 7s' /opt/stacks/web/compose.yaml || fail "sync-stacks did not deploy web's new commit"
on authentik grep -q pi-ansible /etc/ssh/authorized_keys/ansible || fail "sync-stacks changed the installed keys"
pass "sync-stacks deployed web's new commit and left the keys alone"
