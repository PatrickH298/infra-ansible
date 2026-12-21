# AGENTS.md

Guidance for coding agents working in this directory of the repository. `CLAUDE.md` is a link
to this file. [README.md](README.md) explains what each stack does and how
Panda runs it; read it before changing anything.

## What this is

Panda's public compose stacks, one directory each (`technitium`,
`wol-relay`), deployed by infra-ansible's stacks role
([the repository root](../..),
`roles/stacks/`) from Panda's inventory, each entry naming its directory with
`path`. The internal Traefik in front of them is a separate repository,
[stacks/traefik-internal](../traefik-internal).

## Rules that must not break

- **The repository is public.** No secrets, no `.env`, no per-host files in
  git. `.gitignore` covers the paths the inventory places; keep it that way.
  Secrets are files infra-ansible writes from infra-private's vault.
- **Names are Panda's data.** A stack's directory is its inventory name and
  its Compose project name, which names its volumes (`<stack>_<volume>`).
  Never rename a stack directory or a volume key: Technitium's DNS
  configuration is in `technitium_config`. `ci/check-compose.sh` refuses a
  renamed Technitium volume.
- **Traefik's networks belong to Traefik.** Panda's override in infra-ansible
  (`files/panda/traefik/compose.override.yaml`) creates them; a stack here
  declares its network external, by that name, and repeats the name in
  `traefik.docker.network`. Change both sides together.
- **Uid 24181 is wol-relay's**, reserved on Panda: it owns the requesters'
  tokens. It appears in `wol-relay/compose.yml`, in Panda's inventory (the
  config file's owner) and in the smoke test: change them together, or not at
  all. 24180 is Traefik's.
- **Technitium is the DNS of Nexus and Pi.** Pi needs DNS to fetch a fix, so a
  broken Technitium is hard to undo remotely. No image update merges itself
  (the root's `renovate.json`); keep it that way. Only CI tooling does.
- **infra-ansible's compose rules** ("Compose Stacks for infra-ansible"; CI
  checks them in `ci/check-compose.sh`): no top-level `name:`, no
  `container_name`, no `build:`, images pinned as `tag@sha256:digest`, a
  health check on every long-running service (or the image's own, listed in
  the script), `restart: unless-stopped`, a stop well within 120 s, no
  anonymous volumes, state only in named volumes, secrets as files.

## Changing things

- A new stack: README.md, "Adding a stack".
- A new behaviour: a check in `ci/smoke-test.sh` that would fail without it.
- Image versions: Renovate keeps them current. Bump by hand only with tag and
  digest together.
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

End to end, with Docker (deploys each stack as infra-ansible does, and
removes everything afterwards):

```bash
ci/smoke-test.sh
```

CI runs the last two in `.github/workflows/stacks-panda.yml`, called by the
root's `ci.yml` when this directory changes; its one required check is
`CI passed`.
