# ghcr.io/patrickh298/step-ca-uid: smallstep's step-ca, with the step-ca binary
# copied so it loses its file capability (cap_net_bind_service). With the
# capability, the kernel refuses to run the binary in a container that has
# none and no-new-privileges; port 9000 needs no capability at all.
#
# .github/workflows/step-ca-image.yml builds it on every pull request and
# publishes it, tagged with step-ca's version, when this file changes on main.
# Renovate proposes new step-ca releases here. Nexus's step-ca stack, in
# Nexus's own repository, pins what this publishes.
FROM smallstep/step-ca:0.31.0@sha256:6ff9152b060fda4002b866be24f483d2ec306e73ddcf5be7a6b0dea0c4da296a
USER root
RUN cp /usr/local/bin/step-ca /tmp/s && mv -f /tmp/s /usr/local/bin/step-ca \
 && chmod 0755 /usr/local/bin/step-ca
USER step
