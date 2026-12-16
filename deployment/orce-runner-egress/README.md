# Egress around ORCE: the runner for ORCE only, zone B's entry closed to ORCE

Two independent parts for the cluster ORCE runs on. **Both are proposed and rehearsed on kind, and applied
to no cluster.**

| Part | File | What it is |
|---|---|---|
| `runner`: the scenario-hook runner, [for ORCE only](#the-runner-for-orce-only) | `policy.yaml` | a Calico tier of its own, with one policy for the pods and one for the nodes |
| `edge`: zone B's public entry, [closed to ORCE](#zone-bs-entry-closed-to-orce) | `zone-b-edge.yaml` | one Kubernetes NetworkPolicy |

Either can be there without the other, in any order. Both are for one ORCE, the one that calls the runner: the
Deployment `xfsc-orce` in `xfsc-orce-dev` (`app=xfsc-orce`). `policy.sh` holds that namespace and label and refuses
others. `REHEARSAL=1` lifts that, and what must be covered (below), only on the kind cluster of the rehearsal, which
the script recognises by its nodes; on any other cluster the script stops.

The cluster has a second ORCE, the one of `deployment/helm/orce` in `ztd-orce`. Nothing is written in its
namespace and it keeps all its egress, zone B's entry included, but for one destination: like every other
pod, it is refused the runner once that part is applied.

## Commands

`scripts/orce-runner-egress/policy.sh <command> <part>`; its header lists the values, all from the
environment. The addresses are given at install and never committed.

| Command | Does |
|---|---|
| `render` | prints the part |
| `check` | reads the cluster and says whether the part can be applied; also fails on a part left half installed |
| `apply` | `check`, the writes, then `check-installed`, with one copy of the kubeconfig and one set of values. When the cluster refuses a write, a read before one fails, or INT, TERM or HUP comes until it ends, it removes the policies the run created, and nothing else; a write whose outcome is not known stops it with [everything left](#when-apply-stops-half-way). Completes a part left half installed; refuses one installed with other values |
| `check-installed` | `check`, and the whole part must be there exactly as rendered |
| `withdraw` | removes the part from any state, by name, whoever created it, and reads that nothing of it is left |

```bash
export KUBE_CONTEXT=<context>
export RUNNER_CIDR=<address>/32 HOST_ENDPOINTS=yes                         # runner; yes: the nodes too
export RUNNER_NODE_CIDRS="<zone A node>/32 ..." RUNNER_NODE_PORT=<port>    # runner: every node of zone A, and the NodePort
export ZONE_B_EDGE_CIDR=<address>/32                                       # edge
export CALICOCTL=<path>                                                    # runner: calicoctl at the cluster's Calico version
scripts/orce-runner-egress/policy.sh check runner                          # must exit 0, with no line that says FAIL
scripts/orce-runner-egress/policy.sh apply runner                          # after review
```

For the runner part `check`, `apply` and `check-installed` fail while a way to the runner is left open: with
`HOST_ENDPOINTS=no`, without the addresses of zone A's nodes and the NodePort, or with a node of the cluster that is no
host endpoint; `apply` then writes nothing. Only in the rehearsal are the first two a note. The checks do not read zone
A, so they cannot say that every node of it was listed: they print how many were given, and **the operator confirms that
the list is complete**.

`policy.sh` needs **Bash 4.4 or later** and stops at once on an older one. macOS comes with Bash 3.2, which cannot run
it: `brew install bash`, and have that one first on `PATH`. Tried in the official `bash` images: 3.2 cannot parse it, 4.0
to 4.2 render something else without an error, 4.0 to 4.3 fail when no node of zone A is given, and 4.4 and 5.0 render the
same as 5.2. It uses no GNU option; it was not run on a Mac. `sa-role.sh` runs on Bash 3.2 as well.

The checks refuse what they do not know: another tier, another policy that Calico enforces on egress.
One provider policy is known, `cluster-node-firewall`, and not by its name alone: it must be in the default
tier, select exactly `role == 'hostendpoint'` and have only `Allow` rules for egress, and no pod or built-in
workload in the cluster may carry that label. Its order and ingress rules may be anything; any other field is
refused. This is the form the provider's policy had when it was read on 14 December 2026, and the rehearsal
uses that form. The check prints what it accepted. A
documentation or private address is refused; that a public one is the right one, only the operator knows.

Take `calicoctl` from the project's release for the cluster's version and compare its checksum before use
(for v3.30.7 in `scripts/tools/pins.env`: `CALICOCTL_SHA256` for Linux on amd64, `CALICOCTL_DARWIN_ARM64_SHA256` and
`CALICOCTL_DARWIN_AMD64_SHA256` for a Mac): it gets the administrator's credentials.

`apply` creates with `kubectl`, whose answer gives the object's UID; `calicoctl` gives none. So it writes the tier and its
policies as Calico stores them (`crd.projectcalico.org/v1`, with the label `projectcalico.org/tier` that `calicoctl` gives a
policy), while `render` prints `projectcalico.org/v3`. On v3.30.7 what `calicoctl` stores from that rendering has the
same specification, but for empty rule sides it adds, and keeps the annotations in one of its own. That form belongs to a Calico
version: **`check` and `apply` of the runner part fail on any minor version but v3.30.** `check-installed` and `withdraw` do not ask for it. `apply` still asks for
`calicoctl` at the cluster's version, as `withdraw` deletes with it.

`policy.sh` and `sa-role.sh` run `kubectl` with `KUBERC=off`, so your `kubectl` preferences (`~/.kube/kuberc`, or the file `KUBERC` names)
do not apply: a default there could turn a creation into a dry run, or make a deletion ask first. A policy there on which credential
plugins may run does not apply either: the plugin that the kubeconfig names for the context runs.

`scripts/verify-orce-runner-egress/verify.sh` rehearses all of this on a throwaway kind cluster, on Linux.

### When apply stops half way

`apply` keeps the UID that the answer to each creation gave. How it stops depends on the write it was at:

- **What every write did is known:** the cluster refused the last one, the read that comes before each write failed, a write failed
  after its answer had given the UID, or a signal (INT, TERM or HUP, its last check included) came when every write had given its
  UID. The policies this run created are removed, the last first. Each is deleted only if it has the UID of its creation, its
  specification was not changed since (its generation is still 1), and it is still as it was read (its UID and resourceVersion are
  preconditions of the deletion).
- **Its outcome is not known:** the answer was lost, a signal came before it, or the error is no proof. Then **nothing is
  deleted**, as the write may have been stored or still arrive, and a policy needs its tier. A `FAIL` line names the object, whether
  it is there now and with this run's id, and what is there of the others the run created. Run `check` for the part again some minutes
  later, before a `withdraw`: a policy that arrives after one is without its tier. When you know whose the objects are, `apply` completes the part and `withdraw` removes it.
- Only four answers prove that nothing was stored: `Forbidden`, `Invalid`, `BadRequest` and `Unauthorized`, to a request
  sent once. Anything else counts as not known: `AlreadyExists`, as `kubectl` repeats a request by itself after some answers
  and may then meet its own object, a timeout, an internal error, a connection that breaks or was never made, a
  webhook that gives no reason.
- **`apply` never deletes the tier.** The cluster does not tie a policy to its tier: it deletes a tier that still has policies, and
  takes a policy whose tier is not there, so no order of reads would make that deletion safe. Once the policies are removed it
  reads the tier, and says what it found:
  - the one this run created, its specification unchanged and no policy in it: it changes nothing. `apply` again completes the part from
    it, `withdraw` removes it;
  - with policies in it, which are not of this run, staged ones included: a `FAIL` line names them. They need the tier, so leave it; find
    out whose they are first;
  - gone, changed, replaced by another, or not readable: a `FAIL` line says which. Reconcile it by hand, as a policy below.
- An object in the place of the one this run created, one that was changed, cannot be read or cannot be removed stops it:
  nothing more is deleted, and a `FAIL` line names the object, and the others this run created with their UIDs and what a read finds
  there at that moment.
  Look at who created what is there, and decide by hand. Do not start with `withdraw`, which removes by name, whoever
  created the object.
- It ignores further INT, TERM and HUP while it undoes, says so, and gives up on a cluster that does not answer, so it
  ends by itself: in seconds, or minutes at worst.
- When nobody reads its output any more (`| head`, a `tee` that is gone) it does not stop half way: the part is finished and checked, or
  undone, and the rest of the output goes to stderr. With neither, only the exit status and the cluster tell.

What it cannot guarantee:

- **A change to labels or annotations alone does not raise the generation:** one made before the object is read back is
  deleted with it. A change of the object between the read and its deletion does stop it.
- **The id of the run is only a hint.** Each run puts a random one in an annotation of what it creates, `ztd.facis.io/apply-run`. Who
  can read the object can copy it, so it decides nothing: an object that carries it and has another UID is not deleted.
- **A refusal is taken from what `kubectl` says.** Something in front of the API server that answered 403 to a request it had
  passed on would be taken for one.
- **`withdraw` does delete the tier,** after it read that no other policy is in it: one that enters between that read and the
  deletion is left without its tier. Run it when nobody else is writing Calico policies.
- **A signal to the script alone waits for the request that is running,** and before the undoing starts a request has no
  timeout: on a cluster that does not answer, a TERM or HUP may seem to do nothing. Ctrl-C in a terminal, or a signal to
  the whole process group, ends the request too. This holds for the other commands as well.
- **SIGKILL, a lost machine or any other signal undoes nothing.** `check` then shows a part left half installed; the ids
  tell which objects are of one run. After SIGKILL the run's copy of the kubeconfig stays in the temporary directory.

## The runner, for ORCE only

The runner on zone A admits ORCE by its source address ([Scenario-hook runner](../../docs/scenario-hooks.md#access)),
and every pod of the IONOS cluster leaves through the same address. This part refuses the runner inside
that cluster, before the address translation.

The tier `ztd-egress` (order 100) is read before every other one. Its policies deny the runner and **pass**
everything else on to the next tier; they allow nothing. So the Kubernetes NetworkPolicies, and their
default denies, decide all other egress as they do without it, those added later included. ORCE's pods are
selected by nothing here. Each of the three objects alone either changes nothing or refuses the runner, so
no partial state opens or cuts anything else.

| Way to the runner | Refused by |
|---|---|
| its public address, from a pod | `ztd-egress.runner` |
| its NodePort on zone A's nodes, from a pod | the same, on the nodes that `RUNNER_NODE_CIDRS` lists, at `RUNNER_NODE_PORT`; the checks fail without them |
| both, from a node or a host-network pod | `ztd-egress.runner-hosts`, with `HOST_ENDPOINTS=yes`, without which the checks fail; it needs every node registered as a host endpoint with `role=hostendpoint`, on the interface the node leaves through. `check` reads the first and prints the interfaces. It also refuses a failsafe outbound port beyond Calico's own, and any Felix setting by which a host endpoint would govern nothing (`interfaceExclude`, `interfacePrefix`, `bpfEnabled`, `chainInsertMode` or `felixHostname` other than Calico's default, a `NODENAME` other than the pod's own node, a datastore other than Kubernetes (named, as Felix otherwise takes etcd), an etcd or another way to an API server, or a mounted `felix.cfg` or kubeconfig), read from the FelixConfigurations and from the `calico-node` container of calico-node's template and running pods, with the `kube-system` ConfigMaps its `envFrom` names (so the caller needs list on ConfigMaps in `kube-system`); for those settings a value from a Secret or `valueFrom` is refused as not known (but `NODENAME` from the pod's own `spec.nodeName`, as Calico ships it). Where calico-node is told the API server is (`KUBERNETES_SERVICE_HOST`, `KUBERNETES_SERVICE_PORT`), a note names the variables, not their values, and it is not judged. What a read of these objects cannot judge stays with whoever may change calico-node: its command and image, a second agent, the Typha it is pointed at, and a ConfigMap changed after a pod started. It reads the labels as Calico v3.30 does, those `calicoctl` keeps in its annotation over the object's. An annotation outside the one narrow form it judges (Calico skips an endpoint whose annotation it cannot decode), one naming another endpoint, labels in it on another Calico, and a host endpoint spec outside a narrow form Felix accepts (Felix treats one it rejects as missing) are refused |
| a connection opened before | nothing: it is still answered, an isolation failure until the runner restarts. Restart the runner after applying, and each client has to connect again |

The cluster must let its administrator create a `Tier` and leave it alone: a provider that reconciles
Calico's objects could remove it. Without the tier Calico reads its policies after all others: the runner is
open again to the nodes, and to every pod that another policy allows it. Nothing watches for that: run `check-installed runner` before each demonstration and after any upgrade
of the cluster.

### Limits

- A pod with ORCE's label in ORCE's namespace is ORCE to this policy, and so is whoever can run a command in
  ORCE's pod. `check` lists who can do either, or take the right to. A pod that can make ORCE itself call
  the runner is not refused either.
- An ORCE whose service account may create workloads can make a pod that passes for ORCE, or for the other
  one. `check` lists the accounts that can, and says when one is ORCE's own; only a narrower role closes it.
- Only IPv4 is refused. A runner that also had an IPv6 address would stay reachable there.
- Only the addresses given are refused: a node of zone A left out of the list stays open on the NodePort, and no check
  can tell. If the balancer or a node of zone A changes address, withdraw and
  apply again.
- The refusal says nothing about the steps behind the runner. That ORCE's two resets reach the services, and
  that the services accept the runner's identity alone, is proved on zone A.

## Zone B's entry, closed to ORCE

The scenarios do not need zone B's public entry from ORCE: resets go by the runner, and both its resets act on zone
A's services. The Journey flow's Participant panel (`flows/demonstrator/participant-runtime.js`) has two versions. The earlier one
calls the entry: it reads `/state` there and sends `/demo` and `/reset`, and an ORCE that runs it loses all three with
this part. The version that removes those direct calls, and goes with the runner, answers the panel's commands with
`INVALID_COMMAND` and sends no request. One request to a Participant is in both: the Journey's
`http-sample` adapter sends `POST /demo` to the one origin written in `flows/demonstrator/journey-adapter-config.js`. The
earlier flow has it on; the one that goes with the runner sets `fixture`, so it is off there unless somebody changes it.
`JOURNEY_ADAPTER_MODE` on the Journey tab of the ORCE that runs says which. That origin is not the
address the earlier panel calls; this part refuses it only if it resolves to the address given.

This part closes the entry to ORCE's pods. The NetworkPolicy `xfsc-orce-no-zone-b-edge` selects ORCE's pods and
allows every IPv4 destination except that one address: the runner, the rest of the Internet, the cluster DNS, the
Kubernetes API and the Services of the cluster, the feed bridge among them, stay open. It selects no other pod.

### Limits

- NetworkPolicies add up, and none can refuse what another allows: any other egress policy that selects
  ORCE's pods and allows the address reopens it. The reverse holds too: this policy allows so much that it
  cancels a default deny, or any narrower egress, that ORCE's pods had. `check` refuses on any other egress
  policy that selects them, or could select their next version; resolve that one first. Run
  `check-installed` again whenever an egress policy is added.
- It closes the address for everything in ORCE. The Participant panel of the earlier Journey flow stops working: its
  state, demo and reset all go to that address. So does anything else there that calls it, such as a flow whose
  destination is a setting (the connector adapter's `CONNECTOR_*` URLs). See which flows and settings ORCE
  runs with before applying.
- TRAIN: reads of the trust list at `tspa.facis.cloud` go to `tspa-public`, another address, and stay reachable
  from ORCE's pod. Publishing is another matter: it uses the TSPA's write API, which `tspa-public` does not
  serve. ORCE's container had no `TSPA_URL` on 14 December 2026, so it publishes nothing through zone B's entry; a
  `TSPA_URL` set to that entry would be refused.
- It closes the address to ORCE's pods, not to whoever controls ORCE: with an account that may
  create workloads elsewhere, or a Service and an Ingress, it can still reach it.
- The other ORCE of the cluster still reaches the address, as every other pod and the ingress do, and this
  policy does not stop them from resetting zone B's Participant. The entry forwards every path to it, and in
  the rehearsal (`scripts/verify-zone-b-reset`) a `POST /reset` through the entry does reset it under the
  hand-written policy that zone B's records show; with the chart's policies alone it is refused. The Protected
  Resource there refuses everybody in the rehearsal, and the entry does not lead to it. What is in force on zone
  B, `reset_callers.sh` reads.
- A pod of ORCE that were given the label `role=hostendpoint` would get the provider's `Allow`, and with it the
  address. `check` finds the label on pods and on built-in workloads, when it is run.
- A connection opened before the policy is still answered after it: an isolation failure until ORCE
  restarts. Restart ORCE after applying it, so that none is left.
- Only the one address is closed. Zone B's other addresses, a new address of the entry, and a pod or
  proxy that forwards to it for ORCE are not.
- Only IPv4 stays allowed. On a cluster with IPv6, ORCE loses it.

## ORCE's service account, reading only

`orce-sa-role.yaml` is proposed, not applied. It replaces the ClusterRoleBinding `xfsc-orce-dev-deployer-binding` with a Role and a
RoleBinding in `xfsc-orce-dev`. Today that binding lets `xfsc-orce-sa` create namespaces, and Deployments with any label, in every
namespace. A pod created that way passes for ORCE in both parts above, or sits outside the `edge` part. ORCE's flows do not call the
Kubernetes API, so no flow needs these rights. The Role keeps only `get` and `list` on ConfigMaps, Services, Deployments and
Ingresses of its own namespace, the view the old ClusterRole gave there, for whoever uses the `kubectl` in ORCE's image; if nobody
does, the Role can go too. It keeps no `create`, because a Deployment there with ORCE's label would pass for ORCE. It keeps no
`patch` on ConfigMaps either: `xfsc-orce-settings` is ORCE's `settings.js`.

```bash
export KUBE_CONTEXT=<context>
scripts/orce-runner-egress/sa-role.sh plan                          # reads only
scripts/orce-runner-egress/sa-role.sh apply <new private dir>       # dry run: checks and steps, writes nothing
scripts/orce-runner-egress/sa-role.sh apply <new private dir> --write
scripts/orce-runner-egress/sa-role.sh rollback <that dir> --write   # the binding back from the saved copy
```

- **`apply --write`:**
  1. saves the binding and its ClusterRole;
  2. creates the Role and the RoleBinding;
  3. reads the binding again and deletes it only if it is still the one saved (the ClusterRole stays, unbound);
  4. reads the account's rights back with `kubectl auth can-i --as`.
- **On a failed step,** it puts the binding back and removes what it created.
- **It refuses, before writing,** any state it does not know, a ClusterRole whose rules are not those read on the cluster included.
- **`rollback`** reads each file of the copy once, accepts only one object of the expected form (the binding to the account alone,
  the ClusterRole with the rules read), and creates what it checked, never the file itself: the ClusterRole without labels, which
  could add its rules to an aggregated role. A write it is refused stops it with a FAIL line; it can be run again from what it left.
- **`scripts/verify-orce-runner-egress/sa-role.sh` rehearses all of it on kind,** writes refused half way, a run stopped half way
  and forged copies included.

## What the rehearsal does not show

Istio ambient, whether the provider's reconciliation leaves the tier in place, zone A's load balancer,
routes and mesh, and zone B's real entry. The checks on the IONOS cluster decide those.
