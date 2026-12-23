# Putting an application behind the internal ingress

Applications run from their own compose projects, listed after `traefik` in
the host's inventory. The smallest working example is
[`examples/whoami/compose.yaml`](../examples/whoami/compose.yaml).

## The contract

1. **A network shared with Traefik alone.** Add it to the host's
   `compose.override.yaml` (Panda's in infra-ansible; Nexus's, and on Nexus
   a private application's `compose.private.yaml`, in Nexus's own repository;
   [`compose.override.example.yaml`](../compose.override.example.yaml)
   explains each setting), then join it from the one container that serves
   HTTP, declared external, and name it in `traefik.docker.network`.
   Databases, workers and caches stay on the project's own network.

   ```yaml
   services:
     web:
       networks: [default, traefik-myapp]
       labels:
         traefik.enable: "true"
         # Required: the container is on more than one network.
         traefik.docker.network: traefik-myapp
   networks:
     traefik-myapp:
       external: true
   ```

   The network's name is the `name:` in the host's `compose.override.yaml`,
   the same as its key by convention. It is set explicitly, so it never
   depends on what the stack is called. Traefik's stack creates the network,
   so deploy the host's `traefik` stack (with the new network) before the
   application's first start.

2. **Label it.** `traefik.enable=true` (nothing is exposed without it), a
   router rule naming the host, and the container port when the image exposes
   none or several:

   ```yaml
       labels:
         traefik.http.routers.myapp.rule: Host(`myapp.holderhub.net`)
         traefik.http.services.myapp.loadbalancer.server.port: "8080"
   ```

   Router, service and middleware names are global across every application
   on the host. Prefix them with the application's name.

3. **Publish no ports** for what Traefik serves. A published port bypasses
   TLS, the allowlists and forward auth, and lets anyone on the LAN forge
   `X-Forwarded-For`. Docker's published ports also bypass host firewalls.
   Other protocols (DNS, a game server, SMB) publish their own ports as usual.

4. **Trust only Traefik's address** for `X-Forwarded-For`: the fixed address
   the host's `compose.override.yaml` gives Traefik on the application's
   network. Trusting the whole network, or every private range (a common
   default), lets any container there claim any client address.

5. **DNS**: a record in Technitium for the host name, pointing at the host's
   LAN address. Names one level below `holderhub.net` need nothing else: the
   wildcard covers them. A deeper name (`a.b.holderhub.net`) gets a
   certificate of its own through the same DNS-01 resolver, which makes it
   public in Certificate Transparency logs.

## What every router gets without asking

From the entry points, so no router can turn them off:

- HTTPS on 443 with the wildcard certificate, TLS 1.2+ with AEAD ciphers
  only, and no answer at all for unknown host names (strict SNI).
- Port 80 redirecting permanently to HTTPS. A router an application puts on
  the `web` entry point on purpose still wins: the redirect has the lowest
  priority.
- `secure-headers`: HSTS for a year (with subdomains and preload),
  `X-Content-Type-Options: nosniff`, `X-Frame-Options: SAMEORIGIN`,
  `Referrer-Policy: strict-origin-when-cross-origin`, a restrictive
  `Permissions-Policy`, and no `Server` or `X-Powered-By` header. These
  replace the application's own values for the same headers.
- Request headers clients could lie with are removed or replaced:
  `X-Forwarded-*` and `X-Real-Ip` (Traefik sets its own), vendor
  client-address headers (`X-Client-IP`, `True-Client-IP`,
  `CF-Connecting-IP`, `Forwarded`...), scheme hints, the path overrides
  `X-Original-URL` and `X-Rewrite-URL`, the client-certificate headers, and
  any header whose name aliases another (`X_Forwarded_For`).
- Paths with an encoded NUL or backslash are refused.

## Opt-in middlewares

Add them to a router with
`traefik.http.routers.<name>.middlewares=<a>@file,<b>@file`, allowlist first:

| Middleware | Does |
| --- | --- |
| `personalallowlist@file` | 403 to every address outside the personal LAN ranges ([`allowlists.yaml`](../traefik/dynamic/allowlists.yaml)) |
| `haallowlist@file` | The same, for the wider set of ranges in that file |
| `authentik@file` | Forward auth through the authentik outpost on the host. The host needs `AUTHENTIK_OUTPOST_URL`, and the protected host a router sending `/outpost.goauthentik.io/` to the outpost |
| `rate-limit@file` | 50 requests/s per client address, bursts of 100 |
| `public-chain@file` | `rate-limit`, then `secure-headers` |

For TLS 1.3 only: `traefik.http.routers.<name>.tls.options=modern@file`.

Define your own middlewares as labels on your container; they are then
`<name>@docker`.

## Requiring a client certificate (mTLS)

Two ways, both refusing the TLS handshake to anyone without a certificate from
the right CA, before any request exists:

- **The `mtls` entry point** (Nexus, port 48000), for clients of the
  holderhub CA:

  ```yaml
      labels:
        traefik.http.routers.myapi.entrypoints: mtls
  ```

  One host can be on both entry points, with a router each and one service:
  on 443 behind the LAN allowlist, on 48000 from anywhere a client holds a
  certificate.

  ```yaml
      labels:
        traefik.http.services.myapp.loadbalancer.server.port: "8080"
        traefik.http.routers.myapp.rule: Host(`myapp.holderhub.net`)
        traefik.http.routers.myapp.entrypoints: websecure
        traefik.http.routers.myapp.middlewares: personalallowlist@file
        traefik.http.routers.myapp.service: myapp
        traefik.http.routers.myapp-mtls.rule: Host(`myapp.holderhub.net`)
        traefik.http.routers.myapp-mtls.entrypoints: mtls
        traefik.http.routers.myapp-mtls.service: myapp
  ```

- **A route on 443 with a CA of its own**: the host needs
  `MTLS_CLIENT_CAS=myapi` in its `env` and the CA certificate placed at
  `traefik/client-ca/myapi.pem`; the router asks for it:

  ```yaml
      labels:
        traefik.http.routers.myapi.tls.options: mtls-myapi@file
  ```

Behind the certificate, the application receives the client's subject common
name, SANs and serial number in `X-Forwarded-Tls-Client-Cert-Info` (on the
`mtls` entry point). Certificates cannot be revoked, so keep a per-client
credential in the application too. Issuing certificates:
[operations.md](operations.md#client-certificates-mtls).

## Checklist

- [ ] Its network is in the host's `compose.override.yaml`, deployed before
      the application starts; the application declares it external and names
      it in `traefik.docker.network`.
- [ ] Router, service and middleware names carry the application's prefix.
- [ ] No ports published for what Traefik serves.
- [ ] The application trusts `X-Forwarded-For` from Traefik's address on its
      network only.
- [ ] A Technitium record for the host name.
- [ ] `curl -sI https://<host>` shows a valid certificate and HSTS.
