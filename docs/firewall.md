# Firewall rules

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
| Nexus | 10.10.10.10 | Forgejo, at `forgejo.holderhub.net` |
| Authentik | 18.217.128.50 | Lightsail VM; its firewall is Terraform in cloud-infra |
| Bytebandit | 3.150.102.119 | Lightsail VM; same |

## Rules

| From | To | Protocol and port | Why |
| --- | --- | --- | --- |
| Pi | Panda, Nexus | TCP 22 | Ansible over SSH, every run |
| Pi | Authentik, Bytebandit | TCP 22 | Ansible over SSH, every run |
| Pi | Panda | UDP and TCP 53 | Pi's DNS (it finds Forgejo there), and Panda's health check |
| Nexus | Panda | UDP and TCP 53 | Nexus's DNS. Same subnet (10.10.10.0/24): only if the firewall filters inside it |
| Pi | Nexus | TCP 443 | Forgejo: infra-private and Nexus's stack repositories (or Forgejo's own port, if no proxy serves it on 443) |
| Pi | Internet | TCP 443 | GitHub (this repository, ssh-pubkeys, stack repositories), PyPI and Ansible Galaxy (Ansible itself), Pushover, healthchecks.io |
| Pi, Panda, Nexus | Internet | TCP 23 | Borg, to each host's Storage Box sub-account |
| Pi, Panda, Nexus | Internet | TCP 80 and 443 | Package updates (Debian, Docker, Raspberry Pi OS), container images, the healthchecks.io heartbeat |
| Panda | Its usual resolver | UDP and TCP 53 | Panda resolves through the router, not itself |

## People

| From | To | Protocol and port | Why |
| --- | --- | --- | --- |
| Your workstations | Pi, Panda, Nexus | TCP 22 | `admin`, break-glass maintenance |
| Your workstations | Nexus | Dropbear's port in the initramfs | Unlocking Nexus after a reboot |

## DNS records this depends on

In Technitium, `forgejo.holderhub.net` has an A record (10.10.10.10) and no
AAAA, so git on Pi reaches Forgejo over IPv4. Panda's health check asks for it
every morning.
