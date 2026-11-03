#!/bin/sh
# /usr/local/bin/notify-backup.sh -- keepalived notify_backup/notify_fault hook.
#
# Deliberately does NOT touch HA_LOCK_FILE -- only notify-master.sh ever
# writes it. If this host WAS active and just lost mastership, leaving the
# (now stale, naming this host) lock file in place is fine and intentional:
# the other host's notify-master.sh will overwrite it the moment IT
# becomes master, and until then magic-proxy-ubi's own ha_role() correctly
# keeps treating whoever is actually named in the file as active -- there
# is no window where the lock names nobody or names a host that isn't
# really running.
set -eu

logger -t keepalived-notify "magic-proxy-ubi: entered backup/fault state (lock file left as-is)" 2>/dev/null || \
    echo "magic-proxy-ubi: entered backup/fault state (lock file left as-is)"
