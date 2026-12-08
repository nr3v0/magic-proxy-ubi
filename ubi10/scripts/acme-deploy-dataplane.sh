#!/bin/sh
# /usr/local/bin/acme-deploy-dataplane.sh
# acme.sh --reloadcmd hook: push a freshly issued/renewed certificate into
# HAProxy via the Data Plane API SSL certificate storage, then trigger a
# hitless reload (force_reload=true -> reload_cmd -> haproxy-reload.sh -> USR2).
# When HA_ENABLED=true, also publishes the PEM to the HA cert-sync mount so
# the passive host can pick it up (see acme-dataplane-lib.sh, acme-agent.sh).
#
# acme.sh exports these for the reloadcmd:
#   Le_Domain, CERT_FULLCHAIN_PATH, CERT_KEY_PATH, CERT_PATH, CA_CERT_PATH
set -eu

. /usr/local/bin/acme-dataplane-lib.sh

DOMAIN="${Le_Domain:?Le_Domain not set by acme.sh}"
: "${CERT_FULLCHAIN_PATH:?CERT_FULLCHAIN_PATH not set by acme.sh}"
: "${CERT_KEY_PATH:?CERT_KEY_PATH not set by acme.sh}"

# Data Plane API stores certs by filename; '*' from wildcard domains is not
# URL/path friendly, so map it to '_' (HAProxy still matches via SNI at runtime).
SAFE_DOMAIN=$(printf '%s' "$DOMAIN" | tr '*' '_')
CERT_NAME="${SAFE_DOMAIN}.pem"

PEM="$(mktemp)"
trap 'rm -f "$PEM"' EXIT
# HAProxy expects a single PEM: fullchain followed by the private key.
cat "$CERT_FULLCHAIN_PATH" "$CERT_KEY_PATH" > "$PEM"

log() { echo "[acme-deploy] $*"; }

log "pushing $CERT_NAME to ${DATAPLANE_URL:-http://127.0.0.1:5555}"

# This script is a short-lived subprocess acme.sh forks per reload (unlike
# acme-agent.sh, which sources the same lib into a long-lived daemon), so a
# hard exit on failure here is fine -- see acme-dataplane-lib.sh's header
# for why the library functions themselves never exit.
dataplane_push_pem "$CERT_NAME" "$PEM" || exit 1

# Best-effort: a NAS outage here must not undo the local deploy that just
# succeeded above, so this is intentionally non-fatal.
ha_publish_pem "$CERT_NAME" "$PEM" || \
    log "WARNING: HA publish of $CERT_NAME failed; will retry on next successful renewal"
