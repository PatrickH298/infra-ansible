# cloudflareddns/secrets

Nothing here is committed but this file. In docker-gpu, infra-ansible places one
link in this directory:

- `api_key`: to `/srv/secrets/cloudflareddns/api_key`, written from the vault
 , root, mode 0400. A Cloudflare API token for
  docker-gpu's DDNS only: Zone / Zone / Read and Zone / DNS / Edit on
  holderhub.net.

Vault variable: `vault_cloudflare_ddns_token` (infra-private,
`inventory/host_vars/docker-gpu/vault.yml`).
