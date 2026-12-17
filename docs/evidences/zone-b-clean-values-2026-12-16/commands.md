# Commands: clean the stored Helm data of zone B

Nothing here is approved by being written here: a run needs an approval that names the commit, and so the
hashes in it. One release at a time, in an exclusive window on `ztd-m3-b`. Every step stops at its first
failed check, and only one runs at a time. After a STOP, go to the table at the end.

Never, on these releases:

- `helm uninstall`: the token store's `pre-delete` hook runs `migrate down --to 0`. Today that Job names the
  removed node and could not start; once the selector is gone it can, and it would empty the database.
- `--force-conflicts`, `--force-replace`, `--take-ownership`, `--rollback-on-failure`, `--reuse-values`,
  `--reset-then-reuse-values`, `kubectl rollout undo`.

## Conditions to start

Postponed until after the demonstration of 18 December. Start only when every one of these holds:

- the approval names this commit and one supervised pass, and nobody else works on `ztd-m3-b`. The proof of the
  image admission rules, which creates pods, runs outside this window;
- the admission provider is 2/2 with two ready endpoints, A -> B works and the guard answers `200`;
- two free hours are left in the window. If it is lost, postpone. The same when the provider keeps timing out on real
  admissions, which is why the deploy was postponed;
- the watch of the pods runs, and a new `before` of this commit, in a new and private `ZTD_WORK`, has just passed. That
  is what confirms the provider, A -> B, the guard's `200` and the six packages, and takes the new capture. `run.sh` refuses to start the first release more than an hour after it, or with
  a `before` of another commit.

Then one pass, one release after the other, always with `--history-max 0`; the token store after `migrate status`
and with `--no-hooks`.

Every `ZTD_WORK`, rehearsals included, holds complete Helm release Secrets. They stay private and outside Git, are kept
until the channel cutover is over, and are then all deleted. `run.log` and `watch/*.err` can hold addresses, for example in a connection error, and
`run.log` also full node names, in a comparison that fails: mask both and check before anything goes into `records/`.

## Set up

Needs bash, Helm 4.3.0, kubectl, jq, Python 3 with PyYAML, perl, curl, uuidgen and shasum; `before` checks them.
From the root of a checkout of the approved commit:

```bash
unset PYTHONPATH "${!HELM_KUBE@}"   # in both terminals; run.sh does it for itself, a command typed by hand does not
export KUBECONFIG=<zone A kubeconfig>:<zone B kubeconfig>
export ZTD_CONTEXT=zerotrust-b
export ZTD_APPROVED_COMMIT=<the 40-character commit the approval names>
export ZTD_PACKAGES=<directory of the six packages, handed over with the approval>
export ZTD_WORK=<new private directory outside the repository>
export ZTD_ENTRY_CA=$PWD/flows/demonstrator/facis-demo-ca.crt
run=docs/evidences/zone-b-clean-values-2026-12-16/tools/run.sh
```

## Run

In a second terminal with the same variables, first and until `end` has passed:

```bash
$run watch
```

Then, in the first:

```bash
$run before
$run upgrade ztd-resource
$run upgrade ztd-participant
$run upgrade ztd-connector
$run upgrade ztd-guard
$run upgrade ztd-token-store
$run upgrade ztd-edge
$run end
```

**`before`** stores nothing on the zone. It checks the commit, the hashes, the watch, the admission provider (2/2, two ready endpoints), that
the six releases are `deployed` at revisions 9, 6, 6, 4, 12 and 6, the token store's hooks and both routes. It
archives every retained revision, takes the first snapshot (see [What a snapshot compares](#what-a-snapshot-compares)), rehearses each release and leaves `rehearsal/<release>.objects.json`, the prepared
recovery without the selector, hashed in `recovery.sha256`.

**`upgrade`** runs once per release. It checks the commit, the hashes, the cluster, the provider, the six statuses,
the six revisions and both routes again, then:

1. Token store only: the four recorded hooks are the known ones; the serving image is the hook's; the schema
   ServiceAccount and NetworkPolicy are as recorded; `migrate status`, run in the serving container, shows every
   migration applied, with the right checksums. A pending migration or an unexpected hook stops the run.
2. Warm-up: rehearses the release until it passes three times in a row, at most six tries. Only
   `ADM-PROVIDER-DOWN` is tried again, because a dry run stores nothing. This only warms the provider's cache: three
   passes do not show that the upgrade will pass. The rehearsed values must be the approved file's, types included.
   The zone must then still match the first snapshot, no pod may have been born or gone,
   and the cluster, the six statuses and the six revisions are checked once more. Last, the server has to confirm the
   watch again.
3. The only command that writes:

   ```bash
   helm --kube-context zerotrust-b -n ztd-m3-b upgrade <release> <packages>/<release>.tgz --reset-values \
     -f values/<release>.values.yaml --server-side=true --history-max 0 --wait --timeout 5m
   ```

   with `--no-hooks` for `ztd-token-store` on zone B, in a supervised repeat too.
4. The release is `deployed`, one revision later. The snapshot is unchanged, no pod was born or gone, and both routes pass. Then that revision is read back and does not name the removed node; its
   values are the approved file's, its computed values the approved package's defaults with them on top, and its
   manifest and hooks the rehearsed ones, images included. Values are compared as canonical JSON, which keeps the types:
   the number `1` is not `true`. Last, the server confirms the watch once more. Only then is it a rollback target.

**`end`** lists the clean revisions, writes `ztd-edge.direct.values.yaml`, the clean values of the entry in
direct mode, as JSON, which is YAML too, with its hash, and compares the zone and tests both routes a last time.

### What a snapshot compares

Every object of the kinds listed in `tools/snapshot.sh`, ReplicaSets and EndpointSlices included, Secrets not: UID, owners, generation and observed generation, content, readiness;
for pods also restarts and the image ID of each running container; for EndpointSlices the pods that are ready.
Any difference is a FAIL, **also a new UID of the ServiceAccount or the NetworkPolicy
`ztd-token-store-schema`**: with `--no-hooks` nothing may recreate them. Only on an isolated cluster, after
the normal hooks ran, does `run.sh` accept a new UID for these two.

### The watch of the pods

A pod can be born and gone between two snapshots. `watch` lists the pods once and then follows every change, reads
only, in segments of 10 seconds, each from the last version it saw. What counts as proof is a bookmark: the server's word
that it has sent every event up to a version. Silence does not count, nor a segment that closes in time without one.

Right before every write, and before a release is accepted, `run.sh` reads the server's present version and waits for a
bookmark that comes after that question and reaches that version. An earlier proof is never used again. It takes about
10 seconds; after 30 without one, the answer is `not confirmed` and the step stops.

- **Not confirmed**: nothing is written and no release is accepted until the server confirms. If the watch
  still prints nothing and runs, it may be suspended (Ctrl-Z, a frozen terminal): while it lives, a second one is refused.
  Bring it back with `fg`. If it then ends as interrupted, or does not come back, end it with `kill -9` and
  the process id that `pgrep -f watch-pods.py` shows, and start `$run watch` again. Then take the step that the table
  below gives.
- **Interrupted** (a lost connection, a closed terminal, the server closing it early): no new write and no release
  accepted meanwhile. An upgrade that is already running is not cut off: Helm finishes. Find the cause and start
  `$run watch` again with the same `ZTD_WORK`: it resumes from the version it saved. The run goes on only when the server
  has confirmed that nothing was missed, no pod was born or gone, and the zone, the routes and the revisions are
  checked again. The steps do all of that, and a step during which the watch was resumed stops: run the one that
  the table gives.
- **Lost**: the server no longer has what was missed (410, in the stream or when the watch is opened). The gap cannot be
  closed: the run ends here and a new one needs a new approval, also before the first write. This wins over everything
  that happens at the same moment, and the message says it first, also when a pod was born or gone.
- **A pod was born or gone**, whatever the reason: nothing more is written and the run ends here. `watch/state.json`
  names the pod and its owner.

`a pod was born or gone since the watch began` and `the zone changed; the watch of the pods is intact` are said only
after the server has confirmed the watch. When the message is about the watch itself, that comes first, whatever it adds
about a pod or the zone.

Never delete anything in `watch/`, and never start `watch` from a loop. `end` closes the watch. If the run ends earlier,
stop it with Ctrl-C.

### A new run before the first write

When a pod is born or gone, or the zone no longer matches the first snapshot, before the first write, the run ends. A new
one may begin only when the watch is intact. Leave the old watch running, or start it again if it was interrupted, and ask:

```bash
$run intact   # reads only
```

It is intact when the answer is `PASS intact` or `a pod was born or gone since the watch began`. After any other answer
no new run begins: an interrupted or unconfirmed watch is first brought back as described above, and asked again.
**If the watch is lost, a new run needs a new approval.** With an intact watch, in this order:

1. The old `ZTD_WORK` and all its records stay as they are.
2. No write of Helm began in the old run. Both commands print nothing, and no `run.sh upgrade` and no `helm` process is left:

   ```bash
   grep ' UPGRADE ztd-' "$ZTD_WORK/run.log"
   find "$ZTD_WORK" -name 'started-*'
   ```

   **With any doubt about a write, do not begin again**: going on needs a new approval.
3. The cause is known and solved.
4. The zone is confirmed: the six releases `deployed` at the approved revisions, the pods ready, both routes working.
5. A new private `ZTD_WORK` in both terminals, then `watch`, and only then the complete `before` again.

### One repeat

A failure in production means: stop and check the state. `repeat` exists once for the whole run, not once per
release. Once it has printed the line `UPGRADE <release>`, it is used up, however it ends. It needs a `check` before it and refuses unless
`ADM-PROVIDER-DOWN` was the only error Helm recorded in the failed revision, that revision is the one this run made,
the zone is unchanged, the server confirms the watch, the provider is 2/2 with two ready endpoints, the other releases are `deployed`, both routes pass and the warm-up passes.
It is recorded as a failure of the admission provider. Any other failure, or a second one, ends the run: the releases
that were verified stay, and the rest needs a new approval.

### When the admission provider does not answer

`ADM-PROVIDER-DOWN` means that the signature check did not finish within a second. It is not a fault of the chart, nor a
missing signature, and it is not hidden either: every refusal stays in `run.log`, also one in a rehearsal that then
passed. Every step ends with their number so far, when there are any. List them with `grep -n 'ADM-PROVIDER-DOWN: ' "$ZTD_WORK/run.log"` (one refusal can take
more than one line) and report all of them with the result, whatever the next warm-up did, and
those of every earlier `ZTD_WORK` of the day too.

No pod should be created by this run, because the live pod templates do not change. If one is created all the same, its
first creation can be refused; the ReplicaSet controller then tries again by itself. Helm does not report that refusal:
it waits, and can end with a timeout, for which there is no `repeat`. The reason is in the events, which are only read:

```bash
kubectl --context zerotrust-b -n ztd-m3-b get events --field-selector reason=FailedCreate
```

A new pod or ReplicaSet is a changed zone, whatever the reason and even when it is ready in the end: the run stops.

## When something fails

| What happened | What to do |
|---|---|
| `STOP` in `before` | Nothing was stored. If the watch `is lost`, the run ends here and a new one needs a new approval. If a pod was born or gone, the zone changed, or the message is about the watch, see [A new run before the first write](#a-new-run-before-the-first-write). Otherwise find the cause and solve it; start again with a new `ZTD_WORK`, `watch` and `before` |
| `STOP` in `upgrade` before the line `UPGRADE <release>` | Nothing was written for this release. Find the cause; `$run upgrade <release>` may run again only if the zone still matches the first snapshot, which it checks. If it does not, the run ends here; see [A new run before the first write](#a-new-run-before-the-first-write) |
| `STOP` in `end` | `end` only reads: run it again. If the zone changed or a release moved to another revision, it keeps stopping, but by then it has listed the clean revisions and written `ztd-edge.direct.values.yaml`. Not when a release is no longer `deployed`: that stops it at once |
| `no watch of the pods`, or the watch `is interrupted`, `was interrupted and resumed` or `is not confirmed` | Nothing is written and nothing accepted meanwhile. Start `$run watch` again if it does not run; if it is suspended, bring it back or end it first: see [The watch of the pods](#the-watch-of-the-pods); then go on with this table's row for the step that stopped |
| `a pod was born or gone`, or the watch `is lost` | Stop; the run ends here. Lost: a new run needs a new approval. A pod, the watch intact, before the first write: [A new run before the first write](#a-new-run-before-the-first-write). After the line `UPGRADE <release>`, `$run check <release>` still says whether a live object changed: it lists the differences before it stops. That release is not accepted, so it has no rollback target; the ones before it stay clean |
| `STOP` in `upgrade` or `repeat` after the line `UPGRADE <release>` | `$run check <release>`. It only reads, and may be run again. It either finishes the release's checks (`PASS`: go on with the next release) or says what is wrong |
| `STOP` in `repeat` before the line `UPGRADE <release>` | Nothing was written by it. Find the cause, then `$run repeat <release>` again |
| A step was killed or interrupted, or `STOP: another step is running` | Do not `kill` a step. First make sure that no `run.sh` and no `helm` process is left; then remove `$ZTD_WORK/lock`. If the line `UPGRADE <release>` was printed, go on with `$run check <release>` (`is done` means that the step finished by itself: next release); if not, run the same step again |
| `check` says `failed`, unchanged, `ADM-PROVIDER-DOWN` alone | Nothing to restore. With supervision, `$run repeat <release>`, [once](#one-repeat) |
| `check` says `the run ends here` (no repeat, the one repeat was used, or Helm recorded no new revision) | Stop. Nothing to restore: the live objects are already the clean ones. The releases that passed stay clean; going on needs a new approval, even if a new `before` would pass |
| `check` says that the recorded revision names the removed node, that its values are not the approved ones or that its manifest or hooks differ | Stop; the run ends here. It compares the zone and the routes first, so no live object changed and both routes work. What Helm stored is wrong: never use that revision or an earlier one for a rollback, and going on needs a new approval |
| `something else wrote`, or a release `moved since its upgrade` | Stop; the run ends here. Someone else, or a rollback, wrote to that release: find out what before anything else is written |
| `check` fails twice on a route or on readiness | Stop. Look at the zone before anything else is written |
| `check` says the zone changed, but no object of this release did (a pod restarted, someone else wrote) | Stop; no rollback. The run ends here: the releases that passed stay clean, the others need a new approval with their new starting revisions |
| An object of a release that had already passed changed | Its only rollback target is the revision that this run verified, the number in `$ZTD_WORK/done-<release>`. `$run clean-revision <release> <revision>` refuses any other, and compares that one again with the approved values and the rehearsed manifest and hooks. Then, with its own approval, `helm --kube-context zerotrust-b -n ztd-m3-b rollback <release> <revision> --server-side=true --history-max 0 --wait --timeout 5m`, with `--no-hooks` for the token store. A rollback ends the run |
| An object of a release that has not passed changed | Never roll back: every earlier revision puts the removed node back, and one without it could still hold an older image. With its own approval, check `recovery.sha256`, then `kubectl --context zerotrust-b -n ztd-m3-b apply --server-side --field-manager=helm -f $ZTD_WORK/rehearsal/<release>.objects.json`, first with `--dry-run=server` |
| The release stays `pending-upgrade` | Stop. Removing the pending record is another write, with its own approval |

## The channel cutover that follows

Its command for `ztd-edge` was written with `--reset-then-reuse-values`. On today's stored values that
puts the removed node back (rendered with the chart on `main`: one pin; with the clean values: none, and
no other difference). Replace it with the clean values that `end` wrote, after checking their hash, and keep the
cutover's own chart commit and `--set` options. If the run ended before `ztd-edge` was accepted, `end` writes no file: use
`values/ztd-edge.values.yaml`, the approved values with the same content, and never go back to the old option.

```bash
helm --kube-context zerotrust-b -n ztd-m3-b upgrade ztd-edge deployment/helm/connector-gateway \
  --server-side=true --history-max 0 --reset-values -f "$ZTD_WORK/ztd-edge.direct.values.yaml" <the cutover's --set options>
```

Its rollback target is the clean `ztd-edge` revision that `end` listed, never revision 6 or earlier.

## Check a package against its source

`packages.sha256` pins the archives. To read what is in them, unpack and check the 95 files:

```bash
hashes=$PWD/docs/evidences/zone-b-clean-values-2026-12-16/package-files.sha256
unpacked=$(mktemp -d)
for p in "$ZTD_PACKAGES"/*.tgz; do
  d=$unpacked/$(basename "$p" .tgz); mkdir "$d"; tar xzf "$p" -C "$d" --strip-components 1
done
(cd "$unpacked" && shasum -a 256 -c "$hashes" && find . -type f | wc -l)
```

Every line is `OK` and the count is 95.

`Chart.yaml` has the fields of the commit's file but not its bytes; every other file is the commit's.
