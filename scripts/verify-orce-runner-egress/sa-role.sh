#!/usr/bin/env bash
# Rehearses scripts/orce-runner-egress/sa-role.sh on a throwaway kind cluster that holds a copy of ORCE's
# account as it is read on the cluster ORCE runs on: the namespace xfsc-orce-dev, the service account
# xfsc-orce-sa, the ClusterRole xfsc-orce-dev-deployer with the same rules, and the ClusterRoleBinding
# xfsc-orce-dev-deployer-binding to that account alone.
#
# Shows that the dry runs write nothing; apply leaves only reading in xfsc-orce-dev, checked with
# `kubectl auth can-i` as the account, and keeps the binding in its backup; a write refused half way is undone
# (a ValidatingAdmissionPolicy refuses it); rollback gives the account back exactly the binding it had;
# and every state the script does not know is refused before any write.
#
#   scripts/verify-orce-runner-egress/sa-role.sh [--out DIR]     the record goes to DIR/sa-role.log
#
# Exit 1 when a line says FAIL. Needs kind, docker, kubectl and jq; the Bash 3.2 of macOS is enough. KEEP=1 keeps the cluster.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
# shellcheck source=scripts/tools/pins.env disable=SC1091
. scripts/tools/pins.env

out=.dev/orce-sa-role
if [ "${1:-}" = --out ]; then out="${2:?--out needs a directory}"; fi
mkdir -p "$out"
out="$(cd "$out" && pwd)"

cluster=ztd-orce-sa-role
context="kind-$cluster"
ns=xfsc-orce-dev sa=xfsc-orce-sa crb=xfsc-orce-dev-deployer-binding cr=xfsc-orce-dev-deployer name=xfsc-orce-app
work="$(mktemp -d)"
export KUBECONFIG="$work/kubeconfig"   # never the caller's: it may name real clusters
# shellcheck disable=SC2317,SC2329  # reached through the trap
cleanup() {
  [ -n "${KEEP:-}" ] && { echo "kept: KUBECONFIG=$KUBECONFIG"; return; }
  kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
  rm -rf "${work:?}"
}
trap cleanup EXIT
k() { kubectl --context "$context" "$@"; }
die() { echo "verify: $*" >&2; exit 1; }
fail=0
good() { echo "ok    $1"; }
bad() { echo "FAIL  $1"; fail=1; }
expect() { if [ "$3" = "$2" ]; then good "$1: $3"; else bad "$1: $3, expected $2"; fi; }

! kind get clusters 2>/dev/null | grep -Fxq "$cluster" ||
  { trap - EXIT; rm -rf "${work:?}"; die "the cluster $cluster is already there"; }

exec > >(tee "$out/sa-role.log") 2>&1
echo "== sa-role.sh rehearsal, $(git rev-parse --short HEAD)$(git diff --quiet HEAD -- scripts deployment || echo ' with changes')"
kind create cluster --name "$cluster" --image "$KIND_NODE_IMAGE" --wait 120s >"$work/kind.log" 2>&1 || { cat "$work/kind.log"; die "kind create"; }

# The copy of ORCE's account, with the rules read on the cluster ORCE runs on.
k apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Namespace
metadata: {name: $ns}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: $sa, namespace: $ns}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: $cr}
rules:
  - {apiGroups: [""], resources: [namespaces], verbs: [get, list, create, delete]}
  - {apiGroups: [""], resources: [configmaps, services], verbs: [get, list, create, patch, delete]}
  - {apiGroups: [apps], resources: [deployments], verbs: [get, list, create, delete]}
  - {apiGroups: [networking.k8s.io], resources: [ingresses, ingressclasses], verbs: [get, list, create, patch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: $crb}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: $cr}
subjects: [{kind: ServiceAccount, name: $sa, namespace: $ns}]
YAML

run() { KUBE_CONTEXT="$context" scripts/orce-runner-egress/sa-role.sh "$@" >"$work/run.log" 2>&1; echo $?; }
shown() { sed 's/^/        | /' "$work/run.log"; }
# What decides the rights, on the cluster now: the binding, the ClusterRole, the Role and the RoleBinding.
snapshot() {
  local kind n obj
  for kind in clusterrolebinding/$crb clusterrole/$cr role/$name rolebinding/$name; do
    n=""; case "$kind" in role/*|rolebinding/*) n="-n $ns" ;; esac
    # shellcheck disable=SC2086
    if obj="$(k get "$kind" $n -o json 2>/dev/null)"; then jq -cS '{kind, name: .metadata.name, labels: .metadata.labels, rules, roleRef, subjects}' <<<"$obj"; else echo "$kind absent"; fi
  done
}
can() { k auth can-i "$1" "$2" --as="system:serviceaccount:$ns:$sa" "${@:3}" 2>/dev/null || true; }
mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }   # GNU's stat, else BSD's
before="$(snapshot)"
same_as_before() { expect "$1: the binding, the ClusterRole, no Role or RoleBinding" "as before" "$([ "$(snapshot)" = "$before" ] && echo "as before" || echo changed)"; }

echo "== refusals before any write"
expect "no KUBE_CONTEXT" 2 "$(env -u KUBE_CONTEXT scripts/orce-runner-egress/sa-role.sh plan >/dev/null 2>&1; echo $?)"
expect "a KUBE_CONTEXT the kubeconfig does not have" 2 "$(KUBE_CONTEXT=no-such-context scripts/orce-runner-egress/sa-role.sh plan >/dev/null 2>&1; echo $?)"
expect "apply without a backup directory" 2 "$(run apply)"
mkdir "$work/taken"
expect "apply into a directory that is already there" 2 "$(run apply "$work/taken" --write)"
same_as_before "after the refusals"

k patch clusterrolebinding "$crb" --type=json -p '[{"op":"add","path":"/subjects/-","value":{"kind":"ServiceAccount","name":"default","namespace":"default"}}]' >/dev/null
expect "apply when the binding has another subject" 2 "$(run apply "$work/b0" --write)"
expect "  and its reason" "yes" "$(grep -q 'is not the binding of' "$work/run.log" && echo yes || echo no)"
expect "  and no backup directory" "absent" "$([ -e "$work/b0" ] && echo present || echo absent)"
k patch clusterrolebinding "$crb" --type=json -p '[{"op":"remove","path":"/subjects/1"}]' >/dev/null
same_as_before "after the binding is put back"

k patch clusterrole "$cr" --type=json -p '[{"op":"add","path":"/rules/-","value":{"apiGroups":[""],"resources":["secrets"],"verbs":["get"]}}]' >/dev/null
expect "apply when the ClusterRole has other rules" 2 "$(run apply "$work/b9" --write)"
expect "  and its reason" "yes" "$(grep -q 'does not have the rules it was read with' "$work/run.log" && echo yes || echo no)"
k patch clusterrole "$cr" --type=json -p '[{"op":"remove","path":"/rules/4"}]' >/dev/null
same_as_before "after the ClusterRole is put back"

k -n "$ns" create role "$name" --verb=get --resource=pods >/dev/null
expect "apply when a Role of that name is there that the script did not make" 2 "$(run apply "$work/b1" --write)"
k -n "$ns" delete role "$name" >/dev/null
same_as_before "after that Role is removed"

echo "== plan and the dry run"
expect "plan" 0 "$(run plan)"; shown
expect "  shows the binding's rights today" "yes" "$(grep -q 'may create deployments in every namespace: yes' "$work/run.log" && echo yes || echo no)"
# Bindings that also give the account rights, one with the name of the script's own RoleBinding and one to the
# account written as a user: plan names both.
k create clusterrolebinding "$name" --clusterrole=view --serviceaccount="$ns:$sa" >/dev/null
k create clusterrolebinding orce-as-user --clusterrole=view --user="system:serviceaccount:$ns:$sa" >/dev/null
k apply -f - >/dev/null <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: quiet, namespace: $ns}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: view}
subjects: [{kind: ServiceAccount, name: $sa}]
YAML
expect "plan with two other bindings" 0 "$(run plan)"
expect "  names the one with the RoleBinding's name" yes "$(grep -q "another binding gives $sa rights, and stays: ClusterRoleBinding -/$name" "$work/run.log" && echo yes || echo no)"
expect "  names the one to the account as a user" yes "$(grep -q "stays: ClusterRoleBinding -/orce-as-user" "$work/run.log" && echo yes || echo no)"
expect "  names the RoleBinding whose subject has no namespace" yes "$(grep -q "stays: RoleBinding $ns/quiet" "$work/run.log" && echo yes || echo no)"
k delete clusterrolebinding "$name" orce-as-user >/dev/null; k -n "$ns" delete rolebinding quiet >/dev/null

# The delete that apply makes, with a resourceVersion that is no longer the binding's: the server refuses it.
stale="$(k get clusterrolebinding "$crb" -o json | jq -c '{kind: "DeleteOptions", apiVersion: "v1", preconditions: {uid: .metadata.uid, resourceVersion: "1"}}')"
expect "a delete of the binding with a stale precondition" refused "$(k delete --raw "/apis/rbac.authorization.k8s.io/v1/clusterrolebindings/$crb" -f - <<<"$stale" >/dev/null 2>&1 && echo deleted || echo refused)"
same_as_before "after it"
expect "apply, dry run" 0 "$(run apply "$work/b2")"; shown
expect "  creates no backup directory" "absent" "$([ -e "$work/b2" ] && echo present || echo absent)"
same_as_before "after the dry run"

echo "== a write refused half way is undone"
# An admission policy refuses the RoleBinding: the Role was created, and the run must take it away.
k apply -f - >/dev/null <<'YAML'
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: refuse-orce-rolebinding}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules: [{apiGroups: [rbac.authorization.k8s.io], apiVersions: ["*"], operations: [CREATE], resources: [rolebindings]}]
  validations: [{expression: "object.metadata.name != 'xfsc-orce-app'", message: "refused by the rehearsal"}]
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: refuse-orce-rolebinding}
spec: {policyName: refuse-orce-rolebinding, validationActions: [Deny]}
YAML
for _ in $(seq 1 30); do
  k -n "$ns" create rolebinding "$name" --role=none --serviceaccount="$ns:$sa" --dry-run=server >/dev/null 2>&1 || break; sleep 1
done
expect "apply when the RoleBinding is refused" 1 "$(run apply "$work/b3" --write)"; shown
same_as_before "after it"
k delete validatingadmissionpolicybinding,validatingadmissionpolicy refuse-orce-rolebinding >/dev/null

# The same with the deletion of the binding refused: the Role and RoleBinding were created, and must go.
k apply -f - >/dev/null <<'YAML'
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: keep-orce-binding}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules: [{apiGroups: [rbac.authorization.k8s.io], apiVersions: ["*"], operations: [DELETE], resources: [clusterrolebindings]}]
  validations: [{expression: "oldObject.metadata.name != 'xfsc-orce-dev-deployer-binding'", message: "refused by the rehearsal"}]
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: keep-orce-binding}
spec: {policyName: keep-orce-binding, validationActions: [Deny]}
YAML
for _ in $(seq 1 30); do k delete clusterrolebinding "$crb" --dry-run=server >/dev/null 2>&1 || break; sleep 1; done
expect "apply when the deletion of the binding is refused" 1 "$(run apply "$work/b4" --write)"; shown
same_as_before "after it"
k delete validatingadmissionpolicybinding,validatingadmissionpolicy keep-orce-binding >/dev/null
for _ in $(seq 1 30); do k delete clusterrolebinding "$crb" --dry-run=server >/dev/null 2>&1 && break; sleep 1; done

echo "== apply"
expect "apply --write" 0 "$(run apply "$work/backup" --write)"; shown
expect "  the binding" "absent" "$(k get clusterrolebinding "$crb" -o name 2>/dev/null || echo absent)"
expect "  the ClusterRole, kept unbound" "clusterrole.rbac.authorization.k8s.io/$cr" "$(k get clusterrole "$cr" -o name 2>/dev/null || echo absent)"
expect "  the Role, as in orce-sa-role.yaml" \
  "$(k create --dry-run=client -o json -f deployment/orce-runner-egress/orce-sa-role.yaml | jq -cS 'if .items then .items[] else . end | select(.kind == "Role") | .rules')" \
  "$(k -n "$ns" get role "$name" -o json | jq -cS .rules)"
expect "  the RoleBinding's subject" "ServiceAccount/$ns/$sa" "$(k -n "$ns" get rolebinding "$name" -o jsonpath='{.subjects[0].kind}/{.subjects[0].namespace}/{.subjects[0].name}')"
expect "  the backup directory's mode" 700 "$(mode "$work/backup")"
expect "  the backup files' mode" "600 600" "$(mode "$work/backup/clusterrolebinding.json") $(mode "$work/backup/clusterrole.json")"
expect "  the binding in the backup is the one there was" \
  "$(head -1 <<<"$before")" \
  "$(jq -cS '{kind, name: .metadata.name, labels: .metadata.labels, rules, roleRef, subjects}' "$work/backup/clusterrolebinding.json")"
# Read here, independently of the script's own reading.
expect "  $sa may create deployments in any namespace" no "$(can create deployments -A)"
expect "  $sa may create deployments in $ns" no "$(can create deployments -n "$ns")"
expect "  $sa may create pods in $ns" no "$(can create pods -n "$ns")"
expect "  $sa may create namespaces" no "$(can create namespaces)"
expect "  $sa may patch configmaps in $ns" no "$(can patch configmaps -n "$ns")"
expect "  $sa may create ingresses in $ns" no "$(can create ingresses.networking.k8s.io -n "$ns")"
expect "  $sa may read deployments in kube-system" no "$(can get deployments -n kube-system)"
expect "  $sa may read deployments in $ns" yes "$(can get deployments -n "$ns")"
expect "  $sa may list configmaps in $ns" yes "$(can list configmaps -n "$ns")"
expect "apply again" 0 "$(run apply "$work/backup5" --write)"
expect "  says there is nothing to do" yes "$(grep -q 'already applied' "$work/run.log" && echo yes || echo no)"
expect "  and creates no backup" absent "$([ -e "$work/backup5" ] && echo present || echo absent)"

echo "== rollback"
cp -r "$work/backup" "$work/forged"
jq '.subjects += [{kind: "ServiceAccount", name: "default", namespace: "default"}]' "$work/backup/clusterrolebinding.json" >"$work/forged/clusterrolebinding.json"
expect "rollback from a backup whose binding has another subject" 2 "$(run rollback "$work/forged" --write)"
expect "rollback from a directory without a backup" 2 "$(run rollback "$work/taken" --write)"
# Two documents in the binding's file: a binding to cluster-admin first, the one saved last. Refused whole.
mkdir "$work/twodocs"; cp "$work/backup/clusterrole.json" "$work/twodocs/"
{ jq -c '.metadata.name = "forged-admin" | .roleRef.name = "cluster-admin"' "$work/backup/clusterrolebinding.json"
  cat "$work/backup/clusterrolebinding.json"; } >"$work/twodocs/clusterrolebinding.json"
expect "rollback from a binding file with two documents" 2 "$(run rollback "$work/twodocs" --write)"
# A file whose metadata is not an object, and a binding saved with empty labels: refused, and rolled back.
mkdir "$work/oddmeta"; cp "$work/backup/clusterrolebinding.json" "$work/oddmeta/"; echo '{"metadata": "x"}' >"$work/oddmeta/clusterrole.json"
expect "rollback from a ClusterRole file whose metadata is not an object" 2 "$(run rollback "$work/oddmeta" --write)"
mkdir "$work/falselabels"; cp "$work/backup/clusterrole.json" "$work/falselabels/"
jq -c '.metadata.labels = false' "$work/backup/clusterrolebinding.json" >"$work/falselabels/clusterrolebinding.json"
expect "rollback from a binding file whose labels are false" 2 "$(run rollback "$work/falselabels" --write)"
expect "  and the first is not created" absent "$(k get clusterrolebinding forged-admin -o name 2>/dev/null || echo absent)"
mkdir "$work/emptylabels"; cp "$work/backup/clusterrole.json" "$work/emptylabels/"
jq -c '.metadata.labels = {}' "$work/backup/clusterrolebinding.json" >"$work/emptylabels/clusterrolebinding.json"
applied="$(snapshot)"
expect "rollback, dry run" 0 "$(run rollback "$work/backup")"; shown
expect "  writes nothing" "unchanged" "$([ "$(snapshot)" = "$applied" ] && echo unchanged || echo changed)"
expect "rollback --write, from the backup with its binding's labels written as {}" 0 "$(run rollback "$work/emptylabels" --write)"; shown
same_as_before "after the rollback"
expect "  $sa may create deployments in any namespace again" yes "$(can create deployments -A)"
expect "rollback again" 0 "$(run rollback "$work/backup" --write)"
expect "  says there is nothing to roll back" yes "$(grep -q 'nothing to roll back' "$work/run.log" && echo yes || echo no)"

echo "== rollback when the ClusterRole went meanwhile"
expect "apply --write" 0 "$(run apply "$work/backup6" --write)"
k delete clusterrole "$cr" >/dev/null
# A ClusterRole in the backup with rules other than those read: it would be created as it is. Refused.
cp -r "$work/backup6" "$work/wide"
jq '.rules = [{apiGroups: ["*"], resources: ["*"], verbs: ["*"]}]' "$work/backup6/clusterrole.json" >"$work/wide/clusterrole.json"
expect "rollback from a backup whose ClusterRole has wider rules" 2 "$(run rollback "$work/wide" --write)"
expect "  and the ClusterRole is not created" absent "$(k get clusterrole "$cr" -o name 2>/dev/null || echo absent)"
# A label in the backup could add the ClusterRole's rules to the built-in view role: it is not written.
cp -r "$work/backup6" "$work/labelled"
jq '.metadata.labels = {"rbac.authorization.k8s.io/aggregate-to-view": "true"}' "$work/backup6/clusterrole.json" >"$work/labelled/clusterrole.json"
expect "rollback --write from a backup whose ClusterRole has an aggregation label" 0 "$(run rollback "$work/labelled" --write)"; shown
expect "  the ClusterRole is created without it" "none" "$(k get clusterrole "$cr" -o json | jq -r '.metadata.labels // {} | if length == 0 then "none" else tostring end')"
same_as_before "after it"
expect "rollback again from that backup" 0 "$(run rollback "$work/labelled" --write)"
expect "  says there is nothing to roll back" yes "$(grep -q 'nothing to roll back' "$work/run.log" && echo yes || echo no)"

echo "== a run that stopped half way: the binding and the Role, no RoleBinding"
half() { k create -f deployment/orce-runner-egress/orce-sa-role.yaml >/dev/null; k -n "$ns" delete rolebinding "$name" >/dev/null; }
half
expect "plan" 0 "$(run plan)"
expect "  says apply would complete it" yes "$(grep -q 'would complete what a stopped run left' "$work/run.log" && echo yes || echo no)"
expect "apply --write" 0 "$(run apply "$work/backup7" --write)"; shown
expect "  the binding" "absent" "$(k get clusterrolebinding "$crb" -o name 2>/dev/null || echo absent)"
expect "  the RoleBinding" "rolebinding.rbac.authorization.k8s.io/$name" "$(k -n "$ns" get rolebinding "$name" -o name 2>/dev/null || echo absent)"
expect "rollback --write" 0 "$(run rollback "$work/backup7" --write)"
same_as_before "after it"
half
expect "rollback --write from the half state" 0 "$(run rollback "$work/backup7" --write)"; shown
same_as_before "after it"

# A binding of all service accounts to a ClusterRole that is not there: kubectl's "no" then carries a reason.
k create clusterrolebinding dangling --clusterrole=no-such-role --group=system:serviceaccounts >/dev/null
echo "== a rollback whose write is refused, then run again"
expect "apply --write" 0 "$(run apply "$work/backup8" --write)"
k apply -f - >/dev/null <<'YAML'
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: refuse-orce-binding}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules: [{apiGroups: [rbac.authorization.k8s.io], apiVersions: ["*"], operations: [CREATE], resources: [clusterrolebindings]}]
  validations: [{expression: "object.metadata.name != 'xfsc-orce-dev-deployer-binding'", message: "refused by the rehearsal"}]
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: refuse-orce-binding}
spec: {policyName: refuse-orce-binding, validationActions: [Deny]}
YAML
for _ in $(seq 1 30); do
  k create clusterrolebinding "$crb" --clusterrole="$cr" --serviceaccount="$ns:$sa" --dry-run=server >/dev/null 2>&1 || break; sleep 1
done
expect "rollback when the binding's creation is refused" 1 "$(run rollback "$work/backup8" --write)"; shown
expect "  says which step and what to run" yes "$(grep -q '^FAIL  could not create the ClusterRoleBinding.*rollback' "$work/run.log" && echo yes || echo no)"
k delete validatingadmissionpolicybinding,validatingadmissionpolicy refuse-orce-binding >/dev/null
for _ in $(seq 1 30); do
  k create clusterrolebinding "$crb" --clusterrole="$cr" --serviceaccount="$ns:$sa" --dry-run=server >/dev/null 2>&1 && break; sleep 1
done
expect "rollback again" 0 "$(run rollback "$work/backup8" --write)"
same_as_before "after it"

k delete clusterrolebinding dangling >/dev/null
echo "== the binding there and its ClusterRole gone"
k delete clusterrole "$cr" >/dev/null
expect "rollback --write" 0 "$(run rollback "$work/backup8" --write)"; shown
same_as_before "after it"

echo
if [ "$fail" = 0 ]; then echo "all ok"; else echo "some lines FAIL"; fi
exit "$fail"
