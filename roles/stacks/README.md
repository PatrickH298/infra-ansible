# roles/stacks

Deploys a host's Docker Compose stacks: `stacks` from this repository's
`inventory/host_vars/<host>.yml`, then `private_stacks` from infra-private's.
They start in list order and stop in reverse.

Each stack runs from `/opt/stacks/<name>` as Compose project `<name>`. The
project name sets the names of named volumes (`<name>_<volume>`), so renaming
a stack gives it new, empty volumes.

## How a stack gets to the host

1. **Fetch** (`fetch.yml`, run by `playbooks/fetch.yml` on Pi): each
   repository at its ref, once however many stacks or hosts use it, into
   `~/.cache/infra/repos/stacks/<repository>@<ref>-<hash>`. If a fetch fails,
   the last checkout is used. A stack with `src` or `private_src` needs no
   fetch: it is in infra-ansible's or infra-private's checkout, which
   infra-run has just updated.
2. **Stage** (`prepare.yml`): first, the host's filesystems listed under
   `mounts` must be mounted ([below](#other-filesystems)). Pi then copies the
   stack's directory (`src` in infra-ansible, `private_src` in infra-private,
   or `path` in its repository's checkout, default the whole repository)
   without `.git`, places the `files` listed below and writes `.env`. Then it
   sends every stack of the
   host to `/opt/stacks/.next/` there with rsync, deleting what is no longer
   staged. On the host, the stacks' datasets are checked and the missing ones
   created (`datasets.yml`, below), then `host_dirs` and `secrets` are written.
3. **Pull** (`pull.yml`): `docker compose pull` from the staged files, while
   the running stacks carry on.
4. **Stop** (`down.yml`, daily run only): `docker compose down`, last stack
   first. Named volumes and data under `/srv` stay.
5. **Start** (`up.yml`): the staged files replace the running ones
   (`rsync --delete`), then `docker compose up --detach --wait`, first stack
   first. A stack whose `mounts` are not all mounted is left down.
6. **Health** (`health.yml`): every container must be running and healthy (or
   have no health check), or have exited with status 0 (a one-shot container).
   On a host with `stacks_health_dns_queries` set, Pi also checks that its DNS
   server answers.

A sync (`playbooks/sync.yml`) stops no stack as a whole. It deploys a stack
when its staged files differ from the running ones, its secrets changed, or it
is not running. Compose recreates only containers whose configuration changed,
and a changed secret changes none: a container kept running would go on
reading the old secret. So a stack whose secrets changed gets new containers
(`up --force-recreate`). Only that stack, by name: not the other stacks the
sync deploys, nor the other stacks of its repository (`stacks_recreate`, set
in `changes.yml`).

`infra-run stacks-restart <host> [--stack <name>]` (`playbooks/stacks-restart.yml`)
does the same by hand, from the files already deployed, and runs the health
check.

A stack removed from the list is taken down at the next daily run or sync,
and its files under `/opt/stacks` are deleted. Its volumes and its data under
`/srv` stay.

The stack directory is rewritten from git on every deployment, so a stack must
not keep state in it. State belongs in named volumes or under `/srv`; the
`preserve` key below is the exception.

## Keys of a stack

Where the stack's compose file comes from: exactly one of `src`,
`private_src` or `repo`. `src` and `private_src` deploy the stack from the
same commit as the inventory that lists it, so a stack and its inventory
entry change in one pull request; they take no `ref` or `path`.

```yaml
stacks:
  - name: immich             # Compose project name and directory name
    # The stack's directory in infra-ansible, relative to its root.
    src: stacks/immich
    # Or in infra-private (for private_stacks):
    # private_src: stacks/immich
    # Or another repository, fetched at a ref:
    # repo: https://github.com/PatrickH298/traefik-crowdsec   # https://, ssh:// or file:///
    # ref: main              # branch or tag (default main)
    # path: immich           # its directory there (default: the root)
    wait_timeout: 600        # seconds `up --wait` may take (default 600)

    # .env in the stack directory. DOCKER_GID (this host's docker group) is
    # added in front. Never secrets: this repository is public.
    env: |
      COMPOSE_FILE=compose.yaml:overlays/acme-dns-cloudflare.yaml

    # Files placed into the stack directory, each with exactly one source.
    files:
      - path: traefik/client-ca/ipvalet.pem
        src: files/bytebandit/ipvalet-client-ca.pem        # in infra-ansible
      - path: config/app.conf
        private_src: files/nexus/app.conf                  # in infra-private
      - path: compose.override.yaml
        stack: ip-valet                                    # from another stack's directory
        src: ingress/compose.override.yaml                 # (relative to its directory)
      - path: secrets/cf_dns_api_token
        link: /srv/secrets/ingress/cf_dns_api_token        # a symlink to a host file

    # Directories on the host, created in this order (default owner root,
    # mode 0700).
    host_dirs:
      - path: /srv/secrets/ingress
        owner: 65532
        group: 65532
        mode: "0700"

    # Files on the host written from the vault (default owner root, mode
    # 0400). Written with no_log: never shown in output.
    secrets:
      - path: /srv/secrets/ingress/cf_dns_api_token
        owner: 65532
        group: 65532
        mode: "0400"
        content: "{{ vault_cloudflare_dns_token }}"

    # Paths in the stack directory a deployment never deletes (state a stack
    # keeps beside its compose file). Prefer named volumes or /srv.
    preserve: []

    # Filesystems this stack needs that are not ZFS datasets (docker-gpu's
    # scratch disk): their mountpoints. A run stops before anything is changed or
    # stopped if one is not mounted, and a start leaves this stack down.
    # host_dirs inside them are created only once they are mounted.
    mounts:
      - /mnt/scratch

    # Hosts with ZFS datasets (docker-gpu's, on Nexus). This stack's own
    # datasets: created if missing, with
    # these properties, and never changed after. One that exists already,
    # made by hand, is used as it is. dirs are created inside it if missing
    # (default root, 0755) and never changed after.
    datasets:
      - name: nvmepool/encrypted-parent/docker-volumes/immich
        properties:
          recordsize: 16K
        dirs:
          - postgress
          - path: cache
            owner: "1000"
            mode: "0750"
    # Datasets several stacks use: always created by hand. Each must exist and
    # be mounted, or the run stops before anything is stopped. dirs as above.
    shared_datasets:
      - name: hddpool/encrypted-parent/group-replicated
        dirs:
          - immich
```

### Datasets

Ansible never destroys a dataset, and never changes one that exists: not its
properties, not its directories. A stack removed from the list leaves its
datasets as they are.

- **A stack's own dataset** (`datasets`) is created with `zfs create`, without
  `-p`, so its parent must exist. It is not created when its parent's
  mountpoint is `none` or `legacy`, or when files are already where it would
  be mounted (they would be hidden).
- **A shared dataset** (`shared_datasets`) is created by hand. A run stops if
  one is missing or not mounted. A dataset that two stacks list under
  `datasets` is refused: it belongs under `shared_datasets`.
- **Taking over existing datasets:** list each stack's own datasets as they
  are named today. `infra-run daily --check docker-gpu` then lists the
  datasets it would create. On a host whose datasets all exist, that list is empty.
  Anything in it is a new dataset or a misspelt name.

### Other filesystems

`mounts` lists the mountpoints of filesystems a stack needs that are not ZFS
datasets, such as docker-gpu's scratch disk at `/mnt/scratch`. When a filesystem is
not mounted, its mountpoint is an empty directory on the root filesystem. A
stack would write there, `host_dirs` would be created there, the root disk
would fill, and nothing would fail. So:

- **The stage step** (daily run and sync) checks them before it changes
  anything on the host. If one is not mounted, the run stops and every stack
  keeps running as it is.
- **The start step** (daily run, sync, stacks up, stacks restart) checks them
  again: a stack that needs one that is not mounted is not started. The other
  stacks start, then the step fails and names it.

Each entry is the mountpoint itself (`/mnt/scratch`), not a directory inside
it. Ansible never mounts or formats these filesystems: the host's
`/etc/fstab` does. `stacks_host_mounts` (`defaults/main.yml`) adds mountpoints
every stack on the host needs, such as a VM's shares.

### Datasets on another host

On a VM whose datasets are its host's (`storage_host` in its inventory:
docker-gpu's is Nexus), zfs runs on that host: the list, the checks and
`zfs create`. The VM sees the datasets through shares mounted at the same
paths, so `dirs` are made in the VM. Before that, the VM checks that it sees
each dataset as a mount of its own (`findmnt --target <path>/.`). If it does
not, the run stops before anything is stopped: a stack would write into the
directory beneath the dataset.

In the compose file, bind directories there with the long syntax and
`create_host_path: false`. Docker starts containers by itself after a reboot,
without Ansible: if the filesystem is not mounted, the directory is missing,
and the container does not start.

Every run checks the list first (`validate.yml` and the `stack_errors` filter
in `filter_plugins/stacks.py`). The errors name stacks and paths, never values.
