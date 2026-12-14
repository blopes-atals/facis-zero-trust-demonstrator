# Egress around ORCE: the runner for ORCE only, zone B's entry closed to ORCE

Two independent parts, each with its own commands, for the cluster ORCE runs on. **Both are proposed and
rehearsed on kind, and applied to no cluster.**

| Part | File | Written with |
|---|---|---|
| [The runner's address, for ORCE only](#the-runner-for-orce-only) | `policy.yaml`, two Calico `GlobalNetworkPolicy` objects | `calicoctl` |
| [Zone B's public entry, closed to ORCE](#zone-bs-entry-closed-to-orce) | `zone-b-edge.yaml`, one Kubernetes NetworkPolicy | `kubectl` |

They can be applied and removed in either order, or one without the other, **as long as both are
rendered with the same `ORCE_NAMESPACE` and `ORCE_LABEL`** ([Together](#together)).

## The runner, for ORCE only

The runner on zone A admits ORCE by its source address ([Scenario-hook runner](../../docs/scenario-hooks.md#access)),
and every pod of the IONOS cluster leaves through the same address. These two Calico
`GlobalNetworkPolicy` objects refuse the runner's address to every pod of that cluster except ORCE's,
before the address translation.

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

### Use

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

### Limits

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

## Zone B's entry, closed to ORCE

ORCE reaches zone B through the runner's steps only, never by calling zone B's public entry. The
NetworkPolicy `xfsc-orce-no-zone-b-edge` selects ORCE's pods and allows every destination except that
one address: the runner, the rest of the Internet, the cluster DNS, the Kubernetes API and the Services
of the cluster, the feed bridge among them, stay open. It selects no other pod.

The IONOS cluster has two ORCEs: the one in `xfsc-orce-dev` (`app=xfsc-orce`), which the block is proposed
for, and the one of `deployment/helm/orce` in `ztd-orce` (`app.kubernetes.io/name=orce`), which would need
its own.

### Use

The address is given at install and never committed, as the runner's.

```bash
export ORCE_NAMESPACE=<namespace> ORCE_LABEL=<key>=<value> KUBE_CONTEXT=<context>
scripts/orce-runner-egress/policy.sh check-edge            # read-only, without the address; no line may say FAIL
out="$(mktemp -d)"                                         # outside the repository: the file holds the address
ZONE_B_EDGE_CIDR=<address>/32 scripts/orce-runner-egress/policy.sh render-edge > "$out/zone-b-edge.yaml"
kubectl --context "$KUBE_CONTEXT" apply --dry-run=server -f "$out/zone-b-edge.yaml"
kubectl --context "$KUBE_CONTEXT" apply -f "$out/zone-b-edge.yaml"     # after review
ZONE_B_EDGE_CIDR=<address>/32 scripts/orce-runner-egress/policy.sh check-edge    # fails unless this very policy is installed
```

Roll back:

```bash
kubectl --context "$KUBE_CONTEXT" -n "$ORCE_NAMESPACE" delete networkpolicy xfsc-orce-no-zone-b-edge
```

### Limits

- NetworkPolicies add up, and none can refuse what another allows: any other egress policy that selects
  ORCE's pods and allows the address reopens it. The reverse holds too: this policy allows so much that it
  cancels a default deny, or any narrower egress, that ORCE's pods had. `check-edge` refuses on any other
  egress policy that selects them, or could select their next version; resolve that one first. Run the
  check again whenever an egress policy is added.
- It closes the address for everything in ORCE. If something there must still call zone B's entry (the TRAIN
  publisher's `TSPA_URL`, for one), that stops working: confirm it before applying.
- A Calico `NetworkSet` that names the address and carries the label `projectcalico.org/orchestrator=k8s`, in
  any namespace, reopens it: Calico takes it for a pod. Whoever may write that object can do so, and
  `check-edge` does not read it.
- The other ORCE of the cluster still reaches the address, as every other pod does.
- A connection opened before the policy stays open. Restart ORCE after applying it, so that none is left.
- Only the one address is closed. Zone B's other addresses, a new address of the entry, and a pod or
  proxy that forwards to it for ORCE are not.
- Outside the cluster, only IPv4 destinations stay allowed. On a cluster with IPv6 egress, ORCE loses it.
- A pod of ORCE on the host network is not refused (`check-edge` fails on one).
- Rehearsed without Istio ambient and without WireGuard, which the IONOS cluster runs: the checks there
  decide.

## Together

Calico reads the three in one order: the runner's deny (100), the Kubernetes NetworkPolicies (1000), the
allow for the rest (2000). A connection that a NetworkPolicy does not allow is not refused there: it goes
on to the next policy that selects the pod, and is dropped only when none allows it. So, on a pod that
all three select:

- the deny comes first: the NetworkPolicy's wide allow does not reopen the runner;
- the allow comes last and **does** reopen zone B's entry.

The runner's policies leave ORCE's pods out, so with the same ORCE in both renders no pod is selected by
all three. With a different one the block is void, and `check` and `check-edge` each refuse it. If the
ORCE that calls the runner is ever another than the one closed to zone B, the allow has to leave both
out first: that form is not written here.

`scripts/verify-orce-runner-egress/verify.sh` rehearses all of this on a throwaway kind cluster.
