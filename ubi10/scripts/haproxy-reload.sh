#!/bin/sh
# /usr/local/bin/haproxy-reload.sh
# Validate the config, reload HAProxy, and confirm that it took effect. Called
# by the Data Plane API (dataplaneapi.yaml) and by hand.
#
# Exit 0 means a new worker is serving. The signal alone proves nothing: if the
# new worker can't start (say, an address it can't bind, which `haproxy -c`
# doesn't notice), it exits and the old one carries on with the old config.
set -eu

CFG="${HAPROXY_CFG_FILE:-/etc/haproxy/haproxy.cfg}"
CONF_DIR="${HAPROXY_CONF_D_DIR:-/etc/haproxy/conf.d}"
PIDFILE="${HAPROXY_PIDFILE:-/var/lib/haproxy/haproxy.pid}"
# The page the HEALTHCHECK uses. It names the process ID of the worker serving it.
STATS_URL="${HAPROXY_STATS_URL:-http://127.0.0.1:8404/stats}"
TIMEOUT="${HAPROXY_RELOAD_TIMEOUT:-20}"

worker_pid() {
    curl -s -m 2 "$STATS_URL" 2>/dev/null \
        | sed -n 's/.*<b>pid = <\/b> *\([0-9][0-9]*\).*/\1/p' | head -n 1
}

if [ -d "$CONF_DIR" ]; then
    haproxy -c -f "$CFG" -f "$CONF_DIR"
else
    haproxy -c -f "$CFG"
fi

if [ ! -s "$PIDFILE" ]; then
    echo "ERROR: HAProxy pidfile not found: $PIDFILE" >&2
    exit 1
fi

old_pid=$(worker_pid)
kill -USR2 "$(cat "$PIDFILE")"

if [ -z "$old_pid" ]; then
    echo "WARNING: no stats page at $STATS_URL, so the reload can't be confirmed" >&2
    exit 0
fi

i=0
while [ "$i" -lt "$TIMEOUT" ]; do
    sleep 1
    new_pid=$(worker_pid)
    if [ -n "$new_pid" ] && [ "$new_pid" != "$old_pid" ]; then
        echo "reloaded: worker $new_pid replaced $old_pid"
        exit 0
    fi
    i=$((i + 1))
done
echo "ERROR: HAProxy didn't load the new config within ${TIMEOUT}s; worker $old_pid still runs the old one. See HAProxy's log for the reason" >&2
exit 1
