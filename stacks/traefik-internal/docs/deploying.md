# Deploying on Panda and Nexus

infra-ansible deploys this repository on both hosts as stack `traefik`:
Compose project `traefik`, in `/opt/stacks/traefik`, first in each host's
list, so it starts first and stops last ([roles/stacks/README.md](../../../roles/stacks/README.md)
there explains every key). This page has each host's entry, what the entries
need in infra-ansible and infra-private, and the move from the hand-built
stacks.

## Panda

In infra-ansible, `inventory/host_vars/panda.yml`, first under `stacks`:

```yaml
stacks:
  - name: traefik
    repo: ..
    ref: main
    wait_timeout: 300
    # traefik-internal's .env.example explains every setting.
    env: |
      COMPOSE_FILE=compose.yaml:compose.override.yaml
      ACME_DNS_DOMAIN=holderhub.net
    files:
      # The networks Traefik shares with Panda's applications.
      - path: compose.override.yaml
        src: files/panda/traefik/compose.override.yaml
      - path: secrets/cf_dns_api_token
        link: /srv/secrets/traefik/cf_dns_api_token
    host_dirs:
      - path: /srv/secrets
        mode: "0700"
      - path: /srv/secrets/traefik
        mode: "0700"
    secrets:
      # Cloudflare token for Panda only: Zone / Zone / Read and
      # Zone / DNS / Edit on holderhub.net (secrets/README.md here).
      - path: /srv/secrets/traefik/cf_dns_api_token
        owner: 24180
        group: 24180
        content: "{{ vault_cloudflare_dns_token }}"
  # Panda's applications follow.
```

The ACME volume is the named volume `traefik_acme`, under
`/var/lib/docker/volumes`, which Panda's Borg backup covers.

## Nexus

Nexus's private stacks are in infra-private, but this one is public, so its
entry goes in infra-ansible, `inventory/host_vars/docker-gpu.yml` (Nexus's
Docker VM), first under `stacks`. `stacks` run before `private_stacks`, so Traefik creates the
networks before any application needs them. Its networks come from two files:
Nexus's public applications' (nexus-pub) in infra-ansible, and its private
applications' in infra-private, so no public repository names a private one.

```yaml
stacks:
  - name: traefik
    repo: ..
    ref: main
    wait_timeout: 300
    # traefik-internal's .env.example explains every setting.
    env: |
      COMPOSE_FILE=compose.yaml:overlays/mtls-entrypoint.yaml:overlays/dashboard.yaml:overlays/bind-volumes.yaml:compose.override.yaml:compose.private.yaml
      ACME_DNS_DOMAIN=holderhub.net
      # The stack's own dataset (bind-volumes overlay).
      VOLUME_DIR=/mnt/nvmepool/encrypted-parent/docker-volumes/traefik
      # Port 48000 accepts only certificates from the holderhub CA.
      MTLS_ENTRYPOINT_CA=holderhub
      DASHBOARD_HOST=traefik.holderhub.net
      DASHBOARD_MIDDLEWARES=personalallowlist@file,authentik@file
      AUTHENTIK_OUTPOST_URL=http://authentik-proxy-outpost:9000
    files:
      # The networks Traefik shares with each application, in two files:
      # nexus-pub's applications here, the private stacks' in infra-private.
      - path: compose.override.yaml
        src: files/nexus/traefik/compose.override.yaml
      - path: compose.private.yaml
        private_src: files/nexus/traefik/compose.private.yaml
      # The holderhub client CA: root and intermediate certificates, public.
      - path: traefik/client-ca/holderhub.pem
        src: files/nexus/holderhub-client-ca.pem
      - path: secrets/cf_dns_api_token
        link: /srv/secrets/traefik/cf_dns_api_token
    datasets:
      - name: nvmepool/encrypted-parent/docker-volumes/traefik
        dirs:
          # The ACME volume's directory, owned as volume-init leaves it
          # (overlays/bind-volumes.yaml says why).
          - path: acme
            owner: "24180"
            group: "24180"
            mode: "0700"
    host_dirs:
      - path: /srv/secrets
        mode: "0700"
      - path: /srv/secrets/traefik
        mode: "0700"
    secrets:
      # Cloudflare token for Nexus only: Zone / Zone / Read and
      # Zone / DNS / Edit on holderhub.net (secrets/README.md here).
      - path: /srv/secrets/traefik/cf_dns_api_token
        owner: 24180
        group: 24180
        content: "{{ vault_cloudflare_dns_token }}"
```

### Nexus prerequisites

**The dataset.** `nvmepool/encrypted-parent/docker-volumes/traefik`, listed
under the entry's `datasets`: the hand-built stack already uses it, and
Ansible creates it only if it is missing.

**Docker's automatic address pools.** The networks in Nexus's
`compose.override.yaml` with a fixed subnet (where an application trusts
Traefik's address) use subnets inside Docker's default pools (`172.17.0.0/16`
to `172.31.0.0/16`). Docker gives the first automatic network the next free
`/16`, so if any automatic network is created first, for example Traefik's
own, a fixed subnet inside that `/16` fails with *Pool overlaps with other
one on this address space*. Compose creates a stack's networks in no fixed
order, and every daily run removes and recreates them: tested with Docker's
defaults, Nexus's configuration failed this way on every attempt, and with
the setting below it came up every time. Keep automatic networks out of
those ranges in infra-ansible's `inventory/host_vars/docker-gpu.yml`:

```yaml
# Automatic Docker networks from 172.20.0.0/14 only, in /24s: the fixed
# subnets in Traefik's compose.override.yaml lie outside it.
docker_daemon_extra:
  default-address-pools:
    - base: 172.20.0.0/14
      size: 24
```

Choose a base that overlaps no fixed subnet and nothing on the LAN. The
docker role writes the whole `/etc/docker/daemon.json`. Before the first
real run, `infra-run daily --check nexus` shows its diff: carry over anything
Nexus's current file sets that still matters (`data-root`, existing pools).

## Shared by both hosts

### Traefik's uid

Traefik runs as uid and gid **24180**, reserved for it: it owns the wildcard
certificate's private key and the Cloudflare token, so no other container,
stack or host account may use 24180 (record it wherever you allocate service
uids). Before the first deployment, check that neither exists on the host;
both commands must print nothing:

```bash
getent passwd 24180
```

```bash
getent group 24180
```

### infra-ansible

| Path | Contents |
| --- | --- |
| `files/panda/traefik/compose.override.yaml` | Panda's application networks |
| `files/nexus/traefik/compose.override.yaml` | The networks of Nexus's public applications (nexus-pub) |
| `files/nexus/holderhub-client-ca.pem` | The holderhub root and intermediate CA certificates, concatenated: `cat holderhub-root.crt holderhub-intermediate.crt` (both from the hand-built stack's `certs` directory on Nexus) |

### infra-private

| Path | Contents |
| --- | --- |
| `files/nexus/traefik/compose.private.yaml` | The networks of Nexus's private applications. Private: it names them. With none behind Traefik, `networks: {}` |
| `inventory/host_vars/panda/vault.yml`, `inventory/host_vars/docker-gpu/vault.yml` | `vault_cloudflare_dns_token`, each host's own (add it to the vault table in infra-private's README) |

Make one Cloudflare token per host ([secrets/README.md](../secrets/README.md)),
limited to the home connection's public addresses, and revoke the token the
hand-built stacks had in their compose files.

## Application networks

Each host's `compose.override.yaml` follows
[`compose.override.example.yaml`](../compose.override.example.yaml): for each
application, a network Traefik shares with it alone, and Traefik's address on
it when the application must trust that address. Every network has an
explicit `name:`, the same as its key (`traefik-myapp`), so no name depends on
what the inventory calls the stack. The stack's own networks are named the
same way (`traefik-default`, `traefik-socket-proxy`).

An application refers to its network's name twice, and both must match:

```yaml
services:
  web:
    networks: [default, traefik-myapp]
    labels:
      traefik.docker.network: traefik-myapp
networks:
  traefik-myapp:
    external: true
    name: traefik-myapp
```

With a `traefik.docker.network` naming a network the container is not on,
Traefik picks one of the container's networks itself: right by luck on a
container with one network, a 502 or 504 on one with several.

Traefik's stack creates these networks. A daily run stops the host's
applications before Traefik and starts them after, so the networks are
removed and recreated every morning, and a changed setting (`internal: true`,
a subnet) applies then. **While an application is attached, any change to its
network's definition makes Compose try to recreate the network, which fails
and leaves Traefik down.** Until every application on the host is in the
inventory, change a network's settings only with its application stopped.
Never change a network's key once deployed: Compose labels the network with
it and refuses to reuse the network under another key.

## Moving from the hand-built stacks

The hand-built stacks named no networks, so Docker called them
`<project>_<key>`, the project being the stack's directory: on Nexus,
`traefik_traefik-<app>`. The new names replace them, so every application
changes its external network's name and its `traefik.docker.network` label
(above). An application is unreachable through Traefik from the moment the
new stack runs until it restarts with the new names.

Networks with a fixed subnet (an `ipam` block in the override) are the
exception: the new network takes the same subnet, so the old one must be gone
first, or the new stack fails with *Pool overlaps with other one on this
address space*. Their applications stop before the deployment.

Per host, in a quiet moment; Panda first, then Nexus. The whole move was
rehearsed with Nexus's hand-built stack, its new override, and applications
using the labels Nexus's applications use, one on a fixed-subnet network.

1. **Prepare**: merge the inventory entry and the infra-ansible files, add the
   override and the vault entry to infra-private, and (Nexus) the address
   pools above. Make each application's change (network name and label)
   ready, but do not apply it yet. The old networks (if a hand-built
   stack's directory was not `traefik`, use its name here and below):

   ```bash
   docker network ls --filter label=com.docker.compose.project=traefik --format '{{.Name}}'
   ```

2. **Nexus: carry the certificates over.** Create the new volume directory
   and copy the ACME file into it. The resolver is still called
   `holderhubprod`, so Traefik reuses the account and the certificate, and
   volume-init gives the file to its uid with mode 0600:

   ```bash
   sudo install -d -o 24180 -g 24180 -m 0700 /mnt/nvmepool/encrypted-parent/docker-volumes/traefik/acme
   ```

   ```bash
   sudo cp /mnt/nvmepool/encrypted-parent/docker-volumes/traefik/certs/prod_holderhub_acme.json /mnt/nvmepool/encrypted-parent/docker-volumes/traefik/acme/acme.json
   ```

   On Panda this is optional: its new volume starts empty and Traefik
   requests the wildcard again (Let's Encrypt allows 5 identical certificates
   a week).
3. **Stop the hand-built stack**, in its directory:

   ```bash
   sudo docker compose down
   ```

4. **Free the fixed subnets** (Nexus): stop each application on a network
   with a fixed subnet (`sudo docker compose down` in its directory), then
   remove its old network:

   ```bash
   sudo docker network rm traefik_traefik-<app>
   ```

   Docker refuses while a container is still attached, and names it. Panda
   has no fixed subnet: Technitium, Panda's DNS, keeps running through the
   deployment, so Pi can still resolve GitHub when it fetches the
   repositories.
5. **Deploy**, from Pi:

   ```bash
   infra-run sync <host>
   ```

6. **Switch each application** to its new network: apply its change, then
   `sudo docker compose up -d` in its directory. Compose recreates the
   container on the new network.
7. **Remove the old networks** once no application uses them:

   ```bash
   docker network ls --format '{{.Name}}' | grep '^traefik_traefik-' | xargs -r sudo docker network rm
   ```

   Docker refuses for any network a container still uses, and names it: an
   application not switched yet.
8. **Verify** ([operations.md](operations.md#verifying)), and open a few
   applications, the dashboard, and an mTLS client on port 48000.
9. **Clean up** once it works: on Nexus, the dataset's old `certs`, `config`
   and `plugins` directories, after keeping the two CA certificates in
   infra-ansible; on Panda, the old directory and its volumes
   (`docker volume ls`).

**Going back**: take the entry out of the host's inventory (so no run
redeploys it), revert the applications' changes, then
`sudo docker compose up -d --remove-orphans` in the hand-built stack's
directory, which recreates its networks under the old names (with the same
project name, it also replaces the new stack's containers), and
`sudo docker compose up -d` for each application.

## Afterwards

- **Updates**: Renovate proposes each image update as a pull request, and
  none merges itself: review it, then merge. Only CI tooling merges itself.
  A merged change reaches both hosts at the next daily run, or at once with
  `infra-run sync <host>`.
- **A setting**: change the host's `env` in the inventory and sync. A changed
  `.env` changes Traefik's container configuration, so the sync recreates it.
- **A dynamic configuration file** (`traefik/dynamic/*.yaml`): Traefik
  reloads it as soon as the sync puts it in place, without a restart.
- **A new application**: [adding-a-service.md](adding-a-service.md).
