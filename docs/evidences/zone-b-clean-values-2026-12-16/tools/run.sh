#!/usr/bin/env bash
# The redeploy, one step per call. Stops at the first failed check; every step appends to $ZTD_WORK/run.log.
#   run.sh watch               reads only, in a second terminal, from before 'before' until 'end': no pod may be born
#                              or go. No step writes or accepts a release without it. Started again, it resumes
#   run.sh intact              reads only: did the watch miss nothing, and was no pod born or gone? For after a STOP
#   run.sh before              routes, revisions, hooks, archive, snapshot, rehearsal of the six; stores nothing
#   run.sh upgrade <release>   checks, warm-up, THE UPGRADE, checks; once per release
#   run.sh check <release>     reads only: after a STOP, what state is the release in? Finishes its checks if it is good
#   run.sh repeat <release>    THE UPGRADE again, once in the whole run, supervised: only after a 'check' that found
#                              ADM-PROVIDER-DOWN alone, nothing changed and both routes working
#   run.sh end                 final checks, the clean revisions, the clean values of the entry
#   run.sh clean-revision <release> <revision>    a rollback target? Only the revision this run verified is
# ZTD_CONTEXT          kubectl context. Production is recognised by the cluster, not by this name
# ZTD_ISOLATED=1       required on any other cluster, refused on production: runs the token store's normal hooks,
#                      skips the routes and the approved revision numbers
# ZTD_APPROVED_COMMIT  the 40-character commit the approval names
# ZTD_PACKAGES         directory of the six approved packages
# ZTD_WORK             private directory outside the repository, a new one per run
# On production: KUBECONFIG with both zones and ZTD_ENTRY_CA, for check-routes.sh.
set -euo pipefail
umask 077
# Helm obeys these over --kube-context; kubectl, which checks the cluster, does not.
unset "${!HELM_KUBE@}"
# Python would load modules from the directories in it, the current one included.
unset PYTHONPATH
# How long one segment of the watch lasts
watch_seconds=10
usage() { sed -n 2,19p "$0" >&2; exit 2; }
stop() { echo "STOP: $*" >&2; exit 1; }
here=$(cd "$(dirname "$0")/.." && pwd)
context=${ZTD_CONTEXT:?} approved=${ZTD_APPROVED_COMMIT:?} packages=${ZTD_PACKAGES:?} work=${ZTD_WORK:?}
# SHA-256 of the UID of zone B's kube-system namespace
production_id=7e079fc53dd0540978cf4561bc672ef5f42768b933b37c6a6bea7c6b47d4d519
releases="ztd-resource ztd-participant ztd-connector ztd-guard ztd-token-store ztd-edge"
h() { helm --kube-context "$context" -n ztd-m3-b "$@"; }
k() { kubectl --context "$context" -n ztd-m3-b "$@"; }

# $1: the name of its working file, because the watch checks them too
inputs() {
  files=$work/${1:-approved-files}
  [ "$(git -C "$here" rev-parse HEAD)" = "$approved" ] || stop "this checkout is not the approved commit"
  dirty=$(git -C "$here" status --porcelain --ignored -- "$here") || stop "git status failed"
  [ -z "$dirty" ] || stop "the record was edited: $dirty"
  # Also against files git was told not to look at.
  git -C "$here" ls-tree -r HEAD -- . > "$files" || stop "git ls-tree failed"
  while read -r _ _ blob path; do
    [ "$(git -C "$here" hash-object -- "$path")" = "$blob" ] || stop "$path is not the approved file"
  done < "$files"
  (cd "$packages" && shasum -a 256 -c "$here/packages.sha256") || stop "a package is not the approved one"
}

tools() {
  for t in helm kubectl jq python3 perl curl uuidgen shasum; do command -v $t > /dev/null || stop "$t is missing"; done
  python3 -c 'import sys; sys.path = [p for p in sys.path if p]; import yaml' || stop "Python has no PyYAML"
  case $(helm version --short) in v4.3.0*) ;; *) stop "Helm 4.3.0 is needed" ;; esac
}

# Which cluster is this? Sets $production. The cluster that passed 'before' is the only one for this $ZTD_WORK.
cluster() {
  uid=$(kubectl --context "$context" get namespace kube-system -o jsonpath='{.metadata.uid}') || stop "cannot read the cluster's identity"
  [ -n "$uid" ] || stop "the cluster has no identity"
  id=$(printf %s "$uid" | shasum -a 256 | cut -d' ' -f1)
  if [ -e "$work/cluster" ]; then [ "$id" = "$(cat "$work/cluster")" ] || stop "'before' passed on another cluster"; fi
  if [ "$id" = "$production_id" ]; then
    production=yes
    [ -z "${ZTD_ISOLATED:-}" ] || stop "this is production: ZTD_ISOLATED is refused"
    [ "$context" = zerotrust-b ] || stop "this is production: use its context zerotrust-b, the one the route check reads"
  else
    production=no
    [ "${ZTD_ISOLATED:-}" = 1 ] || stop "this is not zone B: set ZTD_ISOLATED=1 if that is meant"
  fi
}

provider() {
  ready=$(kubectl --context "$context" -n gatekeeper-system get deploy ztd-admission-provider \
    -o jsonpath='{.status.readyReplicas}/{.spec.replicas}') || stop "cannot read the admission provider"
  [ "$ready" = 2/2 ] || stop "admission provider $ready"
  ready=$(kubectl --context "$context" -n gatekeeper-system get endpointslices.discovery.k8s.io \
    -l kubernetes.io/service-name=ztd-admission-provider -o json |
    jq '[.items[].endpoints[]? | select(.conditions.ready) | .targetRef.uid] | unique | length') || stop "cannot read the provider's endpoints"
  [ "$ready" = 2 ] || stop "admission provider: $ready ready endpoints, not 2"
}

routes() {
  if [ "$production" = no ]; then echo "routes: only zone B has them; not checked here"; return; fi
  "$here/tools/check-routes.sh" "$work/routes-$1" || stop "a route failed"
}

# Every release but $1 is `deployed`; $1, when given, is `failed`.
statuses() {
  h list -o json > "$work/list.json" || stop "helm list failed"
  for s in $releases; do
    want=deployed
    [ "$s" = "${1:-}" ] && want=failed
    got=$(jq -r --arg n "$s" '.[] | select(.name == $n) | .status' "$work/list.json")
    [ "$got" = $want ] || stop "$s is '${got:-absent}', expected $want"
  done
}

revision() { h status "$1" -o json | jq -er .version; }

# Reads revision $2 of $1 again and compares all of it with what was approved and rehearsed in this run: the values
# given, the computed values, the manifest and the hooks. Without the removed node is not enough: an older
# revision may carry an older image.
clean() {
  dir=$work/revisions/$1-$2
  mkdir -p "$dir"
  h get values "$1" --revision "$2" -o json > "$dir/values.json" || stop "$1 $2: cannot read the values"
  h get values "$1" --revision "$2" --all -o json > "$dir/computed.json" || stop "$1 $2: cannot read the computed values"
  h get manifest "$1" --revision "$2" > "$dir/manifest.yaml" || stop "$1 $2: cannot read the manifest"
  h get hooks "$1" --revision "$2" > "$dir/hooks.yaml" || stop "$1 $2: cannot read the hooks"
  for f in values.json computed.json manifest.yaml; do [ -s "$dir/$f" ] || stop "$1 $2: $f is empty"; done
  if [ "$1" = ztd-token-store ]; then grep -q ztd-token-store-migrate "$dir/hooks.yaml" || stop "$1 $2: no migration hook"; fi
  if grep -l rspf6 "$dir"/*.yaml "$dir"/*.json; then stop "$1 $2 names the removed node"; fi
  python3 "$here/tools/check-values.py" "$work/warm/$1.helm.json" "$here/values/$1.values.yaml" \
    "$dir/values.json" "$dir/computed.json" || stop "$1 $2: its values are not the approved ones"
  for f in manifest hooks; do
    python3 "$here/tools/compare.py" "$work/warm/$1.$f.yaml" -- "$dir/$f.yaml" > "$dir/$f.diff" || stop "$1 $2: comparison failed"
    grep -q 'differences=0$' "$dir/$f.diff" || { cat "$dir/$f.diff"; stop "$1 $2: the recorded $f differ from the rehearsed"; }
  done
  echo "$1 revision $2: clean"
}

# Rehearse $1 into $work/$3 until it passes $2 times in a row, at most six tries. Only ADM-PROVIDER-DOWN is tried again.
# Three in a row before an upgrade only warm the provider's cache: they do not show that the upgrade will pass.
rehearse() {
  passes=0 try=0
  while [ $passes -lt "$2" ]; do
    try=$((try + 1))
    [ $try -le 6 ] || stop "$1: six rehearsals without $2 passes in a row"
    if ZTD_CONTEXT=$context "$here/tools/rehearse.sh" "$packages" "$work/stored" "$work/$3" "$1" > "$work/rehearse.out" 2> "$work/rehearse.err"; then
      passes=$((passes + 1))
    else
      passes=0
      cat "$work/rehearse.out" "$work/rehearse.err"
      only_provider_down "$work/rehearse.err" || stop "$1: the rehearsal failed"
      sleep 5
    fi
  done
  cat "$work/rehearse.out"
  python3 "$here/tools/check-values.py" "$work/$3/$1.helm.json" "$here/values/$1.values.yaml" || stop "$1: the rehearsed values are not the approved ones"
}

only_provider_down() { python3 "$here/tools/only-provider-down.py" < "$1"; }

# The same question about the failed revision of $1, from the error Helm recorded in it: what Helm prints
# also has log lines.
failed_on_provider_only() {
  h history "$1" --max 1000 -o json | jq -er --argjson n "$(cat "$work/expected-$1")" \
    '.[] | select(.revision == $n and .status == "failed") | .description' > "$work/failure-$1.txt" || return 1
  only_provider_down "$work/failure-$1.txt"
}

snapshot() {
  ZTD_CONTEXT=$context "$here/tools/snapshot.sh" > "$work/snapshot-$1.jsonl" || stop "snapshot $1 failed"
}

# The checks that follow hold only while the watch is not interrupted: `watched` refuses when it was resumed since.
fresh() { resumed=$(python3 "$here/tools/watch-pods.py" resumed "$work/watch") || stop "cannot read the watch of the pods"; }

# Asks the server anew, every time: was no pod born or gone up to this moment? Takes up to half a minute.
watched() {
  [ "$(cat "$work/watch/cluster" 2> /dev/null)" = "$id $approved" ] || stop "no watch of the pods on this cluster, by this commit: start 'watch' first, in a second terminal"
  python3 "$here/tools/watch-pods.py" gate "$work/watch" "$context" "$resumed" ${hooks_ran:+"$hooks_ran"} || stop "nothing more is written: see 'The watch of the pods'"
}

unchanged() {
  hooks_ran='' same=yes
  if [ "$production" = no ] && [ -e "$work/started-ztd-token-store" ]; then hooks_ran=--hooks-ran; fi
  snapshot "$1"
  python3 "$here/tools/compare-snapshots.py" ${hooks_ran:+"$hooks_ran"} "$work/snapshot-before.jsonl" "$work/snapshot-$1.jsonl" || same=no
  [ "$same" = yes ] || echo "the zone is not what it was in the first snapshot"
  # Also then: whether a new run may begin depends on the watch being intact.
  watched
  [ "$same" = yes ] || stop "the zone changed; the watch of the pods is intact"
}

# The token store's hooks, read only: the four known ones, with the serving image, and the live schema
# ServiceAccount and NetworkPolicy as recorded.
hooks_known() {
  python3 "$here/tools/check-hooks.py" "$work/stored/ztd-token-store.hooks.yaml" > "$work/hook-image.txt" || stop "unexpected hooks"
  image=$(k get deploy ztd-token-store -o jsonpath='{.spec.template.spec.containers[?(@.name=="server")].image}') || stop "cannot read the token store"
  [ "$image" = "$(cat "$work/hook-image.txt")" ] || stop "the serving image is not the hook's"
  k get serviceaccount,networkpolicy ztd-token-store-schema -o json > "$work/schema-objects.json" || stop "a schema object is missing"
  python3 "$here/tools/check-hooks.py" "$work/stored/ztd-token-store.hooks.yaml" "$work/schema-objects.json" || stop "a schema object drifted"
}

# `migrate status`, read only, in the serving container, whose image is the hook's. Exit 3 is a pending or an
# edited migration.
schema_current() {
  k exec deploy/ztd-token-store -c server -- /token-store migrate status > "$work/migrate-status.json" || stop "migrate status: exit $?"
  jq -e '.current == .latest and (.applied | length) == .latest and ((.drift // []) | length) == 0' "$work/migrate-status.json" > /dev/null ||
    stop "the schema is not exactly the image's"
  echo "database: version $(jq -r .current "$work/migrate-status.json"), nothing pending, no drift"
}

before() {
  [ ! -e "$work/stored" ] || stop "$work was used already; take a new directory"
  hooks_ran=
  tools; inputs; cluster; fresh; watched; provider; statuses; routes before
  mkdir -p "$work/archive" "$work/stored"
  echo "$id" > "$work/cluster"
  for r in $releases; do
    h history "$r" --max 1000 -o json > "$work/archive/$r.history.json" || stop "$r: no history"
    k get secret -l "owner=helm,name=$r" -o json > "$work/archive/$r.json" || stop "$r: no archive"
    kept=$(jq length "$work/archive/$r.history.json")
    [ "$kept" -gt 0 ] && [ "$(jq '.items | length' "$work/archive/$r.json")" = "$kept" ] || stop "$r: the archive is not complete"
    h get manifest "$r" > "$work/stored/$r.manifest.yaml" || stop "$r: no manifest"
    h get hooks "$r" > "$work/stored/$r.hooks.yaml" || stop "$r: no hooks"
    revision "$r" > "$work/expected-$r" || stop "$r: no revision"
    echo "$r: revision $(cat "$work/expected-$r"), $kept revisions archived"
  done
  hooks_known
  if [ "$production" = yes ]; then
    now=$(for r in $releases; do cat "$work/expected-$r"; done | xargs)
    [ "$now" = "9 6 6 4 12 6" ] || stop "revisions $now, approved for 9 6 6 4 12 6"
  fi
  snapshot before
  [ "$(jq -r 'select(.kind == "Pod") | .uid' "$work/snapshot-before.jsonl" | sort)" = "$(jq -r 'keys[]' "$work/watch/baseline.json" | sort)" ] ||
    stop "the watch did not begin with the pods of the first snapshot"
  for r in $releases; do rehearse "$r" 1 rehearsal; done
  (cd "$work" && shasum -a 256 archive/*.json rehearsal/*.objects.json > recovery.sha256) || stop "cannot hash the recovery"
  unchanged rehearsed
  echo "$approved $(date +%s)" > "$work/before-passed"
  echo "PASS before: nothing was stored on the zone"
}

known() { case " $releases " in *" $1 "*) ;; *) stop "unknown release $1" ;; esac; }

# No release moved, also not one that this run has not reached yet.
revisions() { for s in $releases; do at_expected "$s"; done; }

at_expected() {
  at=$(revision "$1") || stop "$1: cannot read the revision"
  [ "$at" = "$(cat "$work/expected-$1")" ] || stop "$1 is at revision $at, not $(cat "$work/expected-$1"): something else wrote"
}

# The checks every step on one release starts with.
ready_for() {
  known "$1"
  cluster
  fresh
  [ -e "$work/before-passed" ] || stop "'before' has not passed in $work"
  read -r commit passed < "$work/before-passed" || stop "cannot read when 'before' passed"
  [ "$commit" = "$approved" ] || stop "'before' passed for another commit"
  for s in $releases; do
    [ "$s" = "$1" ] && break
    [ -e "$work/done-$s" ] || stop "$s comes first"
    at=$(revision "$s") || stop "$s: cannot read the revision"
    [ "$at" = "$(cat "$work/done-$s")" ] || stop "$s moved since its upgrade: the run ends here"
  done
  [ ! -e "$work/done-$1" ] || stop "$1 is done"
  inputs
}

upgrade() {
  ready_for "$1"
  [ ! -e "$work/started-$1" ] || stop "$1 was already upgraded by this run: use 'check'"
  # ztd-resource is the first: nothing has been written yet, so an old 'before' can be run again.
  if [ "$1" = ztd-resource ]; then
    age=$(($(date +%s) - passed))
    [ "$age" -ge 0 ] || stop "'before' passed in the future: the clock was moved. Run it again, with a new ZTD_WORK"
    [ "$age" -le 3600 ] || stop "'before' passed more than an hour ago: run it again, with a new ZTD_WORK"
  fi
  provider; statuses; revisions
  routes "$1-ready"
  write "$1"
}

repeat() {
  ready_for "$1"
  [ -e "$work/started-$1" ] || stop "$1 was not upgraded by this run"
  [ ! -e "$work/repeated" ] || stop "the one repeat of this run was used, for $(cat "$work/repeated")"
  [ -e "$work/repeatable-$1" ] || stop "run 'check $1' first: only it can allow the repeat"
  provider; statuses "$1"; revisions
  failed_on_provider_only "$1" || stop "the failure was not ADM-PROVIDER-DOWN alone"
  unchanged "$1-failed"
  routes "$1-failed"
  write "$1" repeat
}

# The only function that changes the zone.
write() {
  r=$1
  hooks=()
  if [ "$r" = ztd-token-store ]; then
    hooks_known
    schema_current
    [ "$production" = no ] || hooks=(--no-hooks)
  fi
  rehearse "$r" 3 warm
  unchanged "$r-ready"
  # The warm-up took a while, and a snapshot does not hold Helm's revisions: once more, right before the write.
  cluster
  if [ "${2:-}" = repeat ]; then statuses "$r"; else statuses; fi
  revisions
  inputs
  # The last thing before the write: nothing that takes time may come between.
  watched
  echo "$(date -u +%FT%TZ) UPGRADE $r from revision $(cat "$work/expected-$r") ${hooks[*]:-}"
  if [ "${2:-}" = repeat ]; then echo "$r" > "$work/repeated"; fi
  echo $(($(cat "$work/expected-$r") + 1)) > "$work/expected-$r"
  touch "$work/started-$r"
  h upgrade "$r" "$packages/$r.tgz" --reset-values -f "$here/values/$r.values.yaml" --server-side=true \
    --history-max 0 ${hooks[@]+"${hooks[@]}"} --wait --timeout 5m > "$work/upgrade-$r.out" 2>&1 ||
    { cat "$work/upgrade-$r.out"; stop "$r: the upgrade failed; next: check $r"; }
  finish "$r"
}

# Reads only. What a successful upgrade must leave behind.
finish() {
  fresh
  revisions
  new=$(cat "$work/expected-$1")
  statuses
  # The zone first: whatever is wrong with the recorded revision, this says whether a live object changed.
  unchanged "$1"
  routes "$1"
  clean "$1" "$new"
  watched
  echo "$new" > "$work/done-$1"
  echo "PASS $1: revision $new"
}

check() {
  ready_for "$1"
  [ -e "$work/started-$1" ] || stop "$1 was not upgraded by this run: nothing was written for it"
  last=$(cat "$work/expected-$1")
  at=$(revision "$1") || stop "$1: cannot read the revision"
  now=$(h status "$1" -o json | jq -er .info.status) || stop "$1: no status"
  [ "$at" = $((last - 1)) ] || at_expected "$1"
  if [ "$at" = "$last" ] && [ "$now" = deployed ]; then finish "$1"; return; fi
  case $now in deployed) statuses ;; failed) statuses "$1" ;; esac
  unchanged "$1-check"
  routes "$1-check"
  # Helm stores the new revision before it touches an object, so without one it stopped before both.
  [ "$at" = "$last" ] || stop "$1: Helm recorded no new revision and nothing changed; nothing needs restoring; the run ends here"
  why="no repeat: the run ends here"
  if failed_on_provider_only "$1"; then
    if [ -e "$work/repeated" ]; then
      why="the one repeat of this run was used: the run ends here"
    else
      touch "$work/repeatable-$1"
      why="a failure of the admission provider, not of the release (ADM-PROVIDER-DOWN alone): one 'repeat' is possible, with supervision"
    fi
  fi
  stop "$1 is '$now'; the live objects are unchanged and nothing needs restoring; $why"
}

clean_revision() {
  known "$1"
  [ -e "$work/done-$1" ] || stop "$1: this run verified no revision of it"
  [ "$2" = "$(cat "$work/done-$1")" ] || stop "$1 '$2' is not the revision this run verified, $(cat "$work/done-$1")"
  inputs; cluster
  was=$(h history "$1" --max 1000 -o json | jq -r --argjson n "$2" '.[] | select(.revision == $n) | .status') || stop "$1: no history"
  case $was in deployed | superseded) ;; *) stop "$1 $2 is '${was:-absent}'" ;; esac
  clean "$1" "$2"
  echo "on $context"
}

end() {
  for r in $releases; do [ -e "$work/done-$r" ] || stop "$r was not upgraded"; done
  inputs; cluster; fresh; statuses
  moved=
  for r in $releases; do
    at=$(revision "$r") || stop "$r: cannot read the revision"
    [ "$at" = "$(cat "$work/done-$r")" ] || moved="$moved $r"
    clean "$r" "$(cat "$work/done-$r")"
  done
  cp "$work/revisions/ztd-edge-$(cat "$work/done-ztd-edge")/values.json" "$work/ztd-edge.direct.values.yaml" || stop "cannot write the values of the entry"
  (cd "$work" && shasum -a 256 ztd-edge.direct.values.yaml) || stop "cannot hash the values of the entry"
  [ -z "$moved" ] || stop "moved since their upgrade:$moved"
  unchanged end
  routes end
  watched
  touch "$work/watch/stop"
  echo "PASS end: the clean revisions above are the rollback targets"
}

# The question to ask before a new run: a lost watch says so here, whatever else happened.
intact() {
  hooks_ran=
  inputs; cluster; fresh; watched
  echo "PASS intact: the server confirms the watch, and no pod was born or gone"
}

# Not a step: it runs beside them, writes nothing to run.log and has its own lock.
watch() {
  cluster
  mkdir -p "$work/watch"
  inputs watch/approved-files
  if [ -e "$work/watch/cluster" ]; then [ "$id $approved" = "$(cat "$work/watch/cluster")" ] || stop "this watch began on another cluster, or with another commit"; fi
  [ -e "$work/watch/state.json" ] || [ ! -e "$work/stored" ] || stop "'before' ran already and the state of its watch is gone: the run ends here"
  echo "$id $approved" > "$work/watch/cluster"
  exec python3 "$here/tools/watch-pods.py" run "$work/watch" "$context" "$watch_seconds"
}

case "${1:-}:$#" in
  watch:1) step=(watch) ;;
  before:1 | end:1 | intact:1) step=("$1") ;;
  upgrade:2 | repeat:2 | check:2) step=("$1" "$2") ;;
  clean-revision:3) step=(clean_revision "$2" "$3") ;;
  *) usage ;;
esac
mkdir -p "$work"
work=$(cd "$work" && pwd -P)
if git -C "$work" rev-parse --is-inside-work-tree > /dev/null 2>&1; then
  rmdir "$work" 2> /dev/null || true
  stop "ZTD_WORK is inside a repository"
fi
chmod 700 "$work"
if [ "$1" = watch ]; then watch; fi
mkdir "$work/lock" 2> /dev/null || stop "another step is running, or one was killed: see 'When something fails' before removing $work/lock"
# No trap: a killed step must leave its lock, because Helm may still be running. `|| rc=` would turn off `set -e`
# inside the step.
set +e
{ set -e; echo "== $(date -u +%FT%TZ) $*"; "${step[@]}"; } 2>&1 | tee -a "$work/run.log"
rc=$?
refused=$(grep -c 'ADM-PROVIDER-DOWN: ' "$work/run.log")
[ "$refused" = 0 ] || echo "the admission provider did not answer: $refused lines in run.log so far, to be reported with the result" | tee -a "$work/run.log"
rmdir "$work/lock" 2> /dev/null
exit $rc
