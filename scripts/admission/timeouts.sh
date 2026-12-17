#!/usr/bin/env bash
# Change the three admission time limits of an installed zone, one Helm upgrade per limit, in the order
# that keeps each limit below the one around it at every moment:
#
#   webhook   the API server waits for Gatekeeper      (validatingWebhookTimeoutSeconds)
#   provider  Gatekeeper waits for the provider        (provider.timeoutSeconds, object Provider)
#   verifier  the provider waits for a verification    (requestTimeout, --request-timeout)
#
#   KUBECONFIG=<zone> BIN=<dir holding the Gatekeeper chart archive> \
#   [DRY_RUN=1] scripts/admission/timeouts.sh <webhook> <provider> <verifier>    whole seconds
#   KUBECONFIG=<zone> scripts/admission/timeouts.sh show
#
#   scripts/admission/timeouts.sh 10 8 6    raise: webhook, then provider, then verifier
#   scripts/admission/timeouts.sh 3 2 1     lower: verifier, then provider, then webhook
#
# Every other value of the two releases is kept (--reuse-values). Before each upgrade a server-side dry
# run of it is compared with the installed release: if anything but the time limits differs, it stops.
# After each upgrade the live limit is read back, with the webhook's scope and failurePolicy: Fail. A run
# that stopped half way is safe, and is continued, or undone, by running the script again.
#
# The limits are cluster-wide: they hold for every namespace labelled facis.ztd/admission-proof=true.
# Only the verifier's limit restarts pods, the provider's, which empties both replicas' caches.
# DRY_RUN=1 shows the order and what each upgrade would change; it sends server-side dry runs only.
#
# Standalone layout only (releases gatekeeper and admission). In the umbrella layout the limits are the
# zone file's (gatekeeper.validatingWebhookTimeoutSeconds, admissionProvider.provider.timeoutSeconds,
# admissionProvider.requestTimeout).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
# shellcheck source=scripts/tools/pins.env disable=SC1091
. scripts/tools/pins.env
# shellcheck source=scripts/admission/checks.sh
. scripts/admission/checks.sh
die() { echo "timeouts: $*" >&2; exit 1; }

# The live limits, in whole seconds: "<webhook> <provider> <verifier>".
limits() {
  local t verifier
  t=$(admission_timeouts) || return 1
  verifier=$(jq -r '.requestTimeout | capture("^(?<n>[0-9]+)s$").n' <<<"$t" 2>/dev/null) || return 1
  jq -er --arg v "$verifier" 'select(.webhook != null) | "\(.webhook) \(.provider) \($v)"' <<<"$t"
}

if [ "${1:-}" = show ] && [ $# -eq 1 ]; then
  now=$(limits) || die "the limits could not be read"
  echo "webhook, provider, verifier (s): $now"
  exit
fi
[ $# -eq 3 ] || { sed -n '2,31p' "$0" >&2; exit 2; }
for n in "$@"; do [[ "$n" =~ ^[1-9][0-9]?$ ]] || die "'$n' is not a whole number of seconds"; done
if [ "$3" -ge "$2" ] || [ "$2" -ge "$1" ] || [ "$1" -gt 30 ]; then
  die "the limits must satisfy verifier < provider < webhook <= 30, read $3, $2, $1"
fi

: "${BIN:?set BIN}"
chart="$BIN/gatekeeper-$GATEKEEPER_CHART_VERSION.tgz"
[ -f "$chart" ] || die "Gatekeeper chart not found: $chart"
sha=$(if command -v sha256sum >/dev/null; then sha256sum "$chart"; else shasum -a 256 "$chart"; fi | cut -d' ' -f1)
[ "$sha" = "$GATEKEEPER_CHART_SHA256" ] || die "$chart is not the pinned chart"
[ "$(admission_layout)" = standalone ] || die "the standalone layout is not installed here"
[ "$(helm list -n "$admission_ns" -o json | jq -r '.[] | select(.name == "gatekeeper") | .chart')" = "gatekeeper-$GATEKEEPER_CHART_VERSION" ] ||
  die "the installed Gatekeeper chart is not $GATEKEEPER_CHART_VERSION"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
admission_helm_home "$work/helm"

read -r w p v <<<"$(limits)"
[ -n "${v:-}" ] || die "the limits could not be read"
echo "now:  webhook $w s, provider $p s, verifier $v s"
echo "then: webhook $1 s, provider $2 s, verifier $3 s"
if [ "$1" -ge "$w" ] && [ "$2" -ge "$p" ] && [ "$3" -ge "$v" ]; then order="webhook provider verifier"
elif [ "$1" -le "$w" ] && [ "$2" -le "$p" ] && [ "$3" -le "$v" ]; then order="verifier provider webhook"
else die "some limits would rise and others fall; go through a set that only rises or only falls"; fi

# upgrade <limit> <seconds> [helm args]: the one Helm upgrade that sets that limit. No hooks: the chart is
# the installed one, so its CRD and namespace-label jobs have nothing to do.
upgrade() {
  local limit=$1 seconds=$2; shift 2
  case "$limit" in
    webhook) helm upgrade gatekeeper "$chart" -n "$admission_ns" --reuse-values --no-hooks --post-renderer ztd-webhook-scope \
      --set validatingWebhookTimeoutSeconds="$seconds" "$@" ;;
    provider) helm upgrade admission deployment/helm/admission -n "$admission_ns" --reuse-values \
      --set provider.timeoutSeconds="$seconds" "$@" ;;
    verifier) helm upgrade admission deployment/helm/admission -n "$admission_ns" --reuse-values \
      --set requestTimeout="${seconds}s" "$@" ;;
  esac
}
# only_limits <limit> <seconds> [helm args]: what the upgrade would change, which must be time limits and nothing else.
# Only those lines are printed: the admission release holds a private key.
only_limits() {
  local release=admission changes limit=$1 seconds=$2; shift 2
  [ "$limit" != webhook ] || release=gatekeeper
  helm get manifest "$release" -n "$admission_ns" | sed '/^[[:space:]]*$/d' > "$work/installed" || return 1
  upgrade "$limit" "$seconds" "$@" --dry-run=server -o json | jq -er .manifest | sed '/^[[:space:]]*$/d' > "$work/next" || return 1
  [ -s "$work/installed" ] && [ -s "$work/next" ] || return 1
  changes=$(diff "$work/installed" "$work/next" | grep '^[<>]' || true)
  if grep -qvE '^[<>] +(timeoutSeconds: [0-9]+|timeout: [0-9]+|- --request-timeout=[0-9]+s)$' <<<"$changes"; then
    echo "the $limit upgrade would change more than the time limits; compare the installed $release release with this checkout" >&2
    return 1
  fi
  printf '      %s\n' "${changes//$'\n'/$'\n'      }"
}
check() { # <webhook> <provider> <verifier>: the live state
  local now unscoped
  now=$(limits) || die "the limits could not be read back"
  [ "$now" = "$1 $2 $3" ] || die "the live limits are $now, expected $1 $2 $3"
  [ "$(kubectl get validatingwebhookconfiguration gatekeeper-validating-webhook-configuration -o json |
    jq -r '.webhooks[] | select(.name == "validation.gatekeeper.sh") | .failurePolicy')" = Fail ] || die "the webhook no longer fails closed"
  unscoped=$(admission_unscoped) || die "the webhook's scope could not be read"
  [ -z "$unscoped" ] || die "webhooks not scoped to facis.ztd/admission-proof=true: $unscoped"
}

assumed=()    # in a dry run, the earlier step on the admission release, which was not applied
for limit in $order; do
  case "$limit" in
    webhook) from=$w; to=$1 ;;
    provider) from=$p; to=$2 ;;
    verifier) from=$v; to=$3 ;;
  esac
  [ "$from" -ne "$to" ] || { echo "== $limit: already $to s"; continue; }
  echo "== $limit: $from s to $to s"
  if [ "${DRY_RUN:-}" = 1 ]; then
    [ "$limit" != webhook ] || assumed=()
    only_limits "$limit" "$to" ${assumed[@]+"${assumed[@]}"} || die "this upgrade would not go through as planned"
    case "$limit" in provider) assumed=(--set provider.timeoutSeconds="$to") ;; verifier) assumed=(--set requestTimeout="${to}s") ;; esac
    continue
  fi
  only_limits "$limit" "$to" || die "nothing was changed in this step"
  upgrade "$limit" "$to" --wait --timeout 5m >/dev/null
  case "$limit" in webhook) w=$to ;; provider) p=$to ;; verifier) v=$to ;; esac
  check "$w" "$p" "$v"
  echo "      live: webhook $w s, provider $p s, verifier $v s; scope and failurePolicy: Fail unchanged"
done
[ "${DRY_RUN:-}" != 1 ] || echo "dry run: nothing was changed"
