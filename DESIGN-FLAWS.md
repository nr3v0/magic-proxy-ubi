# Design & execution flaws backlog

Flaws identified in a 2026-10-29 critique session, kept separate from
day-to-day bugs because fixing them means changing how the config/process is
structured, not just editing a value. Split into two groups as in the
original critique: [Design flaws](#design-flaws) (the config/architecture
itself) and [Execution/operational flaws](#executionoperational-flaws) (how
changes get built, deployed, and watched). Each has a proposed solution and,
where relevant, a different way to accomplish the same goal. Check off the
box when it's actually resolved (not just worked around).

## Design flaws

## 1. ACL-ordering fragility is a whole bug class, not a one-off

- [x] **Done** (2026-12-29): `magic-proxy-config` generates its routing
      from data files. Hosts match exactly and clusters match a domain plus
      names below it. The generator rejects duplicates and overlaps, so rule
      order no longer matters. The text below describes the old hand-written
      config.

`11-fe-https-term.cfg` routes ~50 apps through sequential
`acl ... -m beg/sub/end` + `use_backend ... if` chains where correctness
depends entirely on definition order. An audit found a real bug
(`plextank.*` silently swallowed by `plex-acl`, since `plex-acl`'s
`use_backend` was evaluated first and its prefix pattern also matches
`plextank*`) and a dead ACL (`ospi-acl` had a stray criterion copy-pasted
from `sprinklers-acl`'s own definition that could never fire). Both were
fixed by hand; with ~50 apps today, each new one added by copy-paste
increases the chance of another shadow/collision, and nothing short of a
full manual audit caught it.

**Mitigation already in place:** `tools/check-conf-routing.py` (added
2026-10-29) detects both exact bug shapes and runs via `make check-routing
CONF_DIR=prod/conf.d` locally, plus a `make lint`/CI smoke test against the
tracked demo config. This catches *recurrences* of the same bug shape — it
does not remove the structural fragility that makes the bug shape possible
in the first place.

**Proposed solution:** replace the ordered ACL+`use_backend` chain with
HAProxy `map` files (`hdr(host),-i -f /etc/haproxy/maps/hosts.map ->
use_backend %[...]`). A single hostname→backend lookup table replaces
~140 lines of ordered ACLs with one unordered, O(1) lookup — collisions
become a map-file duplicate-key error you can lint for, not a silent
routing bug. This is the single highest-leverage fix available for this
flaw.

**Bigger-picture alternative:** a label-driven, declarative reverse proxy
(Traefik, or Caddy for the simpler apps) structurally eliminates this bug
class, since each backend/service declares its own routing rule
independently — there's no single ordered file where rule N can shadow rule
N+1. Traefik also supports TCP routers with SNI matching, so the
SNI-passthrough OpenShift-cluster path is replaceable too. That's a real
rewrite, not a tweak, and HAProxy's maturity/performance for this much
custom TCP-passthrough logic is arguably still the better fit — recommended
framing: **keep HAProxy, stop hand-writing the routing table** (map files or
generated `conf.d/`, see #4) rather than replace the platform.

## 2. The HA design has an unresolved architectural conflict

- [ ] **Open** (no progress; flagged, not resolved)

The `feature/ha-cert-sync` branch (keepalived + HA-aware `acme-agent.sh`) has
been sitting uncommitted since September. It was never wired up because
floating a VRRP VIP on the host's real interface while the container
independently holds the same IP via macvlan reproduces the exact
duplicate-IP/ARP conflict that caused a real outage this session (a
decommissioned pfSense box still holding the proxy's IP). Months of code
exist for a feature whose core networking model doesn't actually work yet.

**Proposed solution:** pick one of these before investing more in the HA
branch:
  - (a) scope the keepalived-managed VIP to non-80/443 ports only, or
  - (b) disable/rebind QNAP's `qthttpd` off 80/443 so the host can fully own
    those ports, or
  - (c) have `notify_master`/`notify_backup` rewrite NAT/forwarding rules to
    the active container's own distinct IP instead of true host networking.

Right now the branch looks done but isn't — it's dead weight until this is
decided.

## 3. Timeout/health-check values are copy-pasted per-backend, not categorized

- [x] **Done** (2026-12-29): generated backends inherit from three named
      `defaults` profiles (`web`, `long`, `tcp-long`) and share default
      health-check intervals. A few hand-written special cases still set
      their own.

The same "30s timeout kills long transfers" bug was fixed three separate
times in one session (OpenShift control plane, then Quay large-layer
pushes, then `11-fe-https-term.cfg`'s shared client timeout) because each
backend hardcodes its own values ported verbatim from pfSense instead of
inheriting from a small number of named templates (e.g. "long-lived-tcp",
"short-http", "flaky-host"). Health-check intervals have the same problem
(`be-nextcloud.cfg`/`be-unifi.cfg` were still at 30s while everything else
uses 500–5000ms, until fixed by hand). There's no mechanism preventing the
next ported or added app from reintroducing the same defaults.

**Proposed solution:** define 2–3 timeout/health-check profiles as
documented conventions (or, better, as part of the generation step in #4)
so a new backend picks a named profile instead of a bare, easy-to-get-wrong
number.

## 4. The pfSense port is a flat, hand-maintained namespace with no generation step

- [x] **Done** (2026-12-29): `apps.yaml` and `clusters.yaml` in
      `magic-proxy-config` are the source; `make generate` there writes the
      config, and `make compare` lists every routing change. Auth is one
      setting per app. About ten special-case files remain hand-written.

~50 `be-*.cfg` files, each hand-written, is why `be-octocam.cfg` could
define an auth ACL and simply forget the enforcement line while 7
near-identical sibling files have it — there's no single source of truth
being fanned out, so drift is inevitable and was only caught by a manual
audit.

**Mitigation already in place:** `tools/check-conf-routing.py` (see #1)
also flags an `http_auth(...)` ACL that's defined but never enforced by an
`http-request auth/deny/tarpit` line — this catches the *symptom*
recurring, not the *cause*.

**Proposed solution:** a small declarative data file (YAML: app name,
backend IP:port, auth required y/n, timeout profile, SNI-passthrough vs.
terminate) plus a templating script that generates `conf.d/*.cfg` from it.
"Does this app require auth" becomes a single column instead of a line that
can be silently omitted, and the three fixable flaws above (#1 routing
table, #3 timeout profiles, and this one) all become facets of the same
generator rather than three separate disciplines to remember by hand. This
is a bigger lift than the others, but it's the one most likely to prevent
the next version of all three bugs at once.

---

## Execution/operational flaws

### 5. No version control or rollback for the config that actually matters

- [x] **Done** (2026-10-29) — `prod/` migrated in full to a new private
      repo, [`magic-proxy-config`](https://github.com/therevoman/magic-proxy-config)
      (`/opt/ocp4/git/magic-proxy-config` locally), structured as
      `environments/prod/` (subfolders, not branches — see that repo's
      README for why): `conf.d/`, the ACME env file, the domains list, and
      the deploy runbook. `magic-proxy-ubi`'s local `prod/` directory has
      been deleted entirely (no symlink left behind — a cross-repo symlink
      would just make this repo depend on exactly where the other one
      happens to be checked out, breaking silently if that ever changes).
      `magic-proxy-config` is now the only copy. The few docs/Makefile
      targets that referenced the old local path now point at the sibling
      repo (`../magic-proxy-config/environments/prod/...`).

`prod/conf.d/` is gitignored by design (real topology/credentials shouldn't
be public), but that also means there's zero history, zero diff-review, and
zero rollback for the config doing all the real work — only what a human
manually diffs/pushes at the time. A bad push has no `git revert`.

### 6. Deployment is a bespoke `cat | ssh` pipe with manual checksum diffing

- [x] **Done** (2026-12-29), in `magic-proxy-config`: `make deploy` checks for
      drift, deploys and verifies; `make rollback` goes back without needing
      GitHub. A config HAProxy refuses never stays live. `make nas-update-image`
      tests the live config on the new image first, and starts the old image
      again if the new one isn't healthy.

It works, and careful checksum-diff discipline has caught nothing
unexpected so far, but it's entirely manual, undocumented outside whoever
happens to remember it, and easy to get wrong under quoting edge cases
(this bit a session earlier in October). There's no atomicity — a partial
push mid-transfer leaves the remote inconsistent until the next full sync.

**Proposed solution:** a single idempotent deploy script (`rsync -c` with
checksum comparison, or `rsync --checksum --dry-run` for the diff step)
replaces several hand-typed `ssh`/`cat`/`sha256sum` invocations with one
command, and is self-documenting for whoever runs this next.

*The manual steps themselves are now at least written down* — see
the gitignored deploy-notes file (real topology, not in this repo) for the actual
pull/stop/rm/run sequence used today. That's documentation, not the fix.

*The proposal alone wasn't enough:* one command still left half-finished deploys,
a refused reload that looked like success, and no quick way back.

### 7. Circular registry dependency + credential fragility

- [ ] **Open**

The QNAS pulls `magic-proxy-ubi` from `quay.openshift.works` — a registry
that's itself served *through this same proxy*. If the proxy is ever down
hard, you can't pull the fixed image to bring it back up. This also hit
live during the 2026-10-29 session: two independent, undocumented
stale-credential failures (local `podman login`, then the QNAS's `docker
login`, which turned out to run under a different account/home directory
than expected) stalled a routine image rollout.

**Proposed solution:** keep a locally-cached copy of the last-known-good
image (`podman save` to the NAS, or a secondary low-dependency
registry/mirror) specifically for recovery when quay-through-the-proxy
isn't reachable.

*Partially documented now* — the gitignored deploy-notes file records
which account logs in and how (the manual `admin` login used for real
deploys vs. a separate automation account, each with its own
`~/.docker/config.json`) so this doesn't have to be rediscovered live again.
The actual recovery-path fix (a cached fallback image) is still open.

### 8. No image/version tagging means no fast rollback

- [x] **Done** (2026-10-29) — `VERSION` file + `make build`/`make release`
      now tag every build `:latest` and `:vX.Y.Z` (matching the `v0.5.0`/
      `v0.6.0` tags already on the registry from earlier manual pushes) and
      push both; `make release` never overwrites a prior version tag.
      Rollback is now `docker pull <old-vX.Y.Z-tag>`, not a rebuild. See
      README's "Releasing a New Version" section.

### 9. No automated regression test for routing correctness

- [x] **Done** (2026-12-29), in `magic-proxy-config`: `make check` compares
      where every request goes with a recorded list, and `make verify` does the
      same on the live proxy by matching requests to its log. A hand-written
      file says what the internet may reach. `make deploy` runs both.

Every config change has so far been validated with `haproxy -c` (syntax
only) plus hand-chosen spot-checks. `tools/check-conf-routing.py` (added
for design flaw #1) catches ACL-shadowing and missing-auth-enforcement
*statically*, but nothing exercises "does hostname X actually reach backend
Y" end-to-end against a live or test instance.

**Proposed solution:** a lightweight smoke-test script enumerating known
hostname→expected-backend mappings and curling each through a running
instance (or checking the Data Plane API's/stats page's per-backend hit
counts) after every deploy, so a routing regression is caught automatically
rather than by chance.

*The proposal alone wasn't enough:* a status code doesn't show which backend
answered, a list built from the config repeats the config's mistakes, and nothing
checked what must be refused.

### 10. Stats-auth password is plaintext, inconsistent with hashed `RevowebUsers`

- [ ] **Skipped by request** (2026-10-29) — explicitly deprioritized when
      raised; not a blocker, revisit only if/when it matters.

The `StatsUsers` userlist added for the stats-page auth fix uses
`insecure-password` (plaintext) while `RevowebUsers` (gating real apps)
uses proper crypt hashes. Low risk since `00-userlist.cfg` is gitignored
and local-disk-only, but inconsistent with the existing pattern.

**Proposed solution (if revisited):** regenerate as a crypt hash
(`openssl passwd -6` / `mkpasswd -m sha-512`) and swap `insecure-password`
for `password` in `00-userlist.cfg`, matching `RevowebUsers`'s convention.

### 11. No monitoring/alerting exists; everything gets found reactively

- [ ] **Open**

The quay flapping, the ARP/duplicate-IP outage, and the stats-bind
healthcheck mismatch (silently `unhealthy` for an unknown but clearly
nontrivial stretch of time) were all found because a symptom was noticed
and reported, not because anything watched `docker inspect .State.Health`,
HAProxy's own stats counters, or `ip neigh` for conflicts.

**Proposed solution:** even a minimal cron job on the NAS polling `docker
inspect`'s health field and the Data Plane API's runtime-info endpoint,
alerting (Slack webhook, email) on `unhealthy` or rising chkfail counts,
would catch a repeat of both the stats-bind issue and a renewed version of
the quay flapping without a user report being the trigger.

---

*Source: critique session on 2026-10-29, in the same conversation that
found and fixed the concrete bug instances referenced above (see git history
around that date for the actual config fixes, and `tools/check-conf-routing.py`
for the lint that guards against regressions of #1/#4's symptoms).*
