# roles/stacks

Deploys a host's Docker Compose stacks: `stacks` from this repository's
`inventory/host_vars/<host>.yml`, then `private_stacks` from infra-private's.
They start in list order and stop in reverse.

Each stack runs from `/opt/stacks/<name>` as Compose project `<name>`. The
project name sets the names of named volumes (`<name>_<volume>`), so renaming
a stack gives it new, empty volumes.

## How a stack gets to the host

1. **Fetch** (`playbooks/fetch.yml`, on Pi): the stack's repository at its ref,
   into `~/.cache/infra/repos/<host>/<name>`. If a fetch fails, the last
   checkout is used.
2. **Stage** (`prepare.yml`): Pi copies the checkout without `.git`, places the
   `files` listed below and writes `.env`. Then it sends every stack of the
   host to `/opt/stacks/.next/` there with rsync, deleting what is no longer
   staged. The stacks' `host_dirs` and `secrets` are written on the host.
3. **Pull** (`pull.yml`): `docker compose pull` from the staged files, while
   the running stacks carry on.
4. **Stop** (`down.yml`, daily run only): `docker compose down`, last stack
   first. Named volumes and data under `/srv` stay.
5. **Start** (`up.yml`): the staged files replace the running ones
   (`rsync --delete`), then `docker compose up --detach --wait`, first stack
   first.
6. **Health** (`health.yml`): every container must be running and healthy (or
   have no health check), or have exited with status 0 (a one-shot container).
   On a host with `stacks_health_dns_queries` set, Pi also checks that its DNS
   server answers.

A sync (`playbooks/sync.yml`) stops nothing. It deploys a stack when its staged
files differ from the running ones, its secrets changed, or it is not running.

A stack removed from the list is taken down at the next daily run or sync,
and its files under `/opt/stacks` are deleted. Its volumes and its data under
`/srv` stay.

The stack directory is rewritten from git on every deployment, so a stack must
not keep state in it. State belongs in named volumes or under `/srv`; the
`preserve` key below is the exception.

## Keys of a stack

```yaml
stacks:
  - name: ingress            # Compose project name and directory name
    repo: https://github.com/PatrickH298/traefik-crowdsec   # https://, ssh:// or file:///
    ref: main                # branch or tag (default main)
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
        stack: ip-valet                                    # from another stack's checkout
        src: ingress/compose.override.yaml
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
```

Every run checks the list first (`validate.yml` and the `stack_errors` filter
in `filter_plugins/stacks.py`). The errors name stacks and paths, never values.
