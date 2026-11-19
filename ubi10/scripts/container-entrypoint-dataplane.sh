#!/bin/sh
# /usr/local/bin/container-entrypoint-dataplane.sh
# Supervises HAProxy and the Data Plane API as a single container process.
set -eu

MAIN_CFG="${HAPROXY_CFG_FILE:-/etc/haproxy/haproxy.cfg}"
CONF_DIR="${HAPROXY_CONF_D_DIR:-/etc/haproxy/conf.d}"
PIDFILE="${HAPROXY_PIDFILE:-/var/lib/haproxy/haproxy.pid}"
# This is a separate, entrypoint-only readiness-poll socket (passed to
# `haproxy -S` below) -- not the `stats socket` haproxy.cfg itself defines
# for the Data Plane API. No HAPROXY_*_DIR env var backs it; it's local to
# this script.
HAPROXY_SOCKET="/run/haproxy/admin.sock"
# No corresponding HAPROXY_*_DIR env var exists for the Data Plane API's own
# config file path (only the dirs it reads/writes have one).
DP_CFG="/etc/haproxy/dataplaneapi.yaml"

# Container-arg convention: a leading "-" means HAProxy flags (the default
# CMD), so prepend "haproxy". A first arg of "haproxy" is handled the same way.
# Anything else (e.g. `podman run ... sh`) is exec'd verbatim, bypassing the
# Data Plane API supervision so an override can get a debug shell or one-off
# command.
# Note: this path supervises a long-running server, so check-only flags like
# `-c` don't fit here (the supervisor waits for a socket that never opens). For
# a one-shot config check, use the exec form: `... sh -c 'haproxy -c -f ...'`.
if [ "$#" -gt 0 ] && [ "${1#-}" != "$1" ]; then
    set -- haproxy "$@"
fi

if [ "${1:-}" != "haproxy" ]; then
    exec "$@"
fi
shift

# "$@" now holds the HAProxy config flags to use; the CMD default is
#   -f /etc/haproxy/haproxy.cfg -f /etc/haproxy/conf.d/
# Fall back to the standard layout if the override supplied none.
if [ "$#" -eq 0 ]; then
    if [ -d "$CONF_DIR" ]; then
        set -- -f "$MAIN_CFG" -f "$CONF_DIR"
    else
        set -- -f "$MAIN_CFG"
    fi
fi

term_handler() {
    [ -n "${ACME_PID:-}" ] && kill -TERM "$ACME_PID" 2>/dev/null || true
    [ -n "${DP_PID:-}" ] && kill -TERM "$DP_PID" 2>/dev/null || true
    [ -n "${HAPROXY_PID:-}" ] && kill -TERM "$HAPROXY_PID" 2>/dev/null || true
    wait "${ACME_PID:-}" 2>/dev/null || true
    wait "${DP_PID:-}" 2>/dev/null || true
    wait "${HAPROXY_PID:-}" 2>/dev/null || true
    exit 0
}

trap term_handler TERM INT

if [ ! -r "$MAIN_CFG" ]; then
    echo "ERROR: $MAIN_CFG is missing or not readable" >&2
    exit 1
fi

# Expand ${DATAPLANE_USER}/${DATAPLANE_PASS} into the dataplaneapi userlist
# line, in place, before either consumer reads the file. HAProxy's own
# config parser expands ${VAR} natively (haproxy -c below would still pass
# without this step), but the Data Plane API does its own separate,
# independent parse of this same file for its userlist/auth check -- and
# does NOT expand ${VAR}. Without this, the API validates logins against
# the literal string "${DATAPLANE_PASS}" instead of its real value, which
# silently 401s every ACME cert deploy (acme-deploy-dataplane.sh
# authenticates here) for any deployment that sets a real DATAPLANE_PASS --
# confirmed live 2026-11-19. Matches the known fixed-format userlist line by
# pattern, not by searching for the secret's own content, so arbitrary
# characters in DATAPLANE_USER/DATAPLANE_PASS never need shell/regex
# escaping. Only runs if the file is actually writable (it is by default --
# see the Containerfile -- but a read-only override shouldn't hard-fail
# startup over this).
if [ -w "$MAIN_CFG" ]; then
    tmp_cfg="$(mktemp)"
    awk -v user="${DATAPLANE_USER:-admin}" -v pass="${DATAPLANE_PASS:-change-me}" '
        /^    user \$\{DATAPLANE_USER\} insecure-password \$\{DATAPLANE_PASS\}$/ {
            print "    user " user " insecure-password " pass
            next
        }
        { print }
    ' "$MAIN_CFG" > "$tmp_cfg"
    cat "$tmp_cfg" > "$MAIN_CFG"
    rm -f "$tmp_cfg"
else
    echo "WARNING: $MAIN_CFG is not writable -- cannot expand DATAPLANE_USER/DATAPLANE_PASS into the dataplaneapi userlist; the Data Plane API will see whatever literal text is already in the file" >&2
fi

# Validate the resolved config, then launch supervised in master-worker mode.
haproxy -c "$@"
/usr/sbin/haproxy -W -db -p "$PIDFILE" -S "$HAPROXY_SOCKET" "$@" &
HAPROXY_PID=$!

i=0
while [ $i -lt 30 ]; do
    if [ -S "$HAPROXY_SOCKET" ] && [ -s "$PIDFILE" ]; then
        break
    fi
    i=$((i+1))
    sleep 1
done

if [ ! -S "$HAPROXY_SOCKET" ]; then
    echo "ERROR: HAProxy socket did not appear at $HAPROXY_SOCKET" >&2
    exit 1
fi

/usr/sbin/dataplaneapi -f "$DP_CFG" -c "$MAIN_CFG" &
DP_PID=$!

# Optional ACME DNS-01 certificate agent. Started after the Data Plane API is
# up so it can push certs to it. It self-heals on failure, so it is NOT part of
# the wait -n set below: its death must not bring the container down.
if [ "${ACME_ENABLED:-false}" = "true" ]; then
    /usr/local/bin/acme-agent.sh &
    ACME_PID=$!
fi

wait -n "$HAPROXY_PID" "$DP_PID"
rc=$?

[ -n "${ACME_PID:-}" ] && kill -TERM "$ACME_PID" 2>/dev/null || true
kill -TERM "$DP_PID" 2>/dev/null || true
kill -TERM "$HAPROXY_PID" 2>/dev/null || true
wait "${ACME_PID:-}" 2>/dev/null || true
wait "$DP_PID" 2>/dev/null || true
wait "$HAPROXY_PID" 2>/dev/null || true

exit "$rc"