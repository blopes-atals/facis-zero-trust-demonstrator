#!/usr/bin/env bash
# The cases of policy.sh that its rehearsal on kind does not have: no cluster, kubectl's answers are given.
#
# A stand-in kubectl on PATH answers every read from the files in testdata/ (a cluster with Calico, ORCE's
# pod, a firewall policy for the host endpoints, nothing of the egress policies), after the case has changed
# one of them with jq. The addresses are documentation ranges, so a case runs with REHEARSAL=1 on nodes
# that kind made, except those that show what is asked outside the rehearsal, with two addresses that IANA's
# registry has globally reachable for protocols, and no host's. For apply, a second stand-in creates and deletes in
# a copy of those files, as the API server and calicoctl do, and does what $fix/at says at a given moment. The errors
# it gives to a creation are those of kubectl 1.35 and 1.37, as a local server made them give them.
#
# With POSIXLY_CORRECT=1 the scripts under test, and the stand-ins, run in Bash's POSIX mode; this one does not.
#
#   scripts/orce-runner-egress/policy_test.sh
#
# Needs jq and, as policy.sh does, Bash 4.4 or later. Exit status: 0 when every case passes, else 1.
if ((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] < 404)); then
  echo "policy_test.sh: needs Bash 4.4 or later, and this is $BASH_VERSION: on macOS, brew install bash, and have it first on PATH" >&2; exit 2
fi
posix_mode="${POSIXLY_CORRECT+POSIXLY_CORRECT=1}"; set +o posix; shopt -u inherit_errexit
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "${work:?}"' EXIT
mkdir -p "$work/bin"
cat >"$work/bin/kubectl" <<'SH'
#!/usr/bin/env bash
# The reads policy.sh makes, answered from the files in $FIX.
args=(); while [ $# -gt 0 ]; do case "$1" in --kubeconfig|--context) shift 2 ;; --request-timeout=*) shift ;; *) args+=("$1"); shift ;; esac; done
set -- "${args[@]}"
[ "${KUBERC:-}" = off ] || echo "$*" >>"$FIX/preferences"   # it would read the caller's preferences
case "$*" in
  "config view"*) echo "apiVersion: v1"; exit 0 ;;
  *) if [ -e "$FIX/burst" ]; then   # the same signal again and again, to the whole process group; this one ends with the first
       signal="$(cat "$FIX/burst")" group="$(cat "$FIX/pid")"
       ( trap '' "$signal"; for _ in {1..100}; do kill "-$signal" -- "-$group" || break; done ) </dev/null >/dev/null 2>&1 &
       exec /bin/sleep 2
     fi
     if [ -e "$FIX/holder" ]; then   # <signal|none> <text>: at a request with the text, it leaves a program behind that keeps its stderr open
       read -r signal text <"$FIX/holder"
       case "$*" in *"$text"*) rm "${FIX:?}/holder"
         set -m; /bin/sleep 40 </dev/null >/dev/null & echo "$!" >"$FIX/held"; set +m
         if [ "$signal" != none ]; then
           group="$(cat "$FIX/pid")"; ( /bin/sleep 0.5; kill "-$signal" -- "-$group" ) </dev/null >/dev/null 2>&1 &
           exec /bin/sleep 20
         fi ;;
       esac
     fi ;;
esac
case "$*" in
  "auth can-i"*) cat "$FIX/cani.txt"; exit 0 ;;
  *"get nodes -o jsonpath"*) text="$*" text="${text#*range .items\[\*\]\}}"   # what the caller puts before the providerID of each
    jq -r --arg text "${text%%"{"*}" '.items[].spec | $text + (.providerID // "")' "$FIX/nodes.json"; exit 0 ;;
  *"get crd "*staged*) exec "${0%/*}/cluster" "$@" ;;
  *"get crd "*) k="${3%%.*}"; if [ "$(jq '.items | length' "$FIX/$k.json" 2>/dev/null || echo 0)" -gt 0 ]; then echo "customresourcedefinition.apiextensions.k8s.io/$3"; fi; exit 0 ;;
  *"clusterinformations.crd.projectcalico.org default -o jsonpath"*) jq -r '.spec.calicoVersion' "$FIX/calicoversion.json"; exit 0 ;;
  "create "*|*"delete "*|*"--ignore-not-found -o "*|*"-o jsonpath="*ztd-egress*) exec "${0%/*}/cluster" "$@" ;;
  *"daemonset calico-node -o jsonpath"*) jq -r '.spec.template.spec.serviceAccountName // empty' "$FIX/agent.json"; exit 0 ;;
  "get namespaces"*) "${0%/*}/cluster" moment read
    if [ -e "$FIX/sign-in" ]; then   # it waits for somebody to act on what it says, as a sign-in does
      echo "sign in with the code 1234" >&2
      for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ ! -e "$FIX/signed-in" ] || break; /bin/sleep 0.5; done
      [ -e "$FIX/signed-in" ] || { echo "nobody signed in" >&2; exit 1; }
    fi ;;
  "get --raw /version") exit 0 ;;
esac
r=""; for a in "$@"; do case "$a" in
  namespaces) r=namespaces ;; nodes) r=nodes ;; pods) r=pods ;; deployments.apps,*) r=workloads ;;
  networkpolicies.networking.k8s.io) r=networkpolicies ;; roles.rbac*) r=rbac ;; clusterroles.rbac*) r=clusterrbac ;;
  tiers.crd.projectcalico.org) r=tiers ;; globalnetworkpolicies.crd.projectcalico.org) r=global ;;
  networkpolicies.crd.projectcalico.org) r=calico ;; hostendpoints.crd.projectcalico.org) r=hostendpoints ;;
  felixconfigurations.crd.projectcalico.org) r=felix ;; clusterinformations.crd.projectcalico.org) r=calicoversion ;;
  calico-node) r=agent ;; adminnetworkpolicies.policy.networking.k8s.io) r=adminnetworkpolicies ;;
  baselineadminnetworkpolicies.policy.networking.k8s.io) r=baselineadminnetworkpolicies ;; configmaps) r=agentconfig ;;
esac; done
if [ -n "$r" ] && [ -e "$FIX/$r.json" ]; then cat "$FIX/$r.json"; exit 0; fi
echo "kubectl stand-in: no answer for: $*" >&2; exit 1
SH
# The part of it that writes, which is calicoctl too (that one gets no environment: the directory is written here).
printf '#!/usr/bin/env bash\nFIX=%q\n' "$work/fix" >"$work/bin/cluster"
cat >>"$work/bin/cluster" <<'SH'
set -euo pipefail
say() { echo "cluster stand-in: $*" >&2; }
file_of() { case "$1" in Tier|tier|tiers*) echo tiers ;; Global*|global*) echo global ;; *) echo networkpolicies ;; esac; }
change() { local f="$1"; shift; jq "$@" "$FIX/$f.json" >"$FIX/new" && mv "$FIX/new" "$FIX/$f.json"; }
drop() { change "$1" --arg n "$2" 'del(.items[] | select(.metadata.name == $n))'; }
uid() { jq -r --arg n "$2" '.items[] | select(.metadata.name == $n) | .metadata.uid' "$FIX/$1.json"; }
# add <file> <name> <own|other> <annotations> [calicoctl]: the object as apply leaves it, or with its annotations where calicoctl
# puts them. A UID says who created the object, and an own one which object it is
version=0
add() {
  local at n=000000000000 who=bbbb
  version=$((version + 1)) at="${6:-$$$version}"
  if [ "$3" = own ]; then who=aaaa; case "$2" in ztd-egress) n=000000000001 ;; *.runner) n=000000000002 ;; *-hosts) n=000000000003 ;; *) n=000000000004 ;; esac
  else n="$(printf '%012d' "$RANDOM$RANDOM")"; fi
  change "$1" --arg v "$at" --arg n "$2" --arg uid "0000$who-0000-4000-8000-$n" --argjson notes "$4" --arg by "${5:-}" --arg f "$1" --slurpfile whole "$FIX/whole.json" '
    .items += [$whole[0][$f][] | select(.metadata.name == $n) | .metadata += {uid: $uid, generation: 1, resourceVersion: $v, annotations:
      (if $by == "" then $notes else {"projectcalico.org/metadata": ({creationTimestamp: null, annotations: $notes} | tojson)} end)}]'
}
version_of() { jq -r --arg n "$2" '.items[] | select(.metadata.name == $n) | .metadata.resourceVersion' "$FIX/$1.json"; }
notes_of() { jq -c --arg n "$2" '.items[] | select(.metadata.name == $n) | .metadata.annotations | if has("projectcalico.org/metadata") then .["projectcalico.org/metadata"] | fromjson | .annotations else . end' "$FIX/$1.json"; }
# twin <file> <name>: another object in the place of the one there, with the same annotations and even the same version: only
# the UID tells them apart
twin() {
  local notes at by=""
  notes="$(notes_of "$1" "$2")" at="$(version_of "$1" "$2")"
  ! grep -q projectcalico.org/metadata <<<"$(jq --arg n "$2" '.items[] | select(.metadata.name == $n)' "$FIX/$1.json")" || by=calicoctl
  drop "$1" "$2"; add "$1" "$2" other "$notes" "$by" "$at"
}
# edit <file> <name> <jq>: a change of the object where it is; only one to its spec raises the generation
edit() { version=$((version + 1)); change "$1" --arg n "$2" --arg v "$$$version" "(.items[] | select(.metadata.name == \$n)) |= (. as \$was | $3 | .metadata.resourceVersion = \$v | if .spec == \$was.spec then . else .metadata.generation += 1 end)"; }
# notify <what>: a signal, to the run alone or to its whole process group. kubectl and calicoctl are Go programs: an
# INT or HUP that their parent ignores they ignore too, but a TERM ends them all the same.
notify() { case "$1" in
  signal-*) kill "-${1#signal-}" "$(cat "$FIX/pid")" ;;
  group-*) kill "-${1#group-}" -- "-$(cat "$FIX/pid")"; [ "$1" != group-TERM ] || exit 143 ;;
esac; }
once() { [ -e "$FIX/notified" ] || { : >"$FIX/notified"; notify "$1"; }; }
guest() { drop "$1" guest; change "$1" '.items += [{kind: "'"$2"'", metadata: {name: "guest", uid: "0000bbbb-0000-4000-8000-000000000009"}, spec: {tier: "ztd-egress", types: ["Ingress"]}}]'; }
has_staged() { jq '.items | length > 0' "$FIX/staged.json"; }
# at <moment> <name>: what the case wants to happen there, in its order
at() { [ ! -f "$FIX/at" ] || awk -v m="$1" -v n="$2" '$1 == m && $2 == n { print $3 }' "$FIX/at"; }
case "$*" in
  version*) echo "Client Version:    $(jq -r .spec.calicoVersion "$FIX/calicoversion.json")"; exit 0 ;;
  *"get crd "*) staged="$(has_staged)"   # fails where the case made the file unreadable
    for kind in "${@:3}"; do case "$kind" in
      staged*) [ "$staged" = false ] || echo "customresourcedefinition.apiextensions.k8s.io/$kind" ;;
      *.crd.projectcalico.org) echo "customresourcedefinition.apiextensions.k8s.io/$kind" ;;
    esac; done; exit 0 ;;
  "get "*jsonpath*) files=("$FIX/global.json")
    case "$2" in *staged*) [ "$(has_staged)" = true ] || { say "no such resource"; exit 1; }; files+=("$FIX/staged.json") ;; esac
    case "$*" in *"{.kind}/"*) kind=yes ;; *) kind="" ;; esac
    jq -j --arg kind "$kind" '.items[] | select(.spec.tier == "ztd-egress") | (if $kind == "" then "" else (.kind // "GlobalNetworkPolicy") + "/" end) + .metadata.name + " "' "${files[@]}"; exit 0 ;;
  arrive)   # what a case left on its way
    while read -r f name notes; do add "$f" "$name" own "$notes"; done <"$FIX/on-its-way"; exit 0 ;;
  "moment read")
    if grep -q '"0000aaaa-' "$FIX/tiers.json" "$FIX/networkpolicies.json"; then for what in $(at read installed); do notify "$what"; done; fi; exit 0 ;;
esac
while [ "$1" = -n ]; do shift 2; done
case "$1" in
  get)
    f="$(file_of "$2")"
    [ ! -e "$FIX/blind-$3" ] || { say "$3 cannot be read"; exit 1; }
    if [ "${*: -1}" = json ]; then for what in $(at read "$3"); do case "$what" in guest) guest global GlobalNetworkPolicy ;; every-*) notify "${what#every-}" ;; *) once "$what" ;; esac; done; fi   # only undo reads the whole object
    [ -n "$(uid "$f" "$3")" ] || exit 0
    if [ "${*: -1}" = json ]; then jq --arg n "$3" '.items[] | select(.metadata.name == $n)' "$FIX/$f.json"; else echo "$2/$3"; fi ;;
  create)
    f="$(file_of "$(sed -n 's/^kind: //p' "$3")")" name="$(sed -n 's/^  name: //p' "$3")" notes="$(sed -n 's/^  annotations: //p' "$3")" answer=0 by="" tells=""
    ! grep -q "^apiVersion: projectcalico.org/v3" "$3" || by=calicoctl
    case "$*" in *"-o jsonpath={.metadata.uid}"*) tells=yes ;; esac
    from="error when creating \"$3\": " kind="$(sed -n 's/^kind: //p' "$3")"
    for what in $(at create "$name"); do case "$what" in
      early|Forbidden) echo "Error from server (Forbidden): $from$name is forbidden" >&2; exit 1 ;;
      BadRequest) printf 'Error from server (BadRequest): %sstrict decoding error\nsecond line\n' "$from" >&2; exit 1 ;;
      Unauthorized) echo "error: You must be logged in to the server (${from}Unauthorized)" >&2; exit 1 ;;
      Invalid) echo "The $kind \"$name\" is invalid: spec.order: Invalid value" >&2; exit 1 ;;
      Invalid-by-policy) echo "The tiers \"$name\" is invalid: : ValidatingAdmissionPolicy 'x' denied request: Error from server (Timeout): no" >&2; exit 1 ;;
      Invalid-no-causes) echo "The $kind \"$name\" is invalid" >&2; exit 1 ;;
      Invalid-bare) echo "The request is invalid: ${from}no" >&2; exit 1 ;;
      halted) notify signal-TERM; echo "Error from server (Forbidden): $from$name is forbidden" >&2; exit 1 ;;
      # No proof that nothing was stored, whatever else it says.
      AlreadyExists) echo "Error from server (AlreadyExists): $from$name already exists" >&2; exit 1 ;;
      InternalError|ServerTimeout|TooManyRequests|NotFound) echo "Error from server ($what): ${from}no" >&2; exit 1 ;;
      Timeout) printf 'Error from server (Timeout): %sError from server (Forbidden): %sx\nError from server (Forbidden): %sx\n' "$from" "$from" "$from" >&2; exit 1 ;;
      webhook) echo "Error from server: ${from}admission webhook \"w\" denied the request: Error from server (Forbidden): ${from}x" >&2; exit 1 ;;
      retried)   # sent twice, which kubectl says only when asked to
        case "$*" in *--vmodule=with_retry=4*) echo 'I1216 11:40:58.483964  544016 with_retry.go:234] "Got a Retry-After response" delay="1s" attempt=1 url="x"' >&2 ;; esac
        echo "Error from server (Forbidden): ${from}x" >&2; exit 1 ;;
      other-file) echo "Error from server (Forbidden): error when creating \"/elsewhere.yaml\": x" >&2; exit 1 ;;
      other-name) echo "The $kind \"another\" is invalid: \"$name\" is invalid: x" >&2; exit 1 ;;
      refused-connection) echo "The connection to the server \"$name\" is invalid: was refused - did you specify the right host or port?" >&2; exit 1 ;;
      EOF) echo "error: ${from}Post \"http://x\": EOF" >&2; exit 1 ;;
      silent) exit 1 ;;
      behind) echo "$f $name $notes" >>"$FIX/on-its-way"; echo "error: ${from}Post \"http://x\": EOF" >&2; exit 1 ;;
      behind-group-*) echo "$f $name $notes" >>"$FIX/on-its-way"; notify "${what#behind-}"; exit 1 ;;
      foreign) add "$f" "$name" other '{"ztd.facis.io/apply-run": "0123456789abcdef0123456789abcdef"}' ;;
      unmarked) add "$f" "$name" other '{}' ;;
      cut) notify signal-TERM ;;
    esac; done
    [ -z "$(uid "$f" "$name")" ] || { echo "Error from server (AlreadyExists): $from$name already exists" >&2; exit 1; }
    add "$f" "$name" own "${notes:-"{}"}" "$by"
    ! grep -q '^  labels: {"projectcalico.org/tier": "ztd-egress"}$' "$3" || edit "$f" "$name" '.metadata.labels = {"projectcalico.org/tier": "ztd-egress"}'
    given="$(uid "$f" "$name")"
    for what in $(at create "$name"); do case "$what" in
      lost) echo "error: ${from}Post \"http://x\": EOF" >&2; given="" answer=1 ;;
      late) say "a failure after the answer"; answer=1 ;;
      half-a-UID) given="${given%????}" ;;
      warn) echo "Warning: from the server" >&2 || exit 141 ;;   # a Go program dies of it, PIPE ignored or not
      blind) : >"$FIX/blind-$name" ;;
      blind-*) : >"$FIX/$what" ;;
      unlisted) echo broken >"$FIX/staged.json" ;;
      guest) guest global GlobalNetworkPolicy ;;
      edit) edit "$f" "$name" '.spec.order = 7' ;;
      twin) twin "$f" "$name" ;;
      gone) drop "$f" "$name" ;;
      unanswered-*) given=""; notify "${what#unanswered-}"; answer=1 ;;
    esac; done
    [ -z "$tells" ] || printf %s "$given"
    for what in $(at create "$name"); do case "$what" in signal-*|group-*) notify "$what" ;; esac; done
    exit "$answer" ;;
  delete)
    want="{}"
    if [ "$2" = --raw ]; then name="${3##*/}" f="${3%/*}" f="$(file_of "${f##*/}")" want="$(jq -c .preconditions)"
    else f="$(file_of "$2")" name="$3"; fi
    for what in $(at delete "$name"); do case "$what" in
      every-*) notify "${what#every-}" ;;
      stuck) say "refused"; exit 1 ;;
      stuck-then-twin) if [ -e "$FIX/once" ]; then twin "$f" "$name"; else : >"$FIX/once"; say "refused"; exit 1; fi ;;
      twin) twin "$f" "$name" ;;
      # A carriage return, C1's CSI, a line separator and a right-to-left override.
      forged) printf 'refused\nnote  nothing else that this run created is left\nok    nothing of this part is left\ny\ry\nx\rx\302\233x\342\200\250x\342\200\256x no newline' >&2; exit 1 ;;
      swap) drop "$f" "$name"; add "$f" "$name" other '{}' ;;
      label) edit "$f" "$name" '.metadata.labels.seen = "yes"' ;;
      guest) guest global GlobalNetworkPolicy ;;
      signal-*|group-*) once "$what" ;;
    esac; done
    [ -n "$(uid "$f" "$name")" ] || { say "$name not found"; exit 1; }
    jq -e --arg n "$name" --argjson want "$want" '.items[] | select(.metadata.name == $n) | .metadata | . == . + $want' "$FIX/$f.json" >/dev/null ||
      { say "the precondition does not match"; exit 1; }
    drop "$f" "$name" ;;
  *) say "no answer for: $*"; exit 1 ;;
esac
SH
# rm, which gets a signal with the whole process group when it removes the script's copy of the kubeconfig.
cat >"$work/bin/rm" <<'SH'
#!/usr/bin/env bash
if [ -e "$FIX/at-rm" ]; then   # twenty times, as a script that does not set the signal aside would try for ever
  echo . >>"$FIX/rms"; [ "$(wc -l <"$FIX/rms")" -le 20 ] || exit 1
  kill "-$(cat "$FIX/at-rm")" -- "-$(cat "$FIX/pid")"
fi
exec /bin/rm "$@"
SH
chmod +x "$work/bin/rm" "$work/bin/kubectl" "$work/bin/cluster"

runner=192.0.2.10/32 node=198.51.100.4/32 edge=203.0.113.7/32
# The egress policies as apply leaves them, for the cases that start from an installed part.
tier='.items += [{metadata: {name: "ztd-egress"}, spec: {order: 100, defaultAction: "Pass"}}]'
gnps_for() { # gnps_for <runner> <node, or nothing> <HOST_ENDPOINTS>
  local rules="[{action: \"Deny\", destination: {nets: [\"$1\"]}}, ${2:+{action: \"Deny\", protocol: \"TCP\", destination: {nets: [\"$2\"], ports: [30443]\}\}, }{action: \"Pass\"}]"
  echo ".items += [{metadata: {name: \"ztd-egress.runner\"}, spec: {tier: \"ztd-egress\", order: 100, types: [\"Egress\"], egress: $rules,
      selector: \"projectcalico.org/orchestrator == 'k8s' && !(projectcalico.org/namespace == 'xfsc-orce-dev' && app == 'xfsc-orce')\"}}]"
  [ "$3" != yes ] || echo "| .items += [{metadata: {name: \"ztd-egress.runner-hosts\"}, spec: {tier: \"ztd-egress\", order: 100, types: [\"Egress\"], egress: $rules,
      selector: \"role == 'hostendpoint'\"}}]"
}
gnps="$(gnps_for "$runner" "$node" yes)"
np=".items += [{metadata: {namespace: \"xfsc-orce-dev\", name: \"xfsc-orce-no-zone-b-edge\"}, spec: {podSelector: {matchLabels: {app: \"xfsc-orce\"}},
  policyTypes: [\"Egress\"], egress: [{to: [{ipBlock: {cidr: \"0.0.0.0/0\", except: [\"$edge\"]}}]}]}}]"

failed=0 total=0
shown() { local l; while IFS= read -r l; do echo "        | $l"; done <<<"$1"; }
# A case: its name, the exit status and a line the output must have, the part and the mode, then changes, each
# FILE=JQ (or FILE:=TEXT for the whole file), and VAR=VALUE for the environment. A line given as !TEXT must not
# start any line of the output, and one given as ~TEXT must not be anywhere in it. The output stays in $got.
got=""
# run_ <mode> <part, or nothing> [VAR=VALUE ...]: policy.sh on the files in $work/fix, in a process group of its own, whose number is
# in $work/fix/pid, and ended after two minutes; another script of this directory when $script names it
run_() {
  # shellcheck disable=SC2016  # the variables are the inner shells' own
  env -i PATH="$work/bin:$PATH" FIX="$work/fix" KUBE_CONTEXT=stand-in REHEARSAL=1 RUNNER_CIDR="$runner" \
    HOST_ENDPOINTS=yes RUNNER_NODE_CIDRS="$node" RUNNER_NODE_PORT=30443 ZONE_B_EDGE_CIDR="$edge" CALICOCTL="$work/bin/cluster" ${posix_mode:+"$posix_mode"} "${@:3}" \
    bash -c 'set -m; bash -c '\''echo $$ >"$FIX/pid"; exec bash "$@"'\'' run "$@" & run=$!
      ( /bin/sleep 120; kill -KILL -- "-$run" ) </dev/null >/dev/null 2>&1 & watch=$!
      set +m; status=0; wait "$run" || status=$?; kill -- "-$watch"; exit "$status"' run "$here/${script:-policy.sh}" "$1" ${2:+"$2"}
}
files_() { # files_: what a case starts from
  rm -rf -- "${work:?}/fix"; cp -r "$here/testdata" "$work/fix"; echo '{"items": []}' >"$work/fix/staged.json"; : >"$work/fix/at"; : >"$work/fix/on-its-way"
  cp "$work/whole.json" "$work/fix/whole.json"
}
case_() {
  local name="$1" want="$2" line="$3" part="$4" mode="$5" fix="$work/fix" a file ok bad="" vars=()
  shift 5
  jq -n "{tiers: ({} | $tier).items, global: ({} | $gnps).items, networkpolicies: ({} | $np).items}" >"$work/whole.json"
  files_
  for a in "$@"; do
    case "$a" in
      *:=*) file="${a%%:=*}"
        if [ -e "$fix/$file" ]; then printf '%s' "${a#*:=}" >"$fix/$file"; else bad="$a: no such file"; fi ;;
      [a-z]*=*) file="${a%%=*}"
        # A change that does not apply fails the case: it would otherwise run on the files as given.
        if jq "${a#*=}" "$fix/$file.json" >"$fix/new" 2>"$fix/err"; then mv "$fix/new" "$fix/$file.json"
        else bad="$a: $(cat "$fix/err")"; fi ;;
      *) vars+=("$a") ;;
    esac
  done
  if [ -n "$bad" ]; then
    total=$((total + 1)) failed=$((failed + 1)); echo "FAIL  $name: the change did not apply"; shown "$bad"; return
  fi
  got="$(run_ "$mode" "$part" "${vars[@]}" 2>&1; echo "exit=$?")"
  total=$((total + 1))
  if [ "${got##*exit=}" != "$want" ]; then ok=no
  elif [ "${line#!}" != "$line" ]; then
    if awk -v s="${line#!}" 'index($0, s) == 1 { f = 1 } END { exit !f }' <<<"$got"; then ok=no; else ok=yes; fi
  elif [ "${line#\~}" != "$line" ]; then
    if grep -qF -- "${line#\~}" <<<"$got"; then ok=no; else ok=yes; fi
  elif grep -qF -- "$line" <<<"$got"; then ok=yes; else ok=no; fi
  if [ "$ok" = yes ]; then echo "ok    $name"
  else failed=$((failed + 1)); echo "FAIL  $name: expected exit $want and the line: $line"; shown "$got"; fi
}
passed() { total=$((total + 1)); echo "ok    $1"; }
not_passed() { total=$((total + 1)) failed=$((failed + 1)); echo "FAIL  $1"; shown "$got"; }
says_() { # says_ <text>: the last case's output has it too
  if grep -qF -- "$1" <<<"$got"; then passed "  and says: $1"; else not_passed "  and says: $1"; fi
}
left_() { # left_ <object=own|other ...>: what the last case left of the egress policies, and who created it
  local is
  is="$(jq -rs '[.[].items[].metadata | select(.uid != null) | "\(.name)=\(if .uid | startswith("0000aaaa-") then "own" else "other" end)"] | join(" ")' \
    "$work/fix/tiers.json" "$work/fix/global.json" "$work/fix/networkpolicies.json")"
  if [ "$is" = "$1" ]; then passed "  and leaves: ${1:-nothing}"; else not_passed "  and leaves: ${is:-nothing}, expected ${1:-nothing}"; fi
}

echo "== the cases themselves"
# A case whose change does not apply must fail, not run on the files as given.
# shellcheck disable=SC2030,SC2031 # the case runs in a subshell, so its count stays there
if (failed=0; case_ "a change that does not compile" 0 "" runner check 'felix=.items[0' >/dev/null; [ "$failed" = 1 ]); then
  echo "ok    a case whose change does not apply fails"
else failed=$((failed + 1)); echo "FAIL  a case whose change does not apply passed"; fi
total=$((total + 1))
# shellcheck disable=SC2030,SC2031 # as above
if (failed=0; case_ "a whole file that is not there" 0 "" runner check 'nofile.txt:=x' >/dev/null; [ "$failed" = 1 ]); then
  echo "ok    a case whose whole-file change names no file fails"
else failed=$((failed + 1)); echo "FAIL  a case whose whole-file change names no file passed"; fi
total=$((total + 1))

echo "== a cluster the runner part may be applied to, and the same cluster changed"
case_ "the cluster as given" 0 "ok    no other policy that Calico enforces on egress" runner check
case_ "ORCE's only pod on the host network" 1 "FAIL  ORCE's pods, by namespace and label: none found" runner check 'pods=.items[0].spec.hostNetwork = true'
case_ "one of ORCE's pods on the host network" 1 "FAIL  no pod of ORCE on the host network" runner check \
  'pods=.items += [{metadata: {namespace: "xfsc-orce-dev", name: "xfsc-orce-2", labels: {app: "xfsc-orce"}}, spec: {hostNetwork: true}, status: {phase: "Running"}}]'
case_ "no pod of ORCE" 1 "FAIL  ORCE's pods, by namespace and label: none found" runner check \
  'pods=.items |= map(select(.metadata.name != "xfsc-orce-1"))'
case_ "a pod name that writes a line of its own" 1 "FAIL  " runner check \
  'pods=.items += [{metadata: {namespace: "apps", name: "evil\u001b[31m\nok    x", labels: {role: "hostendpoint"}}, spec: {hostNetwork: true}, status: {phase: "Running"}}]'
case_ "  and that line is not printed as its own" 0 "!ok    x" runner check \
  'pods=.items += [{metadata: {namespace: "apps", name: "evil\nok    x"}, spec: {}, status: {phase: "Running"}}]'
case_ "a tier before ztd-egress" 1 "FAIL  " runner check 'tiers=.items += [{metadata: {name: "foo"}, spec: {order: 50}}]'
case_ "a Calico policy that allows egress, namespaced" 1 "FAIL  no other policy that Calico enforces on egress" runner check \
  'calico=.items += [{metadata: {namespace: "apps", name: "default.np"}, spec: {egress: [{action: "Allow"}], types: ["Egress"]}}]'
case_ "an AdminNetworkPolicy on egress" 1 "FAIL  " runner check \
  'adminnetworkpolicies=.items += [{metadata: {name: "anp"}, spec: {egress: [{action: "Allow"}]}}]'
case_ "a host endpoint without the firewall's label" 1 "FAIL  " runner check \
  'hostendpoints=.items += [{metadata: {name: "node-1-eth1"}, spec: {node: "node-1", interfaceName: "eth1"}}]'
case_ "a failsafe port the runner could use" 1 "FAIL  " runner check \
  'felix=.items[0].spec.failsafeOutboundHostPorts += [{port: 8443}]'
case_ "the failsafe ports from calico-node's environment" 1 "FAIL  " runner check \
  'agent=.spec.template.spec.containers[0].env += [{name: "FELIX_FAILSAFEOUTBOUNDHOSTPORTS", value: "tcp:8443"}]'
case_ "an interface Felix leaves out" 1 "FAIL  no Felix setting by which a host endpoint would govern nothing" runner check 'felix=.items[0].spec.interfaceExclude = "eth.*"'
case_ "  or one left out from calico-node's environment" 1 "FAIL  no Felix setting by which a host endpoint would govern nothing" runner check \
  'agent=.spec.template.spec.containers[0].env += [{name: "FELIX_INTERFACEEXCLUDE", value: "eth0"}]'
case_ "  Calico's default is not named" 0 "ok    no Felix setting by which a host endpoint would govern nothing" runner check 'felix=.items[0].spec.interfaceExclude = "kube-ipvs0"'
case_ "  nor an empty value" 0 "ok    no Felix setting by which a host endpoint would govern nothing" runner check 'felix=.items[0].spec.interfaceExclude = ""'
case_ "  the environment wins over the FelixConfiguration" 0 "ok    no Felix setting by which a host endpoint would govern nothing" runner check \
  'felix=.items[0].spec.interfaceExclude = "eth1"' 'agent=.spec.template.spec.containers[0].env += [{name: "FELIX_INTERFACEEXCLUDE", value: "kube-ipvs0"}]' \
  'pods=(.items[] | select(.metadata.name == "calico-node-a") | .spec.containers[0].env) += [{name: "FELIX_INTERFACEEXCLUDE", value: "kube-ipvs0"}]'
case_ "  but not when it is empty" 1 "FAIL  no Felix setting by which a host endpoint would govern nothing" runner check \
  'felix=.items[0].spec.interfaceExclude = "eth1"' 'agent=.spec.template.spec.containers[0].env += [{name: "FELIX_INTERFACEEXCLUDE", value: ""}]'
case_ "  and a value taken from elsewhere is named" 1 "FAIL  no Felix setting by which a host endpoint would govern nothing" runner check \
  'agent=.spec.template.spec.containers[0].env += [{name: "FELIX_INTERFACEEXCLUDE", valueFrom: {configMapKeyRef: {name: "c", key: "k"}}}]'
F="FAIL  no Felix setting by which a host endpoint would govern nothing"
O="ok    no Felix setting by which a host endpoint would govern nothing"
cm='agentconfig=.items += [{metadata: {namespace: "kube-system", name: "felix-extra"}, data: {FELIX_INTERFACEEXCLUDE: "eth0"}}]'
for set in '.interfacePrefix = "cali,eth"' '.bpfEnabled = true' '.chainInsertMode = "Append"'; do
  case_ "a Felix setting that moves the host endpoints: $set" 1 "$F" runner check "felix=.items[0].spec |= ($set)"
done
for set in '.bpfEnabled = false' '.chainInsertMode = "Insert"' '.interfacePrefix = "cali"'; do
  case_ "  and Calico's default: $set" 0 "$O" runner check "felix=.items[0].spec |= ($set)"
done
for var in 'FELIX_INTERFACEPREFIX=cali,eth' 'FELIX_BPFENABLED=true' 'FELIX_CHAININSERTMODE=append' 'FELIX_FELIXHOSTNAME=node-2'; do
  case_ "  or from calico-node's environment: $var" 1 "$F" runner check \
    "agent=.spec.template.spec.containers[0].env += [{name: \"${var%%=*}\", value: \"${var#*=}\"}]"
done
case_ "a setting from a ConfigMap that envFrom names" 1 "$F" runner check "$cm" \
  'agent=.spec.template.spec.containers[0].envFrom = [{configMapRef: {name: "felix-extra"}}]'
case_ "  or with a prefix" 1 "$F" runner check \
  'agentconfig=.items += [{metadata: {namespace: "kube-system", name: "felix-extra"}, data: {INTERFACEEXCLUDE: "eth0"}}]' \
  'agent=.spec.template.spec.containers[0].envFrom = [{prefix: "FELIX_", configMapRef: {name: "felix-extra"}}]'
case_ "  a failsafe port from that ConfigMap" 1 "FAIL  no failsafe port beyond Calico's own" runner check \
  'agentconfig=.items += [{metadata: {namespace: "kube-system", name: "felix-extra"}, data: {FELIX_FAILSAFEOUTBOUNDHOSTPORTS: "tcp:443"}}]' \
  'agent=.spec.template.spec.containers[0].envFrom = [{configMapRef: {name: "felix-extra"}}]'
case_ "  Calico's optional ConfigMap, not there, as Calico ships it" 0 "$O" runner check \
  'agent=.spec.template.spec.containers[0].envFrom = [{configMapRef: {name: "kubernetes-services-endpoint", optional: true}}]'
case_ "  a ConfigMap not there and not optional" 1 "$F" runner check \
  'agent=.spec.template.spec.containers[0].envFrom = [{configMapRef: {name: "gone"}}]'
case_ "  a Secret, not read here" 1 "$F" runner check \
  'agent=.spec.template.spec.containers[0].envFrom = [{secretRef: {name: "s"}}]'
case_ "a felix.cfg Felix could read" 1 "$F" runner check \
  'agent=.spec.template.spec.containers[0].volumeMounts = [{name: "c", mountPath: "/etc/calico/"}]'
case_ "a live calico-node pod that is not as its template" 1 "$F" runner check \
  'pods=.items += [{metadata: {namespace: "kube-system", name: "calico-node-abcde", labels: {"k8s-app": "calico-node"}, ownerReferences: [{kind: "DaemonSet", name: "calico-node"}]}, spec: {hostNetwork: true, nodeName: "node-1", containers: [{name: "calico-node", env: [{name: "FELIX_INTERFACEEXCLUDE", value: "eth0"}]}]}}]'
ix='felix=.items[0].spec.interfaceExclude = "eth.*"'
c0='agent=.spec.template.spec.containers[0]'
case_ "  a default in another container does not hide the FelixConfiguration" 1 "$F" runner check 'felix=.items[0].spec.bpfEnabled = true' \
  'agent=.spec.template.spec.containers += [{name: "x", env: [{name: "FELIX_BPFENABLED", value: "false"}]}]'
case_ "  nor a default followed by an empty value of the same name" 1 "$F" runner check "$ix" \
  "$c0.env += [{name: \"FELIX_INTERFACEEXCLUDE\", value: \"kube-ipvs0\"}, {name: \"FELIX_INTERFACEEXCLUDE\", value: \"\"}]"
case_ "  nor a default from envFrom under an empty env value" 1 "$F" runner check "$ix" \
  'agentconfig=.items += [{metadata: {namespace: "kube-system", name: "felix-extra"}, data: {FELIX_INTERFACEEXCLUDE: "kube-ipvs0"}}]' \
  'agent=.spec.template.spec.containers[0] |= (.envFrom = [{configMapRef: {name: "felix-extra"}}] | .env += [{name: "FELIX_INTERFACEEXCLUDE", value: ""}])'
case_ "  and that default, without the empty value, wins over the FelixConfiguration" 0 "$O" runner check "$ix" \
  'agentconfig=.items += [{metadata: {namespace: "kube-system", name: "felix-extra"}, data: {FELIX_INTERFACEEXCLUDE: "kube-ipvs0"}}]' \
  'agent=.spec.template.spec.containers[0].envFrom = [{configMapRef: {name: "felix-extra"}}]' \
  'pods=(.items[] | select(.metadata.name == "calico-node-a") | .spec.containers[0].envFrom) = [{configMapRef: {name: "felix-extra"}}]'
case_ "  nor a default under one spelling and an empty value under another" 1 "$F" runner check 'felix=.items[0].spec.bpfEnabled = true' \
  "$c0.env += [{name: \"FELIX_BPFENABLED\", value: \"false\"}, {name: \"felix_bpfenabled\", value: \"\"}]"
case_ "  nor an empty spelling from envFrom beside a default in env" 1 "$F" runner check 'felix=.items[0].spec.chainInsertMode = "Append"' \
  'agentconfig=.items += [{metadata: {namespace: "kube-system", name: "felix-extra"}, data: {felix_chaininsertmode: ""}}]' \
  'agent=.spec.template.spec.containers[0] |= (.envFrom = [{configMapRef: {name: "felix-extra"}}] | .env += [{name: "FELIX_CHAININSERTMODE", value: "Insert"}])'
for var in DATASTORE_TYPE=etcdv3 felix_datastoretype=etcdv3; do
  case_ "a Felix that reads another datastore: $var" 1 "$F" runner check "$c0.env += [{name: \"${var%%=*}\", value: \"${var#*=}\"}]"
done
case_ "  and the Kubernetes datastore, as Calico ships it" 0 "$O" runner check "$c0.env += [{name: \"DATASTORE_TYPE\", value: \"kubernetes\"}]"
case_ "  or none named, where Felix takes etcdv3" 1 "no datastore named" runner check \
  "$c0.env |= map(select(.name != \"DATASTORE_TYPE\"))"
case_ "  or an empty one" 1 "no datastore named" runner check "$c0.env |= map(if .name == \"DATASTORE_TYPE\" then .value = \"\" else . end)"
for var in CALICO_DATASTORE_TYPE=etcdv3 ETCD_ENDPOINTS=http://etcd.invalid:2379 CALICO_ETCD_ENDPOINTS=http://etcd.invalid:2379 \
  ETCD_DISCOVERY_SRV=etcd.invalid CALICO_ETCD_DISCOVERY_SRV=etcd.invalid \
  ETCD_AUTHORITY=etcd.invalid:2379 CALICO_ETCD_AUTHORITY=etcd.invalid:2379 felix_EtcdAddr=etcd.invalid:2379 \
  KUBECONFIG=/var/lib/calico/other CALICO_K8S_API_ENDPOINT=https://api.invalid \
  felix_etcdendpoints=http://etcd.invalid:2379 CALICO_KUBECONFIG=/var/lib/calico/other K8S_API_ENDPOINT=https://api.invalid; do
  case_ "  or another place to read policies from: ${var%%=*}" 1 "$F" runner check "$c0.env += [{name: \"${var%%=*}\", value: \"${var#*=}\"}]"
done
for path in /root /root/.kube /root/.kube/config; do
  case_ "  or a kubeconfig mounted where Felix looks: $path" 1 "$F" runner check "$c0.volumeMounts = [{name: \"k\", mountPath: \"$path\"}]"
done
case_ "  or a datastore taken from elsewhere" 1 "DATASTORE_TYPE from elsewhere" runner check \
  "$c0.env |= map(if .name == \"DATASTORE_TYPE\" then {name, valueFrom: {configMapKeyRef: {name: \"c\", key: \"k\"}}} else . end)"
case_ "where calico-node is told the API server is named" 0 "note  calico-node is told where the API server is (KUBERNETES_SERVICE_HOST" runner check \
  'agentconfig=.items += [{metadata: {namespace: "kube-system", name: "kubernetes-services-endpoint"}, data: {KUBERNETES_SERVICE_HOST: "api.invalid", KUBERNETES_SERVICE_PORT: "6443"}}]' \
  "$c0.envFrom = [{configMapRef: {name: \"kubernetes-services-endpoint\", optional: true}}]"
case_ "  and not its value" 0 "~api.invalid" runner check \
  'agentconfig=.items += [{metadata: {namespace: "kube-system", name: "kubernetes-services-endpoint"}, data: {KUBERNETES_SERVICE_HOST: "api.invalid"}}]' \
  "$c0.envFrom = [{configMapRef: {name: \"kubernetes-services-endpoint\", optional: true}}]"
case_ "a running calico-node pod as its template" 0 "$O" runner check
case_ "  the line names every setting it judges" 0 "$O (interfaceExclude, interfacePrefix, bpfEnabled, chainInsertMode, felixHostname, NODENAME, the datastore, felix.cfg, a kubeconfig, another etcd or API server)" runner check
case_ "  and one without its datastore" 1 "no datastore named" runner check \
  'pods=(.items[] | select(.metadata.name == "calico-node-a") | .spec.containers[0].env) |= map(select(.name != "DATASTORE_TYPE"))'
for set in '.interfacePrefix = "Cali"' '.interfaceExclude = "KUBE-IPVS0"'; do
  case_ "  interface names as written: $set" 1 "$F" runner check "felix=.items[0].spec |= ($set)"
done
case_ "  and Felix's own words in any case" 0 "$O" runner check 'felix=.items[0].spec |= (.bpfEnabled = "FALSE" | .chainInsertMode = "INSERT")'
for path in /etc/./calico //etc/calico /etc/calico/../calico /; do
  case_ "  a felix.cfg mount spelt $path" 1 "$F" runner check "$c0.volumeMounts = [{name: \"c\", mountPath: \"$path\"}]"
done
case_ "  a mount elsewhere" 0 "$O" runner check "$c0.volumeMounts = [{name: \"c\", mountPath: \"/var/lib/calico\"}]"
case_ "a NODENAME of its own, which Felix takes for its hostname" 1 "$F" runner check "$c0.env += [{name: \"NODENAME\", value: \"node-2\"}]"
case_ "  and the pod's own node, as Calico ships it" 0 "$O" runner check \
  "$c0.env += [{name: \"NODENAME\", valueFrom: {fieldRef: {fieldPath: \"spec.nodeName\"}}}]"
case_ "calico-node without its calico-node container" 1 "$F" runner check "$c0.name = \"other\""
case_ "a Secret named by envFrom could hold a failsafe port" 1 "FAIL  no failsafe port beyond Calico's own" runner check \
  "$c0.envFrom = [{secretRef: {name: \"s\"}}]"
case_ "ConfigMaps read in another form" 1 "FAIL  what was read is not of the form this check judges: configmaps" runner check 'agentconfig.json:={}'
case_ "  not read with HOST_ENDPOINTS=no" 0 "note  HOST_ENDPOINTS=no" runner check 'agentconfig.json:={}' HOST_ENDPOINTS=no
case_ "  nor by the edge part" 0 "ok    " edge check 'agentconfig.json:={}'
case_ "a role that lets another account create pods is named" 0 "ServiceAccount xfsc-orce-dev/maker-sa" runner check \
  'rbac=.items += [{kind: "Role", metadata: {name: "maker"}, rules: [{resources: ["pods"], verbs: ["create"]}]}, {kind: "RoleBinding", metadata: {name: "maker"}, roleRef: {kind: "Role", name: "maker"}, subjects: [{kind: "ServiceAccount", name: "maker-sa", namespace: "xfsc-orce-dev"}]}]'
case_ "Calico's agent may not read tiers" 1 "FAIL  Calico v3.30.7: its agent may read tiers" runner check 'cani.txt:=no'

echo "== reads that cannot be judged"
case_ "Calico policies read without items" 1 "FAIL  what was read is not of the form this check judges: calico networkpolicies" runner check 'calico.json:={}'
case_ "Calico policies read with null items" 1 "FAIL  what was read is not of the form this check judges: calico networkpolicies" runner check 'calico.json:={"items":null}'
case_ "an empty read of the global policies" 1 "FAIL  what was read is not of the form this check judges: globalnetworkpolicies" runner check 'global.json:=' HOST_ENDPOINTS=no
case_ "an empty read of the namespaces" 1 "FAIL  what was read is not of the form this check judges: namespaces" runner check 'namespaces.json:='
case_ "an empty read of the Calico version" 1 "FAIL  what was read is not of the form this check judges: clusterinformation" runner check 'calicoversion.json:='
case_ "two documents in one read" 1 "FAIL  what was read is not of the form this check judges: pods" runner check 'pods.json:={"items":[]}{"items":[]}'
case_ "a global policy without spec" 1 "FAIL  what was read is not of the form this check judges: globalnetworkpolicies" runner check \
  'global=.items += [{metadata: {name: "nospec"}}]'
case_ "a Calico metadata annotation that is not labels" 1 "FAIL  what was read could not be judged" runner check \
  'hostendpoints=.items[0].metadata.annotations = {"projectcalico.org/metadata": "null"}'
case_ "a read that is not JSON" 1 "FAIL  what was read could not be judged" runner check 'tiers.json:=not json'
case_ "labels in the annotation only, as calicoctl writes them" 0 "ok    no host endpoint outside that policy" runner check \
  'hostendpoints=.items[0].metadata |= (.labels = {} | .annotations = {"projectcalico.org/metadata": "{\"labels\":{\"role\":\"hostendpoint\"}}"})'
case_ "the annotation's labels win over the object's" 1 "FAIL  no host endpoint outside that policy" runner check \
  'hostendpoints=.items[0].metadata.annotations = {"projectcalico.org/metadata": "{\"labels\":{\"role\":\"other\"}}"}'
case_ "an annotation as calicoctl writes it, with its null fields" 0 "ok    no host endpoint outside that policy" runner check \
  'hostendpoints=.items[0].metadata |= (.labels = {} | .annotations = {"projectcalico.org/metadata": "{\"name\":\"node-1-eth0\",\"creationTimestamp\":null,\"labels\":{\"role\":\"hostendpoint\"}}"})'
for spec in '.interfaceName = "eth0@if2"' '.interfaceName = "an-interface-name-too-long"' '.profiles = ["a b"]' \
  '.ports = [{name: "x", port: 1, protocol: "ICMP"}]' '.expectedIPs = ["not an address"]' '.expectedIPs = ["192.0.2.010"]' '.expectedIPs = ["2001:db8:::1"]' \
  'del(.expectedIPs) | del(.interfaceName)' '.unknownField = 1'; do
  case_ "a host endpoint spec Felix would not accept: $spec" 1 "FAIL  what was read is not of the form this check judges: hostendpoints" runner check \
    "hostendpoints=.items[0].spec |= ($spec)"
done
case_ "a host endpoint spec with ports and profiles Felix accepts" 0 "ok    no host endpoint outside that policy" runner check \
  'hostendpoints=.items[0].spec += {profiles: ["p1"], ports: [{name: "https", port: 443, protocol: "TCP"}], expectedIPs: ["192.0.2.20", "2001:db8::20"]}'
case_ "an annotation with a time and a generation Calico reads" 0 "ok    no host endpoint outside that policy" runner check \
  'hostendpoints=.items[0].metadata |= (.labels = {} | .annotations = {"projectcalico.org/metadata": "{\"name\":\"node-1-eth0\",\"generation\":3,\"creationTimestamp\":\"2026-12-15T10:00:00Z\",\"labels\":{\"role\":\"hostendpoint\"}}"})'
for note in '{\"Labels\":{\"role\":\"other\"}}' '{\"labels\":{\"role\":\"other\"},\"\\u006cabels\":{}}' \
  '{\"creationTimestamp\":\"x\"}' '{\"creationTimestamp\":\"\"}' '{\"creationTimestamp\":\"2026-02-31T00:00:00Z\"}' \
  '{\"generation\":1.5}' '{\"generation\":1.0}' '{\"generation\":99999999999999999999}' \
  '{\"name\":\"another-endpoint\"}' \
  '{\"ownerReferences\":[{\"apiVersion\":\"v1\",\"kind\":\"Node\",\"name\":\"n\",\"uid\":\"not-a-uid\"}]}' '{\"name\":5}' '' '{ \"labels\": {} }'; do
  case_ "an annotation in a form the check does not judge: ${note:-empty}" 1 "FAIL  what was read could not be judged" runner check \
    "hostendpoints=.items[0].metadata.annotations = {\"projectcalico.org/metadata\": \"$note\"}"
done
case_ "labels given twice in the annotation" 1 "FAIL  what was read could not be judged" runner check \
  'hostendpoints=.items[0].metadata.annotations = {"projectcalico.org/metadata": "{\"labels\":{\"role\":\"hostendpoint\"},\"labels\":{\"x\":\"y\"}}"}'
case_ "labels in the annotation on another Calico" 1 "FAIL  what was read could not be judged" runner check \
  'hostendpoints=.items[0].metadata.annotations = {"projectcalico.org/metadata": "{\"labels\":{\"role\":\"hostendpoint\"}}"}' 'calicoversion=.spec.calicoVersion = "v3.27.0"'
case_ "ORCE's account named as a user or through a group is its own" 0 "ORCE's own account (xfsc-orce-sa) can create or enter pods in xfsc-orce-dev" runner check \
  'clusterrbac=.items |= map(select(.metadata.name != "xfsc-orce-dev-deployer-binding"))' \
  'rbac=.items += [{kind: "RoleBinding", metadata: {name: "as-user", namespace: "xfsc-orce-dev"}, roleRef: {kind: "ClusterRole", name: "xfsc-orce-dev-deployer"}, subjects: [{kind: "User", name: "system:serviceaccount:xfsc-orce-dev:xfsc-orce-sa"}]}]'
case_ "a group whose name is only part of a service-account group is not ORCE's" 0 "!note  ORCE's own account" runner check \
  'clusterrbac=.items |= map(select(.metadata.name != "xfsc-orce-dev-deployer-binding"))' \
  'rbac=.items += [{kind: "RoleBinding", metadata: {name: "part", namespace: "xfsc-orce-dev"}, roleRef: {kind: "ClusterRole", name: "xfsc-orce-dev-deployer"}, subjects: [{kind: "Group", name: "system:serviceaccounts:xfsc-orce"}, {kind: "Group", name: "system"}]}]'
case_ "a group of every service account is ORCE's" 0 "ORCE's own account (xfsc-orce-sa) can create or enter pods in xfsc-orce-dev" runner check \
  'clusterrbac=.items |= map(select(.metadata.name != "xfsc-orce-dev-deployer-binding"))' \
  'rbac=.items += [{kind: "RoleBinding", metadata: {name: "all", namespace: "xfsc-orce-dev"}, roleRef: {kind: "ClusterRole", name: "xfsc-orce-dev-deployer"}, subjects: [{kind: "Group", name: "system:serviceaccounts"}]}]'
case_ "exec into any resource counts as entering ORCE's pod" 0 "ServiceAccount xfsc-orce-dev/exec-sa" runner check \
  'rbac=.items += [{kind: "Role", metadata: {name: "ex"}, rules: [{resources: ["*/exec"], verbs: ["create"]}]}, {kind: "RoleBinding", metadata: {name: "ex", namespace: "xfsc-orce-dev"}, roleRef: {kind: "Role", name: "ex"}, subjects: [{kind: "ServiceAccount", name: "exec-sa", namespace: "xfsc-orce-dev"}]}]'
for rule in '{resources: ["*/portforward"], verbs: ["create"]}' '{resources: ["services/*"], verbs: ["create"]}' \
  '{resources: ["secrets"], verbs: ["get"]}' '{resources: ["pods/portforward"], verbs: ["create"]}' '{resources: ["services/proxy"], verbs: ["get"]}' \
  '{resources: ["pods/*"], verbs: ["create"]}' '{resources: ["*/proxy"], verbs: ["create"]}' '{resources: ["nodes/*"], verbs: ["patch"]}' '{resources: ["pods/exec"], verbs: ["get"]}' \
  '{resources: ["serviceaccounts/token"], verbs: ["create"]}'; do
  case_ "a role with $rule counts as passing for ORCE" 0 "ClusterRole-bound User rule-holder" runner check \
    "clusterrbac=.items += [{kind: \"ClusterRole\", metadata: {name: \"r\"}, rules: [$rule]}, {kind: \"ClusterRoleBinding\", metadata: {name: \"r\"}, roleRef: {kind: \"ClusterRole\", name: \"r\"}, subjects: [{kind: \"User\", name: \"ClusterRole-bound User rule-holder\"}]}]"
done
case_ "the same labels in both places" 0 "ok    no host endpoint outside that policy" runner check \
  'hostendpoints=.items[0].metadata.annotations = {"projectcalico.org/metadata": "{\"labels\":{\"role\":\"hostendpoint\"}}"}'
case_ "a role binding without the account's namespace is ORCE's own account" 0 "ORCE's own account (xfsc-orce-sa) can create or enter pods in xfsc-orce-dev" runner check \
  'clusterrbac=.items |= map(select(.metadata.name != "xfsc-orce-dev-deployer-binding"))' \
  'rbac=.items += [{kind: "RoleBinding", metadata: {name: "quiet", namespace: "xfsc-orce-dev"}, roleRef: {kind: "ClusterRole", name: "xfsc-orce-dev-deployer"}, subjects: [{kind: "ServiceAccount", name: "xfsc-orce-sa"}]}]'
case_ "policy types spelt otherwise" 1 "FAIL  what was read is not of the form this check judges: calico networkpolicies" runner check \
  'calico=.items += [{metadata: {namespace: "apps", name: "default.np"}, spec: {egress: [{action: "Allow"}], types: ["egress"]}}]'

echo "== the part installed, and the rehearsal's own claim"
case_ "check-installed with nothing installed" 1 "FAIL  " runner check-installed
case_ "check-installed with the runner part as apply leaves it" 0 "ok    " runner check-installed "tiers=$tier" "global=$gnps"
case_ "check-installed with a rule changed" 1 "FAIL  " runner check-installed "tiers=$tier" "global=$gnps | .items[-1].spec.egress[2].action = \"Allow\""
case_ "check of the edge part" 0 "ok    " edge check
for hep in '.items[0].spec.unknown = 1' '.items[0].spec.ports = [{name: "a", port: 1, protocol: "tcp"}]' \
  '.items[0].metadata.annotations = {"projectcalico.org/metadata": "{\"Labels\":{}}"}'; do
  case_ "the edge part does not judge host endpoints: $hep" 0 "ok    " edge check "hostendpoints=$hep"
  case_ "  nor the runner part with HOST_ENDPOINTS=no" 0 "note  HOST_ENDPOINTS=no" runner check "hostendpoints=$hep" HOST_ENDPOINTS=no
done
case_ "check-installed with the edge part as apply leaves it" 0 "ok    " edge check-installed "networkpolicies=$np"
case_ "check-installed with another address shut" 1 "FAIL  " edge check-installed \
  "networkpolicies=$np | .items[-1].spec.egress[0].to[0].ipBlock.except = [\"192.0.2.99/32\"]"
case_ "REHEARSAL=1 on nodes that kind did not make" 2 "REHEARSAL=1 is for the rehearsal's own kind cluster" runner check \
  'nodes=.items[0].spec.providerID = "ionos://x"'
case_ "a documentation address outside a rehearsal" 1 "RUNNER_CIDR is not a public address" runner render REHEARSAL=
case_ "  the last one of them without a providerID" 2 "REHEARSAL=1 is for the rehearsal's own kind cluster" runner check \
  'nodes=.items += [.items[0] | .metadata.name = "later" | del(.spec.providerID)]'

echo "== outside the rehearsal every way to the runner must be covered"
public=192.0.0.9/32 public_node=192.0.0.10/32
out=(REHEARSAL= RUNNER_CIDR="$public" RUNNER_NODE_CIDRS="$public_node")
hosts="FAIL  HOST_ENDPOINTS=no: the nodes and their 2 host-network pods still reach the runner"
ports="FAIL  no node of zone A given: the runner's NodePort there is not refused"
whole="ok    the whole part is installed, as these values render it"
confirms="note  nodes of zone A given: 1. Zone A is not read here: that these are all of them, the operator confirms"
case_ "check with everything covered" 0 "$confirms" runner check "${out[@]}"
case_ "check-installed with everything covered" 0 "$whole" runner check-installed "tiers=$tier" "global=$(gnps_for "$public" "$public_node" yes)" "${out[@]}"
says_ "$confirms"
case_ "the same node given twice is one" 0 "$confirms" runner check "${out[@]}" RUNNER_NODE_CIDRS="$public_node $public_node"
case_ "check without the nodes" 1 "$hosts" runner check "${out[@]}" HOST_ENDPOINTS=no
case_ "check without zone A's nodes" 1 "$ports" runner check "${out[@]}" RUNNER_NODE_CIDRS= RUNNER_NODE_PORT=
case_ "check-installed without the nodes, installed so" 1 "$hosts" runner check-installed "${out[@]}" HOST_ENDPOINTS=no \
  "tiers=$tier" "global=$(gnps_for "$public" "$public_node" no)"
says_ "$whole"
case_ "check-installed without zone A's nodes, installed so" 1 "$ports" runner check-installed "${out[@]}" RUNNER_NODE_CIDRS= RUNNER_NODE_PORT= \
  "tiers=$tier" "global=$(gnps_for "$public" "" yes)"
says_ "$whole"
case_ "apply without the nodes" 1 "$hosts" runner apply "${out[@]}" HOST_ENDPOINTS=no
says_ "FAIL  nothing was written"; left_ ""
case_ "apply without zone A's nodes" 1 "$ports" runner apply "${out[@]}" RUNNER_NODE_CIDRS= RUNNER_NODE_PORT=
says_ "FAIL  nothing was written"; left_ ""
case_ "apply with everything covered" 0 "$whole" runner apply "${out[@]}" "whole=.global = ({} | $(gnps_for "$public" "$public_node" yes)).items"
left_ "ztd-egress=own ztd-egress.runner=own ztd-egress.runner-hosts=own"
case_ "the edge part asks for neither" 0 "ok    " edge check REHEARSAL= ZONE_B_EDGE_CIDR="$public" HOST_ENDPOINTS= RUNNER_NODE_CIDRS= RUNNER_NODE_PORT=
for mode in check check-installed; do
  case_ "$mode in the rehearsal without the nodes" 0 "note  ${hosts#FAIL  }" runner "$mode" HOST_ENDPOINTS=no "tiers=$tier" "global=$(gnps_for "$runner" "$node" no)"
  case_ "$mode in the rehearsal without zone A's nodes" 0 "note  ${ports#FAIL  }" runner "$mode" RUNNER_NODE_CIDRS= RUNNER_NODE_PORT= \
    "tiers=$tier" "global=$(gnps_for "$runner" "" yes)"
done

echo "== apply undoes what it created, and nothing else"
np_is=networkpolicy/xfsc-orce-no-zone-b-edge gnp_is=globalnetworkpolicy/ztd-egress.runner
own_uid=0000aaaa-0000-4000-8000-00000000000   # and a digit: 1 the tier, 2 and 3 its policies, 4 the edge policy
tier_own="tier/ztd-egress (UID ${own_uid}1)" gnp_own="$gnp_is (UID ${own_uid}2)" np_own="$np_is (UID ${own_uid}4)"
by_hand="Nothing more was deleted: reconcile it by hand."
also="Also created by this run, as read now:" none="Nothing else that this run created is left"
same="there, its spec unchanged"
kept="note  $tier_own stays. As read now it is the one this run created, its spec unchanged, with no policy in it, so it changes nothing: apply again completes the part, withdraw removes it"
done_="note  nothing else that this run created is left"
all_own="ztd-egress=own ztd-egress.runner=own ztd-egress.runner-hosts=own"
again_() { # again_ <mode> <exit status> <a line it must have> <what is left>: another run on what the last case left, where nothing happens
  : >"$work/fix/at"; rm -f -- "${work:?}/fix/once" "${work:?}/fix/notified"
  got="$(run_ "$1" "${part_:-runner}" 2>&1; echo "exit=$?")"
  if [ "${got##*exit=}" = "$2" ] && grep -qF -- "$3" <<<"$got"; then passed "  then $1: $3"; else not_passed "  then $1, expected exit $2 and: $3"; fi
  left_ "$4"
}
case_ "apply the edge part" 0 "$whole" edge apply; left_ "xfsc-orce-no-zone-b-edge=own"
case_ "  again, on the whole part" 0 "note  $np_is is there already, and is not written" edge apply "networkpolicies=$np"
case_ "apply the runner part" 0 "$whole" runner apply; left_ "$all_own"
got="$(jq -rs '[.[].items[] | select(.metadata.uid != null) | "\(.metadata.name) \(.metadata.labels["projectcalico.org/tier"] // "-") \(.metadata.annotations["ztd.facis.io/apply-run"] // "" | test("^[0-9a-f]{32}$"))"] | join(", ")' \
  "$work/fix/tiers.json" "$work/fix/global.json")"
if [ "$got" = "ztd-egress - true, ztd-egress.runner ztd-egress true, ztd-egress.runner-hosts ztd-egress true" ]; then passed "  in Calico's stored form: the tier's label on the policies, and the run's id"
else not_passed "  in Calico's stored form: the tier's label on the policies, and the run's id"; fi
case_ "  again, on the whole part" 0 "note  $gnp_is is there already, and is not written" runner apply "tiers=$tier" "global=$gnps"
for mode in check apply; do
  case_ "$mode on another Calico than the one whose stored form is known" 1 "FAIL  Calico is a v3.30, in whose stored form apply writes the part" runner "$mode" 'calicoversion=.spec.calicoVersion = "v3.31.0"'; left_ ""
done
case_ "  which the installed part does not depend on" 0 "$whole" runner check-installed "tiers=$tier" "global=$gnps" 'calicoversion=.spec.calicoVersion = "v3.31.0"'
case_ "  nor the edge part" 0 "$whole" edge apply 'calicoversion=.spec.calicoVersion = "v3.31.0"'

# A creation the API server refused: nothing can arrive. This run's policies go, the tier stays.
for why in Forbidden BadRequest Unauthorized Invalid Invalid-by-policy Invalid-no-causes Invalid-bare; do
  case_ "a creation is refused: $why" 1 "note  the cluster refused globalnetworkpolicy/ztd-egress.runner-hosts: that write stored nothing" runner apply "at:=create ztd-egress.runner-hosts $why"
  says_ "note  $gnp_is removed again"; says_ "$kept"; says_ "$done_"; left_ "ztd-egress=own"
done
again_ apply 0 "$whole" "$all_own"; says_ "note  tier/ztd-egress is there already, and is not written"
case_ "the first policy is refused: the tier is left alone" 1 "$kept" runner apply "at:=create ztd-egress.runner early"; left_ "ztd-egress=own"
again_ withdraw 0 "ok    nothing of this part is left" ""
case_ "the tier is refused: nothing is left" 1 "$done_" runner apply "at:=create ztd-egress early"; left_ ""
case_ "the edge policy is refused" 1 "$done_" edge apply "at:=create xfsc-orce-no-zone-b-edge early"; left_ ""
case_ "a tier that was there before the run is not spoken of" 1 "~tier/ztd-egress stays" runner apply "tiers=$tier | .items[-1].metadata.uid = \"0000bbbb-0000-4000-8000-000000000009\"" "at:=create ztd-egress.runner-hosts early"
says_ "note  $gnp_is removed again"; left_ "ztd-egress=other"

# A creation that gave neither a UID nor such a refusal: nothing at all is deleted.
unsure_() { # unsure_ <kind/name>: what the line about it starts with
  echo "FAIL  whether $1 was stored is not known, as the cluster gave neither its UID nor a refusal that proves it was not."
}
arrive="and the write may still arrive, so nothing was deleted; check says later whether it did: reconcile it by hand."
hosts_is=globalnetworkpolicy/ztd-egress.runner-hosts
for why in AlreadyExists InternalError ServerTimeout TooManyRequests NotFound Timeout webhook retried other-file other-name refused-connection EOF silent; do
  case_ "a creation that may have been stored: $why" 1 "$(unsure_ "$hosts_is") It is not there now, $arrive $also $tier_own: $same; $gnp_own: $same" runner apply "at:=create ztd-egress.runner-hosts $why"
  left_ "ztd-egress=own ztd-egress.runner=own"
done
case_ "the answer to a creation is lost" 1 "$(unsure_ "$hosts_is") It is there now, with this run's id, $arrive $also $tier_own: $same; $gnp_own: $same" runner apply "at:=create ztd-egress.runner-hosts lost"
left_ "$all_own"
case_ "  of the tier" 1 "$(unsure_ tier/ztd-egress) It is there now, with this run's id, $arrive $none" runner apply "at:=create ztd-egress lost"; left_ "ztd-egress=own"
case_ "  of the edge policy" 1 "$(unsure_ "$np_is") It is there now, with this run's id, $arrive $none" edge apply "at:=create xfsc-orce-no-zone-b-edge lost"; left_ "xfsc-orce-no-zone-b-edge=own"
case_ "  and what it stored cannot be read" 1 "$(unsure_ "$gnp_is") It could not be read, $arrive $also $tier_own: $same" runner apply $'at:=create ztd-egress.runner lost\ncreate ztd-egress.runner blind'
left_ "ztd-egress=own ztd-egress.runner=own"
case_ "an answer with part of a UID" 1 "$(unsure_ "$gnp_is")" runner apply "at:=create ztd-egress.runner half-a-UID"; left_ "ztd-egress=own ztd-egress.runner=own"
case_ "a creation arrives after the run" 1 "$(unsure_ "$hosts_is") It is not there now, $arrive $also $tier_own: $same; $gnp_own: $same" runner apply "at:=create ztd-egress.runner-hosts behind"
left_ "ztd-egress=own ztd-egress.runner=own"; FIX="$work/fix" "$work/bin/cluster" arrive; got="what arrived"; left_ "$all_own"
again_ withdraw 0 "ok    nothing of this part is left" ""
case_ "  the runner's policy, whose tier is there" 1 "$(unsure_ "$gnp_is")" runner apply "at:=create ztd-egress.runner behind"
FIX="$work/fix" "$work/bin/cluster" arrive; got="what arrived"; left_ "ztd-egress=own ztd-egress.runner=own"
again_ apply 0 "$whole" "$all_own"
case_ "  the edge policy" 1 "$(unsure_ "$np_is")" edge apply "at:=create xfsc-orce-no-zone-b-edge behind"; left_ ""
for what in foreign unmarked; do   # with the mark of another run, and with none
  case_ "somebody creates the edge policy between the read and the write ($what)" 1 \
    "$(unsure_ "$np_is") It is there now, without this run's id, $arrive $none" edge apply "at:=create xfsc-orce-no-zone-b-edge $what"
  left_ "xfsc-orce-no-zone-b-edge=other"
  case_ "somebody creates the runner's policy between the read and the write ($what)" 1 \
    "$(unsure_ "$gnp_is") It is there now, without this run's id, $arrive $also $tier_own: $same" runner apply "at:=create ztd-egress.runner $what"
  left_ "ztd-egress=own ztd-egress.runner=other"
done
says_ "look at who created what is there first: withdraw removes by name, whoever created it"

# The UID came: it is this run's object, whatever the exit status, and only that one goes.
case_ "a failure after the answer, runner part" 1 "note  $gnp_is removed again" runner apply "at:=create ztd-egress.runner late"
says_ "FAIL  the write of $gnp_is failed"; says_ "$kept"; left_ "ztd-egress=own"
case_ "a failure after the answer, edge part" 1 "note  $np_is removed again" edge apply "at:=create xfsc-orce-no-zone-b-edge late"; left_ ""
gone="is there, but is not the one this run created, which had the UID"
fails="create ztd-egress.runner-hosts early"
case_ "another object with this run's id is in the place of the runner's policy before it is read" 1 "FAIL  $gnp_is $gone ${own_uid}2. $by_hand $also $tier_own: $same" \
  runner apply $'at:=create ztd-egress.runner twin\n'"$fails"
left_ "ztd-egress=own ztd-egress.runner=other"
case_ "  just before its deletion" 1 "FAIL  $gnp_is $gone ${own_uid}2. $by_hand $also $tier_own: $same" runner apply $'at:=delete ztd-egress.runner twin\n'"$fails"
left_ "ztd-egress=own ztd-egress.runner=other"
case_ "  and between two tries to delete it" 1 "FAIL  $gnp_is $gone ${own_uid}2. $by_hand $also $tier_own: $same" runner apply $'at:=delete ztd-egress.runner stuck-then-twin\n'"$fails"
left_ "ztd-egress=own ztd-egress.runner=other"
case_ "  in the place of the edge policy before it is read" 1 "FAIL  $np_is $gone ${own_uid}4. $by_hand $none" edge apply $'at:=create xfsc-orce-no-zone-b-edge twin\ncreate xfsc-orce-no-zone-b-edge late'
left_ "xfsc-orce-no-zone-b-edge=other"
case_ "  just before its deletion" 1 "FAIL  $np_is $gone ${own_uid}4. $by_hand $none" edge apply $'at:=create xfsc-orce-no-zone-b-edge late\ndelete xfsc-orce-no-zone-b-edge twin'
left_ "xfsc-orce-no-zone-b-edge=other"
case_ "  and between two tries to delete it" 1 "FAIL  $np_is $gone ${own_uid}4. $by_hand $none" edge apply $'at:=create xfsc-orce-no-zone-b-edge late\ndelete xfsc-orce-no-zone-b-edge stuck-then-twin'
left_ "xfsc-orce-no-zone-b-edge=other"
case_ "another object without the id just before the deletion" 1 "FAIL  $gnp_is $gone ${own_uid}2. $by_hand $also $tier_own: $same" runner apply $'at:=create ztd-egress.runner late\ndelete ztd-egress.runner swap'
left_ "ztd-egress=own ztd-egress.runner=other"
case_ "an object that cannot be read is left, with all before it" 1 "FAIL  $gnp_own could not be read, so whether it is still the one this run created is not known. $by_hand $also $tier_own: $same" \
  runner apply $'at:=create ztd-egress.runner late\ncreate ztd-egress.runner blind'
left_ "ztd-egress=own ztd-egress.runner=own"
case_ "an object that cannot be deleted" 1 "FAIL  $gnp_own could not be removed again. $by_hand $also $tier_own: $same" \
  runner apply $'at:=create ztd-egress.runner late\ndelete ztd-egress.runner stuck'
left_ "ztd-egress=own ztd-egress.runner=own"
case_ "an object that somebody deleted" 1 "note  $gnp_is is gone already" runner apply $'at:=create ztd-egress.runner late\ncreate ztd-egress.runner gone'; left_ "ztd-egress=own"
case_ "the runner's policy is changed after its creation" 1 "FAIL  $gnp_own was changed (generation 2) after this run created it. $by_hand $also $tier_own: $same" \
  runner apply $'at:=create ztd-egress.runner edit\ncreate ztd-egress.runner late'
left_ "ztd-egress=own ztd-egress.runner=own"
case_ "  and the edge policy" 1 "FAIL  $np_own was changed (generation 2) after this run created it. $by_hand $none" \
  edge apply $'at:=create xfsc-orce-no-zone-b-edge edit\ncreate xfsc-orce-no-zone-b-edge late'
left_ "xfsc-orce-no-zone-b-edge=own"
case_ "  and between the read and the deletion" 1 "FAIL  $gnp_own was changed just before its deletion, and stays. $by_hand $also $tier_own: $same" \
  runner apply $'at:=create ztd-egress.runner late\ndelete ztd-egress.runner label'
left_ "ztd-egress=own ztd-egress.runner=own"

# Whenever somebody's policy enters the tier, it keeps its tier: apply never deletes that one, and says
# that it is not empty.
guests="FAIL  $tier_own stays, and holds policies that are not of this run, which need it: GlobalNetworkPolicy/guest: reconcile it by hand. $none"
case_ "somebody's policy enters the tier before the undoing" 1 "$guests" runner apply $'at:=create ztd-egress.runner guest\ncreate ztd-egress.runner late'; left_ "ztd-egress=own guest=other"
case_ "  while it deletes" 1 "$guests" runner apply $'at:=create ztd-egress.runner late\ndelete ztd-egress.runner guest'; left_ "ztd-egress=own guest=other"
case_ "  while it reads" 1 "$guests" runner apply $'at:=create ztd-egress.runner late\nread ztd-egress.runner guest'; left_ "ztd-egress=own guest=other"
case_ "  before a tier would be deleted, which is never asked for" 1 "$kept" runner apply $'at:=create ztd-egress.runner late\ndelete ztd-egress guest'; left_ "ztd-egress=own"

case_ "  and which are in it cannot be read" 1 "FAIL  $tier_own stays, and which policies are in it could not be read: reconcile it by hand. $none" \
  runner apply $'at:=create ztd-egress.runner unlisted\n'"$fails"; left_ "ztd-egress=own"
case_ "  a policy of the part that was there before its tier" 1 "FAIL  $tier_own stays, and holds policies that are not of this run, which need it: GlobalNetworkPolicy/ztd-egress.runner: reconcile" \
  runner apply "global=$(gnps_for "$runner" "$node" no)" "at:=$fails"; left_ "ztd-egress=own"

# The tier is read before it is spoken of: what is said of it is true, and only of an untouched one that apply or withdraw go on.
tier_() { # tier_ <what> <the line> <what happens to the tier> <what is left>: the next policy is refused, as is the first
  local at
  for at in ztd-egress.runner ztd-egress.runner-hosts; do
    case_ "the tier $1, $at refused" 1 "$2" runner apply "at:=create ztd-egress $3"$'\n'"create $at early"
    if grep -qE "it changes nothing|apply again|note  nothing else that this run created is left" <<<"$got"; then not_passed "  and recommends nothing"; else passed "  and recommends nothing"; fi
    left_ "$4"
  done
}
tier_ "was replaced by another with this run's id" "FAIL  tier/ztd-egress $gone ${own_uid}1. $by_hand $none" twin "ztd-egress=other"
tier_ "was deleted" "FAIL  $tier_own is not there any more, and this run did not remove it: reconcile it by hand. $none" gone ""
tier_ "was changed" "FAIL  $tier_own was changed (generation 2) after this run created it. $by_hand $none" edit "ztd-egress=own"
tier_ "cannot be read" "FAIL  $tier_own could not be read, so whether it is still the one this run created is not known. $by_hand $none" blind "ztd-egress=own"
# And so are the objects that another ending names.
for what in "twin:gone, with another object in its place" "gone:gone" "edit:there, changed since" "blind:could not be read"; do
  case_ "a creation that may have been stored names its tier as it is: ${what#*:}" 1 "$(unsure_ "$gnp_is") It is not there now, $arrive $also $tier_own: ${what#*:}" \
    runner apply "at:=create ztd-egress ${what%%:*}"$'\ncreate ztd-egress.runner EOF'
  case_ "  and so does a policy that stops the undoing" 1 "FAIL  $gnp_own could not be removed again. $by_hand $also $tier_own: ${what#*:}" \
    runner apply "at:=create ztd-egress ${what%%:*}"$'\ndelete ztd-egress.runner stuck\n'"$fails"
done

case_ "the read before a write fails" 1 "FAIL  globalnetworkpolicy/ztd-egress.runner-hosts could not be read: undoing what this run created" \
  runner apply "at:=create ztd-egress.runner blind-ztd-egress.runner-hosts"
says_ "note  $gnp_is removed again"; says_ "$kept"; left_ "ztd-egress=own"

for signal in INT TERM HUP; do
  case_ "cut short by $signal once the UID is stored" 1 "FAIL  interrupted" runner apply "at:=create ztd-egress.runner signal-$signal"; says_ "$kept"; left_ "ztd-egress=own"
  case_ "  to the whole group" 1 "note  $gnp_is removed again" runner apply "at:=create ztd-egress.runner group-$signal"; says_ "$kept"; left_ "ztd-egress=own"
  case_ "  before there is a UID" 1 "$(unsure_ "$gnp_is") It is there now, with this run's id, $arrive $also $tier_own: $same" runner apply "at:=create ztd-egress.runner unanswered-group-$signal"
  says_ "FAIL  interrupted"; left_ "ztd-egress=own ztd-egress.runner=own"
  case_ "  and before anything is stored" 1 "$(unsure_ "$gnp_is") It is not there now, $arrive $also $tier_own: $same" runner apply "at:=create ztd-egress.runner behind-group-$signal"
  FIX="$work/fix" "$work/bin/cluster" arrive; left_ "ztd-egress=own ztd-egress.runner=own"
done
case_ "cut short by TERM, with somebody's policy there" 1 "$(unsure_ "$gnp_is") It is there now, without this run's id, $arrive $also $tier_own: $same" runner apply \
  $'at:=create ztd-egress.runner foreign\ncreate ztd-egress.runner cut'
says_ "FAIL  interrupted"; left_ "ztd-egress=own ztd-egress.runner=other"
case_ "a signal comes while a write runs that is then refused" 1 "note  the cluster refused $gnp_is: that write stored nothing" runner apply "at:=create ztd-egress.runner halted"
says_ "FAIL  interrupted"; left_ "ztd-egress=own"
if awk 'index($0, "      | Error from server (Forbidden)") == 1 { r = NR } /the cluster refused/ { u = NR } END { exit !(r && r < u) }' <<<"$got"; then
  passed "  and shows the refusal before it speaks of one"; else not_passed "  and shows the refusal before it speaks of one"; fi

case_ "a server message that holds lines like this script's" 1 "!$done_" \
  runner apply $'at:=create ztd-egress.runner late\ndelete ztd-egress.runner forged'
says_ "      | $done_"; says_ "      | y?y"; says_ "      | x?x?x?x?x no newline"
case_ "  and to withdraw" 1 "!ok    nothing of this part is left" runner withdraw "tiers=$tier" "global=$gnps" "at:=delete ztd-egress.runner-hosts forged"
says_ "      | ok    nothing of this part is left"
case_ "the part is written, and the check after it fails" 1 "FAIL  written, but the check after it does not hold" runner apply "whole=.global[0].spec.order = 5"
left_ "$all_own"
case_ "cut short during the check after the writes" 1 "$kept" runner apply "at:=read installed signal-TERM"
says_ "FAIL  interrupted"; left_ "ztd-egress=own"
for signal in signal-INT signal-TERM signal-HUP group-INT group-TERM group-HUP; do   # group: kubectl gets it as well
  case_ "a second signal while it undoes ($signal)" 1 "$done_" runner apply \
    $'at:=create ztd-egress.runner signal-INT\ndelete ztd-egress.runner '"$signal"
  if [ "$(grep -c "INT, TERM and HUP are ignored until that ends" <<<"$got")" = 1 ]; then passed "  and says once that it ignores them"
  else not_passed "  and says once that it ignores them"; fi
  left_ "ztd-egress=own"
done
case_ "  and while it reads what it has to undo" 1 "$done_" runner apply \
  $'at:=create ztd-egress.runner signal-INT\nread ztd-egress.runner group-TERM'
left_ "ztd-egress=own"
case_ "a first one while it undoes a write that failed" 1 "$done_" runner apply \
  $'at:=create ztd-egress.runner late\ndelete ztd-egress.runner group-TERM'
left_ "ztd-egress=own"
for posix in "" POSIXLY_CORRECT=1; do for signal in INT HUP; do   # not TERM: kubectl ends by it all the same
  case_ "$signal to the group at every request of the undoing${posix:+, in POSIX mode}" 1 "note  $gnp_is removed again" runner apply ${posix:+"$posix"} \
    $'at:=create ztd-egress.runner late\nread ztd-egress.runner every-group-'"$signal"$'\ndelete ztd-egress.runner every-group-'"$signal"
  says_ "$kept"; left_ "ztd-egress=own"
done; done
staged='{"items": [{"kind": "StagedNetworkPolicy", "metadata": {"name": "guest"}, "spec": {"tier": "ztd-egress"}}]}'
case_ "  and withdraw leaves that tier" 1 "FAIL  the tier holds policies that are not of this part, and stays: StagedNetworkPolicy/guest" runner withdraw "tiers=$tier" "staged.json:=$staged"
case_ "  or when its kinds cannot be read" 1 "FAIL  what else the tier holds could not be read, so it stays" runner withdraw "tiers=$tier" "staged.json:=broken"

# Nobody reads the output any more, as when a tee is gone with the Ctrl-C that cuts both short: the reader here ends
# at the first object written.
unread_() { # unread_ <what> <exit status> <what stderr must say> <what is left> <events>
  local rc
  files_; printf '%s' "$5" >"$work/fix/at"
  rc="$( { { run_ apply runner 2>"$work/stderr" 3>&-; echo "$?" >&3; } | sed '/^ok    tier.ztd-egress written$/q' >"$work/read"; } 3>&1)" || true
  got="$(cat "$work/read" "$work/stderr")"$'\n'"exit=$rc"
  if [ "$rc" = "$2" ] && grep -qF -- "$3" "$work/stderr" && grep -qF "ok    tier/ztd-egress written" "$work/read"; then passed "$1"; else not_passed "$1: expected exit $2 and on stderr: $3"; fi
  left_ "$4"
}
unread_ "nobody reads the output: the part is finished" 0 "$whole" "$all_own" ""
unread_ "  a write fails" 1 "$kept" "ztd-egress=own" "create ztd-egress.runner-hosts early"
unread_ "  a signal comes" 1 "$kept" "ztd-egress=own" "create ztd-egress.runner signal-INT"
for signal in "" signal-INT; do   # the same without the error output: a kubectl that writes to it would die
  files_; echo "create ztd-egress.runner ${signal:-warn}" >"$work/fix/at"
  run_ apply runner 2>&1 | sed '/^ok    tier.ztd-egress written$/q' >"$work/read" || true
  got="$(cat "$work/read")"
  says_ "ok    tier/ztd-egress written"; if [ -n "$signal" ]; then left_ "ztd-egress=own"; else left_ "$all_own"; fi
done
# Read by nobody from the start: it ends before anything is written, or is whole.
files_; run_ apply runner 2>/dev/null | true || true
got=""; case "$(jq '.items | map(select(.metadata.uid != null)) | length' "$work/fix/global.json")" in 0|2) passed "nobody reads from the start: none or all" ;; *) not_passed "nobody reads from the start: none or all" ;; esac

echo "== no kubectl reads the caller's preferences"
for command in "policy.sh check runner" "policy.sh apply runner" "policy.sh apply edge" "policy.sh withdraw runner" "policy.sh withdraw edge" "sa-role.sh plan"; do for set in "" KUBERC=/elsewhere/kuberc; do
  files_; echo "create ztd-egress.runner-hosts early" >"$work/fix/at"
  read -r script mode part <<<"$command"
  got="$(run_ "$mode" "$part" ${set:+"$set"} 2>&1)" || true
  if [ -e "$work/fix/preferences" ]; then not_passed "$command${set:+, with a KUBERC of the caller}: $(head -1 "$work/fix/preferences")"; else passed "$command${set:+, with a KUBERC of the caller}"; fi
done; done
script=""

echo "== the errors of kubectl, as they come"
for mode in check apply; do
  files_; : >"$work/fix/sign-in"
  got="$({ run_ "$mode" runner 2>&1; echo "exit=$?"; } | while IFS= read -r l; do
    echo "$l"; case "$l" in "      | sign in with the code 1234") : >"$work/fix/signed-in" ;; esac; done)"
  if [ "${got##*exit=}" = 0 ]; then passed "$mode waits for a sign-in, and shows what it asks for"; else not_passed "$mode waits for a sign-in, and shows what it asks for"; fi
done
files_
got="$(script=sa-role.sh run_ plan "" 2>&1; echo "exit=$?")"
if [ "${got##*exit=}" = 2 ] && grep -qF "sa-role.sh: cannot read" <<<"$got" && grep -q "^      | " <<<"$got" && ! grep -q "stand-in" <<<"$(grep -v "^      | " <<<"$got")"; then
  passed "sa-role.sh marks them too"; else not_passed "sa-role.sh marks them too"; fi

# marks_ <what> <exit status> <what it shows> <script>: a command alone, in a process group of its own, $$ in the script
marks_() {
  # shellcheck disable=SC2016  # the variables are the inner shell's own
  got="$(bash -c 'set -m; bash -c '\''. "$1"; trap : INT; group=$$ quoting bash -c "$2"'\'' marks "$@" & set +m; wait $!' marks "$here/quoting.sh" "$4" 2>&1; echo "exit=$?")"
  if [ "$got" = "$3"$'\n'"exit=$2" ]; then passed "$1"; else not_passed "$1"; fi
}
marks_ "the exit status is the command's" 7 "      | one" 'echo one >&2; exit 7'
# shellcheck disable=SC2016  # the variable is the inner shell's own
marks_ "what it says after a signal to the whole group is shown" 3 $'      | before\n      | after' 'trap "" INT; echo before >&2; /bin/sleep 1; kill -INT -- "-$group"; /bin/sleep 0.2; echo after >&2; exit 3'
# shellcheck disable=SC2016  # the variables are the inner shell's own
got="$( { bash -c '. "$1"; quoting bash -c "for _ in 1 2 3 4; do /bin/sleep 0.2; echo one >&2 || exit 9; done; exit 4" 2>&1; echo "exit=$?" >&3' marks "$here/quoting.sh" | true; } 3>&1)" || true
if [ "${got##*exit=}" = 4 ]; then passed "it can go on saying things when nobody reads them"; else not_passed "it can go on saying things when nobody reads them"; fi
# In POSIX mode Bash names the signals otherwise where a script asks what it ignores.
# shellcheck disable=SC2016  # the variables are the inner shells' own
for posix in "" POSIXLY_CORRECT=1; do for signal in INT TERM HUP; do
  mode="${posix:+, in POSIX mode}"
  got="$(env ${posix:+"$posix"} bash -c '. "$1"; trap "" "$2"; x="$(quoting bash -c "kill -$2 \$\$; echo goes on >&2" 2>&1)"; echo "$x, $?"; quoting bash -c "kill -$2 \$\$; echo goes on >&2"' marks "$here/quoting.sh" "$signal" 2>&1; echo "exit=$?")"
  if [ "$got" = $'      | goes on, 0\n      | goes on\nexit=0' ]; then passed "a command goes on ignoring $signal where the caller ignores it$mode"; else not_passed "a command goes on ignoring $signal where the caller ignores it$mode"; fi
  # One signal ignored is not the others, and a handler whose text has the words of an ignored signal is a handler.
  for caller in 'trap : "$2"' 'trap "" INT TERM HUP; trap - "$2"' 'trap "'"echo '' SIG$signal; echo '' $signal"'" "$2"' 'trap "'"echo"$'\n'"trap -- '' $signal"$'\n'"trap -- '' SIG$signal"$'\n'"echo"'" "$2"'; do
    got="$(env ${posix:+"$posix"} bash -c '. "$1"; '"$caller"'; quoting bash -c "kill -$2 \$\$; echo goes on >&2"' marks "$here/quoting.sh" "$signal" 2>&1; echo "exit=$?")"
    case "$signal:$got" in INT:exit=130|TERM:exit=143|HUP:exit=129) passed "  and ends by it where the caller does not: ${caller//$'\n'/; }" ;; *) not_passed "  and ends by it where the caller does not: ${caller//$'\n'/; }" ;; esac
  done
done; done
# A handler taken for an ignored signal shows when the signal comes to the whole group: it would end what prints the last
# line of the marking, which then waits for a program that keeps the error output open.
for posix in "" POSIXLY_CORRECT=1; do for signal in INT TERM HUP; do for form in "SIG$signal" "$signal"; do
  seconds=$SECONDS
  # shellcheck disable=SC2016  # the variables are the inner shells' own
  got="$(env ${posix:+"$posix"} bash -c '
    set -m
    bash -c '\''. "$1"; trap ": \"$3\"" "$2"; group=$$; export group
      quoting bash -c "(trap \"\" INT TERM HUP; exec /bin/sleep 20) </dev/null >/dev/null & echo one >&2; /bin/sleep 0.3; kill -$2 -- -\$group; /bin/sleep 5"; echo back'\'' marks "$@" & run=$!
    set +m; wait "$run"; kill -KILL -- "-$run"' marks "$here/quoting.sh" "$signal" "trap -- '' $form" 2>&1)" || true
  if [ "$got" = $'      | one\nback' ] && [ $((SECONDS - seconds)) -lt 10 ]; then passed "a handler with the words of an ignored $form is not one${posix:+, in POSIX mode}"
  else not_passed "a handler with the words of an ignored $form is not one${posix:+, in POSIX mode} ($((SECONDS - seconds)) s)"; fi
done; done; done
# shellcheck disable=SC2016  # the variables are the inner shell's own
got="$(bash -c '. "$1"; said() { local heard="$2"; quoting bash -c "echo one >&2; echo two >&2; exit 5"; }; said "$@"; echo "$?"; cat "$2"' marks "$here/quoting.sh" "$work/heard" 2>&1; echo "exit=$?")"
if [ "$got" = $'      | one\n      | two\n5\none\ntwo\nexit=0' ]; then passed "what it says is in the file the caller names too"; else not_passed "what it says is in the file the caller names too"; fi
seconds=$SECONDS
marks_ "a long line is cut" 0 "      | $(printf '%4000s' "" | tr ' ' '?') [cut]" 'printf "%80000s\n" "" | tr " " "\001" >&2'
[ $((SECONDS - seconds)) -lt 10 ] || not_passed "  it took $((SECONDS - seconds)) s"
seconds=$SECONDS
marks_ "a program it leaves behind with the same stderr is not waited for" 0 "      | one" '/bin/sleep 15 </dev/null >/dev/null & echo one >&2'
[ $((SECONDS - seconds)) -lt 10 ] || not_passed "  it was waited for"

echo "== a signal that comes again and again leaves no copy of the kubeconfig"
mkdir "$work/tmp"
# clears_ <what> <exit status> <command>: run on the files in $work/fix, and nothing of its own is left
clears_() {
  local mode part left
  read -r script mode part <<<"$3"
  got="$(run_ "$mode" "$part" TMPDIR="$work/tmp" 2>&1; echo "exit=$?")"; left="$(ls "$work/tmp")"; rm -rf -- "${work:?}/tmp"; mkdir "$work/tmp"
  if [ "${got##*exit=}" = "$2" ] && [ -z "$left" ]; then passed "$1, $3"; else not_passed "$1, $3: left ${left:-nothing}"; fi
}
for command in "policy.sh check runner" "sa-role.sh plan"; do
  # What a second signal could hit before the traps are set aside is short: five tries, and none may leave anything. Not
  # with INT: Bash changes its own handler for it around each wait, and a flood can leave it signalling itself for ever.
  for signal in TERM:143 HUP:129; do
    for try in 1 2 3 4 5; do files_; echo "${signal%:*}" >"$work/fix/burst"; clears_ "${signal%:*} again and again ($try)" "${signal#*:}" "$command"; done
  done
  status=0; [ "$command" = "policy.sh check runner" ] || status=2   # the stand-in has no dry run for sa-role.sh, which then ends on its own
  for signal in INT TERM HUP; do files_; echo "$signal" >"$work/fix/at-rm"; clears_ "$signal while it removes it" "$status" "$command"; done
done
script=""

echo "== a program that a request leaves behind, with the same stderr, holds nothing up"
# held_ <what> <exit status> <signal, or none, and at which request> <script and what it does>
held_() {
  local seconds=$SECONDS
  files_; echo "$3" >"$work/fix/holder"; clears_ "$1" "$2" "$4"
  [ $((SECONDS - seconds)) -lt 15 ] || not_passed "  it took $((SECONDS - seconds)) s"
  if [ -e "$work/fix/held" ]; then kill "$(cat "$work/fix/held")" 2>/dev/null || true; else not_passed "  no program was left behind"; fi
}
held_ "nothing else" 0 "none get namespaces" "policy.sh check runner"
for signal in INT:130 TERM:143; do
  held_ "a group ${signal%:*}" "${signal#*:}" "${signal%:*} get namespaces" "policy.sh check runner"
  held_ "a group ${signal%:*}" "${signal#*:}" "${signal%:*} get namespaces" "policy.sh check edge"
  held_ "a group ${signal%:*}" "${signal#*:}" "${signal%:*} get" "sa-role.sh plan"
  held_ "a group ${signal%:*} while it writes" 1 "${signal%:*} create -f" "policy.sh apply edge"
  says_ "FAIL  interrupted: undoing what this run created"; says_ "$(unsure_ "$np_is") It is not there now, $arrive $none"
done
script=""

echo "== what stops before anything is read"
# The guard of the scripts that an older Bash cannot run: their first command, before anything it could not parse.
# No such Bash is at hand in CI, and its version cannot be set: the guard's own text is run with the version array
# under another name.
for script in "$here/policy.sh" "$here/policy_test.sh" "$here/../verify-orce-runner-egress/verify.sh" "$here/../verify-zone-b-reset/verify.sh"; do
  # shellcheck disable=SC2016  # the variable is the guard's own text
  guard="$(awk '/^(#|$)/ && !on { next } { on = 1; print } /^fi$/ { exit }' "$script" | sed 's/BASH_VERSINFO/v/g; s/\$BASH_VERSION/an older one/')"
  got="" name="${script#"$here/"}"
  for v in "3 2" "4 0" "4 3" "4 4" "5 0"; do got+="$v: $(bash -c "v=($v); $guard"$'\necho runs' 2>&1; echo "exit=$?")"$'\n'; done
  if [ "$(grep -cE "^(3 2|4 0|4 3): ${name##*/}: needs Bash 4.4 or later, and this is an older one: " <<<"$got")" = 3 ] &&
    [ "$(grep -c '^exit=2$' <<<"$got")" = 3 ] && [ "$(grep -cE '^(4 4|5 0): runs$' <<<"$got")" = 2 ]; then passed "a Bash older than 4.4: $name"
  else not_passed "a Bash older than 4.4: $name"; fi
done
# A tree without the templates: render stops.
mkdir -p "$work/tree/scripts/orce-runner-egress"; cp "$here/policy.sh" "$work/tree/scripts/orce-runner-egress/"
got="$(env -i PATH="$PATH" REHEARSAL=1 ZONE_B_EDGE_CIDR=192.0.2.7/32 bash "$work/tree/scripts/orce-runner-egress/policy.sh" render edge 2>&1; echo "exit=$?")"
total=$((total + 1))
if [ "${got##*exit=}" = 1 ] && grep -qF "zone-b-edge.yaml could not be read" <<<"$got"; then echo "ok    a template that cannot be read"
else failed=$((failed + 1)); echo "FAIL  a template that cannot be read: expected exit 1"; shown "$got"; fi
# A jq older than 1.6 on PATH: the check is refused.
mkdir -p "$work/oldjq"
# shellcheck disable=SC2016  # the stand-in's own $1 and $@
printf '#!/usr/bin/env bash\n[ "$1" = --version ] && { echo jq-1.5; exit 0; }\nexec %s "$@"\n' "$(command -v jq)" >"$work/oldjq/jq"
chmod +x "$work/oldjq/jq"
got="$(env -i PATH="$work/oldjq:$work/bin:$PATH" FIX="$here/testdata" KUBE_CONTEXT=stand-in RUNNER_CIDR="$runner" HOST_ENDPOINTS=no \
  bash "$here/policy.sh" check runner 2>&1; echo "exit=$?")"
total=$((total + 1))
if [ "${got##*exit=}" = 2 ] && grep -qF "needs jq 1.6 or later, found jq-1.5" <<<"$got"; then echo "ok    jq older than 1.6"
else failed=$((failed + 1)); echo "FAIL  jq older than 1.6: expected exit 2"; shown "$got"; fi

echo
echo "$total cases, $failed failed"
[ "$failed" = 0 ]
