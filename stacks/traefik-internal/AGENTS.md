# AGENTS.md

Guidance for coding agents working in this directory of the repository. `CLAUDE.md` is a link
to this file. [README.md](README.md) explains what the stack does; read it
and [docs/deploying.md](docs/deploying.md) before changing anything.

## What this is

The internal Traefik ingress for the two hosts at home, Nexus and Panda: one
compose stack, deployed by infra-ansible's stacks role
([the repository root](../..),
`roles/stacks/`) as stack `traefik` on both. Nothing in `compose.yaml` is
per host: hosts differ through `.env` (written by infra-ansible from the
inventory), the overlays `COMPOSE_FILE` lists, and files the inventory places
(`compose.override.yaml`, on Nexus also `compose.private.yaml`,
`traefik/client-ca/*.pem`, `secrets/*`).

## Rules that must not break

- **This repository is public, and Nexus's applications are private.** Never
  write the name of an application, stack or network on Nexus anywhere here:
  files, examples, tests, comments, commit messages, pull request text.
  Nexus's networks come from two files the inventory places: its public
  applications' `compose.override.yaml` (infra-ansible) and its private
  ones' `compose.private.yaml` (infra-private); use generic names
  (`myapp`, `example`) in examples. Panda's Technitium may be named.
- **No secrets, no `.env`, no per-host files** in git. `.gitignore` covers
  the placed paths; keep it that way.
- **Names applications already use are an interface.** Entry points `web`,
  `websecure`, `mtls`; the middlewares in `traefik/dynamic/`; TLS options
  `default`, `modern`, `mtls`, `mtls-<name>`; the certificate resolver
  `holderhubprod` (its name is also the key inside `acme.json`). Renaming any
  of them breaks routers on the hosts.
- **Every network has an explicit `name:`**, never derived from the stack's
  name. Never change a deployed network's key, or its settings while an
  application may be attached: Compose then tries to recreate it, fails, and
  Traefik stays down (docs/deploying.md, "Application networks").
- **Traefik runs as uid and gid 24180, reserved for it.** It owns the
  wildcard certificate's key and the Cloudflare token. The value appears in
  `user:`, the tmpfs, `volume-init`'s `chown`, the docs' inventory entries
  and the tests: change them together, or not at all.
- **infra-ansible's compose rules** ("Compose Stacks for infra-ansible"; CI
  checks most of them in `ci/check-compose.sh`): no top-level `name:`, no
  `container_name`, no `build:`, images pinned as `tag@sha256:digest`, a
  health check on every long-running service, `restart: unless-stopped`, a
  stop well within 120 s, no anonymous volumes, state only in named volumes,
  one-shot services that exit 0 and are waited for with
  `service_completed_successfully`, secrets as files.
- **Hardening stays**: read-only root filesystems, `cap_drop: [ALL]`,
  `no-new-privileges`, memory and process limits, the `local` log driver,
  the socket proxy on an internal network allowing only the read-only calls
  Traefik makes.

## Traefik specifics

- Static configuration is `TRAEFIK_*` environment variables only: no
  `command:` flags and no `traefik.yml` (Traefik reads one source). Variables
  that templates read use the `INGRESS_` prefix, apart from static
  configuration.
- Traefik silently ignores a `TRAEFIK_*` variable it does not know: no error,
  no log line, even at debug level (tested with 3.8). A misspelled setting
  does nothing, so prove each new one takes effect with a smoke test check.
- Every file in `traefik/dynamic/` is rendered as a Go template, comments
  included: never write two opening braces in a comment.
- One file that fails to parse disables the whole directory, and with it the
  middlewares the entry points require: every router fails. Templates
  (`mtls.yaml`, `dashboard.yaml`, `authentik.yaml`) therefore validate their
  input and **fail closed**: a malformed value renders nothing, never a
  weaker router.
- Only the top level of `traefik/dynamic/` is watched for changes.

## Changing things

- A new setting: `.env.example`, the relevant compose file, and the docs
  that mention its area. If it is required, use `${VAR:?message}` and add a
  `refused` line to `ci/check-compose.sh`.
- A new overlay: `.env.example`'s list, `ci/check-compose.sh` (the
  `everything` combination and a `refused` line per required variable), the
  smoke test's `COMPOSE_FILE` if Nexus uses it, and the README's host table.
- A new behaviour: a check in `ci/smoke-test.sh` that would fail without it.
- Image versions: Renovate proposes each update for review; no image update
  merges itself, only CI tooling does. Bump by hand only with tag and
  digest together, and the same Traefik image for `traefik` and
  `volume-init`.
- Docs: plain sentences that say why, not just what. Keep README,
  docs/deploying.md, docs/adding-a-service.md and docs/operations.md
  consistent with each other and with the code.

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

End to end, with Docker (deploys the stack as infra-ansible does, with every
overlay Nexus uses, and removes everything afterwards):

```bash
ci/smoke-test.sh
```

`SKIP_IPV6=1` on a kernel without IPv6, `SKIP_PULL=1` when the registry
rate-limits, `KEEP_RUNNING=1` to inspect the result.

CI runs the last two in `.github/workflows/stacks-traefik-internal.yml`, called by the
root's `ci.yml` when this directory changes; its one required check is
`CI passed`.
