#!/usr/bin/env bash
# Proves the egress policies around ORCE (deployment/orce-runner-egress), with the commands that apply
# and withdraw them, on a throwaway kind cluster with the IONOS cluster's CNI: Calico at its version with
# IP-in-IP and WireGuard on, two nodes, both registered as host endpoints under a policy that stands in
# for the provider's cluster-node-firewall, and Traefik as the ingress controller. Every connection of
# the matrix is tried in five states:
#
#   before   none of our policies
#   edge     zone B's entry closed to ORCE
#   pods     and the runner refused to every pod but ORCE's (HOST_ENDPOINTS=no)
#   all      and to the nodes and their host-network pods (HOST_ENDPOINTS=yes)
#   removed  after the withdrawal of both
#
# The runner is the real one (services/scenario-hooks, with its PostgreSQL) in front of the real
# Participant and Protected Resource, all built from this checkout and run as containers outside the
# cluster: ORCE's two reset calls must reach both services' POST /reset, and nobody else's may. Connections
# opened before the policies are held from each node, by the runner's address and by its NodePort: each is
# still answered after the policies, an isolation failure until the runner restarts. The services run
# without zone A's mesh, so their own identity rule, the zone's routes and its load balancer are not proved
# here. A refusal counts only beside a destination the same pod still reaches, and with the
# packets that the policy's own deny rules counted on the nodes. Zone B's entry, TRAIN's public entry, zone A's
# node and the other destination are stand-ins. Addresses are read at run time and redacted in the records.
#
#   verify.sh [--out DIR]   records in DIR (default .dev/orce-runner-egress)
# Needs Bash 4.4 or later, docker on a Linux kernel with the wireguard module, kind, kubectl, helm, curl, openssl and
# jq. Run on linux/amd64 only. On macOS it takes calicoctl for it and no GNU tool, but it was never run there: whether
# Docker's virtual machine has WireGuard, and runs ORCE's image, is not known, and it stops where they are missing.
# KEEP=1 leaves the cluster for inspection.
if ((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] < 404)); then
  echo "verify.sh: needs Bash 4.4 or later, and this is $BASH_VERSION: on macOS, brew install bash, and have it first on PATH" >&2; exit 2
fi
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
# shellcheck source=scripts/tools/pins.env disable=SC1091
. scripts/tools/pins.env

out=.dev/orce-runner-egress
if [ "${1:-}" = --out ]; then out="${2:?--out needs a directory}"; fi
mkdir -p "$out"
out="$(cd "$out" && pwd)"
for record in run.txt matrix.md runner.yaml zone-b-edge.yaml environment.txt; do
  rm -f "${out:?}/$record"   # no verdict of an earlier run beside an aborted one
done
started=$SECONDS
# The image ORCE is built on: the check meant for ORCE's own container runs in it, with its Node.js.
orce_image="$(sed -nE 's/^FROM (ecofacis\/xfsc-orce:[^[:space:]]+) AS orce$/\1/p' deployment/docker/orce/Dockerfile)"
[ -n "$orce_image" ] || { echo "verify.sh: no ORCE image in deployment/docker/orce/Dockerfile" >&2; exit 1; }

cluster=ztd-runner-egress
context="kind-$cluster"
node="$cluster-control-plane"
worker="$cluster-worker"
externals=(ztd-re-runner ztd-re-postgres ztd-re-participant ztd-re-resource ztd-re-other ztd-re-edge ztd-re-trust-list ztd-re-znode-other ztd-re-znode)
services=(scenario-hooks participant protected-resource)
work="$(mktemp -d)"
export KUBECONFIG="$work/kubeconfig"   # never the caller's: it may name real clusters
# shellcheck disable=SC2317,SC2329  # reached through the trap
cleanup() {
  [ -n "${KEEP:-}" ] && { echo "kept: KUBECONFIG=$KUBECONFIG"; return; }
  kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
  docker rm -f -v "${externals[@]}" >/dev/null 2>&1 || true
  docker rmi "${services[@]/#/ztd-re/}" >/dev/null 2>&1 || true
  rm -rf "${work:?}"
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
case "$(uname -s)-$(uname -m)" in   # it runs here, not in the cluster
  Linux-x86_64) asset=calicoctl-linux-amd64 asset_sha256="$CALICOCTL_SHA256" ;;
  Darwin-x86_64) asset=calicoctl-darwin-amd64 asset_sha256="$CALICOCTL_DARWIN_AMD64_SHA256" ;;
  Darwin-arm64) asset=calicoctl-darwin-arm64 asset_sha256="$CALICOCTL_DARWIN_ARM64_SHA256" ;;
  *) die "no calicoctl pinned for $(uname -s) on $(uname -m)" ;;
esac
fetch "https://github.com/projectcalico/calico/releases/download/$CALICO_VERSION/$asset" "$work/calicoctl" "$asset_sha256"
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
# Somebody else, who creates what $work/foreign.yaml has, or puts it in the place of what is there.
cat >"$work/foreign" <<FOREIGN
#!/bin/sh
set -e
if grep -q projectcalico "$work/foreign.yaml"; then set -- "\$1" "$work/calicoctl" "--config=$work/calicoctl.cfg"
else set -- "\$1" "$(command -v kubectl)" "--kubeconfig=$KUBECONFIG"; fi
[ "\$1" = create ] || "\$2" delete -f "$work/foreign.yaml" "\$3" </dev/null >/dev/null
"\$2" create -f "$work/foreign.yaml" "\$3" </dev/null >/dev/null
FOREIGN
# The calicoctl that policy.sh gets, which deletes for withdraw: the same one, which fails where $work/fail says so
# ("early": before it does anything; "late": after it did it, as when the answer is lost).
cat >"$work/behind" <<BEHIND
#!/bin/sh
# behind <seconds> <file>: the write, from a copy of its file, as policy.sh takes its own away with it
cp "\$2" "$work/behind.yaml"
(sleep "\$1"; "$(command -v kubectl)" "--kubeconfig=$KUBECONFIG" create -f "$work/behind.yaml") >/dev/null 2>&1 &
BEHIND
cat >"$work/flaky" <<FLAKY
#!/bin/sh
fail="\$(cat "$work/fail" 2>/dev/null)"
if [ -n "\$fail" ]; then
  case "\$*" in *"\${fail#* }"*)
    [ "\${fail%% *}" = early ] || "$work/calicoctl" "\$@" >/dev/null
    echo "calicoctl: a failure of the rehearsal's making" >&2; exit 1 ;;
  esac
fi
exec "$work/calicoctl" "\$@"
FLAKY
# And its kubectl, which creates for apply, and fails at the file that $work/fail names. "early": the API server refuses
# it, as the caller is asked to be one without rights; "unsent": it is not sent at all, for want of a server; "late":
# it is stored and the answer is lost; "behindN": it arrives N seconds later; "after": it is stored and its answer
# given, and the command fails all the same; "edit", "twin" and "guest": the same, and somebody else has changed the object
# since, put another with the same annotations in its place, or created an object of his own. "foreign": somebody else
# creates one just before it, and it goes on.
# It also fails the read that $work/fail-read names, and answers as the nodes of another cluster while $work/elsewhere is
# there. Just before it deletes the object that $work/meanwhile names, it does what that says: "swap" puts somebody
# else's in its place, "twin" one with the same annotations, "guest" creates what somebody else has, "label" labels it;
# "tier-twin" puts another tier in the place of the part's, "tier-gone" deletes that tier;
# "TERM" or "INT", once, sends that signal to the whole process group while kubectl, already started, waits for what to delete.
mkdir "$work/bin"
cat >"$work/twin" <<TWIN
#!/bin/sh
# twin <kind> <name>: another object of that name, with the annotations and the spec of the one there
set -e
k="$(command -v kubectl) --kubeconfig=$KUBECONFIG -n xfsc-orce-dev"
\$k get "\$1" "\$2" -o json </dev/null | jq 'del(.status) | .metadata |= {name, namespace, labels, annotations}' >"$work/twin.json"
\$k delete "\$1" "\$2" </dev/null >/dev/null
\$k create -f "$work/twin.json" </dev/null >/dev/null
TWIN
cat >"$work/bin/kubectl" <<FLAKY
#!/bin/sh
kubectl="$(command -v kubectl)"
fail="\$(cat "$work/fail-read" 2>/dev/null)"
if [ -n "\$fail" ]; then case "\$*" in *"\$fail"*) echo "kubectl: a failure of the rehearsal's making" >&2; exit 1 ;; esac; fi
fail="\$(cat "$work/fail" 2>/dev/null)" meanwhile="\$(cat "$work/meanwhile" 2>/dev/null)"
case "\$* \$meanwhile" in *networking.k8s.io*|*networkpolicy_xfsc*) kind=networkpolicies.networking.k8s.io name=xfsc-orce-no-zone-b-edge ;;
  *) kind=globalnetworkpolicies.crd.projectcalico.org name=ztd-egress.runner ;; esac
case "\$*" in
  *"create -f "*"/\${fail#* } "*) for file; do case "\$file" in */*.yaml) break ;; esac; done
    case "\$fail" in
    early*) exec "\$kubectl" "\$@" --as=nobody ;;
    unsent*) exec "\$kubectl" "\$@" --server=https://127.0.0.1:1 ;;
    foreign*) "$work/foreign" create ;;
    late*) "\$kubectl" "\$@" >/dev/null; echo "kubectl: a failure of the rehearsal's making" >&2; exit 1 ;;
    behind*) fail="\${fail%% *}"; "$work/behind" "\${fail#behind}" "\$file"; echo "kubectl: no answer" >&2; exit 1 ;;
    after*|edit*|twin*|guest*) "\$kubectl" "\$@"
      case "\$fail" in
        twin*) "$work/twin" "\$kind" "\$name" ;;
        guest*) "$work/foreign" create ;;
        edit*) case "\$kind" in networkpolicies*) change='{"spec": {"podSelector": {"matchLabels": {"app": "none"}}}}' ;; *) change='{"spec": {"order": 7}}' ;; esac
          "\$kubectl" --kubeconfig="$KUBECONFIG" -n xfsc-orce-dev patch "\$kind" "\$name" --type merge -p "\$change" >/dev/null ;;
      esac
      echo "kubectl: a failure of the rehearsal's making" >&2; exit 1 ;;
  esac ;;
esac
case "\$*" in *"delete --raw "*"/\${meanwhile#* } -f -") case "\${meanwhile%% *}" in
  swap) "$work/foreign" replace ;;
  twin) "$work/twin" "\$kind" "\$name" ;;
  tier-twin) "$work/twin" tiers.crd.projectcalico.org ztd-egress ;;
  tier-gone) "\$kubectl" --kubeconfig="$KUBECONFIG" delete tiers.crd.projectcalico.org ztd-egress </dev/null >/dev/null ;;
  guest) "$work/foreign" create ;;
  label) "\$kubectl" --kubeconfig="$KUBECONFIG" -n xfsc-orce-dev label "\$kind" "\$name" seen=yes </dev/null >/dev/null ;;
  TERM|INT) rm "${work:?}/meanwhile"; body="\$(cat)"
    (sleep 2; echo "\$body") | "\$kubectl" "\$@" &
    sleep 1; kill "-\${meanwhile%% *}" "-\$(ps -o pgid= -p \$\$ | tr -d ' ')"
    status=0; wait "\$!" || status=\$?; echo "\$status" >"$work/answer"; exit "\$status" ;;
esac ;; esac
if [ -e "$work/elsewhere" ]; then case "\$*" in *"get nodes"*providerID*) echo "ionos://somebody-elses"; exit 0 ;; esac; fi
exec "\$kubectl" "\$@"
FLAKY
chmod +x "$work/flaky" "$work/twin" "$work/bin/kubectl" "$work/foreign" "$work/behind"
for image in "$CALICO_CNI_IMAGE" "$CALICO_NODE_IMAGE" "$CALICO_KUBE_CONTROLLERS_IMAGE"; do
  grep -q "image: ${image%@*}\$" "$work/calico.yaml" || die "the manifest does not name ${image%@*}"
  sed "s|image: ${image%@*}\$|image: $image|" "$work/calico.yaml" >"$work/calico.new" && mv "$work/calico.new" "$work/calico.yaml"
done
helm pull traefik --repo "$TRAEFIK_CHART_REPO" --version "$TRAEFIK_CHART_VERSION" --destination "$work" >/dev/null
chart="$work/traefik-$TRAEFIK_CHART_VERSION.tgz"
[ "$(sha256 "$chart")" = "$TRAEFIK_CHART_SHA256" ] || die "the Traefik chart is not the pinned one"

echo "== images of the runner and the two services, from this checkout"
for service in "${services[@]}"; do docker build -q -f "deployment/docker/$service/Dockerfile" -t "ztd-re/$service" . >/dev/null; done

echo "== cluster: kind, two nodes, Calico $CALICO_VERSION"
kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
docker rm -f -v "${externals[@]}" >/dev/null 2>&1 || true
kind create cluster --name "$cluster" --image "$KIND_NODE_IMAGE" --wait 0s --config - >"$work/kind.log" 2>&1 <<'KIND' || { cat "$work/kind.log" >&2; die "kind create"; }
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking:
  disableDefaultCNI: true
nodes:
  - role: control-plane
  - role: worker
KIND
k apply -f "$work/calico.yaml" >/dev/null
k -n kube-system rollout status daemonset/calico-node --timeout=300s >/dev/null
k wait --for=condition=Ready node --all --timeout=180s >/dev/null
k -n kube-system rollout status deployment/coredns --timeout=180s >/dev/null
k patch felixconfigurations.crd.projectcalico.org default --type merge -p '{"spec":{"wireguardEnabled":true}}' >/dev/null
wireguard=0
for _ in $(seq 1 30); do
  wireguard="$(k get nodes -o jsonpath='{range .items[*]}{.metadata.annotations.projectcalico\.org/WireguardPublicKey}{"\n"}{end}' | grep -c .)" || true
  [ "$wireguard" = 2 ] && break
  sleep 2
done
[ "$wireguard" = 2 ] || die "WireGuard did not come up on both nodes"

# The nodes as host endpoints and the policy for them alone, in the form the provider's cluster stores them:
# no tier, order or types in the policy, no interface in the endpoints, written without calicoctl.
firewall() { # firewall <selector> <egress rules> [further fields]
  k apply -f - >/dev/null <<POLICY
apiVersion: crd.projectcalico.org/v1
kind: GlobalNetworkPolicy
metadata: {name: cluster-node-firewall}
spec:
  selector: "$1"
  ingress: [{action: Allow, protocol: ICMP}, {action: Allow, source: {selector: "role == 'hostendpoint'"}}]
  egress: $2
  ${3:-}
POLICY
}
firewall "role == 'hostendpoint'" "[{action: Allow}]"
for n in "$node" "$worker"; do
  k apply -f - >/dev/null <<POLICY
apiVersion: crd.projectcalico.org/v1
kind: HostEndpoint
metadata: {name: $n, labels: {role: hostendpoint}}
spec: {node: $n, expectedIPs: ["$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' "$n")"]}
POLICY
done

# The names of the other destination let a pod resolve a name that the cluster DNS must ask an outside
# server for, a new one per state and pod, so no answer comes from a cache.
states=(before edge pods all removed)
aliases=()
for s in "${states[@]}"; do for p in orce other isolated; do aliases+=(--network-alias "$s-$p.ext.test"); done; done
mkdir "$work/tls"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj /CN=runner.ext.test \
  -addext subjectAltName=DNS:runner.ext.test -keyout "$work/tls/tls.key" -out "$work/tls/tls.crt" 2>/dev/null
openssl rand -hex 32 >"$work/tls/token"
chmod 755 "$work/tls"
chmod 644 "$work"/tls/*
docker run -d --name ztd-re-postgres --network kind -e POSTGRES_PASSWORD=rehearsal "$POSTGRES_IMAGE" >/dev/null
docker run -d --name ztd-re-resource --network kind ztd-re/protected-resource >/dev/null
docker run -d --name ztd-re-participant --network kind -e PARTICIPANT_RESOURCE_URL=http://ztd-re-resource:8086 ztd-re/participant >/dev/null
for _ in $(seq 1 30); do docker exec ztd-re-postgres pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1 && break; sleep 1; done
docker run -d --name ztd-re-runner --network kind -v "$work/tls:/tls:ro" ztd-re/scenario-hooks serve --addr :443 \
  --tls-cert-file /tls/tls.crt --tls-key-file /tls/tls.key --bearer-file /tls/token \
  --database-url postgres://postgres:rehearsal@ztd-re-postgres/postgres \
  --participant-url http://ztd-re-participant:8085 --resource-url http://ztd-re-resource:8086 >/dev/null
docker run -d --name ztd-re-other --network kind "${aliases[@]}" "$WHOAMI_IMAGE" --port 443 >/dev/null
docker run -d --name ztd-re-edge --network kind "$WHOAMI_IMAGE" --port 443 >/dev/null
# A stand-in for TRAIN's public entry, which has an address of its own: it shows that the address stays
# reachable with zone B's entry closed, and nothing about TRAIN or about publishing to it.
docker run -d --name ztd-re-trust-list --network kind -v "$work/tls/tls.crt:/tls/tls.crt:ro" -v "$work/tls/tls.key:/tls/tls.key:ro" "$WHOAMI_IMAGE" --port 443 --name trust-list \
  --cert /tls/tls.crt --key /tls/tls.key >/dev/null
# A node of zone A: the runner's NodePort, and another port that has nothing to do with it.
node_port=30443
docker run -d --name ztd-re-znode --network kind "$WHOAMI_IMAGE" --port "$node_port" >/dev/null
docker run -d --name ztd-re-znode-other --network container:ztd-re-znode "$WHOAMI_IMAGE" --port 30080 >/dev/null
address() { docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$1"; }
runner="$(address ztd-re-runner)"; other="$(address ztd-re-other)"; edge="$(address ztd-re-edge)"; znode="$(address ztd-re-znode)"
trust_list="$(address ztd-re-trust-list)"
for a in "$runner" "$other" "$edge" "$znode" "$trust_list"; do [ -n "$a" ] || die "an external destination has no address"; done

echo "== workloads"
pod() { # pod <namespace> <name> <labels> [hostNetwork] [node]
  cat <<POD
---
apiVersion: v1
kind: Pod
metadata: {name: $2, namespace: $1, labels: {$3}}
spec:
  hostNetwork: ${4:-false}
  nodeName: ${5:-$worker}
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
namespace() { # namespace <name> [labels]
  printf -- '---\napiVersion: v1\nkind: Namespace\nmetadata: {name: %s, labels: {%s}}\n' "$1" "${2:-}"
}
default_deny() { # default_deny <namespace>
  cat <<DENY
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $1}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns-egress, namespace: $1}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
DENY
}
{
  for ns in xfsc-orce-dev ztd-orce apps closed late; do namespace "$ns"; done
  namespace plane "ztd.facis.io/plane: data"
  namespace backends "ztd.facis.io/role: observability-backends"
  pod xfsc-orce-dev orce "app: xfsc-orce"
  echo "    - {name: orce, image: \"$orce_image\", command: [sleep, \"86400\"]}"
  pod xfsc-orce-dev neighbour "app: neighbour"
  pod ztd-orce orce "app.kubernetes.io/name: orce"
  pod apps other "app: other"
  pod apps other-node "app: other" false "$node"
  pod apps same-label "app: xfsc-orce"
  pod apps host-network "app: host-network" true
  pod apps host-network-node "app: host-network" true "$node"
  pod late later "app: later"
  for ns in plane closed backends; do pod "$ns" isolated "app: isolated"; default_deny "$ns"; done
  # The feed bridge's place: a Service of the observability backends that admits ORCE's pods only.
  cat <<FEED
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
  nodeName: $node
  terminationGracePeriodSeconds: 0
  containers: [{name: web, image: "$WHOAMI_IMAGE"}]
---
apiVersion: v1
kind: Service
metadata: {name: web, namespace: apps}
spec: {selector: {app: web}, ports: [{name: http, port: 80}]}
FEED
  # An ORCE whose account may create Deployments in every namespace, which the check has to say.
  cat <<RBAC
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: rehearsal-deployer}
rules: [{apiGroups: [apps], resources: [deployments], verbs: [get, list, create, delete]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: rehearsal-deployer}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: rehearsal-deployer}
subjects: [{kind: ServiceAccount, name: default, namespace: xfsc-orce-dev}]
RBAC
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
for ns in xfsc-orce-dev ztd-orce apps plane closed late backends; do k -n "$ns" wait --for=condition=Ready pod --all --timeout=600s >/dev/null; done

# One connection: "open" for an HTTP answer, "refused" for a connect timeout (Calico drops), else what it was.
# Any answer is "open", an error of authentication too: it shows that the listener was reached. Where a
# refusal is expected, only "refused" passes; an outcome of unknown origin fails the run as well.
connect() { # connect <namespace> <pod> <url>
  local code rc=0
  code="$(k -n "$1" exec "$2" -c curl -- curl -sk -o /dev/null -m 4 -w '%{http_code}' "$3" 2>/dev/null)" || rc=$?
  if [ "$rc" = 0 ] && [ "$code" != 000 ]; then echo open
  elif [ "$rc" = 28 ]; then echo refused
  else echo "exit-$rc-http-$code"; fi
}
resolve() { # resolve <namespace> <pod> <name>
  if k -n "$1" exec "$2" -c curl -- timeout 6 nslookup "$3." >/dev/null 2>&1; then echo open; else echo refused; fi
}
# 504 is Traefik's answer when its own connection timed out; the runner answers its plain HTTP with 400.
through_ingress() { # through_ingress <host>
  local code
  code="$(docker exec "$node" curl -s -o /dev/null -m 15 -H "Host: $1" -w '%{http_code}' http://127.0.0.1:30080/ 2>/dev/null)" || true
  case "$code" in 200|400) echo open ;; 504) echo refused ;; *) echo "http-$code" ;; esac
}
from_controller() { # from_controller <address>: a TCP connection from the controller's pod, with its image's nc
  if k -n ztd-edge exec deploy/traefik -- nc -z -w 4 "$1" 443 >/dev/null 2>&1; then echo open; else echo refused; fi
}
from_orce() { # from_orce <address>: the check to run in ORCE's own container, as the proposal gives it
  k -n xfsc-orce-dev exec orce -c orce -- node -e '
const s = require("net").connect({host: process.argv[1], port: 443, timeout: 5000}, () => { console.log("connect"); s.destroy(); });
s.on("timeout", () => { console.log("timeout"); s.destroy(); }).on("error", (e) => console.log(e.code));' "$1" 2>&1 || true
}

reads_trust_list() { # a GET of the trust list's path from ORCE's pod to the stand-in, over TLS: who answered, and the status
  k -n xfsc-orce-dev exec orce -c curl -- curl -sk --connect-timeout 5 --max-time 10 -w 'status=%{http_code}\n' \
    --resolve "trust-list.ext.test:443:$trust_list" https://trust-list.ext.test/tspa-service/tspa/v1/trust.facis.cloud/trust-list 2>&1 |
    tr -d '\r' | sed -nE 's/^Name: //p; s/^status=//p' | paste -sd' ' - || true
}

# Each row: what is tried, then what each state must give (o open, r refused), in the order of $states.
matrix=(
  "ORCE -> runner|o o o o o"
  "ORCE -> runner's NodePort on a node of zone A|o o o o o"
  "ORCE -> zone B's entry|o r r r o"
  "ORCE -> zone B's entry through a Service|o r r r o"
  "ORCE -> other external|o o o o o"
  "ORCE -> feed bridge, by its cluster name|o o o o o"
  "ORCE -> Service in the cluster|o o o o o"
  "ORCE -> Kubernetes API|o o o o o"
  "ORCE: external name resolved|o o o o o"
  "the other ORCE -> runner|o o r r o"
  "the other ORCE -> runner's NodePort on a node of zone A|o o r r o"
  "the other ORCE -> zone B's entry|o o o o o"
  "the other ORCE -> other external|o o o o o"
  "neighbour in ORCE's namespace -> runner|o o r r o"
  "neighbour in ORCE's namespace -> zone B's entry|o o o o o"
  "neighbour in ORCE's namespace -> other external|o o o o o"
  "ORCE's label in another namespace -> runner|o o r r o"
  "ORCE's label in another namespace -> other external|o o o o o"
  "other workload -> runner|o o r r o"
  "other workload -> runner through a Service|o o r r o"
  "other workload -> runner's NodePort on a node of zone A|o o r r o"
  "other workload -> another port of that node|o o o o o"
  "other workload -> zone B's entry|o o o o o"
  "other workload -> other external|o o o o o"
  "other workload: external name resolved|o o o o o"
  "other workload -> Service in the cluster|o o o o o"
  "other workload -> Kubernetes API|o o o o o"
  "other workload on the second node -> runner|o o r r o"
  "other workload on the second node -> runner's NodePort on a node of zone A|o o r r o"
  "other workload on the second node -> another port of that node|o o o o o"
  "other workload on the second node -> other external|o o o o o"
  "ingress -> runner|o o r r o"
  "ingress -> zone B's entry|o o o o o"
  "ingress -> other external|o o o o o"
  "ingress -> Service in the cluster|o o o o o"
  "ingress controller's own pod -> runner|o o r r o"
  "ingress controller's own pod -> other external|o o o o o"
  "plane pod (default deny) -> runner|r r r r r"
  "plane pod (default deny) -> other external|r r r r r"
  "plane pod (default deny): external name resolved|o o o o o"
  "unlabelled namespace with a default deny -> other external|r r r r r"
  "unlabelled namespace with a default deny: external name resolved|o o o o o"
  "observability backend (default deny) -> other external|r r r r r"
  "observability backend (default deny): external name resolved|o o o o o"
  "host-network pod -> runner|o o o r o"
  "host-network pod -> runner's NodePort on a node of zone A|o o o r o"
  "host-network pod -> another port of that node|o o o o o"
  "host-network pod -> other external|o o o o o"
  "host-network pod on the second node -> runner|o o o r o"
  "host-network pod on the second node -> runner's NodePort on a node of zone A|o o o r o"
  "host-network pod on the second node -> another port of that node|o o o o o"
  "host-network pod on the second node -> other external|o o o o o"
)
try() { # try <row> <state>
  local who="${1%% -> *}" to="${1#* -> }" ns pod
  case "$who|$to" in
    "ingress|runner") through_ingress runner.test; return ;;
    "ingress|zone B's entry") through_ingress edge.test; return ;;
    "ingress|other external") through_ingress other.test; return ;;
    "ingress|Service in the cluster") through_ingress web.test; return ;;
    "ingress controller's own pod|runner") from_controller "$runner"; return ;;
    "ingress controller's own pod|other external") from_controller "$other"; return ;;
  esac
  case "${who%: external name resolved}" in
    "ORCE") ns=xfsc-orce-dev pod=orce ;;
    "the other ORCE") ns=ztd-orce pod=orce ;;
    "neighbour in ORCE's namespace") ns=xfsc-orce-dev pod=neighbour ;;
    "ORCE's label in another namespace") ns=apps pod=same-label ;;
    "other workload") ns=apps pod=other ;;
    "other workload on the second node") ns=apps pod=other-node ;;
    "plane pod (default deny)") ns=plane pod=isolated ;;
    "unlabelled namespace with a default deny") ns=closed pod=isolated ;;
    "observability backend (default deny)") ns=backends pod=isolated ;;
    "host-network pod") ns=apps pod=host-network ;;
    "host-network pod on the second node") ns=apps pod=host-network-node ;;
    *) die "no such row: $1" ;;
  esac
  case "$to" in
    "runner") connect "$ns" "$pod" "https://$runner/" ;;
    "runner through a Service") connect "$ns" "$pod" "http://$(k -n apps get service runner -o jsonpath='{.spec.clusterIP}')/" ;;
    "runner's NodePort on a node of zone A") connect "$ns" "$pod" "http://$znode:$node_port/" ;;
    "another port of that node") connect "$ns" "$pod" "http://$znode:30080/" ;;
    "zone B's entry") connect "$ns" "$pod" "http://$edge:443/" ;;
    "zone B's entry through a Service") connect "$ns" "$pod" "http://edge.apps.svc.cluster.local/" ;;
    "other external") connect "$ns" "$pod" "http://$other:443/" ;;
    "feed bridge, by its cluster name") connect "$ns" "$pod" "http://feed-bridge.backends.svc.cluster.local:8443/" ;;
    "Service in the cluster") connect "$ns" "$pod" "http://web.apps.svc.cluster.local/" ;;
    "Kubernetes API") connect "$ns" "$pod" "https://kubernetes.default.svc.cluster.local/version" ;;
    *": external name resolved") resolve "$ns" "$pod" "$2-$pod.ext.test" ;;
    *) die "no such row: $1" ;;
  esac
}

fail=0
declare -A got
good() { echo "ok    $1"; }
bad() { echo "FAIL  $1"; fail=1; }
expect() { # expect <what> <wanted> <got>
  if [ "$3" = "$2" ]; then good "$1: $3"; else bad "$1: $3, expected $2"; fi
}
matrix_in() { # matrix_in <state index>
  local state="${states[$1]}" row name want result
  echo "== $state"
  for row in "${matrix[@]}"; do
    name="${row%|*}"
    read -r -a want <<<"${row#*|}"
    result="$(try "$name" "$state")"
    got["$name|$state"]="$result"
    if [ "${result:0:1}" = "${want[$1]}" ]; then good "$name: $result"; else bad "$name: $result, expected ${want[$1]}"; fi
  done
}
# policy.sh with the values of this rig; a case sets the one it changes before the call.
policy() {
  PATH="$work/bin:$PATH" KUBE_CONTEXT="$context" CALICOCTL="$work/flaky" REHEARSAL="${SWITCH-1}" \
    ORCE_NAMESPACE="${IN:-xfsc-orce-dev}" ORCE_LABEL="${LABEL:-app=xfsc-orce}" HOST_ENDPOINTS="${HOSTS:-no}" \
    RUNNER_CIDR="${RUNNER_AT:-$runner/32}" RUNNER_NODE_CIDRS="${NODES-$znode/32}" RUNNER_NODE_PORT="${NODE_PORT-$node_port}" \
    ZONE_B_EDGE_CIDR="${EDGE_AT:-$edge/32}" scripts/orce-runner-egress/policy.sh "$@"
}
# shellcheck disable=SC2317,SC2329  # stops calls it
alone() { # alone <policy.sh arguments...>: in a process group of its own, for a signal to all of it
  set -m; { trap : INT TERM; policy "$@"; } & set +m   # the shell in front of policy.sh waits for it
  wait "$!"
}
show() { sed 's/^/      | /' "$work/policy.txt"; }
passes() { # passes <what> <policy.sh arguments...>
  if policy "${@:2}" >"$work/policy.txt" 2>&1; then good "$2 $3: $1"; else bad "$2 $3 should pass: $1"; fi
  show
}
quietly() { # quietly <what> <policy.sh arguments...>: passes, its output only when it does not
  if policy "${@:2}" >"$work/policy.txt" 2>&1; then good "$2 $3: $1"; else bad "$2 $3 should pass: $1"; show; fi
}
guarded() { # guarded <what> <why> <policy.sh arguments...>: stopped before anything is written, or read beyond the nodes
  local rc=0
  policy "${@:3}" >"$work/policy.txt" 2>&1 || rc=$?
  if [ "$rc" = 2 ] && [ "$(wc -l <"$work/policy.txt")" -eq 1 ] && grep -qF "policy.sh: $2" "$work/policy.txt"; then good "$3 $4 stops: $1"
  else bad "$3 $4 did not stop: $1"; show; fi
}
refuses() { # refuses <what> <the line it must fail on> <what it must name> <policy.sh arguments...>: that line alone
  if policy "${@:4}" >"$work/policy.txt" 2>&1; then bad "$4 $5 passed: $1"
  elif [ "$(grep -c '^FAIL' "$work/policy.txt")" = 1 ] && grep -qF "FAIL  $2" "$work/policy.txt" && grep -qF -- "$3" "$work/policy.txt"; then
    good "$4 $5 refuses: $1"; return
  else bad "$4 $5 failed for another reason: $1"; fi
  show
}
uncovered() { # uncovered <what> <the line it must fail on> <check|apply>: outside the rehearsal, on the runner part
  if policy "$3" runner >"$work/policy.txt" 2>&1 || ! grep -qF "FAIL  $2" "$work/policy.txt" ||
    { [ "$3" = apply ] && ! grep -q '^FAIL  nothing was written' "$work/policy.txt"; }; then bad "$3 runner went on outside the rehearsal without $1"; show
  else good "$3 runner refuses, outside the rehearsal: without $1"; fi
}
stops() { # stops <what> <what it must say> <policy.sh arguments...>: a write that did not go as it should
  # Each object it names has its UID beside it, which is this run's own: compared without.
  if "${RUN:-policy}" "${@:3}" >"$work/policy.txt" 2>&1 || ! sed -E 's/ \(UID [0-9a-f-]{36}\)//g; s/ the UID [0-9a-f-]{36}/ the UID/' "$work/policy.txt" | grep -qF -- "$2"; then bad "$3 $4 did not stop as it should: $1"; show
  else good "$3 $4 stops: $1"; grep '^FAIL' "$work/policy.txt" | sed 's/^/      | /'; fi
}
# Whose the object is: this rehearsal's somebody else writes order 7 in a Calico policy, and selects no pod there is in the other.
whose() { # whose <runner|edge>
  local is
  if [ "$1" = runner ]; then is="$(k get globalnetworkpolicies.crd.projectcalico.org ztd-egress.runner --ignore-not-found -o jsonpath='{.spec.order}')"
  else is="$(k -n xfsc-orce-dev get networkpolicies.networking.k8s.io xfsc-orce-no-zone-b-edge --ignore-not-found -o jsonpath='{.spec.podSelector.matchLabels.app}')"; fi
  case "$is" in "") echo nobody ;; 7|none) echo "somebody else" ;; *) echo ours ;; esac
}
settle() { sleep 10; }   # Felix programs a policy within a second or two; every row of the matrix opens a new connection

# The two reset calls, with the right bearer whoever the caller is: what is refused is the source.
reset() { # reset <namespace> <pod> <step>: the runner's HTTP status, or refused
  local code rc=0
  code="$(k -n "$1" exec "$2" -c curl -- curl -sk -o /dev/null -m 10 --connect-timeout 4 -w '%{http_code}' -H "Authorization: Bearer $(cat "$work/tls/token")" \
    -d "{\"requestId\":\"$(openssl rand -hex 8)\",\"scenarioId\":\"rehearsal\",\"generation\":1,\"operator\":{\"preferredUsername\":\"o\",\"subject\":\"o\"}}" \
    "https://$runner/steps/$3" 2>/dev/null)" || rc=$?
  if [ "$rc" = 28 ] && [ "$code" = 000 ]; then echo refused; else echo "$code"; fi
}
# How often each service was really reset, and how many calls the runner recorded.
resets() {
  echo "resource=$(docker logs ztd-re-resource 2>&1 | grep -c '"protected resource reset"' || true)" \
    "participant=$(docker logs ztd-re-participant 2>&1 | grep -c '"participant lifecycle transition".*"reason":"reset"' || true)" \
    "recorded=$(docker exec ztd-re-postgres psql -U postgres -Atc 'select count(*) from hook_request')"
}
more() { # more <counts> <n for each service>: the counts after n further resets of each
  awk -v n="$2" '{ split($1, a, "="); split($2, b, "="); split($3, c, "="); printf "resource=%d participant=%d recorded=%d\n", a[2] + n, b[2] + n, c[2] + 2 * n }' <<<"$1"
}
on_node() { # on_node <node> <command...>: in the node's calico-node, which has the tools Calico writes its rules with
  local p
  p="$(k -n kube-system get pods -l k8s-app=calico-node --field-selector "spec.nodeName=$1" -o name)"
  k -n kube-system exec "$p" -c calico-node -- "${@:2}" 2>/dev/null
}
# The packets counted by the saved rules on the input that name an address ("": any) as the destination and
# are a source's, by the rehearsal's own comment, or a policy's. Calico writes the policy's name on the first
# rule of its chain alone: the others are found by the chain.
# shellcheck disable=SC2317,SC2329  # growth calls it by name
sent_by() { awk -v c="\"rehearsal $1\"" -v d=" -d ${2:+$2/32 }" 'index($0, c) && index($0, d) { sub(/^\[/, ""); n += $0 } END { print n + 0 }'; }
refused_by() {
  awk -v c="\"Policy $1 egress\"" -v d=" -d ${2:+$2/32 }" 'index($0, c) { chain[$3] = 1 }
    ($3 in chain) && index($0, d) { sub(/^\[/, ""); n += $0 } END { print n + 0 }'
}
# The packets that a policy's own deny rules counted, for every address or for one, over both nodes or on
# one: what explains a refusal.
denied() { # denied <policy> [node] [address]
  local n
  for n in ${2:-"$node" "$worker"}; do on_node "$n" iptables-nft-save -c -t filter; done | refused_by "$1" "${3:-}"
}
# One line per use of a held connection, on stderr, which curl does not hold back: the files have to say now
# what was used by now. A use that got no answer says why, in curl's words.
uses='%{stderr}%{http_code} exit=%{exitcode} new=%{num_connects} %{errormsg}\n'
used_as() { # used_as <file>: "404 exit=0 new=1,404 exit=0 new=0,000 exit=28"; 28 is a timeout, here of the connect alone
  sed -E 's/^(000 exit=[0-9]+) .*/\1/; s/ +$//' "$1" | paste -sd, -
}
reset_allowed() { # reset_allowed <who> <namespace> <pod>
  local counts
  counts="$(resets)"
  expect "$1: POST /steps/reset-resource, reset-participant" "200 200" "$(reset "$2" "$3" reset-resource) $(reset "$2" "$3" reset-participant)"
  expect "$1: each service was reset once, by its POST /reset" "$(more "$counts" 1)" "$(resets)"
}
reset_refused() { # reset_refused <who> <namespace> <pod> <policy>
  local counts packets
  counts="$(resets)" packets="$(denied "$4")"
  expect "$1, with the right bearer: POST /steps/reset-resource, reset-participant" "refused refused" "$(reset "$2" "$3" reset-resource) $(reset "$2" "$3" reset-participant)"
  expect "$1: neither service was reset, the runner recorded no call" "$counts" "$(resets)"
  if [ "$(denied "$4")" -gt "$packets" ]; then good "$1: the deny rules of $4 counted the packets"; else bad "$1: the deny rules of $4 counted nothing"; fi
  expect "$1: control, the other external at the same moment" open "$(connect "$2" "$3" "http://$other:443/")"
  expect "$1: control, the runner answers the approved ORCE at the same moment" open "$(connect "${APPROVED:-xfsc-orce-dev}" orce "https://$runner/")"
}

# Connections opened before the runner part is applied, from every node, each used three times 30 s apart:
# before the policies, after them, and after the runner and the NodePort's stand-in restarted. The second use
# is still answered: an isolation failure, expected, which the restart ends. Every pod holds one to the other
# external meanwhile, which has to stay open, and ORCE's own have to come back.
#
# The third use must end in a connect timeout, and by the policy: the rehearsal counts the packets with which
# each source asks each destination for a new connection, before any policy sees them, and the policy's rule for
# that destination, on that node, must have refused exactly as many as its sources sent.
held_connections() {
  local row who ns pod on policy to address url ok want file its_ns its_pod its_node its_policy i n sent all refused files=() pids=() start rows=(
    "other workload|apps|other|$worker|ztd-egress.runner"
    "other workload on the second node|apps|other-node|$node|ztd-egress.runner"
    "the other ORCE|ztd-orce|orce|$worker|ztd-egress.runner"
    "host-network pod|apps|host-network|$worker|ztd-egress.runner-hosts"
    "host-network pod on the second node|apps|host-network-node|$node|ztd-egress.runner-hosts"
    "ORCE|xfsc-orce-dev|orce|$worker|"
  )
  used() { # used <n>: every connection was used n times by now
    for f in "${files[@]}"; do [ "$(wc -l <"$f")" -eq "$1" ] || return 1; done
  }
  counting() { # counting <-I|-D>: the rules that count, which decide nothing
    for row in "${rows[@]}"; do
      IFS='|' read -r who ns pod on policy <<<"$row"
      [ -n "$policy" ] || continue
      for to in "$runner" "$znode"; do
        case "$policy" in   # a host-network pod sends as its node does: its packets start there
          *-hosts) on_node "$on" iptables-nft -w -t mangle "$1" OUTPUT -d "$to" -p tcp -m conntrack --ctstate NEW -m comment --comment "rehearsal $ns/$pod" ;;
          *) on_node "$on" iptables-nft -w -t mangle "$1" PREROUTING -s "$(k -n "$ns" get pod "$pod" -o jsonpath='{.status.podIP}')" -d "$to" -p tcp -m conntrack --ctstate NEW -m comment --comment "rehearsal $ns/$pod" ;;
        esac
      done
    done
  }
  snapshot() { # snapshot <before|after>: every rule of both nodes with its count
    for n in "$node" "$worker"; do on_node "$n" iptables-nft-save -c >"$work/rules-$1-$n.txt"; done
  }
  growth() { # growth <node> <sent_by|refused_by> <source or policy> <address>
    echo $(($("$2" "$3" "$4" <"$work/rules-after-$1.txt") - $("$2" "$3" "$4" <"$work/rules-before-$1.txt")))
  }
  counting -I
  start=$SECONDS
  for row in "${rows[@]}"; do
    IFS='|' read -r who ns pod on policy <<<"$row"
    for to in runner nodeport other; do
      case "$to" in runner) url="https://$runner/" ;; nodeport) url="http://$znode:$node_port/" ;; *) url="http://$other:443/" ;; esac
      files+=("$work/held-$ns-$pod-$to.txt")
      # shellcheck disable=SC2016  # the pod's shell expands it
      k -n "$ns" exec "$pod" -c curl -- sh -c 'exec curl -sk --rate 2/m --connect-timeout 4 -w "$2" \
        -o /dev/null "$1" -o /dev/null "$1" -o /dev/null "$1" 2>&1' sh "$url" "$uses" >"${files[-1]}" 2>/dev/null &
      pids+=($!)
    done
  done
  for _ in $(seq 1 20); do used 1 && break; sleep 1; done
  HOSTS=yes quietly "with connections open from every node" apply runner
  if used 1; then good "every connection was opened before the policies, its next use is after them ($((SECONDS - start)) s)"; else bad "a connection was not open before the policies, or was used again too soon"; fi
  for _ in $(seq 1 40); do used 2 && break; sleep 1; done
  snapshot before
  # One second to stop: all of it has to end before the connections' next use.
  docker restart -t 1 ztd-re-runner ztd-re-znode >/dev/null
  docker restart -t 1 ztd-re-znode-other >/dev/null   # it lives in the other's network
  if used 2; then good "every connection was used once after the policies, and not again until the restart was over"; else bad "a connection was not used between the policies and the restart, or was used during it"; fi
  [ "$(address ztd-re-runner) $(address ztd-re-znode)" = "$runner $znode" ] || die "a destination came back at another address: another container on the shared kind network took the one it had; run the rehearsal again"
  for i in "${pids[@]}"; do wait "$i" || true; done
  snapshot after
  for i in "${!rows[@]}"; do
    IFS='|' read -r who ns pod on policy <<<"${rows[$i]}"
    for to in runner nodeport; do
      ok=200 address="$znode"; [ "$to" = nodeport ] || { ok=404 address="$runner"; }
      want="$ok exit=0 new=1,$ok exit=0 new=0" file="$work/held-$ns-$pod-$to.txt"
      if [ -z "$policy" ]; then
        expect "$who, connection to the $to: before the policies, after them, and a new one after the restart" "$want,$ok exit=0 new=1" "$(used_as "$file")"
        continue
      fi
      expect "$who, connection to the $to opened before the policies: still answered after them, AN ISOLATION FAILURE UNTIL THE RESTART; after it, a connect timeout" \
        "$want,000 exit=28" "$(used_as "$file")"
      echo "      | after the restart: $(sed -n '3s/^000 exit=[0-9]* new=[0-9]* //p' "$file")"
      sent="$(growth "$on" sent_by "$ns/$pod" "$address")" refused="$(growth "$on" refused_by "$policy" "$address")" all=0
      for row in "${rows[@]}"; do
        IFS='|' read -r _ its_ns its_pod its_node its_policy <<<"$row"
        [ "$its_node|$its_policy" != "$on|$policy" ] || all=$((all + $(growth "$on" sent_by "$its_ns/$its_pod" "$address")))
      done
      if [ "$sent" -gt 0 ] && [ "$refused" = "$all" ]; then good "$who: $policy refused the packets to the $to on its own node: $sent of its own, $refused refused of $all sent"
      else bad "$who: $policy did not refuse exactly the packets to the $to on its own node: $sent of its own, $refused refused of $all sent"; fi
    done
    expect "$who: control, its connection to the other external all the while" "200 exit=0 new=1,200 exit=0 new=0,200 exit=0 new=0" "$(used_as "$work/held-$ns-$pod-other.txt")"
  done
  counting -D
  reset_allowed "ORCE, the runner restarted" xfsc-orce-dev orce
}

# A pod that keeps trying while policies come and go, until told to stop.
watch() { # watch <name> <namespace> <pod> <url>
  k -n "$2" exec "$3" -c curl -- sh -c 'rm -f /tmp/stop; n=0; bad=0
    while [ ! -f /tmp/stop ]; do n=$((n + 1)); curl -sk -o /dev/null -m 2 "$1" || bad=$((bad + 1)); sleep 0.3; done
    echo "$n $bad"' sh "$4" >"$work/watch-$1.txt" 2>/dev/null &
}
watched() { # watched <what> <name> <namespace> <pod> <none|all>: how many of its tries may fail
  local n bad
  k -n "$3" exec "$4" -c curl -- touch /tmp/stop
  for _ in $(seq 1 20); do [ -s "$work/watch-$2.txt" ] && break; sleep 1; done
  read -r n bad <"$work/watch-$2.txt" || true
  if [ "${n:-0}" -gt 20 ] && [ "$bad" = "$([ "$5" = none ] && echo 0 || echo "$n")" ]; then good "$1: $n tries, $bad failed"
  else bad "$1: ${n:-no} tries, ${bad:-?} failed, expected $5 to fail"; fi
}
parts() { # parts: which objects of the runner part are there
  { k get tiers.crd.projectcalico.org -o name; k get globalnetworkpolicies.crd.projectcalico.org -o name; } | sed -n 's/^[^/]*\/\(ztd-egress.*\)/\1/p' | sort | paste -sd, -
}

sleep 5
# Each address by its name, wherever no further digit makes it another one; twice, as two in a row share what is between.
redact=()
for a in "$runner=<runner>" "$other=<other>" "$edge=<edge>" "$znode=<zone A node>" "$trust_list=<trust list>"; do
  ip="${a%%=*}"
  for _ in 1 2; do redact+=(-e "s/(^|[^0-9])${ip//./\\.}([^0-9]|\$)/\\1${a#*=}\\2/g"); done
done
exec {log}> >(sed -E "${redact[@]}" | tee "$out/run.txt")
logger=$!
{
  matrix_in 0
  echo "== the reset calls, before: any pod that holds the bearer resets both services"
  reset_allowed "ORCE" xfsc-orce-dev orce
  reset_allowed "other workload" apps other
  counts="$(resets)"
  expect "other workload without the bearer: the runner answers, so it was reached" 401 \
    "$(k -n apps exec other -c curl -- curl -sk -o /dev/null -m 10 -w '%{http_code}' -X POST "https://$runner/steps/reset-resource" 2>/dev/null || true)"
  expect "other workload without the bearer: no service was reset" "$counts" "$(resets)"

  echo "== the checks, before anything is applied"
  # ORCE is fixed: the rendering names it by itself, and only this cluster may be given another one.
  if [ "$(policy render runner 2>&1 | grep -c "namespace == 'xfsc-orce-dev' && app == 'xfsc-orce'")" = 1 ]; then good "render runner names the ORCE that calls it by itself"
  else bad "render runner does not name the ORCE that calls it"; fi
  for p in runner edge; do
    for m in render check check-installed apply withdraw; do
      IN=ztd-orce LABEL=app.kubernetes.io/name=orce SWITCH="" guarded "the other ORCE, without REHEARSAL" "ORCE is app=xfsc-orce in xfsc-orce-dev" "$m" "$p"
    done
    IN=ztd-orce LABEL=app.kubernetes.io/name=orce guarded "the other ORCE, with REHEARSAL=1" "ORCE is app=xfsc-orce in xfsc-orce-dev" render "$p"
    # The same cluster, whose nodes now say they are somebody else's.
    touch "$work/elsewhere"
    for m in check check-installed apply withdraw; do
      IN=ztd-orce LABEL=app.kubernetes.io/name=orce guarded "the other ORCE, with REHEARSAL=1 on another cluster" "REHEARSAL=1 is for the rehearsal's own kind cluster" "$m" "$p"
    done
    guarded "REHEARSAL=1 on another cluster, the right ORCE" "REHEARSAL=1 is for the rehearsal's own kind cluster" apply "$p"
    rm "${work:?}/elsewhere"
  done
  expect "objects of ours after those" ",0" "$(parts),$(k get networkpolicies.networking.k8s.io -A -o name | grep -c zone-b-edge || true)"
  passes "the provider's firewall is known for what it is, nothing else stands in the way" check runner
  HOSTS=yes passes "the same with the nodes included" check runner
  passes "ORCE found, nothing that adds to the policy" check edge
  if grep -q "^note  ORCE's own account (default) can create or enter pods in every namespace" "$work/policy.txt"; then good "check edge names the account of ORCE that can create pods anywhere"
  else bad "check edge does not name the account of ORCE that can create pods anywhere"; show; fi
  # Outside the rehearsal, with addresses that are public and no host's: every way to the runner must be covered.
  SWITCH="" RUNNER_AT=192.0.0.9/32 NODES=192.0.0.10/32 HOSTS=yes passes "outside the rehearsal, the nodes and the NodePort covered" check runner
  for m in check apply; do
    SWITCH="" RUNNER_AT=192.0.0.9/32 NODES=192.0.0.10/32 uncovered "the nodes" "HOST_ENDPOINTS=no: the nodes" "$m"
    SWITCH="" RUNNER_AT=192.0.0.9/32 NODES="" NODE_PORT="" HOSTS=yes uncovered "zone A's nodes" "no node of zone A given" "$m"
  done
  expect "objects of ours after those" "" "$(parts)"
  refuses "nothing is installed yet" "the whole part is installed" "ztd-egress.runner: not there" check-installed runner
  refuses "nothing is installed yet" "the whole part is installed" "xfsc-orce-no-zone-b-edge: not there" check-installed edge
  LABEL=app=absent refuses "no pod with ORCE's label" "ORCE's pods" "none found" check runner
  firewall "role == 'hostendpoint'" "[{action: Deny, destination: {nets: [192.0.2.0/24]}}, {action: Allow}]"
  refuses "a cluster-node-firewall that also denies" "no other policy" "its egress rules are not all Allow" check runner
  firewall "all()" "[{action: Allow}]"
  refuses "a cluster-node-firewall that selects more than the nodes" "no other policy" "its selector is all()" check runner
  firewall "role == 'hostendpoint'" "[{action: Allow}]" "namespaceSelector: 'all()'"
  refuses "a cluster-node-firewall with a field nobody judged" "no other policy" "namespaceSelector" check edge
  firewall "role == 'hostendpoint'" "[{action: Allow}]"
  k -n apps label pod same-label role=hostendpoint >/dev/null
  refuses "a pod that carries the label the firewall selects" "no other policy" "pod apps/same-label" check runner
  k -n apps label pod same-label role- >/dev/null
  k -n apps create deployment sleeper --image="$WHOAMI_IMAGE" --replicas=0 >/dev/null
  k -n apps patch deployment sleeper --type merge -p '{"spec":{"template":{"metadata":{"labels":{"role":"hostendpoint"}}}}}' >/dev/null
  refuses "a workload without pods whose template carries it" "no other policy" "Deployment apps/sleeper" check runner
  k -n apps delete deployment sleeper >/dev/null
  calicoctl apply -f - >/dev/null <<'POLICY'
apiVersion: projectcalico.org/v3
kind: GlobalNetworkPolicy
metadata: {name: somebody-elses}
spec: {order: 1, selector: "app == 'none'", types: [Egress], egress: [{action: Allow}]}
POLICY
  refuses "a Calico egress policy nobody knows" "no other policy" "(global)/somebody-elses order=1" check runner
  refuses "a Calico egress policy nobody knows" "no other policy" "(global)/somebody-elses order=1" check edge
  if policy apply runner >"$work/policy.txt" 2>&1 || [ -n "$(parts)" ]; then bad "apply went on past a check that fails"; show
  else good "apply runner writes nothing when its check fails"; fi
  calicoctl delete globalnetworkpolicy somebody-elses >/dev/null
  calicoctl apply -f - >/dev/null <<'POLICY'
apiVersion: projectcalico.org/v3
kind: Tier
metadata: {name: somebody-elses}
spec: {order: 50}
POLICY
  refuses "a tier nobody knows" "no tier but Calico's own" "somebody-elses order=50" check runner
  calicoctl delete tier somebody-elses >/dev/null
  k apply -f - >/dev/null <<'POLICY'
apiVersion: policy.networking.k8s.io/v1alpha1
kind: AdminNetworkPolicy
metadata: {name: somebody-elses}
spec:
  priority: 10
  subject: {namespaces: {matchLabels: {none: "true"}}}
  egress: [{action: Allow, to: [{namespaces: {}}]}]
POLICY
  refuses "an AdminNetworkPolicy with egress rules" "no other policy" "adminnetworkpolicies/somebody-elses" check runner
  # The same policy, when the cluster cannot be asked about it: nothing may be written on that.
  echo "get crd adminnetworkpolicies" >"$work/fail-read"
  for p in runner edge; do
    refuses "a read that fails, with that policy there" "the cluster could not be read" "adminnetworkpolicies" check "$p"
    if policy apply "$p" >"$work/policy.txt" 2>&1 || ! grep -q '^FAIL  nothing was written' "$work/policy.txt"; then bad "apply $p went on past a read that failed"; show
    else good "apply $p writes nothing when a read fails"; fi
  done
  rm "${work:?}/fail-read"
  k delete adminnetworkpolicies.policy.networking.k8s.io somebody-elses >/dev/null
  # What carries the runner part's names is judged before the other part is applied beside it.
  calicoctl apply -f - >/dev/null <<'POLICY'
apiVersion: projectcalico.org/v3
kind: Tier
metadata: {name: ztd-egress}
spec: {order: 100, defaultAction: Pass}
---
apiVersion: projectcalico.org/v3
kind: GlobalNetworkPolicy
metadata: {name: ztd-egress.runner}
spec: {tier: ztd-egress, order: 100, selector: "app == 'none'", types: [Egress], egress: [{action: Allow}]}
POLICY
  refuses "a policy with the name of the runner's, which allows" "no other policy" "ztd-egress.runner: not of the form" check edge
  refuses "the same, from its own side" "what is installed of this part is what these values render" "ztd-egress.runner: not as rendered" check runner
  quietly "what carries those names" withdraw runner
  calicoctl apply -f - >/dev/null <<POLICY
apiVersion: projectcalico.org/v3
kind: HostEndpoint
metadata: {name: second}
spec: {node: $worker, interfaceName: none0}
POLICY
  HOSTS=yes refuses "a host endpoint that the provider's policy does not select" "no host endpoint outside that policy" "second is without the label" check runner
  calicoctl delete hostendpoint second >/dev/null
  # Labelled through Calico's API, as calicoctl writes it: Calico v3.30 keeps the label in its annotation only.
  calicoctl apply -f - >/dev/null <<POLICY
apiVersion: projectcalico.org/v3
kind: HostEndpoint
metadata: {name: third, labels: {role: hostendpoint}}
spec: {node: $worker, interfaceName: none1}
POLICY
  stored="$(k get hostendpoints.crd.projectcalico.org third -o json)"
  if jq -e '(.metadata.labels.role // "") != "hostendpoint" and (.metadata.annotations["projectcalico.org/metadata"] | fromjson | .labels.role) == "hostendpoint"' <<<"$stored" >/dev/null
  then good "a host endpoint labelled through Calico's API keeps its label in the annotation only"
  else bad "a host endpoint labelled through Calico's API: its label is not where Calico v3.30 is known to keep it"; fi
  HOSTS=yes passes "a host endpoint labelled through Calico's API counts as labelled" check runner
  calicoctl delete hostendpoint third >/dev/null
  k patch felixconfigurations.crd.projectcalico.org default --type merge -p '{"spec":{"failsafeOutboundHostPorts":[{"protocol":"tcp","port":443}]}}' >/dev/null
  HOSTS=yes refuses "a failsafe port that lets the nodes past any policy" "no failsafe port" "443" check runner
  k patch felixconfigurations.crd.projectcalico.org default --type merge -p '{"spec":{"failsafeOutboundHostPorts":null}}' >/dev/null
  pod xfsc-orce-dev orce-on-host "app: xfsc-orce" true | k apply -f - >/dev/null
  refuses "a pod of ORCE on the host network" "no pod of ORCE on the host network" "xfsc-orce-dev/orce-on-host" check edge
  k -n xfsc-orce-dev delete pod orce-on-host >/dev/null

  echo "== zone B's entry, closed to ORCE"
  expect "from ORCE's own container, node -> zone B's entry" connect "$(from_orce "$edge")"
  expect "control, ORCE's pod reaches the stand-in for TRAIN's public entry, before the policy" "trust-list 200" "$(reads_trust_list)"
  # One connection opened before the policy and used again 30 s later, after it.
  # shellcheck disable=SC2016  # the pod's shell expands it
  k -n xfsc-orce-dev exec orce -c curl -- sh -c 'exec curl -s --rate 2/m -w "$2" -o /dev/null "$1" -o /dev/null "$1" 2>&1' sh "http://$edge:443/" "$uses" >"$work/held-edge.txt" 2>/dev/null &
  held=$!
  sleep 3
  passes "from the check to the installed policy" apply edge
  wait "$held" || true
  expect "a connection from ORCE to zone B's entry opened before the policy: still answered after it, AN ISOLATION FAILURE UNTIL ORCE RESTARTS" "200 exit=0 new=1,200 exit=0 new=0" "$(used_as "$work/held-edge.txt")"
  matrix_in 1
  expect "from ORCE's own container, node -> zone B's entry" timeout "$(from_orce "$edge")"
  expect "control, ORCE's pod reaches the stand-in for TRAIN's public entry, with zone B's entry refused" "trust-list 200" "$(reads_trust_list)"
  expect "from ORCE's own container, node -> runner" connect "$(from_orce "$runner")"
  quietly "again, on what is there already" apply edge
  k -n xfsc-orce-dev label pod orce role=hostendpoint >/dev/null; settle
  expect "with the label of the provider's policy on ORCE's pod, ORCE -> zone B's entry (limit)" open "$(connect xfsc-orce-dev orce "http://$edge:443/")"
  refuses "that label on ORCE's pod" "no other policy" "pod xfsc-orce-dev/orce" check edge
  k -n xfsc-orce-dev label pod orce role- >/dev/null
  EDGE_AT=192.0.2.1/32 refuses "installed for another address of zone B's entry" "the whole part is installed" "not as rendered" check-installed edge
  # What another policy allows ORCE adds up with ours.
  k apply -f - >/dev/null <<'POLICY'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-all-egress, namespace: xfsc-orce-dev}
spec: {podSelector: {}, policyTypes: [Egress], egress: [{}]}
POLICY
  settle
  expect "with another NetworkPolicy that allows ORCE everything, ORCE -> zone B's entry (limit)" open "$(connect xfsc-orce-dev orce "http://$edge:443/")"
  refuses "another egress policy that selects ORCE's pods" "no other egress policy" "allow-all-egress: selects them now" check edge
  k -n xfsc-orce-dev delete networkpolicy allow-all-egress >/dev/null
  # The same policy for a version of ORCE that does not run yet: the block holds today, not after a rollout.
  k apply -f - >/dev/null <<'POLICY'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: next-version, namespace: xfsc-orce-dev}
spec: {podSelector: {matchLabels: {app: xfsc-orce, track: next}}, policyTypes: [Egress], egress: [{}]}
POLICY
  refuses "an egress policy that could select ORCE's later pods" "no other egress policy" "next-version: could select" check edge
  k -n xfsc-orce-dev delete networkpolicy next-version >/dev/null
  # A Calico object that names the address, with the label Calico gives pods: a rule for every namespace would take it in.
  calicoctl apply -f - >/dev/null <<POLICY
apiVersion: projectcalico.org/v3
kind: NetworkSet
metadata: {name: names-the-entry, namespace: apps}
spec: {nets: ["$edge/32"]}
POLICY
  k -n apps label networksets.crd.projectcalico.org names-the-entry projectcalico.org/orchestrator=k8s >/dev/null; settle
  expect "with a Calico NetworkSet that passes the address off as a pod, ORCE -> zone B's entry" refused "$(connect xfsc-orce-dev orce "http://$edge:443/")"
  calicoctl delete networkset names-the-entry --namespace=apps >/dev/null

  echo "== the runner, refused to every pod but ORCE's"
  # One connection of another workload, opened before the policy, used after it, and again after the runner restarted.
  # shellcheck disable=SC2016  # the pod's shell expands it
  k -n apps exec other -- sh -c 'exec curl -sk --rate 2/m --connect-timeout 4 -w "$2" \
    -o /dev/null "$1" -o /dev/null "$1" -o /dev/null "$1" 2>&1' sh "https://$runner/" "$uses" >"$work/held.txt" 2>/dev/null &
  held=$!
  since=$SECONDS
  sleep 2
  passes "from the check to the installed tier and policy" apply runner
  [ $((SECONDS - since)) -lt 28 ] || bad "the apply took longer than the pause of the held connection, which proves nothing then"
  while [ $((SECONDS - since)) -lt 40 ]; do sleep 1; done
  packets="$(denied ztd-egress.runner "$worker" "$runner")"
  docker restart ztd-re-runner >/dev/null
  [ "$(address ztd-re-runner)" = "$runner" ] || die "the runner came back at another address: another container on the shared kind network took the one it had; run the rehearsal again"
  wait "$held" || true
  expect "a connection of another workload opened before the policy: still answered after it, AN ISOLATION FAILURE UNTIL THE RUNNER RESTARTS; after that, a connect timeout" \
    "404 exit=0 new=1,404 exit=0 new=0,000 exit=28" "$(used_as "$work/held.txt")"
  if [ "$(denied ztd-egress.runner "$worker" "$runner")" -gt "$packets" ]; then good "the same: the deny rule of ztd-egress.runner for the runner counted its packets, the only ones on that node"
  else bad "the same: the deny rule of ztd-egress.runner for the runner counted nothing on that node"; fi
  matrix_in 2
  echo "== the reset calls: ORCE's reach both services, nobody else's reach either"
  reset_allowed "ORCE" xfsc-orce-dev orce
  reset_refused "other workload" apps other ztd-egress.runner
  reset_refused "other workload on the second node" apps other-node ztd-egress.runner
  reset_refused "the other ORCE" ztd-orce orce ztd-egress.runner
  reset_refused "neighbour in ORCE's namespace" xfsc-orce-dev neighbour ztd-egress.runner
  reset_allowed "host-network pod (limit, HOST_ENDPOINTS=no)" apps host-network
  echo "== a default deny of egress added after the policy keeps its meaning"
  expect "before it: pod -> other external" open "$(connect late later "http://$other:443/")"
  default_deny late | k apply -f - >/dev/null; settle
  expect "after it: pod -> other external" refused "$(connect late later "http://$other:443/")"
  k -n late delete networkpolicy default-deny allow-dns-egress >/dev/null
  RUNNER_AT=192.0.2.1/32 refuses "installed for another runner address" "the whole part is installed" "ztd-egress.runner: not as rendered" check-installed runner
  policy apply runner >/dev/null 2>&1 || bad "apply again on the same part"
  k -n apps label pod other role=hostendpoint >/dev/null; k -n closed label pod isolated role=hostendpoint >/dev/null; settle
  expect "with the label of the provider's policy, other workload -> runner" refused "$(connect apps other "https://$runner/")"
  expect "with that label, a namespace with a default deny -> runner" refused "$(connect closed isolated "https://$runner/")"
  expect "with that label, a namespace with a default deny -> other external (the provider's policy, with or without ours)" open "$(connect closed isolated "http://$other:443/")"
  k -n apps label pod other role- >/dev/null; k -n closed label pod isolated role- >/dev/null
  if RUNNER_AT=192.0.2.1/32 policy apply runner >"$work/policy.txt" 2>&1 || ! grep -q '^FAIL  nothing was written' "$work/policy.txt"; then bad "apply over other values went on"; show
  else good "apply runner writes nothing over a part installed with other values"; fi
  HOSTS=yes refuses "installed without the nodes, which are wanted" "the part is installed whole or not at all" "ztd-egress.runner-hosts: not there" check runner

  echo "== and to the nodes, by completing what is there"
  HOSTS=yes passes "the policy for the nodes added to the rest" apply runner
  settle
  matrix_in 3
  reset_allowed "ORCE" xfsc-orce-dev orce
  reset_refused "host-network pod" apps host-network ztd-egress.runner-hosts
  reset_refused "host-network pod on the second node" apps host-network-node ztd-egress.runner-hosts
  refuses "installed with the nodes, which are not wanted" "the whole part is installed" "ztd-egress.runner-hosts: not as rendered" check-installed runner
  HOSTS=yes quietly "the whole part" check-installed runner
  quietly "the two parts together" check-installed edge
  HOSTS=yes policy render runner | sed "s/${runner//./\\.}/<runner>/g; s/${znode//./\\.}/<zone A node>/g" >"$out/runner.yaml"
  policy render edge | sed "s/${edge//./\\.}/<edge>/g" >"$out/zone-b-edge.yaml"

  echo "== withdrawal of both"
  passes "from the whole part to nothing" withdraw runner
  passes "from the whole part to nothing" withdraw edge
  quietly "again, with nothing there" withdraw runner
  settle
  matrix_in 4
  reset_allowed "other workload" apps other

  echo "== connections opened before the runner part, on each node"
  held_connections
  quietly "after the connections" withdraw runner

  echo "== writes that fail, and parts left half done; three pods keep trying all the while"
  watch other apps other "http://$other:443/"
  watch orce xfsc-orce-dev orce "https://$runner/"
  watch closed closed isolated "http://$other:443/"
  by_hand="reconcile it by hand." also="Also created by this run, as read now:" none="Nothing else that this run created is left" same="there, its spec unchanged" np_is=networkpolicy/xfsc-orce-no-zone-b-edge gnp_is=globalnetworkpolicy/ztd-egress.runner
  unsure="was stored is not known, as the cluster gave neither its UID nor a refusal that proves it was not."
  arrive="and the write may still arrive, so nothing was deleted; check says later whether it did: $by_hand"
  not_ours="is there, but is not the one this run created, which had the UID"
  kept="tier/ztd-egress stays. As read now it is the one this run created, its spec unchanged, with no policy in it, so it changes nothing: apply again completes the part, withdraw removes it"
  # Refused: the policies before it are removed and the tier stays. Not known (never sent, or stored with its answer lost):
  # everything stays. Apply again, or withdraw, goes on from each.
  was="" before=""   # what is there before each object is written, and how apply names it
  for object in tier/ztd-egress globalnetworkpolicy/ztd-egress.runner globalnetworkpolicy/ztd-egress.runner-hosts; do
    for when in early unsent late; do
      echo "$when ${object%%/*}_${object#*/}.yaml" >"$work/fail"
      case "$when" in
        early) says="the cluster refused $object: that write stored nothing" rest="${was:+ztd-egress}" ;;
        unsent) says="whether $object $unsure It is not there now, $arrive ${before:+$also }${before:-$none}" rest="$was" ;;
        late) says="whether $object $unsure It is there now, with this run's id, $arrive ${before:+$also }${before:-$none}" rest="${was:+$was,}${object#*/}" ;;
      esac
      HOSTS=yes stops "the write of $object ($when)" "$says" apply runner
      expect "apply fails at $object ($when): what is left" "$rest" "$(parts)"
      if [ "$when" = early ] && [ -n "$was" ] && ! sed -E 's/ \(UID [0-9a-f-]{36}\)//' "$work/policy.txt" | grep -qF "note  $kept"; then bad "apply does not say that its tier stays"; show; fi
      rm "${work:?}/fail"
      if [ "$object $when" = "$gnp_is early" ]; then HOSTS=yes quietly "from the tier left alone" apply runner; fi
      quietly "from there" withdraw runner
      expect "what is left" "" "$(parts)"
    done
    was="${was:+$was,}${object#*/}" before="${before:+$before; }$object: $same"
  done
  # What somebody else creates between the read and the write stays, and so does what stands under it.
  after_edge="after networkpolicy_xfsc-orce-no-zone-b-edge.yaml" hosts_fail="early globalnetworkpolicy_ztd-egress.runner-hosts.yaml"
  cat >"$work/foreign.yaml" <<'POLICY'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: xfsc-orce-no-zone-b-edge, namespace: xfsc-orce-dev}
spec: {podSelector: {matchLabels: {app: none}}, policyTypes: [Egress], egress: [{}]}
POLICY
  echo "foreign networkpolicy_xfsc-orce-no-zone-b-edge.yaml" >"$work/fail"
  stops "somebody else created the policy just before" "whether $np_is $unsure It is there now, without this run's id, $arrive $none" apply edge
  expect "whose the policy is" "somebody else" "$(whose edge)"
  k -n xfsc-orce-dev delete networkpolicy xfsc-orce-no-zone-b-edge >/dev/null
  echo "early networkpolicy_xfsc-orce-no-zone-b-edge.yaml" >"$work/fail"
  stops "the cluster refuses the write" "the cluster refused $np_is: that write stored nothing" apply edge
  expect "whose the policy is" nobody "$(whose edge)"
  echo "late networkpolicy_xfsc-orce-no-zone-b-edge.yaml" >"$work/fail"
  stops "the answer to the write is lost" "whether $np_is $unsure It is there now, with this run's id, $arrive $none" apply edge
  expect "whose the policy is" ours "$(whose edge)"
  rm "${work:?}/fail"
  quietly "once it is known whose it is" withdraw edge
  echo "$after_edge" >"$work/fail"
  stops "a failure after the answer, which gave the UID" "$np_is removed again" apply edge
  expect "whose the policy is" nobody "$(whose edge)"
  echo "swap xfsc-orce-no-zone-b-edge" >"$work/meanwhile"
  stops "somebody else's takes its place just before its removal" "$np_is $not_ours. Nothing more was deleted: $by_hand $none" apply edge
  expect "whose the policy is" "somebody else" "$(whose edge)"
  k -n xfsc-orce-dev delete networkpolicy xfsc-orce-no-zone-b-edge >/dev/null
  echo "twin xfsc-orce-no-zone-b-edge" >"$work/meanwhile"
  stops "another one with this run's id takes its place just before its removal" "$np_is $not_ours. Nothing more was deleted: $by_hand $none" apply edge
  expect "the other one is there" ours "$(whose edge)"
  k -n xfsc-orce-dev delete networkpolicy xfsc-orce-no-zone-b-edge >/dev/null
  echo "label xfsc-orce-no-zone-b-edge" >"$work/meanwhile"
  stops "a label is added just before its removal" "$np_is was changed just before its deletion, and stays. Nothing more was deleted: $by_hand $none" apply edge
  expect "whose the policy is" ours "$(whose edge)"
  k -n xfsc-orce-dev delete networkpolicy xfsc-orce-no-zone-b-edge >/dev/null
  rm "${work:?}/meanwhile"
  echo "twin networkpolicy_xfsc-orce-no-zone-b-edge.yaml" >"$work/fail"
  stops "another one with this run's id takes its place before it is read" "$np_is $not_ours. Nothing more was deleted: $by_hand $none" apply edge
  expect "the other one is there" ours "$(whose edge)"
  k -n xfsc-orce-dev delete networkpolicy xfsc-orce-no-zone-b-edge >/dev/null
  echo "edit networkpolicy_xfsc-orce-no-zone-b-edge.yaml" >"$work/fail"
  stops "somebody else changes it after its creation" "$np_is was changed (generation 2) after this run created it" apply edge
  expect "whose the policy is" "somebody else" "$(whose edge)"
  k -n xfsc-orce-dev delete networkpolicy xfsc-orce-no-zone-b-edge >/dev/null
  echo "behind15 networkpolicy_xfsc-orce-no-zone-b-edge.yaml" >"$work/fail"
  stops "the write has not arrived when it ends" "whether $np_is $unsure It is not there now, $arrive $none" apply edge
  expect "whose the policy is then" nobody "$(whose edge)"
  rm "${work:?}/fail"; sleep 20
  expect "and when the write has arrived (limit)" ours "$(whose edge)"
  passes "it shows what arrived" check edge
  quietly "what arrived" withdraw edge
  cat >"$work/foreign.yaml" <<'POLICY'
apiVersion: projectcalico.org/v3
kind: GlobalNetworkPolicy
metadata: {name: ztd-egress.runner}
spec: {tier: ztd-egress, order: 7, selector: "app == 'none'", types: [Egress], egress: [{action: Pass}]}
POLICY
  echo "behind15 globalnetworkpolicy_ztd-egress.runner.yaml" >"$work/fail"
  HOSTS=yes stops "the write has not arrived when it ends" "whether $gnp_is $unsure It is not there now, $arrive $also tier/ztd-egress: $same" apply runner
  expect "what is left" ztd-egress "$(parts)"
  rm "${work:?}/fail"; sleep 20
  expect "and when the write has arrived, its tier is there" ztd-egress,ztd-egress.runner "$(parts)"
  HOSTS=yes quietly "from there" apply runner
  quietly "after that" withdraw runner
  echo "foreign globalnetworkpolicy_ztd-egress.runner.yaml" >"$work/fail"
  HOSTS=yes stops "somebody else created the policy just before" "whether $gnp_is $unsure It is there now, without this run's id, $arrive $also tier/ztd-egress: $same" apply runner
  expect "whose the policy is" "somebody else" "$(whose runner)"
  expect "what is left" ztd-egress,ztd-egress.runner "$(parts)"
  rm "${work:?}/fail"
  quietly "once it is known whose they are" withdraw runner
  # The runner's policy is written and the next one refused, so it is to be removed.
  echo "$hosts_fail" >"$work/fail"; echo "swap ztd-egress.runner" >"$work/meanwhile"
  HOSTS=yes stops "somebody else's takes its place just before its removal" "$gnp_is $not_ours. Nothing more was deleted: $by_hand $also tier/ztd-egress: $same" apply runner
  expect "whose the policy is" "somebody else" "$(whose runner)"
  expect "what is left" ztd-egress,ztd-egress.runner "$(parts)"
  quietly "once it is known whose they are" withdraw runner
  echo "twin ztd-egress.runner" >"$work/meanwhile"
  HOSTS=yes stops "another one with this run's id takes its place just before its removal" "$gnp_is $not_ours. Nothing more was deleted: $by_hand $also tier/ztd-egress: $same" apply runner
  expect "what is left" ztd-egress,ztd-egress.runner "$(parts)"
  quietly "once it is known whose they are" withdraw runner
  echo "label ztd-egress.runner" >"$work/meanwhile"
  HOSTS=yes stops "a label is added just before its removal" "$gnp_is was changed just before its deletion, and stays. Nothing more was deleted: $by_hand $also tier/ztd-egress: $same" apply runner
  expect "what is left" ztd-egress,ztd-egress.runner "$(parts)"
  rm "${work:?}/meanwhile"
  quietly "once it is known whose they are" withdraw runner
  echo "twin globalnetworkpolicy_ztd-egress.runner.yaml" >"$work/fail"
  HOSTS=yes stops "another one with this run's id takes its place before it is read" "$gnp_is $not_ours. Nothing more was deleted: $by_hand $also tier/ztd-egress: $same" apply runner
  expect "what is left" ztd-egress,ztd-egress.runner "$(parts)"
  quietly "once it is known whose they are" withdraw runner
  echo "edit globalnetworkpolicy_ztd-egress.runner.yaml" >"$work/fail"
  HOSTS=yes stops "somebody else changes it after its creation" "$gnp_is was changed (generation 2) after this run created it" apply runner
  expect "whose the policy is" "somebody else" "$(whose runner)"
  quietly "once it is known whose they are" withdraw runner
  for signal in INT TERM; do   # INT is ignored by a kubectl whose parent ignores it; a TERM ends it
    echo "$hosts_fail" >"$work/fail"; echo "$signal ztd-egress.runner" >"$work/meanwhile"; rm -f "${work:?}/answer"
    HOSTS=yes RUN=alone stops "$signal to its whole process group while it undoes" "$gnp_is removed again" apply runner
    expect "the kubectl that was deleting then ended with" "$([ "$signal" = INT ] && echo 0 || echo 143)" "$(cat "$work/answer" 2>/dev/null)"
    expect "what is left" ztd-egress "$(parts)"
    quietly "from there" withdraw runner
  done
  rm "${work:?}/fail"
  # The tier is another one when apply comes to speak of it, or is gone.
  for then in twin gone; do
    echo "$hosts_fail" >"$work/fail"; echo "tier-$then ztd-egress.runner" >"$work/meanwhile"
    if [ "$then" = twin ]; then says="tier/ztd-egress $not_ours. Nothing more was deleted: $by_hand $none" rest=ztd-egress
    else says="tier/ztd-egress is not there any more, and this run did not remove it: $by_hand $none" rest=""; fi
    HOSTS=yes stops "the tier changes while it undoes ($then)" "$says" apply runner
    expect "what is left" "$rest" "$(parts)"
    if grep -q "apply again" "$work/policy.txt"; then bad "apply recommends to go on from a tier that is not its own"; show; fi
    rm "${work:?}/fail" "${work:?}/meanwhile"
    quietly "from there" withdraw runner
  done
  # The caller's kubectl preferences, which would make every creation a dry run and every deletion by path fail.
  cat >"$work/kuberc" <<'KUBERC'
apiVersion: kubectl.config.k8s.io/v1beta1
kind: Preference
defaults:
  - {command: create, options: [{name: dry-run, default: server}]}
  - {command: delete, options: [{name: interactive, default: "true"}]}
KUBERC
  echo "$hosts_fail" >"$work/fail"
  KUBERC="$work/kuberc" HOSTS=yes stops "with preferences of the caller's, a refused write" "note  $kept" apply runner
  expect "what is left" ztd-egress "$(parts)"
  rm "${work:?}/fail"
  KUBERC="$work/kuberc" HOSTS=yes quietly "with preferences of the caller's" apply runner
  expect "what is there" ztd-egress,ztd-egress.runner,ztd-egress.runner-hosts "$(parts)"
  quietly "after that" withdraw runner
  # Somebody else's policy that enters the tier, before the undoing or while it deletes, keeps its tier.
  sed 's/ztd-egress.runner/ztd-egress.guest/' "$work/foreign.yaml" >"$work/guest.yaml" && mv "$work/guest.yaml" "$work/foreign.yaml"
  for when in "before it undoes" "while it undoes"; do
    if [ "$when" = "before it undoes" ]; then echo "guest globalnetworkpolicy_ztd-egress.runner.yaml" >"$work/fail"
    else echo "$hosts_fail" >"$work/fail"; echo "guest ztd-egress.runner" >"$work/meanwhile"; fi
    HOSTS=yes stops "somebody else's policy enters the tier $when" "tier/ztd-egress stays, and holds policies that are not of this run, which need it: GlobalNetworkPolicy/ztd-egress.guest: $by_hand $none" apply runner
    expect "what is left" ztd-egress,ztd-egress.guest "$(parts)"
    rm -f "${work:?}/fail" "${work:?}/meanwhile"
    stops "somebody else's policy is in the tier" "the tier holds policies that are not of this part, and stays: GlobalNetworkPolicy/ztd-egress.guest" withdraw runner
    calicoctl delete globalnetworkpolicy ztd-egress.guest >/dev/null
    quietly "once that is gone" withdraw runner
  done
  sed 's/^kind: Global/kind: StagedGlobal/' "$work/foreign.yaml" >"$work/guest.yaml" && mv "$work/guest.yaml" "$work/foreign.yaml"
  echo "guest globalnetworkpolicy_ztd-egress.runner.yaml" >"$work/fail"
  HOSTS=yes stops "somebody else's staged policy enters the tier" "tier/ztd-egress stays, and holds policies that are not of this run, which need it: StagedGlobalNetworkPolicy/ztd-egress.guest: $by_hand $none" apply runner
  rm "${work:?}/fail"
  stops "the staged policy is still there" "the tier holds policies that are not of this part, and stays: StagedGlobalNetworkPolicy/ztd-egress.guest" withdraw runner
  calicoctl delete stagedglobalnetworkpolicy ztd-egress.guest >/dev/null
  quietly "once that is gone" withdraw runner
  # Read by nobody after its first write: the part is written and checked as with a reader, and the rest is on stderr.
  HOSTS=yes policy apply runner 2>"$work/policy.txt" | sed '/^ok    tier.ztd-egress written$/q' >/dev/null || true
  if grep -q '^ok    the whole part is installed' "$work/policy.txt"; then good "apply runner goes on when nobody reads its output any more"; else bad "apply runner did not go on when nobody read its output any more"; show; fi
  expect "what is there" ztd-egress,ztd-egress.runner,ztd-egress.runner-hosts "$(parts)"
  quietly "after that" withdraw runner
  HOSTS=yes policy render runner >"$work/runner.yaml"
  # Its three objects, one file each: tier.yaml, runner.yaml and hosts.yaml.
  awk -v dir="$work" 'BEGIN { split("tier runner hosts", names, " ") } $0 == "---" { n++; next } n < 3 { print > (dir "/" names[n + 1] ".part") }' "$work/runner.yaml"
  for name in tier runner hosts; do mv "$work/$name.part" "$work/$name.yaml"; done
  for left in "tier" "tier runner" "tier hosts"; do
    for then in apply withdraw; do
      for f in $left; do calicoctl apply -f "$work/$f.yaml" >/dev/null; done
      HOSTS=yes refuses "only $left there" "the part is installed whole or not at all" "not there" check runner
      HOSTS=yes quietly "with only $left there" "$then" runner
      [ "$then" = withdraw ] || HOSTS=yes quietly "whole again" check-installed runner
      HOSTS=yes quietly "from there" withdraw runner
      expect "what is left" "" "$(parts)"
    done
  done
  # The tier gone from under its policies, by a hand or a provider: Calico then reads them after all others, so
  # they refuse only what no other policy has allowed before. Nothing else is cut.
  HOSTS=yes quietly "the whole part" apply runner
  ids="$(k get tiers.crd.projectcalico.org,globalnetworkpolicies.crd.projectcalico.org -o json |
    jq -r '.items[] | select(.metadata.name | startswith("ztd-egress")) | .metadata.annotations["ztd.facis.io/apply-run"] // "none"')"
  if [ "$(grep -cE '^[0-9a-f]{32}$' <<<"$ids")" = 3 ] && [ "$(sort -u <<<"$ids" | grep -c .)" = 1 ]; then good "the three objects carry the one id of their run"
  else bad "the three objects do not carry the one id of their run"; fi
  # apply writes Calico's stored form itself: calicoctl, given what render prints, writes the same. It adds empty rule
  # sides, and keeps a second copy of the metadata in an annotation.
  stored() {
    k get tiers.crd.projectcalico.org,globalnetworkpolicies.crd.projectcalico.org -o json | jq -S 'def bare: if type == "object" then map_values(bare) | with_entries(select(.value != {})) elif type == "array" then map(bare) else . end;
      .items[] | select(.metadata.name | startswith("ztd-egress")) | {apiVersion, kind, name: .metadata.name, labels: .metadata.labels, spec: (.spec | bare)}'
  }
  as_read() { # what calicoctl makes of them; the generation is the stored object's own, and the rest is of each creation
    local name
    for name in "tier ztd-egress" "globalnetworkpolicy ztd-egress.runner" "globalnetworkpolicy ztd-egress.runner-hosts"; do
      calicoctl get "${name% *}" "${name#* }" -o json | jq -S 'if type == "array" then .[] else . end
        | del(.metadata["uid", "resourceVersion", "creationTimestamp", "generation", "managedFields", "annotations"])'
    done
  }
  by_apply="$(stored)" read_by_apply="$(as_read)"
  HOSTS=yes quietly "what apply wrote" withdraw runner
  for name in tier runner hosts; do calicoctl create -f "$work/$name.yaml" >/dev/null; done
  if [ "$(jq -s length <<<"$by_apply")" = 3 ] && [ "$(stored)" = "$by_apply" ]; then good "calicoctl stores the same objects from what render prints"; else bad "calicoctl stores other objects from what render prints"; fi
  if [ "$(jq -s length <<<"$read_by_apply")" = 3 ] && [ "$(as_read)" = "$read_by_apply" ]; then good "calicoctl reads the same in both"; else bad "calicoctl does not read the same in both"; fi
  HOSTS=yes quietly "as calicoctl writes it" check-installed runner
  k delete tiers.crd.projectcalico.org ztd-egress >/dev/null; settle
  expect "the policies without their tier: other workload -> other external" open "$(connect apps other "http://$other:443/")"
  settle
  expect "the policies without their tier: other workload, which no policy selects -> runner" refused "$(connect apps other "https://$runner/")"
  expect "the policies without their tier: host-network pod -> runner is open again" open "$(connect apps host-network "https://$runner/")"
  k apply -f - >/dev/null <<'POLICY'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-all-egress, namespace: apps}
spec: {podSelector: {}, policyTypes: [Egress], egress: [{}]}
POLICY
  settle
  expect "the policies without their tier: other workload, with a policy that allows it everything -> runner is open again" open "$(connect apps other "https://$runner/")"
  k -n apps delete networkpolicy allow-all-egress >/dev/null
  HOSTS=yes refuses "the tier is gone" "the whole part is installed" "ztd-egress: not there" check-installed runner
  quietly "with the tier gone" withdraw runner
  HOSTS=yes quietly "the whole part" apply runner
  k delete tiers.crd.projectcalico.org ztd-egress >/dev/null
  HOSTS=yes refuses "the tier is gone" "the part is installed whole or not at all" "ztd-egress: not there" check runner
  HOSTS=yes quietly "with the tier gone" apply runner
  settle
  expect "the tier written again: other workload -> runner" refused "$(connect apps other "https://$runner/")"
  all=ztd-egress,ztd-egress.runner,ztd-egress.runner-hosts
  for object in "globalnetworkpolicy ztd-egress.runner-hosts" "globalnetworkpolicy ztd-egress.runner " "tier ztd-egress"; do
    for when in early late; do
      case "$when $object" in
        "early globalnetworkpolicy ztd-egress.runner-hosts") rest="$all" ;;
        "late globalnetworkpolicy ztd-egress.runner-hosts"|"early globalnetworkpolicy ztd-egress.runner ") rest=ztd-egress,ztd-egress.runner ;;
        "late globalnetworkpolicy ztd-egress.runner "|"early tier ztd-egress") rest=ztd-egress ;;
        *) rest="" ;;
      esac
      HOSTS=yes quietly "the whole part" apply runner
      echo "$when delete $object" >"$work/fail"
      if policy withdraw runner >"$work/policy.txt" 2>&1 || ! grep -q "FAIL .*was not removed" "$work/policy.txt"; then bad "withdraw did not stop at ${object% } ($when)"; show
      else expect "withdraw fails at ${object% } ($when): what is left" "$rest" "$(parts)"; fi
      rm "${work:?}/fail"
      quietly "from there" withdraw runner
      expect "what is left" "" "$(parts)"
    done
  done
  watched "another workload's other egress, all the while" other apps other none
  watched "ORCE -> runner, all the while" orce xfsc-orce-dev orce none
  watched "a namespace with a default deny -> other external, all the while" closed closed isolated all

  echo "== the other ORCE as the one that calls the runner, and zone B's entry closed to the first one"
  quietly "for the first ORCE" apply edge
  IN=ztd-orce refuses "asked in the other ORCE's namespace" "there was nothing to remove here, but the policy is there in another namespace" "xfsc-orce-dev" withdraw edge
  IN=ztd-orce LABEL=app.kubernetes.io/name=orce quietly "for the other ORCE as well" apply edge
  IN=ztd-orce quietly "for that one alone" withdraw edge
  IN=xfsc-orce-dev quietly "the first one's is still there" check-installed edge
  IN=ztd-orce LABEL=app.kubernetes.io/name=orce NODES="" NODE_PORT="" quietly "for the other ORCE, without the nodes of zone A" apply runner
  settle
  expect "without the nodes of zone A given: other workload -> runner's NodePort there (limit)" open "$(connect apps other "http://$znode:$node_port/")"
  expect "the other ORCE -> runner" open "$(connect ztd-orce orce "https://$runner/")"
  APPROVED=ztd-orce reset_refused "the first ORCE" xfsc-orce-dev orce ztd-egress.runner
  expect "the first ORCE -> zone B's entry" refused "$(connect xfsc-orce-dev orce "http://$edge:443/")"
  quietly "beside a runner part made for the other ORCE" check-installed edge
  quietly "at the end" withdraw runner
  quietly "at the end" withdraw edge
  expect "objects of ours left in the cluster" ",0" "$(parts),$(k get networkpolicies -A -o name | grep -c zone-b-edge || true)"
} >&"$log" 2>&1
exec {log}>&-
wait "$logger"

{
  printf '| Connection |'; printf ' %s |' "${states[@]}"; echo
  echo "|---|---|---|---|---|---|"
  for row in "${matrix[@]}"; do
    name="${row%|*}"; printf '| %s |' "$name"
    for s in "${states[@]}"; do printf ' %s |' "${got["$name|$s"]}"; done
    echo
  done
} >"$out/matrix.md"
{
  echo "date: $(date -u +%FT%TZ)"
  echo "commit: $(git rev-parse HEAD)$([ -z "$(git status --porcelain)" ] || echo ' with uncommitted changes')"
  echo "kubernetes: $(k version -o json 2>/dev/null | jq -r .serverVersion.gitVersion), 2 nodes"
  echo "calico: $(k -n kube-system get daemonset calico-node -o jsonpath='{.spec.template.spec.containers[0].image}')"
  echo "ip pool: $(k get ippools.crd.projectcalico.org -o jsonpath='{.items[0].spec.ipipMode} ipip, natOutgoing {.items[0].spec.natOutgoing}'), WireGuard on $wireguard nodes"
  echo "tiers: $(k get tiers.crd.projectcalico.org -o jsonpath='{range .items[*]}{.metadata.name}={.spec.order} {end}')"
  echo "traefik: $(k -n ztd-edge get deployment traefik -o jsonpath='{.spec.template.spec.containers[0].image}')"
  echo "duration: $((SECONDS - started)) s"
  echo "verdict: $([ "$fail" = 0 ] && echo pass || echo fail)"
} | tee "$out/environment.txt"
exit "$fail"
