#!/usr/bin/env bash
# The egress policies around ORCE (deployment/orce-runner-egress), in two independent parts:
#
#   runner  a Calico tier that refuses the scenario-hook runner to everything but ORCE
#   edge    a Kubernetes NetworkPolicy that closes zone B's public entry to ORCE
#
#   policy.sh render <part>           prints the part with the values below filled in
#   policy.sh check <part>            reads the cluster and says whether the part can be applied there
#   policy.sh apply <part>            the same check, the writes, then check-installed, all with one copy of
#                                     the kubeconfig and one rendering; a failed write undoes what this run
#                                     wrote. Completes a part that was left half applied
#   policy.sh check-installed <part>  the same check, and the whole part must be there as rendered
#   policy.sh withdraw <part>         removes it from any state, whole or partial, and reads that it is gone
#
# Only apply and withdraw write. Exit 1 when a line says FAIL or a write failed.
#
# The checks refuse what they do not know: another tier, another policy Calico enforces on egress, another
# egress policy for ORCE's pods (edge). One provider policy is known, cluster-node-firewall, and only when
# its whole spec is the one expected and no workload carries the label it selects (docs of the part).
#
# Values, all from the environment:
#   KUBE_CONTEXT       the kubectl context; required, no default (not for render)
#   RUNNER_CIDR        runner: the runner's public IPv4 address as a /32; never commit it
#   RUNNER_NODE_CIDRS  runner, optional: the addresses of zone A's nodes, /32 each, space-separated, where
#   RUNNER_NODE_PORT   the Service's NodePort answers as well, and that port
#   HOST_ENDPOINTS     runner: yes also refuses the nodes and their host-network pods, through the
#                      provider's host endpoints; no leaves them (the check names them). Required
#   ZONE_B_EDGE_CIDR   edge: the address of zone B's public entry as a /32; never commit it
#   CALICOCTL          runner, apply and withdraw: the calicoctl to use, at the cluster's Calico version
#   REHEARSAL          1 accepts addresses that are not public. On a cluster it is refused unless every node is
#                      one of the kind cluster of scripts/verify-orce-runner-egress
# withdraw needs only KUBE_CONTEXT.
#
# ORCE is the one that calls the runner: the Deployment xfsc-orce in xfsc-orce-dev. It is fixed here, so a value
# left in the environment cannot make a policy for the cluster's other ORCE. Only on that kind cluster, with
# REHEARSAL=1, may ORCE_NAMESPACE and ORCE_LABEL (key=value) name another; render never takes one.
# Needs python3, and kubectl for everything but render.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
die() { echo "policy.sh: $*" >&2; exit 2; }
usage="usage: policy.sh render|check|check-installed|apply|withdraw runner|edge"

mode="${1:-}" part="${2:-}"
case "$mode" in render|check|check-installed|apply|withdraw) ;; *) die "$usage" ;; esac
case "$part" in runner|edge) ;; *) die "$usage" ;; esac

orce_namespace=xfsc-orce-dev orce_label=app=xfsc-orce
ORCE_NAMESPACE="${ORCE_NAMESPACE:-$orce_namespace}" ORCE_LABEL="${ORCE_LABEL:-$orce_label}"
# REHEARSAL=1 is only a claim here: in_rehearsal asks the cluster, before anything else is read or written.
if { [ "${REHEARSAL:-}" != 1 ] || [ "$mode" = render ]; } && [ "$ORCE_NAMESPACE $ORCE_LABEL" != "$orce_namespace $orce_label" ]; then
  die "ORCE is $orce_label in $orce_namespace: unset ORCE_NAMESPACE and ORCE_LABEL"
fi
if [ "$mode" != withdraw ]; then
  if [ "$part" = runner ]; then
    : "${RUNNER_CIDR:?the address of the runner as a /32}"
    case "${HOST_ENDPOINTS:-}" in yes|no) ;; *) die "HOST_ENDPOINTS must be yes or no: whether the nodes are refused too" ;; esac
  else
    : "${ZONE_B_EDGE_CIDR:?the address of the zone B entry as a /32}"
  fi
fi
export PART="$part" ORCE_NAMESPACE ORCE_LABEL RUNNER_CIDR="${RUNNER_CIDR:-}" \
  RUNNER_NODE_CIDRS="${RUNNER_NODE_CIDRS:-}" RUNNER_NODE_PORT="${RUNNER_NODE_PORT:-}" HOST_ENDPOINTS="${HOST_ENDPOINTS:-}" \
  ZONE_B_EDGE_CIDR="${ZONE_B_EDGE_CIDR:-}" REHEARSAL="${REHEARSAL:-}"

render() {
  python3 -I - "$root/deployment/orce-runner-egress" <<'PY'
import ipaddress, os, re, sys

env = os.environ
def stop(why):
    sys.exit("policy.sh: " + why)

def address(name, text):
    try:
        net = ipaddress.IPv4Network(text)
    except ValueError:
        stop(f"{name} is not an IPv4 network")
    if net.prefixlen != 32 or str(net) != text:
        stop(f"{name} must be one address, written as a /32")
    if not net.network_address.is_global and env["REHEARSAL"] != "1":
        stop(f"{name} is not a public address")
    return text

key, sep, value = env["ORCE_LABEL"].partition("=")
word = r"[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?"
if not sep or not re.fullmatch(rf"([a-z0-9]([-a-z0-9.]*[a-z0-9])?/)?{word}", key) or not re.fullmatch(word, value):
    stop("ORCE_LABEL is not key=value")
if not re.fullmatch(r"[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?", env["ORCE_NAMESPACE"]):
    stop("ORCE_NAMESPACE is not a namespace name")
marks = {"@ORCE_NAMESPACE@": env["ORCE_NAMESPACE"], "@ORCE_LABEL_KEY@": key, "@ORCE_LABEL_VALUE@": value}
# ORCE must reach the runner: where both addresses are given, the same one is a mix-up.
runner, edge = env["RUNNER_CIDR"].strip(), env["ZONE_B_EDGE_CIDR"].strip()
if runner and runner.split("/")[0] == edge.split("/")[0]:
    stop("RUNNER_CIDR and ZONE_B_EDGE_CIDR are the same address")

if env["PART"] == "edge":
    marks["@ZONE_B_EDGE_CIDR@"] = address("ZONE_B_EDGE_CIDR", env["ZONE_B_EDGE_CIDR"])
    text = open(f"{sys.argv[1]}/zone-b-edge.yaml").read()
else:
    marks["@RUNNER_CIDR@"] = address("RUNNER_CIDR", env["RUNNER_CIDR"])
    nodes, port = [address("RUNNER_NODE_CIDRS", n) for n in env["RUNNER_NODE_CIDRS"].split()], env["RUNNER_NODE_PORT"]
    if bool(nodes) != bool(port):
        stop("RUNNER_NODE_CIDRS and RUNNER_NODE_PORT go together")
    rule = ""
    if nodes:
        if not re.fullmatch(r"[1-9][0-9]{0,4}", port) or int(port) > 65535:
            stop("RUNNER_NODE_PORT is not a port")
        rule = ("    - action: Deny\n      protocol: TCP\n      destination:\n        nets: ["
                + ", ".join(f'"{n}"' for n in nodes) + f"]\n        ports: [{port}]\n")
    text = open(f"{sys.argv[1]}/policy.yaml").read().replace("    # @NODE_RULE@\n", rule)
    if env["HOST_ENDPOINTS"] != "yes":
        text = text[:text.rindex("\n---\n") + 1]
for mark, filled in marks.items():
    text = text.replace(mark, filled)
# The file's own comments describe the template, not the result.
print("\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#")))
PY
}

if [ "$mode" = render ]; then render; exit; fi

: "${KUBE_CONTEXT:?the kubectl context}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# One copy of the one context, for every read and write of this run: nothing that changes the caller's
# kubeconfig meanwhile moves a write to another cluster than the one that was checked.
(umask 077; kubectl config view --raw --flatten --minify --context "$KUBE_CONTEXT" >"$work/kubeconfig")
k() { kubectl --kubeconfig "$work/kubeconfig" --context "$KUBE_CONTEXT" "$@"; }
in_rehearsal() { # whether every node is one of the rehearsal's kind cluster
  local ids
  ids="$(k get nodes -o jsonpath='{range .items[*]}{.spec.providerID}{"\n"}{end}')" || return 1
  [ -n "$ids" ] && ! grep -qvE '^kind://[a-z]+/ztd-runner-egress/' <<<"$ids"
}
if [ "${REHEARSAL:-}" = 1 ]; then in_rehearsal || die "REHEARSAL=1 is for the rehearsal's own kind cluster, and $KUBE_CONTEXT is not it: unset REHEARSAL"; fi
# calicoctl prefers /etc/calico/calicoctl.cfg and CALICO_* variables to a kubeconfig: it gets a
# configuration of its own and no environment.
printf 'apiVersion: projectcalico.org/v3\nkind: CalicoAPIConfig\nmetadata:\nspec: {datastoreType: kubernetes, kubeconfig: "%s"}\n' "$work/kubeconfig" >"$work/calicoctl.cfg"
calico() { env -i PATH="$PATH" HOME="${HOME:-/}" "${CALICOCTL:-calicoctl}" "$@" --config="$work/calicoctl.cfg"; }

need_calicoctl() {
  local cluster client
  command -v "${CALICOCTL:-calicoctl}" >/dev/null || die "calicoctl not found (CALICOCTL)"
  cluster="$(k get clusterinformations.crd.projectcalico.org default -o jsonpath='{.spec.calicoVersion}')"
  client="$(env -i PATH="$PATH" "${CALICOCTL:-calicoctl}" version --client | sed -n 's/^Client Version: *//p')"
  [ -n "$cluster" ] && [ "$client" = "$cluster" ] || die "calicoctl is ${client:-unknown} and the cluster's Calico ${cluster:-unknown}: they must be the same version"
}
# The objects of a part, in the order they are written in; removed in the reverse one.
if [ "$part" = edge ]; then objects=(networkpolicy/xfsc-orce-no-zone-b-edge)
else objects=(tier/ztd-egress globalnetworkpolicy/ztd-egress.runner globalnetworkpolicy/ztd-egress.runner-hosts); fi
there() { # there <kind/name>: prints it when it is in the cluster; fails when that cannot be read
  case "$1" in
    tier/*) k get tiers.crd.projectcalico.org "${1#*/}" --ignore-not-found -o name ;;
    globalnetworkpolicy/*) k get globalnetworkpolicies.crd.projectcalico.org "${1#*/}" --ignore-not-found -o name ;;
    networkpolicy/*) k -n "$ORCE_NAMESPACE" get networkpolicies.networking.k8s.io "${1#*/}" --ignore-not-found -o name ;;
  esac
}
elsewhere() { # elsewhere: the other namespaces that hold the edge part, made for another ORCE
  [ "$part" = edge ] || return 0
  k get networkpolicies.networking.k8s.io -A --field-selector metadata.name=xfsc-orce-no-zone-b-edge \
    -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' | { grep -vxF "$ORCE_NAMESPACE" || true; } | paste -sd' ' -
}
remove() { # remove <kind/name>
  if [ "$part" = edge ]; then k -n "$ORCE_NAMESPACE" delete networkpolicies.networking.k8s.io "${1#*/}" >/dev/null
  else calico delete "${1%%/*}" "${1#*/}" >/dev/null; fi
}

withdraw() {
  local i object found others had=""
  for ((i = ${#objects[@]} - 1; i >= 0; i--)); do
    object="${objects[$i]}"
    found="$(there "$object")" || { echo "FAIL  $object could not be read: nothing more was removed; run withdraw again"; return 1; }
    [ -n "$found" ] || { echo "note  $object is not there"; continue; }
    if [ "$object" = tier/ztd-egress ]; then
      others="$(k get globalnetworkpolicies.crd.projectcalico.org,networkpolicies.crd.projectcalico.org -A -o jsonpath='{range .items[?(@.spec.tier=="ztd-egress")]}{.metadata.name} {end}')" ||
        { echo "FAIL  what else the tier holds could not be read, so it stays: run withdraw again"; return 1; }
      [ -z "$others" ] || { echo "FAIL  the tier holds policies that are not of this part, and stays: $others"; return 1; }
    fi
    had=1
    remove "$object" || { echo "FAIL  $object was not removed; what is left refuses the same or less. Run withdraw again"; return 1; }
    echo "ok    $object removed"
  done
  for object in "${objects[@]}"; do
    found="$(there "$object")" && [ -z "$found" ] || { echo "FAIL  $object is still there or could not be read"; return 1; }
  done
  found="$(elsewhere)" || { echo "FAIL  the other namespaces could not be read"; return 1; }
  if [ -n "$found" ]; then
    [ -n "$had" ] || { echo "FAIL  there was nothing to remove here, but the policy is there in another namespace, for another ORCE: $found"; return 1; }
    echo "note  the policy stays in another namespace, for another ORCE: $found"
  fi
  echo "ok    nothing of this part is left"
}

echo "note  context $KUBE_CONTEXT, ORCE is $ORCE_LABEL in $ORCE_NAMESPACE"
if [ "$mode" = withdraw ]; then
  [ "$part" = edge ] || need_calicoctl
  withdraw
  exit
fi

render >"$work/render.yaml"

fetch() { # fetch <name> <kubectl arguments...>: into $work/<name>.json
  k "${@:2}" -o json >"$work/$1.json" || { echo "FAIL  the cluster could not be read ($1)"; return 1; }
}
check() { # check <before|apply|installed>
  # A read that fails ends the check, said aloud: bash ignores errexit in a function whose result is tested.
  local kind crd account
  fetch namespaces get namespaces && fetch nodes get nodes && fetch pods get pods -A &&
    fetch workloads get deployments.apps,statefulsets.apps,daemonsets.apps,replicasets.apps,jobs.batch,cronjobs.batch,replicationcontrollers -A &&
    fetch networkpolicies get networkpolicies.networking.k8s.io -A &&
    fetch rbac get roles.rbac.authorization.k8s.io,rolebindings.rbac.authorization.k8s.io -n "$ORCE_NAMESPACE" &&
    fetch clusterrbac get clusterroles.rbac.authorization.k8s.io,clusterrolebindings.rbac.authorization.k8s.io &&
    # Calico's stored form, which kubectl reads without Calico's API server.
    fetch tiers get tiers.crd.projectcalico.org &&
    fetch global get globalnetworkpolicies.crd.projectcalico.org &&
    fetch calico get networkpolicies.crd.projectcalico.org -A &&
    fetch hostendpoints get hostendpoints.crd.projectcalico.org &&
    fetch felix get felixconfigurations.crd.projectcalico.org &&
    fetch calicoversion get clusterinformations.crd.projectcalico.org default || return 1
  # Calico enforces these two as well, where the cluster has the kind.
  for kind in adminnetworkpolicies baselineadminnetworkpolicies; do
    crd="$(k get crd "$kind.policy.networking.k8s.io" --ignore-not-found -o name)" ||
      { echo "FAIL  the cluster could not be read (whether it has $kind)"; return 1; }
    if [ -n "$crd" ]; then fetch "$kind" get "$kind.policy.networking.k8s.io" || return 1
    else echo '{"items": []}' >"$work/$kind.json"; fi
  done
  if [ "$part" = runner ]; then
    fetch agent -n kube-system get daemonset calico-node || return 1
    # Calico's agent has to be allowed to read tiers, or it would never enforce this one.
    account="$(k -n kube-system get daemonset calico-node -o jsonpath='{.spec.template.spec.serviceAccountName}')" ||
      { echo "FAIL  the cluster could not be read (kube-system/calico-node)"; return 1; }
    k auth can-i list tiers.crd.projectcalico.org --as="system:serviceaccount:kube-system:${account:-calico-node}" >"$work/cani.txt" 2>/dev/null || true
  fi
  PHASE="$1" python3 -I - "$work" <<'PY'
import json, os, re, sys

env = os.environ
part, phase = env["PART"], env["PHASE"]
def load(name):
    return json.load(open(f"{sys.argv[1]}/{name}.json"))
def items(name):
    return load(name)["items"]

orce_ns = env["ORCE_NAMESPACE"]
orce_key, _, orce_value = env["ORCE_LABEL"].partition("=")

failed = False
def plain(text):   # names come from the cluster: none may start a line of its own
    return "".join(c if c.isprintable() else "?" for c in str(text))
def line(ok, text, found=()):
    global failed
    failed |= not ok
    print(("ok    " if ok else "FAIL  ") + plain(text) + "".join(f"\n      {plain(f)}" for f in found if f))
def note(text):
    print("note  " + plain(text))
if env["REHEARSAL"] == "1":
    note("REHEARSAL=1: an address that is not public is accepted")

def bare(value):
    """Without the empty fields, which Calico stores and the rendering does not name."""
    if isinstance(value, dict):
        return {k: b for k, v in value.items() if (b := bare(v)) is not False and b not in (None, {}, [], "")}
    if isinstance(value, list):
        return [bare(v) for v in value]
    return value

# --- ORCE's pods -------------------------------------------------------------------------------------
orce, orce_host, host, labels, accounts = [], [], [], [], set()
for pod in items("pods"):
    meta, name = pod["metadata"], f"{pod['metadata']['namespace']}/{pod['metadata']['name']}"
    if pod.get("status", {}).get("phase") in ("Succeeded", "Failed"):
        continue
    is_orce = meta["namespace"] == orce_ns and (meta.get("labels") or {}).get(orce_key) == orce_value
    on_host = bool(pod["spec"].get("hostNetwork"))
    if on_host:
        host.append(name)
    if is_orce:
        (orce_host if on_host else orce).append(name)
        labels.append(meta["labels"])
        accounts.add(pod["spec"].get("serviceAccountName", "default"))
line(bool(orce), f"ORCE's pods, by namespace and label: {', '.join(orce) or 'none found'}")
line(not orce_host, "no pod of ORCE on the host network, where it is not told from the node", orce_host)

# --- What else Calico enforces ------------------------------------------------------------------------
TIER = "ztd-egress"
known_tiers = {"default": 1000000, "adminnetworkpolicy": 1000, "baselineadminnetworkpolicy": 10000000}
tiers = {t["metadata"]["name"]: t["spec"] for t in items("tiers")}
own_tier = {"order": 100, "defaultAction": "Pass"}
odd = [f"{n} order={s.get('order')}" for n, s in tiers.items()
       if (bare(s) != own_tier and part == "edge" if n == TIER
           else n not in known_tiers or s.get("order") not in (None, known_tiers[n]))]
line(not odd and "default" in tiers, "no tier but Calico's own" + (f" and {TIER}" if TIER in tiers else ""), sorted(odd))

ROLE = ("role", "hostendpoint")
carriers = [f"pod {p['metadata']['namespace']}/{p['metadata']['name']}" for p in items("pods")
            if (p["metadata"].get("labels") or {}).get(ROLE[0]) == ROLE[1]]
for w in items("workloads"):
    template = w["spec"].get("template") or ((w["spec"].get("jobTemplate") or {}).get("spec") or {}).get("template") or {}
    if ((template.get("metadata") or {}).get("labels") or {}).get(ROLE[0]) == ROLE[1]:
        carriers.append(f"{w['kind']} {w['metadata']['namespace']}/{w['metadata']['name']}")

def why_not_the_firewall(spec):
    """Why a policy named cluster-node-firewall is not the provider's one for the nodes alone; None when it is."""
    spec = bare(spec)
    extra = set(spec) - {"order", "tier", "selector", "types", "ingress", "egress"}
    if extra:
        return f"it has fields this check does not judge: {', '.join(sorted(extra))}"
    if spec.get("tier", "default") != "default":
        return f"it is in tier {spec['tier']}"
    if not re.fullmatch(r"""\s*role\s*==\s*(['"])hostendpoint\1\s*""", spec.get("selector", "")):
        return f"its selector is {spec.get('selector', 'every endpoint')}"
    if not spec.get("egress") or any(rule.get("action") != "Allow" for rule in spec["egress"]):
        return "its egress rules are not all Allow"
    if carriers:
        return "workloads carry the label it selects: " + ", ".join(sorted(carriers))
    return None

PARTS = {"ztd-egress.runner": r"projectcalico\.org/orchestrator == 'k8s' && !\(projectcalico\.org/namespace == '[^']*' && \S+ == '[^']*'\)",
         "ztd-egress.runner-hosts": r"role == 'hostendpoint'"}
def of_the_part(name, spec):
    """Whether a policy with a name of the runner part only refuses and passes on, whatever its addresses."""
    spec = bare(spec)
    return (set(spec) == {"tier", "order", "selector", "types", "egress"} and spec["types"] == ["Egress"]
            and re.fullmatch(PARTS[name], spec["selector"]) is not None
            and spec["egress"][-1] == {"action": "Pass"} and all(r.get("action") == "Deny" for r in spec["egress"][:-1]))
ours, others, firewall = {}, [], None
for p in items("global") + items("calico"):
    meta, spec = p["metadata"], p["spec"]
    name, is_global = meta["name"], "namespace" not in meta
    if is_global and name in PARTS and spec.get("tier") == TIER:
        ours[name] = spec
        if part == "edge" and not of_the_part(name, spec):
            others.append(f"(global)/{name}: not of the form the runner part gives it")
        continue
    if "Egress" not in (spec.get("types") or (["Egress"] if spec.get("egress") else [])) and spec.get("tier") != TIER:
        continue
    reason = None
    if is_global and name.removeprefix("default.") == "cluster-node-firewall":
        reason = why_not_the_firewall(spec)
        if reason is None:
            firewall = bare(spec)
            continue
    others.append(f"{meta.get('namespace', '(global)')}/{name.removeprefix('default.')} order={spec.get('order')} tier={spec.get('tier', 'default')}"
                  + (f": {reason}" if reason else ""))
for kind in ("adminnetworkpolicies", "baselineadminnetworkpolicies"):
    others += [f"{kind}/{p['metadata']['name']}" for p in items(kind) if p["spec"].get("egress")]
line(not others, "no other policy that Calico enforces on egress", sorted(others))
if firewall is not None:
    def without_addresses(value):
        if isinstance(value, dict):
            return {k: f"<{len(v)} addresses>" if k in ("nets", "notNets") else without_addresses(v) for k, v in value.items()}
        return value
    rules = "; ".join(json.dumps(without_addresses(r), sort_keys=True) for r in firewall["egress"])
    note(f"cluster-node-firewall accepted: it selects host endpoints only, no pod or pod template carries {'='.join(ROLE)}; "
         f"order={firewall.get('order')}, egress: {rules}")

# --- The part itself ------------------------------------------------------------------------------------
wanted, found = {}, {}
if part == "runner":
    deny = [{"action": "Deny", "destination": {"nets": [env["RUNNER_CIDR"]]}}]
    if env["RUNNER_NODE_CIDRS"].split():
        deny.append({"action": "Deny", "protocol": "TCP",
                     "destination": {"nets": env["RUNNER_NODE_CIDRS"].split(), "ports": [int(env["RUNNER_NODE_PORT"])]}})
    def policy(selector):
        return {"tier": TIER, "order": 100, "selector": selector, "types": ["Egress"], "egress": deny + [{"action": "Pass"}]}
    wanted = {TIER: own_tier,
              "ztd-egress.runner": policy(f"projectcalico.org/orchestrator == 'k8s' && !(projectcalico.org/namespace == '{orce_ns}' && {orce_key} == '{orce_value}')")}
    if env["HOST_ENDPOINTS"] == "yes":
        wanted["ztd-egress.runner-hosts"] = policy("role == 'hostendpoint'")
    found = dict(ours)
    if TIER in tiers:
        found[TIER] = tiers[TIER]

    version = load("calicoversion")["spec"].get("calicoVersion")
    cani = open(f"{sys.argv[1]}/cani.txt").read().split()
    line(cani[-1:] == ["yes"], f"Calico {version}: its agent may read tiers")

    endpoints = items("hostendpoints")
    def labels_of(e):   # calicoctl keeps an object's labels in this annotation, kubectl in its own place
        kept = json.loads((e["metadata"].get("annotations") or {}).get("projectcalico.org/metadata") or "{}")
        return (kept.get("labels") or {}) | (e["metadata"].get("labels") or {})
    covered = {e["spec"].get("node") for e in endpoints if labels_of(e).get(ROLE[0]) == ROLE[1]}
    nodes = {n["metadata"]["name"] for n in items("nodes")}
    if env["HOST_ENDPOINTS"] == "yes":
        bare_ones = sorted(f"{e['spec'].get('node')}: {e['metadata']['name']} is without the label" for e in endpoints
                           if labels_of(e).get(ROLE[0]) != ROLE[1])
        line(not bare_ones, "no host endpoint outside that policy", bare_ones)
        # Traffic to a failsafe port leaves a node before any policy is read.
        # Calico's own are the control plane's; any other could be the runner's.
        usual = {53, 67, 179, 2379, 2380, 5473, 6443, 6666, 6667}
        safe = sorted({str(p.get("port")) for f in items("felix") for p in f["spec"].get("failsafeOutboundHostPorts") or [] if p.get("port") not in usual}
                      | {v["name"] for c in load("agent")["spec"]["template"]["spec"]["containers"] for v in c.get("env") or []
                         if v["name"].upper() == "FELIX_FAILSAFEOUTBOUNDHOSTPORTS"})
        line(not safe, "no failsafe port beyond Calico's own, by which the nodes could pass", safe)
        note("the interfaces it holds on: " + ", ".join(sorted(f"{e['spec'].get('node')} {e['spec'].get('interfaceName', 'by address')}" for e in endpoints))
             + "; the way to the runner must be one of them")
        line(firewall is not None and nodes <= covered, "every node is a host endpoint that cluster-node-firewall governs",
             sorted(nodes - covered) + (["cluster-node-firewall is not there, or not accepted"] if firewall is None else []))
    else:
        note(f"HOST_ENDPOINTS=no: the nodes and their {len(host)} host-network pods still reach the runner: {', '.join(sorted(host)) or 'none'}")
    if not env["RUNNER_NODE_CIDRS"].split():
        note("no node of zone A given: the runner's NodePort there is not refused")
    closed = {}
    for p in items("networkpolicies"):
        if "Egress" in (p["spec"].get("policyTypes") or []):
            closed.setdefault(p["metadata"]["namespace"], []).append(p["metadata"]["name"])
    note(f"{len(closed)} of {len(items('namespaces'))} namespaces hold egress NetworkPolicies, which keep deciding there: "
         + (", ".join(sorted(closed)) or "none"))
else:
    wanted = {"xfsc-orce-no-zone-b-edge": {
        "podSelector": {"matchLabels": {orce_key: orce_value}}, "policyTypes": ["Egress"],
        "egress": [{"to": [{"ipBlock": {"cidr": "0.0.0.0/0", "except": [env["ZONE_B_EDGE_CIDR"]]}}]}]}}

    def selects(selector, labels):
        if any(labels.get(k) != v for k, v in (selector.get("matchLabels") or {}).items()):
            return False
        for e in selector.get("matchExpressions") or []:
            has, value, values = e["key"] in labels, labels.get(e["key"]), e.get("values") or []
            if not {"In": has and value in values, "NotIn": value not in values,
                    "Exists": has, "DoesNotExist": not has}[e["operator"]]:
                return False
        return True

    # Whether a pod that carries ORCE's label, whatever others its next version brings, could be selected:
    # only what the selector asks of that label itself can rule it out.
    def could_select(selector):
        return selects({"matchLabels": {k: v for k, v in (selector.get("matchLabels") or {}).items() if k == orce_key},
                        "matchExpressions": [e for e in selector.get("matchExpressions") or [] if e["key"] == orce_key]},
                       {orce_key: orce_value})

    adding = []
    for p in items("networkpolicies"):
        meta, spec = p["metadata"], p["spec"]
        if meta["namespace"] != orce_ns:
            continue
        if meta["name"] in wanted:
            found[meta["name"]] = spec
        elif "Egress" in (spec.get("policyTypes") or []):
            selector = spec.get("podSelector") or {}
            if any(selects(selector, l) for l in labels):
                adding.append(f"{meta['name']}: selects them now")
            elif could_select(selector):
                adding.append(f"{meta['name']}: could select ORCE's later pods, by labels that are not ORCE_LABEL")
    line(not adding, "no other egress policy for ORCE's pods: what it allows would add to this one, and this one would cancel what it denies", sorted(adding))

# --- Who can pass for ORCE ----------------------------------------------------------------------------------
# By creating a pod there, or a workload that does, or changing a pod's labels; by entering ORCE's own pod; or
# by taking any of these rights.
pod_makers = {"pods", "deployments", "statefulsets", "daemonsets", "replicasets", "replicationcontrollers", "jobs", "cronjobs",
              "pods/exec", "pods/attach", "pods/ephemeralcontainers", "nodes/proxy", "*"}
def grants(rules):
    for r in rules or []:
        resources, verbs = set(r.get("resources") or []), set(r.get("verbs") or [])
        if resources & pod_makers and verbs & {"create", "update", "patch", "*"} or resources and verbs & {"impersonate", "bind", "escalate"}:
            return True
    return False
roles = {(r["kind"], r["metadata"]["name"]) for r in items("rbac") + items("clusterrbac")
         if r["kind"] in ("Role", "ClusterRole") and grants(r.get("rules"))}
who = {f"{s['kind']} {s['namespace'] + '/' if s.get('namespace') else ''}{s['name']}"
       for b in items("rbac") + items("clusterrbac")
       if b["kind"].endswith("Binding") and (b["roleRef"]["kind"], b["roleRef"]["name"]) in roles for s in b.get("subjects") or []}
own = {w for w in who if w.startswith("ServiceAccount kube-system/") or w in ("Group system:masters", "User system:kube-controller-manager", "User system:kube-scheduler")}
note(f"can create, relabel or enter pods in {orce_ns}, or take that right, and so pass for ORCE: "
     f"{', '.join(sorted(who - own)) or 'nobody else'} (and {len(own)} of the control plane's own)")

# An ORCE that may create pods can have one outside both parts, or one that passes for the other ORCE.
def reach(kind):
    granted = {(b["roleRef"]["kind"], b["roleRef"]["name"], s.get("namespace"), s["name"])
               for b in items(kind) if b["kind"].endswith("Binding") for s in b.get("subjects") or [] if s["kind"] == "ServiceAccount"}
    return {name for role_kind, role, ns, name in granted if (role_kind, role) in roles and ns == orce_ns}
if wide := sorted(accounts & reach("clusterrbac")):
    note(f"ORCE's own account ({', '.join(wide)}) can create or enter pods in every namespace: what runs in ORCE can go around this part")
elif near := sorted(accounts & reach("rbac")):
    note(f"ORCE's own account ({', '.join(near)}) can create or enter pods in {orce_ns}: what runs in ORCE can go around this part")

# --- Its state -------------------------------------------------------------------------------------------
missing = sorted(set(wanted) - set(found))
different = sorted(n for n in found if n not in wanted or bare(found[n]) != bare(wanted[n]))
if phase == "installed":
    line(not missing and not different, "the whole part is installed, as these values render it",
         [f"{n}: not there" for n in missing] + [f"{n}: not as rendered" for n in different])
elif different:
    line(False, "what is installed of this part is what these values render: withdraw it first", [f"{n}: not as rendered" for n in different])
elif not found:
    note("nothing of this part is installed")
elif missing and phase == "before":
    line(False, "the part is installed whole or not at all: apply completes it, withdraw removes it", [f"{n}: not there" for n in missing])
elif missing:
    note("partly installed, to be completed: " + ", ".join(f"{n} is not there" for n in missing))
else:
    note("the whole part is installed already, as these values render it")
sys.exit(1 if failed else 0)
PY
}

case "$mode" in
  check) check before; exit ;;
  check-installed) check installed; exit ;;
esac

# apply
[ "$part" = edge ] || need_calicoctl
echo "== check"
check apply || { echo "FAIL  nothing was written"; exit 1; }
echo "== apply"
python3 -I - "$work" <<'PY'
import re, sys
for doc in open(f"{sys.argv[1]}/render.yaml").read().split("\n---\n"):
    kind, name = re.search(r"^kind: (\S+)$", doc, re.M)[1].lower(), re.search(r"^  name: (\S+)$", doc, re.M)[1]
    open(f"{sys.argv[1]}/{kind}_{name}.yaml", "w").write(doc + "\n")
PY
written=()
undo() {
  local i
  for ((i = ${#written[@]} - 1; i >= 0; i--)); do
    [ -n "$(there "${written[$i]}" || echo unread)" ] || continue
    if remove "${written[$i]}"; then echo "note  ${written[$i]} removed again"
    else echo "FAIL  ${written[$i]} could not be removed again: run withdraw"; fi
  done
}
# A run cut short by a signal undoes its writes as well.
trap 'trap - INT TERM HUP; echo "FAIL  interrupted"; undo; exit 1' INT TERM HUP
for object in "${objects[@]}"; do
  file="$work/${object%%/*}_${object#*/}.yaml"
  [ -f "$file" ] || continue
  found="$(there "$object")" || { echo "FAIL  $object could not be read"; undo; exit 1; }
  if [ -n "$found" ]; then echo "note  $object is there already, as rendered"; continue; fi
  written+=("$object")   # before the write: one that fails may still have arrived
  if [ "$part" = edge ]; then k create -f "$file" >/dev/null; else calico create -f "$file" >/dev/null; fi || {
    echo "FAIL  $object was not written: undoing what this run wrote"; undo; exit 1; }
  echo "ok    $object written"
done
trap - INT TERM HUP
echo "== check-installed"
check installed || { echo "FAIL  written, but the check after it does not hold: look at the line above, or withdraw"; exit 1; }
