#!/bin/bash
# Tests roles/zfs/files/zfs-maint, Nexus's snapshot helper, on two small
# file-backed pools shaped like Nexus's: an encrypted parent that is never
# mounted, nested children, and a second pool. Then, with
# ANSIBLE_PLAYBOOK set to an ansible-playbook command, the stacks role's
# dataset step (tests/zfs-datasets.yml), on this machine and as a VM whose
# storage_host is this machine too, and the zfs role (tests/zfs-role.yml),
# which installs sanoid on this machine and configures it for these pools.
# Needs root and ZFS, on a disposable machine (CI runs it on the runner).
set -Eeuo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ZM=$REPO/roles/zfs/files/zfs-maint
WORK=$(mktemp -d /tmp/zfs-test.XXXXXX)
MNT=$WORK/backup
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok: $*"; }
snaps() { zfs list -H -o name -t snapshot -r "$@" | sort; }

cleanup() {
  # sanoid, if the zfs role set it up, would snapshot the pools as they go.
  systemctl stop sanoid.timer 2>/dev/null || true
  "$ZM" unmount "$MNT" 2>/dev/null || true
  zpool destroy -f zt-hdd 2>/dev/null || true
  zpool destroy -f zt-nvme 2>/dev/null || true
  rm -f "$WORK/hdd" "$WORK/nvme"
}
trap cleanup EXIT

modprobe zfs
truncate -s 256M "$WORK/hdd" "$WORK/nvme"
zpool create -O mountpoint="$WORK/pools/hdd" zt-hdd "$WORK/hdd"
zpool create -O mountpoint="$WORK/pools/nvme" zt-nvme "$WORK/nvme"
zfs create zt-hdd/group
printf 'test passphrase\n' | zfs create -o encryption=on -o keyformat=passphrase -o canmount=off zt-nvme/enc
zfs create zt-nvme/enc/app
zfs create zt-nvme/enc/app/db
zfs create zt-nvme/home
echo group >"$WORK/pools/hdd/group/file"
echo app >"$WORK/pools/nvme/enc/app/file"
echo db >"$WORK/pools/nvme/enc/app/db/file"
DATASETS=(zt-hdd/group zt-nvme/enc zt-nvme/home)

[[ $("$ZM" snapshot maint-2026-01-01 "${DATASETS[@]}") == maint-2026-01-01 ]] || fail "snapshot not created"
for ds in zt-hdd/group zt-nvme/enc zt-nvme/enc/app zt-nvme/enc/app/db zt-nvme/home; do
  zfs list -H -t snapshot "$ds@maint-2026-01-01" >/dev/null || fail "$ds@maint-2026-01-01 missing (not recursive)"
done
zfs list -H -t snapshot zt-hdd@maint-2026-01-01 >/dev/null 2>&1 && fail "snapshot outside the listed datasets"
pass "one recursive snapshot of every listed dataset"

# A rollback of one stack's dataset (-r) destroys its newer snapshots; a second
# run the same day must still snapshot that dataset, under a new name.
zfs destroy zt-nvme/enc/app/db@maint-2026-01-01
[[ $("$ZM" snapshot maint-2026-01-01 "${DATASETS[@]}") == maint-2026-01-01-2 ]] || fail "a taken name was reused"
zfs list -H -t snapshot zt-nvme/enc/app/db@maint-2026-01-01-2 >/dev/null || fail "the rolled-back dataset has no new snapshot"
pass "a second snapshot the same day takes a new name, every dataset included"

for d in 02 03 04 05; do
  sleep 1.1
  "$ZM" snapshot "maint-2026-01-$d" "${DATASETS[@]}" >/dev/null
done
"$ZM" snapshot sync-2026-01-05-1200 "${DATASETS[@]}" >/dev/null
"$ZM" prune-count maint- 2 "${DATASETS[@]}" >/dev/null
left=$(snaps zt-nvme/enc/app/db | grep -c '@maint-')
((left == 2)) || fail "expected 2 maint snapshots left on a child, found $left"
snaps zt-nvme/enc/app/db | grep -q '@maint-2026-01-05' || fail "newest maint snapshot pruned"
snaps zt-nvme/enc/app/db | grep -q '@maint-2026-01-01' && fail "old maint snapshots kept"
snaps zt-hdd/group | grep -q '@sync-' || fail "prune-count touched another prefix"
pass "prune-count keeps the newest, recursively, and only its prefix"

# A rollback of a listed dataset itself leaves the datasets inside it with
# snapshots it no longer has: pruning still reaches them.
zfs destroy zt-nvme/enc@maint-2026-01-04
"$ZM" prune-count maint- 1 "${DATASETS[@]}" >/dev/null
snaps zt-nvme/enc/app/db | grep -q '@maint-2026-01-04' && fail "a child's snapshot outlived its name on the top"
snaps zt-nvme/enc/app/db | grep -q '@maint-2026-01-05' || fail "the newest name was pruned"
pass "prune-count reaches snapshots a rollback left inside a dataset"

[[ -z $("$ZM" prune-age sync- 1 "${DATASETS[@]}") ]] || fail "prune-age deleted a new snapshot"
# Creation times are in whole seconds, and prune-age deletes snapshots
# strictly older than its limit: wait one, or a snapshot taken this second
# is (rightly) kept.
sleep 1.1
"$ZM" prune-age sync- 0 "${DATASETS[@]}" >/dev/null
snaps zt-hdd zt-nvme | grep -q '@sync-' && fail "old sync snapshots kept"
pass "prune-age deletes only snapshots older than the limit"

mapfile -t paths < <("$ZM" mount maint-2026-01-05 "$MNT" "${DATASETS[@]}")
[[ ${#paths[@]} -eq 5 ]] || fail "expected 5 mounts, got ${#paths[@]}: ${paths[*]}"
[[ $(cat "$MNT/zt-nvme/enc/app/db/@/file") == db ]] || fail "nested child's snapshot not readable"
[[ $(cat "$MNT/zt-hdd/group/@/file") == group ]] || fail "second pool's snapshot not readable"
touch "$MNT/zt-hdd/group/@/new" 2>/dev/null && fail "snapshot mount is writable"
# Mounting again is harmless.
"$ZM" mount maint-2026-01-05 "$MNT" "${DATASETS[@]}" >/dev/null
"$ZM" unmount "$MNT"
findmnt -rn -o TARGET | grep -q "^$MNT/" && fail "mounts left after unmount"
pass "snapshots mounted read-only at <root>/<dataset>/@, and unmounted"

if [[ -n ${ANSIBLE_PLAYBOOK:-} ]]; then
  # A dataset made by hand before Ansible, with its own setting and data.
  zfs create zt-nvme/enc/vols
  zfs create -o recordsize=8K zt-nvme/enc/vols/existing
  install -d -m 0700 "$WORK/pools/nvme/enc/vols/existing/data"
  echo kept >"$WORK/pools/nvme/enc/vols/existing/data/file"
  play() { ANSIBLE_CONFIG=$REPO/ansible.cfg $ANSIBLE_PLAYBOOK -i localhost, "$REPO/tests/zfs-datasets.yml" "$@"; }

  play --check >"$WORK/check.log" 2>&1 || { cat "$WORK/check.log"; fail "check mode"; }
  grep -q 'Would create these datasets: zt-nvme/enc/vols/app\.' "$WORK/check.log" || fail "check mode did not list the new dataset"
  zfs list zt-nvme/enc/vols/app >/dev/null 2>&1 && fail "check mode created a dataset"

  play >"$WORK/run.log" 2>&1 || { cat "$WORK/run.log"; fail "the dataset step"; }
  [[ $(zfs get -H -o value recordsize zt-nvme/enc/vols/app) == 16K ]] || fail "new dataset without its property"
  [[ $(zfs get -H -o value recordsize zt-nvme/enc/vols/existing) == 8K ]] || fail "an existing dataset was changed"
  [[ -d $WORK/pools/nvme/enc/vols/app/db && -d $WORK/pools/hdd/group/app ]] || fail "directories not created"
  [[ $(stat -c '%a %u' "$WORK/pools/nvme/enc/vols/app/cache") == "750 1000" ]] || fail "directory owner or mode"
  [[ $(stat -c %a "$WORK/pools/nvme/enc/vols/existing/data") == 700 ]] || fail "an existing directory was changed"
  play 2>&1 | grep -q 'changed=0 ' || fail "a second run changed something"
  pass "own datasets created once, existing ones and shared ones left as they are"

  # As a VM whose datasets are its storage_host's: zfs runs there, the
  # directories are made here, and the VM checks that it sees each dataset as
  # a mount. Both hosts are this machine.
  printf '%s\n' 'vm ansible_connection=local storage_host=storage' 'storage ansible_connection=local' >"$WORK/vm-inventory"
  vmplay() { ANSIBLE_CONFIG=$REPO/ansible.cfg $ANSIBLE_PLAYBOOK -i "$WORK/vm-inventory" -e zfs_test_host=vm \
    -e zfs_test_dataset=zt-nvme/enc/vols/vmapp "$REPO/tests/zfs-datasets.yml" "$@"; }
  vmplay --check >"$WORK/vm-check.log" 2>&1 || { cat "$WORK/vm-check.log"; fail "the dataset step on a VM, check mode"; }
  grep -q 'Would create these datasets: zt-nvme/enc/vols/vmapp\.' "$WORK/vm-check.log" || fail "the VM's check did not list its new dataset"
  vmplay >"$WORK/vm.log" 2>&1 || { cat "$WORK/vm.log"; fail "the dataset step on a VM"; }
  grep -q 'changed: \[vm -> storage\]' "$WORK/vm.log" || fail "zfs create did not run on the storage host"
  [[ -d $WORK/pools/nvme/enc/vols/vmapp/db ]] || fail "the VM's new dataset or its directories are missing"
  grep -A3 'Check that this VM sees each dataset' "$WORK/vm.log" | grep -q '^ok: \[vm\]' || fail "the VM did not check its mounts"
  pass "as a VM: zfs on the storage host, directories and the mount check in the VM"

  zfs destroy zt-nvme/enc/vols/app
  install -d "$WORK/pools/nvme/enc/vols/app" && echo stray >"$WORK/pools/nvme/enc/vols/app/stray"
  play >"$WORK/occupied.log" 2>&1 && fail "created a dataset over existing files"
  grep -q 'already holds files' "$WORK/occupied.log" || fail "no reason given for refusing"
  pass "refused to mount a new dataset over existing files"

  # The zfs role: its check, as on a host without sanoid (Nexus before its
  # takeover), passes and installs nothing; the run installs and configures
  # sanoid. Debian's package creates no /etc/sanoid.
  role() { ANSIBLE_CONFIG=$REPO/ansible.cfg $ANSIBLE_PLAYBOOK -i localhost, "$REPO/tests/zfs-role.yml" "$@"; }
  if dpkg -s sanoid >/dev/null 2>&1; then
    echo "sanoid is installed already: the check before its install is not tested here"
  else
    role --check >"$WORK/role-check.log" 2>&1 || { cat "$WORK/role-check.log"; fail "the zfs role in check mode, before sanoid is installed"; }
    [[ -e /etc/sanoid ]] && fail "check mode created /etc/sanoid"
    pass "the zfs role's check passes where sanoid is not installed yet, and installs nothing"
  fi
  role >"$WORK/role.log" 2>&1 || { cat "$WORK/role.log"; fail "the zfs role"; }
  grep -qx '\[zt-nvme/enc\]' /etc/sanoid/sanoid.conf || fail "sanoid.conf does not list the frequent set"
  systemctl is-active -q sanoid.timer || fail "sanoid's timer is not running"
  role 2>&1 | grep -q 'changed=0 ' || fail "a second run of the zfs role changed something"
  pass "the zfs role installs and configures sanoid, and starts its timer"
fi

echo "All ZFS helper tests passed."
