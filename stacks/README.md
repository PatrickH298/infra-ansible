# stacks

The compose stacks infra-ansible deploys, one directory per group. Each
group has its own README (what its stacks do, how they run), its CI scripts
in `ci/`, and its workflow, `.github/workflows/stacks-<group>.yml`, which the
root's `ci.yml` calls when the group changes (`ci/changes.sh`). The inventory
names each stack's directory with `src` (roles/stacks/README.md), so a stack
deploys from the same commit as the inventory that lists it.

| Group | Stacks | Host | Was |
| --- | --- | --- | --- |
| [`authentik`](authentik/README.md) | authentik | authentik | PatrickH298/authentik-server |
| [`ip-valet`](ip-valet/README.md) | ip-valet | bytebandit | PatrickH298/ipvalet-personal-deployment |
| [`panda`](panda/README.md) | technitium, wol-relay | panda | PatrickH298/panda-pub |
| [`traefik-crowdsec`](traefik-crowdsec/README.md) | ingress | authentik, bytebandit | PatrickH298/traefik-crowdsec |
| [`traefik-internal`](traefik-internal/README.md) | traefik | panda | PatrickH298/traefik-internal |

Each came in as a snapshot of its repository's `main` on 2026-12-21; the old
repositories are archived and keep their history. A `nexus` group held
Nexus's public stacks until NixOS took Nexus over in December 2026: Nexus's
own repository has them now, and so does this repository's history.

A new group: a directory here, its workflow, its name in `ci/changes.sh`
(and in `ci.yml`'s `changes` outputs, its job, and the `passed` job's
`needs`). The unit tests check that every directory has its workflow.
