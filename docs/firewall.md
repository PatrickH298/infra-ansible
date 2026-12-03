I want to create a forlder in the zfs dataset nvmepool/encyrpted-parent/docker-volumes/tmanage/config and I want tmanage to bind that folder in somewhere. I want to place a config.toml in that directory # Firewall rules

The connections the network must allow for these hosts, whatever firewall
enforces them. Keep this file current: a change here that adds, moves or
removes a connection updates it in the same commit (AGENTS.md).

Every rule is for new connections in one direction; replies are the usual
established traffic. Inside the LAN everything is IPv4: the hosts' IPv6
addresses are not static and are not used between them.

## Hosts

| Host | Address | Notes |
| --- | --- | --- |
| Pi | 10.10.40.45 | Runs Ansible; nothing connects to it but people |
| Panda | 10.10.10.2 | Technitium DNS for Nexus and Pi; on several VLANs, this is the address Ansible and DNS use |
| Nexus | 10.10.10.10 | Forgejo, at `forgejo.holderhub.net`, and nexus-pub's stacks; `nexus.holderhub.net` is the home connection's public address (cloudflareddns) |
| Authentik | 18.217.128.50 | Lightsail VM; its firewall is Terraform in cloud-infra |
| Bytebandit | 3.150.102.119 | Lightsail VM; same |
| Runner | 135.148.138.62, 2604:2dc0:101:200::1ade | OVH VPS for Forgejo's CI jobs, outside the LAN; `runner.holderhub.net` |

## Rules

| From | To | Protocol and port | Why |
| --- | --- | --- | --- |
| Pi | Panda, Nexus | TCP 22 | Ansible over SSH, every run |
| Pi | Authentik, Bytebandit | TCP 22 | Ansible over SSH, every run |
| Pi | Runner (135.148.138.62) | TCP 22 | Ansible over SSH, every run, across the internet |
| Runner | Internet | TCP 80 and 443 | Package updates (Debian, Docker), container images (the runner's from data.forgejo.org, its image cleanup's from Docker Hub, the jobs' from ghcr.io), the healthchecks.io heartbeat; and what CI jobs fetch (actions, GitHub, PyPI, Ansible Galaxy, base images) |
| Pi | Panda | UDP and TCP 53 | Pi's DNS (it finds Forgejo there), and Panda's health check |
| Nexus | Panda | UDP and TCP 53 | Nexus's DNS. Same subnet (10.10.10.0/24): only if the firewall filters inside it |
| Pi | Nexus | TCP 443 | Forgejo, through Traefik: infra-private, before every run |
| Pi | Internet | TCP 443 | GitHub (this repository, ssh-pubkeys, stack repositories), PyPI and Ansible Galaxy (Ansible itself), Pushover, healthchecks.io |
| Pi, Panda, Nexus | Internet | TCP 23 | Borg, to each host's Storage Box sub-account |
| Pi, Panda, Nexus | Internet | TCP 80 and 443 | Package updates (Debian, Docker, Raspberry Pi OS), container images, the healthchecks.io heartbeat; on Panda and Nexus, also Traefik's certificate (Let's Encrypt, and Cloudflare's API for DNS-01); on Nexus, the services its stacks use (below) |
| Panda | Its usual resolver | UDP and TCP 53 | Panda resolves through the router, not itself |
| Panda | Internet, any address | UDP and TCP 53 | Technitium resolves recursively: it asks the root and authoritative servers itself. Traefik also checks its DNS-01 records at 1.1.1.1 and 1.0.0.1 |
| Nexus | 1.1.1.1, 1.0.0.1 | UDP and TCP 53 | Traefik checks its DNS-01 records at Cloudflare's resolvers, not through Panda |

## Panda's services

What Panda's stacks serve (traefik-internal and panda-pub, in Panda's
inventory).

| From | To | Protocol and port | Why |
| --- | --- | --- | --- |
| Every device that uses Technitium | Panda | UDP and TCP 53 | DNS. Nexus and Pi are above; this is any other device or VLAN pointed at Technitium. Docker publishes the port on every address Panda has |
| Your workstations | Panda | TCP 443, and 80 (redirected to 443) | Technitium's console, `technitium.holderhub.net`, through Traefik |
| wol-relay's requesters | Panda | TCP 8098 | Wake-on-LAN requests. Only the requesters in its config: the relay listens on every address Panda has |
| Panda | Each target's VLAN, its broadcast address | UDP 9 (or the target's `port`) | The magic packet, from Panda's own address on that VLAN. Inside one VLAN: only if the firewall filters inside it |

## Nexus's services

What Nexus's public stacks serve and use (traefik-internal and nexus-pub, in
Nexus's inventory). The private stacks' connections are in infra-private.

| From | To | Protocol and port | Why |
| --- | --- | --- | --- |
| Internet, only the addresses in the router's `ipvalet-ipv4` and `ipvalet-ipv6` lists | Nexus | TCP 443, and 80 (redirected to 443) | Traefik, forwarded by the router. ip-valet's UniFi worker keeps the lists: the addresses authentik's users sign in from. Each application also has its own allowlist |
| Runner, both its addresses (135.148.138.62, 2604:2dc0:101:200::1ade) | Nexus | TCP 443 | Forgejo, through Traefik, forwarded by the router: the runner asks it for CI jobs, the jobs clone from it, and they push the images they build to its registry. `forgejo.holderhub.net` resolves publicly to the home connection, over IPv4 and IPv6. Forgejo has no address allowlist in Traefik: this rule is what limits the runner's way in. Forgejo never connects to the runner |
| Internet | Nexus | TCP 48000 | Traefik's mtls entry point, forwarded by the router: it accepts only clients with a holderhub certificate, refused in the TLS handshake |
| Internet | Nexus | TCP 25565 | Minecraft, forwarded by the router |
| Internet, and your devices on the LAN | Nexus | TCP 22000 | Syncthing, your devices' folders; forwarded by the router. Syncthing accepts only the devices it knows, by their certificates |
| Your devices on the LAN | Nexus | TCP 4I want to create a forlder in the zfs datI want to create a forlder in the zfs dataset nvmepool/encyrpted-parent/docker-volumes/tmanage/config and I want tmanage to bind that folder in somewhere. I want to place a config.toml in that directory aset nvmepool/encyrpted-parent/docker-volumes/tmanage/config and I want tmanage to bind that folder in somewhere. I want to place a config.toml in that directory 43, 80 (redirected) and 48000 | The applications, through Traefik |
| Your devices on the LAN | Nexus | TCP 9000 | step-ca, the holderhub certificate authority: LAN only, never forwarded |
| Nexus | Authentik (`auth.holderhub.net`) | TCP 443 | The authentik outpost behind Traefik's forward auth, and Paperless's sign-in |
| Nexus | Bytebandit (`ipvalet-api.holderhub.net`) | TCP 443 | ip-valet's dashboard and UniFi worker, with client certificates |
| Nexus | The router, 10.10.10.1 | TCP 443 | ip-valet's UniFi worker: the UniFi Network API, which keeps the allow lists |
| Nexus | Internet | TCP 443 | Cloudflare's API and an address lookup (cloudflareddns), CurseForge (Minecraft's modpack), Renovate's lookups (container registries, GitHub's API and release notes), and the applications' own services (Home Assistant's integrations, Vaultwarden's icons and push, Forgejo's mirrors and webhooks, Syncthing's global discovery and relay list, Suwayomi's extensions and the sites they read) |
| Nexus | Your devices, and the internet | TCP and UDP 22000 to your devices; TCP to the relays (most on 22067); UDP to STUN servers (most on 3478) | Syncthing: connections to your devices (TCP, or QUIC over UDP), a relay when no direct connection works, and STUN to find its public address |
| Nexus | The devices Home Assistant controls, and what Uptime Kuma monitors | Their ports | Each integration or monitor, as configured in the application |

## People

| From | To | Protocol and port | Why |
| --- | --- | --- | --- |
| Your workstations | Pi, Panda, Nexus, Runner | TCP 22 | `admin`, break-glass maintenance |
| Your workstations | Nexus, Pi | Dropbear's port in the initramfs | Unlocking Nexus or Pi after a reboot |

## DNS records this depends on

In Technitium, `forgejo.holderhub.net` has an A record (10.10.10.10) and no
AAAA, so git on Pi reaches Forgejo over IPv4. Panda's health check asks for it
every morning.
