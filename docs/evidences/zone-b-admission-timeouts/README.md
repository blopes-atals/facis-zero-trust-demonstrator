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
  curl -s http://127.0.0.1:19090/metrics > "$out/metrics-$(date -u +%H%M%S)-${p##*/}"; kill "$f"; wait "$f" 2>/dev/null
done
grep -E 'cache_(hits|misses)_total |system_errors_total |_seconds_(sum|count)' "$out"/metrics-*
```

The path to the registry: 16 requests in a row, as many as one verification makes, from a pod in a namespace
the webhook does not select:

```bash
kubectl -n default run ztd-registry-latency --rm -i --restart=Never --image=<curl image by digest> --command -- \
  sh -c 'for i in $(seq 16); do curl -s -o /dev/null -w "%{time_connect} %{time_total}\n" https://ghcr.io/v2/; done'
```

This gives the cost of a request, not of a verification. The verification itself is measured in step 4.

### 3. Raise (needs approval: changes the zone)

```bash
DRY_RUN=1 scripts/admission/timeouts.sh 10 8 6    # must list only time limits
scripts/admission/timeouts.sh 10 8 6
```

`DRY_RUN=1` sends server-side dry runs, which store nothing.

### 4. Validate (needs approval: server dry-runs, port-forward, one interruption of the provider)

Use the two pod manifests of the zone B admission proof, sent with `--dry-run=server`, so that no pod is
created. Read both replicas' metrics, as in step 2, before and after each request.

| # | Check | How | Passes when |
|---|---|---|---|
| 1 | Cold admission on **each** replica | Send the signed pod. Repeat more than 5 minutes later, when the cache has expired, until each replica has answered cold | Every one admitted at the first try. `cache_misses_total` rises by one on one replica; its `_seconds_sum` rises by the latency |
| 2 | Exact refusal | Send the unsigned pod | The answer is only `[ztd-verified-images] ADM-UNSIGNED: no valid signature by a trusted key for …/fixtures/unsigned@sha256:…` |
| 3 | Provider failure | Scale the provider to 0, send both pods, scale back to 2 and wait for the rollout | Both refused with `ADM-PROVIDER-DOWN`, within 10 s, and not with `ADM-UNSIGNED` |
| 4 | A failure is not remembered | After check 3, send both pods again | Signed admitted, unsigned refused with `ADM-UNSIGNED` |
| 5 | Latency | At least 10 cold samples per replica from check 1 | The slowest is below the verifier's limit with a margin |
| 6 | Audit | Read the next 30 minutes of audits | No `ADM-PROVIDER-DOWN`, and the length of a cold audit is known |

- A sample counts only if no audit ran meanwhile, that is, if the two replicas' `_seconds_count` rose by one in all.
- The buckets of the histogram end at 2 s. Above that only `_seconds_sum` tells the time.
- Check 3 refuses every create and update in the three namespaces while it lasts. Keep it under two minutes. If
  anything stops, the first command is `kubectl -n gatekeeper-system scale deploy ztd-admission-provider --replicas=2`.
- In the minute after the scale-back, one `connection refused` is possible while the Service is updated.

**Final values.** Verifier: above the slowest cold sample, with a margin. Provider: 2 s more. Webhook: 2 s more
again, 30 s at most. If the verifier would need more than about 10 s, do not raise further: shorten the
verification instead (requests in parallel, or a cache renewed before it expires).

### 5. Go back

```bash
scripts/admission/timeouts.sh 3 2 1    # verifier, then Provider, then webhook
```

This restarts the provider's pods, so the caches are empty again. Go back when a check of step 4 fails, when a
namespace outside the three is affected, or when an admission takes longer than 10 s. `helm rollback` is not used: it would
restore one release without regard to the other. A run that stopped half way is safe, because the order
holds after each step; run the script again in either direction.

## Risks

- **A provider that does not answer holds each admission for up to 8 s**, instead of 2 s. It is refused all
  the same.
- **6 s may not be enough.** One chain took 17.5 s outside the zone. Such a request is still refused, and works
  when repeated.
- **A cold audit gets longer.** It checks one object at a time. With 22 images at 2.0 to 4.4 s each it would take about
  45 to 100 s, more than the 60 s between audits. Today it stops waiting after 1 s per image. What Gatekeeper does then
  was not checked; check 6 shows it.
- **Two replicas are two caches.** One cold admission warms only the replica that answered.
- **Running `install.sh` again without the limits puts 3, 2 and 1 s back**, in the wrong order. Pass
  `WEBHOOK_TIMEOUT`, `PROVIDER_TIMEOUT` and `VERIFIER_TIMEOUT`. With `RESTORE=1`, which the fault cases use, it now keeps the
  installed limits; before this change it would have kept only the verifier's.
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

Not rehearsed: which replica answered, a cold audit, and a verification longer than 6 s.
`scripts/admission/timeouts_test.sh` covers the order, a run that stopped half way and the refusals without a
cluster, and runs in CI.

For the zone itself, the two releases were compared with what this checkout renders from their values: besides
blank lines, only the two webhook time limits differ when 10 s is set, and nothing in `admission` outside the
certificate data, which was left out of the comparison.
