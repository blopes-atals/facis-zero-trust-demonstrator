#!/usr/bin/env bash
# The Connector's zone gateway inside the attested channel (ZT-26, ZT-28, ZT-18; docs/architecture.md,
# "Through the attested channel"): checks one direction of the composition on two zones set up by kind.sh
# beside this file (README.md). Installs nothing; the probe pods and the probe lanes it creates are
# removed on exit.
#
#   scripts/verify-connector-channel/verify.sh [--direction a-b|b-a]     (default a-b)
#
# a-b: the caller ztd-caller in zone A's ztd-data, the entry ztd-edge in zone B's ztd-m3-b, with the TRAIN
# allow list. b-a: the caller ztd-backend in zone B's ztd-m3-b, the entry ztd-edge in zone A's ztd-data,
# without the allow list (the allow-list check is a-b only).
#
#   request-through-channel  a caller's request through ztd-connector-gateway (channel mode), the attested
#                            egress, the channel, the peer zone's attested ingress and ztd-edge (behind
#                            the channel) is answered by the Participant
#   records-per-hop          that request left the zone gateway's record (with `peer`, the entry's server
#                            name, and the local attested egress as upstream), one channel at both attested
#                            gateways (same binding, mutual attestation, TLS 1.3), in a-b the allow list's
#                            allowed decision for the listed peer, and the entry's record (upstream the
#                            Participant's Service)
#   allow-list-refuses       a-b only: through ztd-unlisted-gateway, whose client certificate the trust list
#                            does not name, the entry answers 403 CHAN-ZONE-UNKNOWN, with the denied decision
#   entry-not-reachable      ztd-edge has no address outside the cluster, and a meshed workload of its own
#                            namespace other than the attested ingress, given a lane to it (both ends) and,
#                            in a-b, the listed gateway's client certificate (which the entry accepts through
#                            the channel), gets no answer and leaves no record at the entry: the mesh refuses it
#   no-lane-out              no policy of the zone gateways names an address, and a pod with the zone
#                            gateway's account and labels does not reach the peer zone's attested ingress
#   channel-recovers         with the attested egress pod replaced (its channels cut), the next request is
#                            answered, without a caller error, over a new channel (a binding other than the
#                            first, recorded at both attested gateways)
# b-a only, after the set-up of B -> A on the zones A -> B had run on:
#   other-role-unchanged     zone A's attested egress pods and zone B's attested ingress pods are the ones of
#                            the baseline kind.sh took before it added B -> A (same UIDs, same generation),
#                            and the A -> B channels open at the baseline still carry A -> B (no new channel)
#   role-isolation           each role's pods of both zones run under their own account, and a meshed pod
#                            with the egress role's account and labels, beside zone A's entry, is refused there
#   a-b-again                after B -> A, a request A -> B is still answered through the channel
#
# The records written to the run directory name cluster addresses by their Service (<ztd-atls-gateway-egress>,
# <ztd-participant>) or as <cluster-address>, and the peer's address as <peer>.
#
# Environment: ZONE_A_KUBECONFIG, ZONE_B_KUBECONFIG, ZTD_EVIDENCE_DIR (the run directory of this direction,
# outside the repository), PEER_ADDRESS and PEER_PORT (the peer zone's attested ingress as the caller zone
# reaches it), SERVER_NAME (the entry's name), IMAGES (recorded); a-b: LISTED and UNLISTED (the two zone
# gateways' certificate identities); b-a: BASELINE (the baseline file kind.sh wrote before adding B -> A).
# Exit status: the number of failed checks; 125 refused.
# Each check passes the status of the condition just before it (SC2319).
# shellcheck disable=SC2319
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root" || exit 125
# shellcheck source=scripts/tools/pins.env disable=SC1091
. scripts/tools/pins.env
direction=a-b
while [ $# -gt 0 ]; do
  case $1 in
    --direction) direction=${2:-}; shift 2 || { echo "verify.sh: --direction needs a-b or b-a" >&2; exit 125; } ;;
    --direction=*) direction=${1#*=}; shift ;;
    *) echo "usage: $0 [--direction a-b|b-a]" >&2; exit 125 ;;
  esac
done
# cz cns: the caller's zone and namespace; ez ens: the entry's; peer: the egress route's peer name.
case $direction in
  a-b) cz=a cns=ztd-data ez=b ens=ztd-m3-b peer=zone-b caller=ztd-caller gateways=(ztd-connector-gateway ztd-unlisted-gateway)
       required=(LISTED UNLISTED) ;;
  b-a) cz=b cns=ztd-m3-b ez=a ens=ztd-data peer=zone-a caller=ztd-backend gateways=(ztd-connector-gateway)
       required=(BASELINE) ;;
  *) echo "verify.sh: --direction must be a-b or b-a, not '$direction'" >&2; exit 125 ;;
esac
CZ=${cz^^} EZ=${ez^^}
for v in ZONE_A_KUBECONFIG ZONE_B_KUBECONFIG ZTD_EVIDENCE_DIR PEER_ADDRESS PEER_PORT SERVER_NAME "${required[@]}"; do
  [ -n "${!v:-}" ] || { echo "verify.sh: $v is required" >&2; exit 125; }
done
EVID=$(cd "$ZTD_EVIDENCE_DIR" && pwd) || exit 125
case $EVID/ in "$root"/*) echo "verify.sh: the run directory is inside the repository" >&2; exit 125;; esac
for tool in kubectl jq; do command -v "$tool" >/dev/null || { echo "verify.sh: $tool is required" >&2; exit 125; }; done

a() { kubectl --kubeconfig "$ZONE_A_KUBECONFIG" "$@"; }
b() { kubectl --kubeconfig "$ZONE_B_KUBECONFIG" "$@"; }
started=$(date -u +%Y-%m-%dT%H:%M:%SZ)
failures=0
: >"$EVID/verdict.txt"
check() { # STATUS NAME DETAIL
  if [ "$1" -eq 0 ]; then echo "PASS  $2" | tee -a "$EVID/verdict.txt"
  else echo "FAIL  $2: $3" | tee -a "$EVID/verdict.txt"; failures=$((failures + 1)); fi
}
# shellcheck disable=SC2317,SC2329 # invoked by the EXIT trap
cleanup() {
  "$cz" -n "$cns" delete pod ztd-impostor --ignore-not-found --wait=false >/dev/null 2>&1
  "$ez" -n "$ens" delete pod ztd-probe ztd-egress-role-probe ztd-ingress-role-probe --ignore-not-found --wait=false >/dev/null 2>&1
  "$ez" -n "$ens" delete secret ztd-probe-client-tls --ignore-not-found >/dev/null 2>&1
  "$ez" -n "$ens" delete networkpolicy ztd-probe-to-entry ztd-probe-into-entry ztd-role-probe-to-entry ztd-role-probe-into-entry \
    --ignore-not-found >/dev/null 2>&1
}
trap cleanup EXIT

# Records, one JSON object per line, since a time: the zone gateways' and the entry's access records,
# the attested gateways' decisions, the allow list's decisions.
# The attested roles are read by label without the probe pods of role-isolation (ztd.facis.io/probe), which
# carry a role's labels but no gateway container.
envoy_records() { "$cz" -n "$cns" logs "deploy/$1" -c envoy --since-time="$2" 2>/dev/null | grep '^{' || true; }
entry_records() { "$ez" -n "$ens" logs deploy/ztd-edge -c envoy --since-time="$1" 2>/dev/null | grep '^{' || true; }
allow_events() { "$ez" -n "$ens" logs deploy/ztd-edge -c admit-peers --since-time="$1" 2>/dev/null | grep '^{' || true; }
attested() { # ZONE NAMESPACE ROLE SINCE
  "$1" -n "$2" logs -l "app.kubernetes.io/name=atls-gateway,app.kubernetes.io/component=$3,!ztd.facis.io/probe" -c atls-gateway \
    --since-time="$4" --tail=-1 2>/dev/null | grep '^{' || true
}
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
# call GATEWAY PATH: an HTTP request of the caller zone's caller through a zone gateway; sets status, reason, body.
call() {
  "$cz" -n "$cns" exec "deploy/$caller" -c caller -- curl -s -m 60 -i "http://$1:8080$2" 2>/dev/null | tr -d '\r' >"$EVID/answer" || true
  status=$(sed -n '1s/^HTTP[^ ]* \([0-9]*\).*/\1/p' "$EVID/answer")
  reason=$(sed -n 's/^x-facis-reason-code: //Ip' "$EVID/answer" | head -1)
  body=$(sed '1,/^$/d' "$EVID/answer" | head -c 300)
  echo "$1 $2: ${status:-000} ${reason:+$reason }$body" >>"$EVID/calls.txt"
}
nonce() { head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
# settle CMD...: the last line CMD prints, waited for up to 30 s (Envoy flushes its access log on an
# interval, 10 s by default, so a record can appear seconds after its answer).
settle() {
  local out="" i
  for i in $(seq 1 15); do
    out=$("$@" | tail -1)
    [ -n "$out" ] && break
    [ "$i" -lt 15 ] && sleep 2
  done
  printf '%s' "$out"
}
# shellcheck disable=SC2317,SC2329 # invoked through settle
hop_record() { local n=$1; shift; "$@" | jq -c --arg n "$n" 'select((.path // "") | contains($n))'; } # NONCE CMD...

egress_ip=$("$cz" -n "$cns" get service ztd-atls-gateway-egress -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
participant_ip=$("$ez" -n "$ens" get service ztd-participant -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
participant_port=$("$ez" -n "$ens" get service ztd-participant -o jsonpath='{.spec.ports[0].port}' 2>/dev/null)
# redact FILE...: the cluster's addresses replaced by the Service they belong to, the peer's by <peer>.
redact() {
  local args=() f
  [ -n "$egress_ip" ] && args+=(-e "s/${egress_ip//./[.]}:/<ztd-atls-gateway-egress>:/g")
  [ -n "$participant_ip" ] && args+=(-e "s/${participant_ip//./[.]}:/<ztd-participant>:/g")
  args+=(-e "s/${PEER_ADDRESS//./[.]}/<peer>/g" -e 's/"upstream":"[0-9]+([.][0-9]+){3}:/"upstream":"<cluster-address>:/g')
  for f in "$@"; do [ -f "$f" ] && sed -E -i "${args[@]}" "$f"; done
  return 0
}

# --- other-role-unchanged (b-a, first: nothing of this run touches A -> B before it) -----------------------
if [ "$direction" = b-a ]; then
  uids() { "$1" -n "$2" get pods -l "app.kubernetes.io/name=atls-gateway,app.kubernetes.io/component=$3,!ztd.facis.io/probe" \
    -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}' 2>/dev/null | sort | paste -sd' ' -; }
  generation() { "$1" -n "$2" get "$3" -o jsonpath='{.metadata.generation}' 2>/dev/null; }
  base_a=$(jq -r '.zoneAEgress.uids' "$BASELINE" 2>/dev/null) base_b=$(jq -r '.zoneBIngress.uids' "$BASELINE" 2>/dev/null)
  base_ga=$(jq -r '.zoneAEgress.generation' "$BASELINE" 2>/dev/null) base_gb=$(jq -r '.zoneBIngress.generation' "$BASELINE" 2>/dev/null)
  base_t=$(jq -r '.at' "$BASELINE" 2>/dev/null)
  now_a=$(uids a ztd-data egress) now_b=$(uids b ztd-m3-b ingress)
  now_ga=$(generation a ztd-data deploy/ztd-atls-gateway-egress) now_gb=$(generation b ztd-m3-b deploy/ztd-atls-gateway-ingress)
  # The A -> B calls of zone A's caller, as many as the baseline's warm-up opened channels for: each is
  # carried by a channel Envoy holds in its pool since the baseline, so zone A's egress records no new one.
  ab_ok=0
  for _ in 1 2 3 4; do
    n=$(nonce)
    a -n ztd-data exec deploy/ztd-caller -c caller -- curl -s -m 60 -o /dev/null -w '%{http_code}' \
      "http://ztd-connector-gateway:8080/echo?msg=open-$n" 2>/dev/null | grep -qx 200 && ab_ok=$((ab_ok + 1))
  done
  sleep 2
  new_channels=$(attested a ztd-data egress "$base_t" | jq -c 'select(.decision == "established" or .decision == "refused" or .decision == "started")' | wc -l | tr -d ' ')
  ingress_refused=$(attested b ztd-m3-b ingress "$base_t" | jq -c 'select(.decision == "refused" or .decision == "started")' | wc -l | tr -d ' ')
  echo "other-role-unchanged: zone A egress pods '$base_a' -> '$now_a' (generation $base_ga -> $now_ga), zone B ingress pods '$base_b' -> '$now_b' (generation $base_gb -> $now_gb), A -> B answered $ab_ok of 4, new decisions at zone A's egress $new_channels, at zone B's ingress $ingress_refused" >>"$EVID/calls.txt"
  [ -n "$base_a" ] && [ -n "$base_b" ] && [ "$now_a" = "$base_a" ] && [ "$now_b" = "$base_b" ] \
    && [ -n "$base_ga" ] && [ "$now_ga" = "$base_ga" ] && [ -n "$base_gb" ] && [ "$now_gb" = "$base_gb" ] \
    && [ "$ab_ok" = 4 ] && [ "$new_channels" = 0 ] && [ "$ingress_refused" = 0 ]
  check $? "other-role-unchanged: adding B -> A left zone A's attested egress pods and zone B's attested ingress pods as they were (same pods, same generation), and the A -> B channels open before it still carry A -> B (no new channel, no refusal)" \
    "zone A egress '$base_a' -> '$now_a' (generation $base_ga -> $now_ga), zone B ingress '$base_b' -> '$now_b' (generation $base_gb -> $now_gb), A -> B answered $ab_ok of 4, decisions since the baseline at zone A's egress $new_channels, at zone B's ingress $ingress_refused"
fi

# --- request-through-channel and records-per-hop ---------------------------------------------------------
t1=$(now); sleep 1
n1=$(nonce)
call ztd-connector-gateway "/echo?msg=through-channel-$n1"
[ "$status" = 200 ] && [[ "$body" == *"through-channel-$n1"* ]]
check $? "request-through-channel: zone $CZ's caller -> ztd-connector-gateway -> attested egress -> channel -> attested ingress -> ztd-edge -> Participant, answered 200" \
  "status ${status:-000}, body $body"
sleep 3
gw_rec=$(settle hop_record "$n1" envoy_records ztd-connector-gateway "$t1")
edge_rec=$(settle hop_record "$n1" entry_records "$t1")
left=$(attested "$cz" "$cns" egress "$t1" | jq -c 'select(.decision == "established")' | tail -1)
right=$(attested "$ez" "$ens" ingress "$t1" | jq -c 'select(.decision == "established")' | tail -1)
allowed=""
[ "$direction" = a-b ] && allowed=$(allow_events "$t1" | jq -c --arg id "$LISTED" 'select(.payload.state == "allowed" and ((.payload.detail // "") | contains("peer=" + $id)))' | tail -1)
{ echo "$gw_rec"; echo "$left"; echo "$right"; [ "$direction" = a-b ] && echo "$allowed"; echo "$edge_rec"; } >"$EVID/records-through-channel.jsonl"
[ -n "$gw_rec" ] && [ -n "$egress_ip" ] && jq -e --arg s "$SERVER_NAME" --arg u "$egress_ip:8080" --arg r "egress:$peer" \
    '(.status | tostring) == "200" and .peer == $s and .role == $r and .upstream == $u' <<<"$gw_rec" >/dev/null \
  && [ -n "$left" ] && [ -n "$right" ] && [ "$(jq -r .binding <<<"$left")" = "$(jq -r .binding <<<"$right")" ] \
  && [ "$(jq -r .reason <<<"$left")" = mutual_attestation ] && [ "$(jq -r .reason <<<"$right")" = mutual_attestation ] \
  && [ "$(jq -r .tlsVersion <<<"$left")" = 772 ] && [ "$(jq -r .tlsVersion <<<"$right")" = 772 ] \
  && { [ "$direction" = b-a ] || [ -n "$allowed" ]; } && [ -n "$edge_rec" ] && [ -n "$participant_ip" ] \
  && jq -e --arg p "$participant_ip:$participant_port" '(.status | tostring) == "200" and .role == "ingress" and .upstream == $p' <<<"$edge_rec" >/dev/null
rc=$?
if [ "$direction" = a-b ]; then
  check $rc "records-per-hop: the zone gateway's record (peer $SERVER_NAME, upstream the local attested egress Service), one channel at both attested gateways (same binding, mutual attestation, TLS 1.3), the allow list's allowed decision for $LISTED, the entry's record" \
    "gateway $gw_rec | egress $left | ingress $right | allow list $allowed | entry $edge_rec"
else
  check $rc "records-per-hop: the zone gateway's record (peer $SERVER_NAME, upstream the local attested egress Service), one channel at both attested gateways (same binding, mutual attestation, TLS 1.3), the entry's record (upstream the Participant's Service); no allow list on B -> A" \
    "gateway $gw_rec | egress $left | ingress $right | entry $edge_rec"
fi

# --- allow-list-refuses (a-b only: B -> A runs without the TRAIN allow list) --------------------------------
if [ "$direction" = a-b ]; then
  t2=$(now); sleep 1
  n2=$(nonce)
  call ztd-unlisted-gateway "/echo?msg=unlisted-$n2"
  sleep 3
  denied=$(allow_events "$t2" | jq -c --arg id "$UNLISTED" 'select(.payload.state == "denied" and .payload.reason_code == "CHAN-ZONE-UNKNOWN" and ((.payload.detail // "") | contains("peer=" + $id)))' | tail -1)
  edge_rec=$(settle hop_record "$n2" entry_records "$t2")
  { echo "$denied"; echo "$edge_rec"; } >"$EVID/records-allow-list.jsonl"
  [ "$status" = 403 ] && [ "$reason" = CHAN-ZONE-UNKNOWN ] && [[ "$body" != *"unlisted-$n2"* ]] && [ -n "$denied" ] \
    && jq -e '(.status | tostring) == "403"' <<<"$edge_rec" >/dev/null 2>&1
  check $? "allow-list-refuses: through the channel, a counter-connector the trust list does not name ($UNLISTED) is refused 403 CHAN-ZONE-UNKNOWN, as without the channel" \
    "status ${status:-000}, reason ${reason:-none}, decision ${denied:-none}"
fi

# --- entry-not-reachable -----------------------------------------------------------------------------------
svc=$("$ez" -n "$ens" get service ztd-edge -o json 2>/dev/null)
exposed=$("$ez" -n "$ens" get services -o json | jq -r '.items[] | select(.spec.type == "LoadBalancer" or .spec.type == "NodePort") | .metadata.name' | sort | paste -sd' ' -)
# A meshed workload of the entry's namespace with a lane to the entry (both ends of it: ztd-m3-b denies by
# default; ztd-data admits its own pods, and the lane adds nothing there) and, in a-b, the client
# certificate of the listed zone gateway, which the entry accepts through the channel (request-through-
# channel): only the mesh's rule for the entry, the attested ingress's identity only, refuses it. With that
# rule widened to the namespace the same probe is answered 200. In b-a the entry asks for no client
# certificate, and the probe presents none.
"$ez" -n "$ens" apply -f - >/dev/null <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: ztd-probe-to-entry}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: ztd-probe}}
  policyTypes: [Egress]
  egress: [{to: [{podSelector: {matchLabels: {app.kubernetes.io/name: ztd-edge}}}], ports: [{protocol: TCP, port: 8443}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: ztd-probe-into-entry}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: ztd-edge}}
  policyTypes: [Ingress]
  ingress: [{from: [{podSelector: {matchLabels: {app.kubernetes.io/name: ztd-probe}}}], ports: [{protocol: TCP, port: 8443}]}]
EOF
if [ "$direction" = a-b ]; then
  a -n ztd-data get secret ztd-connector-gateway-client-tls -o json \
    | jq '{apiVersion, kind, type, data, metadata: {name: "ztd-probe-client-tls", namespace: "ztd-m3-b"}}' | b apply -f - >/dev/null 2>&1
  probe_tls=(--cert /tls/tls.crt --key /tls/tls.key) probe_with="the listed gateway's client certificate"
  probe_volume='volumeMounts: [{name: tls, mountPath: /tls, readOnly: true}]'
  probe_volumes='volumes: [{name: tls, secret: {secretName: ztd-probe-client-tls}}]'
else
  probe_tls=() probe_with="no client certificate" probe_volume="" probe_volumes=""
fi
"$ez" -n "$ens" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ztd-probe
  labels: {app.kubernetes.io/name: ztd-probe, spiffe.io/spire-managed-identity: "true"}
  annotations: {sidecar.istio.io/nativeSidecar: "true"}
spec:
  restartPolicy: Never
  containers:
    - name: probe
      image: $CURL_IMAGE
      command: [sleep, "600"]
      $probe_volume
  $probe_volumes
EOF
tp=$(now); sleep 1
np=$(nonce)
probe_out="not ready"
if "$ez" -n "$ens" wait --for=condition=Ready pod/ztd-probe --timeout=180s >/dev/null 2>&1; then
  meshed=$("$ez" -n "$ens" get pod ztd-probe -o json | jq -r '[(.spec.initContainers // [])[], .spec.containers[] | .name] | join(",")')
  probe_out=$("$ez" -n "$ens" exec ztd-probe -c probe -- curl -sk -m 20 ${probe_tls[@]+"${probe_tls[@]}"} -o /dev/null \
    -w 'status=%{http_code}' "https://ztd-edge:8443/echo?msg=probe-$np" 2>&1 || true)
fi
sleep 12   # the entry's access log is flushed on an interval: a record of the probe would be there by now
probe_rec=$(hop_record "$np" entry_records "$tp" | tail -1)
echo "probe in $ens (containers ${meshed:-none}, $probe_with) -> ztd-edge:8443: $probe_out, entry record: ${probe_rec:-none}" >>"$EVID/calls.txt"
jq -e '.spec.type == "ClusterIP" and ([.spec.ports[] | select(.nodePort)] | length == 0) and ((.spec.externalIPs // []) | length == 0)' <<<"$svc" >/dev/null \
  && [ "$exposed" = ztd-atls-gateway-ingress ] && [[ "${meshed:-}" == *istio-proxy* ]] && [[ "$probe_out" == *"status=000"* ]] && [ -z "$probe_rec" ]
rc=$?
if [ "$direction" = a-b ]; then
  check $rc "entry-not-reachable: ztd-edge is ClusterIP only, the namespace's one exposed Service is the attested ingress, and another meshed workload of ztd-m3-b given a lane to it and a client certificate the entry accepts gets no answer and leaves no record at the entry" \
    "service $(jq -c '{type: .spec.type, ports: .spec.ports}' <<<"$svc"), exposed '$exposed', probe containers ${meshed:-none}, probe $probe_out, entry record ${probe_rec:-none}"
else
  check $rc "entry-not-reachable: zone A's ztd-edge is ClusterIP only, the namespace's one exposed Service is the attested ingress, and another meshed workload of ztd-data given a lane to it (the entry asks for no client certificate) gets no answer and leaves no record at the entry" \
    "service $(jq -c '{type: .spec.type, ports: .spec.ports}' <<<"$svc"), exposed '$exposed', probe containers ${meshed:-none}, probe $probe_out, entry record ${probe_rec:-none}"
fi
"$ez" -n "$ens" delete pod ztd-probe --ignore-not-found --wait=false >/dev/null 2>&1
"$ez" -n "$ens" delete networkpolicy ztd-probe-to-entry ztd-probe-into-entry --ignore-not-found >/dev/null 2>&1

# --- no-lane-out ---------------------------------------------------------------------------------------------
policies=$("$cz" -n "$cns" get networkpolicy,ciliumnetworkpolicy -o json | jq -c '[.items[]
  | select(.metadata.name | startswith("ztd-connector-gateway") or startswith("ztd-unlisted-gateway"))]')
addressed=$(jq -r '[.[] | select(tostring | test("toCIDR|ipBlock|fromCIDR|toEntities|toFQDNs")) | .metadata.name] | join(" ")' <<<"$policies")
by_account=$("$cz" -n "$cns" get ciliumnetworkpolicy -o json | jq -r '[.items[]
  | select(.spec.endpointSelector.matchLabels["io.cilium.k8s.policy.serviceaccount"] // "" | test("^ztd-(connector|unlisted)-gateway$")) | .metadata.name] | join(" ")')
before=$(attested "$ez" "$ens" ingress "$started" | jq -c 'select(.decision == "refused")' | wc -l | tr -d ' ')
impostor_out=$("$cz" -n "$cns" run ztd-impostor --rm -i --restart=Never --quiet --pod-running-timeout=3m --image "$CURL_IMAGE" \
  --labels app.kubernetes.io/name=ztd-connector-gateway,spiffe.io/spire-managed-identity=true \
  --annotations sidecar.istio.io/nativeSidecar=true \
  --overrides '{"spec":{"serviceAccountName":"ztd-connector-gateway"}}' \
  -- curl -sk -m 20 -o /dev/null -w 'status=%{http_code}' "https://$PEER_ADDRESS:$PEER_PORT/" 2>&1 || true)
sleep 3
after=$(attested "$ez" "$ens" ingress "$started" | jq -c 'select(.decision == "refused")' | wc -l | tr -d ' ')
echo "impostor with the zone gateway's account -> zone $EZ's attested ingress: ${impostor_out//$PEER_ADDRESS/<peer>}" >>"$EVID/calls.txt"
# Each zone gateway in the channel mode renders three network policies (-callers, -channel, -dns).
[ "$(jq length <<<"$policies")" -ge $((3 * ${#gateways[@]})) ] && [ -z "$addressed" ] && [ -z "$by_account" ] \
  && [[ "$impostor_out" == *"status=000"* ]] && [ "$after" = "$before" ]
check $? "no-lane-out: no policy of the zone gateways names an address or selects their accounts out of the cluster, and a pod with the zone gateway's account and labels does not reach zone $EZ's attested ingress" \
  "policies $(jq -r '[.[].metadata.name] | join(" ")' <<<"$policies"), addressed '$addressed', by account '$by_account', impostor $impostor_out, ingress refusals $before -> $after"

# --- channel-recovers ---------------------------------------------------------------------------------------
old=$("$cz" -n "$cns" get pods -l "app.kubernetes.io/name=atls-gateway,app.kubernetes.io/component=egress,!ztd.facis.io/probe" -o jsonpath='{.items[*].metadata.name}')
"$cz" -n "$cns" delete pod -l "app.kubernetes.io/name=atls-gateway,app.kubernetes.io/component=egress,!ztd.facis.io/probe" --wait=true >/dev/null 2>&1
"$cz" -n "$cns" rollout status deploy/ztd-atls-gateway-egress --timeout=240s >/dev/null 2>&1
t3=$(now)
for _ in $(seq 1 60); do
  attested "$cz" "$cns" egress "$t3" | jq -e 'select(.decision == "started")' >/dev/null 2>&1 && break
  "$cz" -n "$cns" logs -l "app.kubernetes.io/name=atls-gateway,app.kubernetes.io/component=egress,!ztd.facis.io/probe" -c atls-gateway --tail=-1 2>/dev/null \
    | jq -e 'select(.decision == "started")' >/dev/null 2>&1 && break
  sleep 2
done
new=$("$cz" -n "$cns" get pods -l "app.kubernetes.io/name=atls-gateway,app.kubernetes.io/component=egress,!ztd.facis.io/probe" -o jsonpath='{.items[*].metadata.name}')
n3=$(nonce)
call ztd-connector-gateway "/echo?msg=after-cut-$n3"
[ "$status" = 200 ] && [[ "$body" == *"after-cut-$n3"* ]] && [ -n "$new" ] && [ "$new" != "$old" ]
first=$(jq -r '.binding // empty' <<<"$left" 2>/dev/null)
# shellcheck disable=SC2317,SC2329 # invoked through settle
established() { # BINDING ZONE NAMESPACE ROLE SINCE: the established decisions, of that binding when given
  local binding=$1; shift
  attested "$@" | jq -c --arg b "$binding" 'select(.decision == "established" and ($b == "" or .binding == $b))'
}
new_left=$(settle established "" "$cz" "$cns" egress "$t3")
new_binding=$(jq -r '.binding // empty' <<<"$new_left" 2>/dev/null)
new_right=""
[ -n "$new_binding" ] && new_right=$(settle established "$new_binding" "$ez" "$ens" ingress "$t3")
{ echo "$new_left"; echo "$new_right"; } >"$EVID/records-channel-recovers.jsonl"
[ "$status" = 200 ] && [[ "$body" == *"after-cut-$n3"* ]] && [ -n "$new" ] && [ "$new" != "$old" ] \
  && [ -n "$new_binding" ] && [ -n "$first" ] && [ "$new_binding" != "$first" ] && [ -n "$new_right" ] \
  && [ "$(jq -r .reason <<<"$new_left")" = mutual_attestation ] && [ "$(jq -r .reason <<<"$new_right")" = mutual_attestation ]
check $? "channel-recovers: with the attested egress pod replaced (its channels cut), the next request is answered 200 without a caller error, over a new channel recorded at both attested gateways" \
  "pods '$old' -> '$new', status ${status:-000}, body $body, first binding ${first:-none}, new egress ${new_left:-none}, new ingress ${new_right:-none}"

# --- role-isolation and a-b-again (b-a) ---------------------------------------------------------------------
if [ "$direction" = b-a ]; then
  # Each role's pods of both zones under the role's own account.
  accounts=""
  for z in a b; do
    zns=ztd-data; [ "$z" = b ] && zns=ztd-m3-b
    for role in ingress egress; do
      got=$("$z" -n "$zns" get pods -l "app.kubernetes.io/name=atls-gateway,app.kubernetes.io/component=$role,!ztd.facis.io/probe" \
        -o jsonpath='{range .items[*]}{.spec.serviceAccountName}{"\n"}{end}' 2>/dev/null | sort -u | paste -sd, -)
      accounts+="zone ${z^^} $role: ${got:-none}; "
      [ "$got" = "atls-gateway-$role" ] || accounts+="(want atls-gateway-$role) "
    done
  done
  # A meshed pod beside zone A's entry with one role's account and labels (and a label of its own), never
  # Ready, so no Service of the attested gateway routes to it, and given a lane to the entry at both ends:
  # only the entry's mesh rule, the ingress role's identity alone, decides. With the egress role's account
  # it gets no answer and leaves no record; with the ingress role's, the control, it is answered.
  # role_probe ROLE: sets probe_out, probe_meshed, probe_rec.
  role_probe() {
    local role=$1 n t
    a -n ztd-data apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: ztd-role-probe-to-entry}
spec:
  podSelector: {matchLabels: {ztd.facis.io/probe: role}}
  policyTypes: [Egress]
  egress: [{to: [{podSelector: {matchLabels: {app.kubernetes.io/name: ztd-edge}}}], ports: [{protocol: TCP, port: 8443}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: ztd-role-probe-into-entry}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: ztd-edge}}
  policyTypes: [Ingress]
  ingress: [{from: [{podSelector: {matchLabels: {ztd.facis.io/probe: role}}}], ports: [{protocol: TCP, port: 8443}]}]
---
apiVersion: v1
kind: Pod
metadata:
  name: ztd-$role-role-probe
  labels: {app.kubernetes.io/name: atls-gateway, app.kubernetes.io/component: $role, ztd.facis.io/probe: role, spiffe.io/spire-managed-identity: "true"}
  annotations: {sidecar.istio.io/nativeSidecar: "true"}
spec:
  restartPolicy: Never
  serviceAccountName: atls-gateway-$role
  readinessGates: [{conditionType: ztd.facis.io/never-an-endpoint}]
  containers:
    - name: probe
      image: $CURL_IMAGE
      command: [sleep, "600"]
EOF
    t=$(now); sleep 1
    n=$(nonce)
    probe_out="not running" probe_meshed=""
    if a -n ztd-data wait --for=condition=ContainersReady "pod/ztd-$role-role-probe" --timeout=180s >/dev/null 2>&1; then
      probe_meshed=$(a -n ztd-data get pod "ztd-$role-role-probe" -o json | jq -r '[(.spec.initContainers // [])[], .spec.containers[] | .name] | join(",")')
      probe_out=$(a -n ztd-data exec "ztd-$role-role-probe" -c probe -- curl -sk -m 20 -o /dev/null \
        -w 'status=%{http_code}' "https://ztd-edge:8443/echo?msg=$role-role-$n" 2>&1 || true)
    fi
    sleep 12   # the entry's access log is flushed on an interval
    probe_rec=$(hop_record "$n" entry_records "$t" | tail -1)
    # Gone before the next read of the role's records: a pod with the role's labels and no gateway
    # container would fail every read of the role's logs by label.
    a -n ztd-data delete pod "ztd-$role-role-probe" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1
    echo "role-isolation: $role-role pod (containers ${probe_meshed:-none}) -> zone A's ztd-edge:8443: $probe_out, entry record: ${probe_rec:-none}" >>"$EVID/calls.txt"
  }
  role_probe egress
  egress_out=$probe_out egress_meshed=$probe_meshed egress_rec=$probe_rec
  role_probe ingress
  a -n ztd-data delete networkpolicy ztd-role-probe-to-entry ztd-role-probe-into-entry --ignore-not-found >/dev/null 2>&1
  echo "role-isolation: $accounts" >>"$EVID/calls.txt"
  [[ "$accounts" != *want* ]] && [[ "$egress_meshed" == *istio-proxy* ]] && [[ "$egress_out" == *"status=000"* ]] && [ -z "$egress_rec" ] \
    && [[ "$probe_meshed" == *istio-proxy* ]] && [[ "$probe_out" == *"status=200"* ]] && [ -n "$probe_rec" ]
  check $? "role-isolation: each attested role's pods run under their own account in both zones; beside zone A's entry, with a lane to it, a meshed pod with the egress role's account and labels gets no answer and leaves no record, and the same pod with the ingress role's is answered" \
    "${accounts}egress-role probe (containers ${egress_meshed:-none}) $egress_out, entry record ${egress_rec:-none}; ingress-role control (containers ${probe_meshed:-none}) $probe_out, entry record ${probe_rec:-none}"

  # A -> B once more, after everything B -> A did.
  n4=$(nonce)
  a -n ztd-data exec deploy/ztd-caller -c caller -- curl -s -m 60 -i "http://ztd-connector-gateway:8080/echo?msg=a-b-again-$n4" 2>/dev/null \
    | tr -d '\r' >"$EVID/answer" || true
  ab_status=$(sed -n '1s/^HTTP[^ ]* \([0-9]*\).*/\1/p' "$EVID/answer") ab_body=$(sed '1,/^$/d' "$EVID/answer" | head -c 300)
  echo "zone A ztd-connector-gateway /echo?msg=a-b-again-$n4: ${ab_status:-000} $ab_body" >>"$EVID/calls.txt"
  [ "$ab_status" = 200 ] && [[ "$ab_body" == *"a-b-again-$n4"* ]]
  check $? "a-b-again: after B -> A, zone A's caller -> ztd-connector-gateway -> channel -> zone B's ztd-edge -> Participant is still answered 200" \
    "status ${ab_status:-000}, body $ab_body"
fi

# --- records -------------------------------------------------------------------------------------------------
# The last request's records, waited for as the first request's were, before the run's records are read.
settle hop_record "$n3" envoy_records ztd-connector-gateway "$started" >/dev/null
settle hop_record "$n3" entry_records "$started" >/dev/null
for gw in "${gateways[@]}"; do envoy_records "$gw" "$started" >"$EVID/records-$gw.jsonl"; done
entry_records "$started" >"$EVID/records-ztd-edge.jsonl"
[ "$direction" = a-b ] && allow_events "$started" >"$EVID/decisions-allow-list.jsonl"
attested "$cz" "$cns" egress "$started" >"$EVID/decisions-$cz-egress.jsonl"
attested "$ez" "$ens" ingress "$started" >"$EVID/decisions-$ez-ingress.jsonl"
rm -f "$EVID/answer"
redact "$EVID"/*.jsonl "$EVID/calls.txt" "$EVID/verdict.txt"
jq -n --arg started "$started" --arg ended "$(now)" --arg commit "$(git rev-parse HEAD)" --arg direction "$direction" \
  --argjson dirty "$([ -z "$(git status --porcelain)" ] && echo false || echo true)" \
  --arg k8s "$(a version -o json 2>/dev/null | jq -r .serverVersion.gitVersion)" --arg kind_node "$KIND_NODE_IMAGE" \
  --arg envoy "$ENVOY_IMAGE" --arg images "${IMAGES:-}" --argjson failures "$failures" \
  '{proof: "verify-connector-channel", direction: $direction, started: $started, ended: $ended, commit: $commit, dirty: $dirty,
    kubernetes: $k8s, kind_node_image: $kind_node, envoy: $envoy, images: $images, failures: $failures}' >"$EVID/environment.json"
if [ "$failures" -eq 0 ]; then echo "verdict: all checks passed" | tee -a "$EVID/verdict.txt"
else echo "verdict: $failures check(s) failed" | tee -a "$EVID/verdict.txt"; fi
exit "$failures"
