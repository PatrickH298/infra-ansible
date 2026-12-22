# infra-ansible

Ansible for every host: the two Lightsail VMs (Authentik and Bytebandit) and
the machines at home (Panda, Nexus and Pi). Pi runs it:

- daily at 05:00 Eastern, the maintenance run: update, back up, upgrade,
  restart;
- by hand, one host at a time: a sync (of everything, or of the stacks only),
  the setup of a new VM, stacks down and up for a reboot.

Terraform in [cloud-infra](https://github.com/PatrickH298/cloud-infra) creates
the cloud resources. The compose stacks are here too, in
[`stacks/`](stacks/README.md), so a stack and its inventory entry change in
one pull request and deploy from the same commit.

This repository is public. Secrets and Nexus's private stacks live in
**infra-private**, a private GitHub repository ([its layout](examples/infra-private/README.md)).
IP addresses are fine here.

## Contents

- [Layout](#layout)
- [Hosts](#hosts)
- [Runs](#runs)
- [The daily run](#the-daily-run)
- [Notifications and logs](#notifications-and-logs)
- [Secrets](#secrets)
- [Nexus: Proxmox VE](#nexus-proxmox-ve)
- [Nexus storage](#nexus-storage)
- [Backups](#backups)
- [Pi](#pi)
- [Taking over a host at home](#taking-over-a-host-at-home)
- [A new or rebuilt cloud VM](#a-new-or-rebuilt-cloud-vm)
- [Host keys](#host-keys)
- [Tests and CI](#tests-and-ci)

## Layout

| Path | What |
| --- | --- |
| `inventory/hosts.yml` | The hosts and their addresses |
| `inventory/group_vars/`, `host_vars/` | Settings: maintenance order, stacks per host, backups |
| `playbooks/` | `daily`, `sync`, `sync-stacks`, `setup`, `stacks-down`, `stacks-up`, `stacks-restart`, `pve-cycle`; `fetch` and `check`, which infra-run runs first |
| `roles/` | `base`, `data_disk`, `docker`, `pve`, `users`, `sshd`, `heartbeat`, `nut`, `borg`, `zfs`, `upgrade`, `stacks`, `control` |
| `bin/infra-run` | What Pi runs: order, dependencies, notifications ([Runs](#runs)) |
| `bin/pushover_e2ee.py` | Pushover with end-to-end encryption |
| `bootstrap/first-login.sh` | Creates the `admin` and `ansible` users on a host Ansible does not manage yet |
| `stacks/` | The compose stacks, one directory per group ([stacks/README.md](stacks/README.md)) |
| `files/` | Public files placed into stacks (ip-valet's client CA certificate) |
| `examples/infra-private/` | infra-private's layout, without secrets |
| `docs/firewall.md` | The connections the network must allow |
| `tests/` | Unit tests, and an end-to-end test in Debian 13 containers |
| `ci/` | CI's pinned tools, and `changes.sh`: which jobs a pull request needs |

Each role's `defaults/main.yml` lists and explains its settings.
[roles/stacks/README.md](roles/stacks/README.md) describes a stack's keys. A
repository can hold one stack at its root, or several, one directory each
(`path`).

## Hosts

| Order | Host | Address | Depends on | Backup | Reboots in the window |
| --- | --- | --- | --- | --- | --- |
| 1 | authentik | 18.217.128.50 | | Borg of `/srv`, apps stopped | When needed |
| 2 | bytebandit | 3.150.102.119 | authentik (sign-in) | Borg of `/srv`, apps stopped | When needed |
| 3 | panda | 10.10.10.2 (one of several VLANs) | | Borg of Docker volumes and `/home`, apps stopped | When needed |
| 4 | docker-gpu | 10.10.10.10 | panda (DNS) | ZFS snapshot on Nexus, apps stopped, then Borg there, apps running | Never: Pushover says when |
| 5 | nexus | 10.10.40.10 (management network) | panda (DNS) | None of its own: it holds docker-gpu's | Never: Pushover says when |
| 6 | pi | 10.10.40.45 | panda (DNS) | Borg of its own secrets | Never: Pushover says when |

Pi reaches every host by its IPv4 address in `inventory/hosts.yml`, never by
name, so no run depends on Panda's DNS. The hosts at home also have IPv6
addresses, but they are not static and are not used inside the LAN. The order
and dependencies are `maintenance_order` in `inventory/group_vars/all.yml`.

docker-gpu, Nexus and Pi resolve names through Technitium on Panda, at
10.10.10.2. Panda itself resolves through the router.

Nexus runs Proxmox VE ([Nexus: Proxmox VE](#nexus-proxmox-ve)). docker-gpu is
its Docker VM, with the stacks: its datasets stay on Nexus, which takes their
snapshots and runs their Borg backup during docker-gpu's run
(`storage_host`, [Nexus storage](#nexus-storage)).

### Network

[docs/firewall.md](docs/firewall.md) lists every connection the network must
allow for these hosts: Pi to each host, DNS, GitHub, Borg, updates, and
people's own access.

Every host has two login users, both keys only with passwordless sudo:

- `admin`, for manual maintenance (the keys in ssh-pubkeys'
  `current-workstations/`);
- `ansible`, for every run (Pi's key, `automation/`).

Ansible creates `admin` and `ansible` where they are missing (uids 1500 and
1501, a group of the same name and id, no password). An `admin` that exists
already gets the same ids, so that it is the same account on every host: uid
1500, and its own group `admin`, gid 1500, as its primary group. It keeps its
other groups (its old primary group among them), shell and password, and
Ansible adds it to `sudo`. The files in its home follow it; files elsewhere
keep the old ids, and the run's output says how to find them. Its uid only
changes while nothing on the host runs as it (a container does not count):
otherwise the run stops before it changes anything, and says so. `ansible`
keeps its ids, because Ansible logs in as it.

Every other login account, such as a personal account on Nexus, has its
password locked and nothing else changed. It can still log in over SSH with
the keys in its own `~/.ssh/authorized_keys`.

Root can never log in over SSH. Its password, for the console, is
`vault_root_password_hash` from the vault, the same on every host
([examples/infra-private](examples/infra-private/README.md#roots-password)).
Without one, root's password is locked on the cloud VMs and left as it is at
home.

## Runs

On Pi, as any user with sudo (infra-run switches to `ansible`):

```bash
infra-run daily                # every host, in order (the timer runs this)
infra-run daily --check        # what the daily run would change, changing nothing
infra-run daily panda          # one host's daily run, no notifications
infra-run sync nexus           # deploy what changed on one host
infra-run sync nexus --check   # what a sync would change
infra-run sync-stacks docker-gpu   # deploy what changed in the stacks, nothing else
infra-run setup bytebandit     # set up a new or rebuilt cloud VM
infra-run stacks-down panda    # stop every stack on one host
infra-run stacks-up panda      # start them again and check their health
infra-run stacks-down docker-gpu --stack immich   # only that stack (repeat --stack for more)
infra-run stacks-restart docker-gpu --stack immich   # new containers for that stack, then the health check
infra-run pve-cycle nexus      # reboot Nexus with its VMs: stacks down, reboot, unlock, stacks up
infra-run status               # how the last runs went
infra-run notify-test          # a test Pushover and healthchecks.io pings
```

Every command first updates Pi's checkouts of infra-ansible and infra-private
(`git pull --ff-only`). If that fails, it carries on with the checkouts it has.
It installs the pinned Ansible and collections when `requirements.txt` or
`requirements.yml` changed, and checks the inventory (`playbooks/check.yml`).
Then it fetches the stack repositories and ssh-pubkeys (`playbooks/fetch.yml`).

Every playbook acts on exactly one host: `-e target=<host>`, which infra-run
passes. A group, a pattern or no target is refused, so a run never stops
stacks on a host nobody named. Stopping docker-gpu's stacks for a reboot
leaves Technitium on Panda running.

**Sync**, one host:
1. refresh the SSH keys;
2. for docker-gpu, snapshot first on Nexus (`sync-YYYY-MM-DD-HHMM`, apps
   running, deleted after 48 hours);
3. stage every stack;
4. deploy only the stacks whose files or secrets changed, or that are not
   running, and take down stacks no longer listed. A stack whose secrets
   changed gets new containers, which read the new secrets. The other stacks
   deployed, from the same repository or not, keep every container whose
   configuration did not change.

A sync never upgrades, backs up or reboots.

**Sync the stacks only**: `infra-run sync-stacks <host>` is a sync without
step 1. Login users, their keys and sudo stay as they are, and only the stacks
change. Use it to deploy a stack change when the keys step would stop a full
sync, for example while `admin` has processes running and its ids must
change. It takes `--check` like a sync, and for docker-gpu it snapshots
first too.

**Reboot a host by hand**: `infra-run stacks-down <host>`, reboot (on Pi,
unlock it over SSH through dropbear), then `infra-run stacks-up <host>`.
Nexus and docker-gpu reboot together, with `infra-run pve-cycle nexus`
([Rebooting Nexus](#rebooting-nexus)).
`stacks-down` and `stacks-up` only stop and start what is deployed; they never
change it. `stacks-up` names a stack that was never deployed on the host,
and checks the health of the others only. With `--stack`, they act on those stacks alone: to roll back one
stack's datasets on Nexus ([Nexus storage](#nexus-storage)).

**Restart a stack**: `infra-run stacks-restart <host> --stack <name>` gives
that stack new containers from what is deployed, then runs the health check.
Its networks and volumes stay, and the other stacks are not touched. Without
`--stack`, every stack on the host restarts, first first. A sync already does
this for a stack whose secrets changed; restart by hand for a stack that
misbehaves, or after changing a file it reads at start outside Ansible.

## The daily run

From 05:00 America/New_York (`infra-daily.timer` on Pi), Pi first fetches
every repository while Panda's DNS is still up. Then each host in turn:

1. **configure**: re-apply every role, so a host that drifts is put back;
2. **stage** the next version of each stack next to the running one, and
   **pull** its images, while the stacks still run;
3. **stop** every stack, last first;
4. **backup**: Borg with the apps stopped. For docker-gpu, a recursive ZFS
   snapshot on Nexus instead;
5. **upgrade** every package from every repository (`apt full-upgrade`,
   `autoremove --purge`, `autoclean`), then **reboot** if an update asks for
   it (never docker-gpu, Nexus or Pi: a Pushover says when one needs it);
6. **start** every stack, first first, and wait until each is healthy;
7. **health**: every container healthy (one-shot containers exited 0). On
   Panda, Pi also asks Technitium a DNS query;
8. for docker-gpu, **Borg from the snapshot** on Nexus, apps running.

With `borg_daily: false` in a host's inventory, the run makes no Borg backup
and says so ([A first backup that takes days](#a-first-backup-that-takes-days)).

Images are pulled before the stop, so the downtime covers only the backup or
snapshot, the upgrade and any reboot. A host with `stacks_daily_stop: false`
(and `backup_method: none`) keeps its stacks running instead: the run deploys
only the stacks that changed, as a sync does, so a service such as DNS stops
only for a Docker upgrade or a reboot. Nothing updates packages between windows:
unattended-upgrades is removed.

When something fails:

- **A failed Borg backup** skips the upgrade and reboot. The apps start, a
  Pushover says so, and the host still counts as healthy.
- **Any other failure** after the stop starts the stacks again, then fails the
  host. A Pushover says which step failed. The hosts that depend on it are
  skipped (Bytebandit after Authentik; docker-gpu, Nexus and Pi after Panda); the others
  carry on.
- **A host Pi loses** (unreachable) skips that: Ansible runs no rescue for a
  host it cannot reach. Ansible first tries a failed or stalled connection
  twice more (`retries` in `ansible.cfg`). If the host is still lost, infra-run
  waits a minute and runs `stacks-up` on it, which starts what is deployed
  and leaves running stacks alone. On a host taken over fresh, lost in its
  first run, nothing is deployed yet: it starts nothing and waits for nothing. The Pushover says whether that worked; the
  host still counts as failed, so the hosts that depend on it are skipped.

## Notifications and logs

Pushover, end-to-end encrypted, carries only what needs you to act, and only
from the daily run:
- a host failed a step or its health check (and which hosts were skipped);
- a host was unreachable, and whether its stacks were started again;
- a Borg backup failed;
- a host needs a reboot that Ansible will not do (docker-gpu, Nexus, Pi).

`bin/pushover_e2ee.py` encrypts the message, title, url and url_title fields
with Pushover's scheme (gzip, AES-256-CBC, HMAC-SHA256, base64) and sends
`encrypted=1`. A notification that cannot be sent is queued and retried at the
end of the run and at the start of the next one. This covers the time when
Panda's DNS is down.

healthchecks.io catches what cannot report itself:
- every host pings its own check every 5 minutes (roles/heartbeat; set the
  check to a 5-minute period and 10 minutes' grace);
- the daily run pings two checks of its own, on separate endpoints: *run
  started* as it begins and *run finished* as it ends, whatever the hosts'
  results.

Both daily-run checks are expected at 05:00 Eastern. A start with no finish
means a run that never ended gracefully. Set each check's grace period on
healthchecks.io to how late its ping may be.

Everything else goes to Pi's journal, as structured `key=value` lines:

```bash
journalctl -t infra-run --since today      # infra-run's own events, every run
journalctl -u infra-daily.service -n 200    # the daily run, Ansible's output included
```

Each run's per-host results are in `~/.cache/infra/runs/` (`infra-run status`).

## Secrets

Secrets live in an Ansible Vault in infra-private, encrypted with a random key
file on Pi (`~/.config/infra/vault-key`). Ansible writes them where the stacks
expect them (each stack's `secrets`), with the owners and modes the stack
READMEs give, in `no_log` tasks. [examples/infra-private](examples/infra-private/README.md)
lists every vault variable.

The vault key cannot be in the vault, because Pi needs it to open it. It
lives on Pi only: Pi's Borg backup holds it, and it needs an offline copy
too. Pi reads infra-private from GitHub with its SSH key, a deploy key there
with write access, and pushes vault edits back with it; a lost key is
replaced, not restored, so it needs no copy.

## Nexus: Proxmox VE

Nexus runs Proxmox VE 9, installed from Proxmox's ISO on its own SSD (ext4,
unencrypted), at 10.10.40.10. Its ZFS pools, nvmepool and hddpool, hold every
VM disk and all the data. Proxmox boots without a passphrase; the encrypted
datasets wait for `nexus-unlock`.

`roles/pve` (where `pve_enabled` is true, `inventory/host_vars/nexus.yml`)
sets what the installer leaves to you:

- the no-subscription package source, with the installer's enterprise sources
  (Proxmox VE and Ceph) turned off, before any other role runs apt;
- the ARC limit (`pve_zfs_arc_max`), applied at once and at every boot,
  because a VM with a PCI device passed through has all its memory pinned;
- vfio-pci for the Arc B580 and its audio (`pve_vfio_ids`), so docker-gpu can
  have them. A change asks for a reboot, which Pushover reports;
- the directory mappings the VMs share host datasets through
  (`pve_dir_mappings`, virtiofs): Ansible creates a missing one and corrects
  its path, and never removes one;
- the VMs (`pve_vms`): Ansible creates a missing VM, stopped, with its disks,
  NICs and CD drive (`create`), and puts its other options back on every run
  (`options`). It never changes a disk or a NIC once the VM exists, and never
  starts, stops or removes a VM outside the reboot cycle. A change to a running VM's memory or devices
  waits for its next start. The guest OS is installed by hand, from an ISO in
  the CD drive (`ide2`);
- the guard hookscript: before a VM with `requires_mounts` starts, it checks
  that each path is a mount, and refuses the start otherwise. A locked dataset
  is an empty directory, which virtiofs would share and the VM's stacks would
  write into;
- `nexus-unlock` and its service.

docker-gpu is VM 100: 16 GiB of RAM, 12 cores, the B580 and its audio, a
128 GiB system disk on `nvmepool/guests`, an 800 GiB disk on the scratch pool
(which the guest encrypts itself), and the shares `nexus-nvme` and
`nexus-hdd`, on VLAN 2. Ansible installs the QEMU guest agent in it
(`base_qemu_guest_agent`), through which Proxmox shuts it down. Proxmox shows
its memory use through the balloon device, which never shrinks it: the B580's
passthrough pins all 16 GiB. In the guest, zram adds up to 8 GiB of compressed
swap in RAM (`base_zram_size`).

**Unlocking after a boot.** `nexus-unlock` loads the key of each encryption
root in `pve_unlock_roots` (all with nvmepool's passphrase), mounts the
datasets and starts the VMs set to start at boot:

```bash
ssh -t admin@10.10.40.10 sudo nexus-unlock          # Tang if it answers, otherwise asks
ssh -t admin@10.10.40.10 sudo nexus-unlock --check  # tests the passphrase, loads nothing
```

At boot, `nexus-unlock.service` asks Tang every 30 seconds until it answers,
when `/etc/nexus-unlock/passphrase.jwe` exists. That file is made by hand
(`clevis encrypt tang`) and never passes through Ansible; without it, the
service leaves the unlock to you. The other encryption roots in the pools keep
their own passphrases and are unlocked by hand. The daily run never reboots
Nexus ([Rebooting Nexus](#rebooting-nexus)).

**The UPS.** A CyberPower PR1500LCDRT2U on Nexus's USB. `roles/nut` (where
`nut_enabled` is true) runs NUT: its `usbhid-ups` driver, `upsd` for Nexus
only (127.0.0.1), and `upsmon`, which logs in to `upsd` with a password made
on Nexus that never leaves it. When the UPS is on battery with less than 10
minutes or 50% left (`nut_low_runtime`, `nut_low_charge`), whichever comes
first, `upsmon` shuts Nexus down, and Proxmox shuts docker-gpu down first,
through its guest agent (`base_qemu_guest_agent`). The driver works low
battery out itself (`ignorelb`): this UPS series signals it at 5 minutes or
35% left by default, little margin for an older battery. At the very end of
that shutdown, the UPS is told to turn its outlets off, a minute later, and on
again once mains power is back (`nut_killpower`), so Nexus boots by itself and
waits for the unlock. For that, its firmware must power it on after a power
loss. Everything else on the UPS loses power at the same moment.

Every run checks that the UPS answers and that `upsmon` is logged in, and
fails otherwise. `upsmon` writes to the journal and to the terminals of whoever
is logged in; nothing sends a Pushover. To see the UPS:

```bash
ssh admin@10.10.40.10 upsc ups@127.0.0.1   # every reading; ups.status OL is on mains power
```

### Rebooting Nexus

docker-gpu never reboots alone, because the B580 may not come back after a
restart of its VM alone. Nexus reboots with its VMs instead, and the B580
starts on freshly reset hardware, as at first boot. The daily run reboots
neither: a Pushover says when an update on either needs it. Then, on Pi:

```bash
infra-run pve-cycle nexus
```

1. **stacks-down** on each VM in the inventory whose `vm_host` is nexus
   (docker-gpu), last first;
2. **shutdown**: each running VM shut down cleanly (`qm shutdown`, through its
   guest agent), the last to start first. One that takes longer than
   `pve_cycle_shutdown_timeout` (10 minutes) stops the cycle before the
   reboot: the VMs already shut down start again, and so do their stacks;
3. **reboot** Nexus;
4. **unlock**: the cycle waits up to an hour while you unlock it
   (`ssh -t admin@10.10.40.10 sudo nexus-unlock`; Tang does it alone once set
   up). nexus-unlock starts the VMs set to start at boot;
5. **start**: each of those VMs running again, its guest agent answering, and
   docker-gpu answering on SSH;
6. **stacks-up** on each VM in the inventory, first first, with the health
   check.

If the cycle stops after the reboot, it says what to run once Nexus is
unlocked: `infra-run stacks-up docker-gpu`.

## Nexus storage

docker-gpu's stacks keep their data in datasets on Nexus's pools. Nexus shares
`/mnt/nvmepool/encrypted-parent` and `/mnt/hddpool` into the VM (virtiofs),
where they are mounted at the same paths; each dataset inside appears as a
mount of its own. docker-gpu's `storage_host: nexus` makes every zfs step of
its runs run on Nexus, with docker-gpu's settings: the stacks' datasets, the
snapshots, sanoid and Borg. The directories inside the datasets are made in
the VM.

- Each run checks the shares in the VM (`stacks_host_mounts`) before it
  changes anything, and that the VM sees each stack's dataset as a mount. A
  dataset Nexus creates while the VM runs appears in the VM at once.
- Docker in the VM never starts without the shares and the scratch disk
  (`docker_requires_mounts`).
- Borg's SSH key, passphrase, cache and security files stay on Nexus in
  `nvmepool/host-secrets`, mounted on `/etc/borg` (`borg_config_dataset`): a
  run refuses to write them while it is locked, because Nexus's own disk is
  not encrypted. The archives keep the name `nexus-<time>`.

Two sets of ZFS snapshots, both recursive, configured in
`inventory/host_vars/docker-gpu.yml`:

| Set | Taken by | When | Datasets | Kept |
| --- | --- | --- | --- | --- |
| `maint-YYYY-MM-DD` (`-2`, `-3`… for another run that day) | Ansible | Daily window, apps stopped | `hddpool/encrypted-parent/group-replicated`, `nvmepool/encrypted-parent` | 30 |
| `autosnap_…_frequently` | sanoid | Every 60 minutes | `hddpool`, `nvmepool/encrypted-parent` | 48 |
| `sync-YYYY-MM-DD-HHMM` | Ansible | Before a manual sync (`sync` or `sync-stacks`), apps running | The maintenance datasets | 48 hours |

- One `zfs snapshot -r` per pool takes all of that pool's maintenance datasets
  at the same instant. ZFS cannot take two pools in one command, and the apps
  are stopped, so nothing changes between the two. sanoid's
  `recursive = zfs` takes each frequent dataset and everything inside it the
  same way.
- sanoid prunes only its own snapshots and Ansible only `maint-` and `sync-`.
  Ansible writes the whole `/etc/sanoid/sanoid.conf`. Every other sanoid
  snapshot type is 0, which also prunes existing sanoid hourly or daily
  snapshots of those datasets.
- Borg reads each maintenance snapshot through
  `/mnt/backup/<dataset>/@`: the path stays the same every night, so Borg
  skips unchanged files. `@` can never be part of a dataset name, so these
  paths cannot collide.
- The daily run never reboots Nexus: its data waits for `nexus-unlock`
  ([Rebooting Nexus](#rebooting-nexus)).

Each stack's named volumes are binds to datasets of its own, under
`nvmepool/encrypted-parent/docker-volumes/<stack>`, and to
`hddpool/encrypted-parent/group-replicated` for data worth an off-site copy.
Data elsewhere under `hddpool/encrypted-parent` gets the hourly snapshots only,
not Borg, on purpose. One exception: Syncthing's `hddpool/bitwarden-backups`
is outside `encrypted-parent` and unencrypted on purpose. It holds Bitwarden's
exports, encrypted themselves, which Syncthing shares with several devices,
and gets the hourly snapshots only. "Compose Stacks for infra-ansible" (a doc
beside the design) describes the layout.

Each stack lists its datasets in its inventory entry
([roles/stacks/README.md](roles/stacks/README.md#datasets)):
- **Its own datasets** (`datasets`): Ansible creates them if missing, and
  never changes one that exists, so the datasets made by hand before the
  takeover are used as they are.
- **Shared ones** (`shared_datasets`): always created by hand. A run stops
  before anything is stopped if one is missing.

`infra-run daily --check docker-gpu` lists the datasets a run would create:
none, once every name in the inventory matches the datasets on Nexus.

Temporary data can go on docker-gpu's scratch disk, `/mnt/scratch`: not ZFS,
no snapshots, no backup. The VM encrypts it (LUKS), with a key file on its
system disk. A stack that uses it lists it under `mounts`. If the
disk is not mounted, a run stops before anything is changed or stopped, and
a start leaves that stack down
([roles/stacks/README.md](roles/stacks/README.md#other-filesystems)).

Docker's own networks keep out of 172.18.0.0/16, where each network that needs
static addresses gets a /24 of its own (`docker_daemon_extra` in
`host_vars/docker-gpu.yml`). 172.18.200.0 to 172.18.250.255 is stacks/nexus's; the
private stacks take theirs from the rest.

Traefik's networks on docker-gpu come from two files: stacks/nexus's applications in
`files/nexus/traefik/compose.override.yaml` here, the private stacks' in
infra-private's `files/nexus/traefik/compose.private.yaml`.

**Rolling back one stack:**

```bash
infra-run stacks-down docker-gpu --stack immich
```

On Nexus (by hand: Ansible never rolls back):

```bash
sudo zfs rollback -r nvmepool/encrypted-parent/docker-volumes/immich@maint-2026-12-01
```

In docker-gpu, so it reads the files again rather than what it cached:

```bash
echo 3 | sudo tee /proc/sys/vm/drop_caches
```

```bash
infra-run stacks-up docker-gpu --stack immich
```

- A `maint-` snapshot was taken with every app stopped: the safe point for a
  database. Hourly and `sync-` snapshots were taken with the apps running.
- `-r` destroys the dataset's snapshots newer than that one. Ansible's next
  snapshot never reuses a name a rollback removed from a dataset. Its pruning
  also reaches every dataset inside the listed ones.
- A dataset several stacks share (documents, media) rolls back for all of them:
  name each with `--stack`.

## Backups

Every host backs up daily to its own Borg repository on the Hetzner Storage
Box, through its own sub-account and SSH key, and keeps its last 30 archives.
A host with nothing worth keeping can say `backup_method: none` in its
inventory instead: no Borg client, no repository and no Borg secrets.

- Archives are named `<host>-<time>`.
- After each backup the host prunes (`borg prune --keep-last 30`) and compacts.
- Repositories are created (`repokey-blake2`) if missing.
- Postgres data directories are backed up as files with the apps stopped, so
  there is no `pg_dump`. A restore needs the same Postgres major version.
- Storage Box snapshots, from the main account, protect against a host
  deleting its own backups.

On any host:

```bash
sudo borg-run list
```

```bash
sudo borg-run extract ::<archive> <path>
```

`borg-run` is borg with that host's repository settings (`/etc/borg/env`,
root only).

### A first backup that takes days

A host's first Borg backup uploads everything. For docker-gpu's data that
takes about two days, and the daily run would wait for it: so would the hosts
after docker-gpu, and the next day's run, which gives up after three hours. So
the first backup runs by hand, and the daily run makes none while `borg_daily`
is false in the host's inventory. It still sets up the Borg client, takes the
snapshot and upgrades.

The same goes for a backup from a new Borg cache: it uploads little, since the
repository holds the data already, but reads every file. That is docker-gpu's
first backup from Nexus, whose cache in `/etc/borg/base` starts empty.

1. The daily run takes the host over with `borg_daily: false`.
2. On Nexus, in bash, mount that run's maintenance snapshot where the daily
   run mounts it (the datasets are `zfs_maintenance_datasets` in
   `inventory/host_vars/docker-gpu.yml`), and back it up in a systemd unit, which
   goes on after you log out:

   ```bash
   sudo borg-run info >/dev/null || sudo borg-run init --encryption=repokey-blake2 --make-parent-dirs
   snap=maint-YYYY-MM-DD   # zfs list -H -t snapshot -o name nvmepool/encrypted-parent
   mapfile -t paths < <(sudo zfs-maint mount "$snap" /mnt/backup hddpool/encrypted-parent/group-replicated nvmepool/encrypted-parent)
   sudo systemd-run --unit=borg-first --collect -E HOME=/root borg-run create --stats --one-file-system --exclude-caches --compression zstd,3 --lock-wait 600 '::nexus-{now:%Y-%m-%dT%H:%M:%S}' "${paths[@]}"
   journalctl -fu borg-first
   ```

   The options, paths and archive name are the daily run's. Prune counts the
   archive with the others, and the next daily backup skips the files that
   have not changed since.
3. If it stops (a reboot, the network), run the `systemd-run` line again,
   after mounting again if Nexus rebooted. Borg keeps a checkpoint every 30
   minutes and uploads only what is missing.
4. When it is done: `sudo zfs-maint unmount /mnt/backup`, and `borg_daily`
   back to true.

On a host backed up with its apps stopped, the same with its `borg_paths`
and no snapshot. The apps keep running: the next daily run makes the
consistent backup, and reads only what changed.

## Pi

Raspberry Pi OS Lite (Debian 13), with an encrypted root unlocked over SSH at
boot (dropbear in the initramfs), so Ansible never reboots it. The daily run
maintains Pi like the other hosts, last, with `ansible_connection: local`;
roles/control keeps infra-run, its timer and its notification settings. Layout, in `/home/ansible`:

| Path | What | Where it comes from |
| --- | --- | --- |
| `infra-ansible/`, `infra-private/` | The two checkouts | Cloned once by hand |
| `.ssh/id_ed25519` | Pi's Ansible key; the public half is in ssh-pubkeys `automation/`, and is infra-private's deploy key on GitHub, with write access | Made once by hand |
| `.config/infra/vault-key` | The vault key | Made once by hand; offline copy |
| `.config/infra/notify.json` | Pushover and healthchecks.io settings | roles/control, from the vault |
| `.cache/infra/` | venv, collections, stack checkouts, staged stacks, run results | infra-run |

### Setting up Pi

Once, on a fresh Raspberry Pi OS Lite. As the user you log in with:

```bash
sudo apt-get install -y git python3-venv python3-yaml python3-cryptography rsync bind9-dnsutils
```

`first-login.sh` (below) needs a key in ssh-pubkeys' `automation/`, and the
first is Pi's own. So first, make Pi's key where only root can read it:

```bash
sudo install -d -m 0700 /root/pi-ansible-key && sudo ssh-keygen -t ed25519 -N '' -C pi-ansible -f /root/pi-ansible-key/id_ed25519 && sudo cat /root/pi-ansible-key/id_ed25519.pub
```

Add that public key to ssh-pubkeys as `automation/pi-ansible.pub` and merge
it. Then `first-login.sh` (read it first: it creates `admin` and `ansible`
with keys from ssh-pubkeys):

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/PatrickH298/infra-ansible/main/bootstrap/first-login.sh)"
```

Give Pi's key to `ansible`:

```bash
sudo install -d -m 0700 -o ansible -g ansible /home/ansible/.ssh && sudo install -m 0600 -o ansible -g ansible /root/pi-ansible-key/id_ed25519 /home/ansible/.ssh/ && sudo install -m 0644 -o ansible -g ansible /root/pi-ansible-key/id_ed25519.pub /home/ansible/.ssh/ && sudo rm -r /root/pi-ansible-key
```

Then as `ansible` (`sudo -iu ansible`):

```bash
git clone https://github.com/PatrickH298/infra-ansible ~/infra-ansible
```

Point Pi's DNS at Panda, 10.10.10.2. infra-private is private, so Pi reads
it over SSH with its own key: add `~/.ssh/id_ed25519.pub` to infra-private on
GitHub as a deploy key (Settings, Deploy keys), with write access on: the
vault is edited on Pi, where its key is, and pushed from there. A deploy key
opens that one repository only, so the key that logs in to every host can
change nothing else on GitHub. Check github.com's host key against
[GitHub's published fingerprints](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints)
when the clone asks. Then turn on its hook that refuses an unencrypted
`vault.yml`, and give Pi's commits a name:

```bash
git clone git@github.com:PatrickH298/infra-private.git ~/infra-private
cd ~/infra-private && git config core.hooksPath ci/hooks && git config user.name Pi && git config user.email ansible@pi
```

Put the vault key in `~/.config/infra/vault-key` (mode 0600), then run Pi's
own daily run once, which installs everything else:

```bash
python3 ~/infra-ansible/bin/infra-run daily pi
```

From then on, `infra-run` is on the PATH and the timer runs the daily run.

## Taking over a host at home

Panda, Nexus and docker-gpu are taken over in place:

1. On the host, as root: `bootstrap/first-login.sh` (above), which creates
   `ansible` with Pi's key.
2. From Pi, log in once and check the host key's fingerprint against the
   host's own (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` there):

   ```bash
   sudo -u ansible ssh ansible@<address> true
   ```

3. Fill in the host's address in `inventory/hosts.yml`, its stacks in
   `host_vars/` (docker-gpu's private ones in infra-private), and its vault
   entries.
4. See what the daily run would change, and read the diff (Docker's settings,
   sshd, users, and for docker-gpu sanoid and Borg on Nexus):

   ```bash
   infra-run daily --check panda
   ```

   Check mode installs nothing, so it cannot try what the run would install:
   it does not start the new heartbeat timer, and it cannot open the Borg
   repository with a Borg client the run would set up. It starts no stack
   either, so it does not check their health, and the stacks may be stopped
   meanwhile. It says so, and the real run does all of it. It needs `python3-apt` and `rsync` on the host,
   which the real run installs but a check cannot: if the check says one
   is missing, `sudo apt install python3-apt rsync` there.

5. Then for real, in a quiet moment, logged out of `admin` on the host (its
   uid changes if it is not 1500): `infra-run daily panda`.

Stacks move to `/opt/stacks/<name>` with the same Compose project names, so
named volumes carry over. A stack whose compose file keeps state in relative
paths beside it needs those paths moved, or listed under `preserve`.

docker-gpu's first Borg backup takes about two days, or hours from a new
cache: it is taken over with `borg_daily: false`, and that backup runs by hand
([A first backup that takes days](#a-first-backup-that-takes-days)).

A project running under a name other than its inventory name keeps running:
Ansible manages projects by their inventory names only. Take it down by hand
before Ansible's first run there (`docker compose -p <old name> down`). On
docker-gpu this matters most: a bind volume keeps its data under any project name,
so the old and the new containers would share the same data. Every run lists
the projects it does not manage in its output.

## A new or rebuilt cloud VM

cloud-infra's minimal `user_data` creates both users with their keys at first
boot; everything else is the setup run. After the Terraform apply:

```bash
infra-run setup bytebandit
```

It forgets the VM's old host key and accepts the new one ([Host keys](#host-keys)).
Then it sets up:
- the data disk (mounted by label, formatted only if blank);
- users and SSH;
- Docker from Docker's repository;
- swap and the Borg client;
- every update;
- the stacks.

A rebuilt VM comes back from its data disk.

The two VMs that run today, under cloud-infra's host-bootstrap and
stack-sync, move one at a time, authentik first: cloud-infra's README,
"Moving a VM to infra-ansible". Their stacks keep their Compose project
names, so they find their volumes and data on the disk.

## Host keys

Daily runs and syncs never accept a changed SSH host key: Pi's known_hosts
must match, for Ansible's connection and for the stacks' files it sends
with rsync. `infra-run setup` is the only command that replaces a host's key,
because a rebuilt VM has a new one. For a host at home, check the key by hand
once ([Taking over a host at home](#taking-over-a-host-at-home)).

## Tests and CI

```bash
python3 -m unittest discover -s tests -p 'test_*.py'
```

```bash
tests/run.sh
```

- **Unit tests**: Pushover's encryption (cross-checked with openssl),
  infra-run's ordering, the stack-list check and key collection.
- **The end-to-end test**: three Debian 13 containers running systemd and
  Docker (a cloud VM, a host at home and Pi), plus a Borg server. infra-run
  drives them from the machine running the test. It checks:
  - setup and the daily run;
  - a sync that deploys only what changed;
  - a stacks-only sync that leaves accounts alone, where a full sync stops;
  - stacks down and up on one host;
  - a failed host skipping its dependents, with an encrypted Pushover;
  - a failed backup skipping the upgrade;
  - a removed stack being taken down;
  - check mode comparing the host with the stacks as they are now, and
    changing nothing, on a host Ansible has not configured yet too, and
    on one whose stacks run from elsewhere before the takeover;
  - a host with no backup setting up no Borg client and making no backup;
  - an empty key list being refused.

CI (`.github/workflows/ci.yml`) runs yamllint, ansible-lint (production
profile), shellcheck, actionlint, zizmor, the unit tests, `playbooks/check.yml`
against the real inventory, and the end-to-end test. The ZFS helper is tested
separately on GitHub's runner with file-backed pools. Each group of stacks has
its compose checks and smoke tests in `.github/workflows/stacks-<group>.yml`
([stacks/README.md](stacks/README.md)).

A pull request runs only what its paths need (`ci/changes.sh`): a change to
one stack runs the lint job and that group's tests, not the end-to-end test.
A push to `main`, the weekly run (Tuesday) and a run by hand run everything.
The one required check is `CI passed`, which waits for every job and accepts
the ones a pull request did not need.

Renovate (`renovate.json`) keeps ansible-core, the collections, the stacks'
images, the CI tools and the Actions pinned and current. Image updates and
Ansible wait for review; CI-only tooling (minor and patch) merges itself once
CI passes.
