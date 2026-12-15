#!/usr/bin/env bash
# Who may call POST /reset on one workload, read from the policies in force. Reads only (kubectl get).
#
# Istio's ALLOW policies add up, and so do NetworkPolicies: one that leaves /reset out says nothing while
# another may admit it. This lists every policy that selects the workload's pods, whoever wrote it, and the
# callers that some ALLOW rule admits to the call. It sends no request, so it is safe on a live service.
# A connection opened under an earlier policy may still be served: after closing one, restart the workload.
#
#   reset_callers.sh --context CONTEXT --namespace NS --name NAME [--port 8080] [--root-namespace NS]
#                    [--router-refuses-other-spellings] [--closed]
#
# NAME is the app.kubernetes.io/name of the pods: those that carry it are judged, one by one, and no other pod
# that a Service of that name may send to. A rule's conditions (when, notPrincipals, hosts and the like) are
# not judged: such a rule counts as admitting, and is printed whole. The root namespace, whose policies apply
# everywhere, is read from the mesh configuration (ConfigMap istio, or istio-<revision>, in istio-system);
# --root-namespace names it where that cannot be read, but how the mesh normalizes paths then stays UNKNOWN. What
# is not positively known is listed as UNKNOWN: a pod whose sidecar may not take the port, or that does not
# declare it, among others. Of a pod's ports only the one given is judged; a note names the others.
#
# A rule that lists what it admits (paths: ["/demo"]) keeps its callers from /reset however that is written. A rule
# that only leaves /reset out (notPaths, or POST in notMethods) does not: the mesh passes //reset on, and whether that
# resets is up to the service's router. Its callers are UNKNOWN, unless --router-refuses-other-spellings
# states that the service was shown not to reset on other spellings; then a note says what the answer rests on.
#
# With --closed the exit status is 0 only when no rule admits anybody and nothing is UNKNOWN, else 1.
# 2: the read failed, found no pod, or found something malformed; nothing can be said then.
#
# Not covered: kubectl exec and port-forward, which reach the service inside its pod, past every policy;
# Cilium's policies (named, not read); the NetworkPolicies, which are printed and not judged; EnvoyFilters,
# another container that may change the pod's network, and a proxy image or bootstrap of the pod's own, any of
# which could take the check out of the sidecar.
#
# Needs bash (the 3.2 of macOS is enough), jq 1.7 or later and kubectl. Every kubectl call is a `get` (and one
# `api-resources`) with the context given.
set -euo pipefail
prog=reset_callers.sh
# jq 1.7, the version it was tested with, or later.
jq_version="$(jq --version 2>/dev/null)" || jq_version=''
if ! [[ "$jq_version" =~ ^jq-([0-9]+)\.([0-9]+) ]] ||
   ((10#${BASH_REMATCH[1]} < 1 || (10#${BASH_REMATCH[1]} == 1 && 10#${BASH_REMATCH[2]} < 7))); then
  echo "$prog: needs jq 1.7 or later, found ${jq_version:-none}" >&2; exit 2
fi

usage() {
  echo "usage: $prog [-h] --context CONTEXT --namespace NAMESPACE --name NAME [--port PORT]"
  echo "       [--root-namespace ROOT_NAMESPACE] [--router-refuses-other-spellings] [--closed]"
}
usage_error() { usage >&2; echo "$prog: error: $1" >&2; exit 2; }

# The flags, read as Python's argparse reads them: --flag VALUE or --flag=VALUE, a unique prefix of a flag
# for the flag, the last one given counts; a word that starts with - and is not a negative number is a flag.
options=(-h --help --context --namespace --name --port --root-namespace --router-refuses-other-spellings --closed)
valued=" --context --namespace --name --port --root-namespace "
negative='^-([0-9]+|[0-9]*\.[0-9]+)$'
classify() { # classify <word>: sets kind (A a value, O a flag), flag (the one it names, if any), explicit and value
  local o head match=() list
  kind=O flag='' explicit=0 value=''
  [[ "$1" == -* ]] || { kind=A; return 0; }
  for o in "${options[@]}"; do [ "$o" = "$1" ] && { flag=$o; return 0; }; done
  [ "${#1}" = 1 ] && { kind=A; return 0; }
  if [[ "$1" == *=* ]]; then
    head=${1%%=*}
    for o in "${options[@]}"; do [ "$o" = "$head" ] && { flag=$o explicit=1 value=${1#*=}; return 0; }; done
  fi
  if [[ "$1" == --* ]]; then
    head=${1%%=*}
    for o in "${options[@]}"; do [[ "$o" == "$head"* ]] && match+=("$o"); done
    if [ "${#match[@]}" -gt 1 ]; then list="${match[*]}"; usage_error "ambiguous option: $1 could match ${list// /, }"; fi
    if [ "${#match[@]}" = 1 ]; then
      flag=${match[0]}
      [[ "$1" == *=* ]] && explicit=1 value=${1#*=}
      return 0
    fi
  elif [[ "$1" == -h=* ]]; then
    flag=-h explicit=1 value=${1#-h=}; return 0
  elif [[ "$1" == -h?* ]]; then
    flag=-h; return 0   # -h followed by other one-letter flags: help, as argparse has it
  fi
  [[ "$1" =~ $negative ]] && { kind=A; return 0; }
  [[ "$1" == *" "* ]] && kind=A
  return 0
}
# A first pass, as argparse's: an ambiguous prefix stops everything else.
for arg in "$@"; do
  [ "$arg" = -- ] && break
  classify "$arg"
done
context='' namespace='' name='' port=8080 root_namespace='' router=false closed=false
have=' ' extras=()
while [ $# -gt 0 ]; do
  arg=$1; shift
  if [ "$arg" = -- ]; then extras+=(-- "$@"); break; fi
  classify "$arg"
  [ -n "$flag" ] || { extras+=("$arg"); continue; }
  if [[ "$valued" != *" $flag "* ]]; then
    shown=$flag; [[ "$flag" == -h || "$flag" == --help ]] && shown=-h/--help
    [ "$explicit" = 1 ] && usage_error "argument $shown: ignored explicit argument '$value'"
    case "$flag" in
      -h|--help) usage; sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
      --closed) closed=true ;;
      --router-refuses-other-spellings) router=true ;;
    esac
    continue
  fi
  if [ "$explicit" = 0 ]; then
    want=$flag
    { [ $# -gt 0 ] && [ "$1" != -- ] && classify "$1" && [ "$kind" = A ]; } || usage_error "argument $want: expected one argument"
    flag=$want value=$1; shift
  fi
  case "$flag" in
    --context) context=$value ;;
    --namespace) namespace=$value ;;
    --name) name=$value ;;
    --root-namespace) root_namespace=$value ;;
    --port)
      # int(): blanks around it, a sign, digits with single underscores between them.
      digits="$(printf '%s' "$value" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
      [[ "$digits" =~ ^([+-]?)([0-9]+(_[0-9]+)*)$ ]] || usage_error "argument --port: invalid int value: '$value'"
      sign="${BASH_REMATCH[1]}" digits="${BASH_REMATCH[2]//_/}"
      digits="${digits#"${digits%%[!0]*}"}"
      [ "${#digits}" -le 15 ] || usage_error "argument --port: $value is beyond what is judged here"
      port="${digits:-0}"
      if [ "$sign" = - ] && [ "$port" != 0 ]; then port="-$port"; fi
      ;;
  esac
  have+="$flag "
done
missing=()
for o in --context --namespace --name; do [[ "$have" == *" $o "* ]] || missing+=("$o"); done
if [ "${#missing[@]}" -gt 0 ]; then list="${missing[*]}"; usage_error "the following arguments are required: ${list// /, }"; fi
[ "${#extras[@]}" = 0 ] || usage_error "unrecognized arguments: ${extras[*]}"

# The judging, in jq: one program, each step of the read a stage of it. A stage takes the state the steps
# before it left, prints its lines, and stops the run with its error; what Python would do with a value of
# another type (a missing key, a list for a map) is done here too, or the run stops.
read -r -d '' lib <<'JQ' || true
def truthy: (. == null or . == false or . == 0 or . == "" or . == [] or . == {}) | not;
def pyor(d): if truthy then . else d end;
def pytype: {"object": "dict", "array": "list", "string": "str", "number": "number", "boolean": "bool", "null": "NoneType"}[type];
def oops(m): error({read: m});
def scalar: type != "array" and type != "object";
def pyget(k; d): if type != "object" then oops("\(pytype) has no get")
  elif (k | type) == "string" then (if has(k) then .[k] else d end)
  elif (k | scalar) then d else oops("unhashable \(k | pytype)") end;
def pyidx(k): if type == "object" and has(k) then .[k] elif type == "object" then oops("KeyError: \(k)")
  else oops("\(pytype) is not subscriptable by \(k)") end;
def pyiter: if type == "array" then .[] elif type == "object" then keys_unsorted[]
  elif type == "string" then explode[] | [.] | implode else oops("\(pytype) is not iterable") end;
def pyitems: if type == "object" then to_entries[] | [.key, .value] else oops("\(pytype) has no items") end;
def pyconcat($b): if type == "array" and ($b | type) == "array" then . + $b else oops("cannot add \(pytype) and \($b | pytype)") end;
def pyin($c): . as $x |
  if ($c | type) == "array" then any($c[]; . == $x)
  elif ($c | type) == "object" then (if ($x | scalar | not) then oops("unhashable \($x | pytype)") elif ($x | type) == "string" then $c | has($x) else false end)
  elif ($c | type) == "string" then (if ($x | type) == "string" then $c | contains($x) else oops("'in <string>' needs a string") end)
  else oops("\($c | pytype) is not a container") end;
def pyhex4: [(. / 4096 | floor) % 16, (. / 256 | floor) % 16, (. / 16 | floor) % 16, . % 16] | map("0123456789abcdef"[.:. + 1]) | add;
# json.dumps: ", " and ": " between items, everything outside printable ASCII escaped.
def pystr: "\"" + (explode | map(
    if . == 34 then "\\\"" elif . == 92 then "\\\\" elif . == 10 then "\\n" elif . == 13 then "\\r"
    elif . == 9 then "\\t" elif . == 8 then "\\b" elif . == 12 then "\\f"
    elif . > 65535 then (. - 65536) as $v | "\\u" + ((55296 + ($v / 1024 | floor)) | pyhex4) + "\\u" + ((56320 + $v % 1024) | pyhex4)
    elif . < 32 or . > 126 then "\\u" + pyhex4 else [.] | implode end) | add // "") + "\"";
def pydumps: if type == "string" then pystr
  elif type == "array" then "[" + (map(pydumps) | join(", ")) + "]"
  elif type == "object" then "{" + (to_entries | map((.key | pystr) + ": " + (.value | pydumps)) | join(", ")) + "}"
  else tostring end;
# str(): what Python prints for a value in a message.
def pystrval: if type == "string" then . elif type == "null" then "None" elif . == true then "True" elif . == false then "False"
  elif type == "number" then tostring else oops("a \(pytype) where a name is expected") end;
def pyjoin($sep): if all(.[]; type == "string") then join($sep) else oops("join of a value that is not a string") end;
# str.strip() and str.upper() as Python has them: its whitespace, and the letters whose capital is ASCII.
def pyws: [9, 10, 11, 12, 13, 28, 29, 30, 31, 32, 133, 160, 5760, range(8192; 8203), 8232, 8233, 8239, 8287, 12288];
def pystrip: if type != "string" then oops("\(pytype) has no strip") else
  explode as $c | pyws as $w | [range(0; $c | length) | select(($c[.] | IN($w[])) | not)] as $keep |
  if $keep == [] then "" else $c[$keep[0]:($keep[-1] + 1)] | implode end end;
def pyupper: explode | map(if . < 128 then [.] | implode | ascii_upcase
  else {"223": "SS", "305": "I", "383": "S", "64256": "FF", "64257": "FI", "64258": "FL", "64259": "FFI", "64260": "FFL",
        "64261": "ST", "64262": "ST"}[tostring] // ([.] | implode) end) | join("");
def one: if length == 1 then .[0] else oops("the read gave \(length) JSON documents, not one") end;

def INIT: "istio-init";
def VALIDATION: "istio-validation";
def INCLUDE: "traffic.sidecar.istio.io/includeInboundPorts";
def EXCLUDE: "traffic.sidecar.istio.io/excludeInboundPorts";
def MODE: "sidecar.istio.io/interceptionMode";
# Each takes some interface's inbound traffic away from the sidecar's inbound side; with the init container's flag.
def INTERFACES: [["traffic.sidecar.istio.io/excludeInterfaces", "-c"], ["traffic.sidecar.istio.io/kubevirtInterfaces", "-k"],
                 ["istio.io/reroute-virtual-interfaces", "-k"]];
# The arguments Istio's injector gives that container, with a value and without. --skip-rule-apply writes no
# rule: it is right only where the CNI plugin wrote them.
def VALUED: ["-p", "-z", "-u", "-m", "-i", "-x", "-b", "-d", "-q", "-o", "-k", "-c"];
def CHECK_ONLY: ["--run-validation", "--skip-rule-apply"];
def PLAIN: ["--log_as_json", "--force-apply", "--native-nftables"];

def matches($v; $p): if ($p | contains("{")) then true   # a path template: not judged
  elif $p == "*" then true
  elif ($p | endswith("*")) then $v | startswith($p[:-1])
  elif ($p | startswith("*")) then $v | endswith($p[1:])
  else $v == $p end;

# Whether one `to` of a rule may cover POST /reset on the port. Istio documents the methods as case-insensitive:
# a "post" among them covers the call; a "post" among the notMethods is not trusted to leave it out, only "POST" is.
def covers($op): all(["methods", "POST", "notMethods"], ["paths", "/reset", "notPaths"], ["ports", $portstr, "notPorts"];
  . as [$f, $v, $nf] |
  [$op | pyget($f; []) | .[] | if $f == "methods" then pyupper else . end] as $listed |
  (($listed | length) == 0 or any($listed[]; matches($v; .))) and
  (any($op | pyget($nf; []) | .[]; (contains("{") | not) and matches($v; .)) | not));

# Whether one `to` that does not cover POST /reset may cover another spelling of it (//reset, post).
def other_spellings($op): ($op | with_entries(select(.key != "notPaths" and .key != "notMethods"))) as $l |
  covers($l) or covers($l + {paths: (if any($l | pyget("paths"; []) | .[]; matches("//reset"; .)) then ["/reset"] else ["-"] end)});

# The callers one rule admits to the call, or none.
def admitted(judged): . as $rule |
  if ($rule | pyget("to"; null) | truthy) and (any($rule.to[]; pyget("operation"; {}) | judged) | not) then []
  else [([$rule | pyget("from"; []) | .[] | pyget("source"; {})] | if length == 0 then [{}] else . end) | .[] | . as $s |
    ((($s | keys_unsorted) - ["principals"] | length) == 0 and ($rule | has("when") | not)) as $plain |
    if $plain and ($s | pyget("principals"; null) | truthy) then $s.principals[]
    elif ($s | truthy) or ($rule | has("when")) then {"from": $s, "when": ($rule | pyget("when"; []))} | pydumps
    else "anybody" end] end;

def selects($labels): . as $sel |
  all($sel | pyget("matchLabels"; null) | pyor({}) | pyitems; . as [$k, $v] | ($labels | pyget($k; null)) == $v) and
  all($sel | pyget("matchExpressions"; null) | pyor([]) | pyiter; . as $e |
    ($e | pyidx("key")) as $key | ($labels | pyget($key; null)) as $have | ($e | pyget("values"; [])) as $values |
    ($have | pyin($values)) as $in | ($key | pyin($labels)) as $exists | ($e | pyidx("operator")) as $op |
    if $op == "In" then $in elif $op == "NotIn" then $in | not elif $op == "Exists" then $exists
    elif $op == "DoesNotExist" then $exists | not else oops("KeyError: \($op | pydumps)") end);

def need($kind; $what): if type == $kind then . else error({malformed: "\($what) is \(pydumps)"}) end;
# The policy's spec, once everything that is judged has the form it should have.
def spec_of($name):
  (pyget("spec"; {}) | need("object"; "\($name): spec")) as $spec
  | ($spec | pyget("action"; "ALLOW") | need("string"; "\($name): action")) as $_
  | ($spec | pyget("selector"; {}) | need("object"; "\($name): selector") | pyget("matchLabels"; {}) | need("object"; "\($name): matchLabels")) as $_
  | [$spec | pyget("rules"; []) | need("array"; "\($name): rules") | .[] | need("object"; "\($name): a rule")
      | (pyget("when"; []) | need("array"; "\($name): when")) as $_
      | . as $rule | (["from", "source"], ["to", "operation"]) as [$side, $key]
      | $rule | pyget($side; []) | need("array"; "\($name): \($side)") | .[] | need("object"; "\($name): an entry of \($side)")
      | pyget($key; {}) | need("object"; "\($name): \($key)") | to_entries[]
      | .key as $f | .value | need("array"; "\($name): \($f)") | .[] | need("string"; "\($name): an entry of \($f)")] as $_
  | $spec;

# The ports of a list, or null when it is not one.
def port_list: pyor("") | if type == "string" then . else oops("\(pytype) has no split") end |
  [split(",")[] | pystrip | select(. != "")] | if all(.[]; test("\\A[0-9]+\\z")) then . else null end;

# The init container's arguments by flag, and what in it is not the injector's.
def parse_flags($n):
  if (.rest | length) == 0 then . else
    .rest[0] as $word | .rest |= .[1:] |
    if ($word | type) != "string" then oops("\($word | pytype) has no startswith") else . end |
    (if .flags | has($word) then .why += ["has \($n) \($word) twice"] else . end) |
    if ($word | IN(VALUED[])) and (.rest | length) > 0 then .flags[$word] = .rest[0] | .rest |= .[1:]
    elif ($word | IN(PLAIN[], CHECK_ONLY[])) or ($word | startswith("--log_output_level=")) then .flags[$word] = ""
    else .why += ["has \($n) \($word | pydumps), which is not known here"] end |
    parse_flags($n) end;
def init_flags:
  . as $c | pyidx("name") as $n | (pyget("args"; null) | pyor([])) as $words |
  (if ($words | type) == "array" then $words elif ($words | type) == "string" then [$words | explode[] | [.] | implode]
   else oops("\($words | pytype) cannot be sliced") end) as $w |
  {rest: $w[1:], flags: {}, why: ([("command", "env", "envFrom") | select(. as $k | $c | pyget($k; null) | truthy) | "has \($n) with its own \(.)"]
    + (if $w[:1] != ["istio-iptables"] then ["has \($n) running something else than istio-iptables"] else [] end))} |
  parse_flags($n) |
  (if (.flags | pyget("-z"; "15006")) != "15006" then .why += ["has \($n) -z \(.flags["-z"] | pydumps), not the sidecar's inbound port 15006"] else . end) |
  ([CHECK_ONLY[] as $k | select(.flags | has($k)) | $k]) as $checks |
  (if $checks != (if $n == VALIDATION then CHECK_ONLY else [] end)
   then .why += ["has \($n) with \($checks | join(" ") | if . == "" then "no check" else . end): it does not do what its name says"] else . end) |
  [.flags, .why];

def declared_ports: [pyidx("spec") | pyidx("containers") | pyiter | select(pyidx("name") != "istio-proxy")
  | pyget("ports"; null) | pyor([]) | pyiter | select(pyget("protocol"; "TCP") == "TCP") | pyidx("containerPort")];

def taken($flag): if $flag == "-m" then IN("REDIRECT", "TPROXY")
  elif $flag == "-b" then . as $v | (pystrip == "*") or ($portstr | IN(($v | port_list // [])[]))
  else port_list as $l | $l != null and ($portstr | IN($l[]) | not) end;

# Why the mesh's policies may not decide about the port on this pod; nothing when they do.
def unjudged_pod:
  . as $pod | pyidx("spec") as $spec | ($pod | pyidx("metadata") | pyget("annotations"; null) | pyor({})) as $notes |
  ($spec | pyget("initContainers"; null) | pyor([])) as $inits |
  [if ($port | pyin($pod | declared_ports)) then empty else "does not declare port \($portstr): the service may listen elsewhere" end,
   if ($spec | pyget("hostNetwork"; null) | truthy) then "is on the host network: no sidecar takes its traffic" else empty end] as $why |
  ($spec | pyidx("containers") | pyconcat($inits)) as $all |
  if any($all[]; pyidx("name") == "istio-proxy") | not then $why + ["has no sidecar: no AuthorizationPolicy applies to it"]
  else [$inits | pyiter | select(pyidx("name") | IN(INIT, VALIDATION))] as $setup |
    if ($setup | length) != 1 then $why + ["has no \(INIT) or \(VALIDATION), which would show that its traffic goes to the sidecar"]
    else ($setup[0] | pyidx("name")) as $n | ($setup[0] | init_flags) as [$flags, $odd] | ($n == VALIDATION) as $cni |
      # The init container's arguments are what it did; the CNI plugin reads the annotations instead, so they
      # must be there with it. Where both are there, both have to say that the port is taken.
      $why + $odd
      + [(["-m", MODE], ["-b", INCLUDE], ["-d", EXCLUDE]) as [$flag, $note] |
         [["\($n) \($flag)", ($flags | pyget($flag; null)), true], [$note, ($notes | pyget($note; null)), $cni]] | .[] |
         . as [$where, $value, $required] |
         if $value == null and $required then "has no \($where): whether the sidecar takes port \($portstr) is not shown"
         elif $value != null and ($value | taken($flag) | not) then "has \($where) \($value | pydumps): its sidecar may not take port \($portstr)"
         else empty end]
      + [INTERFACES[] as [$note, $flag] | select(($note | pyin($notes)) or ($flags | has($flag))) |
         "has \(if $note | pyin($notes) then $note else "\($n) \($flag)" end): some interface may go past its sidecar"]
    end
  end;

JQ
read -r -d '' main <<'JQ' || true
def sortable: if length < 2 or all(.[]; type == "number") or all(.[]; type == "string") then .
  else oops("ports of different types cannot be sorted") end;

def stage_pods: ($input | one | pyidx("items")) as $pods |
  if $pods | truthy | not then {err: "no pod of \($ns) is named \($name)"}
  else [$pods | pyiter] as $list |
    # A rollout may leave two sets of labels: what applies is found for each pod.
    (reduce $list[] as $p ({}; .[$p | pyidx("metadata") | pyidx("name") | pystrval] = ($p.metadata | pyget("labels"; null) | pyor({})))) as $labels |
    [$list[] | . as $p | unjudged_pod[] | "pod \($p.metadata.name | pystrval) \(.)"] as $unjudged |
    ([$list[] | declared_ports[] | if scalar then . else oops("unhashable \(pytype)") end] | unique - [$port] | sortable) as $others |
    ([$list[] | pyidx("metadata") | pyget("annotations"; null) | pyor({}) | pyget("istio.io/rev"; "default")
      | if type == "string" then . else oops("a revision that is \(pydumps)") end] | unique) as $revisions |
    # Only a revision that is a name is looked up, under the very name judged here.
    [$revisions[] | select(test("\\A[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\\z"))] as $named |
    {state: {labels: $labels, npods: ($list | length), unjudged: $unjudged, revisions: $named,
             cms: [$named[] | if . == "default" then "istio" else "istio-\(.)" end], found: [],
             why: [$revisions - $named | .[] | "a pod has the revision \(pydumps) (istio.io/rev), which is not a name: its mesh configuration is not known"],
             notes: (if $others == [] then [] else ["the pods also declare port \($others | map(pystrval) | join(", ")): only \($portstr) was judged"] end),
             callers: [], allowed: {}}}
  end;

# The root namespace, or null, and what is not known about the mesh configuration.
def stage_configmap($st): $st.cms[$index] as $cm |
  (if $read then $input | one | pyget("data"; null) | pyor({}) | pyget("mesh"; "") else "" end) as $mesh |
  (if ($mesh | type) != "string" then oops("expected a string, not \($mesh | pytype)") else . end) |
  [$mesh | split("\n")[] | capture("\\ArootNamespace:[ ]*[\"']?(?<r>[a-z0-9-]+)[\"']?[ ]*(?:#.*)?\\z") | .r] as $roots |
  # How the mesh normalizes paths is read in one form only: no line that names it, which is BASE, or
  #   pathNormalization:
  #     normalization: <VALUE>
  # as two lines, and no other line that names it in any case, a comment included. A backslash anywhere,
  # which may spell a key, or a "? " key, leaves it not known.
  ($mesh | split("\n")) as $lines |
  [range(0; $lines | length) as $i | select($lines[$i] | ascii_downcase | contains("rmalization")) | $i] as $naming |
  ([range(0; ($lines | length) - 1) as $i | select($lines[$i] == "pathNormalization:"
     and ($lines[$i + 1] | test("\\A  normalization: [A-Z_]+ *\\z"))) | $i]) as $blocks |
  (($mesh | contains("\\")) or any($lines[]; test("\\A *(- +)?\\?( |\\z)"))) as $escaped |
  (if $naming == [] and ($escaped | not) then "BASE"
   elif ($escaped | not) and ($blocks | length) == 1 and $naming == [$blocks[0], $blocks[0] + 1]
   then $lines[$blocks[0] + 1] | capture("normalization: (?<v>[A-Z_]+)").v
   else null end) as $how |
  .state = $st | .state.found = (.state.found + $roots | unique) |
  .state.why += [
    if $mesh == "" then "the mesh configuration was not read (ConfigMap istio-system/\($cm)): how it normalizes paths, /%72eset for one, is not known" else empty end,
    if ($roots | unique | length) != 1 and ($given | truthy | not) then "ConfigMap istio-system/\($cm) does not give the root namespace: name it with --root-namespace" else empty end,
    if $mesh != "" and ($how | IN("DEFAULT", "BASE", "MERGE_SLASHES", "DECODE_AND_MERGE_SLASHES") | not)
    then "ConfigMap istio-system/\($cm) has path normalization \($how // "in a form not known"): /%72eset may not be /reset to a policy" else empty end];

def stage_root($st): $st as $s | ($given | truthy) as $g |
  ($s.why + [
    if $g and (($s.found - [$given]) | length) > 0 then "the mesh configuration has the root namespace \($s.found | join(", ")), not \($given)" else empty end,
    if ($g | not) and ($s.found | length) > 1 then "the pods' revisions have different root namespaces: \($s.found | join(", "))" else empty end]) as $why |
  (if $g then $given elif ($s.found | length) == 1 and $why == [] then $s.found[0] else null end) as $root |
  {state: ($s | .unjudged += $why | .namespaces = ([$root, $ns] | map(select(truthy)) | if length == 2 and .[0] == .[1] then [.[0]] else . end)),
   print: ["POST /reset on \($ns)/\($name), port \($portstr), \($s.npods) pod(s), root namespace \($root // "unknown")"]};

def dry_run: pyidx("metadata") | pyget("annotations"; null) | pyor({}) | pyget("istio.io/dry-run"; "false") |
  if IN("1", "t", "T", "TRUE", "true", "True") then true elif IN("0", "f", "F", "FALSE", "false", "False") then false else null end;

def policy($p; $namespace): . as $s |
  "\($namespace)/\($p | pyidx("metadata") | pyidx("name") | pystrval)" as $pname |
  ($p | spec_of("AuthorizationPolicy \($pname)")) as $spec |
  if ($spec | has("targetRef") or has("targetRefs")) then .state.unjudged += ["AuthorizationPolicy \($pname) is attached by targetRefs"]
  else [$s.state.labels | to_entries[] | select(.value as $l | $spec | pyget("selector"; {}) | selects($l)) | .key] as $selected |
    if $selected == [] then .
    else ($spec | pyget("action"; "ALLOW")) as $action | ($p | dry_run) as $trial |
      if $action == "CUSTOM" then .state.unjudged += ["AuthorizationPolicy \($pname) is CUSTOM: its provider decides"]
      elif $trial == null or ($action | IN("ALLOW", "DENY", "AUDIT") | not) then
        .state.unjudged += ["AuthorizationPolicy \($pname) has an action or a dry-run annotation that is not known"]
      elif $trial then .print += ["  mesh     \($pname): \($action), a dry run: it enforces nothing"]
      elif $action != "ALLOW" then .print += ["  mesh     \($pname): \($action), it opens nothing"]
      else ($spec | pyget("rules"; [])) as $rules |
        [$rules[] | admitted(. as $o | covers($o))[]] as $found |
        [$rules[] | select(admitted(. as $o | covers($o)) == []) | admitted(. as $o | other_spellings($o))[]] as $loose |
        .state.allowed += (reduce $selected[] as $x ({}; .[$x] = true)) |
        .state.callers += $found |
        (if $loose == [] then . else
          ("AuthorizationPolicy \($pname) keeps \($loose | join(", ")) from /reset only by leaving it out: other spellings (//reset) "
           + "reach the service, and the answer rests on its router\(if $router then ", stated to refuse them" else "" end)") as $line |
          if $router then .state.notes += [$line] else .state.unjudged += [$line] end end) |
        .print += ["  mesh     \($pname): admits \($found | join(", ") | if . == "" then "nobody to it" else . end)\(
          if ($selected | length) == ($s.state.labels | length) then "" else ", on " + ($selected | sort | join(", ")) end)"]
      end
    end
  end;

def errtext: if type == "object" and has("malformed") then "malformed: \(.malformed)"
  elif type == "object" and has("read") then "the answer could not be read: \(.read)"
  else "the answer could not be read: \(tostring)" end;

# Each item in turn: the lines of those before an error are printed, as they were when it was met.
def each_item($st; f): ($input | one | pyidx("items")) as $items | [$items | pyiter] as $list |
  reduce $list[] as $item ({state: $st, print: []};
    if .err then . else . as $s | try ({s: $s, item: $item} | f) catch ($s + {err: errtext}) end);

def network($p): . as $s | ($p | pyidx("spec")) as $spec |
  if ("Ingress" | pyin($spec | pyget("policyTypes"; ["Ingress"])))
     and any($s.state.labels | to_entries[] | .value; . as $have | $spec | pyget("podSelector"; null) | pyor({}) | selects($have)) then
    [$spec | pyget("ingress"; null) | pyor([]) | pyiter | . as $r |
     {"from": ($r | pyget("from"; "anywhere")), "ports": ([$r | pyget("ports"; []) | pyiter | pyget("port"; null)] | if length == 0 then "all" else . end)} | pydumps] as $peers |
    .print += ["  network  \($ns)/\($p | pyidx("metadata") | pyidx("name") | pystrval): \($peers | join("; ") | if . == "" then "admits nobody" else . end)"]
  else . end;

def stage_networkpolicies($st):
  ($st | .unjudged += [.labels | keys_unsorted[] as $pod | select($st.allowed | has($pod) | not) | "no ALLOW policy applies to pod \($pod): the mesh admits anybody"]) as $st |
  each_item($st; .item as $p | .s | network($p));

def stage_cilium($st): ($input | one | pyidx("items")) as $items |
  {state: $st, print: ["  network  \($kind | split(".")[0]), not read: \([$items | pyiter | pyidx("metadata") | pyidx("name")] | pyjoin(", ") | if . == "" then "none" else . end)"]};

def stage_final($st): $st as $s | ($s.callers | unique) as $callers |
  {state: $s, code: (if $closed and (($callers | length) > 0 or ($s.unjudged | length) > 0) then 1 else 0 end),
   print: ([$s.notes[] | "  note     \(.)"]
     # Not one of the notes the last line points to: it holds for every closed answer.
     + (if $callers == [] and $s.unjudged == [] then ["  note     a connection opened before a policy changed keeps the rules it was opened under until the workload restarts"] else [] end)
     + [$s.unjudged[] | "  UNKNOWN  \(.)"]
     + ["admitted by the mesh: \($callers | join(", ") | if . == "" then "nobody" else . end)\(
         if $s.unjudged != [] then " (and see UNKNOWN)" elif $s.notes != [] then " (and see note)" else "" end)"])};

($state | if length == 0 then {} else .[0] end) as $st |
(try (
  if $stage == "pods" then stage_pods
  elif $stage == "configmap" then {} | stage_configmap($st)
  elif $stage == "root" then stage_root($st)
  elif $stage == "policies" then each_item($st; .item as $p | .s | policy($p; $kind))
  elif $stage == "networkpolicies" then stage_networkpolicies($st)
  elif $stage == "cilium" then stage_cilium($st)
  elif $stage == "final" then stage_final($st)
  else oops("no stage \($stage)") end
) catch {state: $st, print: [], err: errtext})
| if any(.print // [] | .[]; contains("\u0000")) then {state: $st, print: [], err: "the answer could not be read: a NUL in what would be printed"} else . end
| ((.print // []) | map(. + "\n") | add // ""), "\u0000", (.err // ""), "\u0000", (.state | tojson), "\u0000", (.code // 0 | tostring), "\u0000"
JQ

tmp="$(mktemp -d)"
trap 'rm -rf -- "${tmp:?}"' EXIT
echo '{}' >"$tmp/state.json"

program="$lib
$main"
stripped() { jq -j -Rs "$lib pystrip" "$1"; }
# get <out file> <what...>: kubectl get, as JSON; a read that fails stops the run.
get() {
  local file=$1; shift
  kubectl --context "$context" get "$@" -o json >"$file" 2>"$tmp/err" ||
    { echo "$prog: kubectl get $*: $(stripped "$tmp/err")" >&2; exit 2; }
}
# stage <name> [input file] [index] [read] [kind]: one stage of the program; prints its lines, stops on its error.
stage() {
  if ! jq -n --arg stage "$1" --slurpfile state "$tmp/state.json" --slurpfile input "${2:-/dev/null}" \
      --argjson index "${3:-0}" --argjson read "${4:-false}" --arg kind "${5:-}" \
      --argjson port "$port" --arg portstr "$port" --arg ns "$namespace" --arg name "$name" --arg given "$root_namespace" \
      --argjson router "$router" --argjson closed "$closed" -j "$program" >"$tmp/next" 2>"$tmp/err"; then
    echo "$prog: the answer could not be read: $(stripped "$tmp/err")" >&2; exit 2
  fi
  local text err state
  { IFS= read -r -d '' text; IFS= read -r -d '' err; IFS= read -r -d '' state; IFS= read -r -d '' code; } <"$tmp/next"
  printf '%s' "$text"
  [ -z "$err" ] || { printf '%s: %s\n' "$prog" "$err" >&2; exit 2; }
  printf '%s\n' "$state" >"$tmp/state.json"
}
# A value of the state, for kubectl's arguments: as it is, a trailing newline included.
value() { local v; v="$(jq -j "$1"' + "."' "$tmp/state.json")"; printf '%s' "${v%.}"; }

get "$tmp/pods.json" pods -n "$namespace" -l "app.kubernetes.io/name=$name"
stage pods "$tmp/pods.json"
count="$(jq '.cms | length' "$tmp/state.json")"
for ((i = 0; i < count; i++)); do
  cm="$(value ".cms[$i]")"
  if kubectl --context "$context" get configmap "$cm" -n istio-system -o json >"$tmp/configmap.json" 2>/dev/null; then
    stage configmap "$tmp/configmap.json" "$i" true
  else
    stage configmap "" "$i" false
  fi
done
stage root
count="$(jq '.namespaces | length' "$tmp/state.json")"
for ((i = 0; i < count; i++)); do
  where="$(value ".namespaces[$i]")"
  get "$tmp/policies.json" authorizationpolicies.security.istio.io -n "$where"
  stage policies "$tmp/policies.json" 0 false "$where"
done
get "$tmp/networkpolicies.json" networkpolicies.networking.k8s.io -n "$namespace"
stage networkpolicies "$tmp/networkpolicies.json"
# Cilium's own policies add to those: they are named, not read. The mesh decides whatever they let in.
kubectl --context "$context" api-resources --api-group=cilium.io -o name >"$tmp/resources.txt" 2>"$tmp/err" ||
  { echo "$prog: kubectl api-resources: $(stripped "$tmp/err")" >&2; exit 2; }
resources=" $(tr -s '[:space:]' ' ' <"$tmp/resources.txt") "
if [[ "$resources" == *" ciliumnetworkpolicies.cilium.io "* ]]; then
  get "$tmp/cilium.json" ciliumnetworkpolicies.cilium.io -n "$namespace"
  stage cilium "$tmp/cilium.json" 0 false ciliumnetworkpolicies.cilium.io
fi
if [[ "$resources" == *" ciliumclusterwidenetworkpolicies.cilium.io "* ]]; then
  get "$tmp/cilium.json" ciliumclusterwidenetworkpolicies.cilium.io
  stage cilium "$tmp/cilium.json" 0 false ciliumclusterwidenetworkpolicies.cilium.io
fi
code=2
stage final
exit "$code"
