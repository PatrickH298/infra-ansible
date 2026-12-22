# ipvalet/secrets

Nothing here is committed but this file. On Nexus, infra-ansible places four
links in this directory, each to a file it writes from the vault under
`/srv/secrets/ipvalet/`, owned by 65532 (the images' user) with mode 0400:

| Link | Vault variable | What |
| --- | --- | --- |
| `dashboard_api_key` | `vault_ipvalet_dashboard_api_key` | The admin key the dashboard uses for every API call |
| `dashboard_oidc_client_secret` | `vault_ipvalet_dashboard_oidc_client_secret` | The client secret of the dashboard's provider in authentik |
| `unifi_worker_key` | `vault_ipvalet_unifi_worker_key` | The UniFi worker's key, from its page in the dashboard |
| `unifi_controller_key` | `vault_ipvalet_unifi_controller_key` | A UniFi Network API key for the router, for this worker only |

It also writes `/srv/secrets/ipvalet/dashboard.env` (root, mode 0600), which
Compose reads: `IPVALET_DASHBOARD_OIDC_ALLOWED_GROUPS`, from
`vault_ipvalet_dashboard_oidc_allowed_groups`, the authentik groups whose
members may sign in to the dashboard.

The vault is infra-private's `inventory/host_vars/docker-gpu/vault.yml`.
