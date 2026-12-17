#!/usr/bin/env bash
# The two health checks run before and after each release, by check and repeat, and at the end. Creates no object.
#   check-routes.sh <output dir>      KUBECONFIG must hold the contexts zerotrust-a and zerotrust-b
# 1. A -> B: opens zone A's attested channel until every ingress pod of zone B has recorded one, with
#    the same binding at both ends, mutual attestation and TLS 1.3.
# 2. Guard: one POST /demo on zone B's entry, answered 200, with an `allowed` decision in the guard's log.
#    The guard logs its own id, not the caller's, so the decision is matched by time (10 s).
set -euo pipefail
umask 077
[ $# -eq 1 ] || { sed -n 2,8p "$0" >&2; exit 2; }
out=$1
mkdir -p "$out"
ca=${ZTD_ENTRY_CA:?the CA certificate of the entry of zone B}
a=(kubectl --context zerotrust-a --request-timeout=30s -n ztd-data)
b=(kubectl --context zerotrust-b --request-timeout=30s -n ztd-m3-b)
host=ztd-edge.ztd-m3-b.svc.cluster.local
note() { echo "$(date -u +%FT%TZ) $*" | tee -a "$out/routes.log"; }
fail() { note "FAIL $*"; exit 1; }
# The established channels among the recent gateway records: one binding per line. $1 is the expected peer.
bindings() {
  { grep '^{' || true; } | jq -r --arg peer "spiffe://$1/gateway" 'select(.decision == "established"
    and .reason == "mutual_attestation" and .tlsVersion == 772 and .peer == $peer) | .binding' | sort -u
}

pods=$("${b[@]}" get pods -l app.kubernetes.io/name=atls-gateway,app.kubernetes.io/component=ingress -o name | sort)
[ -n "$pods" ] || fail "A->B: zone B has no ingress pod"
missing=$pods
"${a[@]}" logs deploy/ztd-atls-gateway-egress -c atls-gateway --since=2m | bindings zone-b.trust.facis.cloud > "$out/seen"
echo none >> "$out/seen"    # never an empty pattern file
try=0
while [ -n "$missing" ]; do
  try=$((try + 1))
  [ "$try" -le 25 ] || fail "A->B: 25 tries, not reached: $missing"
  rc=0
  "${a[@]}" exec deploy/ztd-connector-gateway -c envoy -- timeout 25 bash -c \
    'exec 3<>/dev/tcp/ztd-atls-gateway-egress/8080 && cat <&3' > /dev/null 2>&1 || rc=$?
  case $rc in 0 | 124) ;; *) fail "A->B try $try: the channel did not open (exit $rc)" ;; esac
  sleep 3
  "${a[@]}" logs deploy/ztd-atls-gateway-egress -c atls-gateway --since=60s > "$out/egress.log"
  binding=$(bindings zone-b.trust.facis.cloud < "$out/egress.log" | grep -vxFf "$out/seen" || true)
  [ "$(grep -c . <<< "$binding")" = 1 ] || fail "A->B try $try: not exactly one new channel at zone A"
  echo "$binding" >> "$out/seen"
  hit=
  for pod in $pods; do
    "${b[@]}" logs "$pod" -c atls-gateway --since=60s > "$out/ingress.log"
    if bindings zone-a.trust.facis.cloud < "$out/ingress.log" | grep -qxF "$binding"; then hit=$pod; fi
  done
  [ -n "$hit" ] || fail "A->B try $try: zone B has no record of the channel"
  missing=$(grep -vxF "$hit" <<< "$missing" || true)
  note "A->B try $try: same binding at zone A and ${hit#pod/}"
done
note "PASS A->B: $(grep -c . <<< "$pods") ingress pods, $try tries"

entry=$("${b[@]}" get svc ztd-edge -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
[ -n "$entry" ] || fail "guard: the entry has no address"
id=route-check-$(uuidgen | tr '[:upper:]' '[:lower:]')
code=$(curl -sS -m 30 --cacert "$ca" --resolve "$host:443:$entry" -H 'content-type: application/json' \
  -d "{\"resource\":\"sample-report\",\"action\":\"read\",\"correlationId\":\"$id\"}" \
  -o "$out/answer.json" -w '%{http_code}' "https://$host/demo" 2> /dev/null) || fail "guard: the request failed"
reason=$(jq -r '.reasonCode // "none"' "$out/answer.json") || fail "guard: HTTP $code, answer is not JSON"
sleep 3
allowed=$("${b[@]}" logs deploy/ztd-guard -c guard --since=10s | { grep '^{' || true; } |
  jq -r 'select(.kind == "decision" and .payload.state == "allowed") | .payload.rule_id' | sort -u | tr '\n' ' ')
note "POST /demo: HTTP $code, $reason, guard allowed: ${allowed:-nothing}, correlation $id"
if [ "$code" != 200 ] || [ "$reason" != RESOURCE_REPORT_RETURNED ] || [ -z "$allowed" ]; then fail "guard"; fi
note "PASS guard"
