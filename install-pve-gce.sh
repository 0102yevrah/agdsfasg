#!/usr/bin/env bash
# Proxmox VE 9 on a FRESH Google Compute Engine Debian VM.
# Bookworm is upgraded to Trixie first, because Proxmox VE 8 is end of life.
# Run as root. It reboots twice; run it again after each reboot (3 runs total).
set -euo pipefail

PVE_HOSTNAME="pve"
PVE_DOMAIN="localdomain"
KEYRING=/usr/share/keyrings/proxmox-archive-keyring.gpg
KEY_SHA256=136673be77aba35dcce385b28737689ad64fd785a797e57897589aed08db6e45

export DEBIAN_FRONTEND=noninteractive
APT="apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold"

die()    { echo "ERROR: $*" >&2; exit 1; }
again()  { echo; echo ">>> Rebooting. SSH back in and run this script again."; sleep 5; reboot; exit 0; }

[[ $EUID -eq 0 ]] || die "Run as root (sudo -i)."
[[ $(dpkg --print-architecture) == amd64 ]] || die "amd64 only."
. /etc/os-release

# Tell grub-pc which disk to use, or its upgrade fails when run unattended
if dpkg -s grub-pc >/dev/null 2>&1; then
  DISK=/dev/$(lsblk -no pkname "$(findmnt -no SOURCE /)")
  [[ -b $DISK ]] || die "Could not detect the boot disk."
  echo "grub-pc grub-pc/install_devices multiselect $DISK" | debconf-set-selections
fi
# Finish anything a failed earlier run left half-configured
dpkg --configure -a --force-confdef --force-confold

# ---------- Run 1: Bookworm -> Trixie ----------
if [[ $VERSION_CODENAME == bookworm ]]; then
  echo "This upgrades Debian in place. Take a disk snapshot first."
  read -rp "Type YES to continue: " ok
  [[ $ok == YES ]] || die "Aborted."
  $APT update
  $APT full-upgrade
  cp -a /etc/apt "/root/apt-backup-$(date +%s)"
  find /etc/apt -type f \( -name '*.list' -o -name '*.sources' \) \
    -exec sed -i 's/bookworm/trixie/g' {} +
  $APT update
  $APT full-upgrade
  again
fi

[[ $VERSION_CODENAME == trixie ]] || die "Unsupported release: $VERSION_CODENAME"

IFACE=$(ip -4 route show default | awk '{print $5; exit}')
IP=$(ip -4 -o addr show dev "$IFACE" | awk '{print $4; exit}' | cut -d/ -f1)
[[ -n $IFACE && -n $IP ]] || die "Could not detect the network interface."

# Keep the hostname resolving to the internal IP (GCE likes to rewrite it)
cat > /usr/local/sbin/pve-hosts <<EOF
#!/bin/sh
IP=\$(ip -4 -o addr show scope global | grep -v vmbr | awk '{print \$4; exit}' | cut -d/ -f1)
[ -n "\$IP" ] || exit 1
hostnamectl set-hostname $PVE_HOSTNAME
sed -i '/[[:space:]]$PVE_HOSTNAME\([[:space:]]\|\$\)/d; /^127\.0\.1\.1/d' /etc/hosts
echo "\$IP $PVE_HOSTNAME.$PVE_DOMAIN $PVE_HOSTNAME" >> /etc/hosts
EOF
chmod +x /usr/local/sbin/pve-hosts

cat > /etc/systemd/system/pve-hosts.service <<'EOF'
[Unit]
Description=Fix /etc/hosts for Proxmox on GCE
Wants=network-online.target
After=network-online.target google-guest-agent.service
Before=pve-cluster.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/pve-hosts

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable pve-hosts.service
/usr/local/sbin/pve-hosts

# ---------- Run 2: repository and Proxmox kernel ----------
if [[ $(uname -r) != *-pve ]]; then
  $APT update
  $APT install wget ca-certificates
  wget -q https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg -O $KEYRING
  echo "$KEY_SHA256  $KEYRING" | sha256sum -c - || die "Bad Proxmox key."
  cat > /etc/apt/sources.list.d/pve-install-repo.sources <<EOF
Types: deb
URIs: http://download.proxmox.com/debian/pve
Suites: trixie
Components: pve-no-subscription
Signed-By: $KEYRING
EOF
  $APT update
  $APT full-upgrade
  $APT install proxmox-default-kernel
  again
fi

# ---------- Run 3: Proxmox VE ----------
echo "Set a LONG, unique root password (used for the web login):"
passwd root

# Hand networking to ifupdown, plus a private NAT bridge for guests
[[ -f /etc/network/interfaces ]] && cp /etc/network/interfaces /root/interfaces.bak
mkdir -p /etc/network
cat > /etc/network/interfaces <<EOF
auto lo
iface lo inet loopback

auto $IFACE
iface $IFACE inet dhcp
    mtu 1460

auto vmbr0
iface vmbr0 inet static
    address 10.10.10.1/24
    bridge-ports none
    bridge-stp off
    bridge-fd 0
    mtu 1460
    post-up   echo 1 > /proc/sys/net/ipv4/ip_forward
    post-up   iptables -t nat -A POSTROUTING -s 10.10.10.0/24 -o $IFACE -j MASQUERADE
    post-down iptables -t nat -D POSTROUTING -s 10.10.10.0/24 -o $IFACE -j MASQUERADE
EOF

echo "postfix postfix/main_mailer_type select Local only" | debconf-set-selections
echo "postfix postfix/mailname string $PVE_HOSTNAME.$PVE_DOMAIN" | debconf-set-selections
$APT update
$APT install isc-dhcp-client
$APT install proxmox-ve postfix open-iscsi chrony

# Stop the old network stack taking over at next boot
mkdir -p /root/netplan.bak
mv /etc/netplan/*.yaml /root/netplan.bak/ 2>/dev/null || true
systemctl disable systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service 2>/dev/null || true
systemctl mask systemd-networkd.service systemd-networkd.socket 2>/dev/null || true
systemctl enable networking.service

# Remove Debian kernels and the subscription-only repo
$APT remove linux-image-amd64 linux-image-cloud-amd64 'linux-image-6.*' os-prober
update-grub
rm -f /etc/apt/sources.list.d/pve-enterprise.sources

# Brute-force protection
$APT update
$APT install fail2ban python3-systemd
cat > /etc/fail2ban/filter.d/proxmox.conf <<'EOF'
[Definition]
failregex = pvedaemon\[.*authentication failure; rhost=<HOST> user=.* msg=.*
ignoreregex =
journalmatch = _SYSTEMD_UNIT=pvedaemon.service
EOF
cat > /etc/fail2ban/jail.d/proxmox.local <<'EOF'
[sshd]
backend = systemd

[proxmox]
enabled  = true
port     = 8006
filter   = proxmox
backend  = systemd
maxretry = 4
findtime = 1h
bantime  = 1h
EOF
systemctl enable fail2ban
systemctl restart fail2ban

[[ -e /dev/kvm ]] || echo "WARNING: no /dev/kvm. Enable nested virtualisation, or only containers will run well."
echo
echo "Done. After the reboot open https://<EXTERNAL_IP>:8006 (user root, realm Linux PAM)."
sleep 5
reboot
