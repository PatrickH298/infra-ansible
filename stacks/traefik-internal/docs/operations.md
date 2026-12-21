# Operations

On a host, the stack runs from `/opt/stacks/traefik` as Compose project
`traefik`. Run commands there: `docker compose` finds `compose.yaml`, `.env`
and the overlays `COMPOSE_FILE` lists. Change nothing in that directory by
hand: every deployment rewrites it from git and the inventory.

```bash
cd /opt/stacks/traefik
```

## Verifying

```bash
sudo docker compose ps -a
```

`traefik` and `socket-proxy` running and `healthy`, `volume-init` exited
with 0. This is infra-ansible's health rule too.

```bash
sudo docker compose config --networks
```

Traefik's own networks and every application network from
`compose.override.yaml` (and, on Nexus, `compose.private.yaml`). If those are
missing, `COMPOSE_FILE` does not list the file.

```bash
curl -sI https://<an application's host name>
```

The wildcard certificate is valid, and the response carries
`strict-transport-security` and `x-frame-options`.

The same checks, and many more, run in CI against every change:
[`ci/smoke-test.sh`](../ci/smoke-test.sh).

## Logs

```bash
sudo docker compose logs --no-log-prefix --since 1h traefik
```

Traefik logs JSON at `LOG_LEVEL` (INFO). Docker's `local` driver keeps
`LOG_MAX_FILE` (5) files of `LOG_MAX_SIZE` (10 MB) per container, compressed,
and nothing else grows. The access log, one JSON line per request, is off;
`ACCESS_LOG=true` in the host's `env` turns it on. It shares the same rotation,
so on a busy host it covers hours, not days:

```bash
sudo docker compose logs --no-log-prefix traefik | jq -c 'select(.RequestHost) | {StartUTC, ClientHost, RequestHost, RequestPath, DownstreamStatus}'
```

## The dashboard

Nexus: `https://traefik.holderhub.net/dashboard/`, from the personal LAN
ranges, after authentik. It shows every router, service and middleware, and
any error a router has. Its API is under `/api/` on the same host.

## Certificates

Traefik keeps the ACME account and the wildcard certificate in `acme.json`, in
the `acme` volume (Nexus: the dataset's `acme` directory), and renews the
certificate 30 days before it expires.

```bash
sudo docker compose logs traefik | grep -i acme
```

- **Testing a new host or token**: set
  `ACME_CA_SERVER=https://acme-staging-v02.api.letsencrypt.org/directory`
  in the host's `env` and sync. Staging certificates are not trusted by
  browsers; remove the setting and sync again for a real one.
- **Rotating the Cloudflare token**: put the new one in the vault and sync;
  the changed secret redeploys the stack. Then revoke the old one.
- **A new certificate from scratch**: stop the stack, move `acme.json` aside,
  start it. Let's Encrypt allows 5 identical certificates a week.

## Client certificates (mTLS)

The `mtls` entry point (Nexus, port 48000) accepts only certificates issued
by the holderhub CA: `traefik/client-ca/holderhub.pem`, placed from
`files/nexus/holderhub-client-ca.pem` in infra-ansible. A route on 443 can
have a CA of its own ([adding-a-service.md](adding-a-service.md#requiring-a-client-certificate-mtls)).

Every option is TLS 1.3 only, keeps strict SNI, and requires the *clientAuth*
extended key usage. A request whose Host is an mTLS route but whose TLS
session was opened for another host name gets 421. **There is no
revocation**: Traefik checks no CRL and no OCSP, so a certificate works until
it expires. Issue short-lived ones.

**A new CA** for a route of its own, on an administration machine, never on
the host (the key is encrypted with a passphrase you are asked for):

```bash
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -days 1825 -subj "/CN=myapi client CA" -addext "basicConstraints=critical,CA:TRUE,pathlen:0" -addext "keyUsage=critical,keyCertSign,cRLSign" -keyout myapi-ca.key -out myapi.pem
```

Put `myapi.pem` in infra-ansible's `files/<host>/`, place it at
`traefik/client-ca/myapi.pem` in the host's `files`, and add `myapi` to
`MTLS_CLIENT_CAS`.

**Issuing a client certificate**: the client makes its key, which never
leaves it, and a request:

```bash
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=laptop" -keyout client.key -out client.csr
```

You sign it with the CA, here for 30 days:

```bash
openssl x509 -req -in client.csr -CA myapi.pem -CAkey myapi-ca.key -set_serial "0x$(openssl rand -hex 16)" -days 30 -out client.pem -extfile <(printf '%s\n' basicConstraints=critical,CA:FALSE keyUsage=critical,digitalSignature extendedKeyUsage=clientAuth)
```

**Rotating a CA**: append the new certificate to the CA file in
infra-ansible (a file may hold several) and sync. Then reissue every client
certificate, remove the old CA certificate and sync again. Traefik reads CA
files when its TLS configuration loads: a sync that changes only a CA file
needs `sudo docker compose restart traefik` afterwards (the daily run restarts
it anyway).

| Client sees | Meaning |
| --- | --- |
| `alert certificate required` | No certificate sent. |
| `alert unknown ca` | Certificate from another CA, or the host's CA file is not the one that signed it. |
| `alert certificate expired` | Time to issue a new one. |
| `alert bad certificate` | No *clientAuth* extended key usage, or otherwise invalid. |
| `alert protocol version` | Client limited to TLS 1.2 or older. |
| `421 Misdirected Request` | The connection was opened for another host name. |

## Host-specific Traefik configuration

For what labels cannot express (a route to something that is not a container
on this host: a router's web interface, a NAS), add a dynamic configuration
file in the host's inventory and place it as
`traefik/dynamic/<name>.local.yaml`:

```yaml
    files:
      - path: traefik/dynamic/lan-devices.local.yaml
        private_src: files/nexus/traefik/lan-devices.local.yaml
```

Git ignores `*.local*` here; Traefik loads and watches the file with the
shared ones. Traefik renders every file in that directory as a Go template,
comments included, so never write two opening braces in one unless you mean
it.

**One broken file breaks them all.** Traefik loads the directory as one
configuration: if any file fails to parse, it rejects all of them, including
the middlewares the entry points require, and every router fails. After
changing one, check the logs for errors.

## How it fails

| Situation | Effect |
| --- | --- |
| Let's Encrypt or Cloudflare unreachable | The current certificate keeps working; renewals retry. Traefik renews with 30 days left, so there is time. |
| Panda's DNS down | Containers resolve through the host's resolvers; on Nexus that is Technitium. Traefik serves as before; only renewals wait for DNS. |
| The authentik outpost down | Every router behind `authentik@file` answers 500: nothing gets through unauthenticated. |
| A malformed `DASHBOARD_*` or `AUTHENTIK_OUTPOST_URL` | That part renders to nothing (dashboard 404, routers naming `authentik@file` fail); everything else keeps working. |
| A broken dynamic configuration file | Every router fails ([above](#host-specific-traefik-configuration)). |
| Docker restarted | `socket-proxy` watches the socket and restarts itself; everything restarts with `unless-stopped`. |

## Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| TLS error for a host name | No certificate covers it: a name two levels below `holderhub.net`, waiting for a certificate of its own (`grep -i acme` in the logs: the token cannot edit the zone, or comes from an address its filter does not allow). |
| 404 | No router matches: `traefik.enable` missing, a typo in `Host(...)`, or the container is not running. Or a router on the `mtls` entry point, reached on 443. |
| 502 or 504 | Router found, container unreachable: not on a network shared with Traefik, `traefik.docker.network` missing, or the wrong port label. |
| 403 | An allowlist: the client's address is not in it. A request from a container on the same host to the host's own address arrives from a Docker gateway address. |
| `unknown TLS options` in the log | A router names `mtls-<name>@file` that `MTLS_CLIENT_CAS` does not define. Only that router fails. |
| `Pool overlaps with other one on this address space` | A fixed subnet in `compose.override.yaml` collides with an automatic network ([deploying.md](deploying.md#nexus-prerequisites)). |
| `network ... was found but has incorrect label` | A network's key in `compose.override.yaml` differs from the one it was created with ([deploying.md](deploying.md#application-networks)). |

## Backups

The only state is `acme.json`: the ACME account and the certificate. Without
it Traefik registers a new account and requests the certificate again. On
Panda it is in `/var/lib/docker/volumes/traefik_acme`, which Borg backs up.
On Nexus it is in the stack's dataset, covered by the snapshots and Borg.
