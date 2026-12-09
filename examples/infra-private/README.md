# infra-private (example layout)

infra-private lives on Forgejo on Nexus and is private. It holds what
infra-ansible, which is public, must not: the Ansible Vault and Nexus's
private stacks, both their compose files and what deploys them, so a private
stack changes in one commit. This directory shows its layout with placeholder
values and no secrets. Copy it to start the repository.

```text
inventory/
  hosts.yml                       all: {} (the hosts come from infra-ansible)
  group_vars/all/
    main.yml                      not secret: Storage Box host keys
    vault.yml                     ansible-vault encrypted: shared secrets
  host_vars/<host>/
    main.yml                      not secret: borg_repo; Nexus: private_stacks
                                  (none for the runner, which has no backup)
    vault.yml                     ansible-vault encrypted: this host's secrets
stacks/<stack>/compose.yaml       Nexus's private stacks, one directory each
files/                            files for private stacks (private_src)
  nexus/traefik/compose.private.yaml   Traefik's networks for the private stacks
  nexus/apprise/compose.private.yaml   Apprise's networks for the private stacks
```

Pi runs every playbook with both inventories (`-i infra-ansible/inventory -i
infra-private/inventory`), so variables here apply to the same hosts.
Ansible does not merge a variable defined in both repositories. That is why
the public stack list is `stacks` and the private one is `private_stacks`.

## The vault

Create the vault key on Pi once, and keep its offline copy (README.md in
infra-ansible, "Secrets"):

```bash
install -d -m 0700 ~/.config/infra && (umask 077; openssl rand -base64 48 > ~/.config/infra/vault-key)
```

Edit an encrypted file (infra-run passes the key to every run):

```bash
ANSIBLE_VAULT_PASSWORD_FILE=~/.config/infra/vault-key ~/.cache/infra/venv/bin/ansible-vault edit inventory/host_vars/authentik/vault.yml
```

Create one from the examples here:

```bash
ANSIBLE_VAULT_PASSWORD_FILE=~/.config/infra/vault-key ~/.cache/infra/venv/bin/ansible-vault encrypt inventory/group_vars/all/vault.yml
```

Every variable the vault must define, and where it is used:

| Variable | Where | Used by |
| --- | --- | --- |
| `vault_root_password_hash` | `group_vars/all/vault.yml` | root's console password on every host, as a hash ([below](#roots-password)) |
| `vault_pushover_token`, `vault_pushover_user`, `vault_pushover_e2ee_key` | `group_vars/all/vault.yml` | Pi's notifications (roles/control) |
| `vault_healthchecks_run_started_url`, `vault_healthchecks_run_finished_url` | `group_vars/all/vault.yml` | The daily run's two healthchecks.io checks |
| `vault_heartbeat_url` | each host's `vault.yml` | That host's 5-minute healthchecks.io check (roles/heartbeat) |
| `vault_borg_passphrase`, `vault_borg_ssh_key` | each host's `vault.yml`, but the runner's (it has no backup) | Its Borg repository and Storage Box sub-account (roles/borg) |
| `vault_cloudflare_dns_token` | `authentik`, `bytebandit`, `panda`, `nexus` | The ingress's certificates; each host its own token |
| `vault_wol_relay_config` | `panda` | wol-relay's whole `config.json`, tokens inline (panda-pub's `wol-relay/secrets/README.md`) |
| `vault_forgejo_runner_uuid`, `vault_forgejo_runner_token` | `runner` | Forgejo's runner's registration: the UUID `forgejo-cli actions register` printed, and the secret it registered (runner-pub's README.md, "Registering the runner") |
| `vault_apprise_pushover_token`, `vault_authentik_outpost_token`, `vault_bytedav_htpasswd`, `vault_cloudflare_ddns_token`, `vault_immich_db_password`, `vault_ipvalet_dashboard_api_key`, `vault_ipvalet_dashboard_oidc_client_secret`, `vault_ipvalet_dashboard_oidc_allowed_groups`, `vault_ipvalet_unifi_worker_key`, `vault_ipvalet_unifi_controller_key`, `vault_paperless_db_password`, `vault_paperless_secret_key`, `vault_paperless_oidc_providers` | `nexus` | nexus-pub's stacks (its README.md, "The vault") |
| `vault_authentik_env` | `authentik` | `/srv/secrets/authentik.env`, whole |
| `vault_ipvalet_postgres_password`, `vault_ipvalet_sso_web_api_key`, `vault_ipvalet_sso_web_oidc_client_secret`, `vault_ipvalet_outpost_token` | `bytebandit` | ip-valet's secrets; the database URL is built from the password |

Copy existing secrets **exactly** from the VMs' data disks. `POSTGRES_PASSWORD`
and the ip-valet database password must keep matching the databases, and
authentik's secret key keeps sessions valid. `vault_wol_relay_config` is
Panda's current `config.json`, with any `token_file` or `token_env` requester
changed to an inline `token`, so requesters keep the tokens they have.

## Root's password

Every host gets the same root password, for the console only (SSH never
accepts root). The vault holds its hash, never the password. Make the hash on
your own machine; `mkpasswd` asks for the password without showing it:

```bash
sudo apt-get install -y whois
```

```bash
mkpasswd --method=yescrypt
```

Put the output (it starts with `$y$`) in `inventory/group_vars/all/vault.yml`,
in single quotes:

```yaml
vault_root_password_hash: '$y$j9T$...'
```

The next run of each host sets it. Ansible refuses a value that is not a
hash, so a password pasted by mistake never reaches `/etc/shadow`. Keep the
password itself in your password manager. A host can have its own: set
`vault_root_password_hash` in that host's `vault.yml`.
