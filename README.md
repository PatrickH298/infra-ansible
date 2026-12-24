# infra-ansible

Ansible for two hosts: Authentik, a Lightsail VM, and Pi, at home. Pi runs it:

- daily at 05:00 Eastern, the maintenance run: update, back up, upgrade,
  restart;
- by hand, one host at a time: a sync (of everything, or of the stacks only),
  the setup of a new VM, stacks down and up for a reboot.

Nexus and Panda, at home too, are not managed here: NixOS manages each, with
everything it runs, from its own repository ([Nexus and Panda](#nexus-and-panda)).
Nor is Bytebandit, the other Lightsail VM ([Bytebandit](#bytebandit)).

Terraform in [cloud-infra](https://github.com/PatrickH298/cloud-infra) creates
the cloud resources. The compose stacks are here too, in
[`stacks/`](stacks/README.md), so a stack and its inventory entry change in
one pull request and deploy from the same commit.

This repository is public. Secrets live in
**infra-private**, a private GitHub repository ([its layout](examples/infra-private/README.md)).
IP addresses are fine here.

## Contents

- [Layout](#layout)
- [Hosts](#hosts)
- [Runs](#runs)
- [The daily run](#the-daily-run)
- [Notifications and logs](#notifications-and-logs)
- [Secrets](#secrets)
- [Nexus and Panda](#nexus-and-panda)
- [Bytebandit](#bytebandit)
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
| `playbooks/` | `daily`, `sync`, `sync-stacks`, `setup`, `stacks-down`, `stacks-up`, `stacks-restart`; `fetch` and `check`, which infra-run runs first |
| `roles/` | `base`, `data_disk`, `docker`, `users`, `sshd`, `heartbeat`, `borg`, `upgrade`, `stacks`, `control` |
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
| 2 | pi | 10.10.40.45 | | Borg of its own secrets | Never: Pushover says when |

Pi reaches every host by its IPv4 address in `inventory/hosts.yml`, never by
name, so no run depends on DNS. Pi also has IPv6 addresses, but they are not
static and are not used inside the LAN. The order and dependencies are
`maintenance_order` in `inventory/group_vars/all.yml`.

Pi resolves names through Technitium on Nexus, at 10.10.10.10, which Nexus
runs itself (nothing here manages it).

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

Every other login account, such as a personal account on a host taken over
in place, has its password locked and nothing else changed. It can still log
in over SSH with the keys in its own `~/.ssh/authorized_keys`.

Root can never log in over SSH. Its password, for the console, is
`vault_root_password_hash` from the vault, the same on every host
([examples/infra-private](examples/infra-private/README.md#roots-password)).
Without one, root's password is locked on the cloud VMs and left as it is at
home.

## Runs

On Pi, as any user with sudo (infra-run switches to `ansible`):

```bash
infra-run daily                     # every host, in order (the timer runs this)
infra-run daily --check             # what the daily run would change, changing nothing
infra-run daily authentik           # one host's daily run, no notifications
infra-run sync authentik            # deploy what changed on one host
infra-run sync authentik --check    # what a sync would change
infra-run sync-stacks authentik     # deploy what changed in the stacks, nothing else
infra-run setup authentik           # set up a new or rebuilt cloud VM
infra-run stacks-down authentik     # stop every stack on one host
infra-run stacks-up authentik       # start them again and check their health
infra-run stacks-down authentik --stack ingress   # only that stack (repeat --stack for more)
infra-run stacks-restart authentik --stack ingress   # new containers for that stack, then the health check
infra-run status                    # how the last runs went
infra-run notify-test               # a test Pushover and healthchecks.io pings
```

Every command first updates Pi's checkouts of infra-ansible and infra-private
(`git pull --ff-only`). If that fails, it carries on with the checkouts it has.
It installs the pinned Ansible and collections when `requirements.txt` or
`requirements.yml` changed, and checks the inventory (`playbooks/check.yml`).
Then it fetches the stack repositories and ssh-pubkeys (`playbooks/fetch.yml`).

Every playbook acts on exactly one host: `-e target=<host>`, which infra-run
passes. A group, a pattern or no target is refused, so a run never stops
stacks on a host nobody named.

**Sync**, one host:
1. refresh the SSH keys;
2. stage every stack;
3. deploy only the stacks whose files or secrets changed, or that are not
   running, and take down stacks no longer listed. A stack whose secrets
   changed gets new containers, which read the new secrets. The other stacks
   deployed, from the same repository or not, keep every container whose
   configuration did not change.

A sync never upgrades, backs up or reboots.

**Sync the stacks only**: `infra-run sync-stacks <host>` is a sync without
step 1. Login users, their keys and sudo stay as they are, and only the stacks
change. Use it to deploy a stack change when the keys step would stop a full
sync, for example while `admin` has processes running and its ids must
change. It takes `--check` like a sync.

**Reboot a host by hand**: `infra-run stacks-down <host>`, reboot (on Pi,
unlock it over SSH through dropbear), then `infra-run stacks-up <host>`.
`stacks-down` and `stacks-up` only stop and start what is deployed; they never
change it. `stacks-up` names a stack that was never deployed on the host,
and checks the health of the others only. With `--stack`, they act on those
stacks alone.

**Restart a stack**: `infra-run stacks-restart <host> --stack <name>` gives
that stack new containers from what is deployed, then runs the health check.
Its networks and volumes stay, and the other stacks are not touched. Without
`--stack`, every stack on the host restarts, first first. A sync already does
this for a stack whose secrets changed; restart by hand for a stack that
misbehaves, or after changing a file it reads at start outside Ansible.

## The daily run

From 05:00 America/New_York (`infra-daily.timer` on Pi), Pi first fetches
every repository. Then each host in turn:

1. **configure**: re-apply every role, so a host that drifts is put back;
2. **stage** the next version of each stack next to the running one, and
   **pull** its images, while the stacks still run;
3. **stop** every stack, last first;
4. **backup**: Borg with the apps stopped;
5. **upgrade** every package from every repository (`apt full-upgrade`,
   `autoremove --purge`, `autoclean`), then **reboot** if an update asks for
   it (never Pi: a Pushover says when it needs one);
6. **start** every stack, first first, and wait until each is healthy;
7. **health**: every container healthy (one-shot containers exited 0).

With `borg_daily: false` in a host's inventory, the run makes no Borg backup
and says so ([A first backup that takes days](#a-first-backup-that-takes-days)).

Images are pulled before the stop, so the downtime covers only the backup, the
upgrade and any reboot. Nothing updates packages between windows:
unattended-upgrades is removed.

When something fails:

- **A failed Borg backup** skips the upgrade and reboot. The apps start, a
  Pushover says so, and the host still counts as healthy.
- **Any other failure** after the stop starts the stacks again, then fails the
  host. A Pushover says which step failed. The hosts that depend on it are
  skipped (`depends_on`; no host has one now); the others carry on.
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
- a host needs a reboot that Ansible will not do (Pi).

`bin/pushover_e2ee.py` encrypts the message, title, url and url_title fields
with Pushover's scheme (gzip, AES-256-CBC, HMAC-SHA256, base64) and sends
`encrypted=1`. A notification that cannot be sent is queued and retried at the
end of the run and at the start of the next one. This covers the time when
DNS or the internet is down.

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

## Nexus and Panda

Until December 2026, Nexus ran Proxmox VE with docker-gpu, its Docker VM, and
this repository managed both. NixOS replaced both: Nexus now manages itself
from its own repository, with its own copy of what was `stacks/nexus` and of
`stacks/traefik-internal`, its snapshots, its Borg backup and its UPS. Pi no
longer connects to it.

What only those two hosts used is gone too: the Proxmox VE, NUT and ZFS
roles, the stacks' ZFS datasets, the storage and VM host settings, `infra-run
pve-cycle`, `stacks/nexus`, and the build of the step-ca image Nexus runs,
which Nexus's own repository builds now. This repository's history has them,
as of December 2026.

Panda followed in the same month: NixOS replaced Debian there too, and Panda
manages itself from its own repository, with wol-relay, which was
`stacks/panda`. `stacks/traefik-internal`, the internal Traefik that Panda
ran, went with it, since no host here runs it any more. This repository's
history has both, and Pi no longer connects to Panda either.

## Bytebandit

ip-valet's VM runs NixOS too, since December 2026. Its system, its stacks and
their encrypted secrets are in cloud-infra's
[`nixos/`](https://github.com/PatrickH298/cloud-infra/blob/main/nixos/README.md),
and it deploys them itself. Change `stacks/ip-valet` and the ingress of that VM
there: the copies here reach no host. `stacks/ip-valet` and
`inventory/host_vars/bytebandit.yml` stay until the move has settled, as the
way back. `stacks/traefik-crowdsec` is still Authentik's ingress.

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

A host's first Borg backup uploads everything. For a lot of data that can
take days, and the daily run would wait for it: so would the hosts after it,
and the next day's run, which gives up after three hours. So
the first backup runs by hand, and the daily run makes none while `borg_daily`
is false in the host's inventory. It still sets up the Borg client and
upgrades.

The same goes for a backup from a new Borg cache: it uploads little, since the
repository holds the data already, but reads every file.

1. The daily run takes the host over with `borg_daily: false`.
2. On the host, in bash, back up its `borg_paths` in a systemd unit, which
   goes on after you log out. The apps keep running: the next daily run makes
   the consistent backup, and reads only what changed.

   ```bash
   sudo borg-run info >/dev/null || sudo borg-run init --encryption=repokey-blake2 --make-parent-dirs
   host=newhost   # its name in the inventory
   paths=(/var/lib/docker/volumes /home)   # its borg_paths
   sudo systemd-run --unit=borg-first --collect -E HOME=/root borg-run create --stats --one-file-system --exclude-caches --compression zstd,3 --lock-wait 600 "::$host-{now:%Y-%m-%dT%H:%M:%S}" "${paths[@]}"
   journalctl -fu borg-first
   ```

   The options and archive name are the daily run's (add an `--exclude=`
   for each of the host's `borg_exclude`). Prune counts the archive with the
   others, and the next daily backup skips the files that have not changed
   since.
3. If it stops (a reboot, the network), run the `systemd-run` line again.
   Borg keeps a checkpoint every 30 minutes and uploads only what is missing.
4. When it is done: `borg_daily` back to true.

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

Point Pi's DNS at Technitium on Nexus, 10.10.10.10. infra-private is private,
so Pi reads it over SSH with its own key: add `~/.ssh/id_ed25519.pub` to
infra-private on GitHub as a deploy key (Settings, Deploy keys), with write
access on: the vault is edited on Pi, where its key is, and pushed from
there. A deploy key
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

Panda, Nexus and docker-gpu were taken over in place, before NixOS replaced
them. A new host at home would be too:

1. On the host, as root: `bootstrap/first-login.sh` (above), which creates
   `ansible` with Pi's key.
2. From Pi, log in once and check the host key's fingerprint against the
   host's own (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` there):

   ```bash
   sudo -u ansible ssh ansible@<address> true
   ```

3. Fill in the host's address in `inventory/hosts.yml`, its stacks in
   `host_vars/`, and its vault entries.
4. See what the daily run would change, and read the diff (Docker's settings,
   sshd, users, Borg):

   ```bash
   infra-run daily --check <host>
   ```

   Check mode installs nothing, so it cannot try what the run would install:
   it does not start the new heartbeat timer, and it cannot open the Borg
   repository with a Borg client the run would set up. It starts no stack
   either, so it does not check their health, and the stacks may be stopped
   meanwhile. It says so, and the real run does all of it. It needs `python3-apt` and `rsync` on the host,
   which the real run installs but a check cannot: if the check says one
   is missing, `sudo apt install python3-apt rsync` there.

5. Then for real, in a quiet moment, logged out of `admin` on the host (its
   uid changes if it is not 1500): `infra-run daily <host>`.

Stacks move to `/opt/stacks/<name>` with the same Compose project names, so
named volumes carry over. A stack whose compose file keeps state in relative
paths beside it needs those paths moved, or listed under `preserve`.

A host with days of data for its first Borg backup is taken over with
`borg_daily: false`, and that backup runs by hand
([A first backup that takes days](#a-first-backup-that-takes-days)).

A project running under a name other than its inventory name keeps running:
Ansible manages projects by their inventory names only. Take it down by hand
before Ansible's first run there (`docker compose -p <old name> down`). A
bind volume keeps its data under any project name, so the old and the new
containers would share the same data. Every run lists
the projects it does not manage in its output.

## A new or rebuilt cloud VM

cloud-infra's minimal `user_data` creates both users with their keys at first
boot; everything else is the setup run. After the Terraform apply:

```bash
infra-run setup authentik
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
against the real inventory, and the end-to-end test. Each group of stacks has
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
