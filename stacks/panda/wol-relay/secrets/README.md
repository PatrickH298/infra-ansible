# wol-relay/secrets

Nothing here is committed but this file (`.gitignore`). On Panda,
infra-ansible places one file in this directory:

- `config.json`: a link to `/srv/secrets/wol-relay/config.json`, which it
  writes from the vault (`vault_wol_relay_config`, in infra-private), owned by
  uid and gid 24181 with mode 0400. Compose mounts it into the container at
  `/run/secrets/config.json`.

The file is wol-relay's whole configuration, in the format of
[wol-relay's `config.example.json`](https://github.com/PatrickH298/wol-relay/blob/main/config.example.json),
with each requester's token inline (`"token": "..."`). Only this one file is
mounted, so `token_file` cannot point anywhere, and `token_env` would put the
token in this public repository or in the inventory.
