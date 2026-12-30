.PHONY: help build lint test test-certs test-reload clean check-acme-domains check-routing release nas-update-image
.DEFAULT_GOAL := build

help:
	@echo "Targets:"
	@echo "  build               build the image, tagged :latest and :v\$$(VERSION)"
	@echo "  lint                shell syntax check, checker tests, routing linter on the demo conf.d"
	@echo "  test                build, boot a throwaway container, confirm it starts"
	@echo "  test-certs          confirm the ACME agent deploys certificates HAProxy is missing"
	@echo "  test-reload         confirm a reload HAProxy refuses is reported as failed"
	@echo "  clean               remove test artefacts"
	@echo "  check-acme-domains  ACME domains file vs. TLS frontend ACL drift (ACME_DOMAINS_FILE=)"
	@echo "  check-routing       ACL shadowing / auth-gap linter (CONF_DIR=)"
	@echo "  release             build and push :v\$$(VERSION) and :latest to REGISTRY_IMAGE"
	@echo "  nas-update-image    recreate the NAS container on the registry :latest (NAS_IMAGE= to roll back)"

# x.y.z release version, bumped by hand in the VERSION file when you cut a
# release -- not derived from git tags/commits, to keep this a deliberate,
# reviewable act rather than something that silently changes on every push.
# Tagged with a v-prefix (v$(VERSION)) to match pre-existing tags already on
# the registry (v0.5.0, v0.6.0, pushed manually before this file existed).
VERSION := $(shell cat VERSION 2>/dev/null || echo 0.0.0-dev)
IMAGE_NAME ?= magic-proxy-ubi
IMAGE ?= $(IMAGE_NAME):latest
# Where `make release` pushes to -- the registry the real deployment (QNAS)
# pulls from. Override for a different registry/namespace.
REGISTRY_IMAGE ?= quay.openshift.works/nrevo/magic-proxy-ubi
# Build context is ubi10/ because the Containerfile COPYs are relative to it.
CONTEXT := ubi10
# `--format docker` is required so the embedded HEALTHCHECK is preserved
# (the default OCI format silently drops it).
BUILD_FORMAT ?= docker

# Build the image, tagged both :latest and :v$(VERSION) -- the version tag is
# what makes a rollback `docker run <old-tag>` instead of a rebuild from git
# history. ubi10/conf.d/ holds only the tracked demo frontend/backend config
# -- real per-deployment config lives in the separate, private
# magic-proxy-config repo (environments/<env>/conf.d/) and is never baked
# in; mount it over /etc/haproxy/conf.d/ at runtime instead (VOLUME in the
# Containerfile), see CLAUDE.md.
build:
	podman build --format $(BUILD_FORMAT) --build-arg VERSION=v$(VERSION) \
	  -f $(CONTEXT)/Containerfile -t $(IMAGE_NAME):latest -t $(IMAGE_NAME):v$(VERSION) $(CONTEXT)

# Run basic syntax checks on shell scripts, plus the routing/auth-gap linter
# against the tracked demo config (see check-routing below for real config).
lint:
	@echo "Linting shell scripts..."
	@for f in ubi10/scripts/*.sh; do echo "  $$f"; sh -n "$$f" || exit 1; done
	@echo "Shell syntax check passed."
	@echo "Testing the config checkers..."
	python3 -B tools/test_checkers.py
	@echo "Checking demo conf.d for ACL shadowing / auth gaps..."
	python3 tools/check-conf-routing.py --conf-dir ubi10/conf.d

# Build, boot the container (no real ACME calls), confirm it starts, then tear down.
test: build
	@echo "Running test container..."
	@printf 'test1.example.com\ntest2.example.com\n' > ubi10/test-dummy-domains.txt
	@mkdir -p ubi10/test-acme-data
	@chmod g+w ubi10/test-acme-data  # container always runs gid 0; mkdir's default perms aren't group-writable
	@podman rm -f haproxy-test >/dev/null 2>&1 || true
	@podman run -d --name haproxy-test \
	  -v $$(pwd)/ubi10/test-dummy-domains.txt:/etc/haproxy/acme/domains.txt:ro,Z \
	  -v $$(pwd)/ubi10/test-acme-data:/etc/haproxy/acme:Z \
	  -e ACME_ENABLED=true \
	  -e ACME_CA=letsencrypt_test \
	  -e ACME_DOMAINS_FILE=/etc/haproxy/acme/domains.txt \
	  -e ACME_EMAIL=test@example.com \
	  -e PORKBUN_API_KEY=pk1_test \
	  -e PORKBUN_SECRET_API_KEY=sk1_test \
	  -p 8404:8404 -p 5555:5555 \
	  $(IMAGE)
	@sleep 5
	@( podman logs haproxy-test 2>&1 | grep -q "\[acme-agent\] starting" \
	   && echo "Container started successfully" ) \
	  || ( echo "Container failed to start"; podman logs haproxy-test; \
	       podman rm -f haproxy-test >/dev/null 2>&1; $(MAKE) clean; exit 1 )
	@podman rm -f haproxy-test >/dev/null 2>&1 || true
	@$(MAKE) clean
	@$(MAKE) --no-print-directory test-certs
	@$(MAKE) --no-print-directory test-reload
	@echo "Test completed."

# Offline: runs the real agent and Data Plane API on the image already built.
test-certs:
	tools/test-cert-redeploy.sh $(IMAGE)

test-reload:
	tools/test-reload.sh $(IMAGE)

# Clean up test artefacts
clean:
	rm -rf ubi10/test-dummy-domains.txt ubi10/test-acme-data

# Cross-check an ACME domains file against a TLS-terminating frontend's ACLs
# (see tools/check-acme-domains.py -- flags drift, doesn't fix it). Your real
# domains file lives in the separate, private magic-proxy-config repo
# (see CLAUDE.md), so there's no sane default here.
#   make check-acme-domains ACME_DOMAINS_FILE=../magic-proxy-config/environments/prod/revoweb_domains.txt
FRONTEND ?= ../magic-proxy-config/environments/prod/conf.d/zz-generated.cfg
check-acme-domains:
	@if [ -z "$(ACME_DOMAINS_FILE)" ]; then \
		echo "Usage: make check-acme-domains ACME_DOMAINS_FILE=path/to/domains.txt [FRONTEND=path/to/fe.cfg]"; \
		exit 2; \
	fi
	python3 tools/check-acme-domains.py --domains $(ACME_DOMAINS_FILE) --frontend $(FRONTEND)

# Catch ACL shadowing (an earlier use_backend rule's pattern silently
# swallows a later one's traffic) and auth ACLs defined but never enforced
# -- see tools/check-conf-routing.py. `make lint` already runs this against
# the tracked demo config; point this at your real config in the separate
# magic-proxy-config repo.
#   make check-routing CONF_DIR=../magic-proxy-config/environments/prod/conf.d
check-routing:
	@if [ -z "$(CONF_DIR)" ]; then \
		echo "Usage: make check-routing CONF_DIR=path/to/conf.d"; \
		exit 2; \
	fi
	python3 tools/check-conf-routing.py --conf-dir $(CONF_DIR)

# Build, tag, and push a release to REGISTRY_IMAGE as both :$(VERSION) and
# :latest. The old :latest on the registry is left alone until this push
# succeeds, and the version tag is never overwritten by a later release, so
# rolling back is `docker pull $(REGISTRY_IMAGE):<old-version>` on whatever
# host runs the container -- no rebuild needed. Bump VERSION (x.y.z) before
# running this; it is not derived automatically.
#   make release
release: build
	podman tag $(IMAGE_NAME):v$(VERSION) $(REGISTRY_IMAGE):v$(VERSION)
	podman tag $(IMAGE_NAME):latest $(REGISTRY_IMAGE):latest
	podman push $(REGISTRY_IMAGE):v$(VERSION)
	podman push $(REGISTRY_IMAGE):latest
	@echo "Released $(REGISTRY_IMAGE):v$(VERSION) (and :latest)."
	@echo "Don't forget: git tag v$(VERSION) && git push --tags"

# Recreate the live NAS container on the registry's :latest. The procedure
# itself (real IP/MAC/network/paths) lives in the private magic-proxy-config
# repo as scripts/nas-update-image.sh and is streamed to the NAS over ssh.
# The registry digest is read here first and passed along: magic-proxy also
# fronts the registry, so the script refuses to stop the container unless
# the NAS already holds exactly that image. NAS_HOST (the NAS's ssh alias)
# comes from the gitignored nas.env -- copy nas.env.example.
#   make nas-update-image                       # update to :latest
#   make nas-update-image NAS_IMAGE=sha256:...  # roll back to a previous image
-include nas.env
CONFIG_REPO ?= ../magic-proxy-config
nas-update-image:
	@test -n "$(NAS_HOST)" || { echo "NAS_HOST not set: cp nas.env.example nas.env and fill it in"; exit 2; }
	@digest=$$(skopeo inspect --format '{{.Digest}}' docker://$(REGISTRY_IMAGE):latest) || exit 1; \
	echo "registry $(REGISTRY_IMAGE):latest = $$digest"; \
	ssh $(NAS_HOST) "EXPECTED_DIGEST=$$digest IMAGE=$(NAS_IMAGE) sh -s" < $(CONFIG_REPO)/scripts/nas-update-image.sh
