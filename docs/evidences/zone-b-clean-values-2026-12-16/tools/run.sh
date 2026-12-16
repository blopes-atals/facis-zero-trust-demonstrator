#!/usr/bin/env bash
# The redeploy, one step per call. Stops at the first failed check; every step appends to $ZTD_WORK/run.log.
#   run.sh before              routes, revisions, hooks, archive, snapshot, rehearsal of the six; stores nothing
#   run.sh upgrade <release>   checks, warm-up, THE UPGRADE, checks; once per release
#   run.sh check <release>     reads only: after a STOP, what state is the release in? Finishes its checks if it is good
#   run.sh repeat <release>    THE UPGRADE again, after an ADM-PROVIDER-DOWN that changed nothing; supervised
#   run.sh end                 final checks, the clean revisions, the clean values of the entry
#   run.sh clean-revision <release> <revision>    is this revision a safe rollback target?
# ZTD_CONTEXT          kubectl context. Production is recognised by the cluster, not by this name
# ZTD_ISOLATED=1       required on any other cluster, refused on production: runs the token store's normal hooks,
#                      skips the routes and the approved revision numbers
# ZTD_APPROVED_COMMIT  the 40-character commit the approval names
# ZTD_PACKAGES         directory of the six approved packages
# ZTD_WORK             private directory outside the repository, a new one per run
# On production: KUBECONFIG with both zones and ZTD_ENTRY_CA, for check-routes.sh.
set -euo pipefail
umask 077
usage() { sed -n 2,15p "$0" >&2; exit 2; }
stop() { echo "STOP: $*" >&2; exit 1; }
here=$(cd "$(dirname "$0")/.." && pwd)
context=${ZTD_CONTEXT:?} approved=${ZTD_APPROVED_COMMIT:?} packages=${ZTD_PACKAGES:?} work=${ZTD_WORK:?}
# SHA-256 of the UID of zone B's kube-system namespace
production_id=7e079fc53dd0540978cf4561bc672ef5f42768b933b37c6a6bea7c6b47d4d519
releases="ztd-resource ztd-participant ztd-connector ztd-guard ztd-token-store ztd-edge"
h() { helm --kube-context "$context" -n ztd-m3-b "$@"; }
k() { kubectl --context "$context" -n ztd-m3-b "$@"; }

inputs() {
  [ "$(git -C "$here" rev-parse HEAD)" = "$approved" ] || stop "this checkout is not the approved commit"
  dirty=$(git -C "$here" status --porcelain --ignored -- "$here") || stop "git status failed"
  [ -z "$dirty" ] || stop "the record was edited: $dirty"
  # Also against files git was told not to look at.
  git -C "$here" ls-tree -r HEAD -- . > "$work/approved-files" || stop "git ls-tree failed"
  while read -r _ _ blob path; do
    [ "$(git -C "$here" hash-object -- "$path")" = "$blob" ] || stop "$path is not the approved file"
  done < "$work/approved-files"
  (cd "$packages" && shasum -a 256 -c "$here/packages.sha256") || stop "a package is not the approved one"
}

tools() {
  for t in helm kubectl jq python3 perl curl uuidgen shasum; do command -v $t > /dev/null || stop "$t is missing"; done
  python3 -c 'import yaml' || stop "Python has no PyYAML"
  case $(helm version --short) in v4.3.0*) ;; *) stop "Helm 4.3.0 is needed" ;; esac
}

# Which cluster is this? Sets $production.
cluster() {
  uid=$(kubectl --context "$context" get namespace kube-system -o jsonpath='{.metadata.uid}') || stop "cannot read the cluster's identity"
  [ -n "$uid" ] || stop "the cluster has no identity"
  if [ "$(printf %s "$uid" | shasum -a 256 | cut -d' ' -f1)" = "$production_id" ]; then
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

# The values given, the computed values, the manifest and the hooks of a revision, read without error and
# without the removed node.
clean() {
  dir=$work/revisions/$1-$2
  mkdir -p "$dir"
  h get values "$1" --revision "$2" -o yaml > "$dir/values.yaml" || stop "$1 $2: cannot read the values"
  h get values "$1" --revision "$2" --all -o yaml > "$dir/computed.yaml" || stop "$1 $2: cannot read the computed values"
  h get manifest "$1" --revision "$2" > "$dir/manifest.yaml" || stop "$1 $2: cannot read the manifest"
  h get hooks "$1" --revision "$2" > "$dir/hooks.yaml" || stop "$1 $2: cannot read the hooks"
  for f in values computed manifest; do [ -s "$dir/$f.yaml" ] || stop "$1 $2: $f is empty"; done
  if [ "$1" = ztd-token-store ]; then grep -q ztd-token-store-migrate "$dir/hooks.yaml" || stop "$1 $2: no migration hook"; fi
  if grep -l rspf6 "$dir"/*.yaml; then stop "$1 $2 names the removed node"; fi
  echo "$1 revision $2: clean"
}

# Rehearse $1 into $work/$3 until it passes $2 times in a row, at most six tries. Only ADM-PROVIDER-DOWN is tried again.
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

unchanged() {
  snapshot "$1"
  python3 "$here/tools/compare-snapshots.py" "$work/snapshot-before.jsonl" "$work/snapshot-$1.jsonl" || stop "the zone changed"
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
  tools; inputs; cluster; provider; statuses; routes before
  mkdir -p "$work/archive" "$work/stored"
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
  for r in $releases; do rehearse "$r" 1 rehearsal; done
  (cd "$work" && shasum -a 256 archive/*.json rehearsal/*.objects.json > recovery.sha256)
  unchanged rehearsed
  touch "$work/before-passed"
  echo "PASS before: nothing was stored on the zone"
}

known() { case " $releases " in *" $1 "*) ;; *) stop "unknown release $1" ;; esac; }

at_expected() {
  at=$(revision "$1") || stop "$1: cannot read the revision"
  [ "$at" = "$(cat "$work/expected-$1")" ] || stop "$1 is at revision $at, not $(cat "$work/expected-$1"): something else wrote"
}

# The checks every step on one release starts with.
ready_for() {
  known "$1"
  [ -e "$work/before-passed" ] || stop "'before' has not passed in $work"
  for s in $releases; do
    [ "$s" = "$1" ] && break
    [ -e "$work/done-$s" ] || stop "$s comes first"
  done
  [ ! -e "$work/done-$1" ] || stop "$1 is done"
  inputs; cluster
}

upgrade() {
  ready_for "$1"
  [ ! -e "$work/started-$1" ] || stop "$1 was already upgraded by this run: use 'check'"
  provider; statuses; at_expected "$1"
  write "$1"
}

repeat() {
  ready_for "$1"
  [ -e "$work/started-$1" ] || stop "$1 was not upgraded by this run"
  provider; statuses "$1"; at_expected "$1"
  failed_on_provider_only "$1" || stop "the failure was not ADM-PROVIDER-DOWN alone"
  routes "$1-failed"
  write "$1"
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
  inputs
  echo "$(date -u +%FT%TZ) UPGRADE $r from revision $(cat "$work/expected-$r") ${hooks[*]:-}"
  echo $(($(cat "$work/expected-$r") + 1)) > "$work/expected-$r"
  touch "$work/started-$r"
  h upgrade "$r" "$packages/$r.tgz" --reset-values -f "$here/values/$r.values.yaml" --server-side=true \
    --history-max 0 ${hooks[@]+"${hooks[@]}"} --wait --timeout 5m > "$work/upgrade-$r.out" 2>&1 ||
    { cat "$work/upgrade-$r.out"; stop "$r: the upgrade failed; next: check $r"; }
  finish "$r"
}

# Reads only. What a successful upgrade must leave behind.
finish() {
  at_expected "$1"
  new=$(cat "$work/expected-$1")
  statuses
  clean "$1" "$new"
  python3 "$here/tools/compare.py" "$work/warm/$1.manifest.yaml" "$work/warm/$1.hooks.yaml" -- \
    "$work/revisions/$1-$new/manifest.yaml" "$work/revisions/$1-$new/hooks.yaml" > "$work/recorded-$1.diff" || stop "$1: comparison failed"
  grep -q 'differences=0$' "$work/recorded-$1.diff" || stop "$1: the recorded revision is not the rehearsed one"
  unchanged "$1"
  routes "$1"
  echo "$new" > "$work/done-$1"
  echo "PASS $1: revision $new"
}

check() {
  ready_for "$1"
  [ -e "$work/started-$1" ] || stop "$1 was not upgraded by this run: nothing was written for it"
  last=$(cat "$work/expected-$1")
  at=$(revision "$1") || stop "$1: cannot read the revision"
  now=$(h status "$1" -o json | jq -er .info.status) || stop "$1: no status"
  if [ "$at" = $((last - 1)) ]; then
    # Helm stores the new revision before it touches an object, so it stopped before both.
    if [ "$now" = failed ]; then
      # That write was a repeat: the release is still at the failed revision before it.
      statuses "$1"; unchanged "$1-check"
      echo "$at" > "$work/expected-$1"
      stop "$1: Helm recorded no new revision and nothing changed; 'repeat' may run again once the cause is known"
    fi
    statuses; unchanged "$1-check"
    echo $((last - 1)) > "$work/expected-$1"
    rm "$work/started-$1"
    stop "$1: Helm recorded no new revision and nothing changed; 'upgrade' may run again once the cause is known"
  fi
  at_expected "$1"
  if [ "$now" = deployed ]; then finish "$1"; return; fi
  unchanged "$1-check"
  routes "$1-check"
  if failed_on_provider_only "$1"; then why="ADM-PROVIDER-DOWN alone: 'repeat' is possible, with supervision"; else why="no repeat"; fi
  stop "$1 is '$now'; the live objects are unchanged and nothing needs restoring; $why"
}

clean_revision() {
  known "$1"
  cluster
  case $2 in '' | 0* | *[!0-9]*) stop "'$2' is not a revision" ;; esac
  was=$(h history "$1" --max 1000 -o json | jq -r --argjson n "$2" '.[] | select(.revision == $n) | .status') || stop "$1: no history"
  case $was in deployed | superseded) ;; *) stop "$1 $2 is '${was:-absent}'" ;; esac
  clean "$1" "$2"
  echo "on $context"
}

end() {
  for r in $releases; do [ -e "$work/done-$r" ] || stop "$r was not upgraded"; done
  inputs; cluster; statuses
  for r in $releases; do
    at=$(revision "$r") || stop "$r: cannot read the revision"
    [ "$at" = "$(cat "$work/done-$r")" ] || stop "$r moved since its upgrade"
    clean "$r" "$(cat "$work/done-$r")"
  done
  cp "$work/revisions/ztd-edge-$(cat "$work/done-ztd-edge")/values.yaml" "$work/ztd-edge.direct.values.yaml"
  (cd "$work" && shasum -a 256 ztd-edge.direct.values.yaml)
  unchanged end
  routes end
  echo "PASS end: the clean revisions above are the rollback targets"
}

case "${1:-}:$#" in
  before:1 | end:1) step=("$1") ;;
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
mkdir "$work/lock" 2> /dev/null || stop "another step is running, or one was killed: see 'When something fails' before removing $work/lock"
# No trap: a killed step must leave its lock, because Helm may still be running. `|| rc=` would turn off `set -e`
# inside the step.
set +e
{ set -e; echo "== $(date -u +%FT%TZ) $*"; "${step[@]}"; } 2>&1 | tee -a "$work/run.log"
rc=$?
rmdir "$work/lock" 2> /dev/null
exit $rc
