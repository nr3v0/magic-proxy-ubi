#!/usr/bin/env bash
# Does the ACME agent deploy certificates that were issued but that HAProxy
# doesn't have? Runs the real agent, deploy hook and Data Plane API in a
# container without a network, on throwaway certificates.
#   test-cert-redeploy.sh IMAGE [SCRIPTS_DIR]
# SCRIPTS_DIR tests scripts from a directory instead of the ones in the image.
set -euo pipefail

image=$1
name=cert-redeploy-test-$$
work=$(mktemp -d)
cleanup() { podman rm -f -t0 "$name" >/dev/null 2>&1 || true; podman unshare rm -rf "$work"; }
trap cleanup EXIT

mounts=()
if [ -n "${2:-}" ]; then
  for f in acme-agent.sh acme-dataplane-lib.sh; do
    install -m 755 "$2/$f" "$work/$f"
    mounts+=(-v "$work/$f:/usr/local/bin/$f:ro,Z")
  done
fi

make_cert() { # domain days
  local d="$work/acme/${1}_ecc"
  mkdir -p "$d"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$1" \
    -not_before 20240101000000Z -not_after "$2" -keyout "$d/$1.key" -out "$d/fullchain.cer" 2>/dev/null
  cp "$d/fullchain.cer" "$d/$1.cer"
}
mkdir -p "$work/acme" "$work/certs"
make_cert missing.example.com 20990101000000Z
make_cert '*.wild.example.com' 20990101000000Z
make_cert present.example.com 20990101000000Z
make_cert stale.example.com 20990101000000Z
make_cert expired.example.com 20240201000000Z
make_cert unlisted.example.com 20990101000000Z
bundle() { cat "$work/acme/$1_ecc/fullchain.cer" "$work/acme/$1_ecc/$1.key"; }
bundle present.example.com > "$work/certs/present_example_com.pem"
# HAProxy has an older certificate for this name.
bundle stale.example.com > "$work/certs/stale_example_com.pem"
make_cert stale.example.com 20990201000000Z
chmod -R a+rwX "$work"

podman run -d --name "$name" --network none "${mounts[@]}" \
  -v "$work/acme:/etc/haproxy/acme:Z" -v "$work/certs:/etc/haproxy/certs:Z" \
  -e ACME_ENABLED=true -e ACME_CA=letsencrypt_test -e ACME_RENEW_INTERVAL=5 \
  -e PORKBUN_API_KEY=dummy -e PORKBUN_SECRET_API_KEY=dummy -e DATAPLANE_PASS=test-only \
  -e ACME_DOMAINS='missing.example.com,san.example.com *.wild.example.com present.example.com stale.example.com expired.example.com' \
  "$image" >/dev/null

deployed() { podman logs "$name" 2>&1 | grep -c "\[acme-deploy\] pushing $1.pem" || true; }
for _ in $(seq 40); do
  [ "$(deployed stale.example.com)" -gt 0 ] && break
  sleep 1
done
sleep 12 # two more cycles: nothing may be deployed twice

failed=0
expect() { # description wanted got
  if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1 (expected $2, got $3)"; failed=1; fi
}
expect "missing certificate deployed once" 1 "$(deployed missing.example.com)"
expect "missing wildcard deployed once" 1 "$(deployed '_.wild.example.com')"
expect "older certificate replaced once" 1 "$(deployed stale.example.com)"
expect "certificate HAProxy has: left alone" 0 "$(deployed present.example.com)"
expect "expired certificate: left alone" 0 "$(deployed expired.example.com)"
expect "name not in the domain list: left alone" 0 "$(deployed unlisted.example.com)"
served() {
  podman exec "$name" sh -c "echo | openssl s_client -connect 127.0.0.1:443 -servername $1 2>/dev/null | openssl x509 -noout -fingerprint -sha256" || true
}
for d in missing.example.com stale.example.com; do
  expect "HAProxy serves the new $d" "$(openssl x509 -noout -fingerprint -sha256 -in "$work/acme/${d}_ecc/fullchain.cer")" "$(served "$d")"
done
[ "$failed" = 0 ] || podman logs "$name" 2>&1 | grep -E 'acme|dataplane-lib' | tail -30
exit "$failed"
