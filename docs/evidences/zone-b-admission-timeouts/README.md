# Zone B: longer admission time limits (plan)

**Status: prepared, not applied.** Nothing in this page has been done in a zone. It runs after the
demonstration, on its own, and only with the approval of the zone's owner and of the project lead. The
values 6, 8 and 10 s are candidates: the final ones come from the measurements in step 2 and step 4.

Requirements served: ZT-02 and ZT-72 (signed-image admission).

## What changes

| Limit, from the outside in | Where | Now | Candidate |
|---|---|---|---|
| API server waits for Gatekeeper's webhook | release `gatekeeper`, `validatingWebhookTimeoutSeconds` | 3 s | 10 s |
| Gatekeeper waits for the provider | release `admission`, `provider.timeoutSeconds` (object `ztd-image-verifier`) | 2 s | 8 s |
| The provider waits for a verification | release `admission`, `requestTimeout` (`--request-timeout`) | 1 s | 6 s |

The reason: a first verification needs about 16 registry requests, one after the other, and nearly never
finishes within 1 s, so the first request for an image is refused with `ADM-PROVIDER-DOWN`.

What stays the same:

- The webhook's scope (`facis.ztd/admission-proof=true`) and `failurePolicy: Fail`. The script checks both
  after every step.
- A time-out is neither a refusal for a missing signature nor an approval. It answers `ADM-PROVIDER-DOWN`,
  which refuses the object that time and is never cached. Only a verification that finished is cached: 5 minutes
  if the image is good, 30 s if not.

The limits are cluster-wide. They hold for **every namespace the webhook selects**: `ztd-m3-b`,
`ztd-adm-001` and `ztd-adm-002` today, and any namespace labelled later.

## The order, and why there is a script

Each limit must stay below the one around it at every moment. Raising goes webhook, Provider, verifier;
lowering goes the other way. One `helm upgrade` of `admission` cannot do this, because Helm would change the
Deployment before the Provider object. `scripts/admission/timeouts.sh` therefore does one upgrade per limit.
Before each one it compares a server-side dry run with the installed release and stops if anything but a time
limit would change.

Only the verifier's step restarts pods, the provider's two. **Their caches start empty.** The other two steps
restart nothing.

The comparison is with the release, not with the live objects. An edit made past Helm, such as a trusted key
removed by hand, is not seen and may be reverted. Step 3 looks for one first, in both releases. It shows a value
that was changed or removed by hand, but not a field that was added to a live object.

## Read from the zones

Reads only (`get`, `logs`, and the API server's own counters), 17 December 2026.

### Zone B

Real admission requests that reached Gatekeeper's webhook, from both API server instances, 16 December
10:10 to 17 December 03:22 UTC:

| Instance up since | Requests | Refused | Refused after 1 to 2.5 s | Slowest accepted |
|---|---|---|---|---|
| 10:10:02 | 93 | 16 | 15 | at most 0.5 s |
| 10:10:26 | 55 | 19 | 17 | at most 0.5 s |
| Total | **148** | **35** | **32** | at most 0.5 s |

- 32 of the 35 refusals took as long as the 1 s limit gives. The counter holds no reason, so that they are
  verification time-outs is inferred. All 25 refused updates are among them.
- The API server recorded no failed call and no time-out of the webhook itself.
- The counters may include server dry-runs.

The audit, 00:00 to 03:37 UTC: 92 of about 218 audits had time-outs, 1,423 in all. 62 audits were cold (16 or
more time-outs) and lasted about 23 s from the first time-out to the last.

### Zone A

| Read | Zone A | Zone B |
|---|---|---|
| Verifier, Provider, webhook | 1 s, 2 s, 3 s | the same |
| `failurePolicy` | `Fail` | the same |
| Webhook selector | `facis.ztd/admission-proof` is `true`; not `admission.gatekeeper.sh/ignore`; not `gatekeeper-system` | the same |
| Labelled namespaces | `ztd-adm-001`, `ztd-adm-002`, both without pods | those two, and `ztd-m3-b` with 11 pods |

**The risk in zone A.** Today no workload is affected, because the labelled namespaces are empty. The same
fault starts on the day `ztd-data` is labelled (12 pods, 9 Deployments and 1 DaemonSet): its first admissions meet
cold caches, a 1 s limit and `failurePolicy: Fail`. A rollout, a restart or a pod that has to be recreated can
then be refused until it is repeated, and a Helm release can end as `failed`. Decide zone A's limits before
labelling `ztd-data`. This plan does not change zone A.

## What reads could not measure

| Asked for | Why not | What is known |
|---|---|---|
| Cache misses per replica | The counter is only on each pod's metrics port (9090), which needs a port-forward | Nothing per replica |
| Cold latency from the zone to the registry | It needs a pod in the zone; the provider's histogram stops at the 1 s limit | More than 1 s, nearly always. From a host outside the zone: 2.0 to 4.5 s, and one of 17.5 s |

The commands are in step 2. **They act on the zone and need approval**, as does everything after them.

## Steps

```bash
export KUBECONFIG=<zone B kubeconfig> BIN=<folder with the pinned Gatekeeper chart archive>
out=<private folder>    # the outputs are not masked
```

### 1. Before (reads only)

```bash
scripts/admission/timeouts.sh show    # expected: 3 2 1
kubectl -n gatekeeper-system get pods
kubectl get constraints
helm history gatekeeper -n gatekeeper-system; helm history admission -n gatekeeper-system
```

Go on only with both provider pods ready, no rollout under way and no other work in the zone.

### 2. Measure with the present limits (needs approval: port-forward, one temporary pod)

Misses per replica, read twice, 10 minutes apart. The difference is that replica's misses:

```bash
for p in $(kubectl -n gatekeeper-system get pods -l app.kubernetes.io/name=ztd-admission-provider -o name); do
  kubectl -n gatekeeper-system port-forward "$p" 19090:9090 >/dev/null & f=$!; sleep 3
  if kill -0 "$f"; then curl -sf http://127.0.0.1:19090/metrics > "$out/metrics-$(date -u +%H%M%S)-${p##*/}"; fi; kill "$f"; wait "$f" 2>/dev/null
done
grep -E '^[a-z_]*(cache_(hits|misses)_total |system_errors_total |verdicts_total|_seconds_(sum|count))' "$out"/metrics-*
```

The path to the registry: 16 requests in a row, as many as one verification makes, from a pod in a namespace
the webhook does not select:

```bash
kubectl -n default run ztd-registry-latency --rm -i --restart=Never --image=<curl image by digest> --command -- \
  sh -c 'for i in $(seq 16); do curl -s -o /dev/null -w "%{time_connect} %{time_total}\n" https://ghcr.io/v2/; done'
```

This gives the cost of a request, not of a verification. The verification itself is measured in step 4. If the
command is interrupted, remove the pod: `kubectl -n default delete pod ztd-registry-latency`.

**A time-out is not remembered** can only be shown now, while the 1 s limit still causes one on a provider that
stays up. A stored refusal would last 30 s, so the repeat must come **within 30 s of the time-out**: keep one port-forward
open to each replica, on two local ports, instead of the loop above. With the signed pod manifest and
`--dry-run=server`, and both replicas' metrics before and after each request:

1. Send it until the answer is `verification did not finish within 1s`. The replica whose
   `ztd_admission_verdicts_total{code="ADM-PROVIDER-DOWN"}` rose is the one that timed out.
2. Wait 10 s, then send it again until that same replica answers (its `cache_hits_total` rises by one). The answer must be
   admitted. A stored time-out would be refused. If that took more than 30 s from the time-out, the sample proves
   nothing: wait 5 minutes for the caches to expire and start again.

In the code, `ADM-PROVIDER-DOWN` is never put in the cache, and the test
`TestSlowVerificationCompletesDetached` covers a request that times out.

### 3. Raise (needs approval: changes the zone)

```bash
for r in gatekeeper admission; do    # must print nothing
  helm get manifest "$r" -n gatekeeper-system | kubectl diff -n gatekeeper-system -f -
done
DRY_RUN=1 scripts/admission/timeouts.sh 10 8 6    # must list only time limits
scripts/admission/timeouts.sh 10 8 6
```

The loop and the `DRY_RUN=1` command send server-side dry runs, which store nothing.

### 4. Validate (needs approval: server dry-runs, port-forward, one interruption of the provider)

Use the two pod manifests of the zone B admission proof, sent with `--dry-run=server`, so that no pod is
created. Read both replicas' metrics, as in step 2, before and after each request.

| # | Check | How | Passes when |
|---|---|---|---|
| 1 | Cold admission on **each** replica | Send the signed pod. Repeat more than 5 minutes later, when the cache has expired, until each replica has answered cold | Every one admitted at the first try. `cache_misses_total` rises by one on one replica; its `_seconds_sum` rises by the latency |
| 2 | Exact refusal | Send the unsigned pod | The answer is only `[ztd-verified-images] ADM-UNSIGNED: no valid signature by a trusted key for …/fixtures/unsigned@sha256:…` |
| 3 | Provider failure | Scale the provider to 0, wait until its pods are gone (`kubectl wait --for=delete`), send both pods, scale back to 2 and wait for the rollout | Both refused with `ADM-PROVIDER-DOWN`, within 10 s, and not with `ADM-UNSIGNED` |
| 4 | Recovery | After check 3, send both pods again | Signed admitted, unsigned refused with `ADM-UNSIGNED` |
| 5 | Latency | At least 10 cold samples per replica from check 1 | The slowest is below the verifier's limit with a margin |
| 6 | Many cold images at once | Right after check 3 and **before check 4**, while both caches are empty, run the command below the table. Read both replicas' metrics just before and just after | Every object accepted, with `cache_misses_total` at 0 on both replicas before and above 0 after. The slowest answer is the one that counts for the final values |
| 7 | Audit | Read the next 30 minutes of audits | No `ADM-PROVIDER-DOWN`, and the length of a cold audit is known |

```bash
kubectl -n ztd-m3-b get pods,deploy,ds -o name | xargs -P 30 -I{} sh -c 'a=$(date +%s)
  r=$(kubectl -n ztd-m3-b annotate "{}" ztd-check=1 --overwrite --dry-run=server -o name 2>&1); echo "$(( $(date +%s) - a )) s $r"' | sort -n
```

- Check 6 sends about 20 updates at once to the zone's own namespace. For those seconds a real admission there can be
  delayed or refused. Old ReplicaSets are left out: their images are no longer in use and may not verify.
- If a miss was already counted before check 6, an audit (every 60 s) came first and the run was not cold: repeat from
  check 3. An object refused with `did not finish within 6s` shows only that 6 s is too short, not how long
  the verification needs.
- A sample counts only if no audit ran meanwhile, that is, if the two replicas' `_seconds_count` rose by one in all.
- The buckets of the histogram end at 2 s. Above that only `_seconds_sum` tells the time. It is printed with six
  significant digits, so take the samples soon after the provider restarted.
- Check 3 refuses every create and update in the three namespaces while it lasts. Keep it under two minutes. If
  anything stops, the first command is `kubectl -n gatekeeper-system scale deploy ztd-admission-provider --replicas=2`.
- In the minute after the scale-back, one `connection refused` is possible while the Service is updated.

**Final values.** Verifier: above the slowest cold sample, also in check 6, with a margin. Provider: 2 s more. Webhook: 2 s more
again, 30 s at most. If the verifier would need more than about 10 s, do not raise further: shorten the
verification instead (requests in parallel, or a cache renewed before it expires).

### 5. Go back

```bash
scripts/admission/timeouts.sh 3 2 1    # verifier, then Provider, then webhook
```

This restarts the provider's pods, so the caches are empty again. Go back when a check of step 4 fails, when a
namespace outside the three is affected, or when an admission takes longer than 10 s. `helm rollback` is not used: it would
restore one release without regard to the other.

A run that stopped half way is safe, because the order holds after each step:

- **An upgrade failed** (for example, the pods were not ready in 5 minutes): run the script again, in either direction.
  It completes the failed release, also when the limit itself is already in place.
- **Helm was killed or lost the connection** and the release stays `pending-upgrade`: Helm refuses every upgrade. The
  script stops. If that upgrade changed only time limits, it prints the one `helm rollback` that clears it, and the
  order holds after it. Make sure first that no Helm command is still running; then run the script again. If
  the upgrade changed anything else, the script prints no rollback, because it could bring back a removed
  trusted key: find out what it was and finish it first.
- **The webhook was removed** (break-glass) while the limits are raised: `install.sh` with `RESTORE=1` needs
  `WEBHOOK_TIMEOUT=10`. Until it runs, the zone has no admission control. If the Provider object was removed,
  it needs `PROVIDER_TIMEOUT=8` in the same way.

## Risks

- **Less admission capacity when the registry or the provider is slow.** Gatekeeper reviews a limited number of objects at
  a time per replica (as many as it has processors, read in its source), and a review waits for the provider. A slow
  verification holds a place for up to 6 s instead of 1 s, and a provider that hangs for up to 8 s instead of 2 s:
  about six and four times less capacity in the worst case. When all places are taken, images already verified wait too, and are
  refused after 10 s. Each waiting call also holds a request of the API server and a worker of the controller
  that sent it, which the whole cluster shares, so rollouts elsewhere can slow down.
- **Many cold images at once.** A replica runs 8 verifications at a time. 22 cold images at 2.0 to 4.4 s need about 6 to
  13 s, so some can pass 6 s even with a healthy registry. The verifier's step itself empties the caches.
  Check 6 measures this.
- **Who can cause it:** anyone who may create pods, or send dry runs, in a labelled namespace, with many different digests.
- **A provider that does not answer holds each admission for up to 8 s**, instead of 2 s. It is refused all
  the same.
- **6 s may not be enough.** One chain took 17.5 s outside the zone. Such a request is still refused, and works
  when repeated.
- **A cold audit gets longer.** It checks one object at a time. With 22 images at 2.0 to 4.4 s each it would take about
  45 to 100 s, more than the 60 s between audits. Today it stops waiting after 1 s per image. What Gatekeeper does then
  was not checked; check 7 shows it.
- **Two replicas are two caches.** One cold admission warms only the replica that answered.
- **`install.sh` from a checkout without this change puts the limits back in the wrong order.** With this change it refuses,
  before it changes anything, limits other than the installed ones: pass `WEBHOOK_TIMEOUT`, `PROVIDER_TIMEOUT` and
  `VERIFIER_TIMEOUT`. With `RESTORE=1`, which the fault cases use, it keeps the installed limits.
- **In the umbrella layout one upgrade changes all three limits**, in no safe order. Zone B does not use that layout yet;
  raise the limits before it moves.
- `zones/zone-b.yaml` in this change holds the candidate values. Merge it only with the measured ones.

## Rehearsal

On a temporary `kind` cluster (Kubernetes 1.35.8), with the zone's provider image, trusted key and Gatekeeper
chart, 17 December 2026. It shows that the steps work, **not** the zone's latency:

| Step | Result |
|---|---|
| Limits 3, 2, 1: four signed requests | The first two refused, `verification did not finish within 1s`; then admitted |
| Raise to 10, 8, 6 | Three upgrades in order; only time limits changed; scope and `Fail` confirmed after each |
| First signed request, cold | **Admitted at the first try, 2.5 s** (with `kubectl`'s own time) |
| Unsigned | Refused with the exact `ADM-UNSIGNED` answer, twice |
| `install.sh` with `RESTORE=1` | Limits still 10, 8, 6 |
| Provider scaled to 0 | Refused with `ADM-PROVIDER-DOWN`: once after 8.3 s, once at once |
| Provider back | One `connection refused`, then admitted |
| Lower to 3, 2, 1 | Three upgrades in the inverse order |
| Verifier step recorded as failed, then the script again | The release is completed, limits 10, 8, 6 |
| Helm killed during the verifier's step and during the webhook's | The script stops and names the rollback; after it, both directions work |
| Helm killed during an upgrade that also changed the trusted repositories | The script stops and names no rollback |
| Webhook removed, then `install.sh` with `RESTORE=1` | Refused without `WEBHOOK_TIMEOUT`; with `WEBHOOK_TIMEOUT=10` the limits are 10, 8, 6 |
| `install.sh` on the raised zone with the default limits, one limit missing, an old snapshot, or limits that cannot be read | Refused, nothing changed |
| Provider object deleted, then `install.sh` with `RESTORE=1` | Refused without `PROVIDER_TIMEOUT`; with `PROVIDER_TIMEOUT=8` the limits are 10, 8, 6 |
| Both releases compared with the live objects, then again with the webhook's `failurePolicy` edited by hand | Nothing printed; the edit is printed |
| The commands for the metrics, the comparison with the live objects and check 6 | They work (check 6 with two pods only) |

Not rehearsed: which replica answered, a cold audit, many cold images at once, and a verification longer than
6 s. `scripts/admission/timeouts_test.sh` covers the order, failed and killed upgrades and the refusals without
a cluster, and runs in CI.

For the zone itself, the two releases were compared with what this checkout renders from their values: besides
blank lines, only the two webhook time limits differ when 10 s is set, and nothing in `admission` outside the
certificate data, which was left out of the comparison.
