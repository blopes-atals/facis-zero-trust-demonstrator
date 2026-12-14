#!/usr/bin/env bash
# The egress policies around ORCE (deployment/orce-runner-egress): the two that leave the scenario-hook
# runner's public address to ORCE, and the one that closes zone B's public entry to ORCE. Writes nothing
# to a cluster:
#
#   policy.sh render       prints the two GlobalNetworkPolicies with the values below filled in
#   policy.sh check        reads the cluster and says whether they fit it: ORCE is found by its labels,
#                          no egress policy there would be cancelled and no pod cut off, now or later (the
#                          policies are judged, not only the pods that run), no other policy Calico
#                          enforces on egress could change the result, and the two policies, when already
#                          installed, are the ones these values render. Exit 1 when one does not hold.
#   policy.sh render-edge  prints the NetworkPolicy that closes zone B's entry to ORCE
#   policy.sh check-edge   reads the cluster and says whether that one holds there: ORCE is found by its
#                          labels, no other egress policy selects its pods or could select later ones, the
#                          runner's policies, when installed, leave the same ORCE out, and the policy is
#                          the one these values render. Exit 1 likewise. Without ZONE_B_EDGE_CIDR it is
#                          the check before applying; with it, the policy must be installed.
#
# Values, all from the environment:
#   RUNNER_CIDR          the runner's public IPv4 address as a /32; never commit it. check needs it only
#                        once the policies are installed, to compare them
#   ZONE_B_EDGE_CIDR     the address of zone B's public entry, likewise, for render-edge and check-edge
#   ORCE_NAMESPACE       the namespace of ORCE; the same for all four commands
#   ORCE_LABEL           the label its pods carry, key=value; the same for all four
#   ISOLATED_NAMESPACES  optional, space-separated: further namespaces whose own egress default deny
#                        must keep holding (check names them); render and check only
#   KUBE_CONTEXT         the kubectl context (check, check-edge); required, no default
# Needs python3, and kubectl for the checks.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
die() { echo "policy.sh: $*" >&2; exit 2; }

mode="${1:-}"
case "$mode" in render|check|render-edge|check-edge) ;; *) die "usage: policy.sh render|check|render-edge|check-edge" ;; esac
: "${ORCE_NAMESPACE:?the namespace of ORCE}"
: "${ORCE_LABEL:?the label of its pods, key=value}"
export ORCE_NAMESPACE ORCE_LABEL ISOLATED_NAMESPACES="${ISOLATED_NAMESPACES:-}"

if [ "$mode" = render ] || [ "$mode" = render-edge ]; then
  if [ "$mode" = render ]; then
    : "${RUNNER_CIDR:?the address of the runner as a /32}"
    address=RUNNER_CIDR template=policy.yaml
  else
    : "${ZONE_B_EDGE_CIDR:?the address of the zone B entry as a /32}"
    address=ZONE_B_EDGE_CIDR template=zone-b-edge.yaml
  fi
  RUNNER_CIDR="${RUNNER_CIDR:-}" ZONE_B_EDGE_CIDR="${ZONE_B_EDGE_CIDR:-}"
  # ORCE must reach the runner: the same address in both is a mix-up.
  [ "${RUNNER_CIDR%%/*}" != "${ZONE_B_EDGE_CIDR%%/*}" ] || die "RUNNER_CIDR and ZONE_B_EDGE_CIDR are the same address"
  export RUNNER_CIDR ZONE_B_EDGE_CIDR
  exec python3 -I - "$root/deployment/orce-runner-egress/$template" "$address" <<'PY'
import ipaddress, os, re, sys

def stop(why):
    sys.exit("policy.sh: " + why)

name = re.compile(r"[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?")
key, sep, value = os.environ["ORCE_LABEL"].partition("=")
part = r"[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?"
if not sep or not re.fullmatch(rf"([a-z0-9]([-a-z0-9.]*[a-z0-9])?/)?{part}", key) or not re.fullmatch(part, value):
    stop("ORCE_LABEL is not key=value")
namespaces = os.environ["ISOLATED_NAMESPACES"].split()
for ns in [os.environ["ORCE_NAMESPACE"], *namespaces]:
    if not name.fullmatch(ns):
        stop(f"not a namespace name: {ns}")
address = sys.argv[2]
try:
    net = ipaddress.IPv4Network(os.environ[address])
except ValueError:
    stop(f"{address} is not an IPv4 network")
if net.prefixlen != 32 or os.environ[address] != str(net):
    stop(f"{address} must be one address, written as a /32")
text = open(sys.argv[1]).read()
extra = ""
if namespaces:
    extra = " && kubernetes.io/metadata.name not in {" + ", ".join(f"'{n}'" for n in namespaces) + "}"
for mark, filled in {f"@{address}@": str(net), "@ORCE_NAMESPACE@": os.environ["ORCE_NAMESPACE"],
                     "@ORCE_LABEL_KEY@": key, "@ORCE_LABEL_VALUE@": value,
                     "@ISOLATED_NAMESPACES@": extra}.items():
    text = text.replace(mark, filled)
# The file's own comments describe the template, not the result.
print("\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#")))
PY
fi

: "${KUBE_CONTEXT:?the kubectl context to read}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
k() { kubectl --context "$KUBE_CONTEXT" "$@"; }
# What these values render; without the address, a documentation address stands in for it.
if [ "$mode" = check ]; then
  RUNNER_CIDR="${RUNNER_CIDR:-192.0.2.1/32}" "$root/scripts/orce-runner-egress/policy.sh" render >"$work/render.yaml"
  export RUNNER_GIVEN="${RUNNER_CIDR:+yes}"
else
  ZONE_B_EDGE_CIDR="${ZONE_B_EDGE_CIDR:-192.0.2.1/32}" "$root/scripts/orce-runner-egress/policy.sh" render-edge >"$work/render.yaml"
  k create --dry-run=client -o json -f "$work/render.yaml" >"$work/edge.json"
  export EDGE_GIVEN="${ZONE_B_EDGE_CIDR:+yes}"
fi
k get namespaces -o json >"$work/namespaces.json"
k get pods -A -o json >"$work/pods.json"
k get networkpolicies.networking.k8s.io -A -o json >"$work/networkpolicies.json"
# Calico's stored form, which kubectl reads without Calico's API server. Every kind must answer: a
# policy that could not be read is not a policy that is absent.
k get globalnetworkpolicies.crd.projectcalico.org -o json >"$work/global.json"
k get networkpolicies.crd.projectcalico.org -A -o json >"$work/calico.json"
# Calico enforces these two as well, in tiers of their own around the default one, where the cluster
# has the kind.
for kind in adminnetworkpolicies baselineadminnetworkpolicies; do
  crd="$(k get crd "$kind.policy.networking.k8s.io" --ignore-not-found -o name)"
  if [ -n "$crd" ]; then k get "$kind.policy.networking.k8s.io" -o json >"$work/$kind.json"
  else echo '{"items": []}' >"$work/$kind.json"; fi
done

if [ "$mode" = check-edge ]; then
  python3 -I - "$work" <<'PY'
import json, os, sys

def load(name):
    return json.load(open(f"{sys.argv[1]}/{name}.json"))

orce_ns = os.environ["ORCE_NAMESPACE"]
orce_key, _, orce_value = os.environ["ORCE_LABEL"].partition("=")
wanted = load("edge")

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
    of_orce = {orce_key: orce_value}
    return selects({"matchLabels": {k: v for k, v in (selector.get("matchLabels") or {}).items() if k == orce_key},
                    "matchExpressions": [e for e in selector.get("matchExpressions") or [] if e["key"] == orce_key]}, of_orce)

orce, host, labels = [], [], []
for pod in load("pods")["items"]:
    meta = pod["metadata"]
    if pod.get("status", {}).get("phase") in ("Succeeded", "Failed"):
        continue
    if meta["namespace"] == orce_ns and (meta.get("labels") or {}).get(orce_key) == orce_value:
        (host if pod["spec"].get("hostNetwork") else orce).append(f"{orce_ns}/{meta['name']}")
        labels.append(meta["labels"])

adding, installed = [], None
for p in load("networkpolicies")["items"]:
    meta, spec = p["metadata"], p["spec"]
    if meta["namespace"] != orce_ns:
        continue
    if meta["name"] == wanted["metadata"]["name"]:
        installed = spec
    elif "Egress" in (spec.get("policyTypes") or []):
        selector = spec.get("podSelector") or {}
        if any(selects(selector, l) for l in labels):
            adding.append(f"{meta['name']}: selects them now")
        elif could_select(selector):
            adding.append(f"{meta['name']}: could select ORCE's later pods, by labels that are not ORCE_LABEL")

# The runner's policies leave one ORCE out, by exactly this selector (policy.yaml).
left_out = f"projectcalico.org/orchestrator == 'k8s' && !(projectcalico.org/namespace == '{orce_ns}' && {orce_key} == '{orce_value}')"
others, reopening = [], []
for p in load("global")["items"] + load("calico")["items"]:
    meta, spec = p["metadata"], p["spec"]
    name = meta["name"].removeprefix("default.")
    if "namespace" not in meta and name in ("ztd-runner-egress-rest", "ztd-runner-egress-deny"):
        if spec.get("selector") != left_out:
            reopening.append(name)
    elif "Egress" in (spec.get("types") or (["Egress"] if spec.get("egress") else [])):
        others.append(f"{meta.get('namespace', '(global)')}/{name} order={spec.get('order')} tier={spec.get('tier', 'default')}")
for kind in ("adminnetworkpolicies", "baselineadminnetworkpolicies"):
    others += [f"{kind}/{p['metadata']['name']}" for p in load(kind)["items"] if p["spec"].get("egress")]

failed = False
def line(ok, text, found=()):
    global failed
    failed |= not ok
    print(("ok    " if ok else "FAIL  ") + text + "".join(f"\n      {f}" for f in found))

line(bool(orce), f"ORCE's pods, by namespace and label: {', '.join(orce) or 'none found'}")
line(not host, "no pod of ORCE on the host network, where the policy would not hold", host)
line(not adding, "no other egress policy for ORCE's pods: what it allows would add to this one, and this one would cancel what it denies", sorted(adding))
line(not reopening, "the runner's policies, where installed, leave this ORCE out", sorted(reopening))
line(not others, "no other policy that Calico enforces on egress", others)
if installed is None and os.environ["EDGE_GIVEN"]:
    line(False, "the policy is installed: its address was given, and it is not there")
elif installed is None:
    print("note  the policy is not installed")
elif not os.environ["EDGE_GIVEN"]:
    line(False, "the installed policy is the one these values render", ["ZONE_B_EDGE_CIDR is needed to compare it"])
else:
    line(installed == wanted["spec"], "the installed policy is the one these values render")
sys.exit(1 if failed else 0)
PY
  exit
fi

python3 -I - "$work" <<'PY'
import json, os, re, sys

def items(name):
    return json.load(open(f"{sys.argv[1]}/{name}.json"))["items"]

orce_ns = os.environ["ORCE_NAMESPACE"]
orce_key, _, orce_value = os.environ["ORCE_LABEL"].partition("=")

# The two policies as rendered, by the fields that decide what they do.
def field(text, pattern):
    found = re.findall(pattern, text, re.M)
    return found[0] if found else None

wanted = {}
for doc in open(f"{sys.argv[1]}/render.yaml").read().split("\n---\n"):
    wanted[field(doc, r"^  name: (\S+)$")] = {
        "order": float(field(doc, r"^  order: (\d+)$")),
        "namespaceSelector": field(doc, r'^  namespaceSelector: "(.*)"$'),
        "selector": field(doc, r'^  selector: "(.*)"$'),
        "types": ["Egress"],
        "egress": [(field(doc, r"^    - action: (\w+)$"), re.findall(r'nets: \["(.*)"\]', doc))],
    }

def installed(spec):
    rules = []
    for rule in spec.get("egress") or []:
        rest = {k: v for k, v in rule.items() if k not in ("action", "destination", "source") and v}
        rest |= {k: v for k, v in (rule.get("destination") or {}).items() if k != "nets" and v}
        rest |= {k: v for k, v in (rule.get("source") or {}).items() if v}
        rules.append((rule.get("action"), (rule.get("destination") or {}).get("nets") or [], *([rest] if rest else [])))
    known = {"order": spec.get("order"), "namespaceSelector": spec.get("namespaceSelector"),
             "selector": spec.get("selector"), "types": spec.get("types"), "egress": rules}
    other = {k: v for k, v in spec.items() if k not in known and v and not (k == "tier" and v == "default")}
    return known | other

# The namespaces the allow selects, read from the rendered selector; a term this does not know stops it.
def allowed(labels):
    for term in wanted["ztd-runner-egress-rest"]["namespaceSelector"].split(" && "):
        if m := re.fullmatch(r"!has\((\S+)\)", term):
            ok = m[1] not in labels
        elif m := re.fullmatch(r"(\S+) != '([^']*)'", term):
            ok = labels.get(m[1]) != m[2]
        elif m := re.fullmatch(r"(\S+) not in \{(.*)\}", term):
            ok = labels.get(m[1]) not in re.findall(r"'([^']*)'", m[2])
        else:
            sys.exit(f"policy.sh: check cannot read the selector term: {term}")
        if not ok:
            return False
    return True

egress, whole = {}, set()
for p in items("networkpolicies"):
    if "Egress" not in (p["spec"].get("policyTypes") or []):
        continue
    ns, selector = p["metadata"]["namespace"], p["spec"].get("podSelector") or {}
    if not selector.get("matchLabels") and not selector.get("matchExpressions"):
        whole.add(ns)
    # A policy that can select ORCE's pods only is untouched: neither of ours selects them.
    if ns == orce_ns and (selector.get("matchLabels") or {}).get(orce_key) == orce_value:
        continue
    egress.setdefault(ns, []).append(p["metadata"]["name"])

cancelled, cut, kept, restored = [], [], 0, 0
for n in items("namespaces"):
    ns = n["metadata"]["name"]
    if allowed(n["metadata"].get("labels") or {}):
        restored += 1
        if ns in egress:
            cancelled.append(f"{ns}: {', '.join(egress[ns])}")
    elif ns not in whole:
        cut.append(ns)
    else:
        kept += 1

orce, host = [], []
for pod in items("pods"):
    if pod.get("status", {}).get("phase") in ("Succeeded", "Failed"):
        continue
    ns, name = pod["metadata"]["namespace"], pod["metadata"]["name"]
    if pod["spec"].get("hostNetwork"):
        host.append(f"{ns}/{name}")
    elif ns == orce_ns and (pod["metadata"].get("labels") or {}).get(orce_key) == orce_value:
        orce.append(f"{ns}/{name}")

others, changed, present = [], [], set()
for p in items("global") + items("calico"):
    meta, spec = p["metadata"], p["spec"]
    name = meta["name"].removeprefix("default.")
    if "namespace" not in meta and name in wanted:
        present.add(name)
        if not os.environ["RUNNER_GIVEN"]:
            changed.append("RUNNER_CIDR is needed to compare them" if not changed else "")
        elif installed(spec) != wanted[name]:
            changed.append(name)
    elif "Egress" in (spec.get("types") or (["Egress"] if spec.get("egress") else [])):
        others.append(f"{meta.get('namespace', '(global)')}/{name} order={spec.get('order')} tier={spec.get('tier', 'default')}")
for kind in ("adminnetworkpolicies", "baselineadminnetworkpolicies"):
    others += [f"{kind}/{p['metadata']['name']}" for p in items(kind) if p["spec"].get("egress")]

failed = False
def line(ok, text, found=()):
    global failed
    failed |= not ok
    print(("ok    " if ok else "FAIL  ") + text + "".join(f"\n      {f}" for f in found if f))

line(bool(orce), f"ORCE's pods, by namespace and label: {', '.join(orce) or 'none found'}")
line(not cancelled, "no egress policy the allow would cancel", sorted(cancelled))
line(not cut, "no namespace left out of the allow without a policy of its own for all its pods", sorted(cut))
line(not others, "no other policy that Calico enforces on egress", others)
if present:
    line(not changed and len(present) == len(wanted), "the installed policies are the ones these values render",
         changed or ([] if len(present) == len(wanted) else ["only one of the two is installed"]))
else:
    print("note  the two policies are not installed")
print(f"note  {restored} namespaces get the allow, {kept} keep their own default deny")
print(f"note  {len(host)} host-network pods, which no workload policy selects: {', '.join(host) or 'none'}")
sys.exit(1 if failed else 0)
PY
