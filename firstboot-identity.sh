#!/usr/bin/env bash
set -euo pipefail

# vmbr98 lab-management network: dnsmasq serves 10.99.99.100-10.99.99.200
# with no default gateway (dhcp-option=3 empty => host-only). Static clones
# use 10.99.99.101-10.99.99.125, i.e. ${ETH0_NET_PREFIX}.$((100+N)).
#
# WARNING: this static range currently sits INSIDE the dnsmasq dhcp-range on
# the Proxmox host. Narrow that pool (e.g. to 10.99.99.150,10.99.99.200) so
# it can never hand out an address a static clone is also using.
ETH0_NET_PREFIX="10.99.99"

# Regenerate machine-id
systemd-machine-id-setup

# Regenerate SSH host keys
# --- FIX: dpkg-reconfigure openssh-server goes through debconf, which is a
# less deterministic path than needed here and a plausible boot-hang source
# inside a service ordered Before=sshd.service/network.target. ssh-keygen -A
# does the exact same job (regenerates any missing host keys) directly.
ssh-keygen -A

# --- FIX: student number is read from the SMBIOS serial field, which
# deploy-clones.sh sets per VM. deploy-clones base64-encodes the number AND
# passes base64=1, so PROXMOX decodes it and the guest's dmidecode returns the
# PLAINTEXT number (e.g. "07"). The previous code tried to base64-decode that
# plaintext a SECOND time, which fails and silently forced the fallback path
# on every clone (hostname kali-student-99, account student99). This dual-path
# parser accepts the serial whether it arrives as plaintext "07" (normal case
# with base64=1) or as base64 text "MDc=" (older Proxmox / base64 flag absent),
# so it is correct either way.
RAW_SERIAL="$(dmidecode -s system-serial-number 2>/dev/null || true)"
STUDENT_NUM=""
if printf '%s' "$RAW_SERIAL" | grep -qE '^[0-9]{1,2}$'; then
    # Case A: already the plaintext number (Proxmox decoded base64=1 for us).
    STUDENT_NUM="$RAW_SERIAL"
elif printf '%s' "$RAW_SERIAL" | grep -qE '^[A-Za-z0-9+/]+={0,2}$'; then
    # Case B: serial is base64 text; decode exactly once and take the digits.
    DECODED="$(printf '%s' "$RAW_SERIAL" | base64 -d 2>/dev/null | tr -cd '0-9' || true)"
    printf '%s' "$DECODED" | grep -qE '^[0-9]{1,2}$' && STUDENT_NUM="$DECODED"
fi

if [ -z "$STUDENT_NUM" ]; then
    # Fallback if SMBIOS serial wasn't set (e.g. VM cloned by hand) — derive
    # something unique from the SMBIOS UUID tail so the VM is at least usable,
    # but flag it clearly since numbering won't match the class roster.
    UUID_TAIL=$(dmidecode -s system-uuid 2>/dev/null | tail -c 5 | tr -cd '0-9')
    STUDENT_NUM="${UUID_TAIL:-99}"
    logger -t eviltwin-firstboot "WARNING: no SMBIOS serial found; falling back to UUID-derived id ${STUDENT_NUM}"
fi

STUDENT_NUM_INT=$((10#$STUDENT_NUM))
STUDENT_NUM_PAD=$(printf '%02d' "$STUDENT_NUM_INT")

# Hostname
NEWHOST="kali-student-${STUDENT_NUM_PAD}"
hostnamectl set-hostname "$NEWHOST"
echo "127.0.1.1 $NEWHOST" >> /etc/hosts

# --- Per-clone student account with sudo privileges ---
# studentNN matches the hostname suffix (kali-student-01 -> student01, etc).
STUDENT_USER="student${STUDENT_NUM_PAD}"
STUDENT_PASS="$STUDENT_USER"

# --- FIX: create the account only if missing, but ALWAYS (re)set the password,
# sudo membership, and credential record -- previously these lived INSIDE the
# `if ! id` guard, so if the account already existed on the image (e.g. baked
# into the template from a prior test boot), firstboot skipped the block
# entirely and the password was never set. Symptom: correct username student01
# but login/sudo rejects student01. Setting them every boot is idempotent and
# guarantees studentNN/studentNN works regardless of account history.
if ! id "$STUDENT_USER" &>/dev/null; then
    useradd -m -s /bin/bash -c "Lab account for ${NEWHOST}" "$STUDENT_USER"
    logger -t eviltwin-firstboot "Created lab account ${STUDENT_USER} on ${NEWHOST}"
fi
usermod -aG sudo "$STUDENT_USER"

# --- password intentionally matches the username for classroom convenience
# (student07 / student07, etc.). Deliberate simplicity/security tradeoff; see
# the SECURITY note in 01 §0 now that eth1 is campus-routable.
echo "${STUDENT_USER}:${STUDENT_PASS}" | chpasswd

# Credential is recorded locally, root-only, for the instructor. The umask is
# scoped to a subshell so it does NOT leak to the networkd-file rendering below
# (that leak previously made 10-eth0.network mode 600 and unreadable by
# systemd-networkd). Rewrite the record each boot rather than appending dupes.
( umask 077
  printf '%s %s %s\n' "$NEWHOST" "$STUDENT_USER" "$STUDENT_PASS" > /root/student-credentials.txt
  chmod 600 /root/student-credentials.txt )

# No forced password change on first login (would defeat the simple
# studentNN/studentNN scheme). To re-add later: chage -d 0 "$STUDENT_USER".
logger -t eviltwin-firstboot "Ensured sudo + password for ${STUDENT_USER} on ${NEWHOST}"

# --- FIX: reset umask before writing networkd files. Earlier in this script
# `umask 077` was set to protect /root/student-credentials.txt, and it persists
# to here. Under umask 077 these files are created mode 600 (root-only), but
# systemd-networkd runs as the unprivileged "systemd-network" user and SILENTLY
# IGNORES .network files it cannot read -- the interface then shows as
# "unmanaged" and stays DOWN with no address (confirmed in the field:
# `networkctl status eth0` = "off (unmanaged)"). Render these world-readable.
umask 022

# --- FIX: static IP for eth0 (vmbr98), previously never configured at all.
# No gateway/DNS: vmbr98 is host-only per the dnsmasq config (dhcp-option=3 empty).
STATIC_IP="${ETH0_NET_PREFIX}.$((100 + STUDENT_NUM_INT))"
sed "s/__STATIC_IP__/${STATIC_IP}/" \
    /etc/systemd/network/10-eth0.network.template > /etc/systemd/network/10-eth0.network
chmod 644 /etc/systemd/network/10-eth0.network
logger -t eviltwin-firstboot "Assigned eth0 = ${STATIC_IP}/24 (host-only, no gateway) for ${NEWHOST}"

# --- eth1 campus static IP (vmbr0) so studentNN can RDP/SSH directly to
# kali-student-NN at <campus-prefix>.NN. Prefix/gateway/DNS/netmask are baked
# into the template by 01_golden_kali_setup.sh; fill in only this clone's octet.
if [ -f /etc/systemd/network/20-eth1.network.template ]; then
    sed "s/__NN__/${STUDENT_NUM_INT}/" \
        /etc/systemd/network/20-eth1.network.template > /etc/systemd/network/20-eth1.network
    chmod 644 /etc/systemd/network/20-eth1.network
    logger -t eviltwin-firstboot "Rendered eth1 campus static IP for ${NEWHOST} (host octet ${STUDENT_NUM_INT})"
else
    logger -t eviltwin-firstboot "WARNING: 20-eth1.network.template missing; eth1 campus IP not configured"
fi

# Make sure networkd is actually running so it claims eth0/eth1 (enable alone is
# not enough if the daemon isn't started this boot), then reload to apply.
systemctl enable --now systemd-networkd.service 2>/dev/null || true
networkctl reload 2>/dev/null || true

# Re-randomize hwsim virtual MACs so captures are visually distinguishable
# per student when instructor aggregates pcaps for grading.
#
# --- FIX: previously hardcoded to wlan0/wlan1/wlan2. This runs before
# setup-netns.sh has split the three hwsim radios into namespaces, so at
# this point they're still whatever the kernel happened to name them - not
# guaranteed to be exactly those three names (e.g. after a module reload
# earlier in the golden image's history, or if radios=3 ever changes).
# Discover them instead of assuming.
mapfile -t HWSIM_IFACES < <(iw dev 2>/dev/null | awk '/Interface/{print $2}')
for i in "${HWSIM_IFACES[@]}"; do
    macchanger -r "$i" || true
done

touch /opt/eviltwin-lab/.firstboot-done
