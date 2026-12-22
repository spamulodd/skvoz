# VPS Performance Tuning (Reference Only)

Files in this directory are **not deployed** from the router and must **not** be applied automatically by scripts or agents. Restarting `x-ui`/`xray`, vacuuming journals, or modifying `sysctl` on a live tunnel should only be done manually during a maintenance window.

Example baseline profile: 1 vCPU, disk near capacity (large systemd journal), Hysteria2 inbound UDP `:433`, `udpIdleTimeout=60`, `enableSessionResumption=false`, 8 MB UDP buffers without persistent `sysctl`.

## Expected Improvements for Hysteria2 / Telegram

1. Enable TLS session resumption on the Hysteria2 inbound to cut reconnect latency after idle periods.
2. Increase `udpIdleTimeout` from `60` to `180` seconds so long-lived media/DC flows avoid unnecessary reconnects.
3. Persist `rmem`/`wmem` at 16 MB to reduce UDP drops during media bursts.
4. Cap `journald` at 200 MB and vacuum logs to avoid disk-pressure `fsync` stalls.
5. Keep auxiliary worker threads (`worker_threads`) at `1–2` on single-vCPU instances so they do not starve Hysteria2.

## Applying Manually (on the VPS)

```sh
# preview commands only:
sh tools/vps-perf/print-commands.sh

# apply manually during a maintenance window:
CONFIRM=yes sh tools/vps-perf/print-commands.sh | sh
```

Do not modify firewall rules, fail2ban, or live tunnel ports outside a planned maintenance window.
