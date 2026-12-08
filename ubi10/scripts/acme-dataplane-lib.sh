#!/bin/sh
# /usr/local/bin/acme-dataplane-lib.sh
# Shared helpers for pushing a cert to the HAProxy Data Plane API and (when
# HA_ENABLED=true) publishing it to the HA cert-sync mount.
#
# Meant to be `.`-sourced by BOTH acme-deploy-dataplane.sh (a short-lived
# acme.sh --reloadcmd subprocess, one call per invocation) and acme-agent.sh
# (the long-lived daemon, calling these repeatedly over the container's
# whole lifetime). Every function here therefore:
#   * uses `return`, never `exit` -- a stray `exit` under the daemon's
#     `set -euf` would kill the whole agent, not just this one operation.
#   * never sets a `trap ... EXIT` -- a trap set inside a function persists
#     into the sourcing process and gets silently redefined on every call,
#     which only matters once something outlives a single invocation (the
#     daemon), but breaks there in a hard-to-notice way.
#   * uses `local` for every variable, to avoid clobbering whatever the
#     caller (acme-agent.sh's own loop) happens to have in scope.

# dataplane_push_pem <cert_name> <pem_path>
# Push one PEM to the Data Plane API's SSL certificate storage, creating it
# if it doesn't exist yet. Returns 0/1; never exits.
dataplane_push_pem() {
    local cert_name="$1"
    local pem_path="$2"
    local url="${DATAPLANE_URL:-http://127.0.0.1:5555}"
    local user="${DATAPLANE_USER:-admin}"
    local pass="${DATAPLANE_PASS:-change-me}"
    local code

    code=$(curl -sS -o /dev/null -w '%{http_code}' \
        -u "$user:$pass" \
        -H 'Content-Type: text/plain' \
        -X PUT "$url/v3/services/haproxy/storage/ssl_certificates/$cert_name?force_reload=true" \
        --data-binary @"$pem_path" 2>/dev/null) || code=000

    case "$code" in
        2*)
            echo "[dataplane-lib] updated $cert_name (HTTP $code)"
            return 0
            ;;
        404)
            echo "[dataplane-lib] cert not in storage yet, creating $cert_name"
            if curl -fsS \
                -u "$user:$pass" \
                -X POST "$url/v3/services/haproxy/storage/ssl_certificates?force_reload=true" \
                -F "file_upload=@${pem_path};filename=${cert_name}" >/dev/null 2>&1
            then
                echo "[dataplane-lib] created $cert_name"
                return 0
            fi
            echo "[dataplane-lib] ERROR: create POST failed for $cert_name" >&2
            return 1
            ;;
        *)
            echo "[dataplane-lib] ERROR: Data Plane API returned HTTP $code for $cert_name" >&2
            return 1
            ;;
    esac
}

# ha_publish_pem <cert_name> <pem_path>
# When HA_ENABLED=true, atomically publish a copy of the PEM into
# HA_CERT_SYNC_DIR so the passive host's ha_sync_from_shared() picks it up.
# No-op (returns 0) when HA is disabled -- safe to call unconditionally
# from acme-deploy-dataplane.sh regardless of whether HA is in use.
ha_publish_pem() {
    local cert_name="$1"
    local pem_path="$2"
    local tmp

    [ "${HA_ENABLED:-false}" = "true" ] || return 0

    if [ -z "${HA_CERT_SYNC_DIR:-}" ] || [ ! -d "$HA_CERT_SYNC_DIR" ]; then
        echo "[dataplane-lib] WARNING: HA_CERT_SYNC_DIR missing/unset, skipping publish of $cert_name" >&2
        return 1
    fi

    # mktemp INSIDE HA_CERT_SYNC_DIR itself, not /tmp -- the mv below only
    # stays atomic (no partial-file window for a concurrent reader on the
    # passive host) when it's a same-filesystem rename.
    tmp=$(mktemp "${HA_CERT_SYNC_DIR}/.${cert_name}.XXXXXX" 2>/dev/null) || {
        echo "[dataplane-lib] WARNING: could not create temp file for $cert_name in $HA_CERT_SYNC_DIR" >&2
        return 1
    }
    if cp "$pem_path" "$tmp" && mv -f "$tmp" "${HA_CERT_SYNC_DIR}/${cert_name}"; then
        echo "[dataplane-lib] published $cert_name to HA_CERT_SYNC_DIR"
        return 0
    fi
    rm -f "$tmp" 2>/dev/null
    echo "[dataplane-lib] WARNING: failed to publish $cert_name to HA_CERT_SYNC_DIR" >&2
    return 1
}
