# traefik-internal

The internal ingress for the hosts at home, **Nexus** and **Panda**:
[Traefik](https://traefik.io/traefik) terminating TLS for applications served
to the LAN, under one wildcard certificate for `holderhub.net`. It is never
port-forwarded from the internet; the internet-facing ingress on the cloud VMs
is [traefik-crowdsec](../traefik-crowdsec).

One repository, both hosts. [infra-ansible](../..)
deploys it as each host's first stack, daily at 05:00 or with
`infra-run sync <host>`. Everything that differs between the hosts comes from
their inventory: the `.env` settings, which overlays to load, and the files it
places beside the compose file. Applications are not defined here. Each runs
from its own compose project, on a network it shares with Traefik alone, and
describes its routes with labels.

```
          LAN: TCP 80, 443 (and 48000 on Nexus), IPv4 and IPv6
                     │
                     ▼
  ┌─────────────────────────────────────────┐   traefik-default: Let's Encrypt,
  │ traefik                                 │──► Cloudflare DNS API; holds the
  │  :80    redirect to HTTPS               │    published ports
  │  :443   TLS (wildcard), headers         │
  │  :48000 client certificate required     │
  └──┬─────────────┬────────────────────┬───┘
     │ one network │ per application    │ internal
     ▼             ▼                    ▼
  ┌───────┐    ┌───────┐         ┌──────────────────────────┐
  │ app A │    │ app B │  ...    │ socket-proxy             │
  └───────┘    └───────┘         │ GET containers, events   │
  (own projects; networks from   └────────────┬─────────────┘
   the host's compose.override.yaml)  /var/run/docker.sock (ro)
```

## What it does

- **One wildcard certificate**, `holderhub.net` and `*.holderhub.net`, from
  Let's Encrypt through Cloudflare DNS-01. Let's Encrypt never needs to reach
  the hosts, and host names never appear one by one in Certificate
  Transparency logs. TLS 1.2+ with forward-secret AEAD suites, post-quantum key
  exchange where clients support it, strict SNI.
- **The same behaviour on every router**, from the entry points: HTTPS,
  HSTS and the other `secure-headers`, and request headers clients could lie
  with (`X-Forwarded-*`, `X-Client-IP`, client-certificate headers, aliasing
  header names...) removed. Port 80 redirects to HTTPS, unless an application
  puts a router there on purpose.
- **Middlewares applications opt into**: the LAN allowlists, authentik forward
  auth, rate limiting, TLS 1.3 only, a client certificate.
- **Client certificates (mTLS)**: on Nexus, the `mtls` entry point on port
  48000 accepts only clients with a certificate from the holderhub CA; any
  route on 443 can require a certificate from a CA of its own.
- **One network per application**, shared with Traefik alone, so applications
  cannot reach each other through the ingress. Traefik's own default route,
  and so its published ports and the client addresses allowlists see, stays on
  its own network whatever a host adds.
- **Least privilege**: read-only root filesystems, no capabilities,
  `no-new-privileges`, Traefik as uid 24180, its own alone; Docker API access through a
  socket proxy allowing only the read-only calls Traefik makes, on an internal
  network.
- **Built for infra-ansible**: no state in the stack directory, images pulled
  before the stop, a health check on every service, stops in seconds, no
  anonymous volumes, the secret as a file. CI checks every rule of the
  "Compose Stacks" checklist and deploys the stack the way Ansible does.

## The two hosts

| | Panda | Nexus |
| --- | --- | --- |
| Overlays | none | `mtls-entrypoint`, `dashboard`, `bind-volumes` |
| Ports | 80, 443 | 80, 443, 48000 (mTLS) |
| Certificate state | Named volume `traefik_acme`, backed up with Docker's volumes | The stack's ZFS dataset, `docker-volumes/traefik/acme` |
| Application networks | `compose.override.yaml` from infra-ansible | `compose.override.yaml` from infra-ansible (public applications), `compose.private.yaml` from **infra-private** (private ones) |
| Dashboard | — | `traefik.holderhub.net`, LAN allowlist, then authentik |

The inventory entries, the files each host needs and the move from the
hand-built stacks: [docs/deploying.md](docs/deploying.md).

**Nexus's private applications stay private.** Their networks are in
`compose.private.yaml`, which lives in infra-private, never here; Nexus's
public applications (nexus-pub) have theirs in infra-ansible. Nothing in this
repository names an application on Nexus: keep it that way in examples, tests
and commit messages.

## Documentation

| | |
| --- | --- |
| [docs/deploying.md](docs/deploying.md) | infra-ansible inventory entries for both hosts, the files and secrets they place, prerequisites, the move from the hand-built stacks |
| [docs/adding-a-service.md](docs/adding-a-service.md) | The contract for applications: a network, labels, trusted addresses, the middlewares on offer |
| [docs/operations.md](docs/operations.md) | Verifying, logs, certificates, client certificates, host-specific configuration, failure modes, troubleshooting |
| [AGENTS.md](AGENTS.md) | Rules for coding agents working here (`CLAUDE.md` links to it) |
| [SECURITY.md](SECURITY.md) | Reporting vulnerabilities |

## Layout

| Path | Purpose |
| --- | --- |
| `compose.yaml` | The stack. Traefik's static configuration is its `TRAEFIK_*` environment |
| `.env.example` | Every per-host setting. infra-ansible writes `.env` |
| `overlays/` | Optional parts, chosen per host with `COMPOSE_FILE` |
| `compose.override.example.yaml` | Template for a host's application networks |
| `traefik/dynamic/` | TLS options, middlewares, allowlists, and templates for the mTLS options, the dashboard router and authentik. Bind-mounted read-only, reloaded on change |
| `traefik/client-ca/` | CA certificates for mTLS, placed per host (git-ignored) |
| `secrets/` | The Cloudflare token, a link placed per host (git-ignored) |
| `examples/whoami/` | The smallest application behind the ingress |
| `ci/` | Static checks, the end-to-end smoke test, pinned lint tools |

The repository is the deployed state: configuration is bind-mounted from the
stack directory, never copied into volumes, so a host runs exactly what `main`
(or the inventory's ref) holds.

## Names kept from the hand-built stacks

Nexus's applications refer to these in their labels, so they are unchanged
and no application needs editing:

| Kind | Names |
| --- | --- |
| Entry points | `web`, `websecure` (the default), `mtls` |
| Certificate resolver | `holderhubprod` (an existing `acme.json` carries over: no new certificate) |
| Middlewares | `secure-headers`, `personalallowlist`, `haallowlist`, `authentik`, `rate-limit`, `public-chain`, `client-cert-info`, `https-redirect`, `strip-client-cert-headers` (all `@file`) |
| TLS options | `default`, `modern`, `mtls` |

## Changes from the hand-built stacks

| Before | Now | Why |
| --- | --- | --- |
| Two compose files, edited by hand on each host | One repository, deployed by infra-ansible; per-host settings in the inventory | One source of truth; every change is a reviewed commit. |
| `traefik:latest` | Tag and digest, updated by Renovate | Reproducible, reviewable updates. |
| Cloudflare token in the compose file's environment | A file written from the vault, mounted as a Docker secret | Never in a repository, `docker inspect` or a process environment. |
| Dynamic configuration copied into volumes | Bind-mounted read-only from the repository | The repository is what runs. |
| `container_name`, project named after the directory | `<stack>-<service>-1`, the project named by the inventory | infra-ansible's rules. |
| Networks named `<project>_<key>` (`traefik_traefik-<app>`) | Every network named explicitly, the same as its key (`traefik-<app>`), in `compose.yaml` and each host's `compose.override.yaml` | No name depends on what the stack is called. Applications switch to the new names at the move ([deploying.md](docs/deploying.md#moving-from-the-hand-built-stacks)). |
| Traefik as uid 7988 with the volumes chowned by hand | uid 24180, its own; a one-shot `volume-init` sets ownership | No host preparation. |
| Socket proxy on a network with a route out, allowing log reads | Internal network, read-only calls Traefik uses only | Least privilege. |
| Redirect through a catch-all router | The entry point's redirect, at the lowest priority | Same behaviour, no router to maintain. |
| `curvePreferences` X25519 and P-256 | Go's default | The explicit list dropped post-quantum key exchange. |
| — | Client-address and client-certificate headers stripped on every entry point; encoded NUL and backslash refused; `core.strictTLSOptions` on both hosts | Hardening that only Nexus had, or neither. |
| A plugins volume on Nexus | None | No plugin is configured. |

## CI

Every pull request runs:

- **Lint**: yamllint, shellcheck, actionlint, zizmor.
- **Compose config** ([`ci/check-compose.sh`](ci/check-compose.sh)): every
  combination of overlays is valid; missing required settings are errors; the
  merged configuration keeps infra-ansible's rules and this stack's hardening.
- **Smoke test** ([`ci/smoke-test.sh`](ci/smoke-test.sh)): deploys the stack
  as infra-ansible does, with every overlay Nexus uses, and checks 94
  behaviours end to end. These cover redirects, TLS, headers, allowlists,
  forward auth, the dashboard, both kinds of mTLS, the socket proxy, the
  hardening, the bind volume, a daily run's stop and start, and failing closed
  on a malformed setting.

CI runs these in [`stacks-traefik-internal.yml`](../../.github/workflows/stacks-traefik-internal.yml),
called by the repository's [`ci.yml`](../../.github/workflows/ci.yml) when
this directory changes; its one required check is `CI passed`.
