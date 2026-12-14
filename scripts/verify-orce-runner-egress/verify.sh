#!/usr/bin/env bash
# Proves the egress policies around ORCE (deployment/orce-runner-egress), together: the two that leave
# the scenario-hook runner's address to ORCE and the one that closes zone B's entry to ORCE. On a
# throwaway kind cluster with the IONOS cluster's CNI, Calico at
# its version, one node, and Traefik as the ingress controller. Every connection of the matrix below is
# tried in six states, so what a policy does to the rest of the egress shows beside what it refuses:
#
#   before     no policy of ours
#   edge-only  the policy that closes zone B's entry to ORCE, alone; it stays in the next three
#   deny-only  the runner's deny alone: why a second policy is needed
#   allow-all  the deny and an allow for every namespace: why its scope is needed
#   proposed   all three policies as scripts/orce-runner-egress/policy.sh renders them
#   removed    after the rollback
#
# Then the cases where the policies meet on one pod, where another policy adds to ORCE's, and the other
# orders to apply and remove them in.
#
# The runner, zone B's entry and the other external destinations are containers on kind's Docker network, outside the
# cluster; their addresses are read at run time and redacted in the records. Stand-ins throughout:
# this proves the policy and the CNI, not the IONOS cluster.
#
#   verify.sh [--out DIR]   records in DIR (default .dev/orce-runner-egress)
# Needs linux/amd64, docker, kind, kubectl, helm, curl and python3. KEEP=1 leaves the cluster for inspection.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
# shellcheck source=scripts/tools/pins.env disable=SC1091
. scripts/tools/pins.env

out=.dev/orce-runner-egress
if [ "${1:-}" = --out ]; then out="${2:?--out needs a directory}"; fi
mkdir -p "$out"
out="$(cd "$out" && pwd)"
rm -f "$out"/{run.txt,matrix.md,proposed.yaml,zone-b-edge.yaml,environment.txt}   # no verdict of an earlier run beside an aborted one
started=$SECONDS
# The image ORCE is built on: the check meant for ORCE's own container runs in it, with its Node.js.
orce_image="$(sed -nE 's/^FROM (ecofacis\/xfsc-orce:\S+) AS orce$/\1/p' deployment/docker/orce/Dockerfile)"
[ -n "$orce_image" ] || { echo "verify.sh: no ORCE image in deployment/docker/orce/Dockerfile" >&2; exit 1; }

cluster=ztd-runner-egress
context="kind-$cluster"
node="$cluster-control-plane"
externals=(ztd-re-runner ztd-re-other ztd-re-edge)
work="$(mktemp -d)"
export KUBECONFIG="$work/kubeconfig"   # never the caller's: it may name real clusters
# shellcheck disable=SC2317,SC2329  # reached through the trap
cleanup() {
  [ -n "${KEEP:-}" ] && { echo "kept: KUBECONFIG=$KUBECONFIG"; return; }
  kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
  docker rm -f "${externals[@]}" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
k() { kubectl --context "$context" "$@"; }
die() { echo "verify.sh: $*" >&2; exit 1; }
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
fetch() { # fetch <url> <file> <sha256>
  curl -fsSL --retry 3 -o "$2" "$1"
  [ "$(sha256 "$2")" = "$3" ] || die "$1 is not the pinned file"
}

fetch "https://raw.githubusercontent.com/projectcalico/calico/$CALICO_VERSION/manifests/calico.yaml" "$work/calico.yaml" "$CALICO_MANIFEST_SHA256"
fetch "https://github.com/projectcalico/calico/releases/download/$CALICO_VERSION/calicoctl-linux-amd64" "$work/calicoctl" "$CALICOCTL_SHA256"
chmod +x "$work/calicoctl"
# calicoctl prefers /etc/calico/calicoctl.cfg and CALICO_* variables to KUBECONFIG, and either may name a
# real cluster: it gets a configuration of its own, which holds the kind cluster alone, and no environment.
cat >"$work/calicoctl.cfg" <<CFG
apiVersion: projectcalico.org/v3
kind: CalicoAPIConfig
metadata:
spec:
  datastoreType: kubernetes
  kubeconfig: $KUBECONFIG
CFG
calicoctl() { env -i PATH="$PATH" "$work/calicoctl" "$@" --config="$work/calicoctl.cfg"; }
for image in "$CALICO_CNI_IMAGE" "$CALICO_NODE_IMAGE" "$CALICO_KUBE_CONTROLLERS_IMAGE"; do
  grep -q "image: ${image%@*}\$" "$work/calico.yaml" || die "the manifest does not name ${image%@*}"
  sed -i "s|image: ${image%@*}\$|image: $image|" "$work/calico.yaml"
done
helm pull traefik --repo "$TRAEFIK_CHART_REPO" --version "$TRAEFIK_CHART_VERSION" --destination "$work" >/dev/null
chart="$work/traefik-$TRAEFIK_CHART_VERSION.tgz"
[ "$(sha256 "$chart")" = "$TRAEFIK_CHART_SHA256" ] || die "the Traefik chart is not the pinned one"

echo "== cluster: kind, one node, Calico $CALICO_VERSION"
kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
docker rm -f "${externals[@]}" >/dev/null 2>&1 || true
kind create cluster --name "$cluster" --image "$KIND_NODE_IMAGE" --wait 0s --config - >"$work/kind.log" 2>&1 <<'KIND' || { cat "$work/kind.log" >&2; die "kind create"; }
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking:
  disableDefaultCNI: true
nodes:
  - role: control-plane
KIND
k apply -f "$work/calico.yaml" >/dev/null
k -n kube-system rollout status daemonset/calico-node --timeout=300s >/dev/null
k wait --for=condition=Ready node --all --timeout=180s >/dev/null
k -n kube-system rollout status deployment/coredns --timeout=180s >/dev/null

# The external destinations, each on port 443 without TLS: what is tried is whether a connection
# leaves. The names let a pod resolve a name that the cluster DNS must ask an outside server for, a
# new one per state and pod, so no answer comes from a cache.
states=(before edge-only deny-only allow-all proposed removed)
aliases=()
for s in "${states[@]}"; do for p in orce other isolated; do aliases+=(--network-alias "$s-$p.ext.test"); done; done
docker run -d --name ztd-re-runner --network kind "$WHOAMI_IMAGE" --port 443 >/dev/null
docker run -d --name ztd-re-other --network kind "${aliases[@]}" "$WHOAMI_IMAGE" --port 443 >/dev/null
docker run -d --name ztd-re-edge --network kind "$WHOAMI_IMAGE" --port 443 >/dev/null
address() { docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$1"; }
runner="$(address ztd-re-runner)"; other="$(address ztd-re-other)"; edge="$(address ztd-re-edge)"
for a in "$runner" "$other" "$edge"; do [ -n "$a" ] || die "an external destination has no address"; done

echo "== workloads"
pod() { # pod <namespace> <name> <labels> [hostNetwork]
  cat <<POD
---
apiVersion: v1
kind: Pod
metadata: {name: $2, namespace: $1, labels: {$3}}
spec:
  hostNetwork: ${4:-false}
  terminationGracePeriodSeconds: 0
  containers:
    - {name: curl, image: "$CURL_IMAGE", command: [sleep, "86400"]}
POD
}
external_service() { # external_service <name> <address>: a Service of the cluster whose endpoint is outside it
  cat <<SVC
---
apiVersion: v1
kind: Service
metadata: {name: $1, namespace: apps}
spec: {ports: [{name: http, port: 80, targetPort: 443}]}
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata: {name: $1, namespace: apps, labels: {kubernetes.io/service-name: $1}}
addressType: IPv4
ports: [{name: http, port: 443, protocol: TCP}]
endpoints: [{addresses: ["$2"], conditions: {ready: true}}]
SVC
}
route() { # route <host> <service>
  cat <<ROUTE
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: $2, namespace: apps}
spec:
  ingressClassName: ztd-public
  rules: [{host: $1, http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: $2, port: {name: http}}}}]}}]
ROUTE
}
{
  cat <<EOF2
apiVersion: v1
kind: Namespace
metadata: {name: xfsc-orce-dev}
---
apiVersion: v1
kind: Namespace
metadata: {name: apps}
---
apiVersion: v1
kind: Namespace
metadata: {name: plane, labels: {ztd.facis.io/plane: data}}
---
apiVersion: v1
kind: Namespace
metadata: {name: closed}
---
apiVersion: v1
kind: Namespace
metadata: {name: no-pods-yet}
---
apiVersion: v1
kind: Namespace
metadata: {name: backends, labels: {ztd.facis.io/role: observability-backends}}
EOF2
  pod xfsc-orce-dev orce "app: xfsc-orce, app.kubernetes.io/name: orce"
  echo "    - {name: orce, image: \"$orce_image\", command: [sleep, \"86400\"]}"
  pod xfsc-orce-dev neighbour "app: neighbour"
  pod apps other "app: other"
  pod apps same-label "app: xfsc-orce"
  pod apps host-network "app: host-network" true
  pod plane isolated "app: isolated"
  pod closed isolated "app: isolated"
  pod backends isolated "app: isolated"
  for ns in plane closed no-pods-yet backends; do cat <<EOF2
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $ns}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns-egress, namespace: $ns}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
EOF2
  done
  # The feed bridge's place: a Service of the observability backends that admits ORCE's pods only.
  cat <<EOF2
---
apiVersion: v1
kind: Pod
metadata: {name: feed-bridge, namespace: backends, labels: {app: feed-bridge}}
spec:
  terminationGracePeriodSeconds: 0
  containers: [{name: feed, image: "$WHOAMI_IMAGE", args: [--port, "8443"]}]
---
apiVersion: v1
kind: Service
metadata: {name: feed-bridge, namespace: backends}
spec: {selector: {app: feed-bridge}, ports: [{port: 8443}]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: feed-bridge-readers, namespace: backends}
spec:
  podSelector: {matchLabels: {app: feed-bridge}}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: xfsc-orce-dev}}, podSelector: {matchLabels: {app: xfsc-orce}}}]
      ports: [{port: 8443}]
---
apiVersion: v1
kind: Pod
metadata: {name: web, namespace: apps, labels: {app: web}}
spec:
  terminationGracePeriodSeconds: 0
  containers: [{name: web, image: "$WHOAMI_IMAGE"}]
---
apiVersion: v1
kind: Service
metadata: {name: web, namespace: apps}
spec: {selector: {app: web}, ports: [{name: http, port: 80}]}
EOF2
  external_service runner "$runner"
  external_service other "$other"
  external_service edge "$edge"
  route runner.test runner
  route other.test other
  route edge.test edge
  route web.test web
} >"$work/workloads.yaml"
# The default ServiceAccount of a new namespace takes a moment: the pods are applied again until it is there.
applied=0
for _ in $(seq 1 15); do k apply -f "$work/workloads.yaml" >"$work/apply.log" 2>&1 && { applied=1; break; }; sleep 2; done
[ "$applied" = 1 ] || { cat "$work/apply.log" >&2; die "the workloads were not applied"; }
# Traefik keeps its connections to a backend open and reuses them, and a policy is applied to new
# connections only: without reuse (maxIdleConnsPerHost) every request of the matrix opens its own.
helm --kube-context "$context" install traefik "$chart" --namespace ztd-edge --create-namespace --wait --timeout 300s \
  --set ingressClass.name=ztd-public --set service.spec.type=NodePort --set ports.web.nodePort=30080 \
  --set 'additionalArguments={--serversTransport.forwardingTimeouts.dialTimeout=4s,--serversTransport.maxIdleConnsPerHost=-1}' >/dev/null
for ns in xfsc-orce-dev apps plane closed backends; do k -n "$ns" wait --for=condition=Ready pod --all --timeout=600s >/dev/null; done

# One connection: "open" for an HTTP answer, "refused" for a connect timeout (Calico drops), else what it was.
tried() { # tried <curl exit> <http code>
  if [ "$1" = 0 ] && [ "$2" != 000 ]; then echo open
  elif [ "$1" = 28 ]; then echo refused
  else echo "exit-$1-http-$2"; fi
}
connect() { # connect <namespace> <pod> <url>
  local code rc=0
  code="$(k -n "$1" exec "$2" -c curl -- curl -sk -o /dev/null -m 4 -w '%{http_code}' "$3" 2>/dev/null)" || rc=$?
  tried "$rc" "$code"
}
resolve() { # resolve <namespace> <pod> <name>
  if k -n "$1" exec "$2" -c curl -- timeout 6 nslookup "$3." >/dev/null 2>&1; then echo open; else echo refused; fi
}
through_ingress() { # through_ingress <host>: 504 is Traefik's answer when its own connection timed out
  local code
  code="$(docker exec "$node" curl -s -o /dev/null -m 15 -H "Host: $1" -w '%{http_code}' http://127.0.0.1:30080/ 2>/dev/null)" || true
  case "$code" in 200) echo open ;; 504) echo refused ;; *) echo "http-$code" ;; esac
}

from_controller() { # from_controller <address>: a TCP connection from the controller's pod, with its image's nc
  if k -n ztd-edge exec deploy/traefik -- nc -z -w 4 "$1" 443 >/dev/null 2>&1; then echo open; else echo refused; fi
}
from_orce() { # from_orce <address>: the check to run in ORCE's own container, as the proposal gives it
  k -n xfsc-orce-dev exec orce -c orce -- node -e '
const s = require("net").connect({host: process.argv[1], port: 443, timeout: 5000}, () => { console.log("connect"); s.destroy(); });
s.on("timeout", () => { console.log("timeout"); s.destroy(); }).on("error", (e) => console.log(e.code));' "$1" 2>&1 || true
}

# Each row: what is tried, then what each state must give (o open, r refused), in the order of $states.
matrix=(
  "ORCE -> runner|o o o o o o"
  "ORCE -> other external|o o o o o o"
  "ORCE -> zone B's entry|o r r r r o"
  "ORCE -> zone B's entry through a Service|o r r r r o"
  "ORCE -> feed bridge, by its cluster name|o o o o o o"
  "ORCE -> Service in the cluster|o o o o o o"
  "ORCE -> Kubernetes API|o o o o o o"
  "ORCE: external name resolved|o o r o o o"
  "neighbour in ORCE's namespace -> runner|o o r r r o"
  "neighbour in ORCE's namespace -> zone B's entry|o o r o o o"
  "ORCE's label in another namespace -> zone B's entry|o o r o o o"
  "ORCE's label in another namespace -> runner|o o r r r o"
  "other workload -> runner|o o r r r o"
  "other workload -> runner through a Service|o o r r r o"
  "other workload -> zone B's entry|o o r o o o"
  "other workload -> other external|o o r o o o"
  "other workload: external name resolved|o o r o o o"
  "other workload -> Service in the cluster|o o r o o o"
  "other workload -> Kubernetes API|o o r o o o"
  "ingress -> runner|o o r r r o"
  "ingress -> zone B's entry|o o r o o o"
  "ingress -> other external|o o r o o o"
  "ingress -> Service in the cluster|o o r o o o"
  "ingress controller's own pod -> runner|o o r r r o"
  "ingress controller's own pod -> other external|o o r o o o"
  "plane pod (default deny) -> runner|r r r r r r"
  "plane pod (default deny) -> other external|r r r o r r"
  "plane pod (default deny): external name resolved|o o r o o o"
  "host-network pod -> runner (limit)|o o o o o o"
)
try() { # try <row> <state>
  case "$1" in
    "ORCE -> runner") connect xfsc-orce-dev orce "http://$runner:443/" ;;
    "ORCE -> other external") connect xfsc-orce-dev orce "http://$other:443/" ;;
    "ORCE -> zone B's entry") connect xfsc-orce-dev orce "http://$edge:443/" ;;
    "ORCE -> zone B's entry through a Service") connect xfsc-orce-dev orce "http://edge.apps.svc.cluster.local/" ;;
    "ORCE -> feed bridge, by its cluster name") connect xfsc-orce-dev orce "http://feed-bridge.backends.svc.cluster.local:8443/" ;;
    "ORCE -> Service in the cluster") connect xfsc-orce-dev orce "http://web.apps.svc.cluster.local/" ;;
    "ORCE -> Kubernetes API") connect xfsc-orce-dev orce "https://kubernetes.default.svc.cluster.local/version" ;;
    "neighbour in ORCE's namespace -> zone B's entry") connect xfsc-orce-dev neighbour "http://$edge:443/" ;;
    "ORCE's label in another namespace -> zone B's entry") connect apps same-label "http://$edge:443/" ;;
    "other workload -> zone B's entry") connect apps other "http://$edge:443/" ;;
    "ingress -> zone B's entry") through_ingress edge.test ;;
    "ORCE: external name resolved") resolve xfsc-orce-dev orce "$2-orce.ext.test" ;;
    "neighbour in ORCE's namespace -> runner") connect xfsc-orce-dev neighbour "http://$runner:443/" ;;
    "ORCE's label in another namespace -> runner") connect apps same-label "http://$runner:443/" ;;
    "other workload -> runner") connect apps other "http://$runner:443/" ;;
    "other workload -> runner through a Service") connect apps other "http://$(k -n apps get service runner -o jsonpath='{.spec.clusterIP}')/" ;;
    "other workload -> other external") connect apps other "http://$other:443/" ;;
    "other workload: external name resolved") resolve apps other "$2-other.ext.test" ;;
    "other workload -> Service in the cluster") connect apps other "http://$(k -n apps get service web -o jsonpath='{.spec.clusterIP}')/" ;;
    "other workload -> Kubernetes API") connect apps other "https://$(k get service kubernetes -o jsonpath='{.spec.clusterIP}')/version" ;;
    "ingress -> runner") through_ingress runner.test ;;
    "ingress -> other external") through_ingress other.test ;;
    "ingress -> Service in the cluster") through_ingress web.test ;;
    "ingress controller's own pod -> runner") from_controller "$runner" ;;
    "ingress controller's own pod -> other external") from_controller "$other" ;;
    "plane pod (default deny) -> runner") connect plane isolated "http://$runner:443/" ;;
    "plane pod (default deny) -> other external") connect plane isolated "http://$other:443/" ;;
    "plane pod (default deny): external name resolved") resolve plane isolated "$2-isolated.ext.test" ;;
    "host-network pod -> runner (limit)") connect apps host-network "http://$runner:443/" ;;
    *) die "no such row: $1" ;;
  esac
}

fail=0
declare -A got
matrix_in() { # matrix_in <state index>
  local state="${states[$1]}" row name want result
  echo "== $state"
  for row in "${matrix[@]}"; do
    name="${row%|*}"
    read -r -a want <<<"${row#*|}"
    result="$(try "$name" "$state")"
    got["$name|$state"]="$result"
    if [ "${result:0:1}" = "${want[$1]}" ]; then echo "ok    $name: $result"
    else echo "FAIL  $name: $result, expected ${want[$1]}"; fail=1; fi
  done
}
render() { RUNNER_CIDR="$runner/32" ORCE_NAMESPACE=xfsc-orce-dev ORCE_LABEL=app=xfsc-orce ISOLATED_NAMESPACES="$1" scripts/orce-runner-egress/policy.sh render; }
# shellcheck disable=SC2317,SC2329  # reached through passes and refuses
check() { # check <isolated namespaces> [ORCE label] [runner /32]
  KUBE_CONTEXT="$context" ORCE_NAMESPACE=xfsc-orce-dev ORCE_LABEL="${2:-app=xfsc-orce}" ISOLATED_NAMESPACES="$1" RUNNER_CIDR="${3:-}" \
    scripts/orce-runner-egress/policy.sh check
}
render_edge() { ZONE_B_EDGE_CIDR="$edge/32" ORCE_NAMESPACE=xfsc-orce-dev ORCE_LABEL=app=xfsc-orce scripts/orce-runner-egress/policy.sh render-edge; }
# shellcheck disable=SC2317,SC2329  # reached through passes and refuses
check_edge() { # check_edge [zone B entry /32] [ORCE label]
  KUBE_CONTEXT="$context" ORCE_NAMESPACE=xfsc-orce-dev ORCE_LABEL="${2:-app=xfsc-orce}" ZONE_B_EDGE_CIDR="${1:-}" \
    scripts/orce-runner-egress/policy.sh check-edge
}
expect() { # expect <what> <wanted> <got>
  if [ "$3" = "$2" ]; then echo "ok    $1: $3"; else echo "FAIL  $1: $3, expected $2"; fail=1; fi
}
passes() { # passes <what> <check|check_edge> <its arguments...>
  if "${@:2}" >"$work/check.txt" 2>&1; then echo "ok    the check passes: $1"; else echo "FAIL  the check should pass: $1"; fail=1; fi
  sed 's/^/      | /' "$work/check.txt"
}
refuses() { # refuses <what> <the line it must fail on> <what it must name> <check|check_edge> <its arguments...>: that line alone
  if "${@:4}" >"$work/check.txt" 2>&1; then echo "FAIL  the check passed: $1"; fail=1
  elif [ "$(grep -c '^FAIL' "$work/check.txt")" = 1 ] && grep -q "^FAIL  $2" "$work/check.txt" && grep -q "$3" "$work/check.txt"; then
    echo "ok    the check refuses: $1"; return
  else echo "FAIL  the check failed for another reason: $1"; fail=1; fi
  sed 's/^/      | /' "$work/check.txt"
}
settle() { sleep 10; }   # Felix programs a policy within a second or two; every row of the matrix opens a new connection

sleep 5
exec {log}> >(sed "s/${runner//./\\.}/<runner>/g; s/${other//./\\.}/<other>/g; s/${edge//./\\.}/<edge>/g" | tee "$out/run.txt")
logger=$!
{
  matrix_in 0

  echo "== the check, before anything is applied"
  refuses "a default deny the allow would cancel" "no egress policy the allow would cancel" "closed: allow-dns-egress, default-deny" check no-pods-yet
  refuses "the same in a namespace with no pod yet" "no egress policy the allow would cancel" "no-pods-yet: allow-dns-egress, default-deny" check closed
  refuses "a namespace named as isolated that has no default deny" "no namespace left out" "^      apps$" check "closed no-pods-yet apps"
  calicoctl apply -f - >/dev/null <<'POLICY'
apiVersion: projectcalico.org/v3
kind: GlobalNetworkPolicy
metadata: {name: somebody-elses}
spec: {order: 1, selector: "app == 'none'", types: [Egress], egress: [{action: Allow}]}
POLICY
  refuses "another Calico egress policy" "no other policy" "(global)/somebody-elses order=1" check "closed no-pods-yet"
  refuses "the same, for the policy that closes zone B's entry" "no other policy" "(global)/somebody-elses order=1" check_edge
  calicoctl delete globalnetworkpolicy somebody-elses >/dev/null
  k apply -f - >/dev/null <<'POLICY'
apiVersion: policy.networking.k8s.io/v1alpha1
kind: AdminNetworkPolicy
metadata: {name: somebody-elses}
spec:
  priority: 10
  subject: {namespaces: {matchLabels: {none: "true"}}}
  egress: [{action: Allow, to: [{namespaces: {}}]}]
POLICY
  refuses "an AdminNetworkPolicy with egress rules" "no other policy" "adminnetworkpolicies/somebody-elses" check "closed no-pods-yet"
  refuses "the same, for the policy that closes zone B's entry" "no other policy" "adminnetworkpolicies/somebody-elses" check_edge
  k delete adminnetworkpolicies.policy.networking.k8s.io somebody-elses >/dev/null
  passes "the namespaces with a default deny of their own named" check "closed no-pods-yet"

  render "closed no-pods-yet" >"$work/proposed.yaml"
  python3 -I - "$work" <<'PY'
import re, sys
rest, deny = open(f"{sys.argv[1]}/proposed.yaml").read().split("\n---\n")
open(f"{sys.argv[1]}/deny.yaml", "w").write(deny)
unscoped, n = re.subn(r"(?m)^  namespaceSelector: .*\n", "", rest)
assert n == 1
open(f"{sys.argv[1]}/unscoped.yaml", "w").write(unscoped)
PY
  echo "== the check of the policy that closes zone B's entry, before it is applied"
  passes "ORCE found, nothing that adds to the policy" check_edge
  refuses "no pod with ORCE's label" "ORCE's pods" "none found" check_edge "" app=absent
  refuses "the address given and the policy not installed" "the policy is installed" "" check_edge "$edge/32"
  pod xfsc-orce-dev orce-on-host "app: xfsc-orce" true | k apply -f - >/dev/null
  refuses "a pod of ORCE on the host network" "no pod of ORCE on the host network" "xfsc-orce-dev/orce-on-host" check_edge
  k -n xfsc-orce-dev delete pod orce-on-host >/dev/null
  expect "from ORCE's own container, node -> zone B's entry" connect "$(from_orce "$edge")"
  # One connection opened before the policy and used again 30 s later, after it.
  k -n xfsc-orce-dev exec orce -c curl -- curl -s --rate 2/m -w '%{http_code} new=%{num_connects}\n' -o /dev/null "http://$edge:443/" -o /dev/null "http://$edge:443/" >"$work/held-edge.txt" 2>&1 &
  held=$!
  sleep 5
  render_edge >"$work/zone-b-edge.yaml"
  echo "== applied: kubectl apply -f zone-b-edge.yaml"
  k apply --dry-run=server -f "$work/zone-b-edge.yaml"
  k apply -f "$work/zone-b-edge.yaml"; settle
  wait "$held" || true
  expect "a connection from ORCE to zone B's entry opened before the policy, used after it (limit)" "200 new=1,200 new=0" "$(paste -sd, "$work/held-edge.txt")"
  matrix_in 1
  expect "from ORCE's own container, node -> zone B's entry" timeout "$(from_orce "$edge")"
  expect "from ORCE's own container, node -> runner" connect "$(from_orce "$runner")"
  passes "the policy in place is the one rendered" check_edge "$edge/32"
  refuses "installed for another address of zone B's entry" "the installed policy" "" check_edge 192.0.2.1/32
  refuses "installed, and no address to compare it with" "the installed policy" "ZONE_B_EDGE_CIDR is needed" check_edge
  # What another policy allows ORCE adds up with ours.
  k apply -f - >/dev/null <<'POLICY'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-all-egress, namespace: xfsc-orce-dev}
spec: {podSelector: {}, policyTypes: [Egress], egress: [{}]}
POLICY
  settle
  expect "with another NetworkPolicy that allows ORCE everything, ORCE -> zone B's entry" open "$(connect xfsc-orce-dev orce "http://$edge:443/")"
  refuses "another egress policy that selects ORCE's pods" "no other egress policy" "allow-all-egress" check_edge "$edge/32"
  k -n xfsc-orce-dev delete networkpolicy allow-all-egress >/dev/null
  # The same policy for a version of ORCE that does not run yet: the block holds today, not after a rollout.
  k apply -f - >/dev/null <<'POLICY'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: next-version, namespace: xfsc-orce-dev}
spec: {podSelector: {matchLabels: {app: xfsc-orce, track: next}}, policyTypes: [Egress], egress: [{}]}
POLICY
  settle
  expect "with a policy for ORCE's next version only, ORCE -> zone B's entry" refused "$(connect xfsc-orce-dev orce "http://$edge:443/")"
  refuses "an egress policy that could select ORCE's later pods" "no other egress policy" "next-version: could select" check_edge "$edge/32"
  k -n xfsc-orce-dev delete networkpolicy next-version >/dev/null
  # Calico also has objects of a namespace that name addresses: the rule for every namespace must not take one in.
  calicoctl apply -f - <<POLICY
apiVersion: projectcalico.org/v3
kind: NetworkSet
metadata: {name: names-the-entry, namespace: apps, labels: {any: label}}
spec: {nets: ["$edge/32"]}
POLICY
  settle
  expect "with a Calico NetworkSet that holds the address in some namespace, ORCE -> zone B's entry" refused "$(connect xfsc-orce-dev orce "http://$edge:443/")"
  # With the label Calico gives the pods themselves, it is taken in: whoever may write that object can reopen the address.
  k -n apps label networksets.crd.projectcalico.org names-the-entry projectcalico.org/orchestrator=k8s >/dev/null; settle
  expect "the same NetworkSet with the label Calico gives pods (limit), ORCE -> zone B's entry" open "$(connect xfsc-orce-dev orce "http://$edge:443/")"
  calicoctl delete networkset names-the-entry --namespace=apps >/dev/null; settle

  calicoctl apply -f "$work/deny.yaml" >/dev/null; settle
  matrix_in 2
  calicoctl apply -f "$work/unscoped.yaml" >/dev/null; settle
  matrix_in 3
  calicoctl delete globalnetworkpolicy ztd-runner-egress-deny >/dev/null
  calicoctl delete globalnetworkpolicy ztd-runner-egress-rest >/dev/null
  settle
  # One connection opened before the policies and used again 30 s later, after them.
  k -n apps exec other -- curl -s --rate 2/m -w '%{http_code} new=%{num_connects}\n' -o /dev/null "http://$runner:443/" -o /dev/null "http://$runner:443/" >"$work/held.txt" 2>&1 &
  held=$!
  sleep 5
  echo "== applied: calicoctl apply -f proposed.yaml"
  calicoctl apply -f "$work/proposed.yaml"; settle
  wait "$held" || true
  if [ "$(paste -sd, "$work/held.txt")" = "200 new=1,200 new=0" ]; then echo "ok    a connection to the runner opened before the policies still carries a request after them (limit)"
  else echo "FAIL  the connection opened before the policies: $(paste -sd, "$work/held.txt")"; fail=1; fi
  matrix_in 4
  for ns in closed backends; do
    result="$(connect "$ns" isolated "http://$other:443/")"
    if [ "$result" = refused ]; then echo "ok    namespace $ns (default deny) -> other external: refused"
    else echo "FAIL  namespace $ns (default deny) -> other external: $result"; fail=1; fi
  done
  passes "the policies in place are the ones rendered" check "closed no-pods-yet" app=xfsc-orce "$runner/32"
  refuses "installed for another runner address" "the installed policies" "ztd-runner-egress-deny" check "closed no-pods-yet" app=xfsc-orce 192.0.2.1/32
  refuses "installed before a namespace was named" "the installed policies" "ztd-runner-egress-rest" check "closed no-pods-yet plane" app=xfsc-orce "$runner/32"
  passes "the three policies together" check_edge "$edge/32"
  echo "== the other orders: the runner's policies without the one for zone B's entry, and that one applied after them"
  k -n xfsc-orce-dev delete networkpolicy xfsc-orce-no-zone-b-edge; settle
  for to in "$runner" "$other" "$edge"; do
    expect "the runner's policies alone: ORCE -> $to" open "$(connect xfsc-orce-dev orce "http://$to:443/")"
  done
  k apply -f "$work/zone-b-edge.yaml"; settle
  expect "applied after the runner's: ORCE -> zone B's entry" refused "$(connect xfsc-orce-dev orce "http://$edge:443/")"
  expect "applied after the runner's: ORCE -> runner" open "$(connect xfsc-orce-dev orce "http://$runner:443/")"
  expect "applied after the runner's: other workload -> runner" refused "$(connect apps other "http://$runner:443/")"
  echo "== rollback of the runner's policies: the deny first, then the allow"
  calicoctl delete globalnetworkpolicy ztd-runner-egress-deny
  calicoctl delete globalnetworkpolicy ztd-runner-egress-rest; settle
  expect "the runner's policies removed: ORCE -> zone B's entry" refused "$(connect xfsc-orce-dev orce "http://$edge:443/")"
  expect "the runner's policies removed: other workload -> runner" open "$(connect apps other "http://$runner:443/")"

  # All three on one pod. Rendered as proposed, no pod is selected by both kinds. This pod is: it carries the
  # label the policy for zone B's entry selects, and not the one the runner's policies are rendered with here
  # (the other form of ORCE's label, the one of deployment/helm/orce).
  echo "== a pod that all three select: the runner's policies rendered for app.kubernetes.io/name=orce"
  pod xfsc-orce-dev half "app: xfsc-orce" | k apply -f - >/dev/null
  k -n xfsc-orce-dev wait --for=condition=Ready pod/half --timeout=120s >/dev/null; settle
  expect "before the runner's policies: that pod -> runner" open "$(connect xfsc-orce-dev half "http://$runner:443/")"
  expect "before the runner's policies: that pod -> zone B's entry" refused "$(connect xfsc-orce-dev half "http://$edge:443/")"
  RUNNER_CIDR="$runner/32" ORCE_NAMESPACE=xfsc-orce-dev ORCE_LABEL=app.kubernetes.io/name=orce ISOLATED_NAMESPACES="closed no-pods-yet" \
    scripts/orce-runner-egress/policy.sh render >"$work/other-label.yaml"
  calicoctl apply -f "$work/other-label.yaml" >/dev/null; settle
  expect "deny (100) before the NetworkPolicy's allow (1000): that pod -> runner" refused "$(connect xfsc-orce-dev half "http://$runner:443/")"
  expect "allow (2000) after the NetworkPolicy (1000), which it reopens: that pod -> zone B's entry" open "$(connect xfsc-orce-dev half "http://$edge:443/")"
  refuses "the runner's policies rendered for another ORCE than the one closed to zone B" "the runner's policies, where installed, leave this ORCE out" "ztd-runner-egress-rest" check_edge "$edge/32"
  refuses "the same, from the runner's side" "no egress policy the allow would cancel" "xfsc-orce-dev: xfsc-orce-no-zone-b-edge" check "closed no-pods-yet" app.kubernetes.io/name=orce "$runner/32"
  expect "selected by app.kubernetes.io/name=orce: ORCE -> runner" open "$(connect xfsc-orce-dev orce "http://$runner:443/")"
  expect "selected by app.kubernetes.io/name=orce: ORCE -> zone B's entry" refused "$(connect xfsc-orce-dev orce "http://$edge:443/")"
  expect "selected by app.kubernetes.io/name=orce: neighbour -> runner" refused "$(connect xfsc-orce-dev neighbour "http://$runner:443/")"
  expect "selected by app.kubernetes.io/name=orce: neighbour -> other external" open "$(connect xfsc-orce-dev neighbour "http://$other:443/")"
  calicoctl delete globalnetworkpolicy ztd-runner-egress-deny >/dev/null
  calicoctl delete globalnetworkpolicy ztd-runner-egress-rest >/dev/null
  k -n xfsc-orce-dev delete pod half >/dev/null

  echo "== rollback of the policy for zone B's entry"
  k -n xfsc-orce-dev delete networkpolicy xfsc-orce-no-zone-b-edge; settle
  matrix_in 5
  refuses "no pod with ORCE's label" "ORCE's pods" "none found" check "closed no-pods-yet" app=absent
} >&"$log" 2>&1
exec {log}>&-
wait "$logger"

{
  printf '| Connection |'; printf ' %s |' "${states[@]}"; echo
  echo "|---|---|---|---|---|---|---|"
  for row in "${matrix[@]}"; do
    name="${row%|*}"; printf '| %s |' "$name"
    for s in "${states[@]}"; do printf ' %s |' "${got["$name|$s"]}"; done
    echo
  done
} >"$out/matrix.md"
sed "s/${runner//./\\.}/<runner>/g" "$work/proposed.yaml" >"$out/proposed.yaml"
sed "s/${edge//./\\.}/<edge>/g" "$work/zone-b-edge.yaml" >"$out/zone-b-edge.yaml"
{
  echo "date: $(date -u +%FT%TZ)"
  echo "commit: $(git rev-parse HEAD)$([ -z "$(git status --porcelain)" ] || echo ' with uncommitted changes')"
  echo "kubernetes: $(k version -o json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["serverVersion"]["gitVersion"])')"
  echo "calico: $(k -n kube-system get daemonset calico-node -o jsonpath='{.spec.template.spec.containers[0].image}')"
  echo "ip pool: $(k get ippools.crd.projectcalico.org -o jsonpath='{.items[0].spec.ipipMode} ipip, natOutgoing {.items[0].spec.natOutgoing}')"
  echo "traefik: $(k -n ztd-edge get deployment traefik -o jsonpath='{.spec.template.spec.containers[0].image}')"
  echo "duration: $((SECONDS - started)) s"
  echo "verdict: $([ "$fail" = 0 ] && echo pass || echo fail)"
} | tee "$out/environment.txt"
exit "$fail"
