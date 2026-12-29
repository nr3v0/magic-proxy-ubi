# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

**Magic Proxy UBI** — a container image build for **HAProxy 3.3 (AWS-LC TLS) + HAProxy Data Plane API on UBI 10**, designed to run unprivileged (non-root) as a standalone container, e.g. a drop-in replacement for the pfSense HAProxy package. There is no application code — the "source" is a `Containerfile`, shell entrypoints, and HAProxy/Data Plane API configuration. All build artifacts live under `ubi10/`.

## Build, lint, and test

Use the root `Makefile` (it invokes podman with the correct build context and `--format docker`, which OCI format silently drops the `HEALTHCHECK` from):

```bash
make build   # podman build --format docker -f ubi10/Containerfile -t magic-proxy-ubi:latest ubi10
make lint    # sh -n over ubi10/scripts/*.sh
make test    # build, then boot a container with dummy ACME creds/domains, assert the agent starts, tear down
make clean   # remove test-only artefacts (ubi10/test-dummy-domains.txt, ubi10/test-acme-data/)
```

`ubi10/conf.d/` holds only the tracked demo frontend/backend config (`10-frontends.cfg`/`20-backends.cfg`) and is baked into the image as-is — no staging step. Real per-deployment config lives in a separate, private repo, [`magic-proxy-config`](https://github.com/therevoman/magic-proxy-config) (cloned as a sibling of this repo, e.g. `/opt/ocp4/git/magic-proxy-config`; see "Real config lives in a separate repo" below) and is applied at runtime by **mounting it over the image's `/etc/haproxy/conf.d/`**, which is declared `VOLUME`d in the Containerfile specifically so that mount masks the baked-in demo:

```bash
podman run --rm -v $(pwd)/../magic-proxy-config/environments/prod/conf.d:/etc/haproxy/conf.d:Z \
  -p 80:80 -p 443:443 -p 8444:8444 -p 6443:6443 -p 22623:22623 -p 8404:8404 -p 5555:5555 \
  magic-proxy-ubi:latest
```

Run locally with the baked-in demo instead (no mount):

```bash
podman run --rm -p 80:80 -p 443:443 -p 8404:8404 -p 5555:5555 magic-proxy-ubi:latest
```

Exposed ports: `80` (http), `443` (https, TLS-terminating), `8444` (https, SNI-passthrough — only meaningful with the real config mounted, see below), `6443`/`22623` (OpenShift api-server/machine-config-server passthrough, same caveat), `8404` (stats), `5555` (Data Plane API). `80`/`443` are privileged ports; the `haproxy` binary carries the `cap_net_bind_service` file capability (set via `setcap` in the Containerfile) so it can bind them while still running as uid 1001 — this is already part of Docker's/Podman's default container capability set, so no `--cap-add` is normally needed at `run` time (see `ubi10/Containerfile`'s final-stage `RUN` block).

`.github/workflows/ci.yml` runs on push/PR: a `lint` job (`sh -n` plus ShellCheck, `severity: error`, over `ubi10/scripts`) and a `build` job (image build, `haproxy -c` config check inside the image, then a smoke test that curls `/stats` until it's up). There's no application test suite beyond that — correctness is verified by `haproxy -c` (run by the entrypoints and `haproxy-reload.sh` before every (re)start) and the CI smoke test.

## Architecture

### Single-stage Containerfile (`ubi10/Containerfile`), built on `ubi10/ubi-minimal`
- `haproxy-awslc` isn't in any UBI repo, so the build imports the HAProxyTech community GPG key (`rpm --import`) and writes a `.repo` file pointing at their RHEL repo directly against this image's own rpmdb, then `microdnf install`s it alongside the Data Plane API RPM. The `ENV HAPROXY_*_DIR` block is the source of truth for every path the image uses.
- **This used to be a two-stage build** (a separate `ubi10/ubi` builder stage installed `haproxy-awslc` into an empty `--installroot`, then the final stage `COPY --from=builder`'d the whole result in before re-installing it anyway). That was removed: an empty `--installroot` has to bootstrap an entire base OS from scratch to satisfy `haproxy-awslc`'s dependencies, and copying that whole thing in added ~270MB of duplicate base-system files that the final stage's own `ubi-minimal` base already provided equivalents of — `haproxy-awslc`'s only real *new* dependency is `awslc-libs`. Collapsing to one stage dropped the image from ~459MB to ~245MB with no functional change (verified: `haproxy -v`, `rpm -q haproxy-awslc awslc-libs`, `make test`, and a live boot all still pass).
- **Non-root / any-UID support is enforced in the Dockerfile, not at runtime:** writable dirs are `chgrp -R 0` + `chmod -R g=u` (group root, group mirrors owner perms) with the setgid bit on directories. When adding a new writable path, add it to all three of the `mkdir`/`chgrp`/`chmod` lists or it will break under a random UID.
- `Containerfile.orig` (older single-stage, plain `microdnf install haproxy`) and `Containerfile.partial` are earlier iterations kept for reference; `Containerfile` is the live one.

### Scripts (`ubi10/scripts/`)
- **`container-entrypoint-dataplane.sh`** is the `ENTRYPOINT`. It supervises the processes in one container: starts `haproxy -W -db` in the background, waits for the admin socket + pidfile to appear, then starts `dataplaneapi`, and (when `ACME_ENABLED=true`) launches the ACME agent. It installs a `TERM`/`INT` trap that tears them down, and `wait -n`s on **haproxy + dataplaneapi only** so the container exits if either of those dies. It also honors `CMD`/`podman run` overrides: leading-`-` args (the default `CMD`) are HAProxy flags; a non-`haproxy` first arg (e.g. `sh`) is `exec`'d verbatim, bypassing supervision.
- **`acme-agent.sh`** is the optional DNS-01 cert agent (background daemon). It drives `acme.sh --dns dns_porkbun` to issue/renew certs for domains specified either by `ACME_DOMAINS` (space-separated list) or `ACME_DOMAINS_FILE` (one entry per line, lines starting with # ignored) — **`ACME_DOMAINS_FILE` defaults to `/etc/haproxy/acme/acme_domains.txt`** (baked in from `ubi10/acme/acme_domains.txt`, ships with every line commented out, so `ACME_ENABLED=true` alone is a safe no-op). `load_domains()` only lets the file win when it actually has content after stripping comments/blanks — otherwise it falls back to `ACME_DOMAINS` — specifically so the default empty file doesn't silently shadow a bare `-e ACME_DOMAINS=...` override; don't revert that fallback without re-checking that case. **Each line is one certificate by default** (issued/renewed independently, so one line's DNS-01 failure can't block the rest) **unless the line lists several comma-separated domains**, in which case those become SANs on one shared certificate, identified by the first domain in the group (`issue_or_renew()`'s `main_domain="${group%%,*}"`) — `tools/check-acme-domains.py`'s `load_domains()` also splits on commas so drift-checking still works per individual hostname regardless of grouping. It loops every `ACME_RENEW_INTERVAL`. It is deliberately self-healing and NOT in the `wait -n` set — its death must not kill the container. Config/account/cert state lives in `LE_CONFIG_HOME=/etc/haproxy/acme`, which **must be a persistent volume** or every restart re-issues and hits Let's Encrypt rate limits. **The domain list is entirely independent of `conf.d/`** — the script never reads `haproxy.cfg`/`conf.d/` at all. This is intentional, not a gap: a `conf.d/` can use loose Host fragments (`-m beg`/`-m sub`) rather than full names, so a domains list can't always be derived from it — see `tools/check-acme-domains.py` below for keeping the two in sync by hand instead of trying to eliminate the human step. **Optional HA mode** (`HA_ENABLED=true`, for running two instances behind a floating VIP — see `examples/ha/`): only the currently-active host (per `HA_LOCK_FILE`, a lock file a keepalived `notify_master` hook manages on a shared mount — keepalived itself runs entirely outside this container) issues/renews certs and publishes each result to `HA_CERT_SYNC_DIR` on that same shared mount (`ha_publish_pem()` in `acme-dataplane-lib.sh`, called from `acme-deploy-dataplane.sh`); the passive host never calls `acme.sh` at all — it syncs published certs into its own local Data Plane API storage instead (`ha_sync_from_shared()`, diffed by checksum, not mtime, since mtimes are being compared across two hosts/a NAS). Each host keeps its own independent `acme.sh` account/state; only the final signed certs are shared. `ha_role()` fails safe to passive on an ambiguous/unreadable lock file (a missed renewal is recoverable, a duplicate issuance from both hosts at once is the failure mode this exists to avoid). `ha_reissue_if_stale()` guards the flap-back case — a host promoted back to active whose own last-issued cert predates whatever the other host issued in the meantime forces a fresh reissue rather than silently re-serving something older (accepted tradeoff, not a bug: failover is a real reissue, not a seamless continuation of the previous active host's cert lineage). Every new code path here is gated by `HA_ENABLED` (default `false`) and degenerates to the pre-HA behavior exactly when it's off — including the three `idle_forever()` call sites for an empty domain list, which must NOT idle when HA is enabled (a passive host with nothing to issue still needs to keep polling/syncing).
- **`acme-dataplane-lib.sh`** holds `dataplane_push_pem()` (the actual Data Plane API PUT/POST, extracted so both `acme-deploy-dataplane.sh` and `acme-agent.sh`'s passive-sync path can reuse it) and `ha_publish_pem()` (atomic copy to `HA_CERT_SYNC_DIR`, no-op when HA is disabled). Sourced by both — since `acme-agent.sh` sources it into a long-lived daemon while `acme-deploy-dataplane.sh` is a short-lived per-reload subprocess, every function here uses `return` (never `exit`) and never sets a `trap ... EXIT`; either would misbehave once sourced into a process that outlives a single call. Don't reintroduce `exit`/traps here even though the equivalent code in `acme-deploy-dataplane.sh` itself uses both safely (that script really is short-lived).
- **`acme-deploy-dataplane.sh`** is acme.sh's `--reloadcmd`: it concatenates fullchain+key into a PEM and pushes it to the Data Plane API SSL storage (`PUT .../storage/ssl_certificates/{name}?force_reload=true`, falling back to `POST` on 404), which writes it into `ssl_certs_dir` (= the certs dir the `fe_https` bind loads) and triggers a hitless reload.
- **`haproxy-reload.sh`** is invoked *by the Data Plane API* (see `dataplaneapi.yaml` `reload_cmd`/`restart_cmd`). It runs `haproxy -c` then `kill -USR2 $(cat pidfile)` for a hitless reload. The Data Plane API edits config and calls this rather than restarting the container.

### Config model
HAProxy has no in-file `include`; the image passes multiple `-f` arguments instead. `CMD` is `-f /etc/haproxy/haproxy.cfg -f /etc/haproxy/conf.d/`, so `conf.d/*.cfg` fragments are merged in lexical order (`10-frontends.cfg`, `20-backends.cfg`, ...).
- `haproxy.cfg` — `global`/`defaults` plus the `userlist dataplaneapi` that authenticates the API (default creds `admin`/`change-me` — change before any real use).
- `conf.d/` — frontends and backends, split by numeric prefix.
- `dataplaneapi.yaml` — Data Plane API config; its `transaction_dir`/`maps_dir`/`certs_dir` paths must line up with the `HAPROXY_*_DIR` env vars and the dirs created in the Containerfile.

### Volumes
The Containerfile declares 8 `VOLUME`s: `conf.d`, `certs`, `acme`, `spoe`, `dataplane-storage`, `maps`, `backups`, `ha-sync` (all under `/etc/haproxy/`), each matching a `HAPROXY_*_DIR` ENV and (except `ha-sync`, which the Data Plane API never touches) a `dataplaneapi.yaml` `resources:`/`transaction:` key — see the comment above the `VOLUME` line in `ubi10/Containerfile` and the table in README.md's "Volume & Persistence Guidance" for what each holds and when to mount it. Without an explicit mount, Docker/Podman still pre-populate a fresh anonymous volume from the image's baked-in content on first run (so the demo and the bootstrap cert work with zero `-v` flags), but that state doesn't survive the container being removed and recreated. `conf.d` is the odd one out — mounting it *replaces* content (the demo vs. the real config in `magic-proxy-config`, see below); the other seven are additive runtime state that should be layered on top of whatever `conf.d` you're running. `ha-sync` is additionally the odd one out among *those* — it's the only one meant to be shared across two hosts (an NFS mount from a NAS, typically), not just persisted locally; see `examples/ha/` and the HA note under `acme-agent.sh` above. When adding a new writable path that needs the same treatment, add it to the Containerfile's `mkdir`/`chgrp`/`chmod` lists (see "Single-stage Containerfile" above) *and* to the `VOLUME` line.

### `haproxy.cfg.pfsense` (repo root, gitignored)
A large auto-generated config exported from a pfSense HAProxy package. It is a **reference/source** for porting real frontends, backends, and ACLs into the `conf.d/` layout — not consumed by the build. It contains hashed user credentials; kept local only, never committed.

### Real config lives in a separate repo, generated and mounted, not baked
The real config is in the private [`magic-proxy-config`](https://github.com/therevoman/magic-proxy-config) repo (`environments/<env>/`, cloned as a sibling of this one). It started as a port of `haproxy.cfg.pfsense`. It never goes through the Containerfile: `conf.d/` is bind-mounted over `/etc/haproxy/conf.d/` at runtime, which keeps real topology out of every image.

- **Most of it is generated.** `apps.yaml` and `clusters.yaml` are the source; `make generate` there writes `conf.d/zz-generated.cfg`. Edit the source, not that file, then follow that repo's README: `make check` tests the routing, `make deploy` deploys and verifies it. About ten special-case files are hand-written. See that repo's README and `docs/config-generator-design.md`.
- **Two HTTPS patterns, kept apart**: apps end TLS at the proxy (`fe_https_term`, `mode http`). OpenShift clusters end their own TLS, so `fe_https_passthrough` (`mode tcp`) forwards them by SNI without decrypting. Terminating a passthrough cluster would break it, because its certificate isn't in `/etc/haproxy/certs/`.
- **`fe_openshift_api` (`:6443`) and `fe_machine_config_server` (`:22623`)** are SNI passthrough too, hence those ports in the Containerfile's `EXPOSE`.
- **`fe_stats` on `:8404` must exist in any mounted config.** The image's `HEALTHCHECK` curls `127.0.0.1:8404/stats`; without it the container is reported unhealthy even though HAProxy is fine.
- **Mount `conf.d/` as a directory**, not file by file, so it replaces the demo. Loaded together, both try to bind `*:80`/`*:443`.

### Config checkers (`tools/`)
Local dev tools, not part of the image. Tests are in `tools/test_checkers.py` and run with `make lint`.

- **`check-acme-domains.py`** (`make check-acme-domains ACME_DOMAINS_FILE=../magic-proxy-config/environments/prod/revoweb_domains.txt`) compares an `ACME_DOMAINS_FILE` with the Host rules of every TLS-terminating frontend (`bind ... ssl`) in `FRONTEND`, which defaults to `zz-generated.cfg` in the config repo. It reports certificates nobody routes to, and hosts without a certificate. Every exact (`-m str`) host needs one; `*.example.com` covers one extra label. Exit 0 = clean, 1 = drift, 2 = usage error or no routes found.
- **`check-conf-routing.py`** (`make check-routing CONF_DIR=...`) finds rules hidden by an earlier rule, and auth ACLs that are never enforced. It prints how many host rules it checked and skipped: if the config's syntax changes, make sure that number still looks right.

### `examples/` — Quadlet systemd deployment
`magic-proxy.container` + `magic-proxy.service` are a Podman Quadlet unit for running the image as a systemd service (rootful), paired with `acme.env.example` and `domains.txt.example` as templates for the real env/domains files (which live in `magic-proxy-config`, not this repo). This is the documented production deployment path (see README.md "Running as a systemd service"); update these examples if entrypoint env vars or volume paths change. A real Quadlet deployment should also add a `Volume=` line mounting the real `conf.d/` (wherever it's deployed — see `magic-proxy-config`) over `/etc/haproxy/conf.d/`, same as the `podman run -v` form above.

### `examples/ha/` — two instances behind a floating VIP
keepalived config/notify-script templates and a QNAP Compose sidecar for running `magic-proxy-ubi` on two hosts with active/passive cert sync (`HA_ENABLED=true`, see the `acme-agent.sh` note above). keepalived itself is never bundled into this image — see the top of `examples/ha/README.md` for why (privilege: VRRP needs `CAP_NET_ADMIN`/`CAP_NET_RAW`, which would undermine this image's whole minimal-privilege design). On a real Linux host (e.g. a RHEL box), install keepalived *natively* (`dnf install keepalived`) rather than as a container — simpler, standard RPM paths, no third-party container-image guesswork; the container sidecar (`keepalived-qnap-compose.yml`) is only for platforms without a native package manager, like QNAP. `keepalived.conf.example` is deliberately `state BACKUP` on every host (never a hardcoded `MASTER`) with `unicast_peer` (not VRRP's multicast default, which consumer NAS/switch network stacks handle inconsistently).

## Conventions
- Keep all path definitions centralized in the Containerfile `ENV` block and reference them; don't hardcode divergent paths in scripts or yaml.
- Any new writable directory must be group-0 / `g=u` to stay arbitrary-UID safe.
- Validate config changes with `haproxy -c -f haproxy.cfg -f conf.d/` before assuming a build/reload will succeed.
