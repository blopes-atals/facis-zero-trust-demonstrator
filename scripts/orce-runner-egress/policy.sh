#!/usr/bin/env bash
# The egress policy that leaves the scenario-hook runner's public address to ORCE
# (deployment/orce-runner-egress). Writes nothing to a cluster:
#
#   policy.sh render   prints the two GlobalNetworkPolicies with the values below filled in
#   policy.sh check    reads the cluster and says whether they fit it: ORCE is found by its labels,
#                      no egress policy there would be cancelled and no pod cut off, now or later (the
#                      policies are judged, not only the pods that run), no other policy Calico
#                      enforces on egress could change the result, and the two policies, when already
#                      installed, are the ones these values render. Exit 1 when one does not hold.
#
# Values, all from the environment:
#   RUNNER_CIDR          the runner's public IPv4 address as a /32; never commit it. check needs it only
#                        once the policies are installed, to compare them
#   ORCE_NAMESPACE       the namespace of the ORCE that calls the runner
#   ORCE_LABEL           the label its pods carry, key=value
#   ISOLATED_NAMESPACES  optional, space-separated: further namespaces whose own egress default deny
#                        must keep holding (check names them)
#   KUBE_CONTEXT         the kubectl context (check); required, no default
# Needs python3, and kubectl for check.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
die() { echo "policy.sh: $*" >&2; exit 2; }

mode="${1:-}"
case "$mode" in render|check) ;; *) die "usage: policy.sh render|check" ;; esac
: "${ORCE_NAMESPACE:?the namespace of the ORCE that calls the runner}"
: "${ORCE_LABEL:?the label of its pods, key=value}"
export ORCE_NAMESPACE ORCE_LABEL ISOLATED_NAMESPACES="${ISOLATED_NAMESPACES:-}"

if [ "$mode" = render ]; then
  : "${RUNNER_CIDR:?the address of the runner as a /32}"
  export RUNNER_CIDR
  exec python3 -I - "$root/deployment/orce-runner-egress/policy.yaml" <<'PY'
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
try:
    net = ipaddress.IPv4Network(os.environ["RUNNER_CIDR"])
except ValueError:
    stop("RUNNER_CIDR is not an IPv4 network")
if net.prefixlen != 32 or "/" not in os.environ["RUNNER_CIDR"]:
    stop("RUNNER_CIDR must be one address, written as a /32")
text = open(sys.argv[1]).read()
extra = ""
if namespaces:
    extra = " && kubernetes.io/metadata.name not in {" + ", ".join(f"'{n}'" for n in namespaces) + "}"
for mark, filled in {"@RUNNER_CIDR@": str(net), "@ORCE_NAMESPACE@": os.environ["ORCE_NAMESPACE"],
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
# What these values render; without the runner's address, a documentation address stands in for it.
RUNNER_CIDR="${RUNNER_CIDR:-192.0.2.1/32}" "$root/scripts/orce-runner-egress/policy.sh" render >"$work/render.yaml"
export RUNNER_GIVEN="${RUNNER_CIDR:+yes}"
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
