# AGENTS.md

Guidance for coding agents (and people) changing this repository. README.md is
the operator's guide: what the system does and how to run it. This file is how
to change it without breaking a host.

## What this is

Ansible for two hosts, run from Pi by `bin/infra-run`, daily at 05:00
America/New_York and by hand:

| Host | What | Notes |
| --- | --- | --- |
| authentik | Lightsail VM | Terraform in cloud-infra creates it; `playbooks/setup.yml` configures it from scratch; state on the data disk at `/srv` |
| pi | The control node | Manages itself with `ansible_connection: local`; encrypted root, never rebooted by Ansible |

Nexus is not one of them any more. It ran Proxmox VE, with the stacks in a
VM, docker-gpu, and both were managed here; NixOS replaced both, and Nexus
now manages itself from its own repository, with its own copy of the stacks
that were stacks/nexus and the build of their step-ca image. What only
those two hosts used is gone (README.md, "Nexus and Panda"): add nothing
for Nexus here.

Panda is not one of them either: NixOS replaced Debian there too, and Panda
manages itself from its own repository, with wol-relay (stacks/panda). The
internal Traefik it ran (stacks/traefik-internal) is gone from here as well.
Add nothing for Panda here.

Bytebandit, ip-valet's VM, runs NixOS from cloud-infra's `nixos/`, with its
own copy of stacks/ip-valet and of the ingress. The copies here reach no
host: change them there. stacks/ip-valet and host_vars/bytebandit.yml stay
only as the way back until the move has settled (README.md, "Bytebandit").

Related repositories:
- **cloud-infra**: Terraform, and the minimal `user_data`.
- **infra-private**: a private GitHub repository. Holds the vault;
  `examples/infra-private/` shows its layout.
- **ssh-pubkeys**: login keys.
- **The stacks** are in this repository, under `stacks/`: one directory per
  group, each with its own README, CI scripts and workflow.

## Rules that protect the hosts

- **This repository is public.** Never commit a secret: no tokens, passwords,
  password hashes, private keys, or values from infra-private. Secrets are
  `vault_*` variables, defined only in infra-private's vault. IP addresses and
  hostnames are fine.
- **Secrets stay out of output.** A task that handles a secret has
  `no_log: true` and `diff: false`. A failed loop prints its whole item, so
  loop over stack names, never over stack entries (which hold secrets). The
  `stack_errors` filter names stacks and paths, never values.
- **One host per run.** Every playbook that touches hosts takes
  `-e target=<host>` and refuses a group or a pattern (`playbooks/tasks/target.yml`).
  Only `check.yml` and `fetch.yml` read every host, and they never connect to
  one. Order, dependencies and skipping live in `bin/infra-run`, not in
  playbooks.
- **Never lose data.**
  - No `docker compose down -v`, and no `up -y`.
  - Named volumes and data under `/srv` stay when a stack stops or is
    removed.
- **Leave what exists alone.**
  - An existing `admin` gets the ids in `users_logins` (uid 1500, its own
    group with gid 1500 as primary group) and keeps its other groups, shell
    and password; Ansible adds it to `sudo`. Nothing changes while a
    process runs as it on the host. `ansible` keeps its ids: Ansible logs in
    as it.
  - Other login accounts only have their passwords locked.
  - A stack's `host_dirs` are created if missing, never changed.
- **No downtime before it is needed.** In the daily run, everything that can
  fail without stopping a stack (configure, stage, pull) comes before the
  stop. After the stop, a failure starts the stacks again (`daily.yml`'s
  rescue). A host that becomes unreachable skips the rescue (Ansible runs
  none for it): infra-run runs `stacks-up` on it instead (`recover_stacks`).
  A failed Borg backup skips the upgrade but is not a host failure.
- **Reboots.** The daily run never reboots Pi: it needs its
  unlock passphrase, over SSH (`maintenance_unlock_over_ssh`). A control node
  without one may reboot itself, only at the end of the daily run
  (`maintenance_reboot_last`), and only when its inventory entry uses
  `ansible_connection: local`.
- **Check mode stays safe and useful.** Commands that change something are
  skipped in check mode. Read-only commands whose output later tasks need set
  `check_mode: false`. `infra-run daily --check <host>` is how a host at home
  is reviewed before Ansible takes it over, so it must pass on a host where
  nothing the run installs exists yet. A task that needs what the run would
  install (a new systemd unit, a new Borg client) is skipped in check mode
  when that would change. The end-to-end test's first scenario checks it.
  What runs on Pi alone (the stacks' stage, in Pi's cache) runs in check
  mode too: the check compares it with the host.
  A command whose `chdir` only a real run creates gets
  `when: not ansible_check_mode`: the module changes into it before it
  skips itself in check mode. A check starts no stack, so it skips the
  health check, which would wait for stacks that are stopped.

## Layout

| Path | What |
| --- | --- |
| `inventory/` | Hosts, `maintenance_order` and dependencies (`group_vars/all.yml`), each host's stacks and settings (`host_vars/`) |
| `playbooks/` | `daily`, `sync`, `sync-stacks`, `setup`, `stacks-down`, `stacks-up`, `stacks-restart`; `fetch` and `check`, which run first; shared task files in `playbooks/tasks/` |
| `playbooks/group_vars/all.yml` | Defaults every playbook needs: paths, `users_logins` |
| `roles/` | One concern each. `stacks` is used step by step with `tasks_from` (validate, prepare, pull, down, up, health, changes, remove, mounts) |
| `bin/infra-run` | What Pi runs. Python, stdlib plus `python3-yaml` and `python3-cryptography` from apt; runs outside the venv it manages |
| `bin/pushover_e2ee.py` | Pushover with end-to-end encryption |
| `bootstrap/first-login.sh` | First login on a host Ansible does not manage yet |
| `tests/` | Unit tests, the end-to-end test (`run.sh`) and its inventory |
| `stacks/` | The compose stacks, one directory per group, each with its own AGENTS.md or README, CI scripts and workflow (stacks/README.md) |
| `ci/changes.sh` | Which CI jobs a pull request's paths need; `ci.yml`'s `CI passed` is the one required check |
| `docs/firewall.md` | Every connection the network must allow for these hosts |

## Conventions

- **Modules:** fully qualified names (`ansible.builtin.copy`). `command` with
  `argv` rather than `shell`; `changed_when` on every command.
- **Line breaks in templates:** `join('\n')` works only in a double-quoted
  YAML string, where YAML turns the `\n` into a line break. In a `|` block,
  ansible-core writes it as a backslash and an `n`. There, put a value that
  holds its own line breaks (a command's `stdout`), or use a `for` loop.
- **Host keys:** every SSH connection checks the host's key in Pi's
  known_hosts. `synchronize` opens its own and by default accepts any key:
  give it `verify_host: true` (a unit test checks).
- **Variables:** prefixed with their role's name (`stacks_`, `borg_`, `upgrade_`).
  Inventory settings shared across roles are the exception (`stacks`,
  `private_stacks`, `maintenance_reboot`); `.ansible-lint` allows those.
  Every setting is explained in its role's `defaults/main.yml`.
- **Task names** are sentences that say what the task does. Templates go at
  the end of a name.
- **Comments say why**, not what the next line does.
- **Files on hosts** that Ansible writes start with a "Managed by Ansible
  (roles/<role>)" comment, where the format allows comments.
- **Stacks:** each entry's keys are in `roles/stacks/README.md`. A new key
  needs `stack_errors` (in `roles/stacks/filter_plugins/stacks.py`) updated
  too, or every run refuses the stack. Stacks live in `stacks/<group>/`
  (stacks/README.md) and the inventory names each with `src`; a private
  one would be in infra-private (`private_src`), which has none now. `repo`
  is still there for a stack from another repository: Pi fetches each
  repository and ref once, into the checkout `stack_checkout` names.
- **Service uids:** a stack whose container owns a secret, or whose image
  would run it as 1000 (many images' default user), runs as a uid and gid
  of its own, which no account and no other container uses on that host.
  No stack here has one now. These were taken here, and are not to be
  reused:
  - 24180: Traefik (stacks/traefik-internal; Nexus's Traefik keeps it);
  - 24181: wol-relay (stacks/panda; Panda keeps it);
  - 24182: Forgejo's runner (the runner, retired).

  Nexus's own (24183 to 24189, 20728 and 6952) are listed in its own
  repository now. A new one here takes the next number after the highest in
  either list (24190 today), so that a stack can move between hosts without
  a clash, and is listed here.
- **Docs:** short sentences, plain words, specifics over adjectives. Update
  README.md, and `roles/stacks/README.md` for stack keys, in the same change
  as the behaviour.
- **Firewall rules:** a change that adds, moves or removes a network
  connection updates `docs/firewall.md` in the same commit. Examples: a new
  host or address, a new service Pi or a host reaches, a new port. The file
  stays independent of any one firewall product.

## Pinned versions

- `requirements.in` pins ansible-core for Pi. After changing it, regenerate
  the hashes:
  `pip-compile --generate-hashes --strip-extras requirements.in`.
- `requirements.yml` pins the collections.
- `ci/requirements.in` pins the CI tools; regenerate the same way, with
  `--output-file=ci/requirements.txt`.
- Keep ansible-core the same in `requirements.in` and `ci/requirements.in`.
- Renovate updates all of these. GitHub Actions are pinned to commit SHAs.

## Checking a change

Every check below is in CI (`.github/workflows/ci.yml`). Run what applies
before pushing, with the tools from `ci/requirements.txt` and the collections
from `requirements.yml` installed:

```bash
yamllint --strict . && ansible-lint && shellcheck bootstrap/*.sh tests/*.sh roles/*/files/* ci/*.sh stacks/*/ci/*.sh
```

```bash
python3 -m unittest discover -s tests -p 'test_*.py'
```

```bash
grep -rhoE '\bvault_[a-z0-9_]+' inventory roles | sort -u | sed 's/$/: ci-placeholder/' > /tmp/vault.yml && ansible-playbook -i inventory playbooks/check.yml -e @/tmp/vault.yml
```

- **The end-to-end test** (`tests/run.sh`, about 10 minutes in CI) builds Debian 13
  containers running systemd and Docker, plus a Borg server and a local
  registry, and drives them with `bin/infra-run`. It needs Docker.
  - `KEEP=1` leaves the containers running.
  - Behind a TLS-inspecting proxy, set `TEST_PROXY_PORT` and
    `TEST_EXTRA_CA`.
  - A change in behaviour gets a scenario there.
- **Real hosts:** test there with `infra-run <command> <host> --check` first.
  Never run a playbook against them from anywhere but Pi.
