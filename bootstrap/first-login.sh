#!/bin/bash
# First login for Ansible on a host it does not manage yet: creates admin
# (uid 1500) and ansible (uid 1501) if they do not exist, installs their keys
# from ssh-pubkeys and gives them passwordless sudo, so Pi can log in as
# ansible. Ansible's own roles (users, sshd) then take over.
#
# Hosts at home (taken over in place): as root, once.
#   curl -fsSL https://raw.githubusercontent.com/PatrickH298/infra-ansible/main/bootstrap/first-login.sh -o first-login.sh
#   less first-login.sh; sudo bash first-login.sh
# Cloud VMs: cloud-infra's user_data does the same at first boot.
#
# sshd keeps reading ~/.ssh/authorized_keys too, so logins that work today
# keep working until Ansible's sshd settings replace this file.
#
# Options: --keys-dir <dir> reads <dir>/current-workstations/*.pub and
# <dir>/automation/*.pub instead of downloading ssh-pubkeys.
set -Eeuo pipefail
umask 022

readonly KEYS_TARBALL=${KEYS_TARBALL:-https://codeload.github.com/PatrickH298/ssh-pubkeys/tar.gz/refs/heads/main}

[[ $EUID -eq 0 ]] || { echo "first-login: run as root" >&2; exit 1; }

keys_dir=
if [[ ${1:-} == --keys-dir ]]; then
  keys_dir=${2:?--keys-dir needs a directory}
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if [[ -z $keys_dir ]]; then
  curl -fsSL --proto '=https' --max-time 60 --retry 3 "$KEYS_TARBALL" | tar -xz -C "$tmp" --strip-components=1
  keys_dir=$tmp
fi

# Prints the valid keys of <dir>/*.pub; fails if there is none or one is invalid.
keys_of() {
  local dir=$1 keys
  shopt -s nullglob
  local files=("$dir"/*.pub)
  shopt -u nullglob
  ((${#files[@]})) || { echo "first-login: no keys in $dir" >&2; return 1; }
  keys=$(cat "${files[@]}" | tr -d '\r' | grep -vE '^[[:space:]]*(#|$)')
  [[ $(ssh-keygen -l -f /dev/stdin <<<"$keys" | wc -l) -eq $(grep -c . <<<"$keys") ]] \
    || { echo "first-login: a line in $dir/*.pub is not a valid key" >&2; return 1; }
  printf '%s\n' "$keys"
}

# Some installers leave sudo out (Proxmox VE's did).
if ! command -v visudo >/dev/null; then
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q sudo
fi

install -d -m 0755 /etc/ssh/authorized_keys
for entry in admin:1500:current-workstations ansible:1501:automation; do
  IFS=: read -r user uid dir <<<"$entry"
  keys=$(keys_of "$keys_dir/$dir")
  if ! id "$user" >/dev/null 2>&1; then
    getent group "$user" >/dev/null || groupadd -g "$uid" "$user"
    # No password at all ("*"): keys only, and a locked password cannot block them.
    useradd -m -u "$uid" -g "$user" -s /bin/bash -p '*' "$user"
    echo "first-login: created $user"
  fi
  # An existing account keeps its ids here: they cannot change while it runs
  # this. Ansible's first run gives admin the uid in users_logins (roles/users).
  usermod -aG sudo "$user"
  printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$user" >"/etc/sudoers.d/10-$user.new"
  chmod 0440 "/etc/sudoers.d/10-$user.new"
  visudo -cqf "/etc/sudoers.d/10-$user.new"
  mv -f "/etc/sudoers.d/10-$user.new" "/etc/sudoers.d/10-$user"
  { echo "# first-login.sh from ssh-pubkeys/$dir; Ansible replaces this file."; printf '%s\n' "$keys"; } \
    >"/etc/ssh/authorized_keys/$user"
  chmod 0644 "/etc/ssh/authorized_keys/$user"
done

cat >/etc/ssh/sshd_config.d/00-user-data.conf <<'CONF'
# first-login.sh: keys from /etc/ssh/authorized_keys/<user> as well as the
# usual place. Ansible's sshd settings replace this file.
AuthorizedKeysFile /etc/ssh/authorized_keys/%u .ssh/authorized_keys
CONF
sshd -t
systemctl reload ssh.service 2>/dev/null || systemctl restart ssh.service
echo "first-login: done. From Pi: ssh ansible@<this host's address>, and check the host key fingerprint."
