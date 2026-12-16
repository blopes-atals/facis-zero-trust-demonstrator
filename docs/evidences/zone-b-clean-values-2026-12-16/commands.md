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

Planned for 17 December. Start only when every one of these holds:

- the approval names this commit, and nobody else works on `ztd-m3-b`;
- two free hours are left before the general rehearsal. If that window is lost, postpone until after the
  demonstration;
- a new `before`, in a new `ZTD_WORK`, has just passed. That is what confirms A -> B, the guard's `200` and the six
  packages, and takes the new capture. `run.sh` refuses to start the first release more than an hour after it, or with
  a `before` of another commit.

Then one pass, one release after the other, always with `--history-max 0`; the token store after `migrate status`
and with `--no-hooks`.

Every `ZTD_WORK`, rehearsals included, holds complete Helm release Secrets. They stay private and outside Git, are kept
until the channel cutover is over, and are then all deleted. `run.log` can hold addresses, for example in a connection
error: mask and check it before anything from it goes into `records/`.

## Set up

Needs bash, Helm 4.3.0, kubectl, jq, Python 3 with PyYAML, perl, curl, uuidgen and shasum; `before` checks them.
From the root of a checkout of the approved commit:

```bash
export KUBECONFIG=<zone A kubeconfig>:<zone B kubeconfig>
export ZTD_CONTEXT=zerotrust-b
export ZTD_APPROVED_COMMIT=<the 40-character commit the approval names>
export ZTD_PACKAGES=<directory of the six packages, handed over with the approval>
export ZTD_WORK=<new private directory outside the repository>
export ZTD_ENTRY_CA=$PWD/flows/demonstrator/facis-demo-ca.crt
run=docs/evidences/zone-b-clean-values-2026-12-16/tools/run.sh
```

## Run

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

**`before`** stores nothing on the zone. It checks the commit, the hashes, the admission provider (2/2), that
the six releases are `deployed` at revisions 9, 6, 6, 4, 12 and 6, the token store's hooks and both routes. It
archives every retained revision, takes the first snapshot (see [What a snapshot compares](#what-a-snapshot-compares)), rehearses each release and leaves `rehearsal/<release>.objects.json`, the prepared
recovery without the selector, hashed in `recovery.sha256`.

**`upgrade`** runs once per release. It checks the commit, the hashes, the cluster, the provider, the six statuses,
the release's revision, those of the releases before it, and both routes again, then:

1. Token store only: the four recorded hooks are the known ones; the serving image is the hook's; the schema
   ServiceAccount and NetworkPolicy are as recorded; `migrate status`, run in the serving container, shows every
   migration applied, with the right checksums. A pending migration or an unexpected hook stops the run.
2. Warm-up: rehearses the release until it passes three times in a row, at most six tries. Only
   `ADM-PROVIDER-DOWN` is tried again, because a dry run stores nothing. This only warms the provider's cache: three
   passes do not show that the upgrade will pass. The zone must then still match the first snapshot,
   and the cluster, the six statuses and the release's revision are checked once more.
3. The only command that writes:

   ```bash
   helm --kube-context zerotrust-b -n ztd-m3-b upgrade <release> <packages>/<release>.tgz --reset-values \
     -f values/<release>.values.yaml --server-side=true --history-max 0 --wait --timeout 5m
   ```

   with `--no-hooks` for `ztd-token-store` on zone B, in a supervised repeat too.
4. The release is `deployed`, one revision later. The snapshot is unchanged and both routes pass. Then that revision is read back and does not name the removed node; its
   values are the approved file's, its computed values the approved package's defaults with them on top, and its
   manifest and hooks the rehearsed ones, images included. Only then is it a rollback target.

**`end`** lists the clean revisions, writes `ztd-edge.direct.values.yaml`, the clean values of the entry in
direct mode, with its hash, and compares the zone and tests both routes a last time.

### What a snapshot compares

Every object of the kinds listed in `tools/snapshot.sh`, ReplicaSets and EndpointSlices included, Secrets not: UID, owners, generation and observed generation, content, readiness;
for pods also restarts and the image ID of each running container; for EndpointSlices the pods that are ready.
Any difference is a FAIL, **also a new UID of the ServiceAccount or the NetworkPolicy
`ztd-token-store-schema`**: with `--no-hooks` nothing may recreate them. Only on an isolated cluster, after
the normal hooks ran, does `run.sh` accept a new UID for these two.

### One repeat

A failure in production means: stop and check the state. `repeat` exists once for the whole run, not once per
release. Once it has printed the line `UPGRADE <release>`, it is used up, however it ends. It needs a `check` before it and refuses unless
`ADM-PROVIDER-DOWN` was the only error Helm recorded in the failed revision, that revision is the one this run made,
the zone is unchanged, the provider is 2/2, the other releases are `deployed`, both routes pass and the warm-up passes.

### When the admission provider does not answer

`ADM-PROVIDER-DOWN` means that the signature check did not finish within a second. It is not a fault of the chart, nor a
missing signature, and it is not hidden either: every refusal stays in `run.log`, also one in a rehearsal that then
passed. List them with `grep -n 'ADM-PROVIDER-DOWN: ' "$ZTD_WORK/run.log"` (one refusal can take
more than one line) and report them with the result.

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
| `STOP` in `before` | Nothing was stored. Find the cause; start again with a new `ZTD_WORK` |
| `STOP` in `upgrade` before the line `UPGRADE <release>` | Nothing was written for this release. Find the cause; `$run upgrade <release>` may run again only if the zone still matches the first snapshot, which it checks. If it does not and no release was upgraded yet, start again with `before` and a new `ZTD_WORK` |
| `STOP` in `end` | `end` only reads: run it again. If the zone changed or a release moved to another revision, it keeps stopping, but by then it has listed the clean revisions and written `ztd-edge.direct.values.yaml` |
| `STOP` in `upgrade` or `repeat` after the line `UPGRADE <release>` | `$run check <release>`. It only reads, and may be run again. It either finishes the release's checks (`PASS`: go on with the next release) or says what is wrong |
| `STOP` in `repeat` before the line `UPGRADE <release>` | Nothing was written by it. Find the cause, then `$run repeat <release>` again |
| A step was killed or interrupted, or `STOP: another step is running` | Do not `kill` a step. First make sure that no `run.sh` and no `helm` process is left; then remove `$ZTD_WORK/lock`. If the line `UPGRADE <release>` was printed, go on with `$run check <release>` (`is done` means that the step finished by itself: next release); if not, run the same step again |
| `check` says `failed`, unchanged, `ADM-PROVIDER-DOWN` alone | Nothing to restore. With supervision, `$run repeat <release>`, [once](#one-repeat) |
| `check` says `the run ends here` (no repeat, the one repeat was used, or Helm recorded no new revision) | Stop. Nothing to restore: the live objects are already the clean ones. The releases that passed stay clean; going on needs a new approval |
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
cutover's own chart commit and `--set` options:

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
