#!/usr/bin/env bash
# Does haproxy-reload.sh tell a reload that worked from one HAProxy refused?
# Runs in a container without a network.
#   test-reload.sh IMAGE [SCRIPTS_DIR]
# SCRIPTS_DIR tests haproxy-reload.sh from a directory instead of the image's.
set -euo pipefail

image=$1
name=reload-test-$$
work=$(mktemp -d)
cleanup() { podman rm -f -t0 "$name" >/dev/null 2>&1 || true; podman unshare rm -rf "$work"; }
trap cleanup EXIT

mounts=()
if [ -n "${2:-}" ]; then
  install -m 755 "$2/haproxy-reload.sh" "$work/haproxy-reload.sh"
  mounts=(-v "$work/haproxy-reload.sh:/usr/local/bin/haproxy-reload.sh:ro,Z")
fi
mkdir "$work/conf.d"
stats() { printf 'frontend fe_stats\n    mode http\n    bind 127.0.0.1:8404\n    stats enable\n    stats uri /stats\n' > "$work/conf.d/10.cfg"; }
page() { printf 'frontend fe_page\n    mode http\n    bind 127.0.0.1:8080\n    http-request return status 200 content-type text/plain string "%s"\n' "$1" > "$work/conf.d/20.cfg"; }
stats; page one
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj /CN=t.test -keyout "$work/k" -out "$work/c" 2>/dev/null
chmod -R a+rwX "$work"

podman run -d --name "$name" --network none "${mounts[@]}" -v "$work/conf.d:/etc/haproxy/conf.d:Z" \
  -e DATAPLANE_PASS=test-only -e HAPROXY_RELOAD_TIMEOUT=6 "$image" >/dev/null
podman cp "$work/c" "$name:/tmp/c.pem"; podman cp "$work/k" "$name:/tmp/k.pem"
served() { podman exec "$name" curl -s -m 2 http://127.0.0.1:8080/ || true; }
api() { podman exec "$name" curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:5555/v3/info || true; }
for _ in $(seq 40); do [ "$(served)" = one ] && [ "$(api)" = 401 ] && break; sleep 0.5; done

failed=0
expect() { # description wanted got
  if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1 (expected $2, got $3)"; failed=1; fi
}
reload() { rc=0; podman exec "$name" /usr/local/bin/haproxy-reload.sh > "$work/log" 2>&1 || rc=$?; }
push() { rc=0; podman exec -e Le_Domain="$1" -e CERT_FULLCHAIN_PATH=/tmp/c.pem -e CERT_KEY_PATH=/tmp/k.pem "$name" /usr/local/bin/acme-deploy-dataplane.sh > "$work/log" 2>&1 || rc=$?; }

page two; reload
expect "good config: exit 0" 0 "$rc"
expect "  and it's already serving" two "$(served)"
push good.test
expect "certificate push with a good config: exit 0" 0 "$rc"

page three; printf 'frontend fe_bad\n    bind 203.0.113.9:81\n' > "$work/conf.d/30.cfg"
reload
expect "config the worker can't start with: exit 1" 1 "$rc"
expect "  old config still serving" two "$(served)"
push refused.test
expect "certificate push that didn't take effect: exit 1" 1 "$rc"

rm "$work/conf.d/30.cfg"; echo nonsense > "$work/conf.d/40.cfg"; reload
expect "syntax error: exit 1" 1 "$rc"
rm "$work/conf.d/40.cfg"; reload
expect "good config after refused ones: exit 0" 0 "$rc"
expect "  and it's already serving" three "$(served)"

rm "$work/conf.d/10.cfg"; reload; expect "removing the stats page: can't be confirmed, exit 1" 1 "$rc"
sleep 1; page four; reload
expect "no stats page: exit 0 with a warning" "0 1" "$rc $(grep -c WARNING "$work/log")"
sleep 3; expect "  and it reloaded" four "$(served)"
[ "$failed" = 0 ] || { tail -5 "$work/log"; podman logs "$name" 2>&1 | grep -E 'ALERT|level=(err|warn)' | tail -8; }
exit "$failed"
