# Handoff

This repo is public. Real topology, deploy notes and findings about the
live deployment live in the private `magic-proxy-config` repo (its
`HANDOFF.md` and `FINDINGS.md`).

## Goal

Container image for HAProxy 3.3 (AWS-LC) + Data Plane API + acme.sh on
UBI 10, run unprivileged as a drop-in replacement for the pfSense HAProxy
package.

## Current state (2026-12-29)

- `main` at the merge of PR #5. Released v0.8.3 (`:v0.8.3` and `:latest`,
  same digest) to `quay.openshift.works/nrevo/magic-proxy-ubi`; git tags
  `v0.7.0`–`v0.8.3` pushed. The production host runs v0.8.3, deployed
  with `make nas-update-image` (its first full stop/run, healthy in 11s).
- Merged this session: HA cert-sync (PR #2, `HA_ENABLED`, off by default),
  `make nas-update-image` + `make help` (PR #3), this file (PR #4), and
  the v0.8.3 release (PR #5, a rebuild with no source changes).

- The real config is now generated in `magic-proxy-config`. The two checkers in
  `tools/` were updated to read it. Before that, `check-routing` reported OK
  after skipping most of the generated file.

## In progress

Unreleased on `main` once merged: the ACME agent retries certificate pushes that
failed (`redeploy_missing_certs()`, `make test-certs`). Next: release v0.8.4 and
deploy it.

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
- Open design problems are tracked in `DESIGN-FLAWS.md` (2, 6, 7, 11).

## Reviews

No repo review recorded yet.

## How to resume

- `make help` lists targets. Release: bump `VERSION`, `make release`,
  `git tag vX.Y.Z && git push --tags`.
- Deploy to the host: `cp nas.env.example nas.env` (set `NAS_HOST`), then
  `make nas-update-image`; roll back with `NAS_IMAGE=<previous image id>`.
- Leftover branches not merged or reviewed this session:
  `feature/acme-san-support`, `feature/acme-stale-cert-fix`, local `dev`.
