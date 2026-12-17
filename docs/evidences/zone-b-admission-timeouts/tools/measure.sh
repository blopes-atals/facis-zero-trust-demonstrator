#!/usr/bin/env bash
# Reads and measures the admission path of a zone for the change of its time limits. It stores nothing in
# the zone: it reads, opens port-forwards on 127.0.0.1 to the provider's metrics, and sends single creates with
# --dry-run=server, one at a time.
#
#   KUBECONFIG=<zone> measure.sh state   <new file>          reads only: limits, webhook scope, policy, ready endpoints
#                     measure.sh compare <before> <after>    two such files: only the time limits may differ (no cluster)
#   KUBECONFIG=<zone> measure.sh samples <new dir> [secs]    port-forward: the metrics of each replica, twice, 600 s apart
#   KUBECONFIG=<zone> measure.sh cold    <new dir> <pod manifest> signed|unsigned [samples]
#                                                            port-forward and dry-runs: the time of a cold verification
#
# Exit 0: done, or only the limits differ. Exit 1: a check failed or a sample is not valid. The files are not
# masked: keep them in a private folder.
set -euo pipefail
NS=gatekeeper-system LABEL=app.kubernetes.io/name=ztd-admission-provider
WAIT="${WAIT:-330}"    # seconds before each further cold sample: the cache keeps a good verdict for 300 s
LIMIT=25               # seconds in which a cold sample must end: a stored refusal would last 30 s
die() { echo "measure: $*" >&2; exit 1; }
usage() { awk 'NR > 1 && !/^#/ {exit} NR > 1' "$0" >&2; exit 2; }
k() { kubectl --request-timeout=40s "$@"; }
now() { jq -n 'now * 1000 | floor'; }    # milliseconds
utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

state() {
  work=$(mktemp -d); trap close EXIT
  read_to() { local file=$1; shift; k "$@" -o json > "$work/$file" || die "$file could not be read"; }
  read_to h get validatingwebhookconfiguration gatekeeper-validating-webhook-configuration
  read_to m get mutatingwebhookconfigurations
  read_to p get providers.externaldata.gatekeeper.sh ztd-image-verifier
  read_to d -n "$NS" get deploy ztd-admission-provider
  read_to t -n "$NS" get configmap ztd-admission-provider-trust
  read_to c get constraints
  read_to n get namespaces
  read_to e get endpointslices.discovery.k8s.io -A
  jq -nS --slurpfile h "$work/h" --slurpfile m "$work/m" --slurpfile p "$work/p" --slurpfile d "$work/d" --slurpfile t "$work/t" \
    --slurpfile c "$work/c" --slurpfile n "$work/n" --slurpfile e "$work/e" '
    $h[0] as $h | $m[0] as $m | $p[0] as $p | $d[0] as $d | $t[0] as $t | $c[0] as $c | $n[0] as $n | $e[0] as $e |
    ([$n.items[] | select(.metadata.labels["facis.ztd/admission-proof"] == "true") | {key: .metadata.name, value: .metadata.labels}] | from_entries) as $selected
    | {webhooks: $h.webhooks,
       gatekeeperMutatingWebhooks: [$m.items[] | select(.metadata.name | test("gatekeeper"))  | {name: .metadata.name, webhooks}],
       provider: $p.spec, deployment: {replicas: $d.spec.replicas, template: $d.spec.template}, trust: $t.data,
       constraints: ([$c.items[] | {key: (.kind + "/" + .metadata.name), value: .spec}] | from_entries),
       selectedNamespaces: $selected,
       readyEndpoints: ([$e.items[] | select(.metadata.namespace == "gatekeeper-system" or $selected[.metadata.namespace] != null)
           | {s: (.metadata.namespace + "/" + (.metadata.labels["kubernetes.io/service-name"] // .metadata.name)), r: ([.endpoints[]? | select(.conditions.ready == true)] | length)}]
         | group_by(.s) | map({key: .[0].s, value: (map(.r) | add)}) | from_entries)}' > "$work/state"
  mv "$work/state" "$1"
}
limits='[([.webhooks[].timeoutSeconds] | unique | join("/")), .provider.timeout, ([.deployment.template.spec.containers[].args[]? | select(startswith("--request-timeout=")) | sub(".*="; "")] | join("/"))] | join(", ")'
compare() {
  local a b f
  # Everything but the time limits. An unreadable or empty file stops here.
  f='select((.webhooks | length) > 0 and .provider != null and .deployment.template != null)
    | del(.webhooks[].timeoutSeconds, .provider.timeout)
    | .deployment.template.spec.containers |= map(.args |= map(select(startswith("--request-timeout=") | not)))'
  a=$(jq -eS "$f" "$1") || die "$1 is not a whole state"
  b=$(jq -eS "$f" "$2") || die "$2 is not a whole state"
  echo "limits (webhook, provider, verifier): $(jq -r "$limits" "$1") before, $(jq -r "$limits" "$2") after"
  if [ "$a" = "$b" ]; then echo "nothing but the time limits differs"; return; fi
  diff <(echo "$a") <(echo "$b") || true
  die "more than the time limits differs"
}

# The two replicas, each with its own port-forward: names, uids and ports are lists with the same order.
names=(); uids=(); ports=(); pids=(); work=""
close() {
  local p
  for p in ${pids[@]+"${pids[@]}"}; do kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done
  [ ${#pids[@]} -eq 0 ] || echo "$(utc) port-forwards closed"
  pids=(); [ -z "$work" ] || rm -rf "$work"; work=""
}
replicas() { # name, uid and restarts of each ready provider pod
  k -n "$NS" get pods -l "$LABEL" -o json | jq -r '.items[] | select(.metadata.deletionTimestamp == null and any(.status.conditions[]?; .type == "Ready" and .status == "True"))
    | [.metadata.name, .metadata.uid, ([.status.containerStatuses[].restartCount] | add)] | @tsv' | sort
}
open() {
  local n u i=0 j port
  work=$(mktemp -d); trap close EXIT; trap 'exit 130' INT TERM HUP
  replicas > "$work/replicas"
  [ "$(wc -l < "$work/replicas")" -eq 2 ] || die "two ready provider replicas are needed"
  while read -r n u _; do names[i]=$n; uids[i]=$u; i=$((i + 1)); done < "$work/replicas"
  for i in 0 1; do
    kubectl -n "$NS" port-forward --address 127.0.0.1 "pod/${names[i]}" :9090 > "$work/forward-$i" 2>&1 & pids[i]=$!
    port=""
    for j in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) -> 9090$/\1/p' "$work/forward-$i"); [ -z "$port" ] || break; sleep 0.5
    done
    [ -n "$port" ] || die "no port-forward to ${names[i]} (try $j)"
    ports[i]=$port
    echo "$(utc) replica $((i + 1)): pod ${names[i]}, uid ${uids[i]}"
  done
}
same_replicas() { replicas > "$work/again" && cmp -s "$work/replicas" "$work/again"; }
metrics() { # <replica index> <file>
  kill -0 "${pids[$1]}" 2>/dev/null && curl -sf -m 5 "http://127.0.0.1:${ports[$1]}/metrics" > "$2" && grep -q '^ztd_admission_cache_misses_total ' "$2"
}
value() { awk -v n="$2" '$1 == n {print $2; f = 1} END {if (!f) print 0}' "$1"; }

samples() {
  local dir=$1 pause=${2:-600} n i
  open
  for n in 1 2; do
    for i in 0 1; do metrics "$i" "$dir/sample-$n-${names[i]}" || die "the metrics of ${names[i]} could not be read"; done
    echo "$(utc) sample $n read"; [ "$n" -eq 2 ] || sleep "$pause"
  done
  same_replicas || die "a replica was replaced or restarted: the samples are not valid"
  for i in 0 1; do
    for n in ztd_admission_cache_misses_total ztd_admission_cache_hits_total ztd_admission_request_duration_seconds_count 'ztd_admission_verdicts_total{code="ADM-PROVIDER-DOWN"}'; do
      echo "replica $((i + 1)) $n +$(($(value "$dir/sample-2-${names[i]}" "$n") - $(value "$dir/sample-1-${names[i]}" "$n")))"
    done
  done
}

# A request that meets a verification under way waits for it, and one that times out leaves it running. So on one
# replica the verification ends between the sending of the last request that timed out and the first other answer, whatever
# the limit is.
DOWN='denied the request: \[ztd-verified-images\] ADM-PROVIDER-DOWN: verification (did not finish within [0-9.]+m?s|still in progress; retry)$'
cold() {
  local dir=$1 manifest=$2 want=$3 count=${4:-1} n i s run t0 t1 answer done_ who first last sum
  grep -q '^kind: Pod$' "$manifest" || die "$manifest is not a pod manifest"
  open
  for ((n = 1; n <= count; n++)); do
    [ "$n" -eq 1 ] || { echo "$(utc) waiting $WAIT s for the caches to expire"; sleep "$WAIT"; }
    run=$(openssl rand -hex 8); first=("" ""); last=(0 0); done_=""; s=0
    for i in 0 1; do metrics "$i" "$work/before-$i" || die "the metrics of ${names[i]} could not be read"; done
    while [ -z "$done_" ]; do
      s=$((s + 1)); t0=$(now)
      if answer=$(sed "s/RUN/$run/" "$manifest" | k create --dry-run=server -o name -f - 2>&1); then answer="admitted $answer"; fi
      t1=$(now); who=""
      for i in 0 1; do
        metrics "$i" "$work/after-$i" || die "the metrics of ${names[i]} could not be read"
        case $(($(value "$work/after-$i" ztd_admission_request_duration_seconds_count) - $(value "$work/before-$i" ztd_admission_request_duration_seconds_count))) in
          0) ;; 1) who="$who$i" ;; *) who="${who}many" ;;
        esac
      done
      echo "$(utc) sample $n request $s replica $([[ "$who" =~ ^[01]$ ]] && echo $((who + 1)) || echo unclear) ms $((t1 - t0)) answer $answer" >> "$dir/requests.txt"
      case "$who" in 0 | 1) ;; *) die "sample $n: request $s cannot be given to one replica (an audit or another admission ran): not valid, start again" ;; esac
      if [ -z "${first[who]}" ]; then
        first[who]=$t0
        [ "$(value "$work/after-$who" ztd_admission_cache_misses_total)" -gt "$(value "$work/before-$who" ztd_admission_cache_misses_total)" ] ||
          die "sample $n: replica $((who + 1)) answered from its cache: not cold"
      fi
      sum=$(jq -n --argjson a "$(value "$work/after-$who" ztd_admission_request_duration_seconds_sum)" --argjson b "$(value "$work/before-$who" ztd_admission_request_duration_seconds_sum)" '($a - $b) * 1000 | round')
      for i in 0 1; do mv "$work/after-$i" "$work/before-$i"; done
      if [[ "$answer" != *$'\n'* ]] && grep -qE "$DOWN" <<<"$answer"; then
        last[who]=$((t0 - first[who]))    # when this request was sent the verification had not ended
        [ $((t1 - first[who])) -lt $((LIMIT * 1000)) ] || die "sample $n: no verdict in $LIMIT s"
        continue
      fi
      done_=$((t1 - first[who]))
    done
    case "$want:$answer" in
      signed:"admitted pod/"*) ;;
      unsigned:*'denied the request: [ztd-verified-images] ADM-UNSIGNED: no valid signature by a trusted key for '*) [[ "$answer" != *$'\n'* ]] || die "sample $n: a mixed answer, see requests.txt" ;;
      *) die "sample $n: not the expected answer for the $want pod, see requests.txt" ;;
    esac
    [ "$done_" -lt $((LIMIT * 1000)) ] || die "sample $n: the verdict took more than $LIMIT s: it proves nothing about stored time-outs"
    echo "$(utc) sample $n replica $((who + 1)) pod ${names[who]} $want: verdict after ${last[who]} to $done_ ms, time-outs before it: $([ "${last[who]}" -eq 0 ] && echo none || echo yes), last request $sum ms in the provider" | tee -a "$dir/cold.txt"
  done
  same_replicas || die "a replica was replaced or restarted: the samples are not valid"
}

[ $# -ge 2 ] || usage
for tool in kubectl jq curl openssl; do command -v "$tool" >/dev/null || die "$tool is missing"; done
mode=$1; shift
umask 077
if [ "$mode" != compare ]; then
  : "${KUBECONFIG:?set KUBECONFIG to the zone}"
  [ ! -e "$1" ] || die "$1 exists: give a new one"
  echo "context: $(kubectl config current-context)"
fi
case "$mode:$#" in
  state:1) state "$1"; echo "limits (webhook, provider, verifier): $(jq -r "$limits" "$1")" ;;
  compare:2) compare "$1" "$2" ;;
  samples:1 | samples:2) mkdir -p "$1"; samples "$@" ;;
  cold:3 | cold:4) case "$3" in signed | unsigned) ;; *) usage ;; esac; mkdir -p "$1"; cold "$@" ;;
  *) usage ;;
esac
