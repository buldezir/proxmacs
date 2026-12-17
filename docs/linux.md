# Proxmacs on Linux

The same Proxmacs, headless: the CLI and the web UI run on a Linux host, and VMs run with QEMU/KVM. There is no
menubar, and no self-update: install a new release archive the same way as the first.

Each VM is a QEMU process that Proxmacs supervises under a systemd user unit of its own
(`dev.proxmacs.vm.<name>.service`), so VMs keep running while the web UI restarts or is upgraded. libvirt only
provides the NAT network (`virbr0`): VMs aren't libvirt domains, so their disks stay owned by your user, as Proxmacs
clones them for backups and clones. A VM's files keep Tart's layout (`config.json`, `disk.img`, `nvram.bin`), so a
backup made on a Mac restores on Linux and the other way round, for guests of the same architecture.

Like the Mac version, it is for Apple Silicon: Linux running on an Apple Silicon Mac, arm64 only. It is tested on an
Apple M4 with a Fedora 44 based distribution and QEMU 10.2.

It doesn't depend on a distribution: one binary (glibc 2.34 or later) that runs QEMU under systemd and finds QEMU, its
firmware and its helpers where distributions put them. What it does need is a kernel that runs on your Mac with KVM
enabled (on Apple Silicon, the Asahi Linux kernel or one derived from it), whatever the distribution around it.
Debian 13's QEMU and firmware boot Proxmacs's VMs on the tested host's kernel, but a Debian host itself is not yet
tested end to end, nor is Ubuntu; other distributions should work where they ship the same tools.

## Requirements

- Linux on an Apple Silicon Mac, with KVM (`/dev/kvm` writable by your user) and glibc 2.34 or later.
- QEMU with UEFI firmware (EDK2), `xorriso` (cloud-init seeds) and `virtiofsd` (shared folders).
- For NAT: libvirt's `default` network (`virbr0`) and QEMU's bridge helper, allowed on it. Without it VMs fall back to
  QEMU's user networking, which reaches out but can't be reached.
- For bridged networking: a Linux bridge (such as `br0`) with your wired port in it, allowed in
  `/etc/qemu/bridge.conf`. Proxmacs sets one up where NetworkManager runs the network (see
  [Bridged networking](#bridged-networking)).
- For instant clones and backups: VM storage on Btrfs or XFS (with reflinks, the default). On ext4 they are copies,
  and a running VM is paused while its disks are copied, which takes minutes for a large disk.

Fedora:

```bash
sudo dnf install qemu-kvm edk2-aarch64 xorriso virtiofsd libvirt-daemon-config-network
sudo systemctl enable --now virtnetworkd.socket
sudo virsh -c network:///system net-autostart default
sudo virsh -c network:///system net-start default
```

Fedora's `/etc/qemu/bridge.conf` already has `allow virbr0`, and its `qemu-bridge-helper` is setuid root.

Debian and Ubuntu:

```bash
sudo apt install qemu-system-arm qemu-efi-aarch64 xorriso virtiofsd libvirt-daemon-system
sudo usermod -aG kvm "$USER"                       # then log in again
echo 'allow virbr0' | sudo tee -a /etc/qemu/bridge.conf
sudo chmod u+s /usr/lib/qemu/qemu-bridge-helper    # if it isn't setuid already
sudo virsh net-autostart default && sudo virsh net-start default
```

## Install

Download `proxmacs-<version>-linux-<arch>.tar.gz`, unpack it and run its installer, which puts Proxmacs in
`/opt/proxmacs` (`PREFIX=` to change it), links `/usr/local/bin/proxmacs` and adds a user unit for the web UI.
Then, as the user who will run the VMs:

```bash
tar -xzf proxmacs-*-linux-*.tar.gz && sudo ./proxmacs-*/install.sh
proxmacs web-passwd                     # the web UI's admin password
systemctl --user enable --now proxmacs  # the web UI and backup jobs, at https://<host>:8006
loginctl enable-linger                  # start them, and VMs set to start at boot, without a login
```

Without lingering, systemd stops your user's units, VMs included, when you log out. The installer also lets that user
run `proxmacs bridge-add` (and nothing else) as root without a password, in `/etc/sudoers.d/proxmacs`, so that the
web UI can set up bridged networking. It does that only where nobody but root can replace the binary: not with a
`PREFIX` in a home directory, where you run `sudo proxmacs bridge-add` yourself. A `PREFIX` is a directory for
Proxmacs alone. Open the web UI's port in the
firewall if other machines use it (Fedora: `sudo firewall-cmd --permanent --add-port=8006/tcp && sudo firewall-cmd
--reload`). `web.json` sets the port, bind address and TLS, as on macOS.

The CLI is the macOS one without the `cli` prefix: `proxmacs list`, `proxmacs create web1 --nat --image debian-13`,
`proxmacs console web1` and so on (`proxmacs help`).

## Bridged networking

A Mac bridges a VM onto its Ethernet port directly. On Linux, QEMU joins a VM to the LAN through a Linux bridge that
holds the wired port, so the host's own network has to move onto that bridge first. Where NetworkManager runs the
network (Fedora, RHEL and its relatives, desktop Debian and Ubuntu), Proxmacs does that: **Set one up…** under the
Bridged/NAT choice (Create VM, or a VM's Hardware tab) while the host has no bridge, or on the host:

```bash
sudo proxmacs bridge-add end0      # --name br1 for another name than br0
```

The bridge takes over the port's settings: DHCP or static addresses, DNS, routes, firewall zone, and its MAC address,
so DHCP gives the host the same IPv4 address (an IPv6 address the host makes up itself may change, as it depends on
the interface's name). The network drops for a few seconds. NetworkManager first saves a checkpoint
of the port, and puts the old settings back by itself after a minute unless the bridge is kept: the web UI keeps it
once the page reaches Proxmacs again over the bridge (a page open on the host itself, or over Wi-Fi, asks you
instead), and `bridge-add` asks in the terminal. A host that the change cut
off from the network comes back on its own. A kept bridge is allowed in `/etc/qemu/bridge.conf`, and stays across
restarts (it outranks the port's old connection, which is left as it was).

Wi-Fi can't be bridged: access points drop frames from MAC addresses that didn't associate. On a host whose network
isn't NetworkManager's (systemd-networkd, netplan on Ubuntu Server, ifupdown), create the bridge with those tools and
add `allow <bridge>` to `/etc/qemu/bridge.conf`.

To go back: `sudo nmcli connection delete br0 br0-port-end0` (the port's old connection takes over again).

## How it differs from macOS

- **Guest agent**: qemu-guest-agent, which cloud-init installs from the distribution's packages on first boot (so
  the guest needs network access then). It runs commands, reports addresses, filesystems and memory, and freezes
  filesystems for consistent backups. On RHEL-like guests, Proxmacs lifts the agent's default block on running
  commands and SELinux's.
- **Addresses**: a NAT VM's address comes from libvirt's DHCP leases, then the ARP table, then the guest agent.
- **Display**: QEMU's own VNC server, on a socket only your user can open, as are the VM's control and guest agent
  sockets. Guests use a simple framebuffer
  (`ramfb`) that every kernel supports, the console of cloud images included.
- **Serial console**: the guest's `hvc0`, as on macOS.
- **Shared folders**: virtiofs, one `virtiofsd` per folder, mounted in the guest at `/mnt/shared/<name>`. Folder
  names are up to 36 characters.
- **Nested virtualization**: needs an Apple M3 or later and the host kernel's nested KVM (`kvm-arm.mode=nested`).
  Without it, the setting can't be turned on.
- **Start at boot**: a VM's unit is wanted by your user's `default.target`, which starts at boot with lingering on.
  A VM waits up to a minute for its bridge then, and a NAT VM wakes libvirt, which Fedora starts only when something
  asks for it. Why a VM didn't start is in the task log.
- **Backups and clones of a running VM** freeze every filesystem of the guest, not only the root one. On VM storage
  without reflinks the VM is also paused for the copy, and its clock is set again afterwards.
- **The Bridged choice** lists the bridges that hold a network card (or a bond or VLAN on one): not the bridges of
  Docker, Podman, LXD or libvirt. The API and the CLI take any bridge by name.
- **External drives**: volumes mounted under `/media`, `/run/media`, `/mnt` or `/srv`.
- **SMB targets**: Proxmacs doesn't mount shares on Linux. Mount the share first (a `cifs` entry in `/etc/fstab`
  or a systemd mount, or a GVfs mount from the desktop); a target then uses the mount whose server and share match.
- **PBS targets** work the same.
- No macOS guests; Linux guests are arm64, as on the Mac.

## Layout

| Path | Contents |
| --- | --- |
| `~/.local/share/proxmacs/` | everything that `~/Library/Application Support/Proxmacs/` holds on macOS (`$XDG_DATA_HOME`, or `PROXMACS_SUPPORT_DIR`) |
| `~/.local/share/proxmacs/vm-storage/vms/<name>/` | the VM's `config.json`, `disk.img`, `nvram.bin` and extra disks, or `<VM storage>/vms/<name>/` (`PROXMACS_VM_STORAGE` overrides it) |
| `~/.config/systemd/user/dev.proxmacs.vm.<name>.service` | per-VM runner |
| `$XDG_RUNTIME_DIR/proxmacs/` | each running VM's QMP, guest agent, VNC and console sockets, and its pid file |
| `/opt/proxmacs/` | `bin/proxmacs` and `share/proxmacs/` (web UI, API reference, version) |
| `/etc/systemd/user/proxmacs.service` | the web UI and backup jobs |

To uninstall, delete the VMs (`proxmacs delete <name>`, which removes their units), then
`systemctl --user disable --now proxmacs` and remove the paths above and `/etc/sudoers.d/proxmacs`.

## Build from source

```bash
./scripts/build-linux.sh       # build/proxmacs-<version>-linux-<arch>.tar.gz; VERSION=… sets the version
```

It needs Node.js for the web UI (`SKIP_WEB=1` uses a `web/dist` built elsewhere), zlib's headers (`zlib-devel`,
`zlib1g-dev`) and a swift.org Swift 6.2 toolchain, since it links Swift's runtime into the binary. Distributions'
Swift packages may lack the static runtime (Fedora's does): `STATIC=0` builds a binary that needs it installed, or
build in the `swift:6.2-rhel-ubi9` image, whose older glibc and libcurl make a binary that runs on the distributions
above:

```bash
podman run --rm -v "$PWD:/src:z" -w /src docker.io/library/swift:6.2-rhel-ubi9 \
  bash -c 'dnf install -y zlib-devel && SKIP_WEB=1 ./scripts/build-linux.sh'
```

For development, `swift build && swift test` work with any Swift 6.2 or later, and `PROXMACS_SUPPORT_DIR` keeps test
data apart, as in AGENTS.md. The Linux code is in `Sources/Proxmacs/QEMU/` and behind `#if os(Linux)`;
`Platform/Platform.swift` picks the engine (`Tart` or `QEMU`) and the VM service (`LaunchAgent` or `SystemdUnit`).
