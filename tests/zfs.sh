#!/bin/bash
# Tests roles/zfs/files/zfs-maint, Nexus's snapshot helper, on two small
# file-backed pools shaped like Nexus's: an encrypted parent that is never
# mounted, nested children, and a second pool. Needs root and ZFS (CI runs it
# on the runner).
set -Eeuo pipefail

ZM=$(cd "$(dirname "${BASH_SOURCE[0]}")/../roles/zfs/files" && pwd)/zfs-maint
WORK=$(mktemp -d /tmp/zfs-test.XXXXXX)
MNT=$WORK/backup
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok: $*"; }
snaps() { zfs list -H -o name -t snapshot -r "$@" | sort; }

cleanup() {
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

echo "All ZFS helper tests passed."
