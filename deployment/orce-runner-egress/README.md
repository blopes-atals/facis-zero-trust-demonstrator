# Egress to the scenario-hook runner: ORCE only

The runner on zone A admits ORCE by its source address ([Scenario-hook runner](../../docs/scenario-hooks.md#access)),
and every pod of the IONOS cluster leaves through the same address. These two Calico
`GlobalNetworkPolicy` objects refuse the runner's address to every pod of that cluster except ORCE's,
before the address translation. **Proposed: not applied to any cluster.**

| Policy | Order | Selects | Does |
|---|---|---|---|
| `ztd-runner-egress-deny` | 100, before every Kubernetes NetworkPolicy (1000) | every pod except ORCE's | denies the runner's `/32`, on every port |
| `ztd-runner-egress-rest` | 2000, after them | every pod except ORCE's and those of the namespaces with a default deny of their own | allows egress |

The second is there because of the first. Without a tier of its own, a Calico policy shares the default
tier with the Kubernetes NetworkPolicies, and a pod that any egress policy there selects is refused
whatever no rule allowed. The deny alone therefore cuts all egress of every pod that has no egress
policy, the cluster DNS included; an allow for every pod would in turn cancel the default deny of the
plane namespaces. The proof shows both. ORCE's pods are selected by neither policy, so ORCE keeps
exactly the egress it has, its own NetworkPolicies included.

## Use

The runner's address is given at install and never committed. `KUBE_CONTEXT` has no default, and every
command names it, so the write goes to the cluster that was checked.

```bash
export ORCE_NAMESPACE=<namespace> ORCE_LABEL=<key>=<value> KUBE_CONTEXT=<context>
export ISOLATED_NAMESPACES=""                         # what the check names, if it names any
scripts/orce-runner-egress/policy.sh check            # read-only; no line may say FAIL
out="$(mktemp -d)"                                    # outside the repository: the file holds the address
RUNNER_CIDR=<address>/32 scripts/orce-runner-egress/policy.sh render > "$out/policy.yaml"

# calicoctl needs KUBECONFIG set, ignores the context when /etc/calico/calicoctl.cfg exists, and reads CALICO_* variables first.
# Go on only if this succeeds and prints nothing:
test -n "${KUBECONFIG:-}" && test ! -e /etc/calico/calicoctl.cfg && ! env | grep -E '^(CALICO_|K8S_)'
export DATASTORE_TYPE=kubernetes
calicoctl --context="$KUBE_CONTEXT" get nodes                                # the cluster that was checked
calicoctl --context="$KUBE_CONTEXT" apply -f "$out/policy.yaml"              # after review; the allow goes first
RUNNER_CIDR=<address>/32 scripts/orce-runner-egress/policy.sh check          # now also compares what is installed
```

`projectcalico.org/v3` is written with `calicoctl` at the cluster's Calico version, unless the cluster
serves that API to `kubectl`. Roll back in the reverse order, the deny first:

```bash
calicoctl --context="$KUBE_CONTEXT" delete globalnetworkpolicy ztd-runner-egress-deny
calicoctl --context="$KUBE_CONTEXT" delete globalnetworkpolicy ztd-runner-egress-rest
```

`scripts/verify-orce-runner-egress/verify.sh` rehearses the policies on a throwaway kind cluster.

## Limits

- Host-network pods and the node itself are not refused: no workload policy selects them. `check` lists
  the pods.
- Only the one address is refused. The runner's Service also has a NodePort on zone A's nodes, and its
  source range admits every pod of the IONOS cluster: if those nodes are reachable from there, that path
  stays open. If the load balancer changes address, render and apply again.
- A connection opened before the policies stays open. A client that keeps connections to the runner is
  refused only on its next one.
- A pod with ORCE's label in ORCE's namespace counts as ORCE: the policy is as strong as the rights to
  create pods there and to change their labels. A pod that can make ORCE itself call the runner is not
  refused either.
- The allow cancels the egress default deny of any namespace it selects. Run `check` again whenever a
  namespace gets an egress policy, and name it in `ISOLATED_NAMESPACES` unless it carries the
  `ztd.facis.io/plane` label. Removing that label, or the backends' `ztd.facis.io/role`, from a
  namespace has the same effect.
- `check` refuses a namespace where an egress policy selects only some of the pods, named or not: one of
  its halves would change. It needs a default deny for the whole namespace first.
