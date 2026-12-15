#!/usr/bin/env bash
# The egress policies around ORCE (deployment/orce-runner-egress), in two independent parts:
#
#   runner  a Calico tier that refuses the scenario-hook runner to everything but ORCE
#   edge    a Kubernetes NetworkPolicy that closes zone B's public entry to ORCE
#
#   policy.sh render <part>           prints the part with the values below filled in
#   policy.sh check <part>            reads the cluster and says whether the part can be applied there
#   policy.sh apply <part>            the same check, the writes, then check-installed, all with one copy of
#                                     the kubeconfig and one rendering; a failed write, or INT, TERM or HUP
#                                     until it ends, undoes what this run created, and nothing else. Completes
#                                     a part that was left half applied
#   policy.sh check-installed <part>  the same check, and the whole part must be there as rendered
#   policy.sh withdraw <part>         removes it from any state, whole or partial, and reads that it is gone
#
# Only apply and withdraw write. Exit 1 when a line says FAIL or a write failed.
#
# apply puts an id of its own run in an annotation of what it creates (ztd.facis.io/apply-run), and undoes by that
# id, not by name: an object that somebody else created or changed meanwhile, or that cannot be read, stops the undoing,
# and the output says what to reconcile by hand. What it cannot know, such as whether a write that failed still
# arrives, is in the README of the part. withdraw removes by name, whoever created the object.
#
# The checks refuse what they do not know: another tier, another policy Calico enforces on egress, another
# egress policy for ORCE's pods (edge). One provider policy is known, cluster-node-firewall, and only when
# its whole spec is the one expected and no workload carries the label it selects (docs of the part).
#
# Values, all from the environment:
#   KUBE_CONTEXT       the kubectl context; required, no default (not for render)
#   RUNNER_CIDR        runner: the runner's public IPv4 address as a /32; never commit it
#   RUNNER_NODE_CIDRS  runner: the addresses of zone A's nodes, /32 each, space-separated, where the Service's
#   RUNNER_NODE_PORT   NodePort answers as well, and that port. The checks fail without them. Zone A is not read:
#                      that every node of it is listed, the operator confirms
#   HOST_ENDPOINTS     runner: yes also refuses the nodes and their host-network pods, through the
#                      provider's host endpoints; no leaves them, and the checks fail. Required
#   ZONE_B_EDGE_CIDR   edge: the address of zone B's public entry as a /32; never commit it
#   CALICOCTL          runner, apply and withdraw: the calicoctl to use, at the cluster's Calico version
#   REHEARSAL          1 accepts addresses that are not public, and leaves nodes and NodePort uncovered with a note
#                      instead of a FAIL. On a cluster it is refused unless every node is one of the kind cluster of
#                      scripts/verify-orce-runner-egress
# withdraw needs only KUBE_CONTEXT.
#
# ORCE is the one that calls the runner: the Deployment xfsc-orce in xfsc-orce-dev. It is fixed here, so a value
# left in the environment cannot make a policy for the cluster's other ORCE. Only on that kind cluster, with
# REHEARSAL=1, may ORCE_NAMESPACE and ORCE_LABEL (key=value) name another; render never takes one.
# Needs jq 1.6 or later and kubectl, for everything but render, and Bash 4.4 or later for all of it: the Bash 3.2
# of macOS cannot run it (brew install bash).
# First, as an older Bash cannot parse what follows.
if ((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] < 404)); then
  echo "policy.sh: needs Bash 4.4 or later, and this is $BASH_VERSION: on macOS, brew install bash, and have it first on PATH" >&2; exit 2
fi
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

# Character classes spelled out, so that no locale widens a range.
lower=abcdefghijklmnopqrstuvwxyz upper=ABCDEFGHIJKLMNOPQRSTUVWXYZ digit=0123456789
re_word="[$upper$lower$digit]([-$upper$lower${digit}_.]{0,61}[$upper$lower$digit])?"
re_key="^([$lower$digit]([-$lower$digit.]*[$lower$digit])?/)?$re_word\$"
re_namespace="^[$lower$digit]([-$lower$digit]{0,61}[$lower$digit])?\$"
re_port="^[1-9][$digit]{0,4}\$"
re_digits="^[$digit]+\$"
re_dotted="^[$digit]{1,3}\\.[$digit]{1,3}\\.[$digit]{1,3}\\.[$digit]{1,3}\$"
shopt -u patsub_replacement 2>/dev/null || true

stop() { echo "policy.sh: $1" >&2; exit 1; }
trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; printf '%s' "${s%"${s##*[![:space:]]}"}"; }
octets() { # a.b.c.d: its integer, read as Python's ipaddress reads an address (no leading zeros)
  local o n=0 parts
  [[ "$1" =~ $re_dotted ]] || return 1
  IFS=. read -r -a parts <<<"$1"
  for o in "${parts[@]}"; do
    [[ "$o" == 0 || "$o" != 0* ]] && [ "$((10#$o))" -le 255 ] || return 1
    n=$((n * 256 + 10#$o))
  done
  echo "$n"
}
prefix_of_mask() { # an integer that is a netmask: its length
  local p
  for ((p = 0; p <= 32; p++)); do
    [ "$1" -eq $(((0xFFFFFFFF << (32 - p)) & 0xFFFFFFFF)) ] && { echo "$p"; return 0; }
  done
  return 1
}
global() { # an address as an integer: whether IANA's special-purpose registry has it globally reachable
  local ip="$1" net len
  if [ "$ip" -eq $(((192 << 24) + 9)) ] || [ "$ip" -eq $(((192 << 24) + 10)) ]; then return 0; fi
  for net in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.0.0.170/31 \
    192.0.2.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 240.0.0.0/4 255.255.255.255/32; do
    len="${net#*/}"
    [ $((ip >> (32 - len))) -ne $(($(octets "${net%/*}") >> (32 - len))) ] || return 1
  done
}
address() { # address <name> <text>: stops unless the text is one address written as a /32, public unless REHEARSAL=1
  local name="$1" text="$2" addr mask ip m p=32
  addr="${text%%/*}"
  # What Python's ipaddress.IPv4Network takes, strictly: a prefix length, a netmask or a host mask, no host bits.
  if [[ "$text" == */*/* ]] || ! ip="$(octets "$addr")"; then stop "$name is not an IPv4 network"; fi
  if [[ "$text" == */* ]]; then
    mask="${text#*/}"
    if [[ "$mask" =~ $re_digits ]]; then
      m="${mask#"${mask%%[!0]*}"}"
      if [ ${#m} -gt 2 ] || [ "${m:-0}" -gt 32 ]; then stop "$name is not an IPv4 network"; fi
      p="${m:-0}"
    elif m="$(octets "$mask")"; then
      p="$(prefix_of_mask "$m")" || p="$(prefix_of_mask $((m ^ 0xFFFFFFFF)))" || stop "$name is not an IPv4 network"
    else
      stop "$name is not an IPv4 network"
    fi
    [ $((ip & ~((0xFFFFFFFF << (32 - p)) & 0xFFFFFFFF) & 0xFFFFFFFF)) -eq 0 ] || stop "$name is not an IPv4 network"
  fi
  if [ "$p" != 32 ] || [ "$text" != "$addr/32" ]; then stop "$name must be one address, written as a /32"; fi
  global "$ip" || [ "$REHEARSAL" = 1 ] || stop "$name is not a public address"
}

render() {
  local dir="$root/deployment/orce-runner-egress" key value runner edge text rule="" i nodes=() port mark line trimmed
  local -A marks=()
  key="${ORCE_LABEL%%=*}" value="${ORCE_LABEL#*=}"
  if [[ "$ORCE_LABEL" != *=* ]] || ! [[ "$key" =~ $re_key ]] || ! [[ "$value" =~ ^$re_word$ ]]; then
    stop "ORCE_LABEL is not key=value"
  fi
  [[ "$ORCE_NAMESPACE" =~ $re_namespace ]] || stop "ORCE_NAMESPACE is not a namespace name"
  marks=([@ORCE_NAMESPACE@]="$ORCE_NAMESPACE" [@ORCE_LABEL_KEY@]="$key" [@ORCE_LABEL_VALUE@]="$value")
  # ORCE must reach the runner: where both addresses are given, the same one is a mix-up.
  runner="$(trim "$RUNNER_CIDR")" edge="$(trim "$ZONE_B_EDGE_CIDR")"
  if [ -n "$runner" ] && [ "${runner%%/*}" = "${edge%%/*}" ]; then stop "RUNNER_CIDR and ZONE_B_EDGE_CIDR are the same address"; fi

  if [ "$PART" = edge ]; then
    address ZONE_B_EDGE_CIDR "$ZONE_B_EDGE_CIDR"
    marks[@ZONE_B_EDGE_CIDR@]="$ZONE_B_EDGE_CIDR"
    text="$(cat "$dir/zone-b-edge.yaml" && printf x)" || stop "$dir/zone-b-edge.yaml could not be read"; text="${text%x}"
  else
    address RUNNER_CIDR "$RUNNER_CIDR"
    marks[@RUNNER_CIDR@]="$RUNNER_CIDR"
    read -r -d '' -a nodes <<<"$RUNNER_NODE_CIDRS" || true
    for i in "${nodes[@]}"; do address RUNNER_NODE_CIDRS "$i"; done
    port="$RUNNER_NODE_PORT"
    if { [ ${#nodes[@]} -gt 0 ] && [ -z "$port" ]; } || { [ ${#nodes[@]} -eq 0 ] && [ -n "$port" ]; }; then
      stop "RUNNER_NODE_CIDRS and RUNNER_NODE_PORT go together"
    fi
    if [ ${#nodes[@]} -gt 0 ]; then
      if ! [[ "$port" =~ $re_port ]] || [ "$port" -gt 65535 ]; then stop "RUNNER_NODE_PORT is not a port"; fi
      rule="    - action: Deny"$'\n'"      protocol: TCP"$'\n'"      destination:"$'\n'"        nets: ["
      for i in "${!nodes[@]}"; do
        [ "$i" -eq 0 ] || rule+=", "
        rule+="\"${nodes[$i]}\""
      done
      rule+="]"$'\n'"        ports: [$port]"$'\n'
    fi
    text="$(cat "$dir/policy.yaml" && printf x)" || stop "$dir/policy.yaml could not be read"; text="${text%x}"
    text="${text//"    # @NODE_RULE@"$'\n'/"$rule"}"
    if [ "$HOST_ENDPOINTS" != yes ]; then
      [[ "$text" == *$'\n---\n'* ]] || stop "policy.yaml has no second document"
      text="${text%$'\n---\n'*}"$'\n'
    fi
  fi
  for mark in "${!marks[@]}"; do text="${text//"$mark"/"${marks[$mark]}"}"; done
  # The file's own comments describe the template, not the result.
  while IFS= read -r line || [ -n "$line" ]; do
    trimmed="${line#"${line%%[![:space:]]*}"}"
    [[ "$trimmed" == "#"* ]] || printf '%s\n' "$line"
  done <<<"${text%$'\n'}"
}


if [ "$mode" = render ]; then render; exit; fi

: "${KUBE_CONTEXT:?the kubectl context}"
# The check is a jq program: 1.6 is the oldest that runs it.
jq_version="$(jq --version 2>/dev/null)" || die "needs jq 1.6 or later, and there is no jq"
case "$jq_version" in jq-1.[6-9]*|jq-1.[1-9][0-9]*|jq-[2-9]*) ;; *) die "needs jq 1.6 or later, found $jq_version" ;; esac
work="$(mktemp -d)"
# The copy of the kubeconfig goes however often a signal comes, but for SIGKILL: a Bash without these traps can end at the
# second one before its EXIT trap has run. No test covers the one for INT: the EXIT trap does for a single INT, and a
# flood can hang Bash itself.
clean() { trap '' INT TERM HUP; rm -rf "${work:?}"; }
trap clean EXIT
trap 'clean; exit 130' INT; trap 'clean; exit 143' TERM; trap 'clean; exit 129' HUP
# What is said and is no plain output of this script goes to its own two outputs, whatever a command has them set to.
exec 3>&1 4>&2
# shellcheck source=scripts/orce-runner-egress/quoting.sh disable=SC1091
. "$root/scripts/orce-runner-egress/quoting.sh"
# One copy of the one context, for every read and write of this run: nothing that changes the caller's
# kubeconfig meanwhile moves a write to another cluster than the one that was checked.
(umask 077; kubectl config view --raw --flatten --minify --context "$KUBE_CONTEXT" >"$work/kubeconfig")
limit=()   # undo bounds its requests
k() { quoting kubectl --kubeconfig "$work/kubeconfig" --context "$KUBE_CONTEXT" "${limit[@]}" "$@"; }
in_rehearsal() { # whether every node is one of the rehearsal's kind cluster
  local ids
  # "node" keeps the line of a node without a providerID, wherever it stands.
  ids="$(k get nodes -o jsonpath='{range .items[*]}node {.spec.providerID}{"\n"}{end}')" || return 1
  [ -n "$ids" ] || return 1
  # Every line must be the rehearsal's: grep finds no other (status 1); a grep that fails (2) is not a yes.
  local status=0
  grep -qvE '^node kind://[a-z]+/ztd-runner-egress/' <<<"$ids" || status=$?
  [ "$status" = 1 ]
}
if [ "${REHEARSAL:-}" = 1 ]; then in_rehearsal || die "REHEARSAL=1 is for the rehearsal's own kind cluster, and $KUBE_CONTEXT is not it: unset REHEARSAL"; fi
# calicoctl prefers /etc/calico/calicoctl.cfg and CALICO_* variables to a kubeconfig: it gets a
# configuration of its own and no environment.
printf 'apiVersion: projectcalico.org/v3\nkind: CalicoAPIConfig\nmetadata:\nspec: {datastoreType: kubernetes, kubeconfig: "%s"}\n' "$work/kubeconfig" >"$work/calicoctl.cfg"
calico() { quoting env -i PATH="$PATH" HOME="${HOME:-/}" "${CALICOCTL:-calicoctl}" "$@" --config="$work/calicoctl.cfg"; }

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
there() { # there <kind/name> [json]: prints it when it is in the cluster; fails when that cannot be read
  case "$1" in
    tier/*) k get tiers.crd.projectcalico.org "${1#*/}" --ignore-not-found -o "${2:-name}" ;;
    globalnetworkpolicy/*) k get globalnetworkpolicies.crd.projectcalico.org "${1#*/}" --ignore-not-found -o "${2:-name}" ;;
    networkpolicy/*) k -n "$ORCE_NAMESPACE" get networkpolicies.networking.k8s.io "${1#*/}" --ignore-not-found -o "${2:-name}" ;;
  esac
}
in_tier() { # in_tier: the policies the tier holds, of every kind that names one, where the cluster has the kind
  local crds kind kinds=""
  crds="$(k get crd {,staged}{globalnetworkpolicies,networkpolicies}.crd.projectcalico.org --ignore-not-found -o name)" || return 1
  for kind in $crds; do kinds+="${kinds:+,}${kind#*/}"; done
  [ -z "$kinds" ] || k get "$kinds" -A -o jsonpath='{range .items[?(@.spec.tier=="ztd-egress")]}{.kind}/{.metadata.name} {end}'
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
      others="$(in_tier)" ||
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
    # Felix also takes its settings from the ConfigMaps that calico-node's envFrom names; read only where host
    # endpoints are judged, and the caller needs to list ConfigMaps in kube-system for it.
    if [ "${HOST_ENDPOINTS:-}" = yes ]; then
      fetch agentconfig -n kube-system get configmaps || { echo "      it needs list on configmaps in kube-system, for calico-node's envFrom"; return 1; }
    else echo '{"items": []}' >"$work/agentconfig.json"; fi
    # Calico's agent has to be allowed to read tiers, or it would never enforce this one.
    account="$(k -n kube-system get daemonset calico-node -o jsonpath='{.spec.template.spec.serviceAccountName}')" ||
      { echo "FAIL  the cluster could not be read (kube-system/calico-node)"; return 1; }
    k auth can-i list tiers.crd.projectcalico.org --as="system:serviceaccount:kube-system:${account:-calico-node}" >"$work/cani.txt" 2>/dev/null || true
  fi
  if [ "$part" = edge ]; then echo '{}' >"$work/agent.json"; : >"$work/cani.txt"; echo '{"items": []}' >"$work/agentconfig.json"; fi
  local name args=()
  for name in pods tiers workloads global calico adminnetworkpolicies baselineadminnetworkpolicies calicoversion \
    hostendpoints nodes felix agent networkpolicies namespaces rbac clusterrbac agentconfig; do
    args+=(--slurpfile "$name" "$work/$name.json")
  done
  PHASE="$1" jq -n -r "${args[@]}" --rawfile cani "$work/cani.txt" "$visible$check_program" >"$work/check.txt" ||
    { echo "FAIL  what was read could not be judged"; return 1; }
  cat "$work/check.txt"
  local found=0
  grep -q '^FAIL  ' "$work/check.txt" || found=$?
  case "$found" in
    0) return 1 ;;
    1) return 0 ;;
    *) echo "FAIL  the check's own output could not be read"; return 1 ;;
  esac
}
# The judgement, from the files fetch wrote: one line per finding, ok, FAIL or note.
check_program="$(cat <<'JQ'
# The check of policy.sh, from what was read into $work: one line per finding, "ok", "FAIL" or "note".
# Run with jq -n -r and the files as --slurpfile; the values from the environment.
def truthy: . != null and . != false and . != "" and . != 0 and . != [] and . != {};
def pyrepr: if . == null then "None" elif . == true then "True" elif . == false then "False"
  elif type == "string" then . else tostring end;
# Names come from the cluster: none may start a line of its own, or hide in the output.
def plain: pyrepr | visible;
def line($ok; $text; $found):
  (if $ok then "ok    " else "FAIL  " end) + ($text | plain)
  + ([$found[] | select(truthy) | "\n      " + plain] | add // "");
def line($ok; $text): line($ok; $text; []);
def note($text): "note  " + ($text | plain);
def has_item($x): any(.[]; . == $x);
def words: [splits("\\s+")] | map(select(. != ""));
def or_none($what): if . == "" then $what else . end;
# Without the empty fields, which Calico stores and the rendering does not name.
def bare: if type == "object" then with_entries(.value |= bare)
    | with_entries(select(.value != false and .value != null and .value != {} and .value != [] and .value != ""))
  elif type == "array" then map(bare) else . end;
# JSON as Python's json.dumps(sort_keys=True) writes it, for the note on the provider's firewall.
def hex4: [(. / 4096 | floor) % 16, (. / 256 | floor) % 16, (. / 16 | floor) % 16, . % 16]
  | map("0123456789abcdef"[.:. + 1]) | join("");
def pystr: tojson | explode | map(if . > 127 then
    (if . > 65535 then (. - 65536) as $v | "\\u" + ((55296 + ($v / 1024 | floor)) | hex4) + "\\u" + ((56320 + ($v % 1024)) | hex4)
     else "\\u" + hex4 end)
  else [.] | implode end) | join("");
def pyjson: if type == "object" then "{" + (to_entries | sort_by(.key) | map((.key | pystr) + ": " + (.value | pyjson)) | join(", ")) + "}"
  elif type == "array" then "[" + (map(pyjson) | join(", ")) + "]"
  elif type == "string" then pystr else tojson end;

# What was read must be of the form the judgement reads: one document per read, a list with items, and in each
# item the fields used below. Anything else is not judged, as a check that cannot read is not a pass.
def doc: if length == 1 then .[0] else null end;
def list(item): type == "object" and (.items | type) == "array" and all(.items[]; item);
def named: type == "object" and (.metadata | type) == "object" and (.metadata.name | type) == "string";
def specced: named and (.spec | type) == "object";
# Calico spells a policy's types Ingress and Egress; any other spelling is not judged.
def typed: specced and ((.spec.types // []) | type == "array" and all(.[]; . == "Ingress" or . == "Egress"));
# An address as Go parses it: IPv4 in four decimal parts without leading zeros, or IPv6 in hexadecimal groups
# (an IPv4 tail in IPv6 is not judged).
def ipv4: test("^([0-9]{1,3}\\.){3}[0-9]{1,3}$") and all(split(".")[]; tonumber <= 255 and (length == 1 or (startswith("0") | not)));
def ipv6: test("^[0-9a-fA-F:]+$") and test(":::") == false and (split("::") | length) <= 2
  and (test("^:[^:]") | not) and (test("[^:]:$") | not)
  and ([split(":")[] | select(. != "")] as $g | all($g[]; length <= 4)
    and (if contains("::") then ($g | length) <= 7 else ($g | length) == 8 end));
# A host endpoint's spec in a narrow form Felix accepts: Felix treats an endpoint whose spec fails its validation as
# missing, while the check would count it. Anything else is not judged.
def hep_spec: (keys - ["node", "interfaceName", "expectedIPs", "profiles", "ports"]) == []
  and ((.node | type) == "string" and (.node | length) > 0)
  and (.interfaceName == null or .interfaceName == "*" or ((.interfaceName | type) == "string" and (.interfaceName | test("^[a-zA-Z0-9_.-]{1,15}$"))))
  and ((.expectedIPs // []) | type == "array" and all(.[]; type == "string" and (ipv4 or ipv6)))
  # Felix wants an interface or an address to bind the endpoint to
  and (.interfaceName != null or ((.expectedIPs // []) | length) > 0)
  and ((.profiles // []) | type == "array" and all(.[]; type == "string" and test("^[a-zA-Z0-9_.-]{1,128}$")))
  and ((.ports // []) | type == "array" and all(.[]; type == "object" and (keys - ["name", "port", "protocol"]) == []
    and (.name | type == "string" and test("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$"))
    and (.port | type == "number" and . == floor and . >= 1 and . <= 65535)
    and (.protocol as $p | ["TCP", "UDP", "SCTP"] | index([$p]))));
def namespaced: (.metadata.namespace | type) == "string";
def rbac_item: named and (.kind | type) == "string"
  and (if (.kind | endswith("Binding")) then (.roleRef | type) == "object" and (.roleRef.kind | type) == "string"
         and (.roleRef.name | type) == "string"
         and ((.subjects // []) | type == "array" and all(.[]; type == "object" and (.kind | type) == "string" and (.name | type) == "string"))
       else ((.rules // []) | type == "array" and all(.[]; type == "object")) end);
[ {n: "pods", ok: ($pods | doc | list(specced and namespaced))},
  {n: "tiers", ok: ($tiers | doc | list(specced))},
  {n: "workloads", ok: ($workloads | doc | list(specced and namespaced and (.kind | type) == "string"))},
  {n: "globalnetworkpolicies", ok: ($global | doc | list(typed))},
  {n: "calico networkpolicies", ok: ($calico | doc | list(typed))},
  {n: "adminnetworkpolicies", ok: ($adminnetworkpolicies | doc | list(specced))},
  {n: "baselineadminnetworkpolicies", ok: ($baselineadminnetworkpolicies | doc | list(specced))},
  {n: "clusterinformation", ok: ($calicoversion | doc | type == "object" and (.spec | type) == "object")},
  # a host endpoint's spec is judged only where host endpoints are: the runner part with HOST_ENDPOINTS=yes
  {n: "hostendpoints", ok: ($hostendpoints | doc | list(specced and ($ENV.PART != "runner" or $ENV.HOST_ENDPOINTS != "yes" or (.spec | hep_spec))))},
  {n: "nodes", ok: ($nodes | doc | list(named))},
  {n: "felixconfigurations", ok: ($felix | doc | list(specced))},
  {n: "calico-node", ok: ($ENV.PART != "runner" or ($agent | doc | type == "object"
     and (.spec.template.spec.containers | type) == "array" and all(.spec.template.spec.containers[]; type == "object")))},
  {n: "configmaps", ok: ($ENV.PART != "runner" or $ENV.HOST_ENDPOINTS != "yes" or ($agentconfig | doc | list(named and ((.data // {}) | type == "object" and all(.[]; type == "string")))))},
  {n: "networkpolicies", ok: ($networkpolicies | doc | list(specced and namespaced))},
  {n: "namespaces", ok: ($namespaces | doc | list(named))},
  {n: "roles", ok: ($rbac | doc | list(rbac_item))},
  {n: "clusterroles", ok: ($clusterrbac | doc | list(rbac_item))}
] | map(select(.ok != true) | .n) as $malformed
| if ($malformed | length) > 0 then "FAIL  what was read is not of the form this check judges: \($malformed | join(", "))" else (
$ENV as $env | $env.PART as $part | $env.PHASE as $phase | $env.ORCE_NAMESPACE as $orce_ns
| ($env.ORCE_LABEL | split("=")) as $kv | $kv[0] as $orce_key | ($kv[1:] | join("=")) as $orce_value
| "ztd-egress" as $TIER | ["role", "hostendpoint"] as $ROLE

# --- ORCE's pods -------------------------------------------------------------------------------------
| [$pods[0].items[] | select(.status.phase as $p | $p != "Succeeded" and $p != "Failed")
   | {name: "\(.metadata.namespace)/\(.metadata.name)", host: (.spec.hostNetwork | truthy),
      orce: (.metadata.namespace == $orce_ns and (.metadata.labels // {})[$orce_key] == $orce_value),
      labels: .metadata.labels, account: (if .spec | has("serviceAccountName") then .spec.serviceAccountName else "default" end)}] as $live
| [$live[] | select(.host) | .name] as $host
| [$live[] | select(.orce and (.host | not)) | .name] as $orce
| [$live[] | select(.orce and .host) | .name] as $orce_host
| [$live[] | select(.orce) | .labels] as $labels
| [$live[] | select(.orce) | .account] | unique as $accounts

# --- What else Calico enforces ------------------------------------------------------------------------
| {"default": 1000000, "adminnetworkpolicy": 1000, "baselineadminnetworkpolicy": 10000000} as $known
| ($tiers[0].items | map({key: .metadata.name, value: .spec}) | from_entries) as $tiermap
| {"order": 100, "defaultAction": "Pass"} as $own_tier
| [$tiermap | to_entries[] | .key as $n | .value as $s
   | select(if $n == $TIER then (($s | bare) != $own_tier and $part == "edge")
            else (($known | has($n) | not) or ($s.order as $o | $o != null and $o != $known[$n])) end)
   | "\($n) order=\($s.order | pyrepr)"] | sort as $odd

| ([$pods[0].items[] | select((.metadata.labels // {})[$ROLE[0]] == $ROLE[1]) | "pod \(.metadata.namespace)/\(.metadata.name)"]
   + [$workloads[0].items[]
      | (if (.spec.template | truthy) then .spec.template else (((.spec.jobTemplate // {}).spec // {}).template // {}) end) as $t
      | select((($t.metadata // {}).labels // {})[$ROLE[0]] == $ROLE[1])
      | "\(.kind) \(.metadata.namespace)/\(.metadata.name)"]) as $carriers

# Why a policy named cluster-node-firewall is not the provider's one for the nodes alone; null when it is.
| def why_not_the_firewall: bare as $s
    | (($s | keys) - ["order", "tier", "selector", "types", "ingress", "egress"]) as $extra
    | if ($extra | length) > 0 then "it has fields this check does not judge: \($extra | sort | join(", "))"
      elif ($s.tier // "default") != "default" then "it is in tier \($s.tier | pyrepr)"
      elif (($s.selector // "") | test("\\A\\s*role\\s*==\\s*(['\"])hostendpoint\\1\\s*\\z") | not)
        then "its selector is \(if $s | has("selector") then $s.selector | pyrepr else "every endpoint" end)"
      elif ($s.egress | truthy | not) or any($s.egress[]; .action != "Allow") then "its egress rules are not all Allow"
      elif ($carriers | length) > 0 then "workloads carry the label it selects: \($carriers | sort | join(", "))"
      else null end;
  {"ztd-egress.runner": "\\Aprojectcalico\\.org/orchestrator == 'k8s' && !\\(projectcalico\\.org/namespace == '[^']*' && \\S+ == '[^']*'\\)\\z",
   "ztd-egress.runner-hosts": "\\Arole == 'hostendpoint'\\z"} as $PARTS
# Whether a policy with a name of the runner part only refuses and passes on, whatever its addresses.
| def of_the_part($name): bare as $s
    | ($s | keys) == ["egress", "order", "selector", "tier", "types"] and $s.types == ["Egress"]
      and ($s.selector | test($PARTS[$name])) and $s.egress[-1] == {"action": "Pass"}
      and all($s.egress[:-1][]; .action == "Deny");
  (reduce ($global[0].items + $calico[0].items)[] as $p ({ours: {}, others: [], firewall: null};
    $p.metadata as $m | $p.spec as $spec | $m.name as $name | ($m | has("namespace") | not) as $g
    | ($name | ltrimstr("default.")) as $short
    | if $g and ($PARTS | has($name)) and $spec.tier == $TIER then
        .ours[$name] = $spec
        | if $part == "edge" and ($spec | of_the_part($name) | not)
          then .others += ["(global)/\($name): not of the form the runner part gives it"] else . end
      elif ((if ($spec.types | truthy) then $spec.types elif ($spec.egress | truthy) then ["Egress"] else [] end) | has_item("Egress") | not)
           and $spec.tier != $TIER then .
      else
        (if $g and $short == "cluster-node-firewall" then $spec | why_not_the_firewall else null end) as $reason
        | if $g and $short == "cluster-node-firewall" and $reason == null then .firewall = ($spec | bare)
          else .others += ["\(if $m | has("namespace") then $m.namespace | pyrepr else "(global)" end)/\($short) order=\($spec.order | pyrepr) tier=\(if $spec | has("tier") then $spec.tier | pyrepr else "default" end)"
                           + (if $reason then ": \($reason)" else "" end)]
          end
      end)) as $calicostate
| $calicostate.ours as $ours | $calicostate.firewall as $firewall
| ($calicostate.others
   + [$adminnetworkpolicies[0].items[] | select(.spec.egress | truthy) | "adminnetworkpolicies/\(.metadata.name)"]
   + [$baselineadminnetworkpolicies[0].items[] | select(.spec.egress | truthy) | "baselineadminnetworkpolicies/\(.metadata.name)"]) as $others

# --- The part itself ------------------------------------------------------------------------------------
| def labels_of: # the labels as Calico v3.30 reads them: those of the object, then over them those of the
    # projectcalico.org/metadata annotation that calicoctl writes. Only an annotation in one narrow form that jq and
    # Calico read alike is judged: compact JSON exactly as jq writes it back (no escaped or repeated key), with only
    # name, namespace, uid, resourceVersion, generateName, creationTimestamp, generation, labels and annotations, each
    # in a form Calico decodes, and a lower-case "labels". Calico skips an endpoint whose annotation it cannot decode;
    # anything else, including forms Calico would read, is not judged. Labels in it are judged on
    # Calico v3.30 only, the version whose reading this is.
    .metadata.name as $outer_name | (.metadata.annotations // {}) as $notes
    | if ($notes | has("projectcalico.org/metadata") | not) then (.metadata.labels // {}) else
      $notes["projectcalico.org/metadata"] as $raw
      | (if ($raw | type) == "string" then ($raw | try fromjson catch null) else null end) as $meta
      | def textmap: type == "object" and all(.[]; type == "string");
      # a name in the annotation is the endpoint's name for Calico: one that is not the object's can stand for another
      if ($meta | type) != "object" or ($meta | tojson) != $raw
        or ((($meta.name // "") | tostring) != "" and $meta.name != $outer_name)
        or any($meta | to_entries[]; .key as $k | .value as $v
          | if ["name", "namespace", "uid", "resourceVersion", "generateName"] | index([$k]) then (["string", "null"] | index([$v | type]) | not)
            # a time Calico reads: null, or RFC 3339 in UTC to the second, a real date (written back the same)
            elif $k == "creationTimestamp" then ($v != null and (($v | type) != "string"
              or ($v | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$") | not)
              or (($v | try (strptime("%Y-%m-%dT%H:%M:%SZ") | mktime | todate) catch null) != $v)))
            # a count Calico reads into an int64: null, or an integer written as digits, within what jq holds exactly
            elif $k == "generation" then ($v != null and (($v | type) != "number" or ($v | tojson | test("^-?[0-9]{1,15}$") | not)))
            elif $k == "labels" or $k == "annotations" then ($v | textmap | not)
            else true end)
      then error("host endpoint \(.metadata.name): a projectcalico.org/metadata annotation in a form this check does not judge")
      elif ($meta.labels // {}) != {} and (($calicoversion[0].spec.calicoVersion // "") | test("^v3\\.30\\.") | not)
      then error("host endpoint \(.metadata.name): labels in the annotation, on a Calico other than v3.30")
      else (.metadata.labels // {}) + ($meta.labels // {}) end
    end;
  def selects($l): . as $sel
    | all(($sel.matchLabels // {}) | to_entries[]; $l[.key] == .value)
      and all(($sel.matchExpressions // [])[];
        .key as $k | ($l | has($k)) as $has | $l[$k] as $v | (.values // []) as $vals
        | if .operator == "In" then $has and ($vals | has_item($v))
          elif .operator == "NotIn" then $vals | has_item($v) | not
          elif .operator == "Exists" then $has
          elif .operator == "DoesNotExist" then $has | not
          else error("unknown operator \(.operator)") end);
  # Whether a pod that carries ORCE's label, whatever others its next version brings, could be selected:
  # only what the selector asks of that label itself can rule it out.
  def could_select: {matchLabels: ((.matchLabels // {}) | with_entries(select(.key == $orce_key))),
                     matchExpressions: [(.matchExpressions // [])[] | select(.key == $orce_key)]}
    | selects({($orce_key): $orce_value});
  ($env.RUNNER_NODE_CIDRS | words) as $node_cidrs
| (if $part == "runner" then
     ([{"action": "Deny", "destination": {"nets": [$env.RUNNER_CIDR]}}]
      + (if ($node_cidrs | length) > 0
         then [{"action": "Deny", "protocol": "TCP", "destination": {"nets": $node_cidrs, "ports": [$env.RUNNER_NODE_PORT | tonumber]}}]
         else [] end)) as $deny
     | def policy($selector): {"tier": $TIER, "order": 100, "selector": $selector, "types": ["Egress"], "egress": ($deny + [{"action": "Pass"}])};
       {($TIER): $own_tier,
        "ztd-egress.runner": policy("projectcalico.org/orchestrator == 'k8s' && !(projectcalico.org/namespace == '\($orce_ns)' && \($orce_key) == '\($orce_value)')")}
       + (if $env.HOST_ENDPOINTS == "yes" then {"ztd-egress.runner-hosts": policy("role == 'hostendpoint'")} else {} end)
   else
     {"xfsc-orce-no-zone-b-edge": {"podSelector": {"matchLabels": {($orce_key): $orce_value}}, "policyTypes": ["Egress"],
       "egress": [{"to": [{"ipBlock": {"cidr": "0.0.0.0/0", "except": [$env.ZONE_B_EDGE_CIDR]}}]}]}}
   end) as $wanted
| (if $part == "runner" then $ours + (if $tiermap | has($TIER) then {($TIER): $tiermap[$TIER]} else {} end)
   else [$networkpolicies[0].items[] | select(.metadata.name as $n | .metadata.namespace == $orce_ns and ($wanted | has($n)))
         | {key: .metadata.name, value: .spec}] | from_entries end) as $found

# --- Who can pass for ORCE ----------------------------------------------------------------------------------
# By creating a pod there, or a workload that does, or changing a pod's labels; by entering ORCE's own pod; or
# by taking any of these rights.
| ["pods", "deployments", "statefulsets", "daemonsets", "replicasets", "replicationcontrollers", "jobs", "cronjobs",
   "pods/exec", "pods/attach", "pods/ephemeralcontainers", "pods/*", "nodes/proxy", "nodes/*", "*", "*/exec", "*/attach",
   "*/ephemeralcontainers", "*/proxy", "*/*", "pods/portforward", "pods/proxy", "services/proxy", "*/portforward", "services/*"] as $pod_makers
| def meets($b): . - (. - $b) | length > 0;
  def grants: any((. // [])[]; ((.resources // []) | unique) as $r | ((.verbs // []) | unique) as $v
    | (($r | meets($pod_makers)) and ($v | meets(["create", "update", "patch", "*"])))
      # entering a pod through a get: the kubelet's proxy, and exec or attach where a WebSocket upgrade is a get
      or (($r | meets(["nodes/proxy", "nodes/*", "*/proxy", "pods/exec", "pods/attach", "pods/portforward", "pods/proxy", "services/proxy",
                      "pods/*", "services/*", "*/exec", "*/attach", "*/portforward", "*/*", "*"]))
          and ($v | meets(["get", "*"])))
      # taking an account's rights through a token made for it, or read from or put in a secret
      or (($r | meets(["serviceaccounts/token", "serviceaccounts/*", "*/token", "*/*", "*"])) and ($v | meets(["create", "*"])))
      or (($r | meets(["secrets", "*"])) and ($v | meets(["get", "list", "watch", "create", "*"])))
      or (($r | length) > 0 and ($v | meets(["impersonate", "bind", "escalate"]))));
  ($rbac[0].items + $clusterrbac[0].items) as $allrbac
| [$allrbac[] | select(.kind == "Role" or .kind == "ClusterRole") | select(.rules | grants) | [.kind, .metadata.name]] as $roles
| def granted: [.roleRef.kind, .roleRef.name] as $rr | $roles | has_item($rr);
  [$allrbac[] | select(.kind | endswith("Binding")) | select(granted) | (.subjects // [])[]
   | "\(.kind) \(if .namespace | truthy then .namespace + "/" else "" end)\(.name)"] | unique as $who
| [$who[] | select(startswith("ServiceAccount kube-system/") or . == "Group system:masters"
                   or . == "User system:kube-controller-manager" or . == "User system:kube-scheduler")] as $own
| def reach: # ORCE's accounts a binding names: as a ServiceAccount (without a namespace, in a RoleBinding, of the
    # binding's own namespace), as the user it authenticates as, or through a group every service account is in
    [.[] | select(.kind | endswith("Binding")) | select(granted)
    | (if .kind == "RoleBinding" then (.metadata.namespace // $orce_ns) else null end) as $home | (.subjects // [])[]
    | if .kind == "ServiceAccount" and (.namespace // $home) == $orce_ns then .name
      elif .kind == "User" and ((.name // "") | startswith("system:serviceaccount:\($orce_ns):")) then .name | ltrimstr("system:serviceaccount:\($orce_ns):")
      elif .kind == "Group" and (.name as $g | ["system:serviceaccounts", "system:serviceaccounts:\($orce_ns)", "system:authenticated"] | index([$g])) then $accounts[]
      else empty end] | unique;
  ($accounts - ($accounts - ($clusterrbac[0].items | reach))) as $wide
| ($accounts - ($accounts - ($rbac[0].items | reach))) as $near

# --- Its state -------------------------------------------------------------------------------------------
| (($wanted | keys) - ($found | keys)) as $missing
| [$found | to_entries[] | select(.key as $k | ($wanted | has($k) | not) or ((.value | bare) != ($wanted[$k] | bare))) | .key] | sort as $different

# --- The lines, in their order -------------------------------------------------------------------------------
| def gap($text): if $env.REHEARSAL == "1" then note($text) else line(false; $text) end; # a way to the runner left open
  (if $env.REHEARSAL == "1" then note("REHEARSAL=1: an address that is not public is accepted, and a way to the runner left open is only noted") else empty end),
  line($orce | length > 0; "ORCE's pods, by namespace and label: \($orce | join(", ") | or_none("none found"))"),
  line($orce_host | length == 0; "no pod of ORCE on the host network, where it is not told from the node"; $orce_host),
  line(($odd | length == 0) and ($tiermap | has("default")); "no tier but Calico's own" + (if $tiermap | has($TIER) then " and \($TIER)" else "" end); $odd),
  line($others | length == 0; "no other policy that Calico enforces on egress"; $others | sort),
  (if $firewall != null then
     def without_addresses: if type == "object"
       then with_entries(if .key == "nets" or .key == "notNets" then .value = "<\(.value | length) addresses>" else .value |= without_addresses end)
       else . end;
     note("cluster-node-firewall accepted: it selects host endpoints only, no pod or pod template carries \($ROLE | join("=")); "
          + "order=\($firewall.order | pyrepr), egress: \($firewall.egress | map(without_addresses | pyjson) | join("; "))")
   else empty end),
  (if $part == "runner" then
     ($hostendpoints[0].items) as $endpoints
     | (if $env.HOST_ENDPOINTS == "yes" then [$endpoints[] | select(labels_of[$ROLE[0]] == $ROLE[1]) | .spec.node] else [] end) as $covered
     | [$nodes[0].items[] | .metadata.name] | unique as $nodenames
     | line(($cani | words | last) == "yes"; "Calico \($calicoversion[0].spec.calicoVersion | pyrepr): its agent may read tiers"),
       (if $env.HOST_ENDPOINTS == "yes" then
          [$endpoints[] | select(labels_of[$ROLE[0]] != $ROLE[1]) | "\(.spec.node | pyrepr): \(.metadata.name) is without the label"] | sort as $bare_ones
          # Felix as it runs: one per calico-node pod, and the template the next ones are made from. Felix runs in
          # the container named calico-node, with what envFrom brings from kube-system's ConfigMaps, under env, which
          # wins over envFrom, the last of a name winning. What comes from a Secret, from a ConfigMap not there, or
          # from valueFrom is not known here.
          | ([$agent[0].spec.template.spec]
             + [$pods[0].items[] | select(.metadata.namespace == "kube-system"
                 and any((.metadata.ownerReferences // [])[]; .kind == "DaemonSet" and .name == "calico-node")) | .spec]) as $agent_specs
          | [$agent_specs[] | [(.containers // [])[] | select(.name == "calico-node")] as $felix_containers
             | if ($felix_containers | length) == 0 then {missing: true, opaque: [], vars: {}, mounts: []}
               else $felix_containers[]
               | [((.envFrom // [])[] as $from
                   | if ($from.configMapRef | type) == "object" then
                       ([$agentconfig[0].items[] | select(.metadata.name == $from.configMapRef.name)] | first) as $cm
                       | if $cm == null then
                           (if $from.configMapRef.optional == true then empty
                            else {opaque: "envFrom ConfigMap \($from.configMapRef.name), not there"} end)
                         else ($cm.data // {}) | to_entries[] | {name: (($from.prefix // "") + .key), value: .value} end
                     else {opaque: "envFrom \($from | keys | join(" ")), not read here"} end),
                  ((.env // [])[] | if .valueFrom != null then {name, unknown: true, from: .valueFrom} else {name, value: (.value // "")} end)]
                 as $entries
               | {missing: false, opaque: [$entries[] | select(.opaque != null) | .opaque],
                  vars: (reduce ($entries[] | select(.name != null)) as $e ({}; .[$e.name] = $e)), mounts: (.volumeMounts // [])}
               end] as $felix_envs
          # Traffic to a failsafe port leaves a node before any policy is read.
          # Calico's own are the control plane's; any other could be the runner's.
          | [53, 67, 179, 2379, 2380, 5473, 6443, 6666, 6667] as $usual
          | (([$felix[0].items[] | (.spec.failsafeOutboundHostPorts // [])[] | .port as $x | select($usual | has_item($x) | not) | $x | pyrepr])
             + [$felix_envs[] | (.vars | keys[] | select(ascii_upcase == "FELIX_FAILSAFEOUTBOUNDHOSTPORTS")), .opaque[]])
            | unique as $safe
          # Settings by which a host endpoint governs nothing on the way out: an interface Felix leaves out or takes
          # for a pod's, eBPF (which acts only on its data interfaces), chains appended after rules of the node's own,
          # a hostname that picks another node's endpoints (calico-node gives Felix its NODENAME, which must be the
          # pod's own node), and a felix.cfg mounted for Felix to read. Calico's default passes, and an empty value is
          # no value, so the FelixConfigurations decide. Interface names are compared as written; Felix reads its own
          # words (true, false, insert) in any case.
          | [{key: "interfaceExclude", usual: ["kube-ipvs0"], fold: false}, {key: "interfacePrefix", usual: ["cali"], fold: false},
             {key: "bpfEnabled", usual: ["false"], fold: true}, {key: "chainInsertMode", usual: ["insert"], fold: true},
             {key: "felixHostname", usual: [], fold: false}] as $settings
          | ([$settings[] as $s | ("FELIX_" + ($s.key | ascii_upcase)) as $var | $felix_envs[] as $fe
              | [$fe.vars | to_entries[] | select(.key | ascii_upcase == $var) | .value] as $set
              | if any($set[]; .unknown) then "\($var) from elsewhere"
                # Felix takes the names in any case, and which of two spellings comes last is not known here: the
                # FelixConfigurations decide too unless one spelling with a value is all there is.
                else
                  ($set[] | select(.value != "" and ((.value | if $s.fold then ascii_downcase else . end) as $v | $s.usual | has_item($v) | not))
                   | "\(.name) \(.value | pyrepr)"),
                  (if ($set | length) == 1 and $set[0].value != "" then empty
                   else $felix[0].items[] | select(.spec | has($s.key))
                      | select((.spec[$s.key] | tostring | if $s.fold then ascii_downcase else . end) as $v | $v != "" and ($s.usual | has_item($v) | not))
                      | "\(.metadata.name): \($s.key) \(.spec[$s.key] | pyrepr)" end) end]
             # Felix reads the cluster the check reads only with the Kubernetes datastore, and takes etcdv3 when none
             # is named: every spelling given must say kubernetes, and one must.
             + [$felix_envs[] | select(.missing | not)
                | [.vars | to_entries[] | select(.key == "DATASTORE_TYPE" or .key == "CALICO_DATASTORE_TYPE"
                    or (.key | ascii_upcase == "FELIX_DATASTORETYPE")) | .value] as $store
                | ($store[] | select(.unknown or (.value != "" and .value != "kubernetes"))
                   | "\(.name) \(if .unknown then "from elsewhere" else .value | pyrepr end), a datastore other than the cluster read here"),
                  (if any($store[]; .value == "kubernetes") then empty
                   else "no datastore named, where Felix takes etcdv3 and not the cluster read here" end)]
             # nor with an etcd named, which libcalico takes when no datastore is, nor through another way to an API server
             + [$felix_envs[] | .vars | to_entries[]
                | select(.key as $k | (["ETCD_ENDPOINTS", "CALICO_ETCD_ENDPOINTS", "ETCD_AUTHORITY", "CALICO_ETCD_AUTHORITY", "ETCD_DISCOVERY_SRV",
                           "CALICO_ETCD_DISCOVERY_SRV", "KUBECONFIG", "CALICO_KUBECONFIG", "K8S_API_ENDPOINT", "CALICO_K8S_API_ENDPOINT"] | has_item($k))
                    or (["FELIX_ETCDENDPOINTS", "FELIX_ETCDADDR"] | has_item($k | ascii_upcase)))
                | .value | select(.unknown or .value != "")
                | "\(.name), another place than the cluster read here, where Felix could read its policies"]
             + [$felix_envs[] | select(.missing) | "calico-node without a container named calico-node"]
             + [$felix_envs[] | .opaque[]]
             + [$felix_envs[] | .vars.NODENAME // empty
                | select(if .unknown then .from.fieldRef.fieldPath != "spec.nodeName" else .value != "" end)
                | "NODENAME \(if .unknown then "from elsewhere" else .value | pyrepr end), the hostname Felix takes"]
             + [$felix_envs[] | .mounts[] | select((.mountPath | tostring | split("/") | map(select(. != "" and . != "."))) as $p
                 | ($p | has_item("..")) or ([[], ["etc"], ["etc", "calico"], ["etc", "calico", "felix.cfg"], ["root"], ["root", ".kube"],
                     ["root", ".kube", "config"]] | has_item($p)))
                | "a mount at \(.mountPath), where Felix reads felix.cfg or a kubeconfig"])
            | unique as $moved
          | line($bare_ones | length == 0; "no host endpoint outside that policy"; $bare_ones),
            line($safe | length == 0; "no failsafe port beyond Calico's own, by which the nodes could pass"; $safe),
            line($moved | length == 0; "no Felix setting by which a host endpoint would govern nothing "
                 + "(interfaceExclude, interfacePrefix, bpfEnabled, chainInsertMode, felixHostname, NODENAME, the datastore, felix.cfg, "
                 + "a kubeconfig, another etcd or API server)"; $moved),
            # Calico's optional kubernetes-services-endpoint ConfigMap tells Felix where the API server is: named, not judged.
            ([$felix_envs[] | .vars | keys[] | select(. == "KUBERNETES_SERVICE_HOST" or . == "KUBERNETES_SERVICE_PORT")] | unique) as $apiserver
            | (if ($apiserver | length) > 0
               then note("calico-node is told where the API server is (\($apiserver | join(", "))): it must be this cluster's") else empty end),
            note("the interfaces it holds on: "
                 + ([$endpoints[] | "\(.spec.node | pyrepr) \(if .spec | has("interfaceName") then .spec.interfaceName | pyrepr else "by address" end)"] | sort | join(", "))
                 + "; the way to the runner must be one of them"),
            line($firewall != null and (($nodenames - $covered) | length == 0); "every node is a host endpoint that cluster-node-firewall governs";
                 ($nodenames - $covered | sort) + (if $firewall == null then ["cluster-node-firewall is not there, or not accepted"] else [] end))
        else
          gap("HOST_ENDPOINTS=no: the nodes and their \($host | length) host-network pods still reach the runner: \($host | sort | join(", ") | or_none("none"))")
        end),
       (if ($node_cidrs | length) == 0 then gap("no node of zone A given: the runner's NodePort there is not refused")
        else note("nodes of zone A given: \($node_cidrs | unique | length). Zone A is not read here: that these are all of them, the operator confirms") end),
       ([$networkpolicies[0].items[] | select((.spec.policyTypes // []) | has_item("Egress")) | .metadata.namespace] | unique) as $closed
       | note("\($closed | length) of \($namespaces[0].items | length) namespaces hold egress NetworkPolicies, which keep deciding there: "
              + ($closed | join(", ") | or_none("none")))
   else
     [$networkpolicies[0].items[] | select(.metadata.name as $n | .metadata.namespace == $orce_ns and ($wanted | has($n) | not))
      | select((.spec.policyTypes // []) | has_item("Egress"))
      | .metadata.name as $n | (.spec.podSelector // {}) as $sel
      | if any($labels[]; . as $l | $sel | selects($l)) then "\($n): selects them now"
        elif ($sel | could_select) then "\($n): could select ORCE's later pods, by labels that are not ORCE_LABEL"
        else empty end] | sort as $adding
     | line($adding | length == 0; "no other egress policy for ORCE's pods: what it allows would add to this one, and this one would cancel what it denies"; $adding)
   end),
  note("can create, relabel or enter pods in \($orce_ns), or take that right, and so pass for ORCE: "
       + "\($who - $own | sort | join(", ") | or_none("nobody else")) (and \($own | length) of the control plane's own)"),
  (if ($wide | length) > 0 then
     note("ORCE's own account (\($wide | join(", "))) can create or enter pods in every namespace: what runs in ORCE can go around this part")
   elif ($near | length) > 0 then
     note("ORCE's own account (\($near | join(", "))) can create or enter pods in \($orce_ns): what runs in ORCE can go around this part")
   else empty end),
  (if $phase == "installed" then
     line(($missing | length == 0) and ($different | length == 0); "the whole part is installed, as these values render it";
          [$missing[] | "\(.): not there"] + [$different[] | "\(.): not as rendered"])
   elif ($different | length) > 0 then
     line(false; "what is installed of this part is what these values render: withdraw it first"; [$different[] | "\(.): not as rendered"])
   elif ($found | length) == 0 then note("nothing of this part is installed")
   elif ($missing | length) > 0 and $phase == "before" then
     line(false; "the part is installed whole or not at all: apply completes it, withdraw removes it"; [$missing[] | "\(.): not there"])
   elif ($missing | length) > 0 then note("partly installed, to be completed: " + ([$missing[] | "\(.) is not there"] | join(", ")))
   else note("the whole part is installed already, as these values render it") end)
) end
JQ
)"

case "$mode" in
  check) check before; exit ;;
  check-installed) check installed; exit ;;
esac

# apply
[ "$part" = edge ] || need_calicoctl
# What this run creates carries an id that no other run has.
stamp=ztd.facis.io/apply-run run="$(od -An -N16 -tx1 /dev/urandom | tr -d '[:space:]')" || run=""
[[ "$run" =~ ^[${digit}abcdef]{32}$ ]] || die "no random id for this run from /dev/urandom"
echo "== check"
check apply || { echo "FAIL  nothing was written"; exit 1; }
echo "== apply"
# One file per object of the rendering, with the id, named <kind>_<name>.yaml as the loop below expects.
awk -v dir="$work" -v id="  annotations: {\"$stamp\": \"$run\"}" '
  function flush() { if (doc != "") { file = dir "/" tolower(kind) "_" name ".yaml"; print doc > file; close(file) } doc = kind = name = "" }
  $0 == "---" { flush(); next }
  kind == "" && /^kind: [^[:space:]]+$/ { kind = substr($0, 7) }
  name == "" && /^  name: [^[:space:]]+$/ { name = substr($0, 9); $0 = $0 "\n" id }
  { doc = doc == "" ? $0 : doc "\n" $0 }
  END { flush() }' "$work/render.yaml"
# author <kind/name>: prints the UID and the resourceVersion of the object when this run created it, "changed ..." when
# it was changed since, "other" when this run did not create it, nothing when it is not there; fails when that cannot
# be read
author() {
  local object
  object="$(there "$1" json)" || return 1
  [ -n "$object" ] || return 0
  # calicoctl keeps an object's annotations inside one of the stored object's. Each change but one to the metadata
  # raises the generation, which is 1 at the creation.
  jq -er --arg part "$part" --arg stamp "$stamp" --arg run "$run" '
    (.metadata.annotations // {}) as $notes
    | (if $part == "edge" then $notes else $notes["projectcalico.org/metadata"] // "{}" | fromjson | .annotations // {} end) as $notes
    | if $notes[$stamp] != $run then "other"
      elif .metadata.generation != 1 then "changed (generation \(.metadata.generation))"
      else .metadata | [.uid, .resourceVersion] | select(all(.[]; type == "string" and . != "")) | join(" ") end' <<<"$object"
}
erase() { # erase <kind/name> <UID> <resourceVersion>: deletes the object only while it is the one with both
  local path=/apis/crd.projectcalico.org/v1
  case "$1" in
    tier/*) path+=/tiers ;;
    globalnetworkpolicy/*) path+=/globalnetworkpolicies ;;
    networkpolicy/*) path="/apis/networking.k8s.io/v1/namespaces/$ORCE_NAMESPACE/networkpolicies" ;;
  esac
  jq -cn --arg uid "$2" --arg version "$3" '{kind: "DeleteOptions", apiVersion: "v1", preconditions: {uid: $uid, resourceVersion: $version}}' |
    k delete --raw "$path/${1#*/}" -f - >/dev/null
}
# From the first write to the end, all that is said goes through say: to the run's own output, whatever the command that
# a signal interrupts had it redirected to, or to its error output when nobody reads the first any more.
say() { put "$1" 3 4; }
asks() { "$@" || "$@" || "$@"; }   # a TERM sent to the whole process group ends kubectl, though undo ignores it
written=() pending=""
# undo <why>: removes what this run created, the last first, and ends the run. It goes by what the cluster holds, never
# by how a write ended, and stops at the first object whose author it cannot tell, or that is not as this run wrote it.
undo() {
  local i object is now others left why try late=""
  trap '' INT TERM HUP
  limit=(--request-timeout=10s)
  say "FAIL  $1: undoing what this run created. INT, TERM and HUP are ignored until that ends; it gives up on a cluster that does not answer"
  for ((i = ${#written[@]} - 1; i >= 0; i--)); do
    object="${written[$i]}" left="${written[*]:0:i}" others=""
    for try in 1 2 3 4; do   # a write without an answer may take a moment to arrive
      is="$(asks author "$object")" || is=unread
      [ -z "$is" ] && [ "$object" = "$pending" ] && [ "$try" -lt 4 ] || break
      sleep 2
    done
    if [ -z "$is" ]; then
      [ "$object" != "$pending" ] || { late="$object"; say "FAIL  $object is not there, but unless the cluster refused it above, its write may still arrive after this run: look again later with check $part, which says what of the part is there"; }
      continue
    elif [ "$is" = unread ]; then why="$object could not be read, so whether this run created it is not known"
    elif [ "$is" = other ]; then why="$object is there, and this run did not create it"
    elif [ "${is%% *}" = changed ]; then why="$object was $is after this run created it" left="${left:+$left }$object"
    elif [ "$object" = tier/ztd-egress ] && ! others="$(asks in_tier)"; then why="what else $object holds could not be read" left="$object"
    elif [ -n "$others" ]; then why="$object holds policies that are not of this run: ${others% }" left="$object"
    else
      for try in 1 2 3; do
        erase "$object" "${is% *}" "${is#* }" || true   # whether it went is read, not taken from the answer
        now="$(asks author "$object")" || now=unread
        [ "$now" = "$is" ] || break
      done
      case "$now" in
        "") say "note  $object removed again${late:+, though $late may still arrive, then without it}"
          [ "$object" = tier/ztd-egress ] || continue
          others="$(asks in_tier)" || { say "FAIL  whether a policy was added to $object before it was removed could not be read: look for one"; continue; }
          [ -z "$others" ] || say "FAIL  policies were added to $object before it was removed, and are there without their tier: ${others% }. Reconcile them by hand"
          continue ;;
        unread) why="$object could not be read after its deletion" ;;
        other) why="$object is there again, and this run did not create it" ;;
        "$is") why="$object could not be removed again" left="${left:+$left }$object" ;;
        *) why="$object was changed just before its deletion, and stays" left="${left:+$left }$object" ;;
      esac
    fi
    say "FAIL  $why. Nothing more was deleted: reconcile it by hand. Created by this run and left: ${left:-nothing}"
    say "      look at who created what is there first: withdraw removes by name, whoever created it"
    exit 1
  done
  say "note  nothing else that this run created is left"
  exit 1
}
# Nobody reading the output is no reason to stop half way: the part is finished, or undone, as with a reader.
trap '' PIPE
trap 'undo interrupted' INT TERM HUP
for object in "${objects[@]}"; do
  file="$work/${object%%/*}_${object#*/}.yaml"
  [ -f "$file" ] || continue
  found="$(there "$object")" || undo "$object could not be read"
  if [ -n "$found" ]; then say "note  $object is there already, and is not written"; continue; fi
  written+=("$object") pending="$object"   # before the write: one that fails may still have arrived
  if [ "$part" = edge ]; then k create -f "$file" >/dev/null; else calico create -f "$file" >/dev/null; fi || undo "$object was not written"
  pending=""
  say "ok    $object written"
done
say "== check-installed"
held=yes; report="$(check installed)" || held=no
trap '' INT TERM HUP   # the part is whole and judged: nothing is left to undo
say "$report"
[ "$held" = yes ] || {
  say "FAIL  written, but the check after it does not hold: look at the line above, and at who created what is there before a withdraw, which removes by name"; exit 1; }
