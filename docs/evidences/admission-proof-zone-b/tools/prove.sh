#!/usr/bin/env bash
# Signed-image admission proof in zone B's ztd-m3-b.
#
#   prove.sh check <kubeconfig> <record dir>   reads only: the state the proof relies on
#   prove.sh run   <kubeconfig> <record dir>   the same reads, then creates and deletes the proof pods
#
# The record directory must not exist. Exit 0: every check passed. Exit 1: a check failed, or a refusal
# was not for the signature. The record holds selected fields only: no address, no Secret, no token.
set -uo pipefail
umask 077
NS=ztd-m3-b
CLUSTER_UID=a39ae8ea-ac02-4aec-9c13-cda127b17e2d   # zone B's kube-system namespace
TRUST_DOMAIN=zone-b.trust.facis.cloud
IDENTITY="spiffe://$TRUST_DOMAIN/ns/$NS/sa/default"
SIGNED=ztd-admission-proof-signed UNSIGNED=ztd-admission-proof-unsigned
TRIES="${TRIES:-6}" PAUSE="${PAUSE:-5}"
here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/../../../.." && pwd)
manifests=$(cd "$here/../manifests" && pwd)
key="$repo/docs/contracts/keys/interim-cosign.pub"
[ $# -eq 3 ] || { sed -n '2,8p' "$0" >&2; exit 2; }
mode=$1; export KUBECONFIG=$2; out=$3
case "$mode" in check|run) ;; *) echo "first argument: check or run" >&2; exit 2 ;; esac
[ -r "$KUBECONFIG" ] || { echo "kubeconfig not readable" >&2; exit 2; }
for tool in kubectl jq openssl git; do command -v "$tool" >/dev/null || { echo "$tool is missing" >&2; exit 2; }; done
[ ! -e "$out" ] || { echo "the record directory exists: give a new one" >&2; exit 2; }
mkdir -p "$out" || exit 2

failures=0; own_signed=0; own_unsigned=0
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
# Addresses (IPv4, also with - or _, and IPv6), hosts in URLs and network errors, and local paths.
mask() {
  sed -E -e "s#${repo}#<repository>#g" -e 's#(/home|/Users)/[^/" ]+#<home>#g' \
    -e 's#(https?://|dial tcp )[^/" ]+#\1<host>#g' -e 's/lookup [^ :"]+/lookup <host>/g' \
    -e 's/(connection to the server )[^ ]+/\1<host>/g' -e 's/x509: .*/x509: <certificate error>/' \
    -e 's/([0-9]{1,3}[._-]){3}[0-9]{1,3}/<address>/g' \
    -e 's/([0-9a-fA-F]{1,4}:){3,7}[0-9a-fA-F]{1,4}/<address>/g' -e 's/([0-9a-fA-F]{1,4}:)+:[0-9a-fA-F:]*/<address>/g'
}
note() { echo "$(now) $(mask <<<"$*")" | tee -a "$out/verdict.txt"; }
pass() { note "PASS  $*"; }
fail() { note "FAIL  $*"; failures=$((failures + 1)); }
expect() { if [ -n "$2" ] && [ "$2" = "$3" ]; then pass "$1: $2"; else fail "$1: expected '$3', read '$2'"; fi; }
k() { kubectl --request-timeout=30s "$@"; }
# record <file> <jq filter> <kubectl arguments>: writes the selected fields of a read. An unread, empty
# or invalid answer is a failure and is recorded as null: no later check takes it for a good one.
record() {
  local file=$1 filter=$2 raw fields; shift 2
  if raw=$(k "$@" -o json 2>/dev/null) && fields=$(jq "$filter" <<<"$raw" 2>/dev/null) \
    && jq -e 'length > 0' <<<"$fields" >/dev/null 2>&1; then
    mask <<<"$fields" > "$out/$file"
  else
    echo null > "$out/$file"; fail "$file: not read"; return 1
  fi
}
fingerprint() { openssl pkey -pubin -outform DER 2>/dev/null | openssl dgst -sha256 2>/dev/null | awk '{print $NF}'; }
workloads() { # file: every other pod of the namespace, its identity and restarts
  local raw
  raw=$(k -n "$NS" get pods -o json 2>/dev/null) && jq -r --arg a "$SIGNED" --arg b "$UNSIGNED" '.items[]
    | select(.metadata.name != $a and .metadata.name != $b)
    | [.metadata.name, .metadata.uid, ([.status.containerStatuses[]?, .status.initContainerStatuses[]? | .restartCount] | add // 0)] | @tsv' \
    <<<"$raw" | sort > "$1" && [ -s "$1" ]
}
absent() { # pod name: 0 only when the API server answers NotFound
  local answer
  if answer=$(k -n "$NS" get pod "$1" -o name 2>&1); then return 1; fi
  case "$answer" in *NotFound*) return 0 ;; *) return 1 ;; esac
}
# Deletes only the pods this run created, or may have created (a create whose answer was lost).
remove() {
  local p n names=""
  trap '' INT TERM HUP
  [ "$own_signed" -eq 0 ] || names="$SIGNED"
  [ "$own_unsigned" -eq 0 ] || names="$names $UNSIGNED"
  own_signed=0; own_unsigned=0
  for p in $names; do
    for n in 1 2 3; do
      k -n "$NS" delete pod "$p" --ignore-not-found --wait=true --timeout=60s --request-timeout=90s >/dev/null 2>&1
      absent "$p" && break
      [ "$n" -eq 3 ] || sleep "$PAUSE"
    done
    absent "$p" || note "LEFT BEHIND, or could not be read: kubectl -n $NS delete pod $p"
  done
}
trap remove EXIT
trap 'note "VERDICT FAIL: interrupted"; exit 130' INT TERM HUP

# --- The state the proof relies on (reads) ---
changed=$(git -C "$repo" status --porcelain -- "$here" "$manifests" "$key" 2>/dev/null)
note "mode $mode, namespace $NS, commit $(git -C "$repo" rev-parse HEAD 2>/dev/null || echo unknown)${changed:+, with uncommitted changes to the script, the manifests or the key}"
expect "cluster (kube-system UID)" "$(k get ns kube-system -o json 2>/dev/null | jq -r '.metadata.uid')" "$CLUSTER_UID"
[ "$failures" -eq 0 ] || { note "VERDICT FAIL: not zone B, or not reachable; nothing else was read"; exit 1; }
expect "trust domain of the mesh" "$(k -n istio-system get configmap istio -o json 2>/dev/null | jq -r '.data.mesh' | awk '$1 == "trustDomain:" {print $2}' | tr -d '"')" "$TRUST_DOMAIN"
record namespace.json '{name: .metadata.name, uid: .metadata.uid, labels: .metadata.labels}' get ns "$NS"
expect "$NS labelled for admission" "$(jq -r '.labels["facis.ztd/admission-proof"]? // "none"' "$out/namespace.json")" true
expect "$NS injects the sidecar" "$(jq -r '.labels["istio-injection"]? // "none"' "$out/namespace.json")" enabled
for p in "$SIGNED" "$UNSIGNED"; do if absent "$p"; then pass "$p does not exist"; else fail "$p exists, or could not be read"; fi; done

record webhook.json '[.webhooks[] | select(.name == "validation.gatekeeper.sh")
  | {name, failurePolicy, timeoutSeconds, namespaceSelector, rules}]' \
  get validatingwebhookconfiguration gatekeeper-validating-webhook-configuration
expect "webhook failure policy" "$(jq -r '.[0].failurePolicy?' "$out/webhook.json")" Fail
record constraints.json '[.items[] | {kind, name: .metadata.name, uid: .metadata.uid, generation: .metadata.generation,
  enforcementAction: .spec.enforcementAction, match: .spec.match, parameters: .spec.parameters,
  auditTimestamp: .status.auditTimestamp, totalViolations: .status.totalViolations}]' get constraints
expect "constraints that deny" "$(jq -r '[.[]? | select(.enforcementAction == "deny") | .name] | sort | join(" ")' "$out/constraints.json")" \
  "ztd-allowed-repositories ztd-image-digest ztd-naming ztd-verified-images"
record policy-source.json '[.items[] | select(.metadata.name | test("admission")) | {name: .metadata.name,
  targetRevision: .spec.source.targetRevision, revision: .status.sync.revision, sync: .status.sync.status, health: .status.health.status}]' \
  -n argocd get applications.argoproj.io
expect "policy applications Synced and Healthy" "$(jq -r '[.[]? | select(.sync == "Synced" and .health == "Healthy") | .name] | sort | join(" ")' "$out/policy-source.json")" \
  "admission-constraints admission-exemptions admission-templates ztd-admission"
record admission-images.json '[.items[] | {name: .metadata.name, ready: (.status.readyReplicas // 0), images: [.spec.template.spec.containers[].image]}]' \
  -n gatekeeper-system get deploy
expect "admission components ready, every image by digest" "$(jq -r '[.[]? | select(.ready > 0 and (.images | length > 0 and all(test("@sha256:[0-9a-f]{64}$")))) | .name] | sort | join(" ")' "$out/admission-images.json")" \
  "gatekeeper-audit gatekeeper-controller-manager ztd-admission-provider"
record sidecar.json '[.items[].spec | (.initContainers[]?, .containers[]) | select(.name == "istio-proxy") | .image] | unique' -n "$NS" get pods
sidecar=$(jq -r 'if length == 1 then .[0] else "several" end' "$out/sidecar.json" 2>/dev/null)
if [[ "$sidecar" =~ @sha256:[0-9a-f]{64}$ ]]; then pass "one sidecar image in $NS: $sidecar"; else fail "sidecar images in $NS: expected one, by digest"; fi

# The trust policy: one key, the committed interim key, and no image admitted without a signature.
trust=$(k -n gatekeeper-system get configmap ztd-admission-provider-trust -o json 2>/dev/null | jq -r '.data["policy.json"]')
live=$(jq -r '.publicKeys | if type == "array" then join("\n") else . end' <<<"$trust" 2>/dev/null)
expect "keys the provider trusts" "$(grep -c 'BEGIN PUBLIC KEY' <<<"$live")" 1
live_fp=$(fingerprint <<<"$live"); repo_fp=$(fingerprint < "$key")
if [[ "$live_fp" =~ ^[0-9a-f]{64}$ ]]; then expect "trusted key fingerprint equals the interim key's" "$live_fp" "$repo_fp"; else fail "the trusted key's fingerprint could not be computed"; fi
if fields=$(jq --arg live "$live_fp" --arg repo "$repo_fp" '{key: "interim key (docs/contracts/keys/interim-cosign.pub), not the client trust chain",
    fingerprint: "SHA-256 of the public key in DER form", liveFingerprint: $live, repositoryFingerprint: $repo,
    trustedRepositories: .repositories, allowedDigests: (.allowedDigests // [])}' <<<"$trust" 2>/dev/null) && [ -n "$fields" ]; then
  mask <<<"$fields" > "$out/trust.json"
  expect "images admitted without a signature (allowedDigests)" "$(jq '.allowedDigests | length' "$out/trust.json")" 0
else
  echo null > "$out/trust.json"; fail "trust.json: not read"
fi

# The two pods may differ only in their name and in the repository of the image.
strip() { sed -e "s/$SIGNED/NAME/; s/$UNSIGNED/NAME/" -e 's#/fixtures/app@#/fixtures/X@#; s#/fixtures/unsigned@#/fixtures/X@#' "$1"; }
image() { awk '$1 == "image:" {print $2}' "$1"; }
unsigned_image=$(image "$manifests/pod-unsigned.yaml")
if [ "$(strip "$manifests/pod-signed.yaml")" = "$(strip "$manifests/pod-unsigned.yaml")" ] \
  && [[ "$unsigned_image" =~ /fixtures/unsigned@sha256:[0-9a-f]{64}$ ]]; then
  pass "the manifests differ only in name and image repository"
else
  fail "the manifests differ in more than name and image repository"
fi
if workloads "$out/workloads-before.tsv"; then pass "the namespace's other pods listed"; else fail "the namespace's other pods could not be listed"; fi

if [ "$mode" = check ]; then
  note "check only: nothing was created; failures: $failures"
  [ "$failures" -eq 0 ]; exit
fi
[ "$failures" -eq 0 ] || { note "VERDICT FAIL: the state is not the expected one, no pod was created"; exit 1; }

# --- The proof (writes) ---
# attempt signed|unsigned: creates the pod. A time-out or an unreachable verifier proves nothing: the
# request is sent again, up to TRIES times. Sets status and answer. The pod counts as this run's own,
# deleted at the end, when it was created or when the answer was lost and it may have been.
attempt() {
  local n=1 lost=0
  while :; do
    eval "own_$1=1"   # until the answer says otherwise: an interrupted create is cleaned up
    answer=$(k create -f - < "$manifests/pod-$1.yaml" 2>&1); status=$?; answer=$(mask <<<"$answer")
    printf '%s attempt %s exit %s\n%s\n' "$(now)" "$n" "$status" "$answer" >> "$out/$1-create.txt"
    [ "$status" -ne 0 ] || return
    if [ "$lost" -eq 1 ] && grep -q AlreadyExists <<<"$answer"; then
      status=0; note "      $1: created by an attempt whose answer was lost"; return
    fi
    case "$answer" in
      *'denied the request'*|*'failed calling webhook'*|*AlreadyExists*) ;;   # the API server answered: not stored
      *) lost=1 ;;
    esac
    [ "$lost" -eq 1 ] || eval "own_$1=0"
    grep -qE 'ADM-PROVIDER-DOWN|failed calling webhook|context deadline exceeded|[Tt]imeout|timed out|connection re|EOF' <<<"$answer" || return
    [ "$n" -lt "$TRIES" ] || return
    note "      $1: no verdict (attempt $n), sent again"; n=$((n + 1)); sleep "$PAUSE"
  done
}

attempt signed
if [ "$status" -ne 0 ]; then
  fail "signed pod refused, or no verdict: see signed-create.txt"
else
  if k -n "$NS" wait --for=condition=Ready "pod/$SIGNED" --timeout=180s --request-timeout=200s >/dev/null 2>&1; then
    pass "signed pod admitted and Ready"
  else
    fail "signed pod admitted but not Ready in 180 s"
  fi
  if record signed-pod.json '{name: .metadata.name, namespace: .metadata.namespace, uid: .metadata.uid,
    created: .metadata.creationTimestamp, serviceAccount: .spec.serviceAccountName, phase: .status.phase,
    images: [(.spec.initContainers[]?, .spec.containers[]) | {name, image}],
    running: [(.status.initContainerStatuses[]?, .status.containerStatuses[]?) | {name, imageID, ready, started, state: (.state | keys[0])}]}' \
    -n "$NS" get pod "$SIGNED"; then
    expect "signed pod phase" "$(jq -r .phase "$out/signed-pod.json")" Running
    expect "signed pod's sidecar" "$(jq -r '.running[] | select(.name == "istio-proxy") | "\(.state) ready=\(.ready)"' "$out/signed-pod.json")" "running ready=true"
    expect "signed pod's sidecar image" "$(jq -r '.images[] | select(.name == "istio-proxy") | .image' "$out/signed-pod.json")" "$sidecar"
    expect "signed pod's image" "$(jq -r '.images[] | select(.name == "app") | .image' "$out/signed-pod.json")" "$(image "$manifests/pod-signed.yaml")"
    # kubelet reports the digest it runs: every container must be reported, with its declared digest.
    expect "containers running their declared digest" "$(jq -r '. as $p | [.images[] as $i | $p.running[] | select(.name == $i.name)
      | select((.imageID | split("@")[1]) == ($i.image | split("@")[1]))] | length' "$out/signed-pod.json")" "$(jq '.images | length' "$out/signed-pod.json")"
  fi
  # The certificate the sidecar holds names the workload: the pod is in the mesh, not only beside a proxy.
  k -n "$NS" exec "$SIGNED" -c istio-proxy -- pilot-agent request GET certs 2>/dev/null \
    | jq '[.certificates[]?.cert_chain[]? | {identity: [.subject_alt_names[]?.uri], validFrom: .valid_from, expires: .expiration_time}]' \
      > "$out/signed-pod-identity.json" 2>/dev/null
  if jq -e --arg id "$IDENTITY" '[.[].identity[]? | select(. == $id)] | length > 0' "$out/signed-pod-identity.json" >/dev/null 2>&1; then
    pass "signed pod holds its mesh identity: $IDENTITY"
  else
    fail "the sidecar of the signed pod does not show the identity $IDENTITY"
  fi
fi

attempt unsigned
# One denial, of one rule, with one code, for the unsigned fixture and no other image.
if [ "$status" -eq 0 ]; then
  fail "unsigned pod admitted"
elif grep -q 'admission webhook "validation.gatekeeper.sh" denied the request' <<<"$answer" \
  && grep -F "$unsigned_image" <<<"$answer" | grep -qE '\[ztd-verified-images\] ADM-UNSIGNED: ' \
  && [ "$(grep -oE '\[ztd-[a-z-]+\]' <<<"$answer" | sort -u)" = "[ztd-verified-images]" ] \
  && [ "$(grep -oE 'ADM-[A-Z-]+' <<<"$answer" | sort -u)" = "ADM-UNSIGNED" ] \
  && [ "$(grep -oE '[a-z0-9./_-]+@sha256:[0-9a-f]{64}' <<<"$answer" | sort -u)" = "$unsigned_image" ]; then
  pass "unsigned pod refused only because $unsigned_image has no valid signature (ztd-verified-images, ADM-UNSIGNED)"
else
  fail "unsigned pod refused for another reason, or without a verdict: see unsigned-create.txt"
fi
if absent "$UNSIGNED"; then pass "no unsigned pod was created (NotFound)"; else fail "an unsigned pod exists, or could not be read"; fi

# --- Clean-up ---
remove
trap 'note "VERDICT FAIL: interrupted"; exit 130' INT TERM HUP
for p in "$SIGNED" "$UNSIGNED"; do if absent "$p"; then pass "$p gone"; else fail "$p still there, or could not be read"; fi; done
if ! workloads "$out/workloads-after.tsv"; then
  fail "the namespace's other pods could not be listed after the proof"
elif cmp -s "$out/workloads-before.tsv" "$out/workloads-after.tsv"; then
  pass "the namespace's other pods are the same, with no restart"
else
  fail "the namespace's other pods changed: compare workloads-before.tsv and workloads-after.tsv"
fi
if [ "$failures" -eq 0 ]; then note "VERDICT PASS"; else note "VERDICT FAIL ($failures)"; fi
[ "$failures" -eq 0 ]
