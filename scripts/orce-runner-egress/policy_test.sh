#!/usr/bin/env bash
# The cases of policy.sh's check that its rehearsal on kind does not have: no cluster, kubectl's answers are given.
#
# A stand-in kubectl on PATH answers every read from the files in testdata/ (a cluster with Calico, ORCE's
# pod, a firewall policy for the host endpoints, nothing of the egress policies), after the case has changed
# one of them with jq. The addresses are documentation ranges, so every case runs with REHEARSAL=1 on nodes
# that kind made, except the one that shows REHEARSAL=1 refused elsewhere.
#
#   scripts/orce-runner-egress/policy_test.sh
#
# Needs bash and jq. Exit status: 0 when every case passes, else 1.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "${work:?}"' EXIT
mkdir -p "$work/bin"
cat >"$work/bin/kubectl" <<'SH'
#!/usr/bin/env bash
# The reads policy.sh makes, answered from the files in $FIX.
args=(); while [ $# -gt 0 ]; do case "$1" in --kubeconfig|--context) shift 2 ;; *) args+=("$1"); shift ;; esac; done
set -- "${args[@]}"
case "$*" in
  "config view"*) echo "apiVersion: v1"; exit 0 ;;
  "auth can-i"*) cat "$FIX/cani.txt"; exit 0 ;;
  *"get nodes -o jsonpath"*) jq -r '.items[].spec.providerID // empty' "$FIX/nodes.json"; exit 0 ;;
  *"get crd "*) k="${3%%.*}"; if [ "$(jq '.items | length' "$FIX/$k.json" 2>/dev/null || echo 0)" -gt 0 ]; then echo "customresourcedefinition.apiextensions.k8s.io/$3"; fi; exit 0 ;;
  *"daemonset calico-node -o jsonpath"*) jq -r '.spec.template.spec.serviceAccountName // empty' "$FIX/agent.json"; exit 0 ;;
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
chmod +x "$work/bin/kubectl"

runner=192.0.2.10/32 node=198.51.100.4/32 edge=203.0.113.7/32
# The egress policies as apply leaves them, for the cases that start from an installed part.
tier='.items += [{metadata: {name: "ztd-egress"}, spec: {order: 100, defaultAction: "Pass"}}]'
rules="[{action: \"Deny\", destination: {nets: [\"$runner\"]}}, {action: \"Deny\", protocol: \"TCP\", destination: {nets: [\"$node\"], ports: [30443]}}, {action: \"Pass\"}]"
gnps=".items += [{metadata: {name: \"ztd-egress.runner\"}, spec: {tier: \"ztd-egress\", order: 100, types: [\"Egress\"], egress: $rules,
    selector: \"projectcalico.org/orchestrator == 'k8s' && !(projectcalico.org/namespace == 'xfsc-orce-dev' && app == 'xfsc-orce')\"}},
  {metadata: {name: \"ztd-egress.runner-hosts\"}, spec: {tier: \"ztd-egress\", order: 100, types: [\"Egress\"], egress: $rules,
    selector: \"role == 'hostendpoint'\"}}]"
np=".items += [{metadata: {namespace: \"xfsc-orce-dev\", name: \"xfsc-orce-no-zone-b-edge\"}, spec: {podSelector: {matchLabels: {app: \"xfsc-orce\"}},
  policyTypes: [\"Egress\"], egress: [{to: [{ipBlock: {cidr: \"0.0.0.0/0\", except: [\"$edge\"]}}]}]}}]"

failed=0 total=0
shown() { local l; while IFS= read -r l; do echo "        | $l"; done <<<"$1"; }
# A case: its name, the exit status and a line the output must have, the part and the mode, then changes, each
# FILE=JQ (or FILE:=TEXT for the whole file), and VAR=VALUE for the environment. A line given as !TEXT must not
# start any line of the output, and one given as ~TEXT must not be anywhere in it.
case_() {
  local name="$1" want="$2" line="$3" part="$4" mode="$5" fix="$work/fix" a got file ok bad="" vars=()
  shift 5
  rm -rf -- "${work:?}/fix"; cp -r "$here/testdata" "$fix"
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
  got="$(env -i PATH="$work/bin:$PATH" FIX="$fix" KUBE_CONTEXT=stand-in REHEARSAL=1 RUNNER_CIDR="$runner" \
    HOST_ENDPOINTS=yes RUNNER_NODE_CIDRS="$node" RUNNER_NODE_PORT=30443 ZONE_B_EDGE_CIDR="$edge" "${vars[@]}" \
    bash "$here/policy.sh" "$mode" "$part" 2>&1; echo "exit=$?")"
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

echo "== what stops before anything is read"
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
