#!/usr/bin/env bash
# Rehearse the upgrades (all six, or the releases named) on the server without storing anything: every writing command carries
# --dry-run=server. Stops at the first refusal, conflict or difference other than the removed node.
#   ZTD_CONTEXT=<context> rehearse.sh <packages dir> <stored dir> <output dir> [release ...]
# <stored dir> holds `helm get manifest|hooks <release>` as <release>.manifest.yaml and .hooks.yaml.
# The output names the removed node: keep it outside the repository. Addresses are dropped before they reach disk.
set -euo pipefail
umask 077
[ $# -ge 3 ] || { sed -n 2,7p "$0" >&2; exit 2; }
packages=$1 stored=$2 out=$3
shift 3
[ $# -gt 0 ] || set -- ztd-resource ztd-participant ztd-connector ztd-guard ztd-token-store ztd-edge
here=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$out"
context=${ZTD_CONTEXT:?}
kube=(kubectl --context "$context" -n ztd-m3-b)
no_addresses='del(.status, .spec.clusterIP, .spec.clusterIPs, .items[]?.status, .items[]?.spec.clusterIP, .items[]?.spec.clusterIPs)'
stop() { echo "STOP: $*"; exit 1; }
only_selector="^  [A-Za-z]+/[a-z-]+ /spec/template/spec/nodeSelector/kubernetes.io/hostname: '[a-z0-9-]*-rspf6' -> '<absent>'\$"

for r in "$@"; do
  hooks=()
  [ "$r" = ztd-token-store ] && hooks=(--no-hooks)
  echo "== $r: helm upgrade --dry-run=server ${hooks[*]:-}"
  helm --kube-context "$context" -n ztd-m3-b upgrade "$r" "$packages/$r.tgz" --reset-values \
    -f "$here/values/$r.values.yaml" --server-side=true --history-max 0 ${hooks[@]+"${hooks[@]}"} \
    --wait --timeout 5m --dry-run=server --hide-secret -o json > "$out/$r.helm.json" || stop "$r: helm refused"
  if grep -q rspf6 "$out/$r.helm.json"; then stop "$r: the release would still name the removed node"; fi
  jq -r .manifest "$out/$r.helm.json" > "$out/$r.manifest.yaml"
  jq -r '.hooks[]? | "---\n" + .manifest' "$out/$r.helm.json" > "$out/$r.hooks.yaml"
  python3 "$here/tools/compare.py" "$stored/$r.manifest.yaml" "$stored/$r.hooks.yaml" -- \
    "$out/$r.manifest.yaml" "$out/$r.hooks.yaml" > "$out/$r.diff"
  sed -E "s/'[a-z0-9-]*-rspf6'/'<node>-rspf6'/" "$out/$r.diff"
  if grep -vE "$only_selector|^  objects stored=" "$out/$r.diff"; then stop "$r: a difference other than the removed node"; fi

  echo "   kubectl apply --server-side --field-manager=helm --dry-run=server"
  python3 "$here/tools/helm-objects.py" "$r" ztd-m3-b < "$out/$r.manifest.yaml" > "$out/$r.objects.json"
  "${kube[@]}" apply --server-side --field-manager=helm --dry-run=server -o json \
    -f "$out/$r.objects.json" | jq "$no_addresses" > "$out/$r.admitted.json" || stop "$r: the server refused an object"
  "${kube[@]}" get -o json -f "$out/$r.objects.json" | jq "$no_addresses" > "$out/$r.live.json"
  python3 "$here/tools/admitted-vs-live.py" "$out/$r.admitted.json" "$out/$r.live.json" ||
    stop "$r: an admitted object differs from the live one"
done
echo "RESULT: PASS, $# release(s)"
