# AGENTS.md

Guidance for coding agents working in this directory of the repository. `CLAUDE.md` is a link
to this file. [README.md](README.md) explains what each stack does and how
Nexus runs it; read it before changing anything.

## What this is

Nexus's public compose stacks, one directory each, deployed by
infra-ansible's stacks role
([the repository root](../..),
`roles/stacks/`) from Nexus's inventory, each entry naming its directory with
`path` and its ZFS datasets. The internal Traefik in front of them is
[stacks/traefik-internal](../traefik-internal).
Nexus's private stacks live in infra-private: never name them here.

## Rules that must not break

- **The repository is public.** No secrets, no `.env`, no per-host files in
  git. `.gitignore` covers the paths the inventory places; keep it that way.
  Secrets are files infra-ansible writes from infra-private's vault under
  `/srv/secrets`, read through `env_file` or a link in the stack's
  `secrets/`. A value with `$` goes in a file, never an env file: Compose
  interpolates env files.
- **Data lives on datasets, at these paths.** Every named volume binds into
  the stack's own dataset (`/mnt/nvmepool/encrypted-parent/docker-volumes/<stack>/…`,
  or its own under `/mnt/hddpool/encrypted-parent/group-replicated/`), or one
  listed in `ci/check-compose.sh` (a shared one, or Syncthing's unencrypted
  `hddpool/bitwarden-backups`). Never change a `device` path:
  Docker keeps a volume's options from its creation, and the data is there.
  Never a plain named volume: Nexus backs up datasets, not `/var/lib/docker`.
  Temporary data may go on the scratch disk instead, by a bind into
  `/mnt/scratch/<stack>/` (README.md, "How Nexus runs these stacks").
- **A stack's directory is its inventory name and Compose project name.**
  Renaming one leaves the old project running on the same data.
- **Uids of their own.** The services in `own_uid` (`ci/check-compose.sh`)
  run as a uid and gid that nothing else on Nexus uses, listed in
  infra-ansible's AGENTS.md; Nexus's inventory makes their datasets'
  directories theirs. Change a uid in all three places, and on Nexus's
  files, or not at all. One set by `user:` mounts its volumes with
  `nocopy`: into an empty dataset directory, Docker would copy the image's
  directory, and give the directory the image's owner. No service is set
  to run as 1000, many images' default user. Uptime Kuma keeps its image's: its embedded MariaDB runs as
  1000, which Uptime Kuma fixes.
- **Names other containers use are an interface.** The aliases `alert`,
  `dockerproxy-kuma` and `authentik-proxy-outpost`; the networks
  `alert-apps` and `traefik-<app>`. Traefik's networks are
  created by Nexus's networks file in infra-ansible
  (`files/nexus/traefik/compose.override.yaml`): a stack declares its network
  external, by that name, and repeats the name in `traefik.docker.network`.
  Change both sides together.
- **Fixed subnets** come from 172.18.200.0 to 172.18.250.255, reserved for
  this repository: `traefik-ha` is 172.18.200.0/24 and `traefik-ipvalet`
  172.18.201.0/24, Traefik at `.2`. Home Assistant's `trusted_proxies` and
  ip-valet's `IPVALET_DASHBOARD_TRUSTED_PROXIES` name those addresses.
- **No image update merges itself** (the root's `renovate.json`); only CI tooling does.
  Postgres never jumps a major version; Immich's database image changes only
  by hand; the authentik outpost never runs ahead of authentik.
- **infra-ansible's compose rules** ("Compose Stacks for infra-ansible"; CI
  checks them in `ci/check-compose.sh`): no top-level `name:`, no
  `container_name`, no `build:`, images pinned as `tag@sha256:digest`, a
  health check on every long-running service (or the image's own, listed in
  the script), `restart: unless-stopped`, a stop well within 120 s, no
  anonymous volumes (an image's `VOLUME` included: map it, or a tmpfs), binds
  into datasets with `create_host_path: false`.

## Changing things

- A new stack: README.md, "Adding a stack".
- A new behaviour: a check in `ci/smoke-test.sh` that would fail without it.
- Image versions: Renovate keeps them current. Bump by hand only with tag and
  digest together.
- step-ca's image: `step-ca/Dockerfile`, published by
  `.github/workflows/step-ca-image.yml`.
- Docs: plain sentences that say why, not just what. Keep README.md, the
  comments in the compose files and infra-ansible's inventory entries
  consistent.

## Testing

Lint runs for the whole repository, from its root, with the tools pinned in
`ci/requirements.txt` there (AGENTS.md at the root, "Checking a change"):

```bash
yamllint --strict . && shellcheck stacks/*/ci/*.sh && actionlint && zizmor --persona regular .github/workflows
```

From this directory, the static compose checks (seconds, starts nothing):

```bash
ci/check-compose.sh
```

End to end, with Docker, on a disposable machine only (writes under `/mnt`
and `/srv/secrets`):

```bash
ci/smoke-test.sh <stack>
```

CI runs the last two in `.github/workflows/stacks-nexus.yml`, called by the
root's `ci.yml` when this directory changes; its one required check is
`CI passed`.
