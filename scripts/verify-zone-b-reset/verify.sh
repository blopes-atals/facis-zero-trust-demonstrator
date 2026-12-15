#!/usr/bin/env bash
# Rehearses, on a throwaway kind cluster with Istio, who can reset zone B's Protected Resource
# (POST /reset on ztd-protected-resource.ztd-m3-b:8080), in a copy of that namespace: the real Protected
# Resource and Participant, built from this checkout, behind the policies of the guard and
# application-service charts, and the zone's entry ztd-edge from the connector-gateway chart.
#
#   1 the call works on the service itself, so that a refusal is a policy's
#   2 nobody gets it through: not the guard, the Resource's one caller, whose POST /demo is the control;
#     not the Participant, a stand-in with the name of zone A's runner (the real one is in another mesh),
#     another workload, or a pod without the mesh. First with the network policies in force, then with the
#     network opened, so that the mesh alone decides
#   3 zone B's entry leads to the Participant, never to the Resource, and what its POST /reset does there:
#     with the chart's policies alone, other spellings of the path included, and with the policy that zone
#     B's records show, written by hand
#   4 one more ALLOW policy is enough to open it, and reset_callers.sh says so; it also says when a pod's
#     sidecar does not take the port, where no policy holds
#   5 the chart's way to admit one caller, resetCallers: that identity alone; taken back, the connection it
#     has may still be served, which is an isolation failure until the Resource restarts
#
# A refusal counts only with its reason: for the mesh, the sidecar's own rbac.denied counter; for a pod
# without the mesh, the connections its inbound listener closed for want of a filter chain; for the network,
# another destination the same pod reaches and no connection at the Resource's sidecar. And for all of them
# the number of resets the service logged. A count that cannot be read fails its check.
# Not shown: SPIRE, Cilium, admission, the attested entry, the guard itself (a pod with its identity stands
# in), and what is in force on zone B, which reset_callers.sh reads there.
#
#   verify.sh [--out DIR]   records in DIR (default .dev/zone-b-reset)
# Needs Bash 4.4 or later, docker, kind, kubectl, helm, curl, openssl and jq. Not run on macOS. KEEP=1 leaves the cluster.
if ((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] < 404)); then
  echo "verify.sh: needs Bash 4.4 or later, and this is $BASH_VERSION: on macOS, brew install bash, and have it first on PATH" >&2; exit 2
fi
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
# shellcheck source=scripts/tools/pins.env disable=SC1091
. scripts/tools/pins.env

out=.dev/zone-b-reset
if [ "${1:-}" = --out ]; then out="${2:?--out needs a directory}"; fi
mkdir -p "$out"
out="$(cd "$out" && pwd)"

istio_version=1.31.5   # as scripts/verify-scenario-hooks
istio_sha256=043cd2de1613a7e17a9bc8337b9b382c7901ed8d4d83dc88325b816bedd8f17f
cluster=ztd-zone-b-reset
context="kind-$cluster"
registry=kind-registry-zone-b-reset
host_registry=127.0.0.1:5012
ns=ztd-m3-b
td=cluster.local   # istiod's own CA; zone B's is SPIRE's
images=(protected-resource participant)
work="$(mktemp -d)"
export KUBECONFIG="$work/kubeconfig"   # never the caller's: it may name real clusters
# shellcheck disable=SC2317,SC2329  # reached through the trap
cleanup() {
  [ -n "${KEEP:-}" ] && { echo "kept: KUBECONFIG=$KUBECONFIG"; return; }
  kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
  docker rm -f -v "$registry" >/dev/null 2>&1 || true
  docker rmi "${images[@]/#/$host_registry/}" >/dev/null 2>&1 || true
  rm -rf "${work:?}"
}
trap cleanup EXIT
k() { kubectl --context "$context" "$@"; }
h() { helm --kube-context "$context" "$@"; }
die() { echo "verify.sh: $*" >&2; exit 1; }
fail=0
good() { echo "ok    $1"; }
bad() { echo "FAIL  $1"; fail=1; }
expect() { if [ "$3" = "$2" ] && [[ "$3" != *unread* ]]; then good "$1: $3"; else bad "$1: $3, expected $2"; fi; }

{ ! kind get clusters 2>/dev/null | grep -Fxq "$cluster" && ! docker inspect "$registry" >/dev/null 2>&1; } ||
  { trap - EXIT; rm -rf "${work:?}"; die "the cluster $cluster or the registry $registry is already there"; }

scripts/verify-zone-b-reset/reset_callers_test.sh >"$work/unit.log" 2>&1 || { cat "$work/unit.log" >&2; die "reset_callers_test.sh"; }

echo "== cluster, registry, Istio $istio_version"
kind create cluster --name "$cluster" --image "$KIND_NODE_IMAGE" --wait 120s --config - >"$work/kind.log" 2>&1 <<'KIND' || { cat "$work/kind.log" >&2; die "kind create"; }
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
containerdConfigPatches:
  - |-
    [plugins."io.containerd.grpc.v1.cri".registry]
      config_path = "/etc/containerd/certs.d"
KIND
node="$cluster-control-plane"
docker run -d --name "$registry" --network kind -p "$host_registry:5000" "$REGISTRY_IMAGE" >/dev/null 2>&1
docker exec "$node" mkdir -p "/etc/containerd/certs.d/$registry:5000"
printf '[host."http://%s:5000"]\n' "$registry" | docker exec -i "$node" cp /dev/stdin "/etc/containerd/certs.d/$registry:5000/hosts.toml"
for _ in $(seq 1 20); do curl -sf -o /dev/null "http://$host_registry/v2/" && break; sleep 1; done
declare -A digest
for image in "${images[@]}"; do
  docker build -q -f "deployment/docker/$image/Dockerfile" -t "$host_registry/$image" . >/dev/null
  docker push -q "$host_registry/$image" >/dev/null
  digest[$image]="$(docker image inspect --format '{{index .RepoDigests 0}}' "$host_registry/$image" | sed 's/.*@//')"
done
archive="$work/istio.tar.gz"
cached="${XDG_CACHE_HOME:-$HOME/.cache}/ztd-install-zone/istio-$istio_version-linux-amd64.tar.gz"
if [ -f "$cached" ]; then cp "$cached" "$archive"
else curl -fsSL --retry 3 -o "$archive" "https://github.com/istio/istio/releases/download/$istio_version/istio-$istio_version-linux-amd64.tar.gz"; fi
[ "$(openssl dgst -sha256 -r "$archive" | cut -d' ' -f1)" = "$istio_sha256" ] || die "the Istio archive is not the pinned one"
tar -xzf "$archive" -C "$work" "istio-$istio_version/manifests/charts"
charts="$work/istio-$istio_version/manifests/charts"
h install istio-base "$charts/base" -n istio-system --create-namespace --wait >/dev/null
h install istiod "$charts/istio-control/istio-discovery" -n istio-system --wait --timeout 5m >/dev/null
# The mesh-wide default deny, as the zones have it.
helm template zone-policy deployment/helm/zone-policy -n istio-system --set trustDomain=$td \
  --show-only templates/authorizationpolicy-default-deny.yaml | k apply -f - >/dev/null

echo "== a copy of $ns"
caller() { # caller <namespace> <pod> <service account> <app.kubernetes.io/name> [inject]
  cat <<POD
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: $3, namespace: $1}
---
apiVersion: v1
kind: Pod
metadata:
  name: $2
  namespace: $1
  labels: {app.kubernetes.io/name: $4, rehearsal: caller, sidecar.istio.io/inject: "${5:-true}"}
spec:
  serviceAccountName: $3
  terminationGracePeriodSeconds: 0
  containers: [{name: curl, image: "$CURL_IMAGE", command: [sleep, "86400"]}]
POD
}
{
  for n in "$ns" ztd-data apps; do
    printf -- '---\napiVersion: v1\nkind: Namespace\nmetadata: {name: %s, labels: {istio-injection: enabled}}\n' "$n"
  done
  # The namespace's baseline on zone B: STRICT, a network default deny, DNS and istiod; and the callers'
  # own egress, which is not what is tested.
  cat <<BASE
---
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata: {name: ztd-namespace-strict, namespace: $ns}
spec: {mtls: {mode: STRICT}}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: ztd-default-deny, namespace: $ns}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: ztd-dns-and-mesh-control, namespace: $ns}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}}]
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: istio-system}}, podSelector: {matchLabels: {app: istiod}}}]
      ports: [{port: 15012, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: rehearsal-callers, namespace: $ns}
spec: {podSelector: {matchLabels: {rehearsal: caller}}, policyTypes: [Egress], egress: [{}]}
---
apiVersion: v1
kind: Pod
metadata: {name: other, namespace: apps, labels: {app: other, sidecar.istio.io/inject: "false"}}
spec: {containers: [{name: web, image: "$WHOAMI_IMAGE"}]}
---
apiVersion: v1
kind: Service
metadata: {name: other, namespace: apps}
spec: {selector: {app: other}, ports: [{name: http, port: 80}]}
BASE
} >"$work/namespaces.yaml"
k apply -f "$work/namespaces.yaml" >/dev/null 2>&1 || { sleep 5; k apply -f "$work/namespaces.yaml" >/dev/null; }

# The Resource, admitted to the guard's pods on the network as zone B's own release does, and the guard
# chart's three objects for it. The chart's other objects are for pods that are not here.
app_image() { echo "--set image.repository=$registry:5000/$1 --set image.digest=${digest[$1]}"; }
cat >"$work/resource.yaml" <<'VALUES'
name: ztd-protected-resource
env: {PROTECTED_RESOURCE_ADDRESS: ":8080"}
# The connections of the sidecar's inbound listener, which it does not count by default.
podAnnotations: {sidecar.istio.io/statsInclusionPrefixes: "listener.0.0.0.0_15006"}
serviceAccount: {create: true, name: ztd-protected-resource}
networkPolicy: {ingressFrom: [{podSelector: {matchLabels: {app.kubernetes.io/name: ztd-guard}}}]}
VALUES
# shellcheck disable=SC2046
h install ztd-resource deployment/helm/application-service -n "$ns" -f "$work/resource.yaml" $(app_image protected-resource) >/dev/null
helm template ztd-guard deployment/helm/guard -n "$ns" -f deployment/helm/guard/ci/values.yaml --set trustDomain=$td --show-only templates/policies.yaml |
  awk 'function flush() { if (keep) { printf "---\n%s", doc; kept++ } doc = ""; keep = 0; meta = 0 }
    /^---/ { flush(); next }
    { doc = doc $0 "\n" }
    /^metadata:/ { meta = 1; next }
    meta && /^[^ ]/ { meta = 0 }
    meta && /^  name: ztd-protected-resource-/ { keep = 1; meta = 0 }
    END { flush(); if (kept != 3) { print "verify.sh: the guard chart has " kept + 0 " objects for the Resource, not 3" > "/dev/stderr"; exit 1 } }' \
  >"$out/resource-policies.yaml"
k apply -f "$out/resource-policies.yaml" >/dev/null
# The Participant and the entry, from the values the repository has for zone B's composition.
# shellcheck disable=SC2046
h install ztd-participant deployment/helm/application-service -n "$ns" $(app_image participant) --set trustDomain=$td \
  -f deployment/helm/ztd/ci/composition/zone-b.application-service.ztd-participant.yaml \
  --set-string env.PARTICIPANT_ADDRESS=:8080 --set-string env.PARTICIPANT_RESOURCE_URL=http://ztd-guard:8080 >/dev/null
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj /CN=entry.test \
  -addext subjectAltName=DNS:entry.test -keyout "$work/tls.key" -out "$work/tls.crt" 2>/dev/null
k -n "$ns" create secret tls ztd-edge-tls --cert "$work/tls.crt" --key "$work/tls.key" >/dev/null
envoy="${ENVOY_IMAGE%@*}"
h install ztd-edge deployment/helm/connector-gateway -n "$ns" --set name=ztd-edge --set image.repository="${envoy%:*}" \
  --set image.digest="${ENVOY_IMAGE##*@}" --set ingress.enabled=true --set ingress.tlsSecret=ztd-edge-tls --set 'ingress.sourceRanges={0.0.0.0/0}' \
  --set ingress.service.type=NodePort --set ingress.upstream.name=ztd-participant --set ingress.upstream.port=8080 >/dev/null
{
  caller "$ns" guard ztd-guard ztd-guard
  caller "$ns" neighbour neighbour neighbour
  caller "$ns" as-participant as-participant ztd-guard | sed 's/serviceAccountName: as-participant/serviceAccountName: ztd-participant/'
  caller ztd-data runner scenario-hooks scenario-hooks
  caller apps workload workload workload
  caller apps unmeshed unmeshed ztd-guard false
  # A pod of the mesh whose sidecar does not take the port of its service.
  cat <<POD
---
apiVersion: v1
kind: Pod
metadata:
  name: uncaptured
  namespace: apps
  labels: {app.kubernetes.io/name: uncaptured}
  annotations: {traffic.sidecar.istio.io/excludeInboundPorts: "8080"}
spec: {containers: [{name: web, image: "$WHOAMI_IMAGE", args: [--port, "8080"], ports: [{containerPort: 8080}]}]}
---
apiVersion: v1
kind: Service
metadata: {name: uncaptured, namespace: apps}
spec: {selector: {app.kubernetes.io/name: uncaptured}, ports: [{name: http, port: 8080}]}
POD
} >"$work/callers.yaml"
k apply -f "$work/callers.yaml" >/dev/null 2>&1 || { sleep 5; k apply -f "$work/callers.yaml" >/dev/null; }
for d in ztd-protected-resource ztd-participant ztd-edge; do k -n "$ns" rollout status "deploy/$d" --timeout=300s >/dev/null; done
for n in "$ns" ztd-data apps; do k -n "$n" wait --for=condition=Ready pod --all --timeout=300s >/dev/null; done

resource="http://ztd-protected-resource.$ns.svc.cluster.local:8080"
call() { # call <namespace> <pod> <method> <url>: the HTTP status, "no connection" (timeout) or curl's exit
  local code rc=0 body=()
  [ "$3" != POST ] || body=(-H 'Content-Type: application/json' -d '{"resource":"sample-report","action":"read"}')
  code="$(k -n "$1" exec "$2" -c curl -- curl -s --path-as-is -o /dev/null -m 6 -w '%{http_code}' -X "$3" "${body[@]}" "$4" 2>/dev/null)" || rc=$?
  case "$rc" in 0) echo "$code" ;; 28) echo "no connection" ;; *) echo "curl exit $rc" ;; esac
}
# The counts below are "unread" when they cannot be read: expect, grew and plus let none of those pass.
resets() { # resets <resource|participant>: how often the service logged one
  local log name=ztd-protected-resource line='"protected resource reset"'
  [ "$1" = resource ] || { name=ztd-participant line='"participant lifecycle transition".*"reason":"reset"'; }
  log="$(k -n "$ns" logs "deploy/$name" -c "$name" --tail=-1 2>/dev/null)" || log=""
  [ -n "$log" ] || { echo unread; return; }   # each logs that it started
  grep -c "$line" <<<"$log" || true
}
counter() { # counter <pattern>: the sum of the counters of the Resource's own sidecar that match
  local stats
  stats="$(k -n "$ns" exec deploy/ztd-protected-resource -c istio-proxy -- pilot-agent request GET stats 2>/dev/null)" || { echo unread; return; }
  awk -F': ' -v p="$1" '$1 ~ p { n += $2; seen = 1 } END { print seen ? n : "unread" }' <<<"$stats"
}
denied() { counter '^http\\.inbound.*rbac\\.denied$'; }   # the requests it refused by policy
# The connections that reached it, whatever became of them: Envoy counts those it closes at once, for want of a
# filter chain, apart from the others.
received() { counter '^listener\\.0\\.0\\.0\\.0_15006\\.(downstream_cx_total|no_filter_chain_match)$'; }
unmatched() { counter '^listener\\.0\\.0\\.0\\.0_15006\\.no_filter_chain_match$'; }
plus() { if [[ "$1" =~ ^[0-9]+$ ]]; then echo $(($1 + $2)); else echo unread; fi; }
grew() { # grew <what> <before> <after>
  if [[ "$2" =~ ^[0-9]+$ && "$3" =~ ^[0-9]+$ ]] && [ "$3" -gt "$2" ]; then good "$1 ($2 -> $3)"; else bad "$1: it did not ($2 -> $3)"; fi
}
refused() { # refused <mesh|network> <who> <namespace> <pod> [path]
  local path="${5:-/reset}" before_resets before_denied before_received
  before_resets="$(resets resource)" before_denied="$(denied)" before_received="$(received)"
  if [ "$1" = mesh ]; then
    expect "$2: POST $path" 403 "$(call "$3" "$4" POST "$resource$path")"
    grew "$2: the Resource's sidecar counted the refusal" "$before_denied" "$(denied)"
  else
    # Any answer would mean that something was reached: only a connection that does not open passes.
    expect "$2: POST $path" "no connection" "$(call "$3" "$4" POST "$resource$path")"
    expect "$2: connections at the Resource's sidecar unchanged" "$before_received" "$(received)"
    expect "$2: control, another destination at the same moment" 200 "$(call "$3" "$4" GET http://other.apps.svc.cluster.local/)"
  fi
  expect "$2: resets of the Resource unchanged" "$before_resets" "$(resets resource)"
}
callers() { # callers <what> <wanted exit> <wanted last line> <name> [namespace] [further options]
  local rc=0
  scripts/verify-zone-b-reset/reset_callers.sh --context "$context" --namespace "${5:-$ns}" --name "$4" --closed "${@:6}" >"$work/callers.txt" 2>&1 || rc=$?
  expect "reset_callers.sh, $1" "$2: $3" "$rc: $(tail -1 "$work/callers.txt")"
  sed 's/^/      | /' "$work/callers.txt"
}
entry() { # entry <method> <path> [curl options]: from outside the cluster, through zone B's entry
  docker run --rm --network kind "$CURL_IMAGE" -sk --path-as-is -o /dev/null -m 10 -w '%{http_code}' -X "$1" "${@:3}" \
    "https://$node:$(k -n "$ns" get service ztd-edge -o jsonpath='{.spec.ports[0].nodePort}')$2" 2>/dev/null || true
}
open_network() { # every pod reaches the Resource on the network, until close_network
  k apply -f - >/dev/null <<OPEN
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: rehearsal-open, namespace: $ns}
spec: {podSelector: {matchLabels: {app.kubernetes.io/name: ztd-protected-resource}}, policyTypes: [Ingress], ingress: [{}]}
OPEN
  settle
}
close_network() { k -n "$ns" delete networkpolicy rehearsal-open >/dev/null; }
settle() { sleep 8; }   # istiod pushes a policy within a second or two
# A connection that is already open keeps the rules it was opened under until it is drained, so what a
# policy opens is waited for. A refusal is never waited for.
opens() { # opens <what> <command...>: 200 within a minute
  local got
  for _ in $(seq 1 30); do got="$("${@:2}")"; [ "$got" = 200 ] && break; sleep 2; done
  expect "$1" 200 "$got"
}

{
  echo "== 1 the call works on the service itself"
  before="$(resets resource)"
  expect "POST /reset from inside the Resource's own pod, past its sidecar" 200 \
    "$(k -n "$ns" exec deploy/ztd-protected-resource -c istio-proxy -- curl -s -o /dev/null -w '%{http_code}' -X POST http://127.0.0.1:8080/reset 2>/dev/null)"
  expect "the Resource logged that reset" "$(plus "$before" 1)" "$(resets resource)"

  echo "== 2 nobody reaches it, with the policies as installed"
  callers "the Resource" 0 "admitted by the mesh: nobody" ztd-protected-resource
  before="$(received)"
  expect "control, the guard's identity: POST /demo" 200 "$(call "$ns" guard POST "$resource/demo")"
  grew "control, the Resource's sidecar counts the connections it gets" "$before" "$(received)"
  refused mesh "the guard's identity" "$ns" guard
  for path in "/reset?x=1" "/demo/../reset" "//reset" "/%72eset"; do refused mesh "the guard's identity" "$ns" guard "$path"; done
  refused mesh "the Participant's identity, with the guard's pod label" "$ns" as-participant
  refused network "another workload of the namespace" "$ns" neighbour
  refused network "a stand-in with the name of zone A's runner" ztd-data runner
  refused network "an unrelated workload" apps workload
  refused network "a pod without the mesh, with the guard's pod label" apps unmeshed

  echo "== 2 the same with the network opened to everybody: the mesh alone"
  open_network
  expect "control, the guard's identity: POST /demo" 200 "$(call "$ns" guard POST "$resource/demo")"
  refused mesh "another workload of the namespace" "$ns" neighbour
  refused mesh "a stand-in with the name of zone A's runner" ztd-data runner
  refused mesh "an unrelated workload" apps workload
  # STRICT mutual TLS: the connection opens, so the network is not what refuses, and the sidecar, which has no
  # filter chain for plain text, closes it. curl then says 56; by itself that could be anybody's doing.
  before="$(resets resource)" before_received="$(received)" before_unmatched="$(unmatched)"
  expect "a pod without the mesh: POST /reset" "curl exit 56" "$(call apps unmeshed POST "$resource/reset")"
  expect "a pod without the mesh: its one connection reached the Resource's sidecar" "$(plus "$before_received" 1)" "$(received)"
  expect "a pod without the mesh: the sidecar closed that one for want of a filter chain" "$(plus "$before_unmatched" 1)" "$(unmatched)"
  expect "a pod without the mesh: control, another destination at the same moment" 200 "$(call apps unmeshed GET http://other.apps.svc.cluster.local/)"
  expect "a pod without the mesh: control, the Resource answers the guard's identity at the same moment" 200 "$(call "$ns" guard POST "$resource/demo")"
  expect "a pod without the mesh: resets of the Resource unchanged" "$before" "$(resets resource)"
  close_network

  echo "== 3 zone B's entry, the Participant's policies from the chart alone"
  before="$(resets participant)" resource_before="$(resets resource)"
  callers "the Participant, from the chart" 1 "admitted by the mesh: nobody (and see UNKNOWN)" ztd-participant
  callers "the Participant, from the chart, its router shown below to refuse other spellings" 0 "admitted by the mesh: nobody (and see note)" ztd-participant "$ns" --router-refuses-other-spellings
  expect "control, through the entry: GET /state" 200 "$(entry GET /state)"
  expect "through the entry: POST /reset" 403 "$(entry POST /reset)"
  expect "resets of the Participant unchanged" "$before" "$(resets participant)"
  # The chart's policy leaves /reset and /reset/* out of the entry's paths (notPaths). The mesh normalizes two
  # other spellings to those; //reset it does not, and passes on: the Participant's router answers with a
  # redirect to /reset, which the policy refuses.
  for path in "/%72eset" "/demo/../reset" "/reset/"; do
    expect "through the entry: POST $path" 403 "$(entry POST "$path")"
    expect "through the entry: POST $path: resets of the Participant unchanged" "$before" "$(resets participant)"
  done
  expect "through the entry: POST //reset passes the policy and is redirected" "307 to /reset" \
    "$(entry POST //reset -w '%{http_code} to %{redirect_url}' | sed -E 's|https://[^/]+||')"
  expect "through the entry: POST //reset: resets of the Participant unchanged" "$before" "$(resets participant)"
  expect "through the entry: POST //reset, the redirect followed" "403 after 1" "$(entry POST //reset -L -w '%{http_code} after %{num_redirects}')"
  expect "through the entry: POST //reset, the redirect followed: resets of the Participant unchanged" "$before" "$(resets participant)"
  expect "control, through the entry at the same moment: GET /state" 200 "$(entry GET /state)"

  echo "== 3 the same with the policy that zone B's records show"
  k apply -f - >/dev/null <<HAND
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata: {name: ztd-participant-identities, namespace: $ns}
spec:
  selector: {matchLabels: {app.kubernetes.io/name: ztd-participant}}
  action: ALLOW
  rules: [{from: [{source: {principals: ["$td/ns/$ns/sa/ztd-edge"]}}], to: [{operation: {paths: ["/*"], ports: ["8080"]}}]}]
HAND
  settle
  callers "the Participant, with that policy" 1 "admitted by the mesh: $td/ns/$ns/sa/ztd-edge (and see UNKNOWN)" ztd-participant
  opens "through the entry: POST /reset resets zone B's Participant" entry POST /reset
  expect "the Participant logged that reset" "$(plus "$before" 1)" "$(resets participant)"
  expect "resets of the Resource unchanged by any call through the entry" "$resource_before" "$(resets resource)"
  k -n "$ns" delete authorizationpolicy ztd-participant-identities >/dev/null

  echo "== 4 one more ALLOW policy opens the Resource"
  k apply -f - >/dev/null <<MORE
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata: {name: rehearsal-more, namespace: $ns}
spec: {action: ALLOW, rules: [{from: [{source: {principals: ["$td/ns/$ns/sa/ztd-participant"]}}]}]}
MORE
  settle
  callers "a policy without a selector" 1 "admitted by the mesh: $td/ns/$ns/sa/ztd-participant" ztd-protected-resource
  before="$(resets resource)"
  opens "the Participant's identity, with the guard's pod label: POST /reset" call "$ns" as-participant POST "$resource/reset"
  expect "the Resource logged that reset" "$(plus "$before" 1)" "$(resets resource)"
  k -n "$ns" delete authorizationpolicy rehearsal-more >/dev/null

  echo "== 4 a port that the sidecar does not take"
  callers "the port excluded from the capture" 1 "admitted by the mesh: nobody (and see UNKNOWN)" uncaptured apps
  if grep -q 'UNKNOWN.*istio-init -d ' "$work/callers.txt"; then good "reset_callers.sh read that from the pod's istio-init"; else bad "reset_callers.sh did not read that from the pod's istio-init"; fi
  expect "the mesh admits nobody there, and a pod without the mesh gets POST /reset through" 200 "$(call apps unmeshed POST http://uncaptured.apps.svc.cluster.local:8080/reset)"

  echo "== 5 one caller admitted with resetCallers"
  # shellcheck disable=SC2046
  h upgrade ztd-resource deployment/helm/application-service -n "$ns" -f "$work/resource.yaml" $(app_image protected-resource) \
    --set trustDomain=$td --set 'resetCallers[0].namespace=ztd-data,resetCallers[0].name=scenario-hooks' --wait >/dev/null
  settle
  callers "resetCallers set" 1 "admitted by the mesh: $td/ns/ztd-data/sa/scenario-hooks" ztd-protected-resource
  before="$(resets resource)"
  opens "the identity given: POST /reset" call ztd-data runner POST "$resource/reset"
  expect "the Resource logged that reset" "$(plus "$before" 1)" "$(resets resource)"
  expect "the identity given: POST /demo" 403 "$(call ztd-data runner POST "$resource/demo")"
  refused mesh "the guard's identity" "$ns" guard
  refused network "an unrelated workload" apps workload
  h rollback ztd-resource 1 -n "$ns" --wait >/dev/null
  settle
  callers "resetCallers taken back" 0 "admitted by the mesh: nobody" ztd-protected-resource
  # The caller's sidecar may keep its connection, and the Resource's then keeps the rules it was opened under.
  # Whether one is left varies, so every outcome is graded, with the resets it made; what it did is read
  # before the restart. Any answer over it, the sidecar's 403 included, is an isolation failure until the restart,
  # and the line says so.
  who="the identity that had been given, before the restart"
  before="$(resets resource)" before_denied="$(denied)" got="$(call ztd-data runner POST "$resource/reset")"
  after="$(resets resource)"
  resets_were="resets of the Resource $before -> $after"
  case "$got" in
    "no connection")
      expect "$who: POST /reset refused, no connection; $resets_were" "$before" "$after" ;;
    403)
      expect "$who: POST /reset reaches the Resource's sidecar over the connection it had (403), AN ISOLATION FAILURE UNTIL THE RESTART; $resets_were" "$before" "$after"
      grew "$who: the sidecar counted that refusal" "$before_denied" "$(denied)" ;;
    200)
      expect "$who: POST /reset served over the connection it had (200), AN ISOLATION FAILURE UNTIL THE RESTART; $resets_were" \
        "$(plus "$before" 1)" "$after" ;;
    [0-9][0-9][0-9])
      expect "$who: POST /reset answered by the Resource over the connection it had ($got), AN ISOLATION FAILURE UNTIL THE RESTART; $resets_were" \
        "$before" "$after" ;;
    *) bad "$who: POST /reset: an outcome of unknown origin: $got; $resets_were" ;;
  esac
  k -n "$ns" rollout restart deploy/ztd-protected-resource >/dev/null
  k -n "$ns" rollout status deploy/ztd-protected-resource --timeout=180s >/dev/null
  for _ in $(seq 1 60); do [ "$(k -n "$ns" get pods -l app.kubernetes.io/name=ztd-protected-resource -o name | wc -l)" -eq 1 ] && break; sleep 1; done
  echo "      the Resource restarted"
  expect "control, the guard's identity: POST /demo" 200 "$(call "$ns" guard POST "$resource/demo")"
  refused network "the identity that had been given" ztd-data runner
  open_network
  refused mesh "the identity that had been given, the network opened" ztd-data runner
  close_network

  if [ "$fail" = 0 ]; then echo "verdict: pass"; else echo "verdict: fail"; fi
} > >(tee "$out/run.txt") 2>&1
{
  echo "date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "commit: $(git rev-parse HEAD)$([ -z "$(git status --porcelain --untracked-files=no)" ] || echo ', with uncommitted changes')"
  echo "istio: $istio_version"
  echo "kubernetes: $(k version -o json 2>/dev/null | jq -r .serverVersion.gitVersion)"
  for image in "${images[@]}"; do echo "$image: ${digest[$image]} (built from this checkout)"; done
} >"$out/environment.txt"
exit "$fail"
