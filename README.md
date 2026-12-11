# infra-ansible

Ansible for every host: the two Lightsail VMs (Authentik and Bytebandit), the
runner (an OVH VPS for Forgejo's CI jobs) and the machines at home (Panda,
Nexus and Pi). Pi runs it:

- daily at 05:00 Eastern, the maintenance run: update, back up, upgrade,
  restart;
- by hand, one host at a time: a sync (of everything, or of the stacks only),
  the setup of a new VM, stacks down and up for a reboot.

Terraform in [cloud-infra](https://github.com/PatrickH298/cloud-infra) creates
the cloud resources. The compose repositories (traefik-crowdsec,
authentik-server, ipvalet-personal-deployment, traefik-internal, panda-pub,
nexus-pub, runner-pub and the rest) stay the source of truth for what each
stack runs. A repository holds one stack, or several in a directory each
(panda-pub: Panda's Technitium and wol-relay; nexus-pub: Nexus's public
stacks; runner-pub: Forgejo's runner).

This repository is public. Secrets and Nexus's private stacks live in
**infra-private**, on Forgejo on Nexus ([its layout](examples/infra-private/README.md)).
IP addresses are fine here.

## Contents

- [Layout](#layout)
- [Hosts](#hosts)
- [Runs](#runs)
- [The daily run](#the-daily-run)
- [Notifications and logs](#notifications-and-logs)
- [Secrets](#secrets)
- [Nexus storage](#nexus-storage)
- [Backups](#backups)
- [Pi](#pi)
- [Taking over a host at home](#taking-over-a-host-at-home)
- [A new or rebuilt cloud VM](#a-new-or-rebuilt-cloud-vm)
- [The runner](#the-runner)
- [Host keys](#host-keys)
- [Tests and CI](#tests-and-ci)

## Layout

| Path | What |
| --- | --- |
| `inventory/hosts.yml` | The hosts and their addresses |
| `inventory/group_vars/`, `host_vars/` | Settings: maintenance order, stacks per host, backups |
| `playbooks/` | `daily`, `sync`, `sync-stacks`, `setup`, `stacks-down`, `stacks-up`, `stacks-restart`; `fetch` and `check`, which infra-run runs first |
| `roles/` | `base`, `data_disk`, `docker`, `users`, `sshd`, `heartbeat`, `borg`, `zfs`, `upgrade`, `stacks`, `control` |
| `bin/infra-run` | What Pi runs: order, dependencies, notifications ([Runs](#runs)) |
| `bin/pushover_e2ee.py` | Pushover with end-to-end encryption |
| `bootstrap/first-login.sh` | Creates the `admin` and `ansible` users on a host Ansible does not manage yet |
| `files/` | Public files placed into stacks (ip-valet's client CA certificate) |
| `examples/infra-private/` | infra-private's layout, without secrets |
| `docs/firewall.md` | The connections the network must allow |
| `tests/` | Unit tests, and an end-to-end test in Debian 13 containers |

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
| 4 | nexus | 10.10.10.10 | panda (DNS) | Borg from ZFS snapshots | Never: Pushover says when |
| 5 | runner | 135.148.138.62 (OVH VPS) | | None: nothing on it needs keeping | When needed |
| 6 | pi | 10.10.40.45 | panda (DNS) | Borg of its own secrets | Never: Pushover says when |

Pi reaches every host by its IPv4 address in `inventory/hosts.yml`, never by
name, so no run depends on Panda's DNS. The hosts at home also have IPv6
addresses, but they are not static and are not used inside the LAN. The order
and dependencies are `maintenance_order` in `inventory/group_vars/all.yml`.

Nexus and Pi resolve names through Technitium on Panda, at 10.10.10.2. That is
how Pi finds Forgejo, `forgejo.holderhub.net`, which must have only an A record
there, so git reaches it over IPv4. Panda itself resolves through the router.

### Network

[docs/firewall.md](docs/firewall.md) lists every connection the network must
allow for these hosts: Pi to each host, DNS, Forgejo, Borg, updates, and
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
infra-run sync-stacks nexus    # deploy what changed in the stacks, nothing else
infra-run setup bytebandit     # set up a new or rebuilt cloud VM
infra-run stacks-down nexus    # stop every stack on one host
infra-run stacks-up nexus      # start them again and check their health
infra-run stacks-down nexus --stack immich   # only that stack (repeat --stack for more)
infra-run stacks-restart nexus --stack immich   # new containers for that stack, then the health check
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
stacks on a host nobody named. Stopping Nexus's stacks for a reboot leaves
Technitium on Panda running.

**Sync**, one host:
1. refresh the SSH keys;
2. on Nexus, snapshot first (`sync-YYYY-MM-DD-HHMM`, apps running, deleted
   after 48 hours);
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
change. It takes `--check` like a sync, and on Nexus it snapshots first too.

**Reboot a host by hand**: `infra-run stacks-down <host>`, reboot (on Nexus
and Pi, unlock it over SSH through dropbear), then `infra-run stacks-up <host>`.
`stacks-down` and `stacks-up` only stop and start what is deployed; they never
change it. With `--stack`, they act on those stacks alone: to roll back one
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
4. **backup**: Borg with the apps stopped. On Nexus, a recursive ZFS snapshot
   instead;
5. **upgrade** every package from every repository (`apt full-upgrade`,
   `autoremove --purge`, `autoclean`), then **reboot** if an update asks for
   it (never Nexus or Pi);
6. **start** every stack, first first, and wait until each is healthy;
7. **health**: every container healthy (one-shot containers exited 0). On
   Panda, Pi also asks Technitium a DNS query;
8. on Nexus, **Borg from the snapshot**, apps running.

With `borg_daily: false` in a host's inventory, the run makes no Borg backup
and says so ([A first backup that takes days](#a-first-backup-that-takes-days)).

Images are pulled before the stop, so the downtime covers only the backup or
snapshot, the upgrade and any reboot. Nothing updates packages between windows:
unattended-upgrades is removed.

When something fails:

- **A failed Borg backup** skips the upgrade and reboot. The apps start, a
  Pushover says so, and the host still counts as healthy.
- **Any other failure** after the stop starts the stacks again, then fails the
  host. A Pushover says which step failed. The hosts that depend on it are
  skipped (Bytebandit after Authentik, Nexus and Pi after Panda); the others
  carry on.
- **A host Pi loses** (unreachable) skips that: Ansible runs no rescue for a
  host it cannot reach. Ansible first tries a failed or stalled connection
  twice more (`retries` in `ansible.cfg`). If the host is still lost, infra-run
  waits a minute and runs `stacks-up` on it, which starts what is deployed
  and leaves running stacks alone. The Pushover says whether that worked; the
  host still counts as failed, so the hosts that depend on it are skipped.

## Notifications and logs

Pushover, end-to-end encrypted, carries only what needs you to act, and only
from the daily run:
- a host failed a step or its health check (and which hosts were skipped);
- a host was unreachable, and whether its stacks were started again;
- a Borg backup failed;
- a host needs a reboot that Ansible will not do (Nexus, Pi).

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

Two things cannot be in the vault, because Pi needs them to open it: the vault
key and Pi's Forgejo token (`~/.git-credentials`). They live on Pi only.
Pi's Borg backup holds them, and they need an offline copy too.

## Nexus storage

Two sets of ZFS snapshots, both recursive, configured in
`inventory/host_vars/nexus.yml`:

| Set | Taken by | When | Datasets | Kept |
| --- | --- | --- | --- | --- |
| `maint-YYYY-MM-DD` (`-2`, `-3`… for another run that day) | Ansible | Daily window, apps stopped | `hddpool/encrypted-parent/group-replicated`, `nvmepool/encrypted-parent`, `nvmepool/ROOT`, `nvmepool/home` | 30 |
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
- Ansible never reboots Nexus: booting needs the unlock passphrase, entered
  over SSH (dropbear in the initramfs).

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

`infra-run daily --check nexus` lists the datasets a run would create: none,
once every name in the inventory matches the datasets on Nexus.

Temporary data can go on Nexus's scratch disk, `/mnt/scratch`: not ZFS, no
snapshots, no backup. A stack that uses it lists it under `mounts`. If the
disk is not mounted, a run stops before anything is changed or stopped, and
a start leaves that stack down
([roles/stacks/README.md](roles/stacks/README.md#other-filesystems)).

Docker's own networks keep out of 172.18.0.0/16, where each network that needs
static addresses gets a /24 of its own (`docker_daemon_extra` in
`host_vars/nexus.yml`). 172.18.200.0 to 172.18.250.255 is nexus-pub's; the
private stacks take theirs from the rest.

Traefik's networks on Nexus come from two files: nexus-pub's applications in
`files/nexus/traefik/compose.override.yaml` here, the private stacks' in
infra-private's `files/nexus/traefik/compose.private.yaml`.

**Rolling back one stack:**

```bash
infra-run stacks-down nexus --stack immich
```

```bash
sudo zfs rollback -r nvmepool/encrypted-parent/docker-volumes/immich@maint-2026-12-01
```

(By hand: Ansible never rolls back.)

```bash
infra-run stacks-up nexus --stack immich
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
The runner is the exception: `backup_method: none` in its inventory, so it
has no Borg client, no repository and no Borg secrets
([The runner](#the-runner)).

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

A host's first Borg backup uploads everything. On Nexus that takes about two
days, and the daily run would wait for it: so would the hosts after Nexus,
and the next day's run, which gives up after three hours. So the first backup
runs by hand, and the daily run makes none while `borg_daily` is false in the
host's inventory. It still sets up the Borg client, takes Nexus's snapshot and
upgrades.

1. The daily run takes the host over with `borg_daily: false`.
2. On Nexus, in bash, mount that run's maintenance snapshot where the daily
   run mounts it (the datasets are `zfs_maintenance_datasets` in
   `inventory/host_vars/nexus.yml`), and back it up in a systemd unit, which
   goes on after you log out:

   ```bash
   sudo borg-run info >/dev/null || sudo borg-run init --encryption=repokey-blake2 --make-parent-dirs
   snap=maint-YYYY-MM-DD   # zfs list -H -t snapshot -o name nvmepool/home
   mapfile -t paths < <(sudo zfs-maint mount "$snap" /mnt/backup hddpool/encrypted-parent/group-replicated nvmepool/encrypted-parent nvmepool/ROOT nvmepool/home)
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
| `.ssh/id_ed25519` | Pi's Ansible key; the public half is in ssh-pubkeys `automation/` | Made once by hand |
| `.config/infra/vault-key` | The vault key | Made once by hand; offline copy |
| `.git-credentials` | Pi's Forgejo token, for infra-private (Nexus's private stacks included) | Made once by hand; offline copy |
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

Pi resolves Forgejo through Technitium. So first, point Pi's DNS at Panda,
10.10.10.2, and nothing else: no resolver the router hands out, over IPv4 or
IPv6, which would not know Forgejo's name. Then:

```bash
git config --global credential.helper store && git clone https://forgejo.holderhub.net/<owner>/infra-private ~/infra-private
```

The clone asks for the Forgejo user and token once and stores them in
`~/.git-credentials`. Put the vault key in `~/.config/infra/vault-key` (mode
0600), then run Pi's own daily run once, which installs everything else:

```bash
python3 ~/infra-ansible/bin/infra-run daily pi
```

From then on, `infra-run` is on the PATH and the timer runs the daily run.

## Taking over a host at home

Panda and Nexus are taken over in place:

1. On the host, as root: `bootstrap/first-login.sh` (above), which creates
   `ansible` with Pi's key.
2. From Pi, log in once and check the host key's fingerprint against the
   host's own (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` there):

   ```bash
   sudo -u ansible ssh ansible@<address> true
   ```

3. Fill in the host's address in `inventory/hosts.yml`, its stacks in
   `host_vars/` (Nexus's in infra-private), and its vault entries.
4. See what the daily run would change, and read the diff (Docker's settings,
   sshd, users, sanoid on Nexus):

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

Nexus's first Borg backup takes about two days: it is taken over with
`borg_daily: false`, and that backup runs by hand
([A first backup that takes days](#a-first-backup-that-takes-days)).

A project running under a name other than its inventory name keeps running:
Ansible manages projects by their inventory names only. Take it down by hand
before Ansible's first run there (`docker compose -p <old name> down`). On
Nexus this matters most: a bind volume keeps its data under any project name,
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

## The runner

`runner` is an OVH VPS (Debian 13, 2 vCPU, 4 GB) that runs Forgejo's CI
jobs, so code from a workflow never runs at home. It is outside the LAN: it
reaches Forgejo through the router, which forwards its two addresses, and
Traefik on Nexus (Forgejo has no address allowlist). Forgejo never connects
to it; nothing does but SSH. `runner.holderhub.net` points at
it (cloud-infra's Terraform, DNS only).

Its one stack is Forgejo's runner, from
[runner-pub](https://github.com/PatrickH298/runner-pub). Each job runs in a
new container with the host's Docker socket, so jobs can build and push
images. That makes a job root on the runner, which is why the runner is a
VPS of its own with nothing worth keeping (runner-pub's README.md, "Who can
run jobs here"). A second service in the stack removes the images no
container uses once a day, so old ones do not fill the disk.

The runner is registered with Forgejo once, by hand (runner-pub's README.md,
"Registering the runner"). The registration is in the vault
(`vault_forgejo_runner_uuid` and `vault_forgejo_runner_token`). The
inventory writes it to `/srv/secrets/forgejo-runner/runner.json`, which only
the runner's uid, 24182, can read.

Nothing on it needs keeping, so it has no backup (`backup_method: none`): a
broken or compromised runner is reinstalled, never restored. To install or
reinstall it:

1. In OVH's control panel, reinstall it with Debian 13.
2. On it, as root: `bootstrap/first-login.sh`, as for a host at home
   ([Taking over a host at home](#taking-over-a-host-at-home)).
3. From Pi, forget its old host key, then log in once and check the new key's
   fingerprint against the VM's own
   (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` there):

   ```bash
   sudo -u ansible ssh-keygen -R 135.148.138.62
   ```

   ```bash
   sudo -u ansible ssh ansible@135.148.138.62 true
   ```

4. See what the daily run would change, then run it:

   ```bash
   infra-run daily --check runner
   ```

   ```bash
   infra-run daily runner
   ```

Its vault (infra-private, `host_vars/runner/vault.yml`) holds its
healthchecks.io heartbeat and the runner's registration. A reinstall keeps
the registration: the daily run writes it again from the vault. After a
compromise, register the runner again with a new secret first: whoever had
the old one could take its jobs.

## Host keys

Daily runs and syncs never accept a changed SSH host key: Pi's known_hosts
must match, for Ansible's connection and for the stacks' files it sends
with rsync. `infra-run setup` is the only command that replaces a host's key,
because a rebuilt VM has a new one. For a host at home, check the key by hand
once ([Taking over a host at home](#taking-over-a-host-at-home)); for the
runner, after every reinstall ([The runner](#the-runner)).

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
separately on GitHub's runner with file-backed pools.

Renovate keeps ansible-core, the collections, the CI tools and the Actions
pinned and current. Nothing merges itself.
