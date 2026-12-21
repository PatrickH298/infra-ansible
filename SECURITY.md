# Security policy

This repository configures every host and holds the compose files of the
stacks they run: among them an internet-facing ingress, the identity
provider (authentik), the password manager, the certificate authority, the
LAN's DNS and the router's allow lists. A weakness here can expose those
services or the hosts themselves.

## Reporting a vulnerability

Please report privately, through GitHub: the repository's **Security** tab,
then **Report a vulnerability**. Do not open a public issue or pull request
for a security problem.

Useful details: the file and setting concerned, what an attacker can do, and
how to reproduce it.

## Scope

- In scope: this repository's Ansible, its stacks' compose files and
  settings, and its CI.
- Out of scope: vulnerabilities in the software the stacks run (Traefik,
  CrowdSec, authentik, Immich and the rest): report those to their
  projects.
