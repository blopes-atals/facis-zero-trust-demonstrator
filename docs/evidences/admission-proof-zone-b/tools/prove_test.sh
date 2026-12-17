#!/usr/bin/env bash
# Tests prove.sh against a simulated kubectl: no cluster is contacted and no request is forwarded.
# Each case changes one answer; only "normal", "cold" and "lost" may end in VERDICT PASS.
#
#   prove_test.sh [work directory]    default: a new temporary directory, kept for reading
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/../../../.." && pwd)
work=${1:-$(mktemp -d)}; mkdir -p "$work/bin" && work=$(cd "$work" && pwd)
export STATE="$work/state" KEY="$repo/docs/contracts/keys/interim-cosign.pub"
REAL_OPENSSL=$(command -v openssl); export REAL_OPENSSL
R=ghcr.io/fune5tiatlas/facis-zero-trust-demonstrator
D=$(printf 'a%.0s' $(seq 64)); F=sha256:3e9b4b680bfc9fb5269227cffbd6d42be39fbf7c0b908123913864aa4447e764
export R D F
: > "$work/kubeconfig"

cat > "$work/bin/openssl" <<'STUB'
#!/usr/bin/env bash
[ "$CASE" != openssl ] || exit 1
exec "$REAL_OPENSSL" "$@"
STUB
cat > "$work/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
args="$*"; S=ztd-admission-proof-signed U=ztd-admission-proof-unsigned
has() { [ -e "$STATE/$1" ]; }
nf() { echo 'Error from server (NotFound): pods not found' >&2; exit 1; }
denied='Error from server (Forbidden): error when creating "STDIN": admission webhook "validation.gatekeeper.sh" denied the request: '
deny() { printf '%s%s\n' "$denied" "$1" >&2; exit 1; }
unsigned="[ztd-verified-images] ADM-UNSIGNED: no valid signature by a trusted key for $R/fixtures/unsigned@$F"
down='[ztd-verified-images] ADM-PROVIDER-DOWN: verification did not finish within 1s'
once() { has "once-$1" && return 1; : > "$STATE/once-$1"; }
pods() { printf '{"items":[{"metadata":{"name":"ztd-guard-1","uid":"u1"},"spec":{"initContainers":[{"name":"istio-proxy","image":"%s/proxy-runtime@sha256:%s"}],"containers":[{"name":"g","image":"x"}]},"status":{"containerStatuses":[{"restartCount":%s}]}}]}\n' "$R" "$D" "$1"; }
case "$args" in
  *" create -f -"*)
    body=$(cat)
    case "$body" in
      *"name: $U"*)
        echo asked >> "$STATE/unsigned-asked"
        case "$CASE" in
          admitted) : > "$STATE/unsigned"; echo created; exit 0 ;;
          down) deny "$down" ;;
          webhook) echo 'Error from server (InternalError): Internal error occurred: failed calling webhook "validation.gatekeeper.sh": context deadline exceeded' >&2; exit 1 ;;
          network) echo 'Unable to connect to the server: dial tcp 192.0.2.7:443: i/o timeout' >&2; exit 1 ;;
          late) if once late; then : > "$STATE/unsigned"; echo 'Get "https://api.zone.example.test:443/x": net/http: request timed out' >&2; exit 1; fi
            echo 'Error from server (AlreadyExists): pods already exists' >&2; exit 1 ;;
          stored) if once stored; then : > "$STATE/unsigned"; echo 'Get "https://api.zone.example.test:443/x": net/http: request timed out' >&2; exit 1; fi ;;
          mesh) echo 'Error from server (Forbidden): pods is forbidden: ValidatingAdmissionPolicy proxy-takes-spire-socket denied request: capture rule' >&2; exit 1 ;;
          two) deny "$unsigned"$'\n''[ztd-naming] bad name' ;;
          otherimage) deny "[ztd-verified-images] ADM-UNSIGNED: no valid signature by a trusted key for $R/proxy-runtime@sha256:$D" ;;
          both) deny "$unsigned"$'\n'"[ztd-verified-images] ADM-UNSIGNED: no valid signature by a trusted key for $R/proxy-runtime@sha256:$D" ;;
          cold) once cold && deny "$down" ;;
        esac
        deny "$unsigned" ;;
      *"name: $S"*)
        case "$CASE" in
          refused) deny "[ztd-verified-images] ADM-UNSIGNED: no valid signature by a trusted key for $R/fixtures/app@$F" ;;
          foreign) : > "$STATE/signed"; echo 'Error from server (AlreadyExists): pods already exists' >&2; exit 1 ;;
          lost) if once lost; then : > "$STATE/signed"; echo 'Get "https://api.zone.example.test:443/x": context deadline exceeded' >&2; exit 1; fi
            echo 'Error from server (AlreadyExists): pods already exists' >&2; exit 1 ;;
        esac
        : > "$STATE/signed"; echo created; exit 0 ;;
    esac ;;
  *" delete pod "*) echo "$args" >> "$STATE/deleted"; [ "$CASE" != nodelete ] || exit 1
    case "$args" in *"$U"*) [ ! -e "$STATE/unsigned" ] || mv "$STATE/unsigned" "$STATE/gone-u" ;; *) [ ! -e "$STATE/signed" ] || mv "$STATE/signed" "$STATE/gone-s" ;; esac; exit 0 ;;
  *" wait "*) [ "$CASE" != interrupted ] || { kill -TERM "$PPID"; sleep 1; }
    [ "$CASE" != notready ]; exit ;;
  *" exec "*) sa=default; [ "$CASE" != identity ] || sa=other
    printf '{"certificates":[{"cert_chain":[{"subject_alt_names":[{"uri":"spiffe://zone-b.trust.facis.cloud/ns/ztd-m3-b/sa/%s"}],"valid_from":"a","expiration_time":"b"}]}]}\n' "$sa"; exit 0 ;;
  *"get pod $S -o json"*) run=$F; [ "$CASE" != digest ] || run=sha256:$D
    side=$D; [ "$CASE" != sidecar ] || side=$(printf 'b%.0s' $(seq 64))
    printf '{"metadata":{"name":"s"},"spec":{"initContainers":[{"name":"istio-proxy","image":"%s/proxy-runtime@sha256:%s"}],"containers":[{"name":"app","image":"%s/fixtures/app@%s"}]},"status":{"phase":"Running","initContainerStatuses":[{"name":"istio-proxy","imageID":"p@sha256:%s","ready":true,"started":true,"state":{"running":{}}}],"containerStatuses":[{"name":"app","imageID":"a@%s","ready":true,"started":true,"state":{"running":{}}}]}}\n' "$R" "$side" "$R" "$F" "$side" "$run"; exit 0 ;;
  *"get pod $S "*) has signed || nf; echo pod; exit 0 ;;
  *"get pod $U "*) has unsigned || nf; echo pod; exit 0 ;;
  *"get ns kube-system"*) uid=a39ae8ea-ac02-4aec-9c13-cda127b17e2d; [ "$CASE" != cluster ] || uid=other
    echo "{\"metadata\":{\"uid\":\"$uid\"}}"; exit 0 ;;
  *"get ns ztd-m3-b"*) echo '{"metadata":{"name":"ztd-m3-b","uid":"n","labels":{"facis.ztd/admission-proof":"true","istio-injection":"enabled"}}}'; exit 0 ;;
  *"get configmap istio "*) td=zone-b.trust.facis.cloud; [ "$CASE" != trustdomain ] || td=zone-b.trust.invalid
    jq -n --arg m "accessLogFile: x"$'\n'"trustDomain: $td" '{data: {mesh: $m}}'; exit 0 ;;
  *validatingwebhookconfiguration*) echo '{"webhooks":[{"name":"validation.gatekeeper.sh","failurePolicy":"Fail"}]}'; exit 0 ;;
  *"get constraints"*) act=deny; [ "$CASE" != dryrun ] || act=dryrun
    jq -n --arg a "$act" '{items: [("ztd-allowed-repositories", "ztd-image-digest", "ztd-naming", "ztd-verified-images") | {kind: "K", metadata: {name: .}, spec: {enforcementAction: $a}}]}'; exit 0 ;;
  *applications.argoproj.io*) [ "$CASE" != noapps ] || { echo '{"items":[]}'; exit 0; }
    jq -n '{items: [("admission-constraints", "admission-exemptions", "admission-templates", "ztd-admission") | {metadata: {name: .}, spec: {source: {targetRevision: "b"}}, status: {sync: {revision: "r", status: "Synced"}, health: {status: "Healthy"}}}]}'; exit 0 ;;
  *"gatekeeper-system get deploy"*) [ "$CASE" != images ] || exit 1
    jq -n --arg d "$D" '{items: [("gatekeeper-audit", "gatekeeper-controller-manager", "ztd-admission-provider") | {metadata: {name: .}, status: {readyReplicas: 1}, spec: {template: {spec: {containers: [{image: ("i@sha256:" + $d)}]}}}}]}'; exit 0 ;;
  *"get configmap ztd-admission-provider-trust"*) list='[]'; [ "$CASE" != allowlist ] || list="[\"$R/fixtures/app@$F\"]"
    jq -n --rawfile key "$KEY" --argjson list "$list" --arg r "$R" '{data: {"policy.json": ({repositories: [$r], publicKeys: $key, allowedDigests: $list} | tojson)}}'; exit 0 ;;
  *"get pods"*) [ "$CASE" != nolist ] || exit 1
    if [ "$CASE" = restart ] && has unsigned-asked; then pods 1; else pods 0; fi; exit 0 ;;
esac
echo "the simulated kubectl has no answer for: $args" >&2; exit 9
STUB
chmod +x "$work/bin/kubectl" "$work/bin/openssl"

bad=0; n=0
# try <case> <expected exit> <pods left> <text the verdict must hold>
try() {
  local status left text ok=ok
  n=$((n + 1)); STATE="$work/state-$1"; mkdir "$STATE"
  CASE=$1 PAUSE=0 TRIES=3 PATH="$work/bin:$PATH" "$here/prove.sh" run "$work/kubeconfig" "$work/record-$1" > "$work/$1.log" 2>&1; status=$?
  left=0; [ ! -e "$STATE/signed" ] || left=$((left + 1)); [ ! -e "$STATE/unsigned" ] || left=$((left + 1))
  text=$(cat "$work/record-$1/verdict.txt")
  [ "$status" -eq "$2" ] && [ "$left" -eq "$3" ] && grep -qF -- "$4" <<<"$text" || ok=BAD
  if [ "$2" -eq 0 ]; then grep -q 'VERDICT PASS' <<<"$text" || ok=BAD; else ! grep -q 'VERDICT PASS' <<<"$text" || ok=BAD; fi
  # Nothing the run writes may hold an address, a host or a local path.
  ! grep -rqE '192\.0\.2\.|example\.test|/home/|/Users/' "$work/record-$1" || ok=BAD
  ! grep -rqF -- "$repo" "$work/record-$1" || ok=BAD
  [ "$ok" = ok ] || bad=$((bad + 1))
  printf '%-4s %-12s exit %s, pods left %s\n' "$ok" "$1" "$status" "$left"
}
try normal 0 0 'unsigned pod refused only because'
try cold 0 0 'no verdict (attempt 1), sent again'
try lost 0 0 'created by an attempt whose answer was lost'
try admitted 1 0 'unsigned pod admitted'
try down 1 0 'without a verdict'
try webhook 1 0 'without a verdict'
try network 1 0 'without a verdict'
try late 1 0 'unsigned pod admitted'
try stored 1 0 'an unsigned pod exists'    # admission answers the repeat before storage does
try mesh 1 0 'refused for another reason'
try two 1 0 'refused for another reason'
try otherimage 1 0 'refused for another reason'
try both 1 0 'refused for another reason'
try refused 1 0 'signed pod refused'
try notready 1 0 'not Ready in 180 s'
try identity 1 0 'does not show the identity'
try digest 1 0 'containers running their declared digest: expected'
try sidecar 1 0 "signed pod's sidecar image: expected"
try restart 1 0 "other pods changed"
try interrupted 130 0 'VERDICT FAIL: interrupted'
try foreign 1 1 'signed pod refused'       # a pod of the same name that this run did not create stays
try nodelete 1 1 'LEFT BEHIND'
for c in cluster:'not zone B' trustdomain:'trust domain of the mesh: expected' images:'admission-images.json: not read' noapps:'policy-source.json: not read' \
  openssl:'fingerprint could not be computed' nolist:'could not be listed' allowlist:'allowedDigests' dryrun:'constraints that deny'; do
  try "${c%%:*}" 1 0 "${c#*:}"
  [ ! -e "$work/record-${c%%:*}/signed-create.txt" ] || { echo "BAD  ${c%%:*} created a pod"; bad=$((bad + 1)); }
done
[ ! -e "$work/state-foreign/deleted" ] || { echo "BAD  foreign: a pod this run did not create was deleted"; bad=$((bad + 1)); }
echo "$n cases, $bad bad; records in $work"
[ "$bad" -eq 0 ]
