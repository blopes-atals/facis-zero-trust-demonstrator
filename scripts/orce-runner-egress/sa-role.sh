#!/usr/bin/env bash
# The rights of ORCE's service account (deployment/orce-runner-egress/orce-sa-role.yaml): the ClusterRoleBinding
# xfsc-orce-dev-deployer-binding, which lets xfsc-orce-sa create namespaces and Deployments in every namespace,
# replaced by a Role and a RoleBinding that only read, in xfsc-orce-dev.
#
#   sa-role.sh plan                               reads the cluster: the state, the account's rights, what apply would do
#   sa-role.sh apply BACKUP_DIR                   dry run: the same reads and checks, and the steps; writes nothing
#   sa-role.sh apply BACKUP_DIR --write           saves the binding into BACKUP_DIR, a directory it creates, creates the
#                                                 Role and RoleBinding, deletes the binding, and reads the rights back
#   sa-role.sh rollback BACKUP_DIR                dry run of the rollback
#   sa-role.sh rollback BACKUP_DIR --write        the binding again, from BACKUP_DIR, then the Role and RoleBinding
#                                                 removed, and the rights read back
#
# Only --write writes, and every write is checked before and after. When a step of apply fails, the run puts
# back what it took away and removes what it created. The ClusterRole xfsc-orce-dev-deployer stays, unbound,
# so the rollback is one object; BACKUP_DIR holds it too, in case it went meanwhile. A backup file is read once
# and must hold one object of the expected form: the binding of that ClusterRole to xfsc-orce-sa alone, and the
# ClusterRole with the rules it was read with on the cluster ORCE runs on. Anything else is refused, and what is
# written is built from what was checked: the ClusterRole with its name and rules only, no label.
#
# The names are fixed here. Anything else in their place (a binding with other subjects or another role, a
# Role or RoleBinding of that name that this script did not make) is refused before any write.
# Exit 0 when done or already done, 1 when a line says FAIL, 2 on a refusal before any write.
#
# KUBE_CONTEXT is required: the kubectl context of the caller's kubeconfig, copied once for the run so that
# every read and write goes to the cluster that was checked. Needs kubectl and jq; the Bash 3.2 of macOS is enough.
set -euo pipefail
export KUBERC=off   # kubectl's own preferences of the caller could make a write a dry run, or ask before a deletion

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
manifest="$root/deployment/orce-runner-egress/orce-sa-role.yaml"
die() { echo "sa-role.sh: $*" >&2; exit 2; }
usage="usage: sa-role.sh plan | apply BACKUP_DIR [--write] | rollback BACKUP_DIR [--write]"

mode="${1:-}" backup="${2:-}" write=no
case "$mode" in
  plan) [ $# -eq 1 ] || die "$usage" ;;
  apply|rollback)
    [ -n "$backup" ] || die "$usage"
    case "${3:-}" in "") ;; --write) write=yes ;; *) die "$usage" ;; esac
    [ $# -le 3 ] || die "$usage" ;;
  *) die "$usage" ;;
esac
command -v jq >/dev/null || die "needs jq"
command -v kubectl >/dev/null || die "needs kubectl"
[ -n "${KUBE_CONTEXT:-}" ] || die "KUBE_CONTEXT: the kubectl context"

ns=xfsc-orce-dev sa=xfsc-orce-sa
crb=xfsc-orce-dev-deployer-binding cr=xfsc-orce-dev-deployer
name=xfsc-orce-app
# Every kind by its group, so that no other resource of the same short name is meant.
k_crb=clusterrolebindings.rbac.authorization.k8s.io k_cr=clusterroles.rbac.authorization.k8s.io
k_role=roles.rbac.authorization.k8s.io k_rb=rolebindings.rbac.authorization.k8s.io
who="system:serviceaccount:$ns:$sa"

work="$(mktemp -d)"
# The copy of the kubeconfig goes however often a signal comes, but for SIGKILL: a Bash without these traps can end at the
# second one before its EXIT trap has run. They also end the run: without them it would go on after a signal that ended
# one command. policy_test.sh has each signal once, and again and again; INT only once, as a flood of it can hang Bash itself.
# shellcheck disable=SC2317,SC2329  # reached through the traps
clean() { trap '' INT TERM HUP; rm -rf "${work:?}"; }
trap clean EXIT
trap 'clean; exit 130' INT; trap 'clean; exit 143' TERM; trap 'clean; exit 129' HUP
(umask 077; kubectl config view --raw --flatten --minify --context "$KUBE_CONTEXT" >"$work/kubeconfig" 2>/dev/null) ||
  die "no context $KUBE_CONTEXT in the kubeconfig"
# shellcheck source=scripts/orce-runner-egress/quoting.sh disable=SC1091
. "$root/scripts/orce-runner-egress/quoting.sh"
k() { quoting kubectl --kubeconfig "$work/kubeconfig" --context "$KUBE_CONTEXT" "$@"; }

fail=0
good() { echo "ok    $1"; }
bad() { echo "FAIL  $1"; fail=1; }
say() { echo "      $1"; }

# The binding as it is meant to be today: the ClusterRole above, to the service account alone.
expected_binding() {
  jq -e --arg cr "$cr" --arg sa "$sa" --arg ns "$ns" \
    '.roleRef == {apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $cr}
     and .subjects == [{kind: "ServiceAccount", name: $sa, namespace: $ns}]' >/dev/null
}
# The ClusterRole as it was read on the cluster ORCE runs on: the only one the binding may be put back with.
expected_role() {
  jq -e '.aggregationRule == null and .rules == [
    {apiGroups: [""], resources: ["namespaces"], verbs: ["get", "list", "create", "delete"]},
    {apiGroups: [""], resources: ["configmaps", "services"], verbs: ["get", "list", "create", "patch", "delete"]},
    {apiGroups: ["apps"], resources: ["deployments"], verbs: ["get", "list", "create", "delete"]},
    {apiGroups: ["networking.k8s.io"], resources: ["ingresses", "ingressclasses"], verbs: ["get", "list", "create", "patch"]}]' >/dev/null
}
# What a stored object is, without what the server adds: compared and saved in this form.
stored() {
  jq -S '{apiVersion, kind, metadata: ({name: .metadata.name} + (if .metadata.namespace then {namespace: .metadata.namespace} else {} end)
          + (if (.metadata.labels // {}) != {} then {labels: .metadata.labels} else {} end)
          + (if (.metadata.annotations // {}) != {} then {annotations: .metadata.annotations} else {} end))}
         + (if .rules then {rules} else {} end) + (if .roleRef then {roleRef, subjects} else {} end)
         + (if .aggregationRule then {aggregationRule} else {} end)'
}
# The parts that decide the rights, to compare the cluster with the file.
rights() { jq -S '{kind, name: .metadata.name, labels: .metadata.labels, rules, roleRef, subjects}'; }

create() { k create -f - >/dev/null <<<"$1"; }   # an object given as text, never a file kubectl reads itself
get() { # kind name [namespace]: the stored object, or nothing when it is not there
  local out
  if out="$(k get "$1" "$2" ${3:+-n "$3"} -o json 2>"$work/err")"; then printf '%s\n' "$out" | stored
  elif grep -q NotFound "$work/err"; then :
  else cat "$work/err" >&2; die "could not read $1 $2"; fi
}

k get --raw /version >/dev/null 2>&1 || die "$KUBE_CONTEXT does not answer"
want="$(k create --dry-run=client -o json -f "$manifest" | jq -c 'if .items then .items[] else . end')" || die "cannot read $manifest"
want_role="$(jq -c 'select(.kind == "Role")' <<<"$want" | stored)"
want_rb="$(jq -c 'select(.kind == "RoleBinding")' <<<"$want" | stored)"

can() { # verb resource [namespace|-A]: yes or no, as the service account
  local args=(auth can-i "$1" "$2" --as="$who")
  case "${3:-}" in "") ;; -A) args+=(-A) ;; *) args+=(-n "$3") ;; esac
  local out
  out="$(k "${args[@]}" 2>/dev/null || true)"
  # The first word is the answer; an authorizer may add a reason after it ("no - RBAC: ...").
  out="${out%%[[:space:]]*}"
  echo "$out"
}
scope() { case "${1:-}" in "") echo cluster-wide ;; -A) echo "in every namespace" ;; *) echo "in $1" ;; esac; }
# The rights each state must give. RBAC changes reach the authorizer within a moment: read until they agree.
rights_are() { # applied|before
  local checks line verb res where expect seen
  if [ "$1" = applied ]; then
    checks="create deployments -A no
create deployments $ns no
create namespaces - no
patch configmaps $ns no
delete services $ns no
create pods $ns no
get deployments kube-system no
get deployments $ns yes
list configmaps $ns yes
get ingresses.networking.k8s.io $ns yes"
  else
    checks="create deployments -A yes
create namespaces - yes
patch configmaps $ns yes"
  fi
  while read -r verb res where expect; do
    [ "$where" = - ] && where=""
    for _ in $(seq 1 20); do
      seen="$(can "$verb" "$res" "$where")"
      [ "$seen" = "$expect" ] && break
      sleep 0.5
    done
    line="$verb $res $(scope "$where")"
    if [ "$seen" = "$expect" ]; then good "$sa may $line: $seen"; else bad "$sa may $line: ${seen:-no answer}, expected $expect"; fi
  done <<<"$checks"
}

# The state on the cluster, read once before any write.
k get namespace "$ns" -o name >/dev/null 2>&1 || die "no namespace $ns on $KUBE_CONTEXT"
k -n "$ns" get serviceaccount "$sa" -o name >/dev/null 2>&1 || die "no service account $sa in $ns"
have_crb="$(get "$k_crb" "$crb")"
have_cr="$(get "$k_cr" "$cr")"
have_role="$(get "$k_role" "$name" "$ns")"
have_rb="$(get "$k_rb" "$name" "$ns")"
ours() { [ -z "$1" ] || jq -e '.metadata.labels["app.kubernetes.io/managed-by"] == "orce-sa-role"' <<<"$1" >/dev/null; }
same() { [ "$(rights <<<"$1")" = "$(rights <<<"$2")" ]; }
ours "$have_role" || die "a Role $name is in $ns that sa-role.sh did not make: it is left alone"
ours "$have_rb" || die "a RoleBinding $name is in $ns that sa-role.sh did not make: it is left alone"
[ -z "$have_crb" ] || expected_binding <<<"$have_crb" ||
  die "$crb is not the binding of $cr to $sa alone: read it and decide by hand"
[ -z "$have_cr" ] || expected_role <<<"$have_cr" ||
  die "the ClusterRole $cr does not have the rules it was read with: read it and decide by hand"
# Any other binding that gives the account rights, to it or to a group it is in, is named: removing this one does
# not remove those.
others="$(k get "$k_crb,$k_rb" -A -o json | jq -r --arg sa "$sa" --arg ns "$ns" --arg crb "$crb" --arg name "$name" '
  # The two objects of this script are left out: the binding it replaces, and its RoleBinding only while that binds its
  # Role. A ServiceAccount subject without a namespace, in a RoleBinding, is of the namespace of that binding.
  .items[] | select((.kind == "ClusterRoleBinding" and .metadata.name == $crb) or (.kind == "RoleBinding"
      and .metadata.namespace == $ns and .metadata.name == $name and .roleRef == {apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: $name}) | not)
  | (if .kind == "RoleBinding" then .metadata.namespace else null end) as $home
  | select(any(.subjects[]?; (.kind == "ServiceAccount" and .name == $sa and (.namespace // $home) == $ns)
      or (.kind == "User" and .name == "system:serviceaccount:" + $ns + ":" + $sa)
      or (.kind == "Group" and (.name == "system:serviceaccounts:" + $ns or .name == "system:serviceaccounts" or .name == "system:authenticated"))))
  # Names come from the cluster: characters that move the cursor or hide text are shown as "?".
  | "\(.kind) \(.metadata.namespace // "-")/\(.metadata.name) -> \(.roleRef.kind)/\(.roleRef.name)"
  | gsub("[\\p{Cc}\\p{Cf}\\p{Co}\\p{Cn}\\p{Zl}\\p{Zp}]"; "?")')" ||
  die "the bindings of the cluster could not be read"

state() {
  if [ -n "$have_crb" ] && [ -z "$have_role$have_rb" ]; then echo before
  elif [ -z "$have_crb" ] && [ -n "$have_role" ] && [ -n "$have_rb" ] && same "$have_role" "$want_role" && same "$have_rb" "$want_rb"; then echo applied
  elif [ -n "$have_crb" ]; then echo half   # the binding and something of ours: a run that stopped
  else echo other; fi
}
now="$(state)"

echo "== $KUBE_CONTEXT: the rights of $sa in $ns"
case "$now" in
  before)  say "the binding $crb is there; the Role and RoleBinding $name are not" ;;
  applied) say "the Role and RoleBinding $name are there as in orce-sa-role.yaml; the binding $crb is not" ;;
  half)    say "the binding $crb is there, and part of the Role and RoleBinding $name" ;;
  other)   say "neither the binding $crb nor the whole Role and RoleBinding $name as in orce-sa-role.yaml" ;;
esac
if [ -n "$have_cr" ]; then say "the ClusterRole $cr is there"; else say "the ClusterRole $cr is not there"; fi
if [ -n "$others" ]; then while read -r o; do say "another binding gives $sa rights, and stays: $o"; done <<<"$others"; fi
for c in "create deployments -A" "create namespaces" "get deployments $ns"; do
  read -r verb res where <<<"$c"
  say "$sa may $verb $res $(scope "$where"): $(can "$verb" "$res" "$where")"
done

if [ "$mode" = plan ]; then
  case "$now" in
    before) say "apply would save $crb (and $cr), create the Role and RoleBinding, then delete $crb" ;;
    half) say "apply would complete what a stopped run left: save $crb, create what is missing, delete $crb" ;;
    applied) say "apply has nothing to do; rollback would put $crb back from its backup" ;;
    other) say "apply refuses this state" ;;
  esac
  exit 0
fi

# Writes, each said first; in a dry run only said.
do_() { # description, then the command
  local what="$1"; shift
  if [ "$write" = yes ]; then say "$what"; "$@" >/dev/null; else say "would: $what"; fi
}
backup="${backup%/}"

if [ "$mode" = apply ]; then
  case "$now" in
    applied) good "already applied: nothing to do"; exit 0 ;;
    other) die "not the state apply starts from: read it and decide by hand" ;;
  esac
  [ -n "$have_cr" ] || die "the ClusterRole $cr is not there: the backup would not be enough to roll back"
  [ ! -e "$backup" ] || die "$backup is already there: give a new directory for the backup"
  [ -d "$(dirname "$backup")" ] || die "$(dirname "$backup") is not a directory"
  if [ "$write" = no ]; then
    say "would: save $crb and $cr into $backup (a new directory, mode 0700, files 0600)"
    [ -n "$have_role" ] || say "would: create the Role $name in $ns"
    [ -n "$have_rb" ] || say "would: create the RoleBinding $name in $ns"
    say "would: delete the ClusterRoleBinding $crb"
    say "would: read the rights back, and on any FAIL put $crb back and remove the Role and RoleBinding"
    say "dry run: nothing was written. Again with --write to do it"
    exit 0
  fi
  (umask 077; mkdir "$backup") || die "cannot create $backup"
  (umask 077; printf '%s\n' "$have_crb" >"$backup/clusterrolebinding.json"; printf '%s\n' "$have_cr" >"$backup/clusterrole.json")
  good "saved $crb and $cr into $backup"
  created=()
  undo() {
    local r cur
    say "undoing this run"
    if ! cur="$(get "$k_crb" "$crb")"; then bad "could not read $crb: sa-role.sh rollback $backup --write"
    elif [ -z "$cur" ]; then
      if create "$have_crb"; then say "put $crb back"
      else bad "could not put $crb back: sa-role.sh rollback $backup --write"; fi
    fi
    for r in ${created[@]+"${created[@]}"}; do   # Bash 3.2 takes an empty array for one that is not set
      if k -n "$ns" delete "$r" "$name" --ignore-not-found >/dev/null; then say "removed the ${r%%.*} $name"
      else bad "could not remove the ${r%%.*} $name"; fi
    done
  }
  if [ -z "$have_role" ]; then
    if create "$want_role"; then created+=("$k_role"); good "created the Role $name"
    else bad "could not create the Role $name"; undo; exit 1; fi
  fi
  if [ -z "$have_rb" ]; then
    if create "$want_rb"; then created+=("$k_rb"); good "created the RoleBinding $name"
    else bad "could not create the RoleBinding $name"; undo; exit 1; fi
  fi
  if ! same "$(get "$k_role" "$name" "$ns")" "$want_role" || ! same "$(get "$k_rb" "$name" "$ns")" "$want_rb"; then
    bad "the Role and RoleBinding read back are not those of orce-sa-role.yaml"; undo; exit 1
  fi
  # The binding again, just before it goes: what is deleted is what was saved, not a binding changed meanwhile,
  # and the server deletes it only while it is still that version (uid and resourceVersion as preconditions).
  if ! raw="$(k get "$k_crb" "$crb" -o json 2>/dev/null)" || [ "$(stored <<<"$raw")" != "$have_crb" ]; then
    bad "$crb changed since it was read and saved, or could not be read: it is left as it is"; undo; exit 1
  fi
  pre="$(jq -c '{kind: "DeleteOptions", apiVersion: "v1", preconditions: {uid: .metadata.uid, resourceVersion: .metadata.resourceVersion}}' <<<"$raw")"
  if k delete --raw "/apis/rbac.authorization.k8s.io/v1/clusterrolebindings/$crb" -f - >/dev/null <<<"$pre"; then good "deleted the ClusterRoleBinding $crb"
  else bad "could not delete $crb"; undo; exit 1; fi
  rights_are applied
  if [ "$fail" = 1 ]; then undo; exit 1; fi
  good "applied; the ClusterRole $cr stays, unbound. To take it back: sa-role.sh rollback $backup --write"
  exit 0
fi

# rollback
for f in clusterrolebinding clusterrole; do
  [ -f "$backup/$f.json" ] || die "$backup does not hold clusterrolebinding.json and clusterrole.json from sa-role.sh apply"
done
# Each file is read once, must hold exactly one JSON document, and what is written is what was checked here: the
# file is never handed to kubectl.
one() { jq -cs 'def strings: type == "object" and all(.[]; type == "string");
  if length == 1 and (.[0] | type) == "object" and (.[0].metadata | type) == "object"
     and (.[0].metadata | (.labels == null or (.labels | strings)) and (.annotations == null or (.annotations | strings)))
  then .[0] else error("not one object of the expected form") end' "$1" 2>/dev/null; }
saved_crb="$(one "$backup/clusterrolebinding.json")" || die "$backup/clusterrolebinding.json is not one JSON object of the expected form"
saved_cr="$(one "$backup/clusterrole.json")" || die "$backup/clusterrole.json is not one JSON object of the expected form"
saved_crb="$(stored <<<"$saved_crb")" saved_cr="$(stored <<<"$saved_cr")"
if ! jq -e --arg crb "$crb" '.apiVersion == "rbac.authorization.k8s.io/v1" and .kind == "ClusterRoleBinding"
       and .metadata.name == $crb' <<<"$saved_crb" >/dev/null || ! expected_binding <<<"$saved_crb"; then
  die "$backup/clusterrolebinding.json is not the binding of $cr to $sa alone"
fi
if ! jq -e --arg cr "$cr" '.apiVersion == "rbac.authorization.k8s.io/v1" and .kind == "ClusterRole"
       and .metadata.name == $cr' <<<"$saved_cr" >/dev/null || ! expected_role <<<"$saved_cr"; then
  die "$backup/clusterrole.json is not the ClusterRole $cr with the rules it was read with"
fi
# The ClusterRole on the cluster and the one saved both have the rules read above (expected_role): its labels are not
# compared, as rollback writes it without them.
# What is created is built from the fields checked above, nothing else of the files. The ClusterRole gets no label
# or annotation: a label can add its rules to an aggregated role (view, edit, admin). The binding keeps its own, which
# give no rights.
put_cr="$(jq -c '{apiVersion, kind, metadata: {name: .metadata.name}, rules}' <<<"$saved_cr")"
put_crb="$(jq -c '{apiVersion, kind, metadata: ({name: .metadata.name}
  + (if (.metadata.labels | type) == "object" then {labels: .metadata.labels} else {} end)
  + (if (.metadata.annotations | type) == "object" then {annotations: .metadata.annotations} else {} end)), roleRef, subjects}' <<<"$saved_crb")"
# A write that is refused stops the run with a FAIL line: the rollback can be run again from any state it leaves.
stopped() { bad "could not $1: what was done before it stays. Read the error, see what is left with sa-role.sh plan, then again: sa-role.sh rollback $backup --write"; exit 1; }
if [ "$now" = before ]; then
  if [ -n "$have_cr" ]; then good "nothing to roll back: $crb is there and no Role or RoleBinding $name"; exit 0; fi
  # The binding is there and points at nothing: the ClusterRole is put back, nothing else is touched.
  do_ "create the ClusterRole $cr from $backup, its rules only" create "$put_cr" || stopped "create the ClusterRole $cr"
  if [ "$write" = no ]; then say "dry run: nothing was written. Again with --write to do it"; exit 0; fi
  rights_are before
  if [ "$fail" = 0 ]; then good "rolled back: the ClusterRole $cr is there again for $crb"; fi
  exit "$fail"
fi
[ -n "$have_cr" ] || do_ "create the ClusterRole $cr from $backup, its rules only" create "$put_cr" || stopped "create the ClusterRole $cr"
[ -n "$have_crb" ] || do_ "create the ClusterRoleBinding $crb from $backup" create "$put_crb" || stopped "create the ClusterRoleBinding $crb"
if [ "$write" = yes ]; then
  rights_are before
  [ "$fail" = 0 ] || { bad "the rights of $crb are not back: the Role and RoleBinding are left as they are"; exit 1; }
fi
[ -z "$have_rb" ] || do_ "delete the RoleBinding $name" k -n "$ns" delete "$k_rb" "$name" || stopped "delete the RoleBinding $name"
[ -z "$have_role" ] || do_ "delete the Role $name" k -n "$ns" delete "$k_role" "$name" || stopped "delete the Role $name"
if [ "$write" = no ]; then say "dry run: nothing was written. Again with --write to do it"; exit 0; fi
# The reads after the writes: one that fails is a FAIL, never taken for an object that is gone.
if ! back="$(get "$k_crb" "$crb")"; then bad "$crb could not be read back"
elif [ -z "$back" ] || ! same "$back" "$saved_crb"; then bad "$crb read back is not the one saved in $backup"; fi
if ! left_role="$(get "$k_role" "$name" "$ns")" || ! left_rb="$(get "$k_rb" "$name" "$ns")"; then
  bad "the Role and RoleBinding $name could not be read back"
elif [ -n "$left_role$left_rb" ]; then bad "the Role or RoleBinding $name is still there"
elif [ "$fail" = 0 ]; then good "rolled back: $crb is there as saved, and no Role or RoleBinding $name"; fi
exit "$fail"
