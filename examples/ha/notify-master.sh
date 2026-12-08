#!/bin/sh
# /usr/local/bin/notify-master.sh -- keepalived notify_master hook.
#
# Claims the "active" role for this host by writing its HA_NODE_ID into the
# shared lock file magic-proxy-ubi's acme-agent.sh polls (ha_role() in
# ubi10/scripts/acme-agent.sh). Needs the SAME shared mount as the
# magic-proxy-ubi container itself -- see examples/ha/README.md.
#
# Required environment (set alongside keepalived, not by keepalived
# itself -- see examples/ha/README.md for how depending on whether
# keepalived is native or containerized on this host):
#   HA_NODE_ID    this host's identity, matching the magic-proxy-ubi
#                 container's own HA_NODE_ID for this host
#   HA_LOCK_FILE  defaults to /etc/haproxy/ha-sync/active-node
set -eu

: "${HA_NODE_ID:?HA_NODE_ID must be set (matching this host's magic-proxy-ubi container's own HA_NODE_ID)}"
HA_LOCK_FILE="${HA_LOCK_FILE:-/etc/haproxy/ha-sync/active-node}"

# Atomic: write to a temp file in the same directory, then rename, so
# acme-agent.sh's concurrent reads never see a half-written lock file.
tmp="${HA_LOCK_FILE}.tmp.$$"
printf '%s' "$HA_NODE_ID" > "$tmp" && mv -f "$tmp" "$HA_LOCK_FILE"

logger -t keepalived-notify "magic-proxy-ubi: claimed active role for $HA_NODE_ID" 2>/dev/null || \
    echo "magic-proxy-ubi: claimed active role for $HA_NODE_ID"
