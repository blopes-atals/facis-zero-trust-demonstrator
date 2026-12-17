#!/usr/bin/env bash
# Cases for timeouts.sh against a simulated kubectl and helm (no cluster): the order of the upgrades in
# both directions, a run continued half way, and the refusals, after which nothing may have been upgraded.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"; export STATE="$work/state" PATH="$work/bin:$PATH"

# The live state is the three limits in $STATE; the log holds each upgrade as "<limit> <seconds>".
cat > "$work/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
read -r w p v < "$STATE"
policy=Fail; [ "${CASE:-}" != open ] || [ "$w" -eq 3 ] || policy=Ignore
case "$*" in
  *validatingwebhookconfiguration*) jq -n --argjson w "$w" --arg f "$policy" '{webhooks: [{name: "validation.gatekeeper.sh", timeoutSeconds: $w, failurePolicy: $f,
    namespaceSelector: {matchExpressions: [{key: "facis.ztd/admission-proof", operator: "In", values: ["true"]}]}}]}' ;;
  *providers.externaldata*) jq -n --argjson p "$p" '{spec: {timeout: $p}}' ;;
  *"get deploy ztd-admission-provider"*) jq -n --arg v "--request-timeout=${v}s" '{spec: {template: {spec: {containers: [{args: [$v]}]}}}}' ;;
  *) echo "no answer for: $*" >&2; exit 9 ;;
esac
STUB
cat > "$work/bin/helm" <<'STUB'
#!/usr/bin/env bash
read -r w p v < "$STATE"
manifest() { # release
  if [ "$1" = gatekeeper ]; then printf 'kind: ValidatingWebhookConfiguration\n  timeoutSeconds: %s\n' "$w"
  else printf 'kind: Provider\n  timeout: %s\n            - --request-timeout=%ss\n  replicas: %s\n' "$p" "$v" "${2:-2}"; fi
}
case "$*" in
  "plugin install"*) ;;
  list*) chart=${CHART:-gatekeeper-3.23.1}; jq -n --arg c "$chart" '[{name: "gatekeeper", chart: $c}]' ;;
  "get manifest "*) manifest "$3" ;;
  "upgrade "*)
    for a in "$@"; do case "$a" in
      validatingWebhookTimeoutSeconds=*) w=${a#*=}; what="webhook $w" ;;
      provider.timeoutSeconds=*) p=${a#*=}; what="provider $p" ;;
      requestTimeout=*) v=${a#*=}; v=${v%s}; what="verifier $v" ;;
    esac; done
    [ "$2" = gatekeeper ] || [ "$v" -lt "$p" ] || { echo "requestTimeout must be shorter" >&2; exit 1; }    # as the chart does
    case "$*" in
      *--dry-run=server*) replicas=2; [ "${CASE:-}" != drift ] || replicas=1
        manifest "$2" "$replicas" | jq -Rs '{manifest: .}' ;;
      *) [ "${CASE:-}" != broken ] || [ "${what%% *}" != provider ] || { echo "upgrade failed" >&2; exit 1; }
        echo "$what" >> "$STATE.log"; echo "$w $p $v" > "$STATE" ;;
    esac ;;
  *) echo "no answer for: $*" >&2; exit 9 ;;
esac
STUB
chmod +x "$work/bin/kubectl" "$work/bin/helm"
# The pinned digest is checked against the archive: this stands in for it.
printf '#!/usr/bin/env bash\necho "%s  x"\n' "$(sed -n 's/^GATEKEEPER_CHART_SHA256=//p' "$here/../tools/pins.env")" > "$work/bin/sha256sum"
chmod +x "$work/bin/sha256sum"
touch "$work/gatekeeper-$(sed -n 's/^GATEKEEPER_CHART_VERSION=//p' "$here/../tools/pins.env").tgz"

failures=0
# check <name> <live limits> <arguments> <expected status> <expected upgrades, ";" between them> [text]
check() {
  local out status=0 done_
  echo "$2" > "$STATE"; : > "$STATE.log"
  # shellcheck disable=SC2086 # the arguments are separate words
  out=$(BIN="$work" "$here/timeouts.sh" $3 2>&1) || status=$?
  done_=$(paste -sd ';' "$STATE.log")
  if [ "$status" -eq "$4" ] && [ "$done_" = "$5" ] && grep -qF -- "${6:-}" <<<"$out"; then echo "ok    $1"
  else echo "FAIL  $1: status $status, upgrades '$done_', output: $out"; failures=$((failures + 1)); fi
}
check "raise: webhook, provider, verifier" "3 2 1" "10 8 6" 0 "webhook 10;provider 8;verifier 6"
check "lower: verifier, provider, webhook" "10 8 6" "3 2 1" 0 "verifier 1;provider 2;webhook 3"
check "a raise that stopped half way is continued" "10 2 1" "10 8 6" 0 "provider 8;verifier 6"
check "and is undone" "10 8 1" "3 2 1" 0 "provider 2;webhook 3"
check "nothing to do" "10 8 6" "10 8 6" 0 ""
check "show" "10 8 6" "show" 0 "" "10 8 6"
DRY_RUN=1 check "dry run, raise" "3 2 1" "10 8 6" 0 "" "nothing was changed"
DRY_RUN=1 check "dry run, lower" "10 8 6" "3 2 1" 0 "" "nothing was changed"
check "verifier not shorter than provider" "3 2 1" "10 6 6" 1 "" "must satisfy"
check "webhook above the API server's maximum" "3 2 1" "31 8 6" 1 "" "must satisfy"
check "not a number" "3 2 1" "10 8 6s" 1 "" "not a whole number"
check "one limit up, another down" "10 8 6" "12 8 5" 1 "" "only rises or only falls"
CASE=drift check "the release would change elsewhere" "10 2 1" "10 8 6" 1 "" "more than the time limits"
CASE=open check "the webhook no longer fails closed" "3 2 1" "10 8 6" 1 "webhook 10" "no longer fails closed"
CASE=broken check "a failed upgrade stops the run" "3 2 1" "10 8 6" 1 "webhook 10"
CHART=gatekeeper-3.22.0 check "another Gatekeeper chart" "3 2 1" "10 8 6" 1 "" "installed Gatekeeper chart"
CHART=ztd-0.1.0 check "the umbrella layout" "3 2 1" "10 8 6" 1 "" "standalone layout"
[ "$failures" -eq 0 ]
