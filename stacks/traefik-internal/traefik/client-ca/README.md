# traefik/client-ca/

CA certificates for endpoints that only accept clients presenting a
certificate (mutual TLS). Everything here except this README is ignored by
git: each host's settings place its files (on Nexus,
`traefik/client-ca/holderhub.pem`, from its own repository;
[docs/deploying.md](../../docs/deploying.md)).

| `.env` setting | Defines the TLS option | Trusting |
| --- | --- | --- |
| `MTLS_ENTRYPOINT_CA=<name>` (with `overlays/mtls-entrypoint.yaml`) | `mtls`, every router on the mtls entry point | `<name>.pem` |
| `MTLS_CLIENT_CAS=<name> ...` | `mtls-<name>`, for routers on 443 that ask for it | `<name>.pem` |

[`traefik/dynamic/mtls.yaml`](../dynamic/mtls.yaml) defines the options.

- These are certificates, not keys: public, readable by Traefik (mode 0644).
  **A CA's private key never comes to the host.**
- A file may hold several certificates, concatenated. Each one is trusted on
  its own: a root and its intermediate in one file (Nexus's `holderhub.pem`)
  accept certificates issued by either. While rotating a CA, put the new one
  beside the old, then remove the old.
- Traefik reads the files when its TLS configuration loads. After one changes,
  `docker compose restart traefik` (a daily run restarts it anyway).
