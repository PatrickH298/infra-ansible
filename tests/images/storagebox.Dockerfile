# A stand-in for the Hetzner Storage Box in the end-to-end test: sshd and
# Borg, one user per host, keys only.
FROM debian:trixie@sha256:db311a288aef4e4e0a3c2c1de9a948150774c7a16ac449fc117c899faff8902c
ARG TEST_PROXY=""
ENV DEBIAN_FRONTEND=noninteractive
COPY extra-ca.crt /tmp/extra-ca.crt
RUN set -eux; \
    if [ -n "$TEST_PROXY" ]; then \
      printf 'Acquire::http::Proxy "%s";\nAcquire::https::Proxy "%s";\nAcquire::https::CAInfo "/etc/ssl/certs/ca-certificates.crt";\n' "$TEST_PROXY" "$TEST_PROXY" > /etc/apt/apt.conf.d/90proxy; \
      sed -i 's#http://deb.debian.org#https://deb.debian.org#' /etc/apt/sources.list.d/debian.sources; \
    fi; \
    if [ -s /tmp/extra-ca.crt ]; then \
      mkdir -p /usr/local/share/ca-certificates /etc/ssl/certs; \
      cp /tmp/extra-ca.crt /usr/local/share/ca-certificates/test-proxy.crt; \
      cp /tmp/extra-ca.crt /etc/ssl/certs/ca-certificates.crt; \
    fi; \
    apt-get update; \
    apt-get install -y --no-install-recommends openssh-server borgbackup; \
    rm -rf /var/lib/apt/lists/*; \
    mkdir -p /run/sshd; \
    printf 'PasswordAuthentication no\nPermitRootLogin no\n' > /etc/ssh/sshd_config.d/00-test.conf
# Users and their keys are added by tests/run.sh.
CMD ["/bin/sh", "-c", "ssh-keygen -A && exec /usr/sbin/sshd -D -e"]
