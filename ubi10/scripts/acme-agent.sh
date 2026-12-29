#!/bin/sh
# /usr/local/bin/acme-agent.sh
# ACME DNS-01 certificate agent for HAProxy.
#
# Uses acme.sh with the Porkbun DNS provider to obtain and auto-renew TLS
# certificates, then hands each cert to HAProxy through the Data Plane API
# (see acme-deploy-dataplane.sh, wired in as acme.sh's --reloadcmd).
#
# One certificate per domains-file line by default -- each is issued and
# renewed independently, so a DNS-01 problem with one line can't block the
# rest. A line with comma-separated domains (e.g. "a.example.com,
# b.example.com") issues those as SANs on a single shared certificate
# instead -- use that only where a service genuinely needs one cert to
# cover several names; everything else stays isolated.
#
# Optional HA mode (HA_ENABLED=true): when running two instances behind a
# floating VIP (keepalived, managed entirely outside this container -- see
# examples/ha/), only the currently-active instance (per a lock file a
# keepalived notify hook manages on a shared mount) issues/renews certs; it
# publishes each result to that same shared mount. The passive instance
# never issues -- it syncs published certs into its own local Data Plane
# API storage instead. Each host keeps its own independent acme.sh account/
# state; only the final signed certs are shared. See ha_role()/
# ha_run_cycle() below, and CLAUDE.md's HA section for the full design
# rationale (including the accepted tradeoff: failover triggers a fresh
# reissue on the newly-active host rather than a seamless continuation).
#
# Runs as a long‑lived background daemon launched by the container entrypoint
# when ACME_ENABLED=true. It never exits on transient failure so the container
# stays up; errors are logged and retried on the next cycle.
#
# Configuration:
#   * Domains:
#       - ACME_DOMAINS           – space‑separated list (legacy)
#       - ACME_DOMAINS_FILE      – path to a file with one domain (or
#                                  comma-separated domains for one shared
#                                  multi-SAN cert) per line; lines starting
#                                  with # are ignored.
#       Defaults to /etc/haproxy/acme/acme_domains.txt, which ships with
#       everything commented out (safe no-op). If the file exists but is
#       empty/all-comments, ACME_DOMAINS is used instead; if the file has
#       real entries, it takes precedence over ACME_DOMAINS.
#   * API credentials and email are read from environment variables
#     (they can be sourced via `podman run --env-file ...`).
#   * Optional: ACME_CA, ACME_EMAIL, ACME_RENEW_INTERVAL, ACME_EXTRA_ARGS.
#   * Optional HA: HA_ENABLED, HA_NODE_ID, HA_LOCK_FILE, HA_CERT_SYNC_DIR,
#     HA_POLL_INTERVAL (see ha_role()/ha_run_cycle() below).
#
# Required runtime env (if not using ACME_DOMAINS_FILE):
#   ACME_DOMAINS            e.g. "example.com *.example.com"
#   PORKBUN_API_KEY         Porkbun API key (pk1_...)
#   PORKBUN_SECRET_API_KEY  Porkbun secret key (sk1_...)
# Optional:
#   ACME_CA                 acme.sh CA (default: letsencrypt)
#   ACME_EMAIL              account email for registration
#   ACME_RENEW_INTERVAL     seconds between renewal checks (default: 43200)
#   ACME_EXTRA_ARGS         extra flags passed verbatim to `acme.sh --issue`
#   DATAPLANE_URL/USER/PASS consumed by acme-deploy-dataplane.sh
# Optional HA (both hosts need real Porkbun creds regardless of role, since
# either can be promoted at any time):
#   HA_ENABLED              "true" to enable; default false (everything
#                            below is a no-op / unused when disabled)
#   HA_NODE_ID               this host's identity; must exactly match what
#                            this host's keepalived notify_master hook
#                            writes into HA_LOCK_FILE when active
#   HA_LOCK_FILE             shared-mount file naming the current active
#                            node (default /etc/haproxy/ha-sync/active-node)
#   HA_CERT_SYNC_DIR         shared-mount dir holding canonical synced PEMs
#                            (default /etc/haproxy/ha-sync/certs)
#   HA_POLL_INTERVAL         seconds between role/sync checks when HA is
#                            enabled (default 60) -- independent of
#                            ACME_RENEW_INTERVAL, which still paces how
#                            often the active host actually attempts
#                            --issue/--cron
set -euf

ACME_SH="/usr/local/share/acme.sh/acme.sh"
: "${LE_CONFIG_HOME:=/etc/haproxy/acme}"
export LE_CONFIG_HOME

. /usr/local/bin/acme-dataplane-lib.sh

ACME_CA="${ACME_CA:-letsencrypt}"
ACME_DOMAINS="${ACME_DOMAINS:-}"
ACME_DOMAINS_FILE="${ACME_DOMAINS_FILE:-}"
ACME_EMAIL="${ACME_EMAIL:-}"
RENEW_INTERVAL="${ACME_RENEW_INTERVAL:-43200}"
DEPLOY_HOOK="/usr/local/bin/acme-deploy-dataplane.sh"

HA_ENABLED="${HA_ENABLED:-false}"
HA_NODE_ID="${HA_NODE_ID:-}"
HA_LOCK_FILE="${HA_LOCK_FILE:-/etc/haproxy/ha-sync/active-node}"
HA_CERT_SYNC_DIR="${HA_CERT_SYNC_DIR:-/etc/haproxy/ha-sync/certs}"
HA_POLL_INTERVAL="${HA_POLL_INTERVAL:-60}"
# Internal, not configurable: survive a NAS blip without flapping role, and
# remember what we last synced so we don't re-push unchanged certs forever.
HA_ROLE_CACHE_FILE="${LE_CONFIG_HOME}/.ha_last_role"
HA_SYNC_STATE_DIR="${LE_CONFIG_HOME}/ha-sync-state"
[ "$HA_ENABLED" = "true" ] && mkdir -p "$HA_SYNC_STATE_DIR" 2>/dev/null || true

log() { echo "[acme-agent] $*"; }

if [ "$HA_ENABLED" = "true" ] && [ -z "$HA_NODE_ID" ]; then
    log "ERROR: HA_ENABLED=true but HA_NODE_ID is not set. Idling." >&2
    while true; do sleep 3600; done
fi

# ----------------------------------------------------------------------
# Helper: load domain list from either ACME_DOMAINS_FILE (one entry per
# line, # comments ignored) or ACME_DOMAINS (space-separated). The file
# only wins if it actually has content after stripping comments/blank
# lines -- this matters because ACME_DOMAINS_FILE has a baked-in default
# (see Containerfile) that ships empty, so a bare `-e ACME_DOMAINS=...`
# override still works without also having to unset ACME_DOMAINS_FILE.
#
# A line may be a single domain, or several comma-separated domains
# (whitespace around commas is trimmed) -- the latter become SANs on one
# shared certificate instead of independent single-domain certs; see
# issue_or_renew()'s group handling below.
#
# Returns a space-separated list of "groups" (each group is one domain, or
# several joined by commas with no surrounding space) suitable for
# rebuilding the -d arguments.
# ----------------------------------------------------------------------
load_domains() {
    local result=""
    if [ -n "$ACME_DOMAINS_FILE" ] && [ -r "$ACME_DOMAINS_FILE" ]; then
        # Strip comments, trim whitespace, collapse whitespace around commas
        # (so a comma-group stays one whitespace-delimited token below),
        # ignore empty lines, join with space.
        result=$(grep -v '^#' "$ACME_DOMAINS_FILE" \
            | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
            | sed 's/[[:space:]]*,[[:space:]]*/,/g' \
            | grep -v '^$' \
            | tr '\n' ' ')
    fi
    if [ -z "$result" ] && [ -n "$ACME_DOMAINS" ]; then
        result="$ACME_DOMAINS"
    fi
    # Trim trailing space
    printf "%s" "${result%"${result##*[![:space:]]}"}"
}

# ----------------------------------------------------------------------
# Handler for SIGUSR1: reload domain list from config/env and rebuild args.
# A no-op on a passive HA host beyond updating domains_list -- the passive
# path (ha_sync_from_shared) never consults it.
# ----------------------------------------------------------------------
reload_domains_on_signal() {
    local new_list
    new_list=$(load_domains)
    if [ -z "$new_list" ] && [ "$HA_ENABLED" != "true" ]; then
        log "No domains configured after reload – idling."
        idle_forever
    fi
    domains_list="$new_list"
    log "Domains reloaded via SIGUSR1 – new list: '$new_list'"
}

# ----------------------------------------------------------------------
# Simple idle loop used when there are no domains to manage and HA is not
# enabled. Never called at all when HA_ENABLED=true, even with an empty
# domains list -- a passive host still needs to keep polling role/syncing
# certs, and an active host with nothing configured just has nothing to
# issue (harmless), not a reason to stop the loop entirely.
# ----------------------------------------------------------------------
idle_forever() {
    # Keep the daemon alive but inert so the container stays healthy.
    while true; do sleep 3600; done
}

# ----------------------------------------------------------------------
# Initialisation
# ----------------------------------------------------------------------

# Determine initial domain list.
domains_list=$(load_domains)
if [ -z "$domains_list" ]; then
    if [ "$HA_ENABLED" = "true" ]; then
        log "No domains configured, but HA_ENABLED=true -- continuing (nothing to actively issue if/when promoted; still polling role and syncing)."
    else
        log "No domains configured (ACME_DOMAINS or ACME_DOMAINS_FILE). Idling."
        idle_forever
    fi
fi

if [ -z "${PORKBUN_API_KEY:-}" ] || [ -z "${PORKBUN_SECRET_API_KEY:-}" ]; then
    if [ "$HA_ENABLED" = "true" ]; then
        log "WARNING: PORKBUN_API_KEY / PORKBUN_SECRET_API_KEY are not set -- this host can sync as passive but cannot issue if promoted to active." >&2
    else
        log "ERROR: PORKBUN_API_KEY / PORKBUN_SECRET_API_KEY are not set. Idling." >&2
        idle_forever
    fi
fi
export PORKBUN_API_KEY="${PORKBUN_API_KEY:-}"
export PORKBUN_SECRET_API_KEY="${PORKBUN_SECRET_API_KEY:-}"

# One certificate per domains-file *line* (usually one domain, so one
# certificate per domain) -- each is issued/tracked independently by
# acme.sh (keyed by its own $LE_CONFIG_HOME/<main-domain> directory) so a
# DNS-01 failure on one line (rate limit, a stale/missing DNS record, etc.)
# can't block issuance for every other line. A comma-separated line issues
# its domains together as SANs on one certificate, identified by the first
# domain in that group -- opt into that only for domains that genuinely
# need to share a cert; the default (one domain per line) stays isolated.
cert_exists_for() {
    d="$1"
    # Check for the actual signed cert file, not just the directory -- an
    # interrupted/failed --issue run (killed mid-order, a DNS-01 failure
    # after the key/CSR were already generated, etc.) leaves a directory
    # behind with a .key/.csr but no .cer, which acme.sh's own --cron
    # treats as "invalid" and silently skips forever. Checking directory
    # existence alone meant that same stale directory made us skip issuing
    # it fresh too, so the domain never got a real cert until someone
    # manually rm -rf'd the directory. -s (non-empty) also catches a
    # zero-byte truncated file.
    [ -s "$LE_CONFIG_HOME/$d/$d.cer" ] || [ -s "${LE_CONFIG_HOME}/${d}_ecc/${d}.cer" ]
}

# Logged here, before account registration below (not after), so "the
# agent is up" is observable immediately -- independent of how long (or
# whether) the network call just after this takes.
ha_start_suffix=""
[ "$HA_ENABLED" = "true" ] && ha_start_suffix=" node_id=$HA_NODE_ID"
log "starting (CA=$ACME_CA, domains='$domains_list', interval=${RENEW_INTERVAL}s, ha_enabled=$HA_ENABLED${ha_start_suffix})"

# Register an ACME account up front (idempotent; some CAs require an email).
# timeout: this is a network call with no timeout of its own -- a CA that's
# briefly unreachable (or, in a sandboxed/offline build/test environment,
# never reachable at all) would otherwise hang the agent here indefinitely.
if [ -n "$ACME_EMAIL" ]; then
    timeout 30 "$ACME_SH" --register-account --server "$ACME_CA" -m "$ACME_EMAIL" || \
        log "account registration returned non-zero or timed out (continuing)"
fi

issue_or_renew() {
    for group in $domains_list; do
        # group is one domain, or several comma-separated domains sharing
        # one certificate -- the first is the identity acme.sh tracks it
        # under, matching what --issue itself uses when given multiple -d.
        main_domain="${group%%,*}"
        if cert_exists_for "$main_domain"; then
            continue
        fi
        log "issuing certificate for: $group"
        set --
        old_ifs="$IFS"
        IFS=','
        for d in $group; do
            set -- "$@" -d "$d"
        done
        IFS="$old_ifs"
        "$ACME_SH" --issue --server "$ACME_CA" --dns dns_porkbun "$@" \
            --reloadcmd "$DEPLOY_HOOK" ${ACME_EXTRA_ARGS:-} || \
            log "issue failed for $group; will retry next cycle"
    done
    # --cron renews (across all certs issued above, in past cycles, or
    # already present before this container started) only the ones that
    # are due, and reruns each one's own stored reloadcmd.
    "$ACME_SH" --cron || log "renewal cycle returned non-zero (will retry)"

    # A push that failed when its certificate was issued is never retried by
    # acme.sh, so check that HAProxy really has each one.
    set --
    for group in $domains_list; do
        set -- "$@" "${group%%,*}"
    done
    redeploy_missing_certs "$DEPLOY_HOOK" "$@"
}

# ----------------------------------------------------------------------
# HA: role check, flap-back guard, and the active/passive cycle bodies.
# All inert (see ha_run_cycle) when HA_ENABLED=false.
# ----------------------------------------------------------------------

# Prints "active <owner>" or "passive <owner>" on stdout -- deliberately a
# single space-separated line rather than a side-effect variable, because
# this is always invoked as `x=$(ha_role)` and command substitution runs in
# a subshell: any variable this function set internally would vanish with
# that subshell and never reach the caller.
ha_role() {
    local owner=""
    if [ -r "$HA_LOCK_FILE" ]; then
        owner=$(cat "$HA_LOCK_FILE" 2>/dev/null || echo "")
    fi
    if [ -n "$owner" ]; then
        # Cache the last-seen owner (a plain file write, unaffected by the
        # subshell issue above) so a transient unreadable/empty lock file
        # next cycle doesn't flap us to a wrong guess.
        printf '%s' "$owner" > "${HA_ROLE_CACHE_FILE}.tmp" 2>/dev/null \
            && mv -f "${HA_ROLE_CACHE_FILE}.tmp" "$HA_ROLE_CACHE_FILE" 2>/dev/null || true
    else
        [ -r "$HA_ROLE_CACHE_FILE" ] && owner=$(cat "$HA_ROLE_CACHE_FILE" 2>/dev/null || echo "")
    fi
    if [ -n "$owner" ] && [ "$owner" = "$HA_NODE_ID" ]; then
        printf 'active %s' "$owner"
    else
        # Ambiguous (no lock file ever seen) or owned by the other host --
        # fail safe to passive. A missed renewal is recoverable; a
        # duplicate issuance from both hosts at once is the failure mode
        # this whole feature exists to avoid.
        printf 'passive %s' "${owner:-unknown}"
    fi
}

# Compares each domain's local cert against the shared canonical copy and
# forces a fresh reissue if the local one is older -- the flap-back case:
# this host was active before, went passive, and is now active again, but
# its OWN last-issued cert predates whatever the other host issued in the
# meantime. Sets HA_FORCED_REISSUE=1 if it removed anything, so the caller
# can skip the normal RENEW_INTERVAL pacing and issue right away instead of
# potentially waiting hours to fix it.
ha_reissue_if_stale() {
    local group main_domain shared_pem local_cer shared_end local_end shared_epoch local_epoch
    HA_FORCED_REISSUE=0
    for group in $domains_list; do
        main_domain="${group%%,*}"
        shared_pem="${HA_CERT_SYNC_DIR}/${main_domain}.pem"
        [ -s "$shared_pem" ] || continue

        local_cer=""
        [ -s "${LE_CONFIG_HOME}/${main_domain}/${main_domain}.cer" ] && \
            local_cer="${LE_CONFIG_HOME}/${main_domain}/${main_domain}.cer"
        [ -z "$local_cer" ] && [ -s "${LE_CONFIG_HOME}/${main_domain}_ecc/${main_domain}.cer" ] && \
            local_cer="${LE_CONFIG_HOME}/${main_domain}_ecc/${main_domain}.cer"
        # No local cert at all yet -- issue_or_renew()/cert_exists_for()
        # already handle "never issued", nothing to compare here.
        [ -n "$local_cer" ] || continue

        shared_end=$(openssl x509 -enddate -noout -in "$shared_pem" 2>/dev/null | cut -d= -f2) || continue
        local_end=$(openssl x509 -enddate -noout -in "$local_cer" 2>/dev/null | cut -d= -f2) || continue
        [ -n "$shared_end" ] && [ -n "$local_end" ] || continue

        shared_epoch=$(date -d "$shared_end" +%s 2>/dev/null) || continue
        local_epoch=$(date -d "$local_end" +%s 2>/dev/null) || continue

        if [ "$local_epoch" -lt "$shared_epoch" ]; then
            log "HA: local cert for $main_domain is older than the shared canonical copy (flap-back?) -- forcing reissue"
            rm -rf "${LE_CONFIG_HOME:?}/${main_domain}" "${LE_CONFIG_HOME:?}/${main_domain}_ecc"
            HA_FORCED_REISSUE=1
        fi
    done
}

# Passive side: pull any cert from the shared mount that we don't already
# have locally (by content, via checksum -- not mtime, since that's being
# compared across two hosts/a NAS and clock skew makes it unreliable) and
# push it into our own local Data Plane API storage. Never calls acme.sh at
# all -- this host issues nothing while passive.
ha_sync_from_shared() {
    local shared_pem cert_name state_file new_sum old_sum
    if [ ! -d "$HA_CERT_SYNC_DIR" ]; then
        log "HA passive: $HA_CERT_SYNC_DIR unavailable (NAS down?) -- skipping this cycle"
        return 0
    fi
    # `set -f` (noglob) is active for the whole script -- see the top of
    # this file, it's what keeps a wildcard domain like *.example.com from
    # glob-expanding when building -d arguments -- but this loop needs real
    # pathname expansion to enumerate *.pem files, so re-enable it locally.
    set +f
    for shared_pem in "$HA_CERT_SYNC_DIR"/*.pem; do
        [ -e "$shared_pem" ] || continue
        cert_name=$(basename "$shared_pem")
        state_file="${HA_SYNC_STATE_DIR}/${cert_name}.sha256"
        new_sum=$(sha256sum "$shared_pem" 2>/dev/null | awk '{print $1}') || continue
        [ -n "$new_sum" ] || continue
        old_sum=""
        [ -r "$state_file" ] && old_sum=$(cat "$state_file" 2>/dev/null || echo "")
        [ "$new_sum" = "$old_sum" ] && continue
        if dataplane_push_pem "$cert_name" "$shared_pem"; then
            printf '%s' "$new_sum" > "${state_file}.tmp" 2>/dev/null \
                && mv -f "${state_file}.tmp" "$state_file" 2>/dev/null || true
        else
            log "HA passive: push of $cert_name failed; will retry next cycle"
        fi
    done
    set -f
}

# The single entry point the main loop and the initial run both call.
# HA_ENABLED=false: identical to calling issue_or_renew() directly, every
# tick -- today's exact behavior, unchanged.
last_issue_epoch=0
ha_run_cycle() {
    if [ "$HA_ENABLED" != "true" ]; then
        issue_or_renew
        return 0
    fi

    local ha_status role owner now
    ha_status=$(ha_role)
    role="${ha_status%% *}"
    owner="${ha_status#* }"

    if [ "$role" = "active" ]; then
        ha_reissue_if_stale
        now=$(date +%s)
        if [ "$HA_FORCED_REISSUE" = "1" ] || [ $((now - last_issue_epoch)) -ge "$RENEW_INTERVAL" ]; then
            issue_or_renew
            last_issue_epoch="$now"
        fi
    else
        log "HA passive (active node: $owner) -- syncing from shared mount"
        ha_sync_from_shared
    fi
}

# Install signal handler for hot-reload of domain list.
trap 'reload_domains_on_signal' USR1

# Perform an initial issuance/renewal (or, in HA mode, an initial role
# check) right away.
ha_run_cycle

# Initialise the last modification time for the domain file (if used).
if [ -n "$ACME_DOMAINS_FILE" ] && [ -r "$ACME_DOMAINS_FILE" ]; then
    last_mtime=$(stat -c %Y "$ACME_DOMAINS_FILE" 2>/dev/null || echo 0)
else
    last_mtime=0
fi

# ----------------------------------------------------------------------
# Main loop:
#   * Sleep for the renewal interval (or the shorter HA_POLL_INTERVAL, when
#     HA is enabled, so role changes and passive sync happen promptly).
#   * If a domain file is configured, check its modification time.
#   * If the file changed, reload the list and rebuild the -d arguments.
#   * Then run one HA-aware cycle (or a plain renewal check, HA disabled).
#   * SIGUSR1 can also trigger a domain-list reload at any time.
# ----------------------------------------------------------------------
loop_interval="$RENEW_INTERVAL"
[ "$HA_ENABLED" = "true" ] && loop_interval="$HA_POLL_INTERVAL"

while true; do
    sleep "$loop_interval"

    # If we are using a domain file, poll its modification time.
    if [ -n "$ACME_DOMAINS_FILE" ] && [ -r "$ACME_DOMAINS_FILE" ]; then
        current_mtime=$(stat -c %Y "$ACME_DOMAINS_FILE" 2>/dev/null || echo 0)
        if [ "$current_mtime" -ne "$last_mtime" ]; then
            # File changed – reload the list.
            domains_list=$(load_domains)
            if [ -z "$domains_list" ] && [ "$HA_ENABLED" != "true" ]; then
                log "Domain file now empty – idling until domains are added."
                idle_forever
            fi
            last_mtime="$current_mtime"
            log "Domains file changed (mtime) – new list: '$domains_list'"
        fi
    fi

    # Perform the renewal/issuance (or HA role/sync) check.
    ha_run_cycle
done
