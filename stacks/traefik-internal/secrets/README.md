# secrets/

Files here are mounted into containers as Docker secrets. Everything in this
directory except this README is ignored by git.

| File | Contents |
| --- | --- |
| `cf_dns_api_token` | Cloudflare API token for the wildcard certificate |

On Panda, infra-ansible writes the token from the vault to
`/srv/secrets/traefik/cf_dns_api_token` on the host (on Nexus, its own
repository writes it, the same way), owned by Traefik's uid
(24180) with mode 0400, and places `secrets/cf_dns_api_token` here as a link
to it ([docs/deploying.md](../docs/deploying.md)). Outside Swarm, Compose
bind-mounts the file with its permissions from the host, so the owner must be
the container's uid.

## The token

One per host, so a leaked one can be revoked without touching the other.
In the Cloudflare dashboard: My Profile, API Tokens, Create Custom Token.

| Setting | Value |
| --- | --- |
| Permissions | Zone / Zone / Read, and Zone / DNS / Edit (lego looks the zone up before it edits records) |
| Zone Resources | Include, Specific zone: the zone of `ACME_DNS_DOMAIN` |
| Client IP Address Filtering | The home connection's public addresses, IPv4 and IPv6, so a stolen token is useless anywhere else |

By hand, on a host Ansible does not manage:

```bash
read -rsp 'Token: ' TOKEN && printf '%s' "$TOKEN" | sudo install -o 24180 -g 24180 -m 0400 /dev/stdin secrets/cf_dns_api_token; unset TOKEN
```

`read -s` keeps the token out of the terminal and the shell history.
