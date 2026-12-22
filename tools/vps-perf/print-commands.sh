#!/bin/sh
# Print VPS performance commands. Does not SSH and does not mutate anything
# unless the operator pipes the output into a shell on the VPS with CONFIRM=yes.

cat <<'EOF'
# --- journald (disk 96% → fsync stalls xray/HY2) ---
install -d /etc/systemd/journald.conf.d
cat >/etc/systemd/journald.conf.d/rvpn.conf <<'J'
[Journal]
SystemMaxUse=200M
RuntimeMaxUse=50M
MaxRetentionSec=7day
Compress=yes
J
systemctl restart systemd-journald
journalctl --vacuum-size=200M

# --- persist UDP buffers (current runtime 8MB is not in sysctl.d) ---
cat >/etc/sysctl.d/99-rvpn-hy2.conf <<'S'
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.core.netdev_max_backlog = 16384
S
sysctl --system

# --- HY2 inbound (x-ui / xray): TLS resumption + longer UDP idle ---
# In the x-ui panel, inbound UDP :433:
#   enableSessionResumption = true
#   udpIdleTimeout = 180
# Do not restart x-ui from an agent while clients are online.

# --- Himera: keep worker_threads at 1 or 2 on this 1 vCPU box ---
# Edit Himera config only in a maintenance window. Do not touch :8443 otherwise.
EOF

if [ "${CONFIRM:-}" = "yes" ]; then
	echo "# CONFIRM=yes set — this script still only prints. Pipe to sh on the VPS yourself." >&2
fi
