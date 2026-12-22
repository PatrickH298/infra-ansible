# nexus

Nexus's public compose stacks, one directory each. infra-ansible deploys them
in docker-gpu, Nexus's Docker VM, from its inventory
(`inventory/host_vars/docker-gpu.yml` in [the repository root](../..)),
after the internal Traefik from
[stacks/traefik-internal](../traefik-internal).
Nexus's private stacks are in infra-private.

| Stack | What | Reached at |
| --- | --- | --- |
| [`alert`](alert/compose.yaml) | Gotify: the notifications Beszel and Uptime Kuma send | alert.holderhub.net |
| [`authentik-proxy-outpost`](authentik-proxy-outpost/compose.yaml) | authentik's proxy outpost, behind Traefik's `authentik@file` | Traefik only |
| [`baikal`](baikal/compose.yaml) | Baïkal: CalDAV and CardDAV | baikal.holderhub.net |
| [`beszel`](beszel/compose.yaml) | Beszel's hub, and its agent on Nexus (host, disks, ZFS, containers) | beszel.holderhub.net |
| [`bytedav`](bytedav/compose.yaml) | Read-only WebDAV of the bb-media dataset (Apache httpd) | bytedav.holderhub.net |
| [`cloudflareddns`](cloudflareddns/compose.yaml) | docker-gpu.holderhub.net's A and AAAA records, kept at the home connection's addresses | Nothing reaches it |
| [`ha`](ha/compose.yaml) | Home Assistant | ha.holderhub.net |
| [`immich`](immich/compose.yaml) | Immich: photos and videos | immich.holderhub.net |
| [`ipvalet`](ipvalet/compose.yaml) | ip-valet's admin dashboard, which signs people in with authentik, and its UniFi worker (the router's allow lists) | ipvalet-admin.holderhub.net |
| [`komga`](komga/compose.yaml) | Komga: comics, manga and books, from bb-media and its own replicated dataset | read.holderhub.net |
| [`librespeed`](librespeed/compose.yaml) | LibreSpeed: the LAN speed test | speed.holderhub.net |
| [`minecraft`](minecraft/compose.yaml) | Minecraft (Better Create Aeronautics modpack) | Port 25565, from the internet |
| [`paperless`](paperless/compose.yaml) | Paperless-ngx: documents, with authentik sign-in | paperless.holderhub.net |
| [`step-ca`](step-ca/compose.yaml) | The holderhub certificate authority (Smallstep step-ca) | step.holderhub.net:9000, LAN only |
| [`suwayomi`](suwayomi/compose.yaml) | Suwayomi: manga reader and downloader, behind authentik | suwayomi.holderhub.net |
| [`syncthing`](syncthing/compose.yaml) | Syncthing: folders kept in sync with your devices, which connect on TCP 22000 | syncthing.holderhub.net (its GUI); port 22000, from the internet |
| [`uptime-kuma`](uptime-kuma/compose.yaml) | Uptime Kuma, with a read-only Docker socket proxy | uptime.holderhub.net |
| [`vaultwarden`](vaultwarden/compose.yaml) | Vaultwarden: passwords | vaultwarden.holderhub.net |

Every name under holderhub.net goes through Traefik, on 443 behind the LAN
allowlists and on the mtls entry point (48000) with a client certificate.

## How Nexus runs these stacks

Each stack's entry in the inventory names this repository, a ref (`main`) and
the stack's directory (`path`). On every deployment, Pi copies that directory
to `/opt/stacks/<stack>` on Nexus, writes `.env`, places the files the entry
lists, writes its secrets, and runs `docker compose up --detach --wait` there
under the stack's name as its Compose project. infra-ansible's
`roles/stacks/README.md` explains every key, and the daily run's steps.

So, for every stack here:

- **The directory is rebuilt from git** on every deployment: no state beside
  the compose file.
- **State lives on ZFS datasets.** Every named volume is a bind into the
  stack's own dataset, `nvmepool/encrypted-parent/docker-volumes/<stack>`, or
  its own datasets under `hddpool/encrypted-parent/group-replicated` (Immich's
  library, Komga's replicated manga, Suwayomi's downloads, Syncthing's
  folders), or a shared dataset made by hand (`bb-media`). One exception:
  Syncthing's `hddpool/bitwarden-backups`, outside `encrypted-parent` and
  unencrypted on purpose, since it holds Bitwarden's exports, encrypted
  themselves. The inventory lists each stack's datasets, as they are named
  on Nexus. Nexus backs up its datasets, not `/var/lib/docker`, so a plain
  named volume would hold state no backup sees: `ci/check-compose.sh` refuses
  one.
- **Temporary data can go on the scratch disk,** `/mnt/scratch`: not ZFS, no
  snapshots, no backup. A stack binds its own directory there,
  `/mnt/scratch/<stack>/…`, with the long syntax and `create_host_path: false`
  (never a named volume). Its inventory entry lists `mounts: [/mnt/scratch]`
  and the directories under `host_dirs`. If the disk is not mounted, a run
  stops before anything is stopped, a start leaves the stack down, and Docker,
  after a reboot, does not start its containers: nothing writes to the root
  disk in its place.
- **No secrets here, and no `.env`.** Secrets come from infra-private's vault
  as files under `/srv/secrets` on Nexus: env files (`env_file`, required), or
  files the stack reads through a link the inventory places in its
  `secrets/` (each stack's `secrets/README.md` names them).
- **Traefik's networks:** each routed stack joins `traefik-<app>`, a network
  Traefik shares with it alone and creates itself, from Nexus's networks file
  in infra-ansible (`files/nexus/traefik/compose.override.yaml`). They have no
  route out: a stack that needs one has its own network too. Two have a fixed
  subnet, so Traefik's address on them can be trusted for X-Forwarded-For:
  `traefik-ha` (172.18.200.0/24, Traefik at 172.18.200.2) and
  `traefik-ipvalet` (172.18.201.0/24, at 172.18.201.2). 172.18.200.0 to
  172.18.250.255 is reserved for this repository's fixed subnets.
- **Container names** are `<stack>-<service>-1`. Where something reached a
  container by its old `container_name`, a network alias keeps that name:
  `alert` (Gotify, for the apps' notification settings), `dockerproxy-kuma`
  (Uptime Kuma's Docker host) and `authentik-proxy-outpost` (Traefik's
  `AUTHENTIK_OUTPOST_URL`).
- **A merged change reaches Nexus** at the next daily run (05:00
  America/New_York), or at once with `infra-run sync nexus` on Pi. A sync gives
  a stack whose secrets changed new containers, which read them.

### The vault

Each in infra-private's `inventory/host_vars/nexus/vault.yml`; the inventory
writes them to `/srv/secrets`:

| Variable | Stack | What |
| --- | --- | --- |
| `vault_authentik_outpost_token` | authentik-proxy-outpost | The outpost's token, from authentik (Outposts) |
| `vault_bytedav_htpasswd` | bytedav | The whole htpasswd file (`htpasswd -nB <user>`) |
| `vault_cloudflare_ddns_token` | cloudflareddns | A Cloudflare token for this only: Zone / Zone / Read and Zone / DNS / Edit on holderhub.net |
| `vault_immich_db_password` | immich | The database password (DB_PASSWORD and POSTGRES_PASSWORD) |
| `vault_ipvalet_dashboard_api_key` | ipvalet | The dashboard's admin key |
| `vault_ipvalet_dashboard_oidc_client_secret` | ipvalet | The client secret of the dashboard's provider in authentik |
| `vault_ipvalet_dashboard_oidc_allowed_groups` | ipvalet | The authentik groups whose members may sign in to the dashboard: comma-separated, names exact, no single quote |
| `vault_ipvalet_unifi_worker_key` | ipvalet | The UniFi worker's key |
| `vault_ipvalet_unifi_controller_key` | ipvalet | A UniFi Network API key for the router |
| `vault_paperless_db_password` | paperless | The database password (PAPERLESS_DBPASS and POSTGRES_PASSWORD) |
| `vault_paperless_secret_key` | paperless | PAPERLESS_SECRET_KEY |
| `vault_paperless_oidc_providers` | paperless | PAPERLESS_SOCIALACCOUNT_PROVIDERS: the JSON with authentik's client id and secret |

A database password must keep matching its database: POSTGRES_PASSWORD only
applies when the database is created.

## Moving from the hand-built stacks

The hand-built stacks ran from directories named as these, so their Compose
projects already have the inventory's names, and their volumes bind to the
same dataset paths. Ansible's first daily run on Nexus stops each project by
that name and starts the new one in its place, on the same data. The steps are
infra-ansible's README, "Taking over a host at home". Before the first run:

1. **The vault entries** above. Copy today's values exactly:
   - Immich's database password, from today's compose file;
   - Paperless's database password is `paperless` today (its default): keep
     it, or change it first in the database
     (`ALTER USER paperless PASSWORD '...'`);
   - Paperless's sign-in: a new provider and application in authentik (the
     old one is deleted), then its client id and secret in
     `vault_paperless_oidc_providers`;
   - bytedav's htpasswd file, as it is beside today's compose file.
2. **Home Assistant**, in its `configuration.yaml` on the dataset: trust
   Traefik's new address, 172.18.200.2 (`ha/compose.yaml` shows the lines).
   Otherwise it refuses every request through Traefik.
3. **The step-ca image's publisher:** in the package's settings on GitHub
   (ghcr.io/patrickh298/step-ca-uid, *Manage Actions access*), give this
   repository *Write*, so the workflow can publish.

Afterwards:

- **Uptime Kuma's Docker monitors** name containers, and every container has
  a new name: pick each one again.
- **The old Traefik networks** (`traefik_traefik-<app>`) are unused once
  traefik-internal runs: remove them (traefik-internal's
  `docs/deploying.md`).
- **This repository's `develop` branch** still holds a secret in its history
  (Paperless's old client secret, revoked): delete the branch.

## Updates

Renovate, the GitHub app ([`renovate.json`](../../renovate.json), the repository's), keeps every
image pinned by tag and digest, and proposes each update as a pull request:
one per stack.
**No image update merges itself**; only CI tooling does. Major updates wait for
approval on the dependency dashboard.

- **Updates wait 3 days** after their release, so a broken release is
  usually replaced before it reaches a pull request. Only Docker Hub tells
  Renovate when an image was published, and a tag pushed there again starts
  the 3 days again: the Minecraft server's `latest`, rebuilt often, can take
  longer. Images on GHCR, lscr.io and codeberg.org have no date. Renovate 42
  and later would hold them back for good, under *Pending Status Checks* on
  the dependency dashboard; `minimumReleaseAgeBehaviour: timestamp-optional`
  has Renovate propose them as soon as it finds them instead. To wait on
  one, leave its pull request open.
- **Renovate pushes its branches with git**, not through GitHub's API
  (`platformCommit: disabled`). This repository's commit IDs are SHA-256.
  Renovate's API path reads them with a pattern made for 40-character IDs,
  finds no changed file, and creates no branch: every update would stay
  under *Other Branches* on the dependency dashboard and never become a pull
  request. The cost is small: Renovate's own commits lose GitHub's
  *Verified* mark, but the squash merge onto `main` is still signed by
  GitHub. Remove the setting once Renovate reads SHA-256 IDs there.
- **Images with no version tag for what Nexus runs** are pinned by digest on
  their moving tag (`latest`, or `main` for ip-valet): Baïkal, LibreSpeed,
  cloudflare-ddns, the Minecraft server and ip-valet. Each new digest is a
  pull request.
- **Immich's server and machine learning** move together; its database image
  only by hand, with Immich's release notes.
- **Postgres** never jumps a major version: that needs a dump and restore.
- **The authentik outpost** follows authentik itself: merge
  authentik-server's update first.
- **step-ca's image** is [`step-ca/Dockerfile`](step-ca/Dockerfile): Renovate
  proposes new step-ca releases there, and
  [`step-ca-image.yml`](.github/workflows/step-ca-image.yml) publishes the
  image when the change reaches `main`. It checks that step-ca runs with no
  capabilities and `no-new-privileges`, the reason the image exists.

## Adding a stack

1. A directory with its `compose.yaml`, following "Compose Stacks for
   infra-ansible" and the checks in
   [`ci/check-compose.sh`](ci/check-compose.sh), which pick up any directory
   with a compose file. A container that holds a secret, or whose image
   runs as 1000, gets a uid and gid of its own: the next in infra-ansible's
   AGENTS.md ("Service uids"), listed there and in `own_uid` in
   `ci/check-compose.sh`, and owning its datasets' directories. Set by
   `user:`, it mounts its volumes with `nocopy`: Docker would give an empty
   dataset directory the image's owner.
2. Its smoke test: add it to the matrix in
   [`.github/workflows/ci.yml`](.github/workflows/ci.yml), and checks of
   what it does to [`ci/smoke-test.sh`](ci/smoke-test.sh).
3. Behind Traefik: its network in Nexus's networks file in infra-ansible,
   declared external here.
4. Its entry in Nexus's inventory, with `path: <directory>` and its datasets
   (on the scratch disk: `mounts` and `host_dirs`), then
   `infra-run sync nexus`. infra-ansible's `docs/firewall.md` gets any new
   connection in the same change.

## CI

Every pull request that changes this directory runs
[`stacks-nexus.yml`](../../.github/workflows/stacks-nexus.yml), called by the
repository's [`ci.yml`](../../.github/workflows/ci.yml), whose one required
check, `CI passed`, waits for it. Lint (yamllint, shellcheck, actionlint and
zizmor, pinned in [`ci/requirements.txt`](../../ci/requirements.txt)) runs
there for the whole repository.

- **Compose config**: [`ci/check-compose.sh`](ci/check-compose.sh), static
  checks of every stack. Seconds; starts nothing.
- **Smoke test**: [`ci/smoke-test.sh`](ci/smoke-test.sh), one job per stack:
  it deploys the stack as infra-ansible does (dataset directories, secrets as
  files, Traefik's networks), waits until every container is healthy, checks
  there is no anonymous volume and that Traefik's network reaches each routed
  service, checks what the stack is for, and stops it. Three stacks need what
  only Nexus reaches (authentik, Cloudflare with a real token, ip-valet's API
  and the router) and are checked statically only:
  authentik-proxy-outpost, cloudflareddns and ipvalet. Where a runner lacks
  Nexus's hardware, `ci/overlays/<stack>.yaml` takes it out (GPU, disks), and
  Minecraft runs a plain server instead of the modpack.

Locally, with Docker, on a disposable machine only (the smoke test writes
under `/mnt` and `/srv/secrets`, and refuses where `/mnt/nvmepool` is not its
own):

```bash
ci/check-compose.sh
```

```bash
ci/smoke-test.sh alert bytedav
```

`KEEP_RUNNING=1` leaves the stacks running, `SKIP_PULL=1` uses the images
already present, and `DOCKERHUB_MIRROR=mirror.gcr.io` pulls Docker Hub's
images (same digests) from a mirror when Docker Hub rate-limits the machine.
