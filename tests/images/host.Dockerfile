# A Debian 13 machine for the end-to-end test (tests/run.sh): systemd as
# PID 1, sshd and python3, like a fresh Lightsail VM or a host at home.
FROM debian:trixie@sha256:db311a288aef4e4e0a3c2c1de9a948150774c7a16ac449fc117c899faff8902c

# Optional, for a test run behind a TLS-inspecting proxy: the proxy, and
# its CA certificates in extra-ca.crt (tests/run.sh puts an empty file there
# otherwise).
ARG TEST_PROXY=""

ENV container=docker DEBIAN_FRONTEND=noninteractive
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
    apt-get install -y --no-install-recommends systemd systemd-sysv dbus openssh-server python3 sudo \
      ca-certificates curl iproute2 procps kmod; \
    update-ca-certificates; \
    if [ -n "$TEST_PROXY" ]; then \
      printf 'http_proxy=%s\nhttps_proxy=%s\nno_proxy=localhost,127.0.0.1,172.16.0.0/12\n' "$TEST_PROXY" "$TEST_PROXY" "$TEST_PROXY" >> /etc/environment; \
      printf 'Defaults env_keep += "http_proxy https_proxy no_proxy"\n' > /etc/sudoers.d/05-proxy; \
      mkdir -p /etc/systemd/system.conf.d; \
      printf '[Manager]\nDefaultEnvironment="https_proxy=%s" "no_proxy=localhost,127.0.0.1,172.16.0.0/12"\n' "$TEST_PROXY" > /etc/systemd/system.conf.d/proxy.conf; \
      mkdir -p /etc/systemd/system/docker.service.d; \
      printf '[Service]\nEnvironment=HTTP_PROXY=%s HTTPS_PROXY=%s NO_PROXY=localhost,127.0.0.1,172.16.0.0/12\n' "$TEST_PROXY" "$TEST_PROXY" \
        > /etc/systemd/system/docker.service.d/05-proxy.conf; \
    fi; \
    rm -rf /var/lib/apt/lists/*; \
    systemctl enable ssh.service; \
    systemctl mask getty@.service console-getty.service systemd-firstboot.service systemd-udevd.service; \
    rm -f /etc/ssh/ssh_host_*; \
    printf '[Unit]\nDescription=SSH host keys\nBefore=ssh.service\n[Service]\nType=oneshot\nExecStart=/usr/bin/ssh-keygen -A\n[Install]\nWantedBy=multi-user.target\n' \
      > /etc/systemd/system/ssh-hostkeys.service; \
    systemctl enable ssh-hostkeys.service; \
    # A default login user, like an image's, for the users role to disable.
    useradd -m -u 1000 -s /bin/bash debian

STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
