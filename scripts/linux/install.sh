#!/bin/sh
# Installs Proxmacs from this directory into PREFIX (default /opt/proxmacs), links /usr/local/bin/proxmacs and adds
# the user unit for the web UI. Run it with sudo; then, as the user who runs the VMs:
#   proxmacs web-passwd
#   systemctl --user enable --now proxmacs
#   loginctl enable-linger      # VMs that start at boot, and the web UI, without logging in
# Running VMs keep the binary they started with until they are restarted.
set -eu
[ "$(uname -m)" = aarch64 ] || { echo "This is Proxmacs for Linux on Apple Silicon (arm64)." >&2; exit 1; }
export LC_ALL=C
PREFIX="${PREFIX:-/opt/proxmacs}"
here="$(cd "$(dirname "$0")" && pwd)"

# The unit and the sudoers rule below name the binary by its path: one that needs no more quoting than a space does.
plain_path() {
  case "$1" in
    /?*) ;;
    *) return 1 ;;
  esac
  case "$1" in
    *[!A-Za-z0-9\ /._+-]*) return 1 ;;
  esac
}
plain_path "$PREFIX" || { echo "PREFIX must be an absolute path of letters, digits, spaces and / . _ + -" >&2; exit 1; }
mkdir -p "$PREFIX"
# Without symlinks, as the running binary names itself.
PREFIX="$(cd "$PREFIX" && pwd -P)"
plain_path "$PREFIX" || { echo "PREFIX leads to $PREFIX: its path must hold only letters, digits, spaces and / . _ + -" >&2; exit 1; }
# bin and share are replaced whole: PREFIX is Proxmacs's own directory, not one like /usr/local.
for entry in "$PREFIX"/bin/* "$PREFIX"/bin/.[!.]* "$PREFIX"/share/* "$PREFIX"/share/.[!.]*; do
  if [ -e "$entry" ] && [ "$entry" != "$PREFIX/bin/proxmacs" ] && [ "$entry" != "$PREFIX/share/proxmacs" ]; then
    echo "$PREFIX holds other programs ($entry): choose a PREFIX for Proxmacs alone, such as /opt/proxmacs" >&2; exit 1
  fi
done
rm -rf "$PREFIX/bin.new" "$PREFIX/share.new"
cp -R "$here/bin" "$PREFIX/bin.new"
cp -R "$here/share" "$PREFIX/share.new"
rm -rf "$PREFIX/bin" "$PREFIX/share"
mv "$PREFIX/bin.new" "$PREFIX/bin"
mv "$PREFIX/share.new" "$PREFIX/share"
ln -sf "$PREFIX/bin/proxmacs" /usr/local/bin/proxmacs
mkdir -p /etc/systemd/user
# Rewritten only when it changes, so an upgrade needs no daemon-reload, only a restart of the service.
sed "s|@PREFIX@|$PREFIX|g" "$PREFIX/share/proxmacs/proxmacs.service" > /etc/systemd/user/proxmacs.service.new
if cmp -s /etc/systemd/user/proxmacs.service.new /etc/systemd/user/proxmacs.service; then
  rm /etc/systemd/user/proxmacs.service.new
else
  mv /etc/systemd/user/proxmacs.service.new /etc/systemd/user/proxmacs.service
fi
echo "Installed Proxmacs $(cat "$PREFIX/share/proxmacs/VERSION") in $PREFIX."

# Whether only root can change what runs at this path: the file and every directory above it belong to root, and
# neither their group nor others may write to them.
root_only() {
  path=$1
  while :; do
    info=$(stat -c '%u %A' "$path") || return 1
    case "$info" in
      "0 "?????w* | "0 "????????w*) return 1 ;;
      "0 "*) ;;
      *) return 1 ;;
    esac
    [ "$path" = / ] && return 0
    path=$(dirname "$path")
  done
}

# The web UI sets up bridges for Bridged VMs with `proxmacs bridge-add`, which changes the network as root: let the
# user who ran this with sudo run that (and its confirmation) as root, and nothing else. Not where that user, or
# anyone but root, could put another program at the binary's path (a PREFIX in a home directory): the rule would
# let them run it as root.
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ] && [ -d /etc/sudoers.d ] && command -v visudo >/dev/null 2>&1; then
  binary=$(printf '%s' "$PREFIX/bin/proxmacs" | sed 's/ /\\ /g')   # sudoers takes a space in a path with a backslash
  if root_only "$PREFIX/bin/proxmacs"; then
    tmp=$(mktemp)
    printf '# Lets Proxmacs set up bridges for Bridged VMs from its web UI (proxmacs bridge-add).\n%s ALL=(root) NOPASSWD: %s bridge-add *, %s bridge-confirm *\n' \
      "$SUDO_USER" "$binary" "$binary" > "$tmp"
    if visudo -cqf "$tmp"; then
      install -m 0440 "$tmp" /etc/sudoers.d/proxmacs
      echo "Allowed $SUDO_USER to run proxmacs bridge-add as root (/etc/sudoers.d/proxmacs), so the web UI can set up bridges."
    fi
    rm -f "$tmp"
  else
    echo "Not allowing $SUDO_USER to run proxmacs bridge-add as root: others than root can change $PREFIX/bin/proxmacs or a"
    echo "directory above it, and could then run anything as root. To set up a bridge, run sudo proxmacs bridge-add."
    # A rule that an earlier version of this script wrote for this binary is that hole.
    if grep -qsF " $binary bridge-add " /etc/sudoers.d/proxmacs; then
      rm -f /etc/sudoers.d/proxmacs
      echo "Removed /etc/sudoers.d/proxmacs, which allowed it."
    fi
  fi
fi

# What VMs need, which the distribution provides.
missing=""
command -v qemu-system-aarch64 >/dev/null 2>&1 || [ -x /usr/libexec/qemu-kvm ] || missing="$missing QEMU"
command -v xorrisofs >/dev/null 2>&1 || command -v genisoimage >/dev/null 2>&1 || missing="$missing xorriso"
[ -e /dev/kvm ] || missing="$missing /dev/kvm"
if [ -n "$missing" ]; then
  echo "Missing:$missing. Fedora: sudo dnf install qemu-kvm edk2-aarch64 xorriso virtiofsd"
  echo "Debian and Ubuntu: sudo apt install qemu-system-arm qemu-efi-aarch64 xorriso virtiofsd"
fi
ip link show virbr0 >/dev/null 2>&1 || echo "NAT networking uses libvirt's default network (virbr0), which isn't up: see docs/linux.md."
# Debian and Ubuntu install QEMU's bridge helper without setuid, and no bridge.conf.
for helper in /usr/libexec/qemu-bridge-helper /usr/lib/qemu/qemu-bridge-helper; do
  [ -x "$helper" ] && [ ! -u "$helper" ] && echo "NAT and bridged networking need QEMU's bridge helper to be setuid root: sudo chmod u+s $helper"
done
grep -qsE '^allow +(virbr0|all)' /etc/qemu/bridge.conf || echo "NAT networking needs the line 'allow virbr0' in /etc/qemu/bridge.conf."
true
