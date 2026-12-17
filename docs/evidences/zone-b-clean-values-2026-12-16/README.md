# Zone B: remove a deleted node from the stored Helm data

2026-12-16, from 21:03 UTC, zone B (context `zerotrust-b`, namespace `ztd-m3-b`). **Prepared and
rehearsed; nothing on the zone was changed.** The upgrades need their own approval, which names this
commit and the hashes in [`packages.sha256`](packages.sha256).

Six releases store a `nodeSelector` for a node that no longer exists (`…-rspf6`). The live Deployments
had it removed by hand on 16 December and run; the next upgrade or rollback from the stored data would put
it back and leave the new pods, and the token store's migration Job, unschedulable. `TDR-BDD-03` asks that an
unchanged release can be deployed again without a manual step; today it cannot.
**`TDR-BDD-03` stays open** until the second production pass (see [Second deploy](#second-deploy)).

- [`commands.md`](commands.md): the steps, the exact upgrade command and the stop rules; [`tools/run.sh`](tools/run.sh) runs them.
- [`values/`](values/): the six revised values files. One edit each: the hostname entry becomes `nodeSelector: {}`.
- [`guard-chart/`](guard-chart/), [`guard-chart.diff`](guard-chart.diff): the guard's static chart without the selector.
- [`packages.sha256`](packages.sha256), [`package-files.sha256`](package-files.sha256): the packages to deploy and every file inside them.
- [`tools/`](tools/), [`records/`](records/): the scripts and their masked output.

## Why the values alone are not enough

On 4 December five releases were upgraded with `--reuse-values`. Helm then stored the old values, selector
included, as the *chart's own defaults*. Rendering the stored chart with the entry removed from the values
still gives the selector. The packages therefore come from Git, where the charts are clean. The guard's
chart ignores its values: the selector is written in its manifest.

| Release | Revision | Chart | Source of the package |
|---|---|---|---|
| `ztd-resource` | 9 | application-service 0.2.0 | `f818e29889113638da5924aa0ca5e44c9489fe02`, **not on `main`** (below) |
| `ztd-participant` | 6 | application-service 0.2.0 | `0826858875` |
| `ztd-connector` | 6 | connector 0.1.0 | `29cd1e6d19` |
| `ztd-guard` | 4 (2 December) | guard 0.1.0, static | `guard-chart/`, taken from the release; no commit holds it |
| `ztd-token-store` | 12 | token-store 0.3.0 | `29cd1e6d19` |
| `ztd-edge` | 6 | connector-gateway 0.1.0 | `4969c60d27` |

- The packages hold the *installed* versions. `main` has a later connector chart (0.2.0, with a migration
  hook) and a different tree under application-service 0.2.0; neither is used.
- For the five charts from Git, every file equals the commit's except `Chart.yaml`, which `helm package`
  rewrites with the same fields. Against the chart stored in the release, `values.yaml` differs as well:
  that is where the selector was.
- `f818e29889` is only on branches of forks, for example `candidate/dec-integration` of `Fune5tiAtlas`. Its
  chart carries the resource's HTTPS egress, which `main` does not have: deploying the chart on `main`
  would remove it.
- The guard chart was read from the release Secret of revision 4 with
  [`extract-chart.py`](tools/extract-chart.py), which writes the chart it holds. Its `files/manifest.yaml`
  (SHA-256 `092cf570afe73965315127c3aeff7d9d61bf7abe505dc5e4f069d67a5e42d8ba`) equals the stored manifest,
  19 objects. Two blocks of two lines were removed, from `ztd-guard` and `ztd-policy-evaluator`; the result
  is `17558da322ad69a6028d62123bec96f9194f88fb9ef4034519a92688a0499308`.
- A package's hash changes each time it is built, because the archive keeps file times. So the six packages
  cannot be rebuilt to these hashes: they are handed over with the approval, outside the repository.
  `commands.md` shows how to check their content.

## What changes

Stored manifest and hooks against the new ones, object by object, field by field:

| Release | Objects | Differences |
|---|---|---|
| `ztd-resource` | 7 | selector of `ztd-protected-resource` |
| `ztd-participant` | 4 | selector of `ztd-participant` |
| `ztd-connector` | 5 | selector of `ztd-connector` |
| `ztd-guard` | 19 | selectors of `ztd-guard` and `ztd-policy-evaluator` |
| `ztd-token-store` | 5 and 4 hooks | selectors of `ztd-token-store` and of the Jobs `ztd-token-store-migrate` and `ztd-token-store-drop` |
| `ztd-edge` | 8 | selector of `ztd-edge` |

Nothing else differs: image digests, NetworkPolicies, AuthorizationPolicies, Services, ConfigMaps and mounts
are the same. The raw and the computed values differ only in `nodeSelector`. Control: the stored chart
with the stored values gives the stored manifest, no difference, for all six
([`offline-comparisons.txt`](records/offline-comparisons.txt)).

## Rehearsal on the server

Both routes passed first ([`routes.txt`](records/routes.txt)): zone A's attested channel on each of zone B's
three ingress pods, and `POST /demo` through the guard, `200`. Eight such requests were sent in all;
five are not in the records: a fault in the check's script discarded the first run, and the fourth to seventh
came from earlier versions of `run.sh`.

| Check | Result |
|---|---|
| `helm upgrade --dry-run=server`, six releases | accepted; only the selector differs |
| `kubectl apply --server-side --field-manager=helm --dry-run=server`, with Helm's ownership metadata | accepted, no conflict; all 48 admitted objects equal the live ones, generation included, so no rollout is expected |
| Control: the old manifest of `ztd-resource` | the comparison reports the selector and a new generation |
| Field managers after the repair by hand | no manager owns a `nodeSelector`; `kubectl-rollout` owns only the restart annotation |
| Creating the migration Job, its pod and a token store pod | admitted, no selector, sidecar images as in the live pod |
| The zone before and after the last run | 175 objects, 71 of them ReplicaSets: same UIDs, owners, generations, content, readiness, restarts, running images and ready endpoints |
| The zone over the whole evening | from 21:29 on, the 95 objects recorded then: same UIDs, generations, content, readiness and restarts |

The first full rehearsal (21:04) and the first route check used earlier versions of the scripts. `run.sh before`
then ran its checks and rehearsals on the zone ([`before.txt`](records/before.txt)). That run used an earlier version:
since then `before` also needs the watch of the pods and two ready endpoints of the provider, checks the types of the
rehearsed values, records its commit and time, and ignores variables that redirect Helm or Python. This version never ran
on the zone; the deploy starts with it. The
`upgrade`, `check`, `repeat`, `end` and `intact` steps were tried only against simulated `helm` and `kubectl`
([`simulated-run.txt`](records/simulated-run.txt)). What a snapshot comparison
accepts and refuses is tested by [`test-snapshots.py`](tools/test-snapshots.py), which needs no cluster
([`snapshot-tests.txt`](records/snapshot-tests.txt)): a new UID of the schema ServiceAccount alone is a FAIL.
[`test-values.py`](tools/test-values.py) does the same for the types of the values
([`value-tests.txt`](records/value-tests.txt)) and [`test-watch.py`](tools/test-watch.py) for the watch
([`watch-tests.txt`](records/watch-tests.txt)). Both were also tried on throwaway kind clusters
([`kind-checks.txt`](records/kind-checks.txt)): the watch against real API servers of Kubernetes 1.34 and 1.35, with a
cut connection and a compacted history, and the comparison of the values on what Helm 4.3.0 itself stores for the six releases.

The records are [`rehearsals.txt`](records/rehearsals.txt),
[`job-pods-managers.txt`](records/job-pods-managers.txt),
[`inventory-compare.txt`](records/inventory-compare.txt) and
[`deployment-template-sha256.txt`](records/deployment-template-sha256.txt). The full captures name nodes and
stay private.

Two refusals are on record:

- **`ADM-PROVIDER-DOWN`, in twelve rehearsals,** once in the run of `before.txt`. The admission provider has 1 s to answer, and the
  first verification of an image can take longer. A release can pass and be refused seconds later (`ztd-edge`,
  21:14:04 and 21:14:11). The likely reason, from the provider's source and not measured here: each of its two
  replicas remembers a good answer on its own, for five minutes. The same refusal failed earlier upgrades
  here. **A real upgrade can hit it and stop the run half way**; the three rehearsals before each upgrade are
  only a warm-up: they lower the risk and do not remove it.
- **`ADM-NAME-INVALID`, twice.** The first two pod rehearsals used names outside the zone's naming rule.
  They were repeated with names of the form a Job and a ReplicaSet give.

## First deploy: conditions

Planned for 17 December and postponed until after the demonstration of 18 December, because the admission provider
keeps timing out. In the order of the table, the public entry last.

- Before the first release: a new `before` confirms both routes and the packages, takes a new capture, archives the
  retained revisions and prepares the recovery without the selector. Its folder holds complete release Secrets:
  private, outside Git, kept until the channel cutover is over.
- One pass, one release after the other.
- `--history-max 0` on every upgrade, repeats included. Helm's default of ten would delete the oldest revisions.
- A read-only watch of the pods runs from before `before` until `end`: a pod born or gone, also between two captures, or
  an interrupted watch stops the writing. Before every write and before a release is accepted, the server has to confirm
  anew, with a bookmark, that every event up to that moment was seen.
- A -> B and the guard's `200` are tested before and after each release.
- The token store runs once with `--no-hooks`, after `migrate status` shows nothing pending. Both recorded
  hooks are checked afterwards. A supervised repeat checks `migrate status` again and keeps `--no-hooks`.
- Any failure stops the run, and the state is checked. One supervised repeat is possible in the whole run, only for a
  proven `ADM-PROVIDER-DOWN` alone, with the zone unchanged and both routes working.
- A rollback goes only to the revision that this run verified: values and computed values, types included, manifest and
  hooks.
- Time: `run.sh before` took one to three minutes, most of it on the routes, which are checked again before and
  after each release; the six upgrades with their checks should take about an hour if nothing fails. Reserve
  two hours, for recovery and a full test. With less time, or after any failed check, postpone.

## Second deploy

The acceptance line needs the same release deployed again. Before the demonstration that happens only in
an isolated environment, not in production:

- same packages, values, Helm and Kubernetes minor versions, admission policies and provider; its own
  database and its own test Secrets;
- first the state stored today, with a selector for a node that the environment then loses, so that the
  starting point is the same. The scripts look for `rspf6`, so that node's name must end in it;
- `run.sh` twice, each with a new `ZTD_WORK`, with `ZTD_CONTEXT` set to that environment and `ZTD_ISOLATED=1`. There
  the script **runs the normal hooks**, skips the two zone routes and does not require zone B's revision numbers;
- pass: both runs finish without a manual step, every workload is Ready, and between the two runs no
  object is added, lost or recreated. The exceptions are the ServiceAccount and NetworkPolicy
  `ztd-token-store-schema`, which the hook deletes and creates each time. To compare:
  `python3 tools/compare-snapshots.py --hooks-ran <first ZTD_WORK>/snapshot-before.jsonl <second ZTD_WORK>/snapshot-end.jsonl`.

This environment is not built yet. The second pass in production, after the demonstration, closes the line. It
needs the normal hooks, which `run.sh` refuses to run on zone B (recognised by the cluster, not by the name of
the context), so it needs its own approved commit.

## Not covered

- Server dry runs do not prove scheduling, the hook's own path to the database, or that Helm records a
  clean revision. `migrate status` was not run: it reads the production database and waits for the approval.
- `migrate status` runs in the serving pod. The hook's ServiceAccount and NetworkPolicy are compared with
  their recorded definitions, not used; the isolated pass uses them.
- `ztd-edge` has one live mount more than its release (`/etc/edge`), set by `kubectl-create`. The upgrade
  leaves it. `kubectl-create` still owns fields of that Deployment, so the channel cutover keeps its own
  conflict rule.
- Old Helm revisions, scaled-down ReplicaSets, the finished Job `ztd-connector-schema` and an annotation
  of the claim `ztd-postgres` keep the old name. They place no pod.
- After the upgrade the token store's `pre-delete` Job can be scheduled again, so `helm uninstall` would empty its
  database. Turning off `dropOnUninstall` is a separate change.
