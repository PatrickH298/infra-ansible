# stacks

The compose stacks infra-ansible deploys, one directory per group. Each
group has its own README (what its stacks do, how they run), its CI scripts
in `ci/`, and its workflow, `.github/workflows/stacks-<group>.yml`, which the
root's `ci.yml` calls when the group changes (`ci/changes.sh`). The inventory
names each stack's directory with `src` (roles/stacks/README.md), so a stack
deploys from the same commit as the inventory that lists it.

| Group | Stacks | Host | Was |
| --- | --- | --- | --- |
| [`authentik`](authentik/README.md) | authentik | none: Authentik runs cloud-infra's copy | PatrickH298/authentik-server |
| [`ip-valet`](ip-valet/README.md) | ip-valet | none: Bytebandit runs cloud-infra's copy | PatrickH298/ipvalet-personal-deployment |
| [`traefik-crowdsec`](traefik-crowdsec/README.md) | ingress | none: both VMs run cloud-infra's copy | PatrickH298/traefik-crowdsec |

Each came in as a snapshot of its repository's `main` on 2026-12-21; the old
repositories are archived and keep their history. Three groups are gone
since, as NixOS took the hosts at home over in December 2026: `nexus`
(Nexus's public stacks), `panda` (wol-relay) and `traefik-internal` (the
internal Traefik, which Panda and Nexus ran). Nexus's and Panda's own
repositories have them now, and so does this repository's history.

A new group: a directory here, its workflow, its name in `ci/changes.sh`
(and in `ci.yml`'s `changes` outputs, its job, and the `passed` job's
`needs`). The unit tests check that every directory has its workflow.
