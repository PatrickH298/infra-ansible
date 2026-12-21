# panda

Panda's public compose stacks, one directory each. infra-ansible deploys them
on Panda from its inventory (`inventory/host_vars/panda.yml` in
[the repository root](../..)),
after the internal Traefik from
[stacks/traefik-internal](../traefik-internal).

| Stack | What | Reached at |
| --- | --- | --- |
| [`technitium`](technitium/compose.yml) | Technitium DNS Server: DNS for Nexus, Pi and the LAN, resolving recursively itself | Port 53 (UDP and TCP) on Panda's addresses; console at `https://technitium.holderhub.net`, through Traefik |
| [`wol-relay`](wol-relay/compose.yml) | [wol-relay](https://github.com/PatrickH298/wol-relay): wakes a machine on one of Panda's VLANs when a requester with a token asks | `http://<Panda>:8098`, from the requesters in its config |

Panda's stacks start in this order, and stop in reverse: `traefik`, then
`technitium`, then `wol-relay`.

## How Panda runs these stacks

Each stack's entry in the inventory names this repository, a ref (`main`) and
the stack's directory (`path`). On every deployment, Pi copies that directory
to `/opt/stacks/<stack>` on Panda, writes `.env`, places the files the entry
lists, and runs `docker compose up --detach --wait` there under the stack's
name as its Compose project. infra-ansible's `roles/stacks/README.md` explains
every key, and the daily run's steps.

So, for every stack here:

- **The directory is rebuilt from git** on every deployment. State lives in
  named volumes (under `/var/lib/docker/volumes`, which Panda's Borg backup
  covers, apps stopped), never beside the compose file.
- **The stack's name is its Compose project's name**, which sets the
  volumes' names, `<stack>_<volume>`. Renaming the stack or a volume starts
  that volume empty.
- **No secrets here, and no `.env`.** Secrets come from infra-private's vault
  as files on Panda; `.gitignore` covers the paths the inventory places.
- **A merged change reaches Panda** at the next daily run (05:00
  America/New_York), or at once with `infra-run sync panda` on Pi.

### Technitium

- **Its data:** the volumes `technitium_config` (zones, settings, the
  console's users) and `technitium_logs` (query logs). They are the volumes
  of the Compose project `technitium` that Technitium ran as by hand, which
  is why the stack is called `technitium`. `ci/check-compose.sh` refuses a
  renamed volume.
- **DNS** is published on port 53 of every address Panda has. Technitium
  resolves names outside the LAN itself, through its own network
  (`technitium_default`), which has the route out.
- **The console** is not published: Traefik serves it, over
  `traefik-technitium`, a network Traefik shares with Technitium alone and
  creates itself (`files/panda/traefik/compose.override.yaml` in
  infra-ansible). That network has no route out. The network's name appears
  twice in `compose.yml`, in `networks:` and in `traefik.docker.network`;
  both must match the override.
- **Health:** its health check asks it for `localhost`, which it answers from
  its own built-in zone (no upstream needed), then loads the console. Each
  morning Pi also asks it for names outside the LAN
  (`stacks_health_dns_queries` in Panda's inventory).
- **Settings** (`DNS_SERVER_*`) apply on the first start only, with an empty
  config volume. After that, change them in the console.

### wol-relay

- **Its configuration** is private: targets, requesters and their tokens.
  It is `vault_wol_relay_config` in infra-private
  (`inventory/host_vars/panda/vault.yml`), the whole `config.json` as a block,
  in the format of wol-relay's
  [`config.example.json`](https://github.com/PatrickH298/wol-relay/blob/main/config.example.json),
  with each token inline (`"token": "..."`). infra-ansible writes it to
  `/srv/secrets/wol-relay/config.json`, and the stack reads it through
  `wol-relay/secrets/config.json`, a link the inventory places
  ([`wol-relay/secrets/README.md`](wol-relay/secrets/README.md)).
- **Uid 24181** is reserved for it: the relay runs as 24181:24181, and only
  that uid can read the file (mode 0400). No account or other container on
  Panda may use 24181. Traefik's 24180 is reserved the same way.
- **A changed configuration**: edit the vault entry, then
  `infra-run sync panda`. A sync gives a stack whose secrets changed new
  containers, so the relay reads the new file.
- **Host networking** is required: the magic packet must leave through
  Panda's own VLAN interfaces. The relay listens on port 8098 of every
  address Panda has (`bind_host` in the config); the firewall admits only its
  requesters (infra-ansible's `docs/firewall.md`).
- **Health:** the image's own health check (`GET /health`), which reads the
  same config.

## Moving from the hand-built stacks

Technitium and wol-relay ran by hand from this repository's directories, so
their Compose projects are already called `technitium` and `wol-relay`, and
Panda's hand-built Traefik's is `traefik`: the names of the inventory's
stacks. Ansible's first daily run on Panda stops each project by that name
and starts the new one in its place, and the named volumes carry over. The
steps are infra-ansible's README, "Taking over a host at home", with these
before the first run:

1. **The vault** (infra-private, `inventory/host_vars/panda/vault.yml`):
   - `vault_wol_relay_config`: today's `config.json`, with any `token_file`
     or `token_env` requester changed to an inline `token`;
   - `vault_cloudflare_dns_token`: a Cloudflare token of Panda's own
     (traefik-internal's `secrets/README.md`).
2. **The reserved uids are free on Panda.** Each command must print nothing:

   ```bash
   getent passwd 24180 24181
   ```

   ```bash
   getent group 24180 24181
   ```

3. **Review**, from Pi: `infra-run daily --check panda`. Then the real run.

While the run has Panda's stacks stopped (backup, upgrades, a reboot if one is
needed), Technitium does not answer: Nexus and Pi have no DNS until it is back.

Afterwards, on Panda, remove what the hand-built stacks left: their Traefik
network, which a container no longer uses (Docker refuses while one does,
and names it),

```bash
sudo docker network rm traefik_traefik-technitium
```

the hand-built Traefik's volumes, once the new Traefik has its certificate
(traefik-internal's `docs/operations.md`, "Verifying"),

```bash
sudo docker volume rm traefik_traefik-certs traefik_traefik-config
```

and the old checkout of this repository the stacks ran from.

## Updates

Renovate ([`renovate.json`](../../renovate.json), the repository's) keeps every image pinned by tag
and digest, and proposes each update as a pull request: one per stack, even
when two stacks use the same image. **No image update merges itself.**
Technitium is the DNS of Nexus and Pi, and a broken update would also stop Pi
from fetching the fix. Major updates wait for approval on the dependency
dashboard. Only CI tooling (GitHub Actions, the lint tools) merges itself once
the checks pass, major updates excepted: it cannot change Panda.

Updates wait 3 days after their release, so a broken release is usually
replaced before it reaches a pull request. Only Docker Hub tells Renovate when
an image was published, so Technitium's updates wait. wol-relay's image is on
GHCR and has no date: Renovate 42 and later would hold it back for good, under
*Pending Status Checks* on the dependency dashboard, and
`minimumReleaseAgeBehaviour: timestamp-optional` has Renovate propose it as
soon as it finds it instead. The image is rebuilt every week with the same
tag, so expect a digest update for it most weeks.

Renovate pushes its branches with git, not through GitHub's API
(`platformCommit: disabled`). This repository's commit IDs are SHA-256.
Renovate's API path reads them with a pattern made for 40-character IDs, finds
no changed file, and creates no branch: every update would stay under *Other
Branches* on the dependency dashboard and never become a pull request.
Renovate's own commits lose GitHub's *Verified* mark; the squash merge onto
`main` is still signed by GitHub. Remove the setting once Renovate reads
SHA-256 IDs there.

## Adding a stack

1. A directory with its `compose.yml` (or `compose.yaml`), following
   "Compose Stacks for infra-ansible" and the checks in
   [`ci/check-compose.sh`](ci/check-compose.sh), which pick up any directory
   with a compose file.
2. Checks of what it does in [`ci/smoke-test.sh`](ci/smoke-test.sh).
3. Behind Traefik: its network in Panda's override in infra-ansible,
   declared external here (traefik-internal's `docs/adding-a-service.md`).
4. Its entry in Panda's inventory, with `path: <directory>`, then
   `infra-run sync panda`. infra-ansible's `docs/firewall.md` gets any new
   connection in the same change.

## CI

Every pull request that changes this directory runs
[`stacks-panda.yml`](../../.github/workflows/stacks-panda.yml), called by the
repository's [`ci.yml`](../../.github/workflows/ci.yml), whose one required
check, `CI passed`, waits for it. Lint (yamllint, shellcheck, actionlint and
zizmor, pinned in [`ci/requirements.txt`](../../ci/requirements.txt)) runs
there for the whole repository.

- **Compose config**: [`ci/check-compose.sh`](ci/check-compose.sh), static
  checks of every stack. Seconds; starts nothing.
- **Smoke test**: [`ci/smoke-test.sh`](ci/smoke-test.sh) deploys each stack
  as infra-ansible does and checks it: Technitium answers DNS over UDP and
  TCP and serves its console on Traefik's network; wol-relay wakes with the
  right token only, runs as 24181, and no other uid can read its config; both
  stop cleanly. About a minute.

Locally, with Docker:

```bash
ci/check-compose.sh
```

```bash
ci/smoke-test.sh
```

`KEEP_RUNNING=1` leaves the smoke test's stacks running; `SKIP_PULL=1` uses
the images already present. The smoke test refuses to run on a machine with a
`traefik-technitium` network, such as Panda.
