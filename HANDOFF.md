# Handoff

This repo is public. Real topology, deploy notes and findings about the
live deployment live in the private `magic-proxy-config` repo (its
`HANDOFF.md` and `FINDINGS.md`).

## Goal

Container image for HAProxy 3.3 (AWS-LC) + Data Plane API + acme.sh on
UBI 10, run unprivileged as a drop-in replacement for the pfSense HAProxy
package.

## Current state (2026-12-29)

- Released v0.8.4 (`:v0.8.4` and `:latest`, same digest) to
  `quay.openshift.works/nrevo/magic-proxy-ubi`: the ACME agent retries
  certificate pushes that failed (PR #10), HAProxy 3.3.21, awslc-libs 3.6.0 and
  UBI updates. Which version the production host runs is recorded in
  `magic-proxy-config`'s `HANDOFF.md`.
- The real config is now generated in `magic-proxy-config`. The two checkers in
  `tools/` were updated to read it. Before that, `check-routing` reported OK
  after skipping most of the generated file.

## In progress

`haproxy-reload.sh` now reports failure when HAProxy keeps the old config, so a
certificate push that didn't take effect is logged as an error
(`make test-reload`). Merged or not, it needs an image release to take effect.
Known limit: the pushed file stays in the certificate folder, so
`redeploy_missing_certs()` doesn't push it again; the next good reload loads it.

## Waiting on owner

Nothing.

## Vulnerability scan

v0.8.2 and v0.8.3 (checked 2026-12-08 via the registry's scanner): 131
packages each, identical package versions, 0 known vulnerabilities. `haproxy-awslc` and `awslc-libs` come from the
HAProxy Technologies repo, which the scanner most likely has no advisory
data for, so "0" there means "not covered", not "verified clean".

## Reminders

None recorded.

## Decisions

- Never reuse a release tag: an unchanged rebuild still gets a new
  version (v0.8.1 → v0.8.2).
- Real IPs, hostnames and ssh aliases stay out of this repo. Docs and
  examples use `192.0.2.10`; deploy targets read the host from a
  gitignored `nas.env` and run scripts from `magic-proxy-config`.
- PRs are merged with merge commits so release tags stay on `main`.
- `make` with no target still builds (`.DEFAULT_GOAL := build`).
- Open design problems are tracked in `DESIGN-FLAWS.md` (2, 7, 11).

## Reviews

No repo review recorded yet.

## How to resume

- `make help` lists targets. Release: bump `VERSION`, `make release`,
  `git tag vX.Y.Z && git push --tags`.
- Deploy to the host: `cp nas.env.example nas.env` (set `NAS_HOST`), then
  `make nas-update-image`; roll back with `NAS_IMAGE=<previous image id>`.
- Leftover branches not merged or reviewed this session:
  `feature/acme-san-support`, `feature/acme-stale-cert-fix`, local `dev`.
