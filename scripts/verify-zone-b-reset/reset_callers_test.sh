#!/usr/bin/env bash
# The cases of reset_callers.sh that its rehearsal does not have: no cluster, kubectl's answers are given.
#
# A stand-in kubectl on PATH answers from the files of one case: the pods (one pod as Istio's injection
# template leaves it, unless the case gives others), the AuthorizationPolicies of ns and of the root
# namespace, the mesh configuration for any ConfigMap asked for, nothing for the rest; a word given as
# broken makes every call that has it fail. Each case is written with jq: pod, allow and to below build
# the objects.
#
#   scripts/verify-zone-b-reset/reset_callers_test.sh
#
# Needs bash (the 3.2 of macOS is enough) and jq. Exit status: 0 when every check passes, else 1.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "${work:?}"' EXIT
mkdir -p "$work/bin"
cat >"$work/bin/kubectl" <<'SH'
#!/usr/bin/env bash
# kubectl --context c get <what> [-n NS] ... -o json, or api-resources, from the files in $CASE
set -euo pipefail
if [ -f "$CASE/broken" ]; then
  for word in "$@"; do [ "$word" = "$(cat "$CASE/broken")" ] && { echo forbidden >&2; exit 1; }; done
fi
[ "${1:-}" = --context ] || { echo "kubectl stand-in: no --context" >&2; exit 1; }
case "${3:-}" in
  api-resources) exit 0 ;;
  get) ;;
  *) echo "kubectl stand-in: only get and api-resources" >&2; exit 1 ;;
esac
what=$4 ns=''
[ "$what" = configmap ] && exec jq -n --rawfile mesh "$CASE/mesh" '{data: {mesh: $mesh}}'
shift 4
while [ $# -gt 0 ]; do [ "$1" = -n ] && ns=$2; shift; done
case "$what" in
  pods) cat "$CASE/pods.json" ;;
  authorizationpolicies.security.istio.io) if [ -f "$CASE/policies@$ns.json" ]; then cat "$CASE/policies@$ns.json"; else echo '{"items": []}'; fi ;;
  *) echo '{"items": []}' ;;
esac
SH
chmod +x "$work/bin/kubectl"
export PATH="$work/bin:$PATH"

# The objects of a case, in jq.
read -r -d '' builders <<'JQ' || true
def LABELS: {"app.kubernetes.io/name": "svc"};
def NOTES: {"istio.io/rev": "default"};
def MODE: "sidecar.istio.io/interceptionMode";
def INCLUDE: "traffic.sidecar.istio.io/includeInboundPorts";
def EXCLUDE: "traffic.sidecar.istio.io/excludeInboundPorts";
def INTERFACES: ["traffic.sidecar.istio.io/excludeInterfaces", "traffic.sidecar.istio.io/kubevirtInterfaces", "istio.io/reroute-virtual-interfaces"];
def CNI: NOTES + {(MODE): "REDIRECT", (INCLUDE): "*", (EXCLUDE): "15020"};
def CHECKS: ["--run-validation", "--skip-rule-apply"];
# A pod as Istio's injection template leaves it. Of $o: name, labels, notes (the annotations), init (the init
# container's name), ports, flags (its arguments changed, null drops one), extra (arguments added),
# container (its fields replaced), spec (the pod's fields replaced).
def pod($o): ({"-p": "15001", "-z": "15006", "-u": "1337", "-m": "REDIRECT", "-i": "*", "-x": "", "-b": "*", "-d": "15090,15021,15020"} + ($o.flags // {})) as $args |
  ($o.init // "istio-init") as $init |
  {metadata: {name: ($o.name // "svc-1"), labels: ($o.labels // LABELS), annotations: (if $o.notes == null then NOTES else $o.notes end)},
   spec: ({containers: [{name: "app", ports: [($o.ports // [8080])[] | {containerPort: .}]}],
           initContainers: [({name: $init, args: (["istio-iptables"] + [$args | to_entries[] | select(.value != null) | .key, .value]
                              + ["--log_output_level=default:info"] + (if $init == "istio-validation" then CHECKS else [] end) + ($o.extra // []))}
                             + ($o.container // {})),
                            {name: "istio-proxy", ports: [{containerPort: 15090}]}]} + ($o.spec // {}))};
def pod: pod({});
def with_name($n): .metadata.name = $n;
def allow($rules; $o): {metadata: {name: "p", annotations: ($o.notes // {})}, spec: ({rules: $rules} + ($o.spec // {}))};
def allow($rules): allow($rules; {});
def to($operation): {from: [{source: {principals: ["td/ns/a/sa/b"]}}], to: [{operation: $operation}]};
def CLOSED: allow([to({paths: ["/demo"]})]);
JQ
MESH=$'trustDomain: "td"\nrootNamespace: "istio-system"\ndefaultConfig: {}\n'
ROUTER=--router-refuses-other-spellings

# run <policies> [pods=<jq>] [root=<jq>] [root_name=<name>] [mesh=<text>] [broken=<word>] [-- <options>...]
# Runs the check with --closed on one case; status and output (stdout and stderr) are left in $status and $output.
run() {
  local policies=$1 pods='[pod]' root='[]' root_name=istio-system mesh=$MESH broken=''
  shift
  while [ $# -gt 0 ] && [ "$1" != -- ]; do
    case "$1" in
      pods=*) pods=${1#pods=} ;; root=*) root=${1#root=} ;; root_name=*) root_name=${1#root_name=} ;;
      mesh=*) mesh=${1#mesh=} ;; broken=*) broken=${1#broken=} ;;
      *) echo "run: $1 is not known" >&2; exit 1 ;;
    esac
    shift
  done
  [ "${1:-}" != -- ] || shift
  local case="$work/case"
  rm -rf -- "${case:?}"; mkdir "$case"
  jq -n "$builders {items: $pods}" >"$case/pods.json"
  jq -n "$builders {items: $policies}" >"$case/policies@ns.json"
  [ "$root_name" = ns ] || jq -n "$builders {items: $root}" >"$case/policies@$root_name.json"
  printf '%s' "$mesh" >"$case/mesh"
  [ -z "$broken" ] || printf '%s' "$broken" >"$case/broken"
  runs=$((runs + 1)) status=0
  output="$(CASE="$case" "$here/reset_callers.sh" --context c --namespace ns --name svc --closed "$@" 2>&1)" || status=$?
}

runs=0 checks=0 failures=0 test=''
ok() { checks=$((checks + 1)); echo "ok    $test: $1"; }
fail() { checks=$((checks + 1)); failures=$((failures + 1)); echo "FAIL  $test: $1"; printf '%s\n' "$output" | sed 's/^/      | /'; }
# status_is <wanted> <what>: the last run's exit status
status_is() { if [ "$status" = "$1" ]; then ok "$2: exit $1"; else fail "$2: exit $status, expected $1"; fi; }
# says <extended regex> <what>: a line of the last run's output matches
says() { if grep -Eq -- "$1" <<<"$output"; then ok "$2: says $1"; else fail "$2: does not say $1"; fi; }
# says_not <fixed text> <what>
says_not() { if grep -Fq -- "$1" <<<"$output"; then fail "$2: says $1"; else ok "$2: does not say $1"; fi; }
# unknown <word> <run arguments...>: exit 1, and an UNKNOWN line with the word
unknown() {
  local word=$1; shift
  run "$@"
  if [ "$status" = 1 ] && grep -Eq -- "UNKNOWN .*$word" <<<"$output"; then ok "UNKNOWN .*$word"; else fail "exit $status, expected 1 with UNKNOWN .*$word"; fi
}
# same_as <what> <run arguments...>: the last run, and this one, give the same status and output
same_as() {
  local was_status=$status was_output=$output what=$1; shift
  run "$@"
  if [ "$status" = "$was_status" ] && [ "$output" = "$was_output" ]; then ok "$what: the same answer"; else fail "$what: exit $status, not the answer of the case it is compared with (exit $was_status)"; fi
}

test_closed() {
  local rule
  for rule in 'to({paths: ["/demo"]})' 'to({methods: ["GET"]})' 'to({ports: ["9090"]})' 'to({methods: ["get"]})'; do
    run "[allow([$rule])]"; status_is 0 "$rule"
  done
  # A closed answer says that a connection opened before keeps its rules; the last line stays as it was.
  says "^  note     a connection opened before a policy changed keeps the rules it was opened under until the workload restarts$" "a closed answer"
  says "^admitted by the mesh: nobody$" "a closed answer"
}

test_open() {
  local rule
  for rule in '{}' '{from: [{source: {}}]}' 'to({})' 'to({paths: ["/*"]})' 'to({paths: ["*"]})' 'to({paths: ["*set"]})' 'to({paths: ["/{*}"]})' \
      'to({methods: ["P*"]})' 'to({methods: ["post"]})' 'to({methods: ["p*"]})' 'to({notMethods: ["post"]})' 'to({notPaths: ["/demo"]})' \
      '{to: [{operation: {paths: ["/demo"]}}, {operation: {paths: ["/reset"]}}]}'; do
    run "[allow([$rule])]"; status_is 1 "$rule"
  done
  says_not "keeps the rules it was opened under" "an open answer"
}

test_what_only_leaves_the_call_out() {
  local rule
  for rule in 'to({notPaths: ["/reset", "/reset/*"]})' 'to({paths: ["/*"], notPaths: ["/reset"]})' 'to({notMethods: ["POST"]})' 'to({paths: ["//*"]})' \
      '{to: [{operation: {paths: ["/demo"]}}, {operation: {notPaths: ["/reset"]}}]}'; do
    unknown "ns/p keeps .*//reset" "[allow([$rule])]"
    run "[allow([$rule])]" -- "$ROUTER"
    status_is 0 "$rule with $ROUTER"
    says "note .*rests on its router, stated to refuse them" "$rule with $ROUTER"
    says "nobody \(and see note\)" "$rule with $ROUTER"
  done
  # What it lists leaves every spelling out.
  for rule in 'to({paths: ["/demo"], notPaths: ["/reset"]})' 'to({methods: ["GET"], notPaths: ["/reset"]})' 'to({ports: ["9090"], notPaths: ["/reset"]})'; do
    run "[allow([$rule])]"; same_as "$rule" '[CLOSED]'
  done
  run '[allow([to({paths: ["/reset"]})])]' -- "$ROUTER"; status_is 1 "/reset admitted, with $ROUTER"
}

test_a_condition_counts_as_admitting() {
  run '[allow([to({paths: ["/reset"]}) + {when: [{key: "source.ip", values: ["192.0.2.1"]}]}])]'
  status_is 1 "a rule with a condition"
  says "source\.ip" "a rule with a condition"
}

test_what_is_not_judged_is_not_closed() {
  unknown targetRefs '[allow([to({paths: ["/demo"]})]; {spec: {targetRefs: [{kind: "Service", name: "svc"}]}})]'
  unknown CUSTOM '[CLOSED, allow([]; {spec: {action: "CUSTOM"}})]'
  unknown "not known" '[CLOSED, allow([]; {spec: {action: "LATER"}})]'
  unknown "admits anybody" '[]'
  unknown "admits anybody" '[allow([]; {spec: {action: "DENY"}})]'
}

test_a_port_that_the_sidecar_takes() {
  local good
  for good in 'pod' 'pod({flags: {"-b": "8080,9090"}})' 'pod({flags: {"-m": "TPROXY"}})' 'pod({flags: {"-d": ""}})' \
      'pod({extra: ["--force-apply", "--native-nftables", "--log_as_json"]})' 'pod({flags: {"-q": "", "-o": "443"}})' \
      'pod({init: "istio-validation", notes: CNI})' 'pod({init: "istio-validation", notes: (CNI + {(INCLUDE): "9090, 8080"})})'; do
    run '[CLOSED]' "pods=[$good]"; same_as "$good" '[CLOSED]' 'pods=[pod]'
  done
  run '[CLOSED]'; status_is 0 "the pod as injected"
}

test_a_port_that_the_sidecar_may_not_take() {
  local cases=(
    "no sidecar" 'pod({spec: {initContainers: []}})'
    "no istio-init" 'pod({spec: {initContainers: [{name: "istio-proxy"}]}})'
    "host network" 'pod({spec: {hostNetwork: true}})'
    "istio-init -d" 'pod({flags: {"-d": "15090,8080"}})' "istio-init -d" 'pod({flags: {"-d": "8000:9000"}})' "istio-init -d" 'pod({flags: {"-d": null}})'
    "istio-init -b" 'pod({flags: {"-b": ""}})' "istio-init -b" 'pod({flags: {"-b": "9090"}})' "istio-init -b" 'pod({flags: {"-b": null}})'
    "istio-init -m" 'pod({flags: {"-m": "NONE"}})' "istio-init -c" 'pod({flags: {"-c": "eth1"}})' "istio-init -k" 'pod({flags: {"-k": "net1"}})'
    'istio-init "--istio-exclude-interfaces"' 'pod({extra: ["--istio-exclude-interfaces", "eth0"]})'
    'istio-init "--istio-local-exclude-ports=8080"' 'pod({extra: ["--istio-local-exclude-ports=8080"]})'
    'istio-init "-d=8080"' 'pod({extra: ["-d=8080"]})' 'istio-init "--dry-run"' 'pod({extra: ["--dry-run"]})'
    'istio-init "-b"' 'pod({extra: ["-b"]})' "istio-init -d twice" 'pod({extra: ["-d", "15020"]})'
    "istio-init with --skip-rule-apply" 'pod({extra: ["--skip-rule-apply"]})' "istio-init -z" 'pod({flags: {"-z": "15001"}})'
    "own command" 'pod({container: {command: ["true"]}})' "own env" 'pod({container: {env: [{name: "DRY_RUN", value: "true"}]}})'
    "something else" 'pod({container: {args: ["sleep", "1"]}})'
    "istio-validation with no check" 'pod({init: "istio-validation", notes: CNI, container: {args: pod.spec.initContainers[0].args}})'
    "no .*includeInboundPorts" 'pod({init: "istio-validation"})'
    "excludeInboundPorts" 'pod({notes: (NOTES + {(EXCLUDE): "8080"})})'
    "excludeInboundPorts" 'pod({init: "istio-validation", notes: (CNI + {(EXCLUDE): "15020,8080"})})'
    "includeInboundPorts" 'pod({init: "istio-validation", notes: (CNI + {(INCLUDE): ""})})'
    "includeInboundPorts" 'pod({init: "istio-validation", notes: (CNI + {(INCLUDE): "9090"})})'
    "interceptionMode" 'pod({init: "istio-validation", notes: (CNI + {(MODE): "NONE"})})'
    "${INTERFACES[0]}" "pod({init: \"istio-validation\", notes: (CNI + {\"${INTERFACES[0]}\": \"eth1\"})})"
    "${INTERFACES[1]}" "pod({init: \"istio-validation\", notes: (CNI + {\"${INTERFACES[1]}\": \"eth1\"})})"
    "${INTERFACES[2]}" "pod({init: \"istio-validation\", notes: (CNI + {\"${INTERFACES[2]}\": \"eth1\"})})"
  )
  local i
  for ((i = 0; i < ${#cases[@]}; i += 2)); do
    unknown "${cases[i]}" '[CLOSED]' "pods=[${cases[i + 1]}]"
    unknown "pod svc-2 .*${cases[i]}" '[CLOSED]' "pods=[pod, (${cases[i + 1]} | with_name(\"svc-2\"))]"
  done
}
INTERFACES=(traffic.sidecar.istio.io/excludeInterfaces traffic.sidecar.istio.io/kubevirtInterfaces istio.io/reroute-virtual-interfaces)

test_a_port_that_the_pod_does_not_declare() {
  unknown "declare port 8080" '[CLOSED]' 'pods=[pod({ports: []})]'
  unknown "declare port 9090" '[CLOSED]' -- --port 9090
  unknown "declare port 15090" '[CLOSED]' -- --port 15090
}

test_other_ports_are_named() {
  run '[CLOSED]' 'pods=[pod({ports: [8080, 9090]})]'
  status_is 0 "two ports"
  says "note     the pods also declare port 9090: only 8080 was judged" "two ports"
  run '[CLOSED]'
  says_not "also declare" "one port"
}

test_each_pod_needs_an_allow_policy() {
  local pods='pods=[pod({labels: (LABELS + {track: "old"})}), pod({name: "svc-2", labels: (LABELS + {track: "new"})})]'
  local old='allow([to({paths: ["/demo"]})]; {spec: {selector: {matchLabels: {track: "old"}}}})'
  unknown "pod svc-2: the mesh admits anybody" "[$old]" "$pods"
  run "[$old, allow([]; {spec: {selector: {matchLabels: {track: \"new\"}}}})]" "$pods"
  status_is 0 "each pod with its ALLOW policy"
}

test_a_dry_run_enforces_nothing() {
  local value
  for value in true True 1; do
    unknown "admits anybody" "[allow([to({paths: [\"/demo\"]})]; {notes: {\"istio.io/dry-run\": \"$value\"}})]"
  done
  run '[CLOSED, allow([{}]; {notes: {"istio.io/dry-run": "true"}})]'; status_is 0 "an open policy in a dry run"
  run '[allow([{}]; {notes: {"istio.io/dry-run": "false"}})]'; status_is 1 "an open policy, dry-run false"
  unknown dry-run '[CLOSED, allow([]; {notes: {"istio.io/dry-run": "yes"}})]'
}

test_the_root_namespace() {
  run '[CLOSED]' 'root=[allow([to({paths: ["/reset"]})])]'
  status_is 1 "an open policy in the root namespace"
  says "istio-system/p: admits td/ns/a/sa/b" "an open policy in the root namespace"
  run '[]' 'root=[allow([])]'; status_is 0 "the root namespace's default deny"   # the only ALLOW policy there
  local elsewhere=('root=[allow([to({paths: ["/reset"]})])]' root_name=mesh-root)
  run '[CLOSED]' "mesh=rootNamespace: mesh-root"$'\n' "${elsewhere[@]}"
  says "mesh-root/p: admits td/ns/a/sa/b" "the root namespace of the mesh configuration"
  run '[CLOSED]' broken=configmap "${elsewhere[@]}" -- --root-namespace mesh-root
  says "mesh-root/p: admits td/ns/a/sa/b" "the root namespace given"
  unknown "mesh configuration was not read" '[CLOSED]' broken=configmap -- --root-namespace istio-system
  run '[CLOSED]' -- --root-namespace istio-system; status_is 0 "the root namespace given, as the mesh has it"
}

test_a_root_namespace_that_is_not_established() {
  unknown "root namespace" '[CLOSED]' broken=configmap
  unknown "root namespace" '[CLOSED]' mesh=
  unknown "root namespace" '[CLOSED]' "mesh=defaultConfig:"$'\n'"  rootNamespace: istio-system"$'\n'
  unknown "root namespace" '[CLOSED]' "mesh=rootNamespace: a"$'\n'"rootNamespace: b"$'\n'
  unknown "root namespace istio-system, not other" '[CLOSED]' -- --root-namespace other
  local form
  # The last two: a value that goes on past ASCII (BASE and a circled digit), a key after a combining accent.
  for form in $'\n  normalization: NONE' $'\n  normalization: LATER' ' {"normalization": "NONE"}' ' {}' \
      $'\n  normalization: BASE\xe2\x91\xa0' $'\n  normalization: BASE\n\xcc\x81normalization: NONE'; do
    unknown "path normalization" '[CLOSED]' "mesh=${MESH}pathNormalization:$form"$'\n'
  done
  run '[CLOSED]' "mesh=${MESH}pathNormalization:"$'\n'"  normalization: MERGE_SLASHES"$'\n'; status_is 0 "MERGE_SLASHES"
  unknown istio-canary '[CLOSED]' 'pods=[pod({notes: {"istio.io/rev": "canary"}})]' broken=istio-canary
  # A revision that is not a name is not shortened into another one: its mesh configuration is not known.
  local revision
  for revision in '"default\n"' '"\u0000"' '"canary\n"' '"default\u0000"' '"Canary"'; do
    unknown "revision .*not a name" '[CLOSED]' "pods=[pod({notes: {\"istio.io/rev\": $revision}})]"
  done
  # Path normalization in any other form than the plain block, or named elsewhere, a comment included.
  for form in $'pathNormalization:\n  normalization:\n    NONE\nfoo-normalization: BASE' \
      $'pathNormalization:\n  normalization:\n    NONE\n# normalization: BASE' \
      $'"pathN\\x6frmalization": {normalization: NONE}' $'pathNormalization:\n  normalization: BASE\n# pathNormalization: NONE' \
      $'? pathNormalization\n: {normalization: NONE}' $'pathNormalization:\n  normalization: !!str NONE' \
      $'pathNormalization:\n  normalization: >-\n    NONE' $'pathNormalization:\n  NORMALIZATION: BASE' \
      $'pathNormalization: {normalization: BASE}' $'path_normalization:\n  normalization: NONE'; do
    unknown "path normalization in a form not known" '[CLOSED]' "mesh=${MESH}$form"$'\n'
  done
  run '[CLOSED]' "mesh=${MESH}pathNormalization:"$'\n'"  normalization: BASE"$'\n'; status_is 0 "the plain block, BASE"
}

test_what_is_malformed_says_nothing() {
  local spec
  for spec in null '{rules: null}' '{rules: [null]}' '{rules: [{from: null}]}' '{rules: [{from: [null]}]}' '{rules: [{from: [{source: null}]}]}' \
      '{rules: [{to: null}]}' '{rules: [{to: [{operation: null}]}]}' '{rules: [{to: [{operation: {paths: null}}]}]}' \
      '{rules: [{to: [{operation: {paths: "/demo"}}]}]}' '{rules: [{to: [{operation: {ports: [8080]}}]}]}' '{rules: [{when: null}]}' \
      '{action: null}' '{selector: null}' '{selector: {matchLabels: null}}'; do
    run "[CLOSED, {metadata: {name: \"bad\"}, spec: $spec}]"
    status_is 2 "spec $spec"
    says "malformed: AuthorizationPolicy ns/bad" "spec $spec"
  done
  run '[CLOSED]' 'pods=[{metadata: {name: "svc-1"}, spec: {containers: null}}]'; status_is 2 "a pod without containers"
}

test_another_workloads_policy_is_left_out() {
  run '[allow([to({paths: ["/demo"]})]), allow([{}]; {spec: {selector: {matchLabels: {"app.kubernetes.io/name": "other"}}}})]'
  status_is 0 "another workload's open policy"
}

test_a_read_that_fails_says_nothing() {
  local broken
  for broken in pods authorizationpolicies.security.istio.io networkpolicies.networking.k8s.io api-resources; do
    run '[allow([to({paths: ["/demo"]})])]' "broken=$broken"; status_is 2 "kubectl get $broken fails"
  done
  run '[allow([to({paths: ["/demo"]})])]' 'pods=[]'; status_is 2 "no pod"
  # A jq older than 1.7 stops it before it reads anything.
  mkdir -p "$work/oldjq"
  printf '#!/usr/bin/env bash\necho jq-1.6\n' >"$work/oldjq/jq"; chmod +x "$work/oldjq/jq"
  status=0; output="$(PATH="$work/oldjq:$PATH" "$here/reset_callers.sh" --context c --namespace ns --name svc --closed 2>&1)" || status=$?
  status_is 2 "jq 1.6"
  says "needs jq 1.7 or later, found jq-1.6" "jq 1.6"
}

for test in test_closed test_open test_what_only_leaves_the_call_out test_a_condition_counts_as_admitting test_what_is_not_judged_is_not_closed \
    test_a_port_that_the_sidecar_takes test_a_port_that_the_sidecar_may_not_take test_a_port_that_the_pod_does_not_declare \
    test_other_ports_are_named test_each_pod_needs_an_allow_policy test_a_dry_run_enforces_nothing test_the_root_namespace \
    test_a_root_namespace_that_is_not_established test_what_is_malformed_says_nothing test_another_workloads_policy_is_left_out \
    test_a_read_that_fails_says_nothing; do
  "$test"
done
echo "16 tests, $runs runs, $checks checks, $failures failed"
[ "$failures" = 0 ]
