# High Availability: two instances behind a floating VIP

This sets up `magic-proxy-ubi` on two hosts (a QNAP NAS and a second host,
e.g. `ms01`) behind one floating VIP, with **identical certificates on
both hosts at all times**. See `CLAUDE.md`'s HA section for the full design
rationale; this doc is the concrete "how do I actually set this up" guide.

## Architecture at a glance

- **keepalived manages the VIP** (`192.0.2.10` in the examples here, a
  documentation-only address -- substitute your own) —
  running as its own process/container on each host, entirely separate
  from `magic-proxy-ubi`. It needs `CAP_NET_ADMIN`/`CAP_NET_RAW` to move
  the VIP and send VRRP packets, which would undermine this image's
  minimal-privilege design (rootless, one narrow file capability) if
  bundled in — see `CLAUDE.md` for the full reasoning.
- **Both `magic-proxy-ubi` containers use plain NAT/bridge networking**
  with published ports (`examples/magic-proxy.container`,
  `examples/qnap/docker-compose.yml`) — no macvlan, no host networking for
  the proxy itself. Only the keepalived sidecar needs host networking.
- **Only the currently-active host issues/renews certs.** A shared mount
  (NFS from the NAS) holds a lock file naming the active host and the
  canonical copies of every issued cert. The passive host never calls
  `acme.sh` at all — it just syncs certs from the shared mount into its own
  local Data Plane API storage. Each host keeps its own independent
  `acme.sh` account/state; only the final signed certs are shared.
- **Accepted tradeoffs** (already decided, not open questions):
  - A NAS outage pauses cert *sync/renewal* only — HAProxy on both hosts
    keeps serving whatever cert it already has loaded locally regardless.
  - Failover triggers a real reissue on the newly-promoted host if its own
    last-issued cert is older than the shared canonical one (a flap-back
    guard), not a seamless continuation of the previous active host's
    cert lineage.

## Prerequisites

1. **An NFS export from the NAS** covering one shared directory (e.g.
   `/share/Container/magic-proxy-ubi/ha-sync` on QNAP) — Container Station
   → NAS-wide NFS service, or the equivalent on your NAS. This is the
   `HA_CERT_SYNC_DIR`/`HA_LOCK_FILE` backing store both hosts read/write.
2. Both hosts need real Porkbun credentials configured regardless of which
   is currently active — either can be promoted at any time and must be
   ready to issue immediately.
3. Pick a unique `HA_NODE_ID` per host (e.g. `qnap` / `ms01`) — it must
   match exactly between each `magic-proxy-ubi` container's own
   `HA_NODE_ID` and what that host's keepalived `notify-master.sh` writes.

## On the NAS (QNAP)

1. Create the shared NFS-exported directory and the local `ha/` subfolder
   for keepalived's config, alongside the existing `conf.d/`/`acme/`/etc.
   folders from `examples/qnap/README.md`:
   ```bash
   mkdir -p /share/Container/magic-proxy-ubi/ha-sync/certs
   mkdir -p /share/Container/magic-proxy-ubi/ha
   chmod -R 777 /share/Container/magic-proxy-ubi/ha-sync   # or chown -R 1001:0, see examples/qnap/README.md's Permissions section
   ```
2. Copy `examples/ha/keepalived.conf.example` to
   `/share/Container/magic-proxy-ubi/ha/keepalived.conf` and fill in the
   `<PLACEHOLDER>`s for *this* host (its own IP/interface, the other
   host's IP, a priority, a shared VRRP password). Copy
   `notify-master.sh`/`notify-backup.sh` alongside it.
3. Uncomment the `HA_*` environment variables and the `ha-sync` volume
   mount in `examples/qnap/docker-compose.yml`, set `HA_NODE_ID: qnap`
   (or whatever you picked), and import/update the Compose application as
   usual.
4. Import `examples/ha/keepalived-qnap-compose.yml` as a second
   application (or merge it into the same one) — this is the keepalived
   sidecar. **Verify the config mount path against whichever
   keepalived image/tag you actually use** — it varies between images and
   the path shown is illustrative, not verified against a pinned version.

## On MS-01 (or any real Linux host)

Since this is a full host with a real package manager, install keepalived
**natively** rather than as a container — simpler, standard RPM paths, no
third-party container-image guesswork:

```bash
sudo dnf install keepalived
sudo cp keepalived.conf.example /etc/keepalived/keepalived.conf   # fill in <PLACEHOLDER>s for this host
sudo cp notify-master.sh notify-backup.sh /usr/local/bin/
sudo chmod 755 /usr/local/bin/notify-master.sh /usr/local/bin/notify-backup.sh

# Mount the NAS's NFS export (add to /etc/fstab for persistence):
sudo mount -t nfs <NAS_IP>:/share/Container/magic-proxy-ubi/ha-sync /mnt/ha-sync

# HA_NODE_ID/HA_LOCK_FILE need to be in the environment keepalived's
# notify scripts run under -- add them to keepalived's own systemd drop-in:
sudo systemctl edit keepalived
#   [Service]
#   Environment=HA_NODE_ID=ms01
#   Environment=HA_LOCK_FILE=/mnt/ha-sync/active-node

sudo systemctl enable --now keepalived
```

Then uncomment the `HA_*` vars and the `ha-sync` `Volume=` line in
`examples/magic-proxy.container` (pointing at `/mnt/ha-sync`, the NFS
mount from above), set `HA_NODE_ID=ms01`, and `systemctl daemon-reload &&
systemctl restart magic-proxy`.

## Verifying it

```bash
# On whichever host is currently active:
podman/docker logs magic-proxy 2>&1 | grep -i "issuing certificate"
# On the passive host, you should instead see:
podman/docker logs magic-proxy 2>&1 | grep -i "HA passive"

# Confirm the VIP is actually reachable and answering:
curl -sk https://192.0.2.10/ -o /dev/null -w '%{http_code}\n'
```

To test failover: stop the currently-active host's `magic-proxy-ubi`
container (or take the whole host down). `vrrp_script`'s health check
(`curl http://127.0.0.1:8404/stats`) should fail within a few seconds,
keepalived should move the VIP to the other host, and that host's
`notify-master.sh` should claim the lock — confirm with the log greps
above.
